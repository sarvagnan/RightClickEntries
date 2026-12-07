import Foundation
import XCTest
@testable import RightClickEntriesCore

final class StagedOutputVolumeTests: XCTestCase {
    func testExFATPublish() throws { try checkPublish(on: "ExFAT") }
    func testFATPublish() throws { try checkPublish(on: "MS-DOS") }
    func testExFATTransfer() throws { try checkTransfer(on: "ExFAT") }
    func testFATTransfer() throws { try checkTransfer(on: "MS-DOS") }
    func testExFATSyncAndCompress() throws { try checkSyncAndCompress(on: "ExFAT") }
    func testFATSyncAndCompress() throws { try checkSyncAndCompress(on: "MS-DOS") }
    func testExFATReplacementFailureRestoresOriginal() throws { try checkReplacementFailure(on: "ExFAT") }
    func testFATReplacementFailureRestoresOriginal() throws { try checkReplacementFailure(on: "MS-DOS") }

    private func checkPublish(on format: String) throws {
        try withVolume(format) { _, volume in
            let destination = volume.appending(path: "output")
            let output = try StagedOutput(for: destination)
            defer { output.cleanUp(fileManager: .default) }
            try write("staged", to: output.file)
            try write("late arrival", to: destination)
            XCTAssertThrowsError(try output.publish(to: destination)) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .EEXIST)
            }
            XCTAssertEqual(try read(destination), "late arrival")
            try FileManager.default.removeItem(at: destination)
            try output.publish(to: destination)
            XCTAssertEqual(try read(destination), "staged")
        }
    }

    private func checkTransfer(on format: String) throws {
        try withVolume(format) { fixture, volume in
            for mode in [TransferMode.copy, .move] {
                let source = try fixture.file("\(mode.rawValue).txt", "incoming")
                let target = volume.appending(path: source.lastPathComponent)
                try write("original data", to: target)
                var plan = try Transfer.plan([source], into: volume, mode: mode)
                plan.items[0].choice = .replace
                let entry = try Transfer.apply(plan).entry
                XCTAssertEqual(try read(target), "incoming")
                XCTAssertEqual(FileManager.default.fileExists(atPath: source.path), mode == .copy)
                try checkUndoAndRedo(entry, target: target)
                XCTAssertEqual(FileManager.default.fileExists(atPath: source.path), mode == .copy)
            }
        }
    }

    private func checkSyncAndCompress(on format: String) throws {
        try withVolume(format) { fixture, volume in
            let left = try fixture.folder("Left")
            let source = try fixture.file("Left/item.txt", "incoming")
            let right = volume.appending(path: "Right", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
            let target = right.appending(path: "item.txt")
            try write("original data", to: target)
            let actions = FolderCompare.plan(try FolderCompare.diff(left: left, right: right), direction: .mirrorLeftToRight)
            let entry = try FolderCompare.apply(actions, left: left, right: right)
            XCTAssertEqual(try read(target), "incoming")
            try checkUndoAndRedo(entry, target: target)
            let (archive, _) = try Archiver.compress([target], format: .zip)
            XCTAssertEqual(archive.deletingLastPathComponent().path, target.deletingLastPathComponent().path)
            let unpacked = try Unpack.archive(archive, into: "Unpacked")
            XCTAssertEqual(try read(unpacked.appending(path: "item.txt")), try read(source))
        }
    }

    private func checkReplacementFailure(on format: String) throws {
        try withVolume(format) { fixture, volume in
            let source = try fixture.file("Left/item.txt", "incoming")
            let left = source.deletingLastPathComponent()
            let right = volume.appending(path: "Right", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
            let target = right.appending(path: source.lastPathComponent)
            for mode in [TransferMode.copy, .move] {
                try write("original data", to: target)
                let files = RemoveStagedItemOnTrash()
                var plan = try Transfer.plan([source], into: right, mode: mode)
                plan.items[0].choice = .replace
                let failure = try checkFailedReplacement(at: target) { try Transfer.apply(plan, fileManager: files).entry }
                XCTAssertEqual(try read(source), "incoming")
                let retry = try Transfer.apply(XCTUnwrap(failure.transferRetry))
                XCTAssertEqual(try read(target), "incoming")
                XCTAssertTrue(Undo.undo(retry.entry).isEmpty)
                XCTAssertEqual(try read(target), "original data")
            }
            try write("original data", to: target)
            let files = RemoveStagedItemOnTrash()
            let actions = FolderCompare.plan(try FolderCompare.diff(left: left, right: right), direction: .mirrorLeftToRight)
            _ = try checkFailedReplacement(at: target) { try FolderCompare.apply(actions, left: left, right: right, fileManager: files) }
        }
    }

    private func checkFailedReplacement(at target: URL, apply: () throws -> JournalEntry) throws -> PartialFailure {
        var partialFailure: PartialFailure?
        XCTAssertThrowsError(try apply()) { error in
            guard let failure = error as? PartialFailure else { return XCTFail("Expected PartialFailure, got \(error)") }
            XCTAssertEqual((failure.underlying as? POSIXError)?.code, .ENOENT, "\(failure.underlying)")
            XCTAssertTrue(failure.entry.steps.isEmpty)
            partialFailure = failure
        }
        XCTAssertEqual(try read(target), "original data")
        return try XCTUnwrap(partialFailure)
    }

    private func checkUndoAndRedo(_ entry: JournalEntry, target: URL) throws {
        let undone = Undo.reverse(entry)
        XCTAssertTrue(undone.failures.isEmpty, "\(undone.failures)")
        XCTAssertEqual(try read(target), "original data")
        let redone = Undo.reverse(try XCTUnwrap(undone.redo))
        XCTAssertTrue(redone.failures.isEmpty, "\(redone.failures)")
        XCTAssertEqual(try read(target), "incoming")
    }

    private func withVolume(_ format: String, run: (Fixture, URL) throws -> Void) throws {
        let fixture = try Fixture()
        let volume = try fixture.folder("Mount").resolvingSymlinksInPath()
        let image = fixture.root.appending(path: "Drive.dmg")
        let name = "FT" + UUID().uuidString.prefix(8)
        do {
            try hdiutil(["create", "-quiet", "-size", "32m", "-fs", format, "-volname", name, image.path])
            try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path])
        } catch {
            throw XCTSkip("Couldn’t create or mount the \(format) test disk image: \(error)")
        }
        // Detach before Fixture removes the mount point and deletes the disk image.
        defer {
            do {
                try hdiutil(["detach", "-quiet", volume.path])
            } catch {
                XCTAssertNoThrow(try hdiutil(["detach", "-quiet", "-force", volume.path]))
            }
        }
        try run(fixture, volume)
    }

    private func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "hdiutil", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
    }

    private func write(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }
}

private final class RemoveStagedItemOnTrash: FileManager, @unchecked Sendable {
    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        try super.trashItem(at: url, resultingItemURL: resultingItemURL)
        let parent = url.deletingLastPathComponent()
        for item in try contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            where item.lastPathComponent.hasPrefix(".ft-output-") {
            try removeItem(at: item.appending(path: url.lastPathComponent))
        }
    }
}
