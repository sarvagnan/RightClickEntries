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
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { appDelegate.app.showMain(.general) }
                    .keyboardShortcut(",")
            }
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
        // A launch from a Finder menu command isn't a "default" launch, and neither is one at
        // login; don't put a window over Finder then.
        let openedByUser = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let atLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.launchedBeforeKey)
        UserDefaults.standard.set(true, forKey: Self.launchedBeforeKey)
        // `-FinderTools.openSection <section>|none` overrides this (used by the UI tests).
        let requested = UserDefaults.standard.string(forKey: "FinderTools.openSection")
        Task {
            await app.health.refresh()
            if let requested {
                if let section = MainSection(rawValue: requested) { app.showMain(section) }
            } else if openedByUser, !atLogin {
                app.showMain(firstLaunch || app.health.hasFailures ? .setup : nil)
            }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [app] _ in
            Task { @MainActor in await app.health.refresh() }
        }
    }

    /// Opening the app again (from /Applications, Spotlight or the Dock) shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        app.showMain()
        return false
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
        Button("History…") { app.showMain(.history) }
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
        Button("Open Finder Tools…") { app.showMain() }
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
