import Darwin
import Foundation
import Synchronization
import Testing
@testable import RightClickEntriesCore

struct FileOperationCancellationTests {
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
        let copies = files.copies

        #expect(throws: CancellationError.self) {
            try Archiver.compress([first, second], format: .zip, fileManager: files, isCancelled: { copies.count > 0 })
        }
        #expect(copies.count == 1)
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

/// Counts finished copies. Separate from the file manager, which can't be Sendable, so the
/// Stop check can read it.
private final class CopyCounter: Sendable {
    private let copies = Mutex(0)
    var count: Int { copies.withLock { $0 } }
    func add() { copies.withLock { $0 += 1 } }
}

private final class ZIPStagingFiles: FileManager {
    let copies = CopyCounter()

    override func copyItem(at source: URL, to destination: URL) throws {
        try super.copyItem(at: source, to: destination)
        copies.add()
    }
}
