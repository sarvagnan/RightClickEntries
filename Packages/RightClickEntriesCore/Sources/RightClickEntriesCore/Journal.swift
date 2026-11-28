import Foundation

/// One thing an operation did, recorded so it can be reversed.
public enum UndoStep: Codable, Hashable, Sendable {
    /// Undo renames `to` back to `from`.
    case renamed(from: String, to: String)
    /// A new item; undo moves it to the Trash (never deletes outright).
    case created(path: String)
    /// Undo moves `to` back to `from`.
    case moved(from: String, to: String)
    /// A cross-volume move may have published its copy before the source could be removed.
    case transferMove(Transfer.PublishedMove, sourceRemoved: Bool, trashedAt: String? = nil)
    /// Something the operation replaced was put in the Trash; undo puts it back.
    case trashed(original: String, trashedAt: String, requireVacant: Bool? = nil)
    /// Dates or permissions as they were before; undo restores them.
    case attributes(path: String, saved: SavedAttributes)
    /// An emptied folder was removed (after merging its contents elsewhere); undo recreates it.
    case removedEmptyFolder(path: String)
    /// The ACL before a change, as `acl_to_text` wrote it (nil: there was none).
    case acl(path: String, text: String?)
    /// A Finder flag (Hidden, Locked …) as it was before; undo sets it back.
    case flag(path: String, flag: FileFlag, was: Bool)
}

public struct SavedAttributes: Codable, Hashable, Sendable {
    public var created: Date?
    public var modified: Date?
    public var accessed: Date?
    public var added: Date?
    public var permissions: Int?

    public init(created: Date? = nil, modified: Date? = nil, accessed: Date? = nil, added: Date? = nil,
                permissions: Int? = nil) {
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.added = added
        self.permissions = permissions
    }
}

public struct JournalEntry: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var date = Date()
    /// What the operation was, for "Undo <title>".
    public var title: String
    public var steps: [UndoStep]
    /// For operations done as an administrator: commands that reverse them, run behind the
    /// administrator prompt instead of `steps`.
    public var adminUndo: [Admin.Command]?
    /// For operations done as an administrator: the commands that made the change, which Redo
    /// runs again behind a new administrator prompt.
    public var adminRedo: [Admin.Command]?

    public init(title: String, steps: [UndoStep], adminUndo: [Admin.Command]? = nil, adminRedo: [Admin.Command]? = nil) {
        self.title = title
        self.steps = steps
        self.adminUndo = adminUndo
        self.adminRedo = adminRedo
    }

    /// For an administrator entry: the entry that re-applies it once it's undone (its undo and
    /// redo commands swapped), or nil when it can't be redone.
    public var adminReversal: JournalEntry? {
        guard let undo = adminUndo, let redo = adminRedo, !undo.isEmpty, !redo.isEmpty else { return nil }
        return JournalEntry(title: title, steps: [], adminUndo: redo, adminRedo: undo)
    }
}

/// The recent operations that can be undone, newest last. Kept in memory only: undo works
/// until the app quits, like undo in any other Mac app.
public struct Journal: Sendable {
    public static let limit = 50
    public private(set) var entries: [JournalEntry] = []

    public init() {}

    /// Adds an entry (ignored when it has nothing to reverse), keeping the newest `limit`.
    public mutating func append(_ entry: JournalEntry) {
        guard !entry.steps.isEmpty || !(entry.adminUndo ?? []).isEmpty else { return }
        // A retry can complete a move whose copy was already journaled. The completed
        // move now owns that output, so the earlier operation must not undo it too.
        let completed = Set(entry.steps.compactMap { step -> Transfer.PublishedMove? in
            if case let .transferMove(move, true, nil) = step { return move }
            return nil
        })
        if !completed.isEmpty {
            for index in entries.indices {
                entries[index].steps.removeAll { step in
                    if case let .transferMove(move, false, nil) = step { return completed.contains(move) }
                    return false
                }
            }
            entries.removeAll { $0.steps.isEmpty && ($0.adminUndo ?? []).isEmpty }
        }
        entries = Array((entries + [entry]).suffix(Self.limit))
    }

    public mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    /// Keep only the unresolved parts of an attempted undo.
    public mutating func retainSteps(_ steps: Set<UndoStep>, in id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].steps.removeAll { !steps.contains($0) }
        if entries[index].steps.isEmpty { entries.remove(at: index) }
    }

    public mutating func removeAll() {
        entries = []
    }
}

/// Reverses a journal entry.
public enum Undo {
    public struct Failure: Error, Equatable, Sendable {
        public var path: String
        public var message: String
        public var recoveryStep: UndoStep?

        fileprivate init(path: String, message: String, recoveryStep: UndoStep? = nil) {
            self.path = path
            self.message = message
            self.recoveryStep = recoveryStep
        }

        fileprivate init(step: UndoStep, error: Error) {
            switch step {
            case .transferMove, .trashed(_, _, true): self.init(path: step.primaryPath, message: Undo.describe(error), recoveryStep: step)
            default: self.init(path: step.primaryPath, message: Undo.describe(error))
            }
        }
    }

    /// Reverses the steps newest-first. Keeps going past failures and returns them; an empty
    /// result means everything was put back.
    public static func undo(_ entry: JournalEntry, fileManager: FileManager = .default) -> [Failure] {
        var failures: [Failure] = []
        var steps = entry.steps[...]
        while let step = steps.popLast() {
            // Consecutive renames are reversed together so swaps and cycles work.
            if case .renamed = step {
                var renames: [(URL, URL)] = []
                var current: UndoStep? = step
                while case let .renamed(from, to)? = current {
                    renames.append((URL(filePath: to), URL(filePath: from)))
                    if case .renamed? = steps.last { current = steps.popLast() } else { current = nil }
                }
                do { try BatchMove.apply(renames, fileManager: fileManager) } catch {
                    failures.append(Failure(path: renames.first?.0.path(percentEncoded: false) ?? "", message: describe(error)))
                }
                continue
            }
            do { try reverse(step, fileManager: fileManager) } catch {
                failures.append(Failure(step: step, error: error))
            }
        }
        return failures
    }

    /// Reverses an entry like `undo`, and returns the entry that would reverse the reversal
    /// (Redo), titled like the original. Nil when something failed or the entry is undone as
    /// an administrator, so there’s nothing reliable to redo.
    public static func reverse(_ entry: JournalEntry, fileManager: FileManager = .default) -> (redo: JournalEntry?, failures: [Failure]) {
        guard entry.adminUndo == nil else { return (nil, undo(entry, fileManager: fileManager)) }
        var failures: [Failure] = []
        var inverse: [UndoStep] = []
        var steps = entry.steps[...]
        while let step = steps.popLast() {
            if case .renamed = step {
                var renames: [(URL, URL)] = []
                var current: UndoStep? = step
                while case let .renamed(from, to)? = current {
                    renames.append((URL(filePath: to), URL(filePath: from)))
                    if case .renamed? = steps.last { current = steps.popLast() } else { current = nil }
                }
                do {
                    try BatchMove.apply(renames, fileManager: fileManager)
                    inverse += renames.map { .renamed(from: $0.0.path(percentEncoded: false), to: $0.1.path(percentEncoded: false)) }
                } catch {
                    failures.append(Failure(path: renames.first?.0.path(percentEncoded: false) ?? "", message: describe(error)))
                }
                continue
            }
            do { inverse += try reverseRecording(step, fileManager: fileManager) } catch {
                failures.append(Failure(step: step, error: error))
            }
        }
        guard failures.isEmpty, !inverse.isEmpty else { return (nil, failures) }
        return (JournalEntry(title: entry.title, steps: inverse), failures)
    }

    /// Reverses one step and returns, in the order they happened, the steps that undo that.
    private static func reverseRecording(_ step: UndoStep, fileManager: FileManager) throws -> [UndoStep] {
        switch step {
        case .renamed:
            return []
        case let .created(path):
            guard exists(path, fileManager) else { return [] }
            var trashed: NSURL?
            try fileManager.trashItem(at: URL(filePath: path), resultingItemURL: &trashed)
            guard let trashed = trashed as URL? else { return [] }
            return [.trashed(original: path, trashedAt: trashed.path(percentEncoded: false))]
        case let .moved(from, to):
            guard !exists(from, fileManager) else { throw UndoError.occupied(from) }
            try fileManager.moveItem(at: URL(filePath: to), to: URL(filePath: from))
            return [.moved(from: to, to: from)]
        case let .transferMove(move, sourceRemoved, trashedAt):
            return try move.reverse(sourceRemoved: sourceRemoved, trashedAt: trashedAt, fileManager: fileManager)
        case let .trashed(original, trashedAt, requireVacant):
            var recorded: [UndoStep] = []
            if exists(original, fileManager) {
                if requireVacant == true { throw UndoError.occupied(original) }
                var replaced: NSURL?
                try fileManager.trashItem(at: URL(filePath: original), resultingItemURL: &replaced)
                if let replaced = replaced as URL? {
                    recorded.append(.trashed(original: original, trashedAt: replaced.path(percentEncoded: false)))
                }
            }
            try fileManager.moveItem(at: URL(filePath: trashedAt), to: URL(filePath: original))
            return recorded + [.created(path: original)]
        case let .attributes(path, saved):
            let now = try FileAttributes.read(URL(filePath: path), fileManager: fileManager)
            let current = SavedAttributes(created: saved.created == nil ? nil : now.created,
                                          modified: saved.modified == nil ? nil : now.modified,
                                          accessed: saved.accessed == nil ? nil : now.accessed,
                                          added: saved.added == nil ? nil : now.added,
                                          permissions: saved.permissions == nil ? nil : now.permissions)
            try FileAttributes.restore(saved, on: URL(filePath: path))
            return [.attributes(path: path, saved: current)]
        case let .removedEmptyFolder(path):
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
            return [.created(path: path)]
        case let .acl(path, text):
            let current = ACL.text(URL(filePath: path))
            try ACL.restore(text: text, on: URL(filePath: path))
            return [.acl(path: path, text: current)]
        case let .flag(path, flag, was):
            let current = try Flags.value(flag, of: URL(filePath: path))
            try Flags.set(flag, to: was, on: URL(filePath: path))
            return [.flag(path: path, flag: flag, was: current)]
        }
    }

    private static func reverse(_ step: UndoStep, fileManager: FileManager) throws {
        switch step {
        case .renamed:
            break  // handled in batches above
        case let .created(path):
            guard exists(path, fileManager) else { return }
            try fileManager.trashItem(at: URL(filePath: path), resultingItemURL: nil)
        case let .moved(from, to):
            guard !exists(from, fileManager) else { throw UndoError.occupied(from) }
            try fileManager.moveItem(at: URL(filePath: to), to: URL(filePath: from))
        case let .transferMove(move, sourceRemoved, trashedAt):
            _ = try move.reverse(sourceRemoved: sourceRemoved, trashedAt: trashedAt, fileManager: fileManager)
        case let .trashed(original, trashedAt, requireVacant):
            if exists(original, fileManager) {
                if requireVacant == true { throw UndoError.occupied(original) }
                // Whatever replaced it goes to the Trash first.
                try fileManager.trashItem(at: URL(filePath: original), resultingItemURL: nil)
            }
            try fileManager.moveItem(at: URL(filePath: trashedAt), to: URL(filePath: original))
        case let .attributes(path, saved):
            try FileAttributes.restore(saved, on: URL(filePath: path))
        case let .removedEmptyFolder(path):
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
        case let .acl(path, text):
            try ACL.restore(text: text, on: URL(filePath: path))
        case let .flag(path, flag, was):
            try Flags.set(flag, to: was, on: URL(filePath: path))
        }
    }

    private static func exists(_ path: String, _ fileManager: FileManager) -> Bool {
        (try? fileManager.attributesOfItem(atPath: path)) != nil
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? UndoError { return error.description }
        return (error as NSError).localizedDescription
    }
}

enum UndoError: Error, CustomStringConvertible {
    case occupied(String)

    var description: String {
        switch self {
        case let .occupied(path): "Something is already at \(path)."
        }
    }
}

extension UndoStep {
    var primaryPath: String {
        switch self {
        case let .renamed(_, to): to
        case let .created(path): path
        case let .moved(_, to): to
        case let .transferMove(move, _, _): move.destination
        case let .trashed(original, _, _): original
        case let .attributes(path, _): path
        case let .removedEmptyFolder(path): path
        case let .acl(path, _): path
        case let .flag(path, _, _): path
        }
    }
}

/// Moves several items at once in two phases (each to a temporary name, then to its final
/// name), so swaps, cycles and case-only renames work. Rolls back on failure, and on Stop
/// (`isCancelled`, checked before each move), so it's all or nothing.
public enum BatchMove {
    public static func apply(_ moves: [(from: URL, to: URL)], fileManager: FileManager = .default,
                             isCancelled: () -> Bool = { false }) throws {
        var staged: [(temp: URL, from: URL, to: URL)] = []
        do {
            for (index, move) in moves.enumerated() {
                if isCancelled() { throw CancellationError() }
                let from = URL(filePath: PathFormat.posixPath(move.from))
                let temp = from.deletingLastPathComponent().appending(path: ".ft-move-\(UUID().uuidString)-\(index)")
                try fileManager.moveItem(at: from, to: temp)
                staged.append((temp, from, URL(filePath: PathFormat.posixPath(move.to))))
            }
        } catch {
            for item in staged.reversed() { try? fileManager.moveItem(at: item.temp, to: item.from) }
            throw error
        }
        var done: [(temp: URL, from: URL, to: URL)] = []
        do {
            for item in staged {
                if isCancelled() { throw CancellationError() }
                if (try? fileManager.attributesOfItem(atPath: item.to.path(percentEncoded: false))) != nil {
                    throw UndoError.occupied(item.to.path(percentEncoded: false))
                }
                try fileManager.moveItem(at: item.temp, to: item.to)
                done.append(item)
            }
        } catch {
            for item in done.reversed() { try? fileManager.moveItem(at: item.to, to: item.temp) }
            for item in staged.reversed() { try? fileManager.moveItem(at: item.temp, to: item.from) }
            throw error
        }
    }
}
