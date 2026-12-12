import AppKit
import RightClickEntriesCore
import Synchronization

/// Turns the menu config into an NSMenu.
enum MenuBuilder {
    struct Click: Sendable {
        let title: String
        let action: MenuAction
        let kind: MenuKind
    }

    private struct Tags {
        // Finder preserves the integer tag across copies. Start at a fresh random
        // offset each process to make collisions with prior processes negligible.
        var next = Int.random(in: (1 << 32)...(Int.max - 1))
        var clicks: [Int: Click] = [:]
    }

    private static let tags = Mutex(Tags())
    private static let retainedClickCount = 4096

    private static func register(_ click: Click) -> Int {
        tags.withLock { tags in
            guard tags.next < Int.max else { return 0 }
            let tag = tags.next
            tags.next += 1
            tags.clicks[tag] = click
            tags.clicks.removeValue(forKey: tag - retainedClickCount)
            return tag
        }
    }

    static func resolve(tag: Int, currentUndo: @autoclosure () -> UndoAnnouncement.State?) -> Click? {
        guard let click = tags.withLock({ $0.clicks[tag] }) else { return nil }
        if case let .undo(id) = click.action, currentUndo()?.id != id { return nil }
        return click
    }

    static func menu(for kind: MenuKind, selection: [URL], config: MenuConfig, action: Selector) -> NSMenu {
        let menu = NSMenu(title: "")
        add(config.visibleTree(for: kind, selection: selection), to: menu, kind: kind, action: action)
        return menu
    }

    private static func add(_ nodes: [VisibleNode], to menu: NSMenu, kind: MenuKind, action: Selector) {
        for node in nodes {
            switch node {
            case let .entry(_, entry):
                let item = NSMenuItem(title: entry.title, action: action, keyEquivalent: "")
                item.image = entry.symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                item.tag = register(Click(title: entry.title, action: entry.action, kind: kind))
                menu.addItem(item)
            case let .submenu(title, symbolName, children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                let submenu = NSMenu(title: title)
                add(children, to: submenu, kind: kind, action: action)
                item.submenu = submenu
                menu.addItem(item)
            case .separator:
                menu.addItem(.separator())
            }
        }
    }

    /// Adds "Undo <operation>" at the end of the menu, where RightClickEntries' other items are.
    static func addUndo(_ state: UndoAnnouncement.State, to menu: NSMenu, kind: MenuKind, action: Selector) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let item = NSMenuItem(title: state.title, action: action, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        item.tag = register(Click(title: state.title, action: .undo(id: state.id), kind: kind))
        menu.addItem(item)
    }
}

/// What the host says Undo would reverse, kept up to date by its notifications. Undo lives
/// only in the host's memory, so nothing about it is on disk.
final class UndoCache: Sendable {
    static let shared = UndoCache()
    static let hostID = "com.sarvagnan.RightClickEntries"

    private struct State {
        var hosts: [NSRunningApplication] = []
        var undo: UndoAnnouncement.State?
    }

    private struct Observers {
        let undo: NSObjectProtocol
        let hosts: NSKeyValueObservation
    }

    private let state = Mutex(State())
    private let observers = Mutex<Observers?>(nil)

    /// The operation to offer, or nil when there's none or the host isn't running (it can
    /// quit without a chance to say so).
    var current: UndoAnnouncement.State? {
        let snapshot = state.withLock { $0 }
        // Termination can become visible on a retained app before the workspace list changes.
        guard let undo = snapshot.undo, snapshot.hosts.contains(where: { !$0.isTerminated }) else { return nil }
        return undo
    }

    /// Watches host instances and their Undo publications, once per extension process.
    func start() {
        observers.withLock { observers in
            guard observers == nil else { return }
            let center = DistributedNotificationCenter.default()
            let undo = center.addObserver(forName: UndoAnnouncement.changed, object: nil, queue: .main) { note in
                let decoded = UndoAnnouncement.decode(note.object as? String)
                self.state.withLock { state in
                    state.undo = state.hosts.isEmpty ? nil : decoded
                }
            }
            let hosts = NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { workspace, _ in
                let hosts = workspace.runningApplications.filter { $0.bundleIdentifier == Self.hostID }
                let requestUndo = self.state.withLock { state in
                    guard state.hosts != hosts else { return false }
                    // Undo history belongs to the old process, even if a replacement is already running.
                    state = State(hosts: hosts)
                    return !hosts.isEmpty
                }
                if requestUndo {
                    center.postNotificationName(UndoAnnouncement.request, object: nil, userInfo: nil, deliverImmediately: true)
                }
            }
            observers = Observers(undo: undo, hosts: hosts)
        }
    }
}
