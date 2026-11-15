import Foundation

/// The menu tree the extension shows. The host writes it; the extension only reads it.
public struct MenuConfig: Codable, Hashable, Sendable {
    public static let currentVersion = 2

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
                case let .submenu(_, _, children), let .group(_, _, children): walk(children)
                case .separator: break
                }
            }
        }
        walk(nodes)
        return result
    }

    /// Names of the rule groups whose conditions match, for the rule test area.
    public func matchingGroups(for kind: MenuKind, selection: [URL]) -> [String] {
        nodes.compactMap { node in
            if case let .group(name, visibility, _) = node, visibility.matches(kind: kind, selection: selection) { return name }
            return nil
        }
    }

    /// The part of the tree to show in `kind` for `selection`. Looks only at the URLs
    /// themselves (a trailing slash marks a folder), never at the disk, because Finder
    /// waits while the extension builds the menu.
    public func visibleTree(for kind: MenuKind, selection: [URL]) -> [VisibleNode] {
        var index = 0
        func count(_ nodes: [MenuNode]) -> Int {
            nodes.reduce(0) { total, node in
                switch node {
                case .entry: total + 1
                case let .submenu(_, _, children), let .group(_, _, children): total + count(children)
                case .separator: total
                }
            }
        }
        func build(_ nodes: [MenuNode]) -> [VisibleNode] {
            var result: [VisibleNode] = []
            for node in nodes {
                switch node {
                case let .group(_, visibility, children):
                    // A rule's items appear inline when it matches; indices still advance when it doesn't.
                    if visibility.matches(kind: kind, selection: selection) {
                        result.append(.separator)
                        result.append(contentsOf: build(children))
                        result.append(.separator)
                    } else {
                        index += count(children)
                    }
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
    /// A rule from the menu layout: its children show, inline, only when `visibility` matches.
    case group(name: String, visibility: VisibilityRule, children: [MenuNode])
}

public struct MenuEntry: Codable, Hashable, Sendable {
    public var title: String
    public var symbolName: String?
    public var action: MenuAction
    /// The Finder menus this entry appears in.
    public var menus: Set<MenuKind>
    public var requires: Requirement
    /// Only for selections whose items all have one of these extensions.
    public var extensions: [String]?

    public init(_ title: String, symbol: String? = nil, action: MenuAction,
                menus: Set<MenuKind> = Set(MenuKind.allCases), requires: Requirement = .none, extensions: [String]? = nil) {
        self.title = title
        self.symbolName = symbol
        self.action = action
        self.menus = menus
        self.requires = requires
        self.extensions = extensions
    }

    public func isVisible(in kind: MenuKind, selection: [URL]) -> Bool {
        guard menus.contains(kind) else { return false }
        if let extensions, !extensions.isEmpty {
            let allowed = Set(extensions.map { $0.lowercased() })
            guard !selection.isEmpty, selection.allSatisfy({ allowed.contains($0.pathExtension.lowercased()) }) else { return false }
        }
        switch requires {
        case .none: return true
        case .selection: return !selection.isEmpty
        case .filesOnly: return !selection.isEmpty && selection.allSatisfy { !$0.hasDirectoryPath }
        case .archives: return !selection.isEmpty && selection.allSatisfy { !$0.hasDirectoryPath && Archiver.isArchive($0) }
        case .exactlyTwoFiles: return selection.count == 2 && selection.allSatisfy { !$0.hasDirectoryPath }
        case .exactlyTwoFolders: return selection.count == 2 && selection.allSatisfy(\.hasDirectoryPath)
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
    /// Needs a selection made only of archives (judged by extension).
    case archives
    case exactlyTwoFiles
    case exactlyTwoFolders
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
                                   terminal: AppRef = .terminal, recentFolders: [String] = [],
                                   sevenZip: Bool = false, compareTool: AppRef? = nil,
                                   scripts: [Script] = []) -> MenuConfig {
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
        nodes.append(.separator)
        nodes.append(.entry(MenuEntry("Batch Rename…", symbol: "pencil", action: .rename, menus: itemMenus, requires: .selection)))
        nodes.append(.entry(MenuEntry("Change Dates…", symbol: "calendar", action: .editDates,
                                      menus: itemMenus, requires: .selection)))
        nodes.append(.entry(MenuEntry("Permissions…", symbol: "lock.shield", action: .editPermissions,
                                      menus: itemMenus, requires: .selection)))
        nodes.append(.submenu(title: "Toggle Flag", symbolName: "flag", children: FileFlag.allCases.map {
            .entry(MenuEntry($0.title, action: .toggleFlag($0), menus: itemMenus, requires: .selection))
        }))
        nodes.append(.entry(MenuEntry("Checksums…", symbol: "number", action: .checksums,
                                      menus: itemMenus, requires: .filesOnly)))
        nodes.append(.entry(MenuEntry("Access Control…", symbol: "person.2.badge.key", action: .editACL,
                                      menus: itemMenus, requires: .selection)))
        if let compareTool {
            nodes.append(.entry(MenuEntry("Compare in \(compareTool.name)", symbol: "rectangle.split.2x1",
                                          action: .compareFiles(tool: compareTool.path), menus: itemMenus, requires: .exactlyTwoFiles)))
        }
        nodes.append(.entry(MenuEntry("Compare Folders…", symbol: "rectangle.split.2x1.fill", action: .compareFolders,
                                      menus: itemMenus, requires: .exactlyTwoFolders)))
        nodes.append(.entry(MenuEntry("Show Sizes…", symbol: "chart.pie", action: .showSizes)))
        nodes.append(.separator)
        let formats = ArchiveFormat.allCases.filter { sevenZip || !$0.needsSevenZip }
        var compress: [MenuNode] = formats.map {
            .entry(MenuEntry($0.title, action: .compress($0, withPassword: false), menus: itemMenus, requires: .selection))
        }
        if sevenZip {
            compress.append(.entry(MenuEntry("7z with Password…", action: .compress(.sevenZip, withPassword: true),
                                             menus: itemMenus, requires: .selection)))
        }
        nodes.append(.submenu(title: "Compress", symbolName: "archivebox", children: compress))
        nodes.append(.entry(MenuEntry("Expand", symbol: "archivebox.fill", action: .expand, menus: itemMenus, requires: .archives)))
        for (title, symbol, make) in [("Copy To", "doc.on.doc", { MenuAction.copyTo(folder: $0) }),
                                      ("Move To", "folder", { MenuAction.moveTo(folder: $0) })] as [(String, String, (String?) -> MenuAction)] {
            var children: [MenuNode] = recentFolders.map {
                .entry(MenuEntry(($0 as NSString).lastPathComponent, action: make($0), menus: itemMenus, requires: .selection))
            }
            if !children.isEmpty { children.append(.separator) }
            children.append(.entry(MenuEntry("Choose Folder…", action: make(nil), menus: itemMenus, requires: .selection)))
            nodes.append(.submenu(title: title, symbolName: symbol, children: children))
        }
        if !scripts.isEmpty {
            nodes.append(.submenu(title: "Scripts", symbolName: "applescript", children: scripts.map { script in
                let manifest = script.manifest
                return .entry(MenuEntry(script.title, symbol: manifest.symbol,
                                        action: .runScript(path: script.url.path(percentEncoded: false), showsOutput: script.showsOutput),
                                        menus: manifest.menus.map(Set.init) ?? Set(MenuKind.allCases),
                                        requires: manifest.requires ?? .none, extensions: manifest.extensions))
            }))
        }
        nodes.append(.separator)
        nodes.append(.entry(MenuEntry("Delete Permanently…", symbol: "trash.slash", action: .deleteImmediately,
                                      menus: itemMenus, requires: .selection)))
        return MenuConfig(nodes: nodes)
    }
}
