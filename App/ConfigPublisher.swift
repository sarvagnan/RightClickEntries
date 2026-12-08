import AppKit
import Observation
import RightClickEntriesCore
import os

/// Writes the menu config the extension reads, and rewrites it when templates or settings change.
@MainActor @Observable
final class ConfigPublisher {
    private typealias CompiledLayout = (layout: MenuLayout, config: MenuConfig)

    nonisolated static let terminalPathKey = "terminalAppPath"
    nonisolated static let compareToolKey = "compareTool"
    nonisolated static let editorListKey = "openInEditorList"

    /// Terminals offered in Settings, by bundle identifier. Settings ▸ Other… adds any other app.
    nonisolated static let knownTerminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty",
    ]

    /// Editors in Open in Editor when installed, until Settings ▸ General ▸ Open in Editor
    /// changes the list (`EditorList`).
    nonisolated static let knownEditors = [
        "com.apple.TextEdit", "com.microsoft.VSCode", "dev.zed.Zed", "com.barebones.bbedit",
        "com.sublimetext.4", "com.panic.Nova", "com.apple.dt.Xcode",
    ]

    @ObservationIgnored private let log = Logger(subsystem: "com.sarvagnan.RightClickEntries", category: "ConfigPublisher")
    @ObservationIgnored private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var nextPublish: ContinuousClock.Instant?
    @ObservationIgnored private var verifySavedConfig = false
    @ObservationIgnored private var latestLayout: MenuLayout
    /// Goes up when a full refresh finishes. Views listing Templates or Scripts reload then.
    private(set) var revision = 0
    /// Goes up when the Finder Menu editor saves the layout. That doesn't change the context, so
    /// typing in the editor doesn't reread the folders or look up apps.
    private(set) var layoutRevision = 0
    @ObservationIgnored private var cachedContext: MenuContext?
    @ObservationIgnored private var cachedCompilation: CompiledLayout?
    @ObservationIgnored private var cachedSelectionNodes: [BuiltIn: [MenuNode]]?
    private(set) var lastPublished: MenuConfig?
    private(set) var lastError: String?

    init(initialLayout: MenuLayout) {
        latestLayout = initialLayout
    }

    /// The apps from `bundleIDs` on this Mac, then those of `extra` (paths picked with Other… or
    /// Add App…) that aren't among them and are still there.
    nonisolated static func installedApps(_ bundleIDs: [String], including extra: [String] = []) -> [AppRef] {
        var apps = bundleIDs.compactMap { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).flatMap { app(at: $0.path(percentEncoded: false)) }
        }
        for path in extra where !apps.contains(where: { $0.path == path }) {
            if let app = app(at: path) { apps.append(app) }
        }
        return apps
    }

    nonisolated static func app(at path: String) -> AppRef? {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        let name = FileManager.default.displayName(atPath: path)
        return AppRef(name: (name as NSString).deletingPathExtension, path: path)
    }

    nonisolated static func installedTerminals() -> [AppRef] {
        installedApps(knownTerminals, including: [UserDefaults.standard.string(forKey: terminalPathKey)].compactMap(\.self))
    }

    /// The choices for editing scripts and templates: the known editors, the apps in Open in
    /// Editor's list and the one picked with Other….
    nonisolated static func installedEditors() -> [AppRef] {
        let list = editorList().entries.map(\.path)
        return installedApps(knownEditors, including: list + [UserDefaults.standard.string(forKey: Editing.editorKey)].compactMap(\.self))
    }

    // MARK: Open in Editor

    nonisolated static func editorList() -> EditorList {
        UserDefaults.standard.data(forKey: editorListKey).flatMap { try? JSONDecoder().decode(EditorList.self, from: $0) } ?? EditorList()
    }

    /// Nil goes back to the editors found on this Mac.
    nonisolated static func saveEditorList(_ list: EditorList?) {
        if let list, let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: editorListKey)
        } else {
            UserDefaults.standard.removeObject(forKey: editorListKey)
        }
    }

    /// The known editors on this Mac, in their default order.
    nonisolated static func knownEditorPaths() -> [String] { installedApps(knownEditors).map(\.path) }

    nonisolated static func appExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// What Finder's Open in Editor lists.
    nonisolated static func openInEditorApps() -> [AppRef] {
        editorList().menuPaths(known: knownEditorPaths(), exists: appExists).compactMap(app(at:))
    }

    /// Asks for any app, for Add ▸ App… and Settings' Other… and Add App…, as a sheet on the
    /// window in front. Nil if cancelled.
    static func chooseApp(prompt: String, message: String? = nil) async -> AppRef? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.prompt = prompt
        if let message { panel.message = message }
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await withCheckedContinuation { continuation in panel.begin { continuation.resume(returning: $0) } }
        }
        guard response == .OK, let url = panel.url else { return nil }
        return app(at: url.path(percentEncoded: false))
    }

    private nonisolated static func selectedCompareTool() -> CompareTool? {
        let installed = CompareTool.installed
        let chosen = UserDefaults.standard.string(forKey: compareToolKey).flatMap(CompareTool.init(rawValue:))
        return installed.first { $0 == chosen } ?? installed.first
    }

    nonisolated static func selectedTerminal() -> AppRef {
        let installed = installedTerminals()
        let chosen = UserDefaults.standard.string(forKey: terminalPathKey)
        return installed.first { $0.path == chosen } ?? installed.first ?? .terminal
    }

    /// What’s on this Mac right now, for expanding the layout’s built-ins.
    private nonisolated static func makeContext() -> MenuContext {
        let recents = (UserDefaults.standard.stringArray(forKey: AppModel.recentFoldersKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
        return MenuContext(templates: Templates.list(in: MenuConfigStore.templatesURL),
                           openWithApps: openInEditorApps(),
                           terminal: selectedTerminal(), recentFolders: recents,
                           sevenZip: Archiver.sevenZipPath() != nil,
                           compareTool: selectedCompareTool().flatMap { tool in tool.executable.map { AppRef(name: tool.title, path: $0) } },
                           scripts: ScriptCatalog.load())
    }

    /// The apps people added to Finder's menu themselves (Add ▸ App…), once per layout change.
    func customApps() -> [AppRef] {
        if let cachedApps, cachedApps.revision == layoutRevision { return cachedApps.apps }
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
        let found = apps(latestLayout.rules.flatMap { $0.entries.map(\.item) }).filter { seen.insert($0.path).inserted }
        cachedApps = (layoutRevision, found)
        return found
    }
    @ObservationIgnored private var cachedApps: (revision: Int, apps: [AppRef])?

    /// Views observe the revision and use the latest completed context while a refresh runs.
    func currentContext() -> MenuContext {
        _ = revision
        return cachedContext ?? MenuContext()
    }

    /// All Finder Selection groups use the same built-ins until the context changes.
    func finderSelectionNodes() -> [BuiltIn: [MenuNode]] {
        let context = currentContext()
        if let cachedSelectionNodes { return cachedSelectionNodes }
        let nodes = MenuLayout.nodesByBuiltIn(context)
        cachedSelectionNodes = nodes
        return nodes
    }

    /// Publication and Preview share a compilation for the same layout and context.
    func compiledConfig(for layout: MenuLayout) -> MenuConfig {
        let context = currentContext()
        if let cachedCompilation, cachedCompilation.layout == layout { return cachedCompilation.config }
        let config = layout.compile(context)
        cachedCompilation = (layout, config)
        return config
    }

    /// Requests a full refresh. Callers that depend on the saved config can await it.
    @discardableResult
    func publish(repairing: Bool = false) -> Task<Void, Never> {
        if repairing { verifySavedConfig = true }
        return schedulePublish(after: .zero)
    }

    /// Coalesces editor saves and directory events into the same catalog refresh.
    @discardableResult
    func catalogChanged() -> Task<Void, Never> {
        schedulePublish(after: .milliseconds(120))
    }

    private func schedulePublish(after delay: Duration) -> Task<Void, Never> {
        nextPublish = .now.advanced(by: delay)
        if let publishTask { return publishTask }
        let task = Task { [weak self] in
            if let self { await publishPending() }
        }
        publishTask = task
        return task
    }

    private func publishPending() async {
        defer { publishTask = nil }
        while let deadline = nextPublish {
            if deadline > .now {
                try? await Task.sleep(until: deadline, clock: .continuous)
                continue
            }
            nextPublish = nil
            let seedError = await Task.detached(priority: .userInitiated) { Self.seedCatalogs() }.value
            var unwatchedFolders: [URL] = []
            for folder in [MenuConfigStore.templatesURL, ScriptCatalog.folder] {
                if !(await watch(folder)) { unwatchedFolders.append(folder) }
            }
            guard nextPublish == nil else { continue }

            var compiledLayoutRevision = layoutRevision
            let (context, initialCompilation) = await Task.detached(priority: .userInitiated) {
                let context = Self.makeContext()
                guard seedError == nil else { return (context, nil as CompiledLayout?) }
                let layout = MenuLayout.load()
                return (context, CompiledLayout(layout, layout.compile(context)))
            }.value
            // A folder may have reappeared during discovery. Read it again with its watcher active.
            for folder in unwatchedFolders where nextPublish == nil {
                if await watch(folder), nextPublish == nil { nextPublish = .now }
            }
            var compilation = initialCompilation
            // An editor save may have already written a newer layout with the previous
            // context. Recompile that layout with the new context before committing it.
            while nextPublish == nil, compilation != nil, compiledLayoutRevision != layoutRevision {
                let layout = latestLayout
                if compilation?.layout == layout { break }
                compiledLayoutRevision = layoutRevision
                compilation = await Task.detached(priority: .userInitiated) {
                    (layout, layout.compile(context))
                }.value
            }
            // A new full request may have changed the settings or the catalogs during discovery.
            guard nextPublish == nil else { continue }
            let verifyOnDisk = verifySavedConfig
            verifySavedConfig = false
            cachedContext = context
            cachedCompilation = compilation
            cachedSelectionNodes = nil
            if let seedError {
                failed(seedError)
            } else if let compilation {
                if compilation.layout != latestLayout {
                    latestLayout = compilation.layout
                    layoutRevision += 1
                }
                write(compilation.config, verifyOnDisk: verifyOnDisk)
            }
            revision += 1
        }
    }

    private nonisolated static func seedCatalogs() -> Error? {
        do {
            try Templates.seedIfNeeded(at: MenuConfigStore.templatesURL)
            // The App Store edition can't write to its scripts folder until the user allows it.
            if Edition.isAppStore { try? ScriptCatalog.seedIfNeeded() } else { try ScriptCatalog.seedIfNeeded() }
        } catch {
            return error
        }
        return nil
    }

    /// Writes the config for a saved editor layout using the latest completed context.
    func publish(_ layout: MenuLayout) {
        latestLayout = layout
        layoutRevision += 1
        if cachedContext != nil {
            write(compiledConfig(for: layout))
        } else if publishTask == nil {
            publish()
        }
    }

    private func write(_ config: MenuConfig, verifyOnDisk: Bool = false) {
        do {
            // Compared with what was last written, so an unchanged config isn't written again.
            let saved = verifyOnDisk ? nil : lastPublished
            if (saved ?? (try? MenuConfigStore.load())) != config {
                try MenuConfigStore.save(config)
                log.info("Published menu config with \(config.entries.count) entries")
            }
            lastPublished = config
            lastError = nil
        } catch {
            failed(error)
        }
    }

    private func failed(_ error: Error) {
        lastError = error.localizedDescription
        log.error("Couldn’t publish the menu config: \(error.localizedDescription, privacy: .public)")
    }

    /// Republishes when something in a watched folder is added, removed or renamed.
    private func watch(_ folder: URL) async -> Bool {
        let key = folder.path(percentEncoded: false)
        guard watchers[key] == nil else { return true }
        let fd = open(key, O_EVTONLY | O_DIRECTORY)
        guard fd >= 0 else { return false }
        let invalidated: DispatchSource.FileSystemEvent = [.rename, .delete]
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source, self.watchers[key] === source else { return }
                if !source.data.intersection(invalidated).isEmpty {
                    source.cancel()
                    self.watchers[key] = nil
                }
                self.catalogChanged()
            }
        }
        source.setCancelHandler { close(fd) }
        watchers[key] = source
        // Dispatch registers the vnode asynchronously after resume.
        await withCheckedContinuation { (registered: CheckedContinuation<Void, Never>) in
            source.setRegistrationHandler { registered.resume() }
            source.resume()
        }
        guard watchers[key] === source else { return false }
        // A rename between open and registration could leave the source on the old vnode.
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0, stat(key, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            source.cancel()
            watchers[key] = nil
            return false
        }
        return true
    }
}
