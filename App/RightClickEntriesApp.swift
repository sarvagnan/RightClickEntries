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
    /// General ▸ Show in menu bar. When it’s off, the app opens from Applications, Spotlight or
    /// its Open RightClickEntries shortcut, and long jobs still show the progress window.
    @AppStorage("showsMenuBarItem") private var showsMenuBarItem = true

    var body: some Scene {
        let app = appDelegate.app
        MenuBarExtra(isInserted: $showsMenuBarItem) {
            if let app {
                StatusMenu(app: app)
            } else {
                Button("Open RightClickEntries") { appDelegate.reopen() }
                Button("Quit RightClickEntries") { NSApp.terminate(nil) }
            }
        } label: {
            let needsAttention = app?.needsAttention == true
            let isBusy = app?.isBusy == true
            // The app's own glyph (scripts/make-icons.py) at rest; system symbols for the other states.
            Group {
                if needsAttention {
                    Image(systemName: "exclamationmark.triangle")
                } else if isBusy {
                    Image(systemName: "arrow.triangle.2.circlepath")
                } else {
                    Image("MenuBarIcon")
                }
            }
            .accessibilityLabel(needsAttention ? "RightClickEntries needs attention"
                    : isBusy ? "RightClickEntries is working" : "RightClickEntries")
        }
        .commands { MenuBarCommands(app: app) }
    }
}

@MainActor @Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum LaunchRequest {
        case url(URL), service(CommandEnvelope), reopen
    }

    private(set) var app: AppModel?
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRequests: [LaunchRequest] = []
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private lazy var services = ServiceProvider { [weak self] in self?.route(.service($0)) }

    /// Registered before launch finishes so the URL that launched the app isn’t missed.
    /// An Apple Event handler is used instead of `onOpenURL` because this app has no
    /// window scene to receive it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Menu-bar-only, set here rather than with LSUIElement so the app can become a regular
        // app while it shows a window (and so UI tests can see it).
        NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: "keepsInDock") ? .regular : .accessory)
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
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        // A launch from a Finder menu command isn’t a "default" launch, and neither is one at
        // login; don’t put a window over Finder then.
        let openedByUser = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let atLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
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
                // Undo history is kept in memory now.
                try? FileManager.default.removeItem(at: MenuConfigStore.directory.appending(path: "Journal.json"))
                return layout
            }.value
            guard !Task.isCancelled else { return }

            let app = AppModel(fileAccess: fileAccess, initialLayout: layout)
            NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: "keepsInDock") ? .regular : .accessory)
            self.app = app
            finishLaunching(app, showWindow: openedByUser && !atLogin)
            let requests = pendingRequests
            pendingRequests.removeAll()
            for request in requests { route(request) }
        }
    }

    private func finishLaunching(_ app: AppModel, showWindow: Bool) {
        let publication = app.publisher.publish()
        app.updates.start(windows: app.windows)
        app.hotKeys.registerAll()
        // Lists the users and groups ahead of time, so Permissions and Access Control open
        // without waiting for the directory.
        Task.detached(priority: .utility) { _ = ACL.principals() }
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
        // SwiftUI builds the main menu; keep the standard text submenus in its Edit menu.
        // The text submenus follow the field being edited (see TextMenus.swift).
        NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: .main) { [app] _ in
            MainActor.assumeIsolated { app.textEditing.refresh() }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [app] _ in
            Task { @MainActor in await app.health.refresh() }
        }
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
        titles += app.scriptOptions.failedURLs.map { "Scripts (\($0.lastPathComponent) options not saved)" }.sorted()
        guard !titles.isEmpty else { return askAboutRunningWork(app) }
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
        return alert.runModal() == .alertSecondButtonReturn ? askAboutRunningWork(app) : .terminateCancel
    }

    /// Quitting while a copy, move or other operation runs could leave it half done: ask, with
    /// Keep Working the default, or finish the work and then quit.
    private func askAboutRunningWork(_ app: AppModel) -> NSApplication.TerminateReply {
        let running = app.jobs.jobs
        guard !running.isEmpty else { return finishQuit(app) }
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
        return finishQuit(app)
    }

    private func finishQuit(_ app: AppModel) -> NSApplication.TerminateReply {
        Task { @MainActor [app] in
            await waitForQuitWork(app)
            await app.jobs.withdrawUndo()
            // Input can still arrive while the announcement queue drains.
            await waitForQuitWork(app)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func waitForQuitWork(_ app: AppModel) async {
        await DeveloperIDImport.acceptedCopy?.value
        await app.paneFiles.finish()
        while !app.jobs.jobs.isEmpty || app.scriptOptions.publication != nil {
            if let publication = app.scriptOptions.publication {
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

struct StatusMenu: View {
    let app: AppModel

    var body: some View {
        // The same items every time, dimmed when they don't apply.
        Button(app.health.hasFailures ? "Setup Needs Attention" : "Setup Is Ready") { app.showSetup() }
        Divider()
        // Running work, without a section heading: macOS draws menu headings too faint to read.
        if app.jobs.jobs.isEmpty {
            Button("Nothing Running") {}.disabled(true)
        }
        ForEach(app.jobs.jobs) { job in
            Button("Stop \(job.title)" + (job.fraction.map { " (\(Int($0 * 100))%)" } ?? "")) {
                job.cancel.cancel()
            }
            .disabled(!job.canStop)
        }
        Divider()
        // The same shortcuts as Edit ▸ Undo/Redo … in Finder, so one action has one shortcut.
        let last = app.jobs.undoable.last
        Button(last?.undoTitle() ?? "Undo") { Task { await app.jobs.undoLast() } }
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(last == nil || app.jobs.undoing)
        let redo = app.jobs.redoable
        Button(redo?.redoTitle() ?? "Redo") { Task { await app.jobs.redoLast() } }
            .keyboardShortcut("z", modifiers: [.command, .option, .shift])
            .disabled(redo == nil || app.jobs.undoing)
        Button("Undo History") { app.showMain(.undo) }
        Divider()
        if !Edition.isAppStore {
            Menu("Finder Selection") { FinderSelectionMenu(app: app, flat: true) }
            Divider()
        }
        Button("Open RightClickEntries") { app.showMain() }
            .keyboardShortcut("o")
        Button("Command Guide") { app.showGuide() }
        Button("Settings…") { app.showSettings() }
            .keyboardShortcut(",")
        if app.updates.isAvailable {
            CheckForUpdatesButton(updates: app.updates)
        }
        Divider()
        Button("Quit RightClickEntries") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
