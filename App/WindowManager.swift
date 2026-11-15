import AppKit
import SwiftUI

/// Opens SwiftUI views in plain AppKit windows. A menu bar app has no window scene that's
/// always alive to call `openWindow` from, so commands open windows this way.
///
/// While any window or alert is up, the app becomes a regular app (Dock icon, ⌘-Tab), and
/// goes back to menu-bar-only when the last one closes.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]
    private var alerts = 0

    /// Runs a modal alert as a regular, frontmost app, without blocking other commands.
    ///
    /// `runModal()` inside a main-actor job would hold the main actor until the alert
    /// closes, so it runs from the run loop instead and the caller awaits the answer.
    func runModal(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        alerts += 1
        updateActivationPolicy()
        NSApp.activate()
        defer {
            alerts -= 1
            updateActivationPolicy()
        }
        return await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                MainActor.assumeIsolated { continuation.resume(returning: alert.runModal()) }
            }
        }
    }

    private func updateActivationPolicy() {
        NSApp.setActivationPolicy(windows.isEmpty && alerts == 0 ? .accessory : .regular)
    }

    /// Brings the window with `id` forward, or creates it.
    func show<Content: View>(id: String, title: String, size: CGSize, @ViewBuilder content: () -> Content) {
        defer { updateActivationPolicy() }
        NSApp.activate()
        if let window = windows[id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.contentViewController = NSHostingController(rootView: content())
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let id = (notification.object as? NSWindow)?.identifier?.rawValue else { return }
        windows[id] = nil
        updateActivationPolicy()
    }
}
