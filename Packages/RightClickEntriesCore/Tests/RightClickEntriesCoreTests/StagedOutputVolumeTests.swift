import Darwin
import Foundation
import Testing
@testable import RightClickEntriesCore

/// exFAT can't rename exclusively (`renamex_np` fails with `ENOTSUP`), and FAT can't on some
/// macOS versions, so these run on real disk images of each.
@Suite(.serialized) struct StagedOutputVolumeTests {
    enum Check: CaseIterable { case publish, compress, rename }

    @Test(arguments: ["ExFAT", "MS-DOS"], Check.allCases)
    func worksWithoutExclusiveRename(format: String, check: Check) throws {
        try withVolume(format) { volume in
            switch check {
            case .publish: try checkPublish(on: volume)
            case .compress: try checkCompress(on: volume)
            case .rename: try checkRename(on: volume, format: format)
            }
        }
    }

    private func checkPublish(on volume: URL) throws {
        let destination = volume.appending(path: "output")
        let output = try StagedOutput(for: destination)
        defer { output.cleanUp(fileManager: .default) }
        try write("staged", to: output.file)
        try write("late arrival", to: destination)
        let error = #expect(throws: POSIXError.self) { try output.publish(to: destination) }
        #expect(error?.code == .EEXIST)
        #expect(try read(destination) == "late arrival")
        try FileManager.default.removeItem(at: destination)
        try output.publish(to: destination)
        #expect(try read(destination) == "staged")
    }

    private func checkCompress(on volume: URL) throws {
        let target = volume.appending(path: "item.txt")
        try write("contents", to: target)
        let (archive, _) = try Archiver.compress([target], format: .zip)
        #expect(archive.deletingLastPathComponent().path == target.deletingLastPathComponent().path)
        let unpacked = try Unpack.archive(archive, into: "Unpacked")
        #expect(try read(unpacked.appending(path: "item.txt")) == "contents")
    }

    /// Batch Rename, its undo and redo, and refusing to replace an item.
    private func checkRename(on volume: URL, format: String) throws {
        let a = volume.appending(path: "a.txt"), b = volume.appending(path: "b.txt")
        try write("A", to: a)
        try write("B", to: b)
        // exFAT always takes the fallback. FAT does on macOS 27.2, but 27.0 renames exclusively
        // there (though the volume says it can't), so it must refuse to replace an item itself.
        let probe = volume.appending(path: "probe"), renamed = volume.appending(path: "renamed probe")
        try write("probe", to: probe)
        let status = renamex_np(probe.path, renamed.path, UInt32(RENAME_EXCL))
        let code = errno
        if format != "ExFAT", status == 0 {
            try write("another", to: probe)
            let secondStatus = renamex_np(probe.path, renamed.path, UInt32(RENAME_EXCL))
            let secondCode = errno
            #expect(secondStatus == -1 && secondCode == EEXIST, "returned \(secondStatus), errno \(secondCode)")
            #expect(try read(renamed) == "probe" && read(probe) == "another")
        } else {
            #expect(status == -1 && code == ENOTSUP, "\(format): returned \(status), errno \(code)")
        }

        let plan = RenamePlan(items: [
            .init(id: 0, source: a, newName: "b.txt"),
            .init(id: 1, source: b, newName: "a.txt"),
        ])
        let entry = try Renamer.apply(plan)
        #expect(try read(a) == "B" && read(b) == "A")
        let (redo, failures) = Undo.reverse(entry)
        #expect(failures.isEmpty)
        #expect(try read(a) == "A" && read(b) == "B")
        #expect(Undo.undo(try #require(redo)).isEmpty)
        #expect(try read(a) == "B" && read(b) == "A")

        let c = volume.appending(path: "c.txt")
        try write("C", to: c)
        #expect(throws: (any Error).self) { try BatchMove.apply([(a, c)]) }
        #expect(try read(a) == "B" && read(c) == "C")
    }

    private func withVolume(_ format: String, run: (URL) throws -> Void) throws {
        let fixture = try Fixture()
        let volume = try fixture.folder("Mount").resolvingSymlinksInPath()
        let image = fixture.root.appending(path: "Drive.dmg")
        let name = "FT" + UUID().uuidString.prefix(8)
        let device: String
        do {
            try hdiutil(["create", "-quiet", "-size", "32m", "-fs", format, "-volname", name, image.path])
            // Its first line starts with the whole disk: "/dev/disk4  FDisk_partition_scheme".
            let attached = try hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path])
            let disk = attached.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("/dev/disk") }
            device = String(try #require(disk, "hdiutil attach named no disk: \(attached)"))
        } catch {
            try Test.cancel("Couldn’t create or mount the \(format) test disk image: \(error)")
        }
        // Detach before Fixture removes the mount point and deletes the disk image. By device: on
        // GitHub's Macs a detach has failed with nothing left at the mount point.
        defer { detach(device) }
        // attach can return before the volume is in place (seen on GitHub's Macs). Until then,
        // files written here would land in the folder underneath it.
        let deadline = ContinuousClock.now + .seconds(20)
        while try !isMounted(volume) {
            try #require(ContinuousClock.now < deadline, "The \(format) disk image never appeared at its mount point")
            usleep(50_000)
        }
        try run(volume)
    }

    /// A failed detach matters only if it leaves the disk attached.
    private func detach(_ device: String) {
        var errors: [String] = []
        for options in [[], ["-force"]] {
            do {
                try hdiutil(["detach", device] + options)
                return
            } catch {
                errors.append(error.localizedDescription)
                if !FileManager.default.fileExists(atPath: device) { return }
            }
        }
        Issue.record("\(device) is still attached: \(errors.joined(separator: "; "))")
    }

    private func isMounted(_ volume: URL) throws -> Bool {
        var info = statfs()
        guard statfs(volume.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let type = withUnsafeBytes(of: &info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ["exfat", "msdos"].contains(type)
    }

    @discardableResult
    private func hdiutil(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "hdiutil", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text
    }

    private func write(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }
}
