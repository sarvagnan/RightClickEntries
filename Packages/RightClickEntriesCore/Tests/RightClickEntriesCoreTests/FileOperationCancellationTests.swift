import Darwin
import Foundation
import Testing
@testable import RightClickEntriesCore

struct FileOperationCancellationTests {
    @Test func stoppingTransferVerificationPreservesCompletedWork() throws {
        let f = try Fixture()
        let completed = try f.file("Source/first.txt", "completed")
        let input = try f.file("Source/Folder/payload.bin", "")
        let data = Data(repeating: 42, count: 3 * Checksum.chunkSize)
        try data.write(to: input)
        try f.file("Destination/existing.txt", "original")
        let source = input.deletingLastPathComponent()
        let destination = f.root.appending(path: "Destination")
        var plan = try Transfer.plan([completed, source], into: destination, mode: .copy)
        plan.verify = true

        let stop = try ChecksumStopProbe(under: destination, named: input.lastPathComponent)
        let partial: PartialFailure
        do {
            _ = try Transfer.apply(plan, isCancelled: { stop.isRequested() })
            Issue.record("Expected transfer verification to stop")
            return
        } catch let failure as PartialFailure {
            partial = failure
        }
        #expect(stop.requested)
        #expect(partial.underlying is CancellationError)
        #expect(partial.entry.steps == [.created(path: PathFormat.posixPath(destination.appending(path: "first.txt")))])
        #expect(try names(in: destination) == ["existing.txt", "first.txt"])
        #expect(try String(contentsOf: destination.appending(path: "existing.txt"), encoding: .utf8) == "original")
        #expect(try String(contentsOf: destination.appending(path: "first.txt"), encoding: .utf8) == "completed")
        #expect(try Data(contentsOf: input) == data)

        let pending = try #require(partial.transferRetry)
        #expect(pending.items.map(\.source) == [plan.items[1].source])
        let retried = try Transfer.apply(pending)
        #expect(retried.entry.steps.count == 1)
        #expect(try names(in: destination) == ["Folder", "existing.txt", "first.txt"])
        #expect(try Data(contentsOf: destination.appending(path: "Folder/payload.bin")) == data)
    }

    @Test func stoppingAFolderChecksumSurfacesCancellation() throws {
        let f = try Fixture()
        let left = try f.folder("Left")
        let right = try f.folder("Right")
        let options = CompareOptions(compareContents: true)
        let data = Data(repeating: 42, count: 3 * Checksum.chunkSize)
        for root in [left, right] {
            try data.write(to: root.appending(path: "payload.bin"))
        }

        let stop = try ChecksumStopProbe(under: right, named: "payload.bin")
        #expect(throws: CancellationError.self) {
            try FolderCompare.diff(left: left, right: right, options: options, isCancelled: { stop.isRequested() })
        }
        #expect(stop.requested)
        #expect(try FolderCompare.diff(left: left, right: right, options: options).map(\.kind) == [.same])
    }

    @Test func stoppingZIPStagingDiscardsTheFirstCopyAndNeverStartsTheSecond() throws {
        let f = try Fixture()
        let first = try f.file("first.txt", "first")
        let second = try f.file("second.txt", "second")
        let original = try f.file("Archive.zip", "existing")
        let files = ZIPStagingFiles()

        #expect(throws: CancellationError.self) {
            try Archiver.compress([first, second], format: .zip, fileManager: files, isCancelled: { files.copies > 0 })
        }
        #expect(files.copies == 1)
        #expect(try names(in: f.root) == ["Archive.zip", "first.txt", "second.txt"])
        #expect(try String(contentsOf: original, encoding: .utf8) == "existing")
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "second")
    }

    private func names(in url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: PathFormat.posixPath(url)).sorted()
    }
}

/// Requests Stop while a real checksum handle has more data to read, without a timer or
/// assumptions about how many times the surrounding operation polls Stop.
private final class ChecksumStopProbe: @unchecked Sendable {
    let rootPath: String
    let name: String
    private(set) var requested = false

    init(under root: URL, named name: String) throws {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard realpath(PathFormat.posixPath(root), &path) != nil else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        rootPath = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + "/"
        self.name = name
    }

    func isRequested() -> Bool {
        if requested { return true }
        let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in descriptors {
            guard let fd = Int32(descriptor), fd > STDERR_FILENO, fcntl(fd, F_GETPATH, &path) == 0 else { continue }
            // The staged file is open for writing during copyfile and for reading during verification.
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, flags & O_ACCMODE == O_RDONLY else { continue }
            let openPath = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if openPath.hasPrefix(rootPath), openPath.hasSuffix("/" + name),
               lseek(fd, 0, SEEK_CUR) == Checksum.chunkSize {
                requested = true
                break
            }
        }
        return requested
    }
}

private final class ZIPStagingFiles: FileManager, @unchecked Sendable {
    private(set) var copies = 0

    override func copyItem(at source: URL, to destination: URL) throws {
        try super.copyItem(at: source, to: destination)
        copies += 1
    }
}
