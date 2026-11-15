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

        public var hasConflict: Bool { existingIsDirectory != nil }
        /// Merge only makes sense for a folder landing on a folder.
        public var canMerge: Bool { sourceIsDirectory && existingIsDirectory == true }
    }

    public var mode: TransferMode
    public var folder: URL
    public var items: [Item]
    /// For conflicts inside merged folders.
    public var nestedChoice: ConflictChoice = .replaceIfNewer
    /// Compare SHA-256 of every copied file with its source before reporting success
    /// (and before deleting sources of a move between volumes).
    public var verify = false

    public var conflicts: [Item] { items.filter(\.hasConflict) }
}

public struct TransferError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

public enum Transfer {
    /// Finds conflicts. Conflicts default to Keep Both, except moving an item onto itself,
    /// which is skipped.
    public static func plan(_ sources: [URL], into folder: URL, mode: TransferMode,
                            fileManager: FileManager = .default) throws -> TransferPlan {
        let folder = URL(filePath: PathFormat.posixPath(folder), directoryHint: .isDirectory)
        let folderPath = folder.path(percentEncoded: false)
        var items: [TransferPlan.Item] = []
        for (index, source) in sources.enumerated() {
            let source = URL(filePath: PathFormat.posixPath(source))
            let sourcePath = source.path(percentEncoded: false)
            let sourceIsDirectory = isDirectory(source)
            if sourceIsDirectory, folderPath.hasPrefix(sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/") {
                throw TransferError("Can't \(mode.verb.lowercased()) \(source.lastPathComponent) into itself.")
            }
            let destination = folder.appending(path: source.lastPathComponent)
            var existing: Bool?
            if (try? fileManager.attributesOfItem(atPath: destination.path(percentEncoded: false))) != nil {
                existing = isDirectory(destination)
            }
            let sameItem = destination.path(percentEncoded: false) == sourcePath
            let choice: ConflictChoice = sameItem && mode == .move ? .skip : .keepBoth
            items.append(.init(id: index, source: source, destination: destination, sourceIsDirectory: sourceIsDirectory,
                               existingIsDirectory: existing, choice: choice))
        }
        return TransferPlan(mode: mode, folder: folder, items: items)
    }

    /// Logical bytes in the sources, for progress.
    public static func totalBytes(_ urls: [URL], fileManager: FileManager = .default) -> Int64 {
        var total: Int64 = 0
        for url in urls {
            let item = URL(filePath: PathFormat.posixPath(url))
            total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if isDirectory(item), let enumerator = fileManager.enumerator(at: item, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let child as URL in enumerator {
                    total += Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        }
        return total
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
        let worker = Worker(plan: plan, fileManager: fileManager, progress: progress, isCancelled: isCancelled)
        let title = "\(plan.mode.verb) \(plan.items.count == 1 ? plan.items[0].source.lastPathComponent : "\(plan.items.count) Items")"
        do {
            for item in plan.items {
                try worker.transfer(item.source, to: item.destination, choice: item.hasConflict ? item.choice : nil,
                                    sourceIsDirectory: item.sourceIsDirectory)
            }
        } catch {
            throw PartialFailure(entry: JournalEntry(title: title, steps: worker.steps), underlying: error)
        }
        return Result(entry: JournalEntry(title: title, steps: worker.steps), skipped: worker.skipped)
    }

    static func isDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    static func modified(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}

/// One transfer's running state: steps for the journal, bytes done, the copy engine.
private final class Worker {
    let plan: TransferPlan
    let fileManager: FileManager
    let progress: @Sendable (Int64) -> Void
    let isCancelled: @Sendable () -> Bool
    var steps: [UndoStep] = []
    var skipped = 0
    var bytesDone: Int64 = 0

    init(plan: TransferPlan, fileManager: FileManager, progress: @escaping @Sendable (Int64) -> Void,
         isCancelled: @escaping @Sendable () -> Bool) {
        self.plan = plan
        self.fileManager = fileManager
        self.progress = progress
        self.isCancelled = isCancelled
    }

    func exists(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false))) != nil
    }

    /// `choice` is nil when nothing is in the way.
    func transfer(_ source: URL, to destination: URL, choice: ConflictChoice?, sourceIsDirectory: Bool) throws {
        if isCancelled() { throw CancellationError() }
        var destination = destination
        switch choice {
        case nil:
            break
        case .skip:
            skipped += 1
            return
        case .keepBoth:
            if destination.path(percentEncoded: false) == source.path(percentEncoded: false), plan.mode == .move { skipped += 1; return }
            let name = UniqueName.make(destination.lastPathComponent, in: destination.deletingLastPathComponent(),
                                       keepExtension: !sourceIsDirectory, fileManager: fileManager)
            destination = destination.deletingLastPathComponent().appending(path: name)
        case .replaceIfNewer:
            guard let new = Transfer.modified(source), let old = Transfer.modified(destination), new > old else {
                skipped += 1
                return
            }
            try trash(destination)
        case .replace:
            guard destination.path(percentEncoded: false) != source.path(percentEncoded: false) else { skipped += 1; return }
            try trash(destination)
        case .merge:
            guard sourceIsDirectory, Transfer.isDirectory(destination) else {
                throw TransferError("Only folders can be merged.")
            }
            try merge(source, into: destination)
            return
        }
        try place(source, at: destination)
    }

    /// Moves what's in the way to the Trash, recording it so undo can put it back.
    func trash(_ url: URL) throws {
        var trashed: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &trashed)
        guard let trashed = trashed as URL? else { throw TransferError("Couldn't move \(url.lastPathComponent) to the Trash.") }
        steps.append(.trashed(original: url.path(percentEncoded: false), trashedAt: trashed.path(percentEncoded: false)))
    }

    func merge(_ source: URL, into destination: URL) throws {
        let children = try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        for child in children {
            let target = destination.appending(path: child.lastPathComponent)
            let childIsDirectory = Transfer.isDirectory(child)
            if exists(target) {
                let choice: ConflictChoice = childIsDirectory && Transfer.isDirectory(target) ? .merge : plan.nestedChoice
                try transfer(child, to: target, choice: choice, sourceIsDirectory: childIsDirectory)
            } else {
                try place(child, at: target)
            }
        }
        if plan.mode == .move, (try? fileManager.contentsOfDirectory(atPath: source.path(percentEncoded: false)))?.isEmpty == true {
            try fileManager.removeItem(at: source)
            steps.append(.removedEmptyFolder(path: source.path(percentEncoded: false)))
        }
    }

    /// Copies or moves one item to a free destination.
    func place(_ source: URL, at destination: URL) throws {
        switch plan.mode {
        case .copy:
            try copy(source, to: destination)
            steps.append(.created(path: destination.path(percentEncoded: false)))
            if plan.verify { try verify(source, against: destination) }
        case .move:
            if sameVolume(source, destination.deletingLastPathComponent()) {
                try fileManager.moveItem(at: source, to: destination)
            } else {
                try copy(source, to: destination)
                if plan.verify {
                    do { try verify(source, against: destination) } catch {
                        try? fileManager.removeItem(at: destination)
                        throw error
                    }
                }
                try fileManager.removeItem(at: source)
            }
            steps.append(.moved(from: source.path(percentEncoded: false), to: destination.path(percentEncoded: false)))
        }
    }

    func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let first = try? a.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject,
              let second = try? b.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject else { return false }
        return first.isEqual(second)
    }

    // MARK: copyfile

    func copy(_ source: URL, to destination: URL) throws {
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

        let result = copyfile(source.path(percentEncoded: false), destination.path(percentEncoded: false), state, flags)
        bytesDone = context.done
        if result != 0 {
            let code = errno
            try? fileManager.removeItem(at: destination)
            if context.cancelled { throw CancellationError() }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        // Cloned files skip the data callbacks; count them once here.
        if bytesDone == context.base { bytesDone += Transfer.totalBytes([destination], fileManager: fileManager) }
        progress(bytesDone)
    }

    func verify(_ source: URL, against destination: URL) throws {
        let files: [(URL, URL)]
        if Transfer.isDirectory(source) {
            let enumerator = fileManager.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey])
            var pairs: [(URL, URL)] = []
            let base = source.path(percentEncoded: false).count
            while let child = enumerator?.nextObject() as? URL {
                guard (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let relative = String(child.path(percentEncoded: false).dropFirst(base)).trimmingCharacters(in: ["/"])
                pairs.append((child, destination.appending(path: relative)))
            }
            files = pairs
        } else {
            files = [(source, destination)]
        }
        for (a, b) in files {
            if isCancelled() { throw CancellationError() }
            let first = try Checksum.compute(a, algorithms: [.sha256])
            let second = try Checksum.compute(b, algorithms: [.sha256])
            guard first == second else { throw TransferError("\(b.lastPathComponent) doesn't match its source after copying.") }
        }
    }
}

/// Shared with copyfile's C callback through an opaque pointer.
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
