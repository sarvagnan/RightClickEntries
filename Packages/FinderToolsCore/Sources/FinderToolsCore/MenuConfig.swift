import Foundation

/// The menu tree the extension shows. The host writes it; the extension only reads it.
public struct MenuConfig: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var nodes: [MenuNode]

    public init(nodes: [MenuNode], version: Int = MenuConfig.currentVersion) {
        self.version = version
        self.nodes = nodes
    }

    /// Every entry in depth-first order. A menu item's tag holds its index here.
    public var entries: [MenuEntry] {
        var result: [MenuEntry] = []
        func walk(_ nodes: [MenuNode]) {
            for node in nodes {
                switch node {
                case let .entry(entry): result.append(entry)
                case let .submenu(_, _, children): walk(children)
                case .separator: break
                }
            }
        }
        walk(nodes)
        return result
    }

    /// The part of the tree to show in `kind` for `selection`. Looks only at the URLs
    /// themselves (a trailing slash marks a folder), never at the disk, because Finder
    /// waits while the extension builds the menu.
    public func visibleTree(for kind: MenuKind, selection: [URL]) -> [VisibleNode] {
        var index = 0
        func build(_ nodes: [MenuNode]) -> [VisibleNode] {
            var result: [VisibleNode] = []
            for node in nodes {
                switch node {
                case let .entry(entry):
                    if entry.isVisible(in: kind, selection: selection) {
                        result.append(.entry(index: index, entry))
                    }
                    index += 1
                case let .submenu(title, symbolName, children):
                    let visible = build(children)
                    if visible.contains(where: \.isEntryOrSubmenu) {
                        result.append(.submenu(title: title, symbolName: symbolName, children: visible))
                    }
                case .separator:
                    result.append(.separator)
                }
            }
            return Self.trimSeparators(result)
        }
        return build(nodes)
    }

    static func trimSeparators(_ nodes: [VisibleNode]) -> [VisibleNode] {
        var result: [VisibleNode] = []
        for node in nodes {
            if case .separator = node, result.last.map({ !$0.isEntryOrSubmenu }) ?? true { continue }
            result.append(node)
        }
        while let last = result.last, !last.isEntryOrSubmenu { result.removeLast() }
        return result
    }
}

public indirect enum MenuNode: Codable, Hashable, Sendable {
    case entry(MenuEntry)
    case submenu(title: String, symbolName: String?, children: [MenuNode])
    case separator
}

public struct MenuEntry: Codable, Hashable, Sendable {
    public var title: String
    public var symbolName: String?
    public var action: MenuAction
    /// The Finder menus this entry appears in.
    public var menus: Set<MenuKind>
    public var requires: Requirement

    public init(_ title: String, symbol: String? = nil, action: MenuAction,
                menus: Set<MenuKind> = Set(MenuKind.allCases), requires: Requirement = .none) {
        self.title = title
        self.symbolName = symbol
        self.action = action
        self.menus = menus
        self.requires = requires
    }

    public func isVisible(in kind: MenuKind, selection: [URL]) -> Bool {
        guard menus.contains(kind) else { return false }
        switch requires {
        case .none: return true
        case .selection: return !selection.isEmpty
        case .filesOnly: return !selection.isEmpty && selection.allSatisfy { !$0.hasDirectoryPath }
        }
    }
}

public enum Requirement: String, Codable, Hashable, Sendable {
    /// Always shown; acts on the selection, or the folder when nothing is selected.
    case none
    /// Needs at least one selected item.
    case selection
    /// Needs a selection made only of files.
    case filesOnly
}

public enum VisibleNode: Equatable, Sendable {
    case entry(index: Int, MenuEntry)
    case submenu(title: String, symbolName: String?, children: [VisibleNode])
    case separator

    var isEntryOrSubmenu: Bool {
        if case .separator = self { return false }
        return true
    }
}

public struct AppRef: Codable, Hashable, Sendable {
    public var name: String
    public var path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }

    public static let terminal = AppRef(name: "Terminal", path: "/System/Applications/Utilities/Terminal.app")
}

extension MenuConfig {
    /// The Phase 1 menu. The host fills in templates and apps it finds; the extension uses
    /// `makeDefault()` with no arguments when the host has never written a config.
    public static func makeDefault(templates: [String] = [], openWithApps: [AppRef] = [],
                                   terminal: AppRef = .terminal) -> MenuConfig {
        let itemMenus: Set<MenuKind> = [.items, .toolbar]
        let folderMenus: Set<MenuKind> = [.items, .container, .toolbar]
        var nodes: [MenuNode] = [
            .submenu(title: "Copy Path", symbolName: "doc.on.clipboard", children: PathStyle.allCases.map {
                .entry(MenuEntry($0.title, action: .copyPath($0)))
            }),
        ]
        if !templates.isEmpty {
            nodes.append(.submenu(title: "New File", symbolName: "doc.badge.plus", children: templates.map {
                .entry(MenuEntry(($0 as NSString).deletingPathExtension, action: .newFile(template: $0),
                                 menus: folderMenus))
            }))
        }
        nodes.append(.entry(MenuEntry("Make Symlink", symbol: "arrowshape.turn.up.right",
                                      action: .makeSymlink, menus: itemMenus, requires: .selection)))
        nodes.append(.entry(MenuEntry("Open in \(terminal.name)", symbol: "terminal",
                                      action: .openInTerminal(appPath: terminal.path))))
        if !openWithApps.isEmpty {
            nodes.append(.submenu(title: "Open With", symbolName: "arrow.up.forward.app", children: openWithApps.map {
                .entry(MenuEntry($0.name, action: .openWith(appPath: $0.path), menus: itemMenus, requires: .selection))
            }))
        }
        nodes.append(.submenu(title: "Toggle Flag", symbolName: "flag", children: FileFlag.allCases.map {
            .entry(MenuEntry($0.title, action: .toggleFlag($0), menus: itemMenus, requires: .selection))
        }))
        nodes.append(.entry(MenuEntry("Checksums…", symbol: "number", action: .checksums,
                                      menus: itemMenus, requires: .filesOnly)))
        nodes.append(.separator)
        nodes.append(.entry(MenuEntry("Delete Permanently…", symbol: "trash.slash", action: .deleteImmediately,
                                      menus: itemMenus, requires: .selection)))
        return MenuConfig(nodes: nodes)
    }
}
