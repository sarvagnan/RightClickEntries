/// Finder's Open in Editor submenu as arranged in Settings: apps in order, each on or off.
///
/// Until it's edited, the list is the known editors found on this Mac, all on. A known editor
/// installed later joins the end, on, unless it was removed. An app that's gone keeps its place
/// in `entries` (it comes back if reinstalled at the same path) but isn't shown.
public struct EditorList: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var path: String
        public var isOn: Bool

        public init(path: String, isOn: Bool) {
            self.path = path
            self.isOn = isOn
        }
    }

    public var entries: [Entry]
    /// Apps taken out of the list, so known editors don't come back on their own.
    public var removed: [String]

    public init(entries: [Entry] = [], removed: [String] = []) {
        self.entries = entries
        self.removed = removed
    }

    /// The list as Settings shows it. `known` is the paths of the known editors on this Mac,
    /// in their default order.
    public func shown(known: [String], exists: (String) -> Bool) -> [Entry] {
        var shown = entries.filter { exists($0.path) }
        for path in known where !entries.contains(where: { $0.path == path }) && !removed.contains(path) {
            shown.append(Entry(path: path, isOn: true))
        }
        return shown
    }

    /// What Finder's submenu lists, in order.
    public func menuPaths(known: [String], exists: (String) -> Bool) -> [String] {
        shown(known: known, exists: exists).filter(\.isOn).map(\.path)
    }

    public mutating func setOn(_ isOn: Bool, for path: String, known: [String], exists: (String) -> Bool) {
        edit(known: known, exists: exists) { shown in
            if let index = shown.firstIndex(where: { $0.path == path }) { shown[index].isOn = isOn }
        }
    }

    /// Moves `path` in front of `target`, or to the end when `target` is nil.
    public mutating func move(_ path: String, before target: String?, known: [String], exists: (String) -> Bool) {
        guard path != target else { return }
        edit(known: known, exists: exists) { shown in
            guard let index = shown.firstIndex(where: { $0.path == path }) else { return }
            let entry = shown.remove(at: index)
            let destination = target.flatMap { target in shown.firstIndex { $0.path == target } } ?? shown.endIndex
            shown.insert(entry, at: destination)
        }
    }

    public mutating func remove(_ path: String, known: [String], exists: (String) -> Bool) {
        edit(known: known, exists: exists) { shown in shown.removeAll { $0.path == path } }
        entries.removeAll { $0.path == path }
        if !removed.contains(path) { removed.append(path) }
    }

    /// Adds `path` at the end, on. An app already listed is just turned on.
    public mutating func add(_ path: String, known: [String], exists: (String) -> Bool) {
        removed.removeAll { $0 == path }
        edit(known: known, exists: exists) { shown in
            if let index = shown.firstIndex(where: { $0.path == path }) {
                shown[index].isOn = true
            } else {
                shown.append(Entry(path: path, isOn: true))
            }
        }
    }

    /// Applies `change` to the shown list and keeps the entries for apps that are gone.
    private mutating func edit(known: [String], exists: (String) -> Bool, _ change: (inout [Entry]) -> Void) {
        var shown = shown(known: known, exists: exists)
        change(&shown)
        // Each missing app goes back after the app that was in front of it.
        var result = shown
        for (index, entry) in entries.enumerated() where !exists(entry.path) && !shown.contains(where: { $0.path == entry.path }) {
            let before = entries[..<index].last { earlier in result.contains { $0.path == earlier.path } }
            let at = before.flatMap { before in result.firstIndex { $0.path == before.path } }.map { $0 + 1 } ?? 0
            result.insert(entry, at: at)
        }
        entries = result
    }
}
