import Darwin
import Foundation

/// Owns an output directory on the destination volume until the result is ready to publish.
struct StagedOutput {
    let directory: URL
    let file: URL

    init(for destination: URL) throws {
        directory = destination.deletingLastPathComponent()
            .appending(path: ".ft-output-\(UUID().uuidString)", directoryHint: .isDirectory)
        file = directory.appending(path: destination.lastPathComponent)
        guard mkdir(directory.path(percentEncoded: false), 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A destination may have appeared while the output was being written.
    func publish(to destination: URL) throws {
        try Self.publish(from: file, to: destination)
    }

    static func publish(from source: URL, to destination: URL) throws {
        let from = source.path(percentEncoded: false)
        let to = destination.path(percentEncoded: false)
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

        // exFAT and FAT don't support exclusive rename. Check for dangling links too.
        guard try FileSnapshot.read(destination) == nil else { throw POSIXError(.EEXIST) }
        guard rename(from, to) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func cleanUp(fileManager: FileManager) {
        try? fileManager.removeItem(at: directory)
    }
}
