import AppKit
import FinderToolsCore
import SwiftUI

@main
struct FinderToolsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            StatusMenu(app: appDelegate.app)
        } label: {
            Image(systemName: appDelegate.app.needsAttention ? "exclamationmark.triangle"
                : appDelegate.app.isBusy ? "arrow.triangle.2.circlepath" : "folder.badge.gearshape")
                .accessibilityLabel(appDelegate.app.needsAttention ? "Finder Tools needs attention"
                    : appDelegate.app.isBusy ? "Finder Tools is working" : "Finder Tools")
        }
        Settings {
            SettingsView(app: appDelegate.app)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()
    private static let launchedBeforeKey = "launchedBefore"
    private var refreshTimer: Timer?

    /// Registered before launch finishes so the URL that launched the app isn't missed.
    /// An Apple Event handler is used instead of `onOpenURL` because this app has no
    /// window scene to receive it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Menu-bar-only, set here rather than with LSUIElement so the app can become a regular
        // app while it shows a window (and so UI tests can see it).
        NSApp.setActivationPolicy(.accessory)
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        app.publisher.publish()
        NSApp.servicesProvider = app.services
        NSUpdateDynamicServices()
        app.hotKeys.registerAll()
        // A launch from a Finder click isn't a "default" launch; don't pop windows over Finder then.
        let openedByUser = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.launchedBeforeKey)
        UserDefaults.standard.set(true, forKey: Self.launchedBeforeKey)
        Task {
            await app.health.refresh()
            // `-FinderTools.showSetup YES` opens it regardless (used by the UI tests).
            let forced = UserDefaults.standard.bool(forKey: "FinderTools.showSetup")
            if forced || (openedByUser && (firstLaunch || app.health.hasFailures)) { app.showSetup() }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [app] _ in
            Task { @MainActor in await app.health.refresh() }
        }
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
        app.router.handle(url)
    }
}

struct StatusMenu: View {
    let app: AppModel

    var body: some View {
        if app.health.hasFailures {
            Button("⚠︎ Setup Needs Attention…") { app.showSetup() }
            Divider()
        }
        if !app.jobs.jobs.isEmpty {
            Section("In Progress") {
                ForEach(app.jobs.jobs) { job in
                    Button("Cancel \(job.title)" + (job.fraction.map { " (\(Int($0 * 100))%)" } ?? "…")) {
                        job.cancel.cancel()
                    }
                }
            }
            Divider()
        }
        if let last = app.jobs.undoable.last {
            Button("Undo \(last.title)") { Task { await app.jobs.undoLast() } }
                .keyboardShortcut("z")
        }
        Button("Undo History…") {
            app.windows.show(id: "undo-history", title: "Undo History", size: CGSize(width: 520, height: 400)) {
                UndoHistoryView(jobs: app.jobs)
            }
        }
        Divider()
        if app.activity.entries.isEmpty {
            Text("No recent activity")
        } else {
            Section("Recent") {
                ForEach(app.activity.entries.prefix(6)) { entry in
                    Text(entry.failed ? "⚠︎ \(firstLine(entry.message))" : firstLine(entry.message))
                }
            }
            if app.activity.unseenErrors > 0 {
                Button("Clear Errors") { app.activity.markSeen() }
            }
        }
        Divider()
        Button("System Setup…") { app.showSetup() }
        Button("Open Templates Folder") { app.openTemplatesFolder() }
        Button("Open Scripts Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
        SettingsLink()
            .keyboardShortcut(",")
        Divider()
        Button("Quit Finder Tools") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func firstLine(_ message: String) -> String {
        let line = message.split(separator: "\n").first.map(String.init) ?? message
        return line.count > 70 ? String(line.prefix(69)) + "…" : line
    }
}

struct SettingsView: View {
    let app: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings(app: app) }
            Tab("Menu", systemImage: "filemenu.and.selection") { MenuEditorView(model: MenuEditorModel(publisher: app.publisher)) }
            Tab("System Setup", systemImage: "stethoscope") { SetupView(app: app) }
        }
        .frame(minWidth: 820, minHeight: 640)
    }
}

struct GeneralSettings: View {
    let app: AppModel
    @AppStorage(ConfigPublisher.terminalPathKey) private var terminalPath = ""
    @AppStorage(AppModel.verifyCopiesKey) private var verifyCopies = false
    @AppStorage(ConfigPublisher.compareToolKey) private var compareTool = ""

    var body: some View {
        Form {
            Picker("Open in Terminal uses", selection: $terminalPath) {
                ForEach(ConfigPublisher.installedApps(ConfigPublisher.knownTerminals), id: \.path) { terminal in
                    Text(terminal.name).tag(terminal.path)
                }
            }
            .onChange(of: terminalPath) { app.publisher.publish() }
            LabeledContent("Open With") {
                Text(ConfigPublisher.installedApps(ConfigPublisher.knownEditors).map(\.name).joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
            LabeledContent("New File templates") {
                Button("Open Templates Folder") { app.openTemplatesFolder() }
            }
            Toggle("Verify copies by default (compare SHA-256)", isOn: $verifyCopies)
            if CompareTool.installed.isEmpty {
                LabeledContent("Compare files") {
                    Text("Install FileMerge (Xcode), Kaleidoscope, BBEdit, VS Code or Beyond Compare").foregroundStyle(.secondary)
                }
            } else {
                Picker("Compare files with", selection: $compareTool) {
                    ForEach(CompareTool.installed, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                .onChange(of: compareTool) { app.publisher.publish() }
            }
            LabeledContent("Scripts") {
                Button("Open Scripts Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
            }
            Section {
                ForEach(HotKeyCommand.allCases, id: \.self) { command in
                    LabeledContent(command.title) {
                        ShortcutRecorder(combo: Binding(get: { app.hotKeys.combos[command] },
                                                        set: { app.hotKeys.combos[command] = $0 }))
                    }
                }
            } header: {
                Text("Keyboard Shortcuts")
            } footer: {
                Text("Work in any app, on Finder's selection. The first use asks for permission to talk to Finder (Automation). Services can also get shortcuts in System Settings ▸ Keyboard ▸ Keyboard Shortcuts ▸ Services.")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("7z archives") {
                Text(Archiver.sevenZipPath().map { "Using \($0)" } ?? "Install 7-Zip to enable: brew install sevenzip")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if terminalPath.isEmpty { terminalPath = app.publisher.terminal.path }
            if compareTool.isEmpty { compareTool = app.publisher.compareTool?.rawValue ?? "" }
        }
    }
}
