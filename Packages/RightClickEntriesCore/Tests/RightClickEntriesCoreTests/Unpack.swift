import Foundation

@testable import RightClickEntriesCore

/// Unpacks an archive into a new folder next to it, to check what Compress wrote.
enum Unpack {
    static func archive(_ archive: URL, into name: String, password: String? = nil) throws -> URL {
        let folder = archive.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let path = archive.path(percentEncoded: false)
        let destination = folder.path(percentEncoded: false)
        let lower = archive.lastPathComponent.lowercased()
        let command: ArchiveCommand
        if let sevenZip = Archiver.sevenZipPath(), lower.hasSuffix(".7z") || password != nil {
            command = ArchiveCommand(
                executable: sevenZip, arguments: ["x", "-y", "-o" + destination, "-p" + (password ?? ""), "--", path])
        } else if lower.hasSuffix(".zip") {
            command = ArchiveCommand(executable: "/usr/bin/ditto", arguments: ["-x", "-k", path, destination])
        } else {
            command = ArchiveCommand(executable: "/usr/bin/bsdtar", arguments: ["-x", "-f", path, "-C", destination])
        }
        try Archiver.run(command)
        return folder
    }
}
