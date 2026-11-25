import AppKit
import RightClickEntriesCore
import SwiftUI

@main
struct RightClickEntriesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// General ▸ Show in menu bar. When it’s off, the app opens from Applications, Spotlight or
    /// its Open RightClickEntries shortcut, and long jobs still show the progress window.
    @AppStorage("showsMenuBarItem") private var showsMenuBarItem = true

    var body: some Scene {
        MenuBarExtra(isInserted: $showsMenuBarItem) {
            StatusMenu(app: appDelegate.app)
        } label: {
            Image(systemName: appDelegate.app.needsAttention ? "exclamationmark.triangle"
                : appDelegate.app.isBusy ? "arrow.triangle.2.circlepath" : "folder.badge.gearshape")
                .accessibilityLabel(appDelegate.app.needsAttention ? "RightClickEntries needs attention"
                    : appDelegate.app.isBusy ? "RightClickEntries is working" : "RightClickEntries")
        }
        .commands { MenuBarCommands(app: appDelegate.app) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app: AppModel
    private var refreshTimer: Timer?

    override init() {
        // Before AppModel reads its settings.
        LegacyMigration.run()
        let fileAccess = FileAccess()
        DeveloperIDImport.run(fileAccess)
        app = AppModel(fileAccess: fileAccess)
        super.init()
    }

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
        // Undo history used to be saved here; it’s kept in memory now.
        try? FileManager.default.removeItem(at: MenuConfigStore.directory.appending(path: "Journal.json"))
        app.publisher.publish()
        NSApp.servicesProvider = app.services
        NSUpdateDynamicServices()
        app.hotKeys.registerAll()
        // Lists the users and groups ahead of time, so Permissions and Access Control open
        // without waiting for the directory.
        Task.detached(priority: .utility) { _ = ACL.principals() }
        // A launch from a Finder menu command isn’t a "default" launch, and neither is one at
        // login; don’t put a window over Finder then.
        let openedByUser = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let atLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        // Until the welcome window has been seen, it comes first, to say what macOS will ask for.
        let welcomed = UserDefaults.standard.bool(forKey: Permissions.welcomeDoneKey)
        // `-RightClickEntries.openSection <section>|none` overrides this (used by the UI tests).
        let requested = UserDefaults.standard.string(forKey: "RightClickEntries.openSection")
        Task {
            await app.health.refresh()
            if let requested {
                if let section = MainSection(rawValue: requested == "history" ? "undo" : requested) { app.showMain(section) }
            } else if openedByUser, !atLogin {
                if welcomed {
                    app.showMain(app.health.hasFailures ? .setup : nil)
                } else {
                    app.showWelcome()
                }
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
        var titles = app.windows.titlesWithUnappliedChanges()
        // A Finder Menu change that couldn't be saved is lost on quit too.
        if app.menuEditor.error != nil { titles.append("Finder Menu (not saved)") }
        // A template name still being typed (or kept because it couldn't be used).
        if app.templateRenaming || app.templateRenameDraft != nil { titles.append("Templates (rename not finished)") }
        // A name typed in a popover (New Submenu, Save Preset…) that wasn't saved.
        titles += NamePopover.unfinished.map { "\($0) (name not saved)" }
        if let submenu = SubmenuEditor.unfinished { titles.append("Edit Submenu “\(submenu)”") }
        titles += app.unsavedScriptManifests.keys.map { "Scripts (\($0.lastPathComponent) options not saved)" }.sorted()
        guard !titles.isEmpty else { return askAboutRunningWork() }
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
        return alert.runModal() == .alertSecondButtonReturn ? askAboutRunningWork() : .terminateCancel
    }

    /// Quitting while a copy, move or other operation runs could leave it half done: ask, with
    /// Keep Working the default, or finish the work and then quit.
    private func askAboutRunningWork() -> NSApplication.TerminateReply {
        let running = app.jobs.jobs
        guard !running.isEmpty else { return .terminateNow }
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
        Task { @MainActor [app] in
            while !app.jobs.jobs.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        app.jobs.withdrawUndo()
    }

    /// Opening the app again (from /Applications, Spotlight or the Dock) shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        app.showMain()
        return false
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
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
        Divider()
        Button("Quit RightClickEntries") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
