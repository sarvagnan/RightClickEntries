import AppKit
import SwiftUI

@main
struct FinderToolsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Finder Tools", systemImage: "folder.badge.gearshape") {
            StatusMenu(router: appDelegate.router)
        }
        Settings {
            Text("Settings arrive in Phase 1.")
                .padding()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let router = CommandRouter()

    /// Registered before launch finishes so the URL that launched the app isn't missed.
    /// An Apple Event handler is used instead of `onOpenURL` because this app has no
    /// window scene to receive it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
        router.handle(url)
    }
}

struct StatusMenu: View {
    let router: CommandRouter

    var body: some View {
        if let last = router.lastEvent {
            Text(last.summary)
        }
        Divider()
        SettingsLink()
        Button("Quit Finder Tools") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
