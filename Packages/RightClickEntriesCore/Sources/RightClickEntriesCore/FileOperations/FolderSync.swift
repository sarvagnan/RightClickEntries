import Foundation

/// One item in a folder tree, keyed by its path relative to the root.
public struct FolderEntry: Equatable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date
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

public struct DiffItem: Equatable, Identifiable, Sendable {
    public var path: String
    public var kind: DiffKind
    public var left: FolderEntry?
    public var right: FolderEntry?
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
        let root = URL(filePath: PathFormat.posixPath(root), directoryHint: .isDirectory)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var enumeratorOptions: FileManager.DirectoryEnumerationOptions = []
        if !options.includeHidden { enumeratorOptions.insert(.skipsHiddenFiles) }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: enumeratorOptions) else { return [:] }
        var entries: [String: FolderEntry] = [:]
        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { throw CancellationError() }
            let values = try url.resourceValues(forKeys: Set(keys))
            let isDirectory = values.isDirectory == true && values.isSymbolicLink != true
            if isExcluded(url.lastPathComponent, options.excludes) {
                // Only for folders: on a file it would skip the last folder entered instead.
                if isDirectory { enumerator.skipDescendants() }
                continue
            }
            let relative = relativePath(of: url, under: root)
            entries[relative] = FolderEntry(path: relative, isDirectory: isDirectory, size: Int64(values.fileSize ?? 0),
                                            modified: values.contentModificationDate ?? .distantPast)
        }
        return entries
    }

    /// `url`'s path below `root`. The enumerator may hand back paths with symlinks resolved
    /// (/var → /private/var), so both sides are resolved before comparing.
    static func relativePath(of url: URL, under root: URL) -> String {
        let base = root.resolvingSymlinksInPath().path(percentEncoded: false).trimmingCharacters(in: ["/"])
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false).trimmingCharacters(in: ["/"])
        guard path.hasPrefix(base) else { return url.lastPathComponent }
        return String(path.dropFirst(base.count)).trimmingCharacters(in: ["/"])
    }

    static func isExcluded(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, 0) == 0 }
    }

    /// Compares two trees. An item only on one side is reported once, without its contents.
    public static func diff(left: URL, right: URL, options: CompareOptions = .init(),
                            isCancelled: () -> Bool = { false }) throws -> [DiffItem] {
        let leftEntries = try scan(left, options: options, isCancelled: isCancelled)
        let rightEntries = try scan(right, options: options, isCancelled: isCancelled)
        var items: [DiffItem] = []
        var skippedPrefixes: [String] = []
        for path in Set(leftEntries.keys).union(rightEntries.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            if isCancelled() { throw CancellationError() }
            if skippedPrefixes.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            let l = leftEntries[path]
            let r = rightEntries[path]
            switch (l, r) {
            case let (l?, nil):
                items.append(DiffItem(path: path, kind: .leftOnly, left: l, right: nil))
                if l.isDirectory { skippedPrefixes.append(path) }
            case let (nil, r?):
                items.append(DiffItem(path: path, kind: .rightOnly, left: nil, right: r))
                if r.isDirectory { skippedPrefixes.append(path) }
            case let (l?, r?):
                if l.isDirectory, r.isDirectory { continue }  // folders themselves aren’t compared
                if l.isDirectory != r.isDirectory {
                    items.append(DiffItem(path: path, kind: .different, left: l, right: r))
                    skippedPrefixes.append(path)
                    continue
                }
                items.append(DiffItem(path: path, kind: try compare(l, r, left: left, right: right, options: options), left: l, right: r))
            case (nil, nil):
                break
            }
        }
        return items
    }

    static func compare(_ l: FolderEntry, _ r: FolderEntry, left: URL, right: URL, options: CompareOptions) throws -> DiffKind {
        let sameDate = abs(l.modified.timeIntervalSince(r.modified)) <= options.dateTolerance
        if l.size == r.size, sameDate, !options.compareContents { return .same }
        if l.size == r.size, options.compareContents {
            let a = try Checksum.compute(left.appending(path: l.path), algorithms: [.sha256])
            let b = try Checksum.compute(right.appending(path: r.path), algorithms: [.sha256])
            if a == b { return .same }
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
            return operation.map { SyncAction(path: item.path, operation: $0) }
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
                if isCancelled() { throw CancellationError() }
                let (from, to): (URL?, URL) = switch action.operation {
                case .copyToRight: (left.appending(path: action.path), right.appending(path: action.path))
                case .copyToLeft: (right.appending(path: action.path), left.appending(path: action.path))
                case .removeFromRight: (nil, right.appending(path: action.path))
                case .removeFromLeft: (nil, left.appending(path: action.path))
                }
                if (try? fileManager.attributesOfItem(atPath: to.path(percentEncoded: false))) != nil { try trash(to) }
                guard let from else { continue }
                let parent = to.deletingLastPathComponent()
                if !fileManager.fileExists(atPath: parent.path(percentEncoded: false)) {
                    try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
                    steps.append(.created(path: parent.path(percentEncoded: false)))
                }
                try fileManager.copyItem(at: from, to: to)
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
