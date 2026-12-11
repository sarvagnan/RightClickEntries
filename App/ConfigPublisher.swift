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
    @ObservationIgnored private let writerQueue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.config-writer", qos: .utility)
    @ObservationIgnored private let writerState = OSAllocatedUnfairLock(initialState: WriterState())
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var publishRequestGeneration: UInt64 = 0
    @ObservationIgnored private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var nextPublish: ContinuousClock.Instant?
    @ObservationIgnored private var editorPublishTask: Task<Void, Never>?
    @ObservationIgnored private var nextEditorPublish: ContinuousClock.Instant?
    @ObservationIgnored private var editorListRevision: UInt64 = 0
    @ObservationIgnored private var latestOpenWithApps: [AppRef]?
    @ObservationIgnored private var verifySavedConfig = false
    @ObservationIgnored private var latestLayout: MenuLayout
    /// Goes up when a full refresh changes the context. Views listing Templates or Scripts reload then.
    private(set) var revision = 0
    /// Goes up only when `context.templates` changes.
    private(set) var templatesRevision = 0
    /// Goes up only when `context.scripts` changes.
    private(set) var scriptsRevision = 0
    /// Goes up only when `cachedContext` changes.
    private(set) var contextRevision = 0
    /// Goes up only when the custom apps added to Finder's menu change.
    private(set) var customAppsRevision = 0
    /// Goes up when the Finder Menu editor saves the layout. That doesn't change the context, so
    /// typing in the editor doesn't reread the folders or look up apps.
    private(set) var layoutRevision = 0
    @ObservationIgnored private var cachedContext: MenuContext?
    @ObservationIgnored private var cachedCompilation: CompiledLayout?
    @ObservationIgnored private var cachedSelectionNodes: [BuiltIn: [MenuNode]]?
    @ObservationIgnored private var cachedSelectionGroups: [[MenuNode]]?
    @ObservationIgnored private var cachedFlatSelectionGroups: [[(entry: MenuEntry, title: String)]]?
    @ObservationIgnored private var cachedCustomApps: [AppRef]
    @ObservationIgnored private(set) var lastPublished: MenuConfig?
    @ObservationIgnored private(set) var lastPublishedStat: FileStat?
    private(set) var lastError: String?

    struct FileStat: Equatable, Sendable {
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private struct PendingWrite: Sendable {
        let generation: UInt64
        let config: MenuConfig
    }

    private struct WriterState: Sendable {
        var latestRequested: PendingWrite?
        var lastWritten: MenuConfig?
        var lastWriteFailed = false
        var verifyRequestedAtGeneration: UInt64 = 0
        var verifiedThroughGeneration: UInt64 = 0
    }

    init(initialLayout: MenuLayout) {
        latestLayout = initialLayout
        cachedCustomApps = Self.extractCustomApps(from: initialLayout)
    }

    /// The apps from `bundleIDs` on this Mac, then those of `extra` (paths picked with Other… or
    /// Add App…) that aren't among them and are still there.
    nonisolated static func installedApps(_ bundleIDs: [String], including extra: [String] = []) -> [AppRef] {
        var apps: [AppRef] = []
        apps.reserveCapacity(bundleIDs.count + extra.count)
        for id in bundleIDs {
            if let found = cachedApp(forBundleID: id) { apps.append(found) }
        }
        for path in extra where !apps.contains(where: { $0.path == path }) {
            if let app = app(at: path) { apps.append(app) }
        }
        return apps
    }

    private nonisolated static let bundleAppCache = OSAllocatedUnfairLock<[String: AppRef?]>(initialState: [:])

    /// Clears cached Launch Services lookups when the app becomes active again.
    nonisolated static func invalidateAppCache() {
        bundleAppCache.withLock { $0.removeAll(keepingCapacity: true) }
    }

    private nonisolated static func cachedApp(forBundleID id: String) -> AppRef? {
        if let hit = bundleAppCache.withLock({ $0[id] }) { return hit }
        let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .flatMap { app(at: $0.path(percentEncoded: false)) }
        bundleAppCache.withLock { $0[id] = resolved }
        return resolved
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
        let knownApps = installedApps(knownEditors)
        var byPath = Dictionary(uniqueKeysWithValues: knownApps.map { ($0.path, $0) })
        let paths = editorList().menuPaths(known: knownApps.map(\.path)) { path in
            if byPath[path] != nil { return true }
            if let found = app(at: path) {
                byPath[path] = found
                return true
            }
            return false
        }
        return paths.compactMap { byPath[$0] }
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
        guard !Edition.isAppStore else { return nil }
        if let chosen = UserDefaults.standard.string(forKey: compareToolKey).flatMap(CompareTool.init(rawValue:)),
           chosen.executable != nil {
            return chosen
        }
        return CompareTool.installed.first
    }

    nonisolated static func selectedTerminal() -> AppRef {
        if let chosen = UserDefaults.standard.string(forKey: terminalPathKey), !chosen.isEmpty,
           let app = app(at: chosen) {
            return app
        }
        return installedTerminals().first ?? .terminal
    }

    /// What’s on this Mac right now, for expanding the layout’s built-ins.
    private nonisolated static func makeContext() -> MenuContext {
        MenuContext(templates: Templates.list(in: MenuConfigStore.templatesURL),
                    openWithApps: openInEditorApps(),
                    terminal: selectedTerminal(),
                    sevenZip: Archiver.sevenZipPath() != nil,
                    compareTool: selectedCompareTool().flatMap { tool in tool.executable.map { AppRef(name: tool.title, path: $0) } },
                    scripts: ScriptCatalog.load())
    }

    private nonisolated static func extractCustomApps(from layout: MenuLayout) -> [AppRef] {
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
        return apps(layout.rules.flatMap { $0.entries.map(\.item) }).filter { seen.insert($0.path).inserted }
    }

    private func updateCustomApps(from layout: MenuLayout) {
        let found = Self.extractCustomApps(from: layout)
        if found != cachedCustomApps {
            cachedCustomApps = found
            customAppsRevision += 1
        }
    }

    /// The apps people added to Finder's menu themselves (Add ▸ App…).
    func customApps() -> [AppRef] {
        _ = customAppsRevision
        return cachedCustomApps
    }

    /// Views observe `contextRevision` and use the latest completed context while a refresh runs.
    func currentContext() -> MenuContext {
        _ = contextRevision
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

    /// Precomputed Finder Selection nodes grouped by `BuiltIn.Group`, cached per context change.
    func finderSelectionGroups() -> [[MenuNode]] {
        _ = contextRevision
        if let cachedSelectionGroups { return cachedSelectionGroups }
        let nodesByBuiltIn = finderSelectionNodes()
        let groups = BuiltIn.Group.allCases.map { group in
            BuiltIn.allCases.filter { $0.group == group }.flatMap { nodesByBuiltIn[$0] ?? [] }
        }
        cachedSelectionGroups = groups
        return groups
    }

    /// Precomputed flattened Finder Selection items grouped by `BuiltIn.Group`, cached per context change.
    func flatFinderSelectionGroups() -> [[(entry: MenuEntry, title: String)]] {
        _ = contextRevision
        if let cachedFlatSelectionGroups { return cachedFlatSelectionGroups }
        let flatGroups = finderSelectionGroups().map { FinderSelectionMenu.flatten($0) }
        cachedFlatSelectionGroups = flatGroups
        return flatGroups
    }

    /// Publication and Preview share a compilation for the same layout and context.
    func compiledConfig(for layout: MenuLayout) -> MenuConfig {
        let context = currentContext()
        if let cachedCompilation, cachedCompilation.layout == layout { return cachedCompilation.config }
        let config = layout.compile(context)
        cachedCompilation = (layout, config)
        return config
    }

    func scriptManifest(for url: URL) -> ScriptManifest? {
        cachedContext?.scripts.first(where: { $0.url == url })?.manifest
    }

    /// Updates `openWithApps` in memory with a 150 ms coalesce and rewrites `MenuConfig.json`
    /// off-main without touching `templatesRevision` or `scriptsRevision`.
    func openInEditorChanged(_ apps: [AppRef]) {
        latestOpenWithApps = apps
        editorListRevision &+= 1
        guard var context = cachedContext else {
            _ = schedulePublish(after: .milliseconds(150))
            return
        }
        if context.openWithApps != apps {
            context.openWithApps = apps
            cachedContext = context
            cachedCompilation = nil
            cachedSelectionNodes = nil
            cachedSelectionGroups = nil
            cachedFlatSelectionGroups = nil
            contextRevision += 1
        }
        publishRequestGeneration &+= 1
        nextEditorPublish = .now.advanced(by: .milliseconds(150))
        guard editorPublishTask == nil else { return }
        editorPublishTask = Task { [weak self] in
            await self?.runPendingEditorPublish()
        }
    }

    private func runPendingEditorPublish() async {
        defer { editorPublishTask = nil }
        while let deadline = nextEditorPublish {
            if deadline > .now {
                try? await Task.sleep(until: deadline, clock: .continuous)
                continue
            }
            nextEditorPublish = nil
            guard let context = cachedContext else { return }
            let layout = latestLayout
            let requestGeneration = publishRequestGeneration
            let compiled = await Task.detached(priority: .userInitiated) {
                layout.compile(context)
            }.value
            guard !Task.isCancelled, nextEditorPublish == nil,
                  requestGeneration == publishRequestGeneration,
                  layout == latestLayout, cachedContext == context else { continue }
            cachedCompilation = (layout, compiled)
            enqueueWrite(compiled, verifyOnDisk: false)
        }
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

            let reloadLayoutFromDisk = verifySavedConfig
            let inMemoryLayout = latestLayout
            var compiledLayoutRevision = layoutRevision
            var capturedEditorRevision = editorListRevision
            let (discoveredContext, initialCompilation) = await Task.detached(priority: .userInitiated) {
                let context = Self.makeContext()
                guard seedError == nil else { return (context, nil as CompiledLayout?) }
                let layout = reloadLayoutFromDisk ? MenuLayout.load() : inMemoryLayout
                return (context, CompiledLayout(layout, layout.compile(context)))
            }.value
            var context = discoveredContext
            // A folder may have reappeared during discovery. Read it again with its watcher active.
            for folder in unwatchedFolders where nextPublish == nil {
                if await watch(folder), nextPublish == nil { nextPublish = .now }
            }
            var compilation = initialCompilation
            // An editor save or Open in Editor change may have arrived during discovery.
            // Merge the latest editor list and recompile before committing.
            while nextPublish == nil, compilation != nil,
                  compiledLayoutRevision != layoutRevision || capturedEditorRevision != editorListRevision {
                // Keep the disk-loaded layout (e.g. during Repair) unless the in-memory layout
                // actually advanced while discovery was running.
                let layout = compiledLayoutRevision != layoutRevision ? latestLayout : (compilation?.layout ?? latestLayout)
                var editorChanged = false
                if capturedEditorRevision != editorListRevision {
                    capturedEditorRevision = editorListRevision
                    if let latestApps = latestOpenWithApps, context.openWithApps != latestApps {
                        context.openWithApps = latestApps
                        editorChanged = true
                    }
                }
                if !editorChanged, compilation?.layout == layout { break }
                compiledLayoutRevision = layoutRevision
                let updatedContext = context
                compilation = await Task.detached(priority: .userInitiated) {
                    (layout, layout.compile(updatedContext))
                }.value
            }
            if capturedEditorRevision != editorListRevision, let latestApps = latestOpenWithApps {
                context.openWithApps = latestApps
                capturedEditorRevision = editorListRevision
            }
            // A new full request may have changed the settings or the catalogs during discovery.
            guard nextPublish == nil else { continue }
            let verifyOnDisk = verifySavedConfig
            verifySavedConfig = false
            let previousContext = cachedContext
            let contextChanged = previousContext != context
            let templatesChanged = previousContext?.templates != context.templates
            let scriptsChanged = previousContext?.scripts != context.scripts
            cachedContext = context
            cachedCompilation = compilation
            if contextChanged {
                cachedSelectionNodes = nil
                cachedSelectionGroups = nil
                cachedFlatSelectionGroups = nil
                contextRevision += 1
            }
            if templatesChanged { templatesRevision += 1 }
            if scriptsChanged { scriptsRevision += 1 }
            if let seedError {
                failed(seedError)
            } else if let compilation {
                if compilation.layout != latestLayout {
                    latestLayout = compilation.layout
                    layoutRevision += 1
                    updateCustomApps(from: compilation.layout)
                }
                publishRequestGeneration &+= 1
                await writeAsync(compilation.config, verifyOnDisk: verifyOnDisk)
            }
            if previousContext == nil || contextChanged { revision += 1 }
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
        publishRequestGeneration &+= 1
        updateCustomApps(from: layout)
        if cachedContext != nil {
            enqueueWrite(compiledConfig(for: layout), verifyOnDisk: false)
        } else if publishTask == nil {
            publish()
        }
    }

    /// Flushes any pending debounced editor, in-flight compilation, or background write before exit.
    func flushPendingWrite() {
        if nextEditorPublish != nil || editorPublishTask != nil {
            nextEditorPublish = nil
            editorPublishTask?.cancel()
            editorPublishTask = nil
            publishRequestGeneration &+= 1
            if let context = cachedContext {
                let config = latestLayout.compile(context)
                cachedCompilation = (latestLayout, config)
                enqueueWrite(config, verifyOnDisk: false)
            }
        }
        writerQueue.sync {}
    }

    private func enqueueWrite(_ config: MenuConfig, verifyOnDisk: Bool) {
        writeGeneration &+= 1
        let generation = writeGeneration
        writerState.withLock { state in
            if verifyOnDisk { state.verifyRequestedAtGeneration = generation }
            state.latestRequested = PendingWrite(generation: generation, config: config)
        }
        writerQueue.async { [weak self] in
            self?.performQueuedWrite(generation: generation)
        }
    }

    private func writeAsync(_ config: MenuConfig, verifyOnDisk: Bool) async {
        writeGeneration &+= 1
        let generation = writeGeneration
        writerState.withLock { state in
            if verifyOnDisk { state.verifyRequestedAtGeneration = generation }
            state.latestRequested = PendingWrite(generation: generation, config: config)
        }
        await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                self?.performQueuedWrite(generation: generation)
                continuation.resume()
            }
        }
    }

    private nonisolated func performQueuedWrite(generation: UInt64) {
        let work: (request: PendingWrite, lastWritten: MenuConfig?, lastWriteFailed: Bool, mustVerifyOnDisk: Bool)? = writerState.withLock { state in
            guard let request = state.latestRequested, request.generation == generation else { return nil }
            let mustVerify = state.verifyRequestedAtGeneration > state.verifiedThroughGeneration
            return (request, state.lastWritten, state.lastWriteFailed, mustVerify)
        }
        guard let work else { return }
        let request = work.request
        do {
            let needsWrite: Bool
            if work.mustVerifyOnDisk || work.lastWriteFailed {
                needsWrite = (try? MenuConfigStore.load()) != request.config
            } else if let lastWritten = work.lastWritten {
                needsWrite = lastWritten != request.config
            } else {
                needsWrite = (try? MenuConfigStore.load()) != request.config
            }
            if needsWrite {
                try MenuConfigStore.save(request.config)
                log.info("Published menu config with \(request.config.entryCount) entries")
            }
            let stat = Self.statFile(at: MenuConfigStore.configURL)
            let config = request.config
            writerState.withLock { state in
                state.lastWritten = config
                state.lastWriteFailed = false
                if work.mustVerifyOnDisk, generation > state.verifiedThroughGeneration {
                    state.verifiedThroughGeneration = generation
                }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.writeGeneration == generation else { return }
                    self.lastPublished = config
                    self.lastPublishedStat = stat
                    if self.lastError != nil { self.lastError = nil }
                }
            }
        } catch {
            writerState.withLock { $0.lastWriteFailed = true }
            let message = error.localizedDescription
            log.error("Couldn’t publish the menu config: \(message, privacy: .public)")
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.writeGeneration == generation else { return }
                    self.lastError = message
                }
            }
        }
    }

    nonisolated static func statFile(at url: URL) -> FileStat? {
        var st = stat()
        guard stat(url.path(percentEncoded: false), &st) == 0 else { return nil }
        return FileStat(mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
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
