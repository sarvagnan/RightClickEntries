import Darwin
import Foundation

/// One item in a folder tree, keyed by its path relative to the root.
public struct FolderEntry: Equatable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date
    fileprivate var type: mode_t
}

public enum DiffKind: String, Sendable, CaseIterable {
    case leftOnly, rightOnly, leftNewer, rightNewer, different, same

    public var title: String {
        switch self {
        case .leftOnly: "Only on the left"
        case .rightOnly: "Only on the right"
        case .leftNewer: "Newer on the left"
        case .rightNewer: "Newer on the right"
        case .different: "Different, same date"
        case .same: "Same"
        }
    }

    /// The title in title case, for a segment of the filter control.
    public var segmentTitle: String {
        switch self {
        case .leftOnly: "Only on Left"
        case .rightOnly: "Only on Right"
        case .leftNewer: "Newer on Left"
        case .rightNewer: "Newer on Right"
        case .different: "Different"
        case .same: "Same"
        }
    }
}

// lstat preserves the identity of symbolic links and dangling links.
struct FileSnapshot: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let type: mode_t
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    static func read(_ url: URL) throws -> Self? {
        var info = stat()
        if lstat(url.path(percentEncoded: false), &info) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
        }
        return Self(device: info.st_dev, inode: info.st_ino, type: info.st_mode & S_IFMT, size: info.st_size,
                    modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                    changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }
}

public struct DiffItem: Equatable, Identifiable, Sendable {
    public var path: String
    public var kind: DiffKind
    public var left: FolderEntry?
    public var right: FolderEntry?
    public var id: String { path }
}

public struct CompareOptions: Equatable, Sendable {
    /// Names to skip, as shell patterns (`*.tmp`, `node_modules`, `.DS_Store`).
    public var excludes: [String]
    /// Hash same-size files instead of trusting modification dates.
    public var compareContents: Bool
    public var includeHidden: Bool
    /// Dates this close count as equal (FAT and network volumes round to 2 seconds).
    public var dateTolerance: TimeInterval

    public init(excludes: [String] = [".DS_Store", ".localized", "Icon\r"], compareContents: Bool = false,
                includeHidden: Bool = true, dateTolerance: TimeInterval = 2) {
        self.excludes = excludes
        self.compareContents = compareContents
        self.includeHidden = includeHidden
        self.dateTolerance = dateTolerance
    }
}

public enum FolderCompare {
    public static func scan(_ root: URL, options: CompareOptions = .init(),
                            isCancelled: () -> Bool = { false }) throws -> [String: FolderEntry] {
        try scanResolved(comparedDirectory(root), options: options, isCancelled: isCancelled)
    }

    private static func scanResolved(_ root: URL, options: CompareOptions,
                                     isCancelled: () -> Bool) throws -> [String: FolderEntry] {
        if isCancelled() { throw CancellationError() }
        var enumeratorOptions: FileManager.DirectoryEnumerationOptions = []
        if !options.includeHidden { enumeratorOptions.insert(.skipsHiddenFiles) }
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [],
                                                              options: enumeratorOptions, errorHandler: { _, error in
            enumerationError = error
            return false
        }) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: root.path])
        }
        let prefix = relativePrefix(under: root)
        var entries: [String: FolderEntry] = [:]
        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { throw CancellationError() }
            guard let relative = relativePath(of: url, prefix: prefix) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard let snapshot = try FileSnapshot.read(url) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
            }
            let isDirectory = snapshot.type == S_IFDIR
            if isExcluded(url.lastPathComponent, options.excludes) {
                if isDirectory { enumerator.skipDescendants() }
                continue
            }
            let modified = Date(timeIntervalSince1970: Double(snapshot.modifiedSeconds) + Double(snapshot.modifiedNanoseconds) / 1e9)
            entries[relative] = FolderEntry(path: relative, isDirectory: isDirectory, size: snapshot.size,
                                            modified: modified, type: snapshot.type)
        }
        if let enumerationError { throw enumerationError }
        if isCancelled() { throw CancellationError() }
        return entries
    }

    // Match FileManager's physical spelling (for example, /private/tmp).
    // Foundation's URL standardization can shorten that prefix only for reachable entries.
    static func resolvedDirectory(_ root: URL) throws -> URL {
        let path = root.path(percentEncoded: false)
        guard let resolved = realpath(path, nil) else {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
        }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    /// The folder at `root`, resolved; an error if it's gone or isn't a folder.
    private static func comparedDirectory(_ root: URL) throws -> URL {
        let url = try resolvedDirectory(root)
        guard try FileSnapshot.read(url)?.type == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        return url
    }

    static func relativePrefix(under root: URL) -> String {
        let path = root.path(percentEncoded: false)
        return path.hasSuffix("/") ? path : path + "/"
    }

    static func relativePath(of url: URL, prefix: String) -> String? {
        let path = url.path(percentEncoded: false).utf8
        guard path.starts(with: prefix.utf8) else { return nil }
        let relative = path.dropFirst(prefix.utf8.count)
        let name = relative.last == UInt8(ascii: "/") ? relative.dropLast() : relative
        guard !name.isEmpty else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    static func isExcluded(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, 0) == 0 }
    }

    /// Compares two trees. An item only on one side is reported once, without its contents.
    public static func diff(left: URL, right: URL, options: CompareOptions = .init(),
                            isCancelled: () -> Bool = { false }) throws -> [DiffItem] {
        let leftRoot = try comparedDirectory(left)
        let rightRoot = try comparedDirectory(right)
        let leftEntries = try scanResolved(leftRoot, options: options, isCancelled: isCancelled)
        let rightEntries = try scanResolved(rightRoot, options: options, isCancelled: isCancelled)
        var items: [DiffItem] = []
        var skippedPrefixes: [String] = []
        for path in Set(leftEntries.keys).union(rightEntries.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            if isCancelled() { throw CancellationError() }
            if skippedPrefixes.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            let l = leftEntries[path]
            let r = rightEntries[path]
            switch (l, r) {
            case let (l?, nil):
                items.append(DiffItem(path: path, kind: .leftOnly, left: l))
                if l.isDirectory { skippedPrefixes.append(path) }
            case let (nil, r?):
                items.append(DiffItem(path: path, kind: .rightOnly, right: r))
                if r.isDirectory { skippedPrefixes.append(path) }
            case let (l?, r?):
                if l.isDirectory, r.isDirectory { continue }  // folders themselves aren’t compared
                if l.type != r.type {
                    items.append(DiffItem(path: path, kind: .different, left: l, right: r))
                    if l.isDirectory || r.isDirectory { skippedPrefixes.append(path) }
                    continue
                }
                let kind = try compare(l, r, left: leftRoot, right: rightRoot, options: options,
                                       isCancelled: isCancelled)
                items.append(DiffItem(path: path, kind: kind, left: l, right: r))
            case (nil, nil):
                break
            }
        }
        return items
    }

    static func compare(_ l: FolderEntry, _ r: FolderEntry, left: URL, right: URL, options: CompareOptions,
                        isCancelled: () -> Bool) throws -> DiffKind {
        let sameDate = abs(l.modified.timeIntervalSince(r.modified)) <= options.dateTolerance
        if l.type == S_IFLNK {
            let fm = FileManager.default
            let a = try fm.destinationOfSymbolicLink(atPath: left.appending(path: l.path).path)
            let b = try fm.destinationOfSymbolicLink(atPath: right.appending(path: r.path).path)
            if a == b { return .same }
        } else if l.size == r.size {
            if sameDate, !options.compareContents { return .same }
            // Only hash regular files. Reading a FIFO could block indefinitely.
            if options.compareContents, l.type == S_IFREG {
                do {
                    let a = try Checksum.compute(left.appending(path: l.path), algorithms: [.sha256], isCancelled: isCancelled)
                    let b = try Checksum.compute(right.appending(path: r.path), algorithms: [.sha256], isCancelled: isCancelled)
                    if a == b { return .same }
                } catch is Checksum.Cancelled {
                    throw CancellationError()
                }
            }
        }
        if sameDate { return .different }
        return l.modified > r.modified ? .leftNewer : .rightNewer
    }
}

/// External file-compare tools, found by where they’re installed.
public enum CompareTool: String, CaseIterable, Codable, Sendable {
    case fileMerge, kaleidoscope, bbedit, vscode, beyondCompare

    public var title: String {
        switch self {
        case .fileMerge: "FileMerge"
        case .kaleidoscope: "Kaleidoscope"
        case .bbedit: "BBEdit"
        case .vscode: "Visual Studio Code"
        case .beyondCompare: "Beyond Compare"
        }
    }

    var candidates: [String] {
        switch self {
        case .fileMerge: ["/usr/bin/opendiff"]
        case .kaleidoscope: ["/usr/local/bin/ksdiff", "/opt/homebrew/bin/ksdiff",
                             "/Applications/Kaleidoscope.app/Contents/MacOS/ksdiff"]
        case .bbedit: ["/usr/local/bin/bbdiff", "/opt/homebrew/bin/bbdiff"]
        case .vscode: ["/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
                       "/usr/local/bin/code", "/opt/homebrew/bin/code"]
        case .beyondCompare: ["/usr/local/bin/bcomp", "/Applications/Beyond Compare.app/Contents/MacOS/bcomp"]
        }
    }

    /// FileMerge’s `opendiff` is a stub until Xcode is installed, so check for Xcode too.
    public var executable: String? {
        if self == .fileMerge, !FileManager.default.fileExists(atPath: "/Applications/Xcode.app")
            && (try? FileManager.default.contentsOfDirectory(atPath: "/Applications"))?.contains(where: { $0.hasPrefix("Xcode") }) != true {
            return nil
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// None in the App Store edition: its sandbox can't start command-line compare tools.
    public static var installed: [CompareTool] { Edition.isAppStore ? [] : allCases.filter { $0.executable != nil } }

    public func command(_ a: URL, _ b: URL) -> ArchiveCommand? {
        guard let executable else { return nil }
        let paths = [PathFormat.posixPath(a), PathFormat.posixPath(b)]
        let arguments = self == .vscode ? ["--diff"] + paths : paths
        return ArchiveCommand(executable: executable, arguments: arguments)
    }
}
