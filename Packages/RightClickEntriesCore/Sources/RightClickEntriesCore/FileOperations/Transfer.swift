import Darwin
import Foundation

public enum TransferMode: String, Codable, Sendable {
    case copy, move

    public var verb: String { self == .copy ? "Copy" : "Move" }
}

/// What to do when the destination already has an item with the same name.
public enum ConflictChoice: String, Codable, CaseIterable, Sendable {
    case keepBoth, replace, replaceIfNewer, skip, merge

    public var title: String {
        switch self {
        case .keepBoth: "Keep Both"
        case .replace: "Replace"
        case .replaceIfNewer: "Replace if Newer"
        case .skip: "Skip"
        case .merge: "Merge Folders"
        }
    }
}

public struct TransferPlan: Equatable, Sendable {
    public struct Item: Equatable, Identifiable, Sendable {
        public var id: Int
        public var source: URL
        public var destination: URL
        public var sourceIsDirectory: Bool
        /// Set when something is already at `destination`.
        public var existingIsDirectory: Bool?
        public var choice: ConflictChoice
        fileprivate var sourceSnapshot: FileSnapshot?
        fileprivate var destinationSnapshot: FileSnapshot?
        fileprivate var work: Work = .choose

        public var hasConflict: Bool { work == .choose && existingIsDirectory != nil }
        /// Merge only makes sense for a folder landing on a folder.
        public var canMerge: Bool { hasConflict && sourceIsDirectory && existingIsDirectory == true }
    }

    fileprivate enum Work: Equatable, Sendable {
        case choose
        case placeAfterTrash
        case merge([Item])
        case removeSource(Transfer.PublishedMove, remainingSource: Transfer.FileTree)

        var publishedCopyPath: String? {
            switch self {
            case let .removeSource(move, _): move.destination
            case let .merge(children): children.lazy.compactMap { $0.work.publishedCopyPath }.first
            case .choose, .placeAfterTrash: nil
            }
        }
    }

    public var mode: TransferMode
    public var folder: URL
    public var items: [Item]
    /// For conflicts inside merged folders.
    public var nestedChoice: ConflictChoice = .replaceIfNewer
    /// Compare SHA-256 of every copied file with its source before reporting success
    /// (and before deleting sources of a move between volumes).
    public var verify = false
    fileprivate var folderSnapshot: FileSnapshot?
    public fileprivate(set) var isRetry = false

    public var conflicts: [Item] { items.filter(\.hasConflict) }
    public var publishedCopyPath: String? { items.lazy.compactMap { $0.work.publishedCopyPath }.first }
}

public struct TransferError: LocalizedError, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    public var errorDescription: String? { description }
    init(_ description: String) { self.description = description }
}

public enum Transfer {
    /// Finds conflicts. Conflicts default to Keep Both, except moving an item onto itself,
    /// which is skipped.
    public static func plan(_ sources: [URL], into folder: URL, mode: TransferMode,
                            fileManager _: FileManager = .default,
                            isCancelled: () -> Bool = { false }) throws -> TransferPlan {
        if isCancelled() { throw CancellationError() }
        let folder = URL(filePath: PathFormat.posixPath(folder), directoryHint: .isDirectory)
        let folderPath = folder.path(percentEncoded: false)
        let items = try sources.enumerated().map { index, source in
            if isCancelled() { throw CancellationError() }
            let source = URL(filePath: PathFormat.posixPath(source))
            let sourcePath = source.path(percentEncoded: false)
            let destination = folder.appending(path: source.lastPathComponent)
            let sameItem = destination.path(percentEncoded: false) == sourcePath
            let item = try plannedItem(index, source, destination, choice: sameItem && mode == .move ? .skip : .keepBoth)
            if item.sourceIsDirectory, folderPath.hasPrefix(sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/") {
                throw TransferError("Can’t \(mode.verb.lowercased()) \(source.lastPathComponent) into itself.")
            }
            return item
        }
        if isCancelled() { throw CancellationError() }
        let folderSnapshot = try FileSnapshot.read(folder.resolvingSymlinksInPath())
        if isCancelled() { throw CancellationError() }
        return TransferPlan(mode: mode, folder: folder, items: items, folderSnapshot: folderSnapshot)
    }

    fileprivate static func plannedItem(_ id: Int, _ source: URL, _ destination: URL,
                                        choice: ConflictChoice) throws -> TransferPlan.Item {
        let incoming = try FileSnapshot.read(source)
        let existing = try FileSnapshot.read(destination)
        return .init(id: id, source: source, destination: destination, sourceIsDirectory: incoming?.type == S_IFDIR,
                     existingIsDirectory: existing.map { $0.type == S_IFDIR }, choice: choice,
                     sourceSnapshot: incoming, destinationSnapshot: existing)
    }

    /// Logical bytes at these paths, for progress.
    public static func totalBytes(_ urls: [URL], fileManager: FileManager = .default) -> Int64 {
        (try? urls.reduce(0) { total, url in
            total + (try countBytes(url, fileManager: fileManager, isCancelled: { false }))
        }) ?? 0
    }

    public static func totalBytes(_ plan: TransferPlan) -> Int64 {
        (try? estimateCopyBytes(plan)) ?? 0
    }

    /// Bytes expected to be copied. An unreadable merge leaves progress indeterminate
    /// so Apply can report the error in order and keep any earlier work.
    public static func estimateCopyBytes(_ plan: TransferPlan, fileManager: FileManager = .default,
                                         isCancelled: () -> Bool = { false }) throws -> Int64? {
        if isCancelled() { throw CancellationError() }
        var total: Int64 = 0
        var pending = Array(plan.items.reversed())
        while let item = pending.popLast() {
            if isCancelled() { throw CancellationError() }
            switch item.work {
            case .removeSource:
                continue
            case let .merge(children):
                pending.append(contentsOf: children.reversed())
                continue
            case .choose where item.hasConflict:
                switch item.choice {
                case .skip:
                    continue
                case .merge:
                    guard item.canMerge else { return nil }
                    do {
                        let children = try mergeItems(item, nestedChoice: plan.nestedChoice,
                                                      fileManager: fileManager, isCancelled: isCancelled)
                        pending.append(contentsOf: children.reversed())
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return nil
                    }
                    continue
                case .replace, .replaceIfNewer:
                    if PathFormat.posixPath(item.source) == PathFormat.posixPath(item.destination) { continue }
                case .keepBoth:
                    break
                }
            case .choose, .placeAfterTrash:
                break
            }
            if plan.mode == .move, sameVolume(item.source, item.destination.deletingLastPathComponent()) { continue }
            if item.hasConflict, item.choice == .replaceIfNewer, let old = modified(item.destination),
               !isNewer(item.source, than: old) { continue }
            total += try countBytes(item.source, fileManager: fileManager, isCancelled: isCancelled)
        }
        if isCancelled() { throw CancellationError() }
        return total
    }

    fileprivate static func countBytes(_ url: URL, fileManager: FileManager, isCancelled: () -> Bool) throws -> Int64 {
        if isCancelled() { throw CancellationError() }
        let item = URL(filePath: PathFormat.posixPath(url))
        var total = Int64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if isDirectory(item), let enumerator = fileManager.enumerator(at: item, includingPropertiesForKeys: [.fileSizeKey]) {
            while !isCancelled(), let child = enumerator.nextObject() as? URL {
                total += Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        if isCancelled() { throw CancellationError() }
        return total
    }

    fileprivate static func mergeItems(_ item: TransferPlan.Item, nestedChoice: ConflictChoice,
                                       fileManager: FileManager, isCancelled: () -> Bool) throws -> [TransferPlan.Item] {
        if isCancelled() { throw CancellationError() }
        let children = try fileManager.contentsOfDirectory(at: item.source, includingPropertiesForKeys: nil)
        if isCancelled() { throw CancellationError() }
        return try children.sorted { $0.lastPathComponent < $1.lastPathComponent }.enumerated().map { id, child in
            if isCancelled() { throw CancellationError() }
            let destination = item.destination.appending(path: child.lastPathComponent)
            var next = try plannedItem(id, child, destination, choice: nestedChoice)
            if next.canMerge { next.choice = .merge }
            return next
        }
    }

    public struct Result: Sendable {
        public var entry: JournalEntry
        public var skipped: Int
    }

    /// Carries out the plan. `progress` gets bytes copied so far. On failure the thrown
    /// `PartialFailure` holds a journal entry for whatever was already done.
    public static func apply(_ plan: TransferPlan, fileManager: FileManager = .default,
                             progress: @escaping @Sendable (Int64) -> Void = { _ in },
                             isCancelled: @escaping @Sendable () -> Bool = { false }) throws -> Result {
        try apply(plan, fileManager: fileManager, progress: progress, isCancelled: isCancelled, sameVolume: sameVolume)
    }

    static func apply(_ plan: TransferPlan, fileManager: FileManager,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in },
                      isCancelled: @escaping @Sendable () -> Bool = { false },
                      sameVolume: @escaping (URL, URL) -> Bool) throws -> Result {
        let worker = Worker(plan: plan, fileManager: fileManager, progress: progress, isCancelled: isCancelled,
                            sameVolume: sameVolume)
        let title = "\(plan.mode.verb) \(plan.items.count == 1 ? plan.items[0].source.lastPathComponent : "\(plan.items.count) Items")"
        var remaining = plan.items[...]
        do {
            if let original = plan.folderSnapshot,
               try !original.identifies(FileSnapshot.read(plan.folder.resolvingSymlinksInPath())) {
                throw TransferError("The destination folder changed. Choose it again in \(plan.mode.verb) To.")
            }
            try worker.transfer(&remaining)
        } catch {
            var retry = plan
            retry.items = Array(remaining)
            retry.isRetry = true
            throw PartialFailure(entry: JournalEntry(title: title, steps: worker.steps), underlying: error,
                                 transferRetry: retry)
        }
        return Result(entry: JournalEntry(title: title, steps: worker.steps), skipped: worker.skipped)
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let source = try? FileSnapshot.read(a),
              let target = try? FileSnapshot.read(b.resolvingSymlinksInPath()) else { return false }
        return source.device == target.device
    }

    static func isDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    static func modified(_ url: URL) -> Date? {
        // Estimation and Apply must each read the current date.
        let current = URL(filePath: PathFormat.posixPath(url))
        return try? current.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    fileprivate static func isNewer(_ source: URL, than old: Date) -> Bool {
        guard let new = modified(source) else { return false }
        return new > old
    }

    typealias FileTree = [String: FileSnapshot]

    fileprivate static func snapshot(_ url: URL, fileManager: FileManager) throws -> FileTree {
        guard let root = try FileSnapshot.read(url) else { return [:] }
        var tree = ["": root]
        guard root.type == S_IFDIR else { return tree }
        let directory = try FolderCompare.resolvedDirectory(url)
        let prefix = FolderCompare.relativePrefix(under: directory)
        var pending = [directory]
        while let folder = pending.popLast() {
            for child in try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                guard let relative = FolderCompare.relativePath(of: child, prefix: prefix),
                      let snapshot = try FileSnapshot.read(child) else { throw changed(child) }
                tree[relative] = snapshot
                if snapshot.type == S_IFDIR { pending.append(child) }
            }
        }
        return tree
    }

    fileprivate static func changed(_ url: URL) -> TransferError {
        TransferError("“\(url.lastPathComponent)” changed since this transfer started. Check it in Finder before trying again.")
    }

    /// A copy already published by a move. Undo and Retry must agree on which files it represents.
    public struct PublishedMove: Codable, Hashable, Sendable {
        // Undo of a pending copy and source removal must not run concurrently in this process.
        fileprivate static let recoveryLock = NSLock()
        public let source: String
        public let destination: String
        let sourceTree: FileTree
        let copyTree: FileTree

        func reverse(sourceRemoved: Bool, trashedAt: String?, fileManager: FileManager) throws -> [UndoStep] {
            try Self.recoveryLock.withLock {
                try reverseLocked(sourceRemoved: sourceRemoved, trashedAt: trashedAt, fileManager: fileManager)
            }
        }

        private func reverseLocked(sourceRemoved: Bool, trashedAt: String?, fileManager: FileManager) throws -> [UndoStep] {
            let original = URL(filePath: source)
            let output = URL(filePath: destination)
            if let trashedAt {
                let trashed = URL(filePath: trashedAt)
                guard try Transfer.snapshot(trashed, fileManager: fileManager) == copyTree else {
                    throw Transfer.changed(trashed)
                }
                guard try FileSnapshot.read(output) == nil else { throw UndoError.occupied(destination) }
                try fileManager.moveItem(at: trashed, to: output)
                return try recordingCopy(at: output, trashedAt: nil, fileManager: fileManager)
            }
            guard try FileSnapshot.read(output) != nil else {
                if sourceRemoved { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: destination]) }
                return []
            }
            guard try Transfer.snapshot(output, fileManager: fileManager) == copyTree else {
                throw Transfer.changed(output)
            }
            if sourceRemoved {
                guard try FileSnapshot.read(original) == nil else { throw UndoError.occupied(source) }
                try fileManager.moveItem(at: output, to: original)
                return [.moved(from: destination, to: source)]
            }
            guard try Transfer.snapshot(original, fileManager: fileManager) == sourceTree else {
                throw TransferError("The source changed or is incomplete. The recovery copy is still at “\(destination)”.")
            }
            guard try FileSnapshot.read(output) == copyTree[""] else { throw Transfer.changed(output) }
            var trashed: NSURL?
            try fileManager.trashItem(at: output, resultingItemURL: &trashed)
            guard let trashed = trashed as URL? else { return [] }
            return try recordingCopy(at: trashed, trashedAt: PathFormat.posixPath(trashed), fileManager: fileManager)
        }

        private func recordingCopy(at url: URL, trashedAt: String?, fileManager: FileManager) throws -> [UndoStep] {
            let tree = try Transfer.snapshot(url, fileManager: fileManager)
            return [.transferMove(Self(source: source, destination: destination, sourceTree: sourceTree, copyTree: tree),
                                  sourceRemoved: false, trashedAt: trashedAt)]
        }
    }
}

/// One transfer’s running state: steps for the journal, bytes done, the copy engine.
private final class Worker {
    let plan: TransferPlan
    let fileManager: FileManager
    let progress: @Sendable (Int64) -> Void
    let isCancelled: @Sendable () -> Bool
    let sameVolume: (URL, URL) -> Bool
    var steps: [UndoStep] = []
    var skipped = 0
    var bytesDone: Int64 = 0

    init(plan: TransferPlan, fileManager: FileManager, progress: @escaping @Sendable (Int64) -> Void,
         isCancelled: @escaping @Sendable () -> Bool, sameVolume: @escaping (URL, URL) -> Bool) {
        self.plan = plan
        self.fileManager = fileManager
        self.progress = progress
        self.isCancelled = isCancelled
        self.sameVolume = sameVolume
    }

    func transfer(_ items: inout ArraySlice<TransferPlan.Item>) throws {
        while !items.isEmpty {
            try transfer(&items[items.startIndex])
            items.removeFirst()
        }
    }

    func transfer(_ item: inout TransferPlan.Item) throws {
        if isCancelled() { throw CancellationError() }
        if item.hasConflict && item.choice == .skip {
            skipped += 1
            return
        }
        let source = item.source
        guard let current = try FileSnapshot.read(source) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: PathFormat.posixPath(source)])
        }
        if let original = item.sourceSnapshot, !original.identifies(current) { throw Transfer.changed(source) }
        if item.sourceSnapshot == nil {
            item.sourceSnapshot = current
            item.sourceIsDirectory = current.type == S_IFDIR
        }

        switch item.work {
        case .choose:
            try choose(&item)
        case .placeAfterTrash:
            try place(&item, at: item.destination)
        case let .merge(children):
            try merge(&item, children: children)
        case let .removeSource(move, remainingSource):
            try removeSource(&item, move: move, remainingSource: remainingSource)
            steps.append(.transferMove(move, sourceRemoved: true))
        }
    }

    func choose(_ item: inout TransferPlan.Item) throws {
        let source = item.source
        var destination = item.destination
        let current = try FileSnapshot.read(destination)
        let choice: ConflictChoice? = item.hasConflict ? item.choice : (plan.isRetry && current != nil ? .keepBoth : nil)
        switch choice {
        case nil:
            break
        case .skip:
            skipped += 1
            return
        case .keepBoth:
            if PathFormat.posixPath(destination) == PathFormat.posixPath(source), plan.mode == .move { skipped += 1; return }
            let name = UniqueName.make(destination.lastPathComponent, in: destination.deletingLastPathComponent(),
                                       keepExtension: !item.sourceIsDirectory, fileManager: fileManager)
            destination = destination.deletingLastPathComponent().appending(path: name)
        case .replace, .replaceIfNewer:
            guard PathFormat.posixPath(destination) != PathFormat.posixPath(source) else { skipped += 1; return }
            if let current {
                guard current == item.destinationSnapshot else { throw Transfer.changed(destination) }
                if choice == .replaceIfNewer {
                    guard let old = Transfer.modified(destination), Transfer.isNewer(source, than: old) else {
                        skipped += 1
                        return
                    }
                }
                try place(&item, at: destination, replacing: current)
                return
            }
        case .merge:
            guard item.sourceIsDirectory, item.destinationSnapshot?.type == S_IFDIR else {
                throw TransferError("Only folders can be merged.")
            }
            try checkMergeDestination(item)
            let children = try Transfer.mergeItems(item, nestedChoice: plan.nestedChoice,
                                                   fileManager: fileManager, isCancelled: isCancelled)
            try merge(&item, children: children)
            return
        }
        try place(&item, at: destination)
    }

    func checkMergeDestination(_ item: TransferPlan.Item) throws {
        guard try item.destinationSnapshot?.identifies(FileSnapshot.read(item.destination)) == true else {
            throw Transfer.changed(item.destination)
        }
    }

    func merge(_ item: inout TransferPlan.Item, children: [TransferPlan.Item]) throws {
        try checkMergeDestination(item)
        var remaining = children[...]
        defer { item.work = .merge(Array(remaining)) }
        try transfer(&remaining)
        if plan.mode == .move, try fileManager.contentsOfDirectory(atPath: PathFormat.posixPath(item.source)).isEmpty {
            if isCancelled() { throw CancellationError() }
            let path = PathFormat.posixPath(item.source)
            guard rmdir(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            steps.append(.removedEmptyFolder(path: path))
        }
    }

    /// Copies or moves one item, replacing the approved destination when the output is ready.
    func place(_ item: inout TransferPlan.Item, at destination: URL, replacing expected: FileSnapshot? = nil) throws {
        let source = item.source
        let from = PathFormat.posixPath(source)
        let to = PathFormat.posixPath(destination)
        let stepsBeforePlacement = steps.count
        func publish(_ output: URL) throws {
            guard let expected else {
                try StagedOutput.publish(from: output, to: destination)
                return
            }
            guard try FileSnapshot.read(destination) == expected else { throw Transfer.changed(destination) }
            try StagedOutput.publishReplacing(from: output, to: destination, fileManager: fileManager, steps: &steps) {
                // Moving to the Trash and back can change ctime. Retry may still replace the
                // restored original, provided the other details match the approved snapshot.
                if let restored = try? FileSnapshot.read(destination), expected.matchesAfterRename(restored) {
                    item.destinationSnapshot = restored
                }
            }
        }
        defer {
            // If rollback could not restore the old destination, Retry should only attempt
            // placement at that path. The Trash step remains available for Undo.
            if expected != nil, item.work == .choose, steps.count > stepsBeforePlacement,
               case .trashed = steps.last {
                item.work = .placeAfterTrash
            }
        }
        switch plan.mode {
        case .copy:
            _ = try copy(source, to: destination, publish: publish)
            steps.append(.created(path: to))
        case .move:
            if sameVolume(source, destination.deletingLastPathComponent()) {
                try publish(source)
                steps.append(.moved(from: from, to: to))
            } else {
                let original = try Transfer.snapshot(source, fileManager: fileManager)
                let published = try copy(source, to: destination, captureCopy: true, publish: publish)
                let move = Transfer.PublishedMove(source: from, destination: to, sourceTree: original, copyTree: published)
                item.work = .removeSource(move, remainingSource: original)
                do {
                    try removeSource(&item, move: move, remainingSource: original)
                    steps.append(.transferMove(move, sourceRemoved: true))
                } catch {
                    steps.append(.transferMove(move, sourceRemoved: false))
                    throw error
                }
            }
        }
    }

    func removeSource(_ item: inout TransferPlan.Item, move: Transfer.PublishedMove,
                      remainingSource: Transfer.FileTree) throws {
        try Transfer.PublishedMove.recoveryLock.withLock {
            try removeSourceLocked(&item, move: move, remainingSource: remainingSource)
        }
    }

    private func removeSourceLocked(_ item: inout TransferPlan.Item, move: Transfer.PublishedMove,
                                    remainingSource: Transfer.FileTree) throws {
        let output = URL(filePath: move.destination)
        let source = item.source
        guard try Transfer.snapshot(source, fileManager: fileManager) == remainingSource else {
            throw Transfer.changed(source)
        }
        guard try Transfer.snapshot(output, fileManager: fileManager) == move.copyTree else {
            throw Transfer.changed(output)
        }
        if isCancelled() { throw CancellationError() }
        guard try FileSnapshot.read(output) == move.copyTree[""] else { throw Transfer.changed(output) }
        guard try FileSnapshot.read(source) == remainingSource[""] else {
            throw Transfer.changed(source)
        }
        do {
            try fileManager.removeItem(at: source)
        } catch {
            if let remainder = try? Transfer.snapshot(source, fileManager: fileManager) {
                if remainder.isEmpty { return }
                // Recursive removal can fail after deleting children. Only retry the exact
                // surviving subtree if every survivor still belongs to the original source.
                if remainder.count < remainingSource.count, remainder.allSatisfy({ path, snapshot in
                    if snapshot.type == S_IFDIR { return snapshot.identifies(remainingSource[path]) }
                    return snapshot == remainingSource[path]
                }) {
                    item.work = .removeSource(move, remainingSource: remainder)
                }
            }
            throw error
        }
    }

    // MARK: copyfile

    func copy(_ source: URL, to destination: URL, captureCopy: Bool = false,
              publish: (URL) throws -> Void) throws -> Transfer.FileTree {
        let staged = try StagedOutput(for: destination)
        defer { staged.cleanUp(fileManager: fileManager) }

        let context = CopyContext(base: bytesDone, progress: progress, isCancelled: isCancelled)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let unmanaged = Unmanaged.passRetained(context)
        defer { unmanaged.release() }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(copyCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), unmanaged.toOpaque())

        // Non-Mac drives would get "._" files for extended attributes; copy only data and
        // basic metadata there.
        let format = (try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeTypeNameKey]))?.volumeTypeName ?? ""
        let foreign = ["msdos", "exfat", "ntfs"].contains(format.lowercased())
        var flags = copyfile_flags_t(COPYFILE_RECURSIVE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        flags |= foreign ? copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT) : copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE)

        let result = copyfile(source.path(percentEncoded: false), staged.file.path(percentEncoded: false), state, flags)
        let code = errno
        bytesDone = context.done
        if result != 0 {
            if context.cancelled { throw CancellationError() }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        if plan.verify { try verify(source, against: staged.file) }
        var published = captureCopy ? try Transfer.snapshot(staged.file, fileManager: fileManager) : [:]
        // Cloned files skip the data callbacks. Size the staged output while Stop can
        // still discard it without leaving a published copy.
        if bytesDone == context.base {
            bytesDone += try Transfer.countBytes(staged.file, fileManager: fileManager, isCancelled: isCancelled)
        }
        if isCancelled() { throw CancellationError() }
        try publish(staged.file)
        // A rename updates the root's change time. Keep the identity captured before
        // publication, and use the new change time only if it still names that output.
        if let stagedRoot = published[""], let root = try? FileSnapshot.read(destination),
           stagedRoot.matchesAfterRename(root) {
            published[""] = root
        }
        progress(bytesDone)
        return published
    }

    func verify(_ source: URL, against destination: URL) throws {
        if isCancelled() { throw CancellationError() }
        do {
            guard Transfer.isDirectory(source) else {
                try verifyFile(source, against: destination)
                return
            }
            let directory = try FolderCompare.resolvedDirectory(source)
            let prefix = FolderCompare.relativePrefix(under: directory)
            let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
            while true {
                if isCancelled() { throw CancellationError() }
                guard let child = enumerator?.nextObject() as? URL else { return }
                guard let relative = FolderCompare.relativePath(of: child, prefix: prefix) else {
                    throw Transfer.changed(child)
                }
                guard (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try verifyFile(child, against: destination.appending(path: relative))
            }
        } catch is Checksum.Cancelled {
            throw CancellationError()
        }
    }

    private func verifyFile(_ source: URL, against destination: URL) throws {
        let first = try Checksum.compute(source, algorithms: [.sha256], isCancelled: isCancelled)
        let second = try Checksum.compute(destination, algorithms: [.sha256], isCancelled: isCancelled)
        guard first == second else {
            throw TransferError("\(destination.lastPathComponent) doesn’t match its source after copying.")
        }
    }
}

/// Shared with copyfile’s C callback through an opaque pointer.
private final class CopyContext {
    let base: Int64
    var done: Int64
    var currentFile: Int64 = 0
    var cancelled = false
    let progress: @Sendable (Int64) -> Void
    let isCancelled: @Sendable () -> Bool

    init(base: Int64, progress: @escaping @Sendable (Int64) -> Void, isCancelled: @escaping @Sendable () -> Bool) {
        self.base = base
        done = base
        self.progress = progress
        self.isCancelled = isCancelled
    }
}

private let copyCallback: copyfile_callback_t = { what, stage, state, _, _, context in
    guard let context else { return COPYFILE_CONTINUE }
    let box = Unmanaged<CopyContext>.fromOpaque(context).takeUnretainedValue()
    if box.isCancelled() {
        box.cancelled = true
        return COPYFILE_QUIT
    }
    if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
        var copied: off_t = 0
        copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        box.currentFile = Int64(copied)
        box.progress(box.done + box.currentFile)
    } else if what == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH {
        box.done += box.currentFile
        box.currentFile = 0
    }
    return COPYFILE_CONTINUE
}
