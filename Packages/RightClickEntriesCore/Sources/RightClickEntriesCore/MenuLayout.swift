import Foundation
import Synchronization
import UniformTypeIdentifiers

// MARK: Visibility rules

/// When a rule’s items appear. Evaluated by the extension while Finder waits, so every
/// condition looks only at the URLs (names, extensions, a trailing slash for folders).
public struct VisibilityRule: Codable, Hashable, Sendable {
    public enum Match: String, Codable, CaseIterable, Sendable {
        case all, any
        public var title: String { self == .all ? "All conditions" : "Any condition" }
    }

    public var match: Match
    public var conditions: [Condition]

    public init(match: Match = .all, conditions: [Condition] = []) {
        self.match = match
        self.conditions = conditions
    }

    /// No conditions: always shown.
    public func matches(kind: MenuKind, selection: [URL]) -> Bool {
        var fileTypes = SelectionFileTypes()
        return matches(kind: kind, selection: selection, fileTypes: &fileTypes)
    }

    func matches(kind: MenuKind, selection: [URL], fileTypes: inout SelectionFileTypes) -> Bool {
        guard !conditions.isEmpty else { return true }
        func matches(_ condition: Condition) -> Bool {
            condition.matches(kind: kind, selection: selection, fileTypes: &fileTypes)
        }
        return match == .all ? conditions.allSatisfy(matches) : conditions.contains(where: matches)
    }
}

/// Reuses filename type resolutions within one evaluation of a selection.
struct SelectionFileTypes {
    private var byExtension: [Data: UTType?] = [:]

    mutating func resolve(_ filenameExtension: String) -> UTType? {
        // The type registry can distinguish canonically equivalent spellings that Swift String compares as equal.
        let key = Data(filenameExtension.utf8)
        if let cached = byExtension[key] { return cached }
        let type = UTType(filenameExtension: filenameExtension)
        byExtension.updateValue(type, forKey: key) // Keep unsuccessful resolutions too.
        return type
    }
}

public enum ItemKind: String, Codable, CaseIterable, Sendable {
    case file, folder, app, package

    public var title: String { rawValue.capitalized }
}

public enum Condition: Codable, Hashable, Sendable {
    /// Every selected item is of this kind.
    case kind(ItemKind)
    case nameContains(String)
    case nameBeginsWith(String)
    case nameEndsWith(String)
    case nameMatches(regex: String)
    /// Every selected item has one of these extensions (no leading dot, any case).
    case fileExtension([String])
    /// Every selected item’s type conforms to this UTI, e.g. `public.image`.
    case conformsTo(String)
    case count(min: Int, max: Int?)
    case menu(Set<MenuKind>)

    public var title: String {
        switch self {
        case let .kind(kind): "Kind is \(kind.title)"
        case let .nameContains(text): "Name contains “\(text)”"
        case let .nameBeginsWith(text): "Name begins with “\(text)”"
        case let .nameEndsWith(text): "Name ends with “\(text)”"
        case let .nameMatches(regex): "Name matches /\(regex)/"
        case let .fileExtension(list): "Extension is \(list.joined(separator: ", "))"
        case let .conformsTo(uti): "Type is \(UTType(uti)?.localizedDescription ?? uti)"
        case let .count(min, max): max.map { "\(min)–\($0) items selected" } ?? "At least \(min) selected"
        case let .menu(kinds): "Menu is \(kinds.map(\.title).sorted().joined(separator: " or "))"
        }
    }

    public func matches(kind menuKind: MenuKind, selection: [URL]) -> Bool {
        var fileTypes = SelectionFileTypes()
        return matches(kind: menuKind, selection: selection, fileTypes: &fileTypes)
    }

    func matches(kind menuKind: MenuKind, selection: [URL], fileTypes: inout SelectionFileTypes) -> Bool {
        func every(_ test: (URL) -> Bool) -> Bool { !selection.isEmpty && selection.allSatisfy(test) }
        func name(_ url: URL) -> String { url.lastPathComponent }
        switch self {
        case let .kind(kind):
            return every { Self.kind(of: $0) == kind || (kind == .package && Self.kind(of: $0) == .app) }
        case let .nameContains(text):
            return every { name($0).localizedCaseInsensitiveContains(text) }
        case let .nameBeginsWith(text):
            return every { name($0).lowercased().hasPrefix(text.lowercased()) }
        case let .nameEndsWith(text):
            return every { name($0).lowercased().hasSuffix(text.lowercased()) }
        case let .nameMatches(pattern):
            guard let regex = Self.cachedRegex(for: pattern) else { return false }
            return every { regex.firstMatch(in: name($0), range: NSRange(name($0).startIndex..., in: name($0))) != nil }
        case let .fileExtension(list):
            let allowed = Set(list.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) })
            return every { allowed.contains($0.pathExtension.lowercased()) }
        case let .conformsTo(identifier):
            guard let target = UTType(identifier) else { return false }
            return every { url in
                if url.hasDirectoryPath { return UTType.folder.conforms(to: target) && Self.kind(of: url) == .folder }
                return fileTypes.resolve(url.pathExtension)?.conforms(to: target) ?? false
            }
        case let .count(min, max):
            return selection.count >= min && max.map { selection.count <= $0 } ?? true
        case let .menu(kinds):
            return kinds.contains(menuKind)
        }
    }

    /// Compiled patterns, kept across menu requests. Keyed by the pattern’s UTF-8 bytes:
    /// Swift String equality treats “é” and “e” plus a combining accent as the same, but ICU
    /// matches them differently.
    private static let regexCache = Mutex<[Data: NSRegularExpression?]>([:])

    static func cachedRegex(for pattern: String) -> NSRegularExpression? {
        let key = Data(pattern.utf8)
        if let cached = regexCache.withLock({ $0[key] }) { return cached }
        let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        regexCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll() } // Rules are few; this only bounds a long-lived process.
            cache.updateValue(regex, forKey: key) // Keep invalid patterns too.
        }
        return regex
    }

    static let packageExtensions: Set<String> = ["bundle", "framework", "plugin", "pkg", "rtfd", "xcodeproj",
                                                  "photoslibrary", "musiclibrary", "key", "pages", "numbers", "playground"]

    /// Judged from the name only: ".app" is an app, known bundle extensions are packages.
    static func kind(of url: URL) -> ItemKind {
        let ext = url.pathExtension.lowercased()
        if ext == "app" { return .app }
        if url.hasDirectoryPath { return packageExtensions.contains(ext) ? .package : .folder }
        return .file
    }
}

extension MenuKind {
    public var title: String {
        switch self {
        case .items: "Items"
        case .container: "Empty Space"
        case .sidebar: "Sidebar"
        case .toolbar: "Toolbar"
        }
    }
}

// MARK: Layout

/// Built-in commands the editor can place. Some expand into submenus of things the host
/// discovers (templates, editors, scripts).
public enum BuiltIn: String, Codable, CaseIterable, Sendable {
    case copyPath, newFile, makeSymlink, openInTerminal, openWith, rename, dates, permissions, flags, checksums,
         accessControl, compareFiles, compareFolders, showSizes, compress, scripts

    public var title: String {
        switch self {
        case .copyPath: "Copy Path ▸"
        case .newFile: "New File ▸"
        case .makeSymlink: "Make Symlink"
        case .openInTerminal: "Open in Terminal"
        case .openWith: "Open in Editor ▸"
        case .rename: "Batch Rename…"
        case .dates: "Change Dates…"
        case .permissions: "Permissions…"
        case .flags: "Toggle Flag ▸"
        case .checksums: "Checksums…"
        case .accessControl: "Access Control…"
        case .compareFiles: "Compare Files"
        case .compareFolders: "Compare Folders…"
        case .showSizes: "Show Sizes…"
        case .compress: "Compress ▸"
        case .scripts: "Scripts ▸"
        }
    }
}

public indirect enum LayoutItem: Codable, Hashable, Sendable {
    case builtIn(BuiltIn)
    /// Opens the selection in an app you chose.
    case app(AppRef)
    case script(path: String)
    case separator
    case submenu(title: String, items: [LayoutItem])
}

/// A layout item plus its per-item options.
public struct LayoutEntry: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var item: LayoutItem
    public var hideIcon = false

    public init(_ item: LayoutItem, hideIcon: Bool = false) {
        self.item = item
        self.hideIcon = hideIcon
    }
}

public struct MenuRule: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var enabled = true
    public var visibility: VisibilityRule
    public var entries: [LayoutEntry]

    public init(name: String, visibility: VisibilityRule = .init(), entries: [LayoutEntry]) {
        self.name = name
        self.visibility = visibility
        self.entries = entries
    }
}

/// The user’s menu, as edited in Settings. Rules show in order; every matching rule adds its
/// items. The host compiles it, with what it discovers, into the `MenuConfig` the extension reads.
public struct MenuLayout: Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var version = MenuLayout.currentVersion
    public var rules: [MenuRule]

    public init(rules: [MenuRule]) { self.rules = rules }

    /// The Phase 3 menu as one always-visible rule.
    public static let standard = MenuLayout(rules: [MenuRule(name: "Everything", entries: [
        .builtIn(.copyPath), .builtIn(.newFile), .builtIn(.makeSymlink), .builtIn(.openInTerminal), .builtIn(.openWith),
        .separator,
        .builtIn(.rename), .builtIn(.dates), .builtIn(.permissions), .builtIn(.flags), .builtIn(.checksums),
        .builtIn(.accessControl), .builtIn(.compareFiles), .builtIn(.compareFolders), .builtIn(.showSizes),
        .separator,
        .builtIn(.compress), .builtIn(.scripts),
    ].map { LayoutEntry($0) })])

    public static var url: URL { MenuConfigStore.directory.appending(path: "MenuLayout.json") }

    public static func load(from url: URL = url) -> MenuLayout {
        guard let data = try? Data(contentsOf: url),
              let layout = try? JSONDecoder().decode(MenuLayout.self, from: removingRetiredBuiltIns(data)),
              layout.version == currentVersion else { return .standard }
        return layout
    }

    /// Built-ins that no longer exist. Saved layouts drop them, rather than failing to load and
    /// falling back to the standard menu.
    static let retiredBuiltIns: Set<String> = ["deletePermanently", "expand", "copyTo", "moveTo"]

    /// Removes retired built-ins from saved layout JSON, plus any separators left at the end of a list.
    static func removingRetiredBuiltIns(_ data: Data) -> Data {
        func item(_ value: Any) -> [String: Any]? {
            guard let object = value as? [String: Any] else { return nil }
            return object["item"] as? [String: Any] ?? object
        }
        func isRetired(_ value: Any) -> Bool {
            guard let builtIn = item(value)?["builtIn"] as? [String: Any], let name = builtIn["_0"] as? String else { return false }
            return retiredBuiltIns.contains(name)
        }
        func prune(_ value: Any) -> Any {
            if let array = value as? [Any] {
                var kept = array.filter { !isRetired($0) }
                if kept.count < array.count {
                    while let last = kept.last, item(last)?["separator"] != nil { kept.removeLast() }
                }
                return kept.map(prune)
            }
            if let object = value as? [String: Any] { return object.mapValues(prune) }
            return value
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let cleaned = try? JSONSerialization.data(withJSONObject: prune(json)) else { return data }
        return cleaned
    }

    public func save(to url: URL = MenuLayout.url) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// What the host found on this Mac, for expanding built-ins.
public struct MenuContext: Equatable, Sendable {
    public var templates: [String] = []
    public var openWithApps: [AppRef] = []
    public var terminal: AppRef = .terminal
    public var sevenZip = false
    public var compareTool: AppRef?
    public var scripts: [Script] = []

    public init(templates: [String] = [], openWithApps: [AppRef] = [], terminal: AppRef = .terminal,
                sevenZip: Bool = false, compareTool: AppRef? = nil, scripts: [Script] = []) {
        self.templates = templates
        self.openWithApps = openWithApps
        self.terminal = terminal
        self.sevenZip = sevenZip
        self.compareTool = compareTool
        self.scripts = scripts
    }
}

extension MenuLayout {
    public func compile(_ context: MenuContext) -> MenuConfig {
        // All built-ins in this layout expand against the same discovered context.
        var defaultNodes: [MenuNode]?
        func builtInNodes(_ builtIn: BuiltIn) -> [MenuNode] {
            let nodes = defaultNodes ?? Self.defaultNodes(context)
            defaultNodes = nodes
            return Self.nodes(for: builtIn, in: nodes)
        }
        let nodes: [MenuNode] = rules.filter(\.enabled).map { rule in
            let children = rule.entries.flatMap { Self.nodes(for: $0, context, builtInNodes: builtInNodes) }
            return .group(name: rule.name, visibility: rule.visibility, children: children)
        }
        return MenuConfig(nodes: nodes)
    }

    private static func nodes(for entry: LayoutEntry, _ context: MenuContext, builtInNodes: (BuiltIn) -> [MenuNode]) -> [MenuNode] {
        let nodes: [MenuNode]
        switch entry.item {
        case .separator: return [.separator]
        case let .builtIn(builtIn): nodes = builtInNodes(builtIn)
        case let .app(app):
            nodes = [.entry(MenuEntry("Open in \(app.name)", symbol: "arrow.up.forward.app", action: .openWith(appPath: app.path),
                                      menus: [.items, .toolbar], requires: .selection))]
        case let .script(path):
            guard let script = context.scripts.first(where: { $0.url.path(percentEncoded: false) == path }) else { return [] }
            nodes = [scriptEntry(script)]
        case let .submenu(title, items):
            let children = items.flatMap {
                Self.nodes(for: LayoutEntry($0, hideIcon: entry.hideIcon), context, builtInNodes: builtInNodes)
            }
            nodes = children.isEmpty ? [] : [.submenu(title: title, symbolName: "folder", children: children)]
        }
        return entry.hideIcon ? nodes.map(\.withoutIcons) : nodes
    }

    static func scriptEntry(_ script: Script) -> MenuNode {
        let manifest = script.manifest
        return .entry(MenuEntry(script.title, symbol: manifest.symbol,
                                action: .runScript(path: script.url.path(percentEncoded: false), showsOutput: script.showsOutput),
                                menus: manifest.menus.map(Set.init) ?? Set(MenuKind.allCases),
                                requires: manifest.requires ?? .none, extensions: manifest.extensions))
    }

    /// Each built-in, exactly as `MenuConfig.makeDefault` builds it.
    public static func nodes(for builtIn: BuiltIn, _ context: MenuContext) -> [MenuNode] {
        nodes(for: builtIn, in: defaultNodes(context))
    }

    /// Expands all built-ins from one default menu for the given context.
    public static func nodesByBuiltIn(_ context: MenuContext) -> [BuiltIn: [MenuNode]] {
        let defaults = defaultNodes(context)
        return Dictionary(uniqueKeysWithValues: BuiltIn.allCases.map { ($0, nodes(for: $0, in: defaults)) })
    }

    private static func defaultNodes(_ context: MenuContext) -> [MenuNode] {
        MenuConfig.makeDefault(templates: context.templates, openWithApps: context.openWithApps,
                               terminal: context.terminal,
                               sevenZip: context.sevenZip, compareTool: context.compareTool, scripts: context.scripts).nodes
    }

    private static func nodes(for builtIn: BuiltIn, in nodes: [MenuNode]) -> [MenuNode] {
        func entry(where test: (MenuAction) -> Bool) -> [MenuNode] {
            nodes.filter { node in
                if case let .entry(entry) = node { return test(entry.action) }
                return false
            }
        }
        func submenu(_ title: String) -> [MenuNode] {
            nodes.filter { if case let .submenu(t, _, _) = $0 { return t == title } else { return false } }
        }
        switch builtIn {
        case .copyPath: return submenu("Copy Path")
        case .newFile: return submenu("New File")
        case .openWith: return submenu("Open in Editor")
        case .flags: return submenu("Toggle Flag")
        case .compress: return submenu("Compress")
        case .scripts: return submenu("Scripts")
        case .makeSymlink: return entry { $0 == .makeSymlink }
        case .openInTerminal: return entry { if case .openInTerminal = $0 { true } else { false } }
        case .rename: return entry { $0 == .rename }
        case .dates: return entry { $0 == .editDates }
        case .permissions: return entry { $0 == .editPermissions }
        case .checksums: return entry { $0 == .checksums }
        case .accessControl: return entry { $0 == .editACL }
        case .compareFiles: return entry { if case .compareFiles = $0 { true } else { false } }
        case .compareFolders: return entry { $0 == .compareFolders }
        case .showSizes: return entry { $0 == .showSizes }
        }
    }
}

extension MenuNode {
    var withoutIcons: MenuNode {
        switch self {
        case var .entry(entry):
            entry.symbolName = nil
            return .entry(entry)
        case let .submenu(title, _, children): return .submenu(title: title, symbolName: nil, children: children.map(\.withoutIcons))
        case let .group(name, visibility, children): return .group(name: name, visibility: visibility, children: children.map(\.withoutIcons))
        case .separator: return .separator
        }
    }
}
