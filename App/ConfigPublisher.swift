import AppKit
import RightClickEntriesCore
import Observation
import os

/// Writes the menu config the extension reads, and rewrites it when templates or settings change.
@MainActor @Observable
final class ConfigPublisher {
    static let terminalPathKey = "terminalAppPath"
    static let compareToolKey = "compareTool"

    /// Terminals offered in Settings, by bundle identifier.
    static let knownTerminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty",
    ]

    /// Editors added to Open With when installed.
    static let knownEditors = [
        "com.apple.TextEdit", "com.microsoft.VSCode", "dev.zed.Zed", "com.barebones.bbedit",
        "com.sublimetext.4", "com.panic.Nova", "com.apple.dt.Xcode",
    ]

    @ObservationIgnored private let log = Logger(subsystem: "com.sarvagnan.RightClickEntries", category: "ConfigPublisher")
    @ObservationIgnored private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    /// Goes up on every publish, including when the Templates or Scripts folder changes,
    /// so views listing those folders know to reload.
    private(set) var revision = 0
    @ObservationIgnored private var cachedContext: (revision: Int, context: MenuContext)?
    private(set) var lastPublished: MenuConfig?
    private(set) var lastError: String?

    static func installedApps(_ bundleIDs: [String]) -> [AppRef] {
        bundleIDs.compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            let name = FileManager.default.displayName(atPath: url.path(percentEncoded: false))
            return AppRef(name: (name as NSString).deletingPathExtension, path: url.path(percentEncoded: false))
        }
    }

    var compareTool: CompareTool? {
        let installed = CompareTool.installed
        let chosen = UserDefaults.standard.string(forKey: Self.compareToolKey).flatMap(CompareTool.init(rawValue:))
        return installed.first { $0 == chosen } ?? installed.first
    }

    var terminal: AppRef {
        let installed = Self.installedApps(Self.knownTerminals)
        let chosen = UserDefaults.standard.string(forKey: Self.terminalPathKey)
        return installed.first { $0.path == chosen } ?? installed.first ?? .terminal
    }

    /// What’s on this Mac right now, for expanding the layout’s built-ins.
    func makeContext() -> MenuContext {
        let recents = (UserDefaults.standard.stringArray(forKey: AppModel.recentFoldersKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
        return MenuContext(templates: Templates.list(in: MenuConfigStore.templatesURL),
                           openWithApps: Self.installedApps(Self.knownEditors),
                           terminal: terminal, recentFolders: recents,
                           sevenZip: Archiver.sevenZipPath() != nil,
                           compareTool: compareTool.flatMap { tool in tool.executable.map { AppRef(name: tool.title, path: $0) } },
                           scripts: ScriptCatalog.load())
    }

    /// The context, made once per publish, for menus that are rebuilt often (the Finder
    /// Selection menu): reading the Templates and Scripts folders and the installed editors
    /// every time would be wasteful.
    /// The apps people added to Finder's menu themselves (Add ▸ App…), once per publish.
    func customApps() -> [AppRef] {
        if let cachedApps, cachedApps.revision == revision { return cachedApps.apps }
        func apps(_ items: [LayoutItem]) -> [AppRef] {
            items.flatMap { item -> [AppRef] in
                switch item {
                case let .app(app): [app]
                case let .submenu(_, children): apps(children)
                default: []
                }
            }
        }
        var seen = Set<String>()
        let found = apps(MenuLayout.load().rules.flatMap { $0.entries.map(\.item) }).filter { seen.insert($0.path).inserted }
        cachedApps = (revision, found)
        return found
    }
    @ObservationIgnored private var cachedApps: (revision: Int, apps: [AppRef])?

    func currentContext() -> MenuContext {
        if let cachedContext, cachedContext.revision == revision { return cachedContext.context }
        let context = makeContext()
        cachedContext = (revision, context)
        return context
    }

    /// The saved menu layout (or the standard one), compiled for the extension.
    func makeConfig() -> MenuConfig {
        MenuLayout.load().compile(makeContext())
    }

    /// Seeds templates on first run, then writes the config if it changed.
    func publish() {
        do {
            try Templates.seedIfNeeded(at: MenuConfigStore.templatesURL)
            // The App Store edition can't write to its scripts folder until the user allows it.
            if Edition.isAppStore { try? ScriptCatalog.seedIfNeeded() } else { try ScriptCatalog.seedIfNeeded() }
            let config = makeConfig()
            if (try? MenuConfigStore.load()) != config {
                try MenuConfigStore.save(config)
                log.info("Published menu config with \(config.entries.count) entries")
            }
            lastPublished = config
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            log.error("Couldn’t publish the menu config: \(error.localizedDescription, privacy: .public)")
        }
        revision += 1
        watch(MenuConfigStore.templatesURL)
        watch(ScriptCatalog.folder)
    }

    /// Republishes when something in a watched folder is added, removed or renamed.
    private func watch(_ folder: URL) {
        let key = folder.path(percentEncoded: false)
        guard watchers[key] == nil else { return }
        let fd = open(key, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.watchers[key]?.cancel()
                self?.watchers[key] = nil
                self?.publish()
            }
        }
        source.setCancelHandler { close(fd) }
        watchers[key] = source
        source.resume()
    }
}
