import Darwin
import Foundation

/// One item in a folder tree, keyed by its path relative to the root.
public struct FolderEntry: Equatable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date
    fileprivate var snapshot: FileSnapshot
    fileprivate var descendants: [String: FileSnapshot]?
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
struct FileSnapshot: Codable, Hashable, Sendable {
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

    func identifies(_ other: Self?) -> Bool {
        guard let other else { return false }
        return device == other.device && inode == other.inode && type == other.type
    }

    func matchesAfterRename(_ other: Self) -> Bool {
        identifies(other) && size == other.size &&
            modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

fileprivate struct ComparedRoot: Equatable, Sendable {
    let url: URL
    let identity: FileSnapshot

    init(_ root: URL) throws {
        url = try FolderCompare.resolvedDirectory(root)
        guard let snapshot = try FileSnapshot.read(url), snapshot.type == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        identity = snapshot
    }

    func matches(_ root: URL) throws -> Bool {
        let current: URL
        do {
            current = try FolderCompare.resolvedDirectory(root)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
        guard current == url else { return false }
        return try identity.identifies(FileSnapshot.read(current))
    }
}

public struct DiffItem: Equatable, Identifiable, Sendable {
    public var path: String
    public var kind: DiffKind
    public var left: FolderEntry?
    public var right: FolderEntry?
    fileprivate let leftRoot: ComparedRoot
    fileprivate let rightRoot: ComparedRoot
    public var id: String { path }
}

public enum SyncDirection: String, CaseIterable, Sendable {
    /// Copy new and changed items from left to right; nothing is deleted.
    case leftToRight
    case rightToLeft
    /// Make the right side match the left, including removing extras (to the Trash).
    case mirrorLeftToRight
    case mirrorRightToLeft
    /// Copy new items both ways; the newer copy wins. Nothing is deleted, because without a
    /// record of the last sync a missing file can’t be told apart from a deleted one.
    case twoWay

    public var title: String {
        switch self {
        case .leftToRight: "Update Right from Left"
        case .rightToLeft: "Update Left from Right"
        case .mirrorLeftToRight: "Mirror Left to Right"
        case .mirrorRightToLeft: "Mirror Right to Left"
        case .twoWay: "Two-Way (Newer Wins)"
        }
    }
}

public enum SyncOperation: String, Sendable {
    case copyToRight, copyToLeft, removeFromRight, removeFromLeft

    public var title: String {
        switch self {
        case .copyToRight: "Copy →"
        case .copyToLeft: "← Copy"
        case .removeFromRight: "Remove from right"
        case .removeFromLeft: "Remove from left"
        }
    }
}

public struct SyncAction: Equatable, Identifiable, Sendable {
    public var path: String
    public var operation: SyncOperation
    public var enabled = true
    fileprivate let comparison: DiffItem
    public var id: String { "\(operation.rawValue):\(path)" }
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
        let root = try ComparedRoot(root).url
        return try scanResolved(root, options: options, isCancelled: isCancelled)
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
                                            modified: modified, snapshot: snapshot)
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
        let leftRoot = try ComparedRoot(left)
        let rightRoot = try ComparedRoot(right)
        let leftEntries = try scanResolved(leftRoot.url, options: options, isCancelled: isCancelled)
        let rightEntries = try scanResolved(rightRoot.url, options: options, isCancelled: isCancelled)

        func compared(_ entry: FolderEntry, under root: ComparedRoot) throws -> FolderEntry {
            guard entry.isDirectory else { return entry }
            var entry = entry
            let url = root.url.appending(path: entry.path)
            // Whole-folder operations also affect excluded descendants, so validate those too.
            entry.descendants = try scanResolved(url, options: CompareOptions(excludes: []),
                                                 isCancelled: isCancelled).mapValues(\.snapshot)
            guard try FileSnapshot.read(url) == entry.snapshot else { throw Conflict(path: entry.path) }
            return entry
        }

        func item(_ path: String, _ kind: DiffKind, _ l: FolderEntry?, _ r: FolderEntry?) throws -> DiffItem {
            try DiffItem(path: path, kind: kind, left: l.map { try compared($0, under: leftRoot) },
                         right: r.map { try compared($0, under: rightRoot) }, leftRoot: leftRoot, rightRoot: rightRoot)
        }
        var items: [DiffItem] = []
        var skippedPrefixes: [String] = []
        for path in Set(leftEntries.keys).union(rightEntries.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            if isCancelled() { throw CancellationError() }
            if skippedPrefixes.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            let l = leftEntries[path]
            let r = rightEntries[path]
            switch (l, r) {
            case let (l?, nil):
                items.append(try item(path, .leftOnly, l, nil))
                if l.isDirectory { skippedPrefixes.append(path) }
            case let (nil, r?):
                items.append(try item(path, .rightOnly, nil, r))
                if r.isDirectory { skippedPrefixes.append(path) }
            case let (l?, r?):
                if l.isDirectory, r.isDirectory { continue }  // folders themselves aren’t compared
                if l.snapshot.type != r.snapshot.type {
                    items.append(try item(path, .different, l, r))
                    if l.isDirectory || r.isDirectory { skippedPrefixes.append(path) }
                    continue
                }
                let kind = try compare(l, r, left: leftRoot.url, right: rightRoot.url, options: options,
                                       isCancelled: isCancelled)
                items.append(try item(path, kind, l, r))
            case (nil, nil):
                break
            }
        }
        return items
    }

    static func compare(_ l: FolderEntry, _ r: FolderEntry, left: URL, right: URL, options: CompareOptions,
                        isCancelled: () -> Bool) throws -> DiffKind {
        let sameDate = abs(l.modified.timeIntervalSince(r.modified)) <= options.dateTolerance
        if l.snapshot.type == S_IFLNK {
            let fm = FileManager.default
            let a = try fm.destinationOfSymbolicLink(atPath: left.appending(path: l.path).path)
            let b = try fm.destinationOfSymbolicLink(atPath: right.appending(path: r.path).path)
            if a == b { return .same }
        } else if l.size == r.size {
            if sameDate, !options.compareContents { return .same }
            // Only hash regular files. Reading a FIFO could block indefinitely.
            if options.compareContents, l.snapshot.type == S_IFREG {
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

    // MARK: Sync

    /// What a direction would do. `.different` items (same date, different content) are left
    /// out of two-way syncs, because neither side is clearly newer; the window lists them.
    public static func plan(_ diff: [DiffItem], direction: SyncDirection) -> [SyncAction] {
        diff.compactMap { item -> SyncAction? in
            let operation: SyncOperation? = switch (direction, item.kind) {
            case (_, .same): nil
            case (.leftToRight, .leftOnly), (.leftToRight, .leftNewer), (.leftToRight, .different): .copyToRight
            case (.leftToRight, _): nil
            case (.rightToLeft, .rightOnly), (.rightToLeft, .rightNewer), (.rightToLeft, .different): .copyToLeft
            case (.rightToLeft, _): nil
            case (.mirrorLeftToRight, .rightOnly): .removeFromRight
            case (.mirrorLeftToRight, _): .copyToRight
            case (.mirrorRightToLeft, .leftOnly): .removeFromLeft
            case (.mirrorRightToLeft, _): .copyToLeft
            case (.twoWay, .leftOnly), (.twoWay, .leftNewer): .copyToRight
            case (.twoWay, .rightOnly), (.twoWay, .rightNewer): .copyToLeft
            case (.twoWay, .different): nil
            }
            return operation.map { SyncAction(path: item.path, operation: $0, comparison: item) }
        }
    }

    public struct Conflict: LocalizedError {
        public let path: String
        public var errorDescription: String? {
            "“\(path)” changed since the folders were compared. Review the refreshed comparison before syncing again."
        }
    }

    private static func validate(_ action: SyncAction, left: URL, right: URL, isCancelled: () -> Bool) throws {
        func check(_ root: URL, _ expectedRoot: ComparedRoot, _ expected: FolderEntry?) throws {
            guard try expectedRoot.matches(root) else { throw Conflict(path: action.path) }
            let url = expectedRoot.url.appending(path: action.path)
            let parent = url.deletingLastPathComponent()
            guard PathFormat.posixPath(parent) == PathFormat.posixPath(parent.resolvingSymlinksInPath()),
                  try FileSnapshot.read(parent)?.type == S_IFDIR,
                  try FileSnapshot.read(url) == expected?.snapshot else {
                throw Conflict(path: action.path)
            }
            if let descendants = expected?.descendants {
                let actual = try scanResolved(url, options: CompareOptions(excludes: []), isCancelled: isCancelled)
                guard actual.mapValues(\.snapshot) == descendants,
                      try FileSnapshot.read(url) == expected?.snapshot else {
                    throw Conflict(path: action.path)
                }
            }
        }
        guard action.path == action.comparison.path else { throw Conflict(path: action.path) }
        if isCancelled() { throw CancellationError() }
        // Read the destination last so a source scan cannot delay the check before a destructive write.
        switch action.operation {
        case .copyToRight, .removeFromRight:
            try check(left, action.comparison.leftRoot, action.comparison.left)
            try check(right, action.comparison.rightRoot, action.comparison.right)
        case .copyToLeft, .removeFromLeft:
            try check(right, action.comparison.rightRoot, action.comparison.right)
            try check(left, action.comparison.leftRoot, action.comparison.left)
        }
    }

    /// Carries out the enabled actions. Anything replaced or removed goes to the Trash, so
    /// the journal entry can undo the whole sync.
    public static func apply(_ actions: [SyncAction], left: URL, right: URL, fileManager: FileManager = .default,
                             isCancelled: @escaping @Sendable () -> Bool = { false }) throws -> JournalEntry {
        let left = URL(filePath: PathFormat.posixPath(left), directoryHint: .isDirectory)
        let right = URL(filePath: PathFormat.posixPath(right), directoryHint: .isDirectory)
        var steps: [UndoStep] = []
        let title = "Sync \(left.lastPathComponent) and \(right.lastPathComponent)"
        func trash(_ url: URL) throws {
            var trashed: NSURL?
            try fileManager.trashItem(at: url, resultingItemURL: &trashed)
            if let trashed = trashed as URL? {
                steps.append(.trashed(original: url.path(percentEncoded: false), trashedAt: trashed.path(percentEncoded: false)))
            }
        }
        do {
            for action in actions where action.enabled {
                try validate(action, left: left, right: right, isCancelled: isCancelled)
                let comparedLeft = action.comparison.leftRoot.url
                let comparedRight = action.comparison.rightRoot.url
                let (from, to, replaces): (URL?, URL, Bool) = switch action.operation {
                case .copyToRight: (comparedLeft.appending(path: action.path), comparedRight.appending(path: action.path), action.comparison.right != nil)
                case .copyToLeft: (comparedRight.appending(path: action.path), comparedLeft.appending(path: action.path), action.comparison.left != nil)
                case .removeFromRight: (nil, comparedRight.appending(path: action.path), action.comparison.right != nil)
                case .removeFromLeft: (nil, comparedLeft.appending(path: action.path), action.comparison.left != nil)
                }
                guard let from else {
                    if replaces { try trash(to) }
                    continue
                }
                let staged = try StagedOutput(for: to)
                defer { staged.cleanUp(fileManager: fileManager) }
                do {
                    try fileManager.copyItem(at: from, to: staged.file)
                } catch {
                    // Prefer a comparison conflict when the copy failed because an input changed.
                    try validate(action, left: left, right: right, isCancelled: isCancelled)
                    throw error
                }
                try validate(action, left: left, right: right, isCancelled: isCancelled)
                do {
                    if replaces {
                        try StagedOutput.publishReplacing(from: staged.file, to: to, fileManager: fileManager, steps: &steps)
                    } else {
                        try staged.publish(to: to)
                    }
                } catch let error as POSIXError where error.code == .EEXIST {
                    throw Conflict(path: action.path)
                }
                steps.append(.created(path: to.path(percentEncoded: false)))
            }
        } catch {
            throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
        }
        return JournalEntry(title: title, steps: steps)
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
