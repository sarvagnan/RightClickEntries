import AppKit
import RightClickEntriesCore
import Synchronization

/// Turns the menu config into an NSMenu.
enum MenuBuilder {
    /// Tags carry the menu kind as well as the entry index, because the action can’t ask
    /// Finder which menu it came from.
    private static let kindStride = 10_000

    static func menu(for kind: MenuKind, selection: [URL], config: MenuConfig, action: Selector) -> NSMenu {
        let menu = NSMenu(title: "")
        add(config.visibleTree(for: kind, selection: selection), to: menu, kind: kind, action: action)
        return menu
    }

    private static func add(_ nodes: [VisibleNode], to menu: NSMenu, kind: MenuKind, action: Selector) {
        for node in nodes {
            switch node {
            case let .entry(index, entry):
                let item = NSMenuItem(title: entry.title, action: action, keyEquivalent: "")
                item.image = entry.symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                item.tag = kind.rawValue * kindStride + index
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

    /// The entry index that stands for RightClickEntries' Undo item rather than a config entry.
    private static let undoIndex = kindStride - 1

    /// Adds "Undo <operation>" at the end of the menu, where RightClickEntries' other items are.
    static func addUndo(_ state: UndoAnnouncement.State, to menu: NSMenu, kind: MenuKind, action: Selector) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let item = NSMenuItem(title: state.title, action: action, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        item.tag = kind.rawValue * kindStride + undoIndex
        menu.addItem(item)
    }

    /// The menu kind, when `tag` is the Undo item's.
    static func undoKind(tag: Int) -> MenuKind? {
        tag % kindStride == undoIndex ? MenuKind(rawValue: tag / kindStride) : nil
    }

    static func decode(tag: Int, config: MenuConfig) -> (MenuEntry, MenuKind)? {
        let entries = config.entries
        guard let kind = MenuKind(rawValue: tag / kindStride), entries.indices.contains(tag % kindStride) else { return nil }
        return (entries[tag % kindStride], kind)
    }
}

/// What the host says Undo would reverse, kept up to date by its notifications. Undo lives
/// only in the host's memory, so nothing about it is on disk.
final class UndoCache: Sendable {
    static let shared = UndoCache()
    static let hostID = "local.rightclickentries.RightClickEntries"

    private let state = Mutex<UndoAnnouncement.State?>(nil)
    private let observer = Mutex<NSObjectProtocol?>(nil)

    /// The operation to offer, or nil when there's none or the host isn't running (it can
    /// quit without a chance to say so).
    var current: UndoAnnouncement.State? {
        guard let state = state.withLock({ $0 }),
              !NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostID).isEmpty else { return nil }
        return state
    }

    /// Starts listening, once per process, and asks the host for the current state.
    func start() {
        let center = DistributedNotificationCenter.default()
        observer.withLock { observer in
            guard observer == nil else { return }
            observer = center.addObserver(forName: UndoAnnouncement.changed, object: nil, queue: .main) { note in
                let decoded = UndoAnnouncement.decode(note.object as? String)
                self.state.withLock { $0 = decoded }
            }
        }
        center.postNotificationName(UndoAnnouncement.request, object: nil, userInfo: nil, deliverImmediately: true)
    }
}

/// The host’s menu config, reloaded only when the file changes. The host replaces it
/// atomically, so a new file number catches saves that land within the same timestamp.
/// Falls back to the built-in default if the host hasn’t written one yet.
final class ConfigCache: Sendable {
    static let shared = ConfigCache()

    private struct Stamp: Equatable {
        var modified: Date
        var fileNumber: Int
    }

    private struct State {
        var config = MenuConfig.makeDefault()
        var stamp: Stamp?
    }

    private let state = Mutex(State())

    var config: MenuConfig {
        let url = MenuConfigStore.configURL
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        let stamp = (attributes?[.modificationDate] as? Date).map {
            Stamp(modified: $0, fileNumber: (attributes?[.systemFileNumber] as? NSNumber)?.intValue ?? 0)
        }
        return state.withLock { state in
            if stamp != state.stamp {
                state.stamp = stamp
                state.config = stamp == nil ? .makeDefault() : ((try? MenuConfigStore.load(from: url)) ?? .makeDefault())
            }
            return state.config
        }
    }
}
