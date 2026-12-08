import Foundation
import XCTest
@testable import RightClickEntriesCore

final class StagedOutputVolumeTests: XCTestCase {
    func testExFATPublish() throws { try checkPublish(on: "ExFAT") }
    func testFATPublish() throws { try checkPublish(on: "MS-DOS") }
    func testExFATCompress() throws { try checkCompress(on: "ExFAT") }
    func testFATCompress() throws { try checkCompress(on: "MS-DOS") }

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

    private func checkCompress(on format: String) throws {
        try withVolume(format) { _, volume in
            let target = volume.appending(path: "item.txt")
            try write("contents", to: target)
            let (archive, _) = try Archiver.compress([target], format: .zip)
            XCTAssertEqual(archive.deletingLastPathComponent().path, target.deletingLastPathComponent().path)
            let unpacked = try Unpack.archive(archive, into: "Unpacked")
            XCTAssertEqual(try read(unpacked.appending(path: "item.txt")), "contents")
        }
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
