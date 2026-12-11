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
        var existingPaths = Set<String>(minimumCapacity: entries.count)
        var shown: [Entry] = []
        shown.reserveCapacity(entries.count + known.count)
        for entry in entries {
            existingPaths.insert(entry.path)
            if exists(entry.path) { shown.append(entry) }
        }
        let removedSet = Set(removed)
        for path in known where !existingPaths.contains(path) && !removedSet.contains(path) {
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
        var present = [Bool](repeating: false, count: entries.count)
        var existingPaths = Set<String>(minimumCapacity: entries.count)
        var shown: [Entry] = []
        shown.reserveCapacity(entries.count + known.count)
        for (index, entry) in entries.enumerated() {
            existingPaths.insert(entry.path)
            if exists(entry.path) {
                present[index] = true
                shown.append(entry)
            }
        }
        let removedSet = Set(removed)
        for path in known where !existingPaths.contains(path) && !removedSet.contains(path) {
            shown.append(Entry(path: path, isOn: true))
        }

        change(&shown)

        // Each missing app goes back after the app that was in front of it.
        let shownPaths = Set(shown.map(\.path))
        var leading: [Entry] = []
        var afterAnchor: [String: [Entry]] = [:]
        var currentAnchor: String?
        var missingCount = 0

        for (index, entry) in entries.enumerated() {
            if shownPaths.contains(entry.path) {
                currentAnchor = entry.path
            } else if !present[index] {
                missingCount += 1
                if let anchor = currentAnchor {
                    afterAnchor[anchor, default: []].append(entry)
                } else {
                    leading.append(entry)
                }
            }
        }

        if missingCount == 0 {
            entries = shown
            return
        }

        var result: [Entry] = []
        result.reserveCapacity(shown.count + missingCount)
        result.append(contentsOf: leading)
        for entry in shown {
            result.append(entry)
            if let trailing = afterAnchor.removeValue(forKey: entry.path) {
                result.append(contentsOf: trailing)
            }
        }
        entries = result
    }
}
