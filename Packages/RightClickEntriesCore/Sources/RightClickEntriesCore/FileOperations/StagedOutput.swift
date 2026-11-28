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

    /// Move the approved replacement to the Trash only when its new contents are ready.
    static func publishReplacing(from source: URL, to destination: URL, fileManager: FileManager,
                                 steps: inout [UndoStep], didRestore: () -> Void = {}) throws {
        var trashed: NSURL?
        let original = PathFormat.posixPath(destination)
        func undoStep(for saved: URL) -> UndoStep {
            .trashed(original: original, trashedAt: PathFormat.posixPath(saved), requireVacant: true)
        }
        do {
            try fileManager.trashItem(at: destination, resultingItemURL: &trashed)
            guard let saved = trashed as URL? else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: original])
            }
            try publish(from: source, to: destination)
            steps.append(undoStep(for: saved))
        } catch {
            if let saved = trashed as URL? {
                do {
                    guard try FileSnapshot.read(destination) == nil else { throw POSIXError(.EEXIST) }
                    try fileManager.moveItem(at: saved, to: destination)
                    didRestore()
                } catch {
                    // If the destination is occupied or inaccessible, keep the original in the
                    // Trash and let Undo retry the restore without touching a late arrival.
                    steps.append(undoStep(for: saved))
                }
            }
            throw error
        }
    }

    func cleanUp(fileManager: FileManager) {
        try? fileManager.removeItem(at: directory)
    }
}
