import AppKit
import FinderToolsCore
import Synchronization

/// Turns the menu config into an NSMenu.
enum MenuBuilder {
    /// Tags carry the menu kind as well as the entry index, because the action can't ask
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

    static func decode(tag: Int, config: MenuConfig) -> (MenuEntry, MenuKind)? {
        let entries = config.entries
        guard let kind = MenuKind(rawValue: tag / kindStride), entries.indices.contains(tag % kindStride) else { return nil }
        return (entries[tag % kindStride], kind)
    }
}

/// The host's menu config, reloaded only when the file's modification date changes.
/// Falls back to the built-in default if the host hasn't written one yet.
final class ConfigCache: Sendable {
    static let shared = ConfigCache()

    private struct State {
        var config = MenuConfig.makeDefault()
        var modified: Date?
    }

    private let state = Mutex(State())

    var config: MenuConfig {
        let url = MenuConfigStore.configURL
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
        return state.withLock { state in
            if modified != state.modified {
                state.modified = modified
                state.config = modified == nil ? .makeDefault() : ((try? MenuConfigStore.load(from: url)) ?? .makeDefault())
            }
            return state.config
        }
    }
}
