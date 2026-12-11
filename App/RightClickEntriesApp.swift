import AppKit
import RightClickEntriesCore
import SwiftUI

@main
enum RightClickEntriesMain {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == [FinderSelection.workerArgument] {
            exit(FinderSelection.writeWorkerReply())
        }
        if let status = Admin.handleACLCommand(arguments) {
            exit(status)
        }
        RightClickEntriesApp.main()
    }
}

struct RightClickEntriesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands { MenuBarCommands(app: appDelegate.app) }
    }
}

@MainActor @Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum LaunchRequest {
        case url(URL), service(CommandEnvelope), reopen
    }

    private(set) var app: AppModel?
    @ObservationIgnored private var statusBar: StatusBarController?
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRequests: [LaunchRequest] = []
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private lazy var services = ServiceProvider { [weak self] in self?.route(.service($0)) }

    /// Registered before launch finishes so the URL that launched the app isn’t missed.
    /// An Apple Event handler is used instead of `onOpenURL` because this app has no
    /// window scene to receive it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["showsMenuBarItem": true])
        // Menu-bar-only, set here rather than with LSUIElement so the app can become a regular
        // app while it shows a window (and so UI tests can see it).
        let targetPolicy: NSApplication.ActivationPolicy = UserDefaults.standard.bool(forKey: "keepsInDock") ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy { NSApp.setActivationPolicy(targetPolicy) }
        // No window here is a document, so leave out the tab bar items in View and Window.
        NSWindow.allowsAutomaticWindowTabbing = false
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Measure.startBusyMeter()
        statusBar = StatusBarController(delegate: self)
        NSApp.servicesProvider = services
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        if UserDefaults.standard.string(forKey: "dynamicServicesBuild") != build {
            UserDefaults.standard.set(build, forKey: "dynamicServicesBuild")
            DispatchQueue.global(qos: .utility).async { NSUpdateDynamicServices() }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in
            ConfigPublisher.invalidateAppCache()
        }
        // A launch from a Finder menu command isn’t a "default" launch, and neither is one at
        // login; don’t put a window over Finder then.
        let openedByUser = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let atLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let removeLegacyJournal = !UserDefaults.standard.bool(forKey: "removedLegacyJournal")
        launchTask = Task {
            defer { launchTask = nil }
            await LegacyMigration.run()
            guard !Task.isCancelled else { return }

            // Legacy defaults may include saved grants. Restore them before the App Store import.
            let fileAccess = FileAccess()
            if DeveloperIDImport.needsRestoredAccess(fileAccess) {
                await DeveloperIDImport.run(fileAccess)
            }
            guard !Task.isCancelled else { return }

            let layout = await Task.detached(priority: .userInitiated) {
                let layout = MenuLayout.load()
                if removeLegacyJournal {
                    // Undo history is kept in memory now.
                    try? FileManager.default.removeItem(at: MenuConfigStore.directory.appending(path: "Journal.json"))
                }
                return layout
            }.value
            if removeLegacyJournal { UserDefaults.standard.set(true, forKey: "removedLegacyJournal") }
            guard !Task.isCancelled else { return }

            let app = AppModel(fileAccess: fileAccess, initialLayout: layout)
            let policy: NSApplication.ActivationPolicy = UserDefaults.standard.bool(forKey: "keepsInDock") ? .regular : .accessory
            if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
            self.app = app
            statusBar?.attach(app: app)
            let requests = pendingRequests
            pendingRequests.removeAll()
            for request in requests { route(request) }
            finishLaunching(app, showWindow: openedByUser && !atLogin)
        }
    }

    private func finishLaunching(_ app: AppModel, showWindow: Bool) {
        let publication = app.publisher.publish()
        app.updates.start(windows: app.windows)
        app.hotKeys.registerAll()
        // Lists the users and groups ahead of time, deferred so cold commands execute first.
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            _ = ACL.principals()
        }
        // Until the welcome window has been seen, it comes first, to say what macOS will ask for.
        let welcomed = UserDefaults.standard.bool(forKey: Permissions.welcomeDoneKey)
        // `-RightClickEntries.openSection <section>|none` overrides this (used by the UI tests).
        let requested = UserDefaults.standard.string(forKey: "RightClickEntries.openSection")
        Task {
            let startupSection = app.section
            weak var startupMainWindow: NSWindow?
            if let requested {
                if let section = MainSection(rawValue: requested == "history" ? "undo" : requested) { app.showMain(section) }
            } else if showWindow {
                if welcomed {
                    let mainWasOpen = app.windows.isOpen("main")
                    app.showMain()
                    if !mainWasOpen { startupMainWindow = app.windows.window("main") }
                } else {
                    app.showWelcome()
                }
            }

            await publication.value
            // After an update, Finder can still be running the previous build's extension.
            await ExtensionRefresher.refreshIfNewBuild()
            await app.health.refresh()
            // A startup failure takes Main to Setup while the original window and section are current.
            if app.health.hasFailures, let startupMainWindow, app.windows.window("main") === startupMainWindow,
               app.section == startupSection, app.sidebarSelection == startupSection, app.menuEditor.submenuSheet == nil {
                app.section = .setup
            }
        }
        // Follow focus, editing, undo checkpoints and menu tracking for Edit's text and Undo menus.
        app.textEditing.startObserving()
        let timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [app] _ in
            Task { @MainActor in
                let setupVisible = app.windows.isOpen("main") && app.section == .setup
                await app.health.refresh(includePluginKit: setupVisible)
            }
        }
        timer.tolerance = 30
        refreshTimer = timer
    }

    /// Quitting with command windows that hold unapplied edits asks first; Keep Editing is
    /// the default.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app else {
            guard let launchTask else { return .terminateNow }
            // Finish any migration already in progress without opening windows during quit.
            launchTask.cancel()
            Task {
                await launchTask.value
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        app.menuEditor.flushPendingSave()
        app.scriptOptions.flushPending()
        var titles = app.windows.titlesWithUnappliedChanges()
        // A Finder Menu change that couldn't be saved is lost on quit too.
        if app.menuEditor.error != nil { titles.append("Finder Menu (not saved)") }
        // A template name still being typed (or kept because it couldn't be used).
        if app.templateRenaming || app.templateRenameDraft != nil { titles.append("Templates (rename not finished)") }
        // A name typed in a popover (New Submenu, Save Preset…) that wasn't saved.
        titles += NamePopover.unfinished.map { "\($0) (name not saved)" }
        if let submenu = SubmenuEditor.unfinished { titles.append("Edit Submenu “\(submenu)”") }
        let initialScriptFailures = app.scriptOptions.failedRevisions
        titles += initialScriptFailures.keys.map { "Scripts (\($0.lastPathComponent) options not saved)" }.sorted()
        guard !titles.isEmpty else { return askAboutRunningWork(app, discardedScriptFailures: [:]) }
        guard confirmDiscardChanges(titles: titles) else { return .terminateCancel }
        return askAboutRunningWork(app, discardedScriptFailures: initialScriptFailures)
    }

    private func confirmDiscardChanges(titles: [String]) -> Bool {
        let alert = NSAlert()
        alert.messageText = titles.count == 1 ? "Quit and discard your changes in “\(titles[0])”?"
                                              : "Quit and discard your changes in \(titles.count) windows?"
        alert.informativeText = (titles.count == 1 ? "They haven’t been applied." : "These haven’t been applied: \(titles.joined(separator: ", ")).")
            + " If you quit, they’re lost."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard and Quit")
        NSApp.activate()
        let escape = WindowManager.escapeChoosesFirstButton(of: alert)
        defer { NSEvent.removeMonitor(escape) }
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Quitting while a copy, move or other operation runs could leave it half done: ask, with
    /// Keep Working the default, or finish the work and then quit.
    private func askAboutRunningWork(_ app: AppModel, discardedScriptFailures: [URL: Int]) -> NSApplication.TerminateReply {
        let running = app.jobs.jobs
        guard !running.isEmpty else { return finishQuit(app, discardedScriptFailures: discardedScriptFailures) }
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "“\(running[0].title)” is still running."
                                               : "\(running.count) operations are still running."
        alert.informativeText = "Quitting now could leave \(running.count == 1 ? "it" : "them") half done. "
            + "Finish and Quit waits until \(running.count == 1 ? "it’s" : "they’re") done, then quits."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Finish and Quit")
        NSApp.activate()
        let escape = WindowManager.escapeChoosesFirstButton(of: alert)
        defer { NSEvent.removeMonitor(escape) }
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        // Shows the work's progress meanwhile; quits once the last operation ends.
        app.showProgress()
        return finishQuit(app, discardedScriptFailures: discardedScriptFailures)
    }

    private func confirmNewScriptFailures(_ app: AppModel, discarded: inout [URL: Int]) -> Bool {
        let fresh = app.scriptOptions.failedRevisions.filter { discarded[$0.key] != $0.value }
        guard !fresh.isEmpty else { return true }
        let titles = fresh.keys.map { "Scripts (\($0.lastPathComponent) options not saved)" }.sorted()
        guard confirmDiscardChanges(titles: titles) else { return false }
        for (url, revision) in fresh { discarded[url] = revision }
        return true
    }

    private func finishQuit(_ app: AppModel, discardedScriptFailures: [URL: Int]) -> NSApplication.TerminateReply {
        Task { @MainActor [app] in
            var discarded = discardedScriptFailures
            await waitForQuitWork(app)
            app.scriptOptions.flushPending()
            if !confirmNewScriptFailures(app, discarded: &discarded) {
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            await app.jobs.withdrawUndo()
            // Input can still arrive while the announcement queue drains.
            await waitForQuitWork(app)
            app.scriptOptions.flushPending()
            if !confirmNewScriptFailures(app, discarded: &discarded) {
                app.jobs.resumeUndo()
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func waitForQuitWork(_ app: AppModel) async {
        await DeveloperIDImport.acceptedCopy?.value
        await app.paneFiles.finish()
        while app.paneFiles.changesInProgress > 0 || !app.jobs.jobs.isEmpty || app.scriptOptions.publication != nil {
            if app.paneFiles.changesInProgress > 0 {
                await app.paneFiles.finish()
            } else if let publication = app.scriptOptions.publication {
                await publication.value
            } else {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let app else { return }
        app.scrollOffsets.flush()
        app.menuEditor.flushPendingSave()
        app.scriptOptions.flushPending()
        app.publisher.flushPendingWrite()
    }

    /// Opening the app again (from /Applications, Spotlight or the Dock) shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopen()
        return false
    }

    func reopen() {
        route(.reopen)
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
        route(.url(url))
    }

    private func route(_ request: LaunchRequest) {
        guard let app else {
            pendingRequests.append(request)
            return
        }
        switch request {
        case .url(let url): open(url, in: app)
        case .service(let envelope): app.router.perform(envelope)
        case .reopen: app.showMain()
        }
    }

    private func open(_ url: URL, in app: AppModel) {
        // rightclickentries://guide/<command> opens the Command Guide at that command's page.
        if url.scheme == "rightclickentries", url.host == "guide" {
            app.showGuide(url.pathComponents.dropFirst().first.flatMap(BuiltIn.init(rawValue:)))
            return
        }
        app.router.handle(url)
    }
}

extension UserDefaults {
    @objc fileprivate dynamic var showsMenuBarItem: Bool {
        object(forKey: "showsMenuBarItem") as? Bool ?? true
    }
}

/// Native AppKit status item and cached `NSMenu`, replacing SwiftUI's `MenuBarExtra` so opening
/// and closing the menu and its Finder Selection submenu rebuilds items only when state changes.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private enum IconState: Equatable { case normal, busy, attention }

    private struct MenuVersion: Equatable {
        let hasApp: Bool
        let hasFailures: Bool
        let jobsRevision: Int
        let updatesAvailable: Bool
        let updatesCanCheck: Bool
    }

    private struct FinderSelectionVersion: Equatable {
        let contextRevision: Int
        let customAppsRevision: Int
        let hotKeysRevision: Int
    }

    private unowned let delegate: AppDelegate
    private weak var app: AppModel?
    private let statusItem: NSStatusItem
    private let statusMenu = NSMenu()
    private let finderSelectionMenu = NSMenu()
    private var finderSelectionItem: NSMenuItem?
    private var visibilityObserver: NSKeyValueObservation?
    private var iconState: IconState?
    private var lastMenuVersion: MenuVersion?
    private var lastFinderSelectionVersion: FinderSelectionVersion?
    private var symbolCache: [String: NSImage] = [:]
    private var stopJobActions: [() -> Void] = []
    private var finderSelectionActions: [(action: MenuAction, title: String)] = []

    private lazy var normalIcon: NSImage? = {
        let image = NSImage(named: "MenuBarIcon")
        image?.isTemplate = true
        return image
    }()
    private lazy var attentionIcon: NSImage? = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "RightClickEntries needs attention")
    private lazy var busyIcon: NSImage? = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "RightClickEntries is working")

    init(delegate: AppDelegate) {
        self.delegate = delegate
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        statusMenu.autoenablesItems = false
        statusMenu.delegate = self
        finderSelectionMenu.autoenablesItems = false
        finderSelectionMenu.delegate = self
        statusItem.menu = statusMenu
        updateIcon(needsAttention: false, isBusy: false)
        updateVisibility()
        visibilityObserver = UserDefaults.standard.observe(\.showsMenuBarItem, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.updateVisibility() }
            }
        }
    }

    func attach(app: AppModel) {
        self.app = app
        lastMenuVersion = nil
        lastFinderSelectionVersion = nil
        observeIconState()
    }

    private func updateVisibility() {
        let visible = UserDefaults.standard.object(forKey: "showsMenuBarItem") as? Bool ?? true
        if statusItem.isVisible != visible { statusItem.isVisible = visible }
    }

    private func observeIconState() {
        guard let app else { return }
        let (needsAttention, isBusy) = withObservationTracking {
            (app.health.hasFailures, app.jobs.isBusy)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.observeIconState() }
            }
        }
        updateIcon(needsAttention: needsAttention, isBusy: isBusy)
    }

    private func updateIcon(needsAttention: Bool, isBusy: Bool) {
        let next: IconState = needsAttention ? .attention : isBusy ? .busy : .normal
        guard iconState != next else { return }
        iconState = next
        guard let button = statusItem.button else { return }
        switch next {
        case .attention:
            button.image = attentionIcon
            button.setAccessibilityLabel("RightClickEntries needs attention")
        case .busy:
            button.image = busyIcon
            button.setAccessibilityLabel("RightClickEntries is working")
        case .normal:
            button.image = normalIcon
            button.setAccessibilityLabel("RightClickEntries")
        }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === finderSelectionMenu {
            updateFinderSelectionMenuIfNeeded()
            return
        }
        updateStatusMenuIfNeeded()
        if !Edition.isAppStore {
            updateFinderSelectionMenuIfNeeded()
        }
    }

    private func updateStatusMenuIfNeeded() {
        guard let app else {
            let version = MenuVersion(hasApp: false, hasFailures: false, jobsRevision: 0, updatesAvailable: false, updatesCanCheck: false)
            guard lastMenuVersion != version else { return }
            lastMenuVersion = version
            statusMenu.removeAllItems()
            statusMenu.addItem(makeItem("Open RightClickEntries", action: #selector(openMain)))
            statusMenu.addItem(makeItem("Quit RightClickEntries", action: #selector(quitApp)))
            return
        }

        let version = MenuVersion(
            hasApp: true,
            hasFailures: app.health.hasFailures,
            jobsRevision: app.jobs.menuRevision,
            updatesAvailable: app.updates.isAvailable,
            updatesCanCheck: app.updates.canCheck
        )
        guard lastMenuVersion != version else { return }
        lastMenuVersion = version

        statusMenu.removeAllItems()
        stopJobActions.removeAll(keepingCapacity: true)

        // The same items every time, dimmed when they don't apply.
        statusMenu.addItem(makeItem(app.health.hasFailures ? "Setup Needs Attention" : "Setup Is Ready",
                                    action: #selector(showSetup)))
        statusMenu.addItem(.separator())

        if app.jobs.jobs.isEmpty {
            let idle = makeItem("Nothing Running", action: nil)
            idle.isEnabled = false
            statusMenu.addItem(idle)
        } else {
            for job in app.jobs.jobs {
                let suffix = job.percent.map { " (\($0)%)" } ?? ""
                let item = makeItem("Stop \(job.title)\(suffix)", action: #selector(stopJob(_:)))
                item.tag = stopJobActions.count
                item.isEnabled = job.canStop
                stopJobActions.append { job.cancel.cancel() }
                statusMenu.addItem(item)
            }
        }
        statusMenu.addItem(.separator())

        // The same shortcuts as Edit ▸ Undo/Redo … in Finder, so one action has one shortcut.
        let last = app.jobs.undoable.last
        let undoItem = makeItem(last?.undoTitle() ?? "Undo", action: #selector(undoLast),
                                key: "z", modifiers: [.command, .option])
        undoItem.isEnabled = last != nil && !app.jobs.undoing
        statusMenu.addItem(undoItem)

        let redo = app.jobs.redoable
        let redoItem = makeItem(redo?.redoTitle() ?? "Redo", action: #selector(redoLast),
                                key: "z", modifiers: [.command, .option, .shift])
        redoItem.isEnabled = redo != nil && !app.jobs.undoing
        statusMenu.addItem(redoItem)

        statusMenu.addItem(makeItem("Undo History", action: #selector(showUndoHistory)))
        statusMenu.addItem(.separator())

        if !Edition.isAppStore {
            let selectionItem = finderSelectionItem ?? {
                let item = NSMenuItem(title: "Finder Selection", action: nil, keyEquivalent: "")
                item.submenu = finderSelectionMenu
                finderSelectionItem = item
                return item
            }()
            statusMenu.addItem(selectionItem)
            statusMenu.addItem(.separator())
        }

        statusMenu.addItem(makeItem("Open RightClickEntries", action: #selector(openMain), key: "o", modifiers: [.command]))
        statusMenu.addItem(makeItem("Command Guide", action: #selector(showGuide)))
        statusMenu.addItem(makeItem("Settings…", action: #selector(showSettings), key: ",", modifiers: [.command]))

        if app.updates.isAvailable {
            let updateItem = makeItem("Check for Updates…", action: #selector(checkForUpdates))
            updateItem.isEnabled = app.updates.canCheck
            updateItem.identifier = NSUserInterfaceItemIdentifier("check-for-updates")
            statusMenu.addItem(updateItem)
        }

        statusMenu.addItem(.separator())
        statusMenu.addItem(makeItem("Quit RightClickEntries", action: #selector(quitApp), key: "q", modifiers: [.command]))
    }

    private func updateFinderSelectionMenuIfNeeded() {
        guard let app else { return }
        let version = FinderSelectionVersion(
            contextRevision: app.publisher.contextRevision,
            customAppsRevision: app.publisher.customAppsRevision,
            hotKeysRevision: app.hotKeys.revision
        )
        guard lastFinderSelectionVersion != version else { return }
        lastFinderSelectionVersion = version

        finderSelectionMenu.removeAllItems()
        finderSelectionActions.removeAll(keepingCapacity: true)

        let terminal = app.publisher.currentContext().terminal
        let shortcuts = app.hotKeys.appKitShortcuts(terminal: terminal)
        let groups = app.publisher.flatFinderSelectionGroups()

        for (index, groupItems) in groups.enumerated() {
            if index > 0 { finderSelectionMenu.addItem(.separator()) }
            for entryItem in groupItems {
                let shortcut = shortcuts[entryItem.entry.action]
                let menuItem = makeItem(entryItem.title, action: #selector(runFinderSelectionItem(_:)),
                                        key: shortcut?.key ?? "", modifiers: shortcut?.modifiers ?? [])
                menuItem.tag = finderSelectionActions.count
                if let symbol = entryItem.entry.symbolName {
                    menuItem.image = cachedSymbol(symbol)
                }
                finderSelectionActions.append((entryItem.entry.action, entryItem.entry.title))
                finderSelectionMenu.addItem(menuItem)
            }
        }

        let apps = app.publisher.customApps()
        if !apps.isEmpty {
            finderSelectionMenu.addItem(.separator())
            for appRef in apps {
                let title = "Open in \(appRef.name)"
                let menuItem = makeItem(title, action: #selector(runFinderSelectionItem(_:)))
                menuItem.tag = finderSelectionActions.count
                finderSelectionActions.append((.openWith(appPath: appRef.path), title))
                finderSelectionMenu.addItem(menuItem)
            }
        }

        finderSelectionMenu.addItem(.separator())
        finderSelectionMenu.addItem(makeItem("Command Guide", action: #selector(showGuide)))
    }

    private func cachedSymbol(_ name: String) -> NSImage? {
        if let image = symbolCache[name] { return image }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        image.isTemplate = true
        symbolCache[name] = image
        return image
    }

    private func makeItem(_ title: String, action: Selector?, key: String = "",
                          modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = action == nil ? nil : self
        return item
    }

    // MARK: Actions

    @objc private func showSetup() { app?.showSetup() }
    @objc private func showUndoHistory() { app?.showMain(.undo) }
    @objc private func showGuide() { app?.showGuide() }
    @objc private func showSettings() { app?.showSettings() }
    @objc private func checkForUpdates() { app?.updates.checkForUpdates() }
    @objc private func quitApp() { NSApp.terminate(nil) }

    @objc private func openMain() {
        if let app { app.showMain() } else { delegate.reopen() }
    }

    @objc private func undoLast() {
        guard let app else { return }
        Task { await app.jobs.undoLast() }
    }

    @objc private func redoLast() {
        guard let app else { return }
        Task { await app.jobs.redoLast() }
    }

    @objc private func stopJob(_ sender: NSMenuItem) {
        guard stopJobActions.indices.contains(sender.tag) else { return }
        stopJobActions[sender.tag]()
    }

    @objc private func runFinderSelectionItem(_ sender: NSMenuItem) {
        guard let app, finderSelectionActions.indices.contains(sender.tag) else { return }
        let selected = finderSelectionActions[sender.tag]
        app.runOnFinderSelection(selected.action, title: selected.title)
    }
}
