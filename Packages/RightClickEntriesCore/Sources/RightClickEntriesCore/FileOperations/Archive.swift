import Darwin
import Dispatch
import Foundation
import os

public enum ArchiveFormat: String, Codable, CaseIterable, Sendable {
    case zip, tarGz, tarBz2, tarXz, tar, sevenZip

    public var title: String {
        switch self {
        case .zip: "ZIP"
        case .tarGz: "TAR.GZ"
        case .tarBz2: "TAR.BZ2"
        case .tarXz: "TAR.XZ"
        case .tar: "TAR"
        case .sevenZip: "7z"
        }
    }

    public var fileExtension: String {
        switch self {
        case .zip: "zip"
        case .tarGz: "tar.gz"
        case .tarBz2: "tar.bz2"
        case .tarXz: "tar.xz"
        case .tar: "tar"
        case .sevenZip: "7z"
        }
    }

    /// Needs the 7-Zip command-line tool (`7zz`).
    public var needsSevenZip: Bool { self == .sevenZip }
}

/// A process to run: kept as data so the command lines can be tested.
public struct ArchiveCommand: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var directory: URL?
    public var environment: [String: String] = [:]

    public init(executable: String, arguments: [String], directory: URL? = nil, environment: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.directory = directory
        self.environment = environment
    }
}

public struct ArchiveError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

public enum Archiver {
    /// Extensions treated as archives (a script can require them), longest first so ".tar.gz" wins over ".gz".
    public static let archiveExtensions = [
        "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tgz", "tbz", "tbz2", "txz",
        "zip", "tar", "7z", "rar", "xar", "cpio", "iso", "cab", "gz", "bz2", "xz", "lha", "lzh",
    ]

    public static func isArchive(_ url: URL) -> Bool {
        archiveExtension(of: url.lastPathComponent) != nil
    }

    private static let singleArchiveExtensions: Set<String> = [
        "tgz", "tbz", "tbz2", "txz", "zip", "tar", "7z", "rar",
        "xar", "cpio", "iso", "cab", "gz", "bz2", "xz", "lha", "lzh",
    ]

    private static let compoundTarExtensions: [String: String] = [
        "gz": "tar.gz",
        "bz2": "tar.bz2",
        "xz": "tar.xz",
        "zst": "tar.zst",
    ]

    static func archiveExtension(of name: String) -> String? {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: 0x2E), dot > utf8.startIndex else { return nil }
        let extStart = utf8.index(after: dot)
        let extLen = utf8.distance(from: extStart, to: utf8.endIndex)
        guard extLen >= 2, extLen <= 4 else { return nil }

        var lowerBytes = (UInt8(0), UInt8(0), UInt8(0), UInt8(0))
        var idx = extStart
        for offset in 0..<extLen {
            let byte = utf8[idx]
            guard byte < 0x80 else { return nil }
            let lower = byte >= 0x41 && byte <= 0x5A ? byte &+ 0x20 : byte
            switch offset {
            case 0: lowerBytes.0 = lower
            case 1: lowerBytes.1 = lower
            case 2: lowerBytes.2 = lower
            default: lowerBytes.3 = lower
            }
            idx = utf8.index(after: idx)
        }
        let ext = withUnsafeBytes(of: lowerBytes) { raw in
            String(decoding: raw.prefix(extLen), as: UTF8.self)
        }

        if let compound = compoundTarExtensions[ext],
           utf8.distance(from: utf8.startIndex, to: dot) > 4 {
            let rIdx = utf8.index(before: dot)
            let aIdx = utf8.index(before: rIdx)
            let tIdx = utf8.index(before: aIdx)
            let tarDot = utf8.index(before: tIdx)
            if utf8[tarDot] == 0x2E,
               (utf8[tIdx] | 0x20) == 0x74,
               (utf8[aIdx] | 0x20) == 0x61,
               (utf8[rIdx] | 0x20) == 0x72 {
                return compound
            }
        }
        return singleArchiveExtensions.contains(ext) ? ext : nil
    }

    /// `7zz` bundled in the app, or installed with Homebrew (`brew install sevenzip`).
    /// The App Store edition uses only a bundled copy: it can't rely on other installed tools.
    public static func sevenZipPath(bundle: Bundle = .main) -> String? {
        let installed = Edition.isAppStore ? [] : ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"]
        let candidates = [bundle.url(forResource: "7zz", withExtension: nil)?.path(percentEncoded: false)].compactMap { $0 } + installed
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Where a new archive goes: next to the first item, "name.zip" for one item and
    /// "Archive.zip" for several, numbered if taken.
    public static func outputURL(for items: [URL], format: ArchiveFormat, fileManager: FileManager = .default) -> URL {
        let first = URL(filePath: PathFormat.posixPath(items[0]))
        let folder = first.deletingLastPathComponent()
        let base = items.count == 1 ? first.lastPathComponent : "Archive"
        let name = uniqueArchiveName(base, ext: format.fileExtension, in: folder, fileManager: fileManager)
        return folder.appending(path: name)
    }

    static func uniqueArchiveName(_ base: String, ext: String, in folder: URL, fileManager: FileManager) -> String {
        var candidate = "\(base).\(ext)"
        var number = 2
        if fileManager === FileManager.default {
            let folderPath = folder.path(percentEncoded: false)
            let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
            var info = stat()
            while lstat(prefix + candidate, &info) == 0 {
                candidate = "\(base) \(number).\(ext)"
                number += 1
            }
            return candidate
        }
        while (try? fileManager.attributesOfItem(atPath: folder.appending(path: candidate).path(percentEncoded: false))) != nil {
            candidate = "\(base) \(number).\(ext)"
            number += 1
        }
        return candidate
    }

    // MARK: Commands

    /// `staging` is a folder holding (clones of) the items, used when ZIP gets several items.
    public static func compressCommand(_ items: [URL], format: ArchiveFormat, output: URL, password: String? = nil,
                                       sevenZip: String? = sevenZipPath(), staging: URL? = nil) throws -> ArchiveCommand {
        let paths = items.map { PathFormat.posixPath($0) }
        switch format {
        case .zip:
            if let staging {
                return ArchiveCommand(executable: "/usr/bin/ditto",
                                      arguments: ["-c", "-k", "--sequesterRsrc", PathFormat.posixPath(staging), output.path(percentEncoded: false)])
            }
            guard paths.count == 1 else { throw ArchiveError("Several items need a staging folder.") }
            // --keepParent puts a folder inside the zip as itself; for a file it would add the
            // file’s parent folder too, so files go in without it.
            let isDirectory = (try? URL(filePath: paths[0]).resourceValues(forKeys: [.isDirectoryKey]).isDirectory)
                ?? items[0].hasDirectoryPath
            return ArchiveCommand(executable: "/usr/bin/ditto",
                                  arguments: ["-c", "-k", "--sequesterRsrc"] + (isDirectory ? ["--keepParent"] : [])
                                      + [paths[0], output.path(percentEncoded: false)])
        case .tarGz, .tarBz2, .tarXz, .tar:
            let compression = [ArchiveFormat.tarGz: "-z", .tarBz2: "-j", .tarXz: "-J"][format]
            var arguments = ["-c"] + (compression.map { [$0] } ?? [])
            if format == .tarXz { arguments += ["--options", "xz:threads=0"] }
            arguments += ["--no-mac-metadata", "-f", output.path(percentEncoded: false)]
            // -C before each item, so items from different folders keep only their own names.
            for path in paths {
                arguments += ["-C", (path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent]
            }
            return ArchiveCommand(executable: "/usr/bin/bsdtar", arguments: arguments)
        case .sevenZip:
            guard let sevenZip else { throw ArchiveError("7z needs 7-Zip. Install it with: brew install sevenzip") }
            var arguments = ["a", "-t7z", "-y", output.path(percentEncoded: false)]
            if let password, !password.isEmpty { arguments += ["-p\(password)", "-mhe=on"] }
            // 7-Zip stores paths relative to the working directory.
            let folder = (paths[0] as NSString).deletingLastPathComponent
            guard paths.allSatisfy({ ($0 as NSString).deletingLastPathComponent == folder }) else {
                throw ArchiveError("7z archives need items from a single folder.")
            }
            arguments += ["--"] + paths.map { ($0 as NSString).lastPathComponent }
            return ArchiveCommand(executable: sevenZip, arguments: arguments, directory: URL(filePath: folder, directoryHint: .isDirectory))
        }
    }

    // MARK: Running

    /// Runs a command; throws with its error output if it fails. Polls `isCancelled` and
    /// terminates the process when it returns true.
    public static func run(_ command: ArchiveCommand, isCancelled: @Sendable () -> Bool = { false }) throws {
        let process = Process()
        process.executableURL = URL(filePath: command.executable)
        process.arguments = command.arguments
        if let directory = command.directory { process.currentDirectoryURL = directory }
        if !command.environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(command.environment) { $1 }
        }
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        if isCancelled() { throw CancellationError() }
        try process.run()
        // Drain stderr while it runs, so a chatty tool can’t fill the pipe and stall.
        let collected = ErrorCollector(errors.fileHandleForReading)
        while true {
            if isCancelled() {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            if terminated.wait(timeout: .now() + .milliseconds(50)) == .success {
                break
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = collected.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ArchiveError(message.isEmpty ? "\(URL(filePath: command.executable).lastPathComponent) failed (\(process.terminationStatus))." : message)
        }
    }

    public static func compressAsync(_ items: [URL], format: ArchiveFormat, password: String? = nil,
                                     sevenZip: String? = sevenZipPath(),
                                     isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> (URL, JournalEntry) {
        try await runCancellable(isCancelled: isCancelled) { isCancelled in
            try compress(items, format: format, password: password, sevenZip: sevenZip, isCancelled: isCancelled)
        }
    }

    private static func runCancellable<Value: Sendable>(
        isCancelled: @escaping @Sendable () -> Bool,
        work: @escaping @Sendable (@Sendable () -> Bool) throws -> Value
    ) async throws -> Value {
        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await SubprocessWork.run {
                try work { taskCancelled.withLock { $0 } || isCancelled() }
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
    }

    /// Creates the archive and returns the journal entry. A failed or cancelled run leaves no
    /// partial archive behind.
    public static func compress(_ items: [URL], format: ArchiveFormat, password: String? = nil,
                                sevenZip: String? = sevenZipPath(), fileManager: FileManager = .default,
                                isCancelled: @Sendable () -> Bool = { false }) throws -> (URL, JournalEntry) {
        guard !items.isEmpty else { throw ArchiveError("Nothing to compress.") }
        if isCancelled() { throw CancellationError() }
        let output = outputURL(for: items, format: format, fileManager: fileManager)
        let staged = try StagedOutput(for: output)
        defer { staged.cleanUp(fileManager: fileManager) }

        var staging: URL?
        if format == .zip, items.count > 1 {
            // ditto zips one folder; stage the items together, checking Stop between copies.
            let folder = staged.directory.appending(path: "Archive", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
            staging = folder
            for item in items {
                if isCancelled() { throw CancellationError() }
                let source = URL(filePath: PathFormat.posixPath(item))
                try fileManager.copyItem(at: source, to: folder.appending(path: source.lastPathComponent))
            }
        }
        let command = try compressCommand(items, format: format, output: staged.file, password: password,
                                          sevenZip: sevenZip, staging: staging)
        if isCancelled() { throw CancellationError() }
        try run(command, isCancelled: isCancelled)
        if isCancelled() { throw CancellationError() }
        try staged.publish(to: output)
        let title = "Compress \(items.count == 1 ? items[0].lastPathComponent : "\(items.count) Items")"
        return (output, JournalEntry(title: title, steps: [.created(path: output.path(percentEncoded: false))]))
    }
}

/// Reads a pipe on a background thread until it closes.
private final class ErrorCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let done = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let all = handle.readDataToEndOfFile()
            lock.withLock { data = all }
            done.signal()
        }
    }

    var text: String {
        _ = done.wait(timeout: .now() + 2)
        return lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}
