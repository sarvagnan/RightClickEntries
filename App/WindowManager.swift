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
    ///
    /// The app only gets focus if macOS allows it (it asked to be activated when launched
    /// for this command); otherwise the window still comes to the front, unfocused.
    /// `hidesTitle` hides the title in the title bar (the main window names its pane in the
    /// toolbar instead); the title still names the window in the Window menu.
    func show<Content: View>(id: String, title: String, size: CGSize, hidesTitle: Bool = false,
                             @ViewBuilder content: () -> Content) {
        defer { updateActivationPolicy() }
        NSApp.activate()
        if let window = windows[id] {
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(id)
        let controller = NSHostingController(rootView: content())
        // SwiftUI .toolbar items become the window's toolbar.
        controller.sceneBridgingOptions = [.toolbars]
        window.contentViewController = controller
        window.toolbarStyle = .unified
        if hidesTitle { window.titleVisibility = .hidden }
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func close(_ id: String) {
        windows[id]?.close()
    }

    /// Asks for a folder. Nil if cancelled.
    func chooseFolder(prompt: String, message: String) async -> URL? {
        alerts += 1
        updateActivationPolicy()
        NSApp.activate()
        defer {
            alerts -= 1
            updateActivationPolicy()
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.message = message
        return await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            panel.orderFrontRegardless()
        }
    }

    /// Asks for a password (twice when `confirm` is set). Nil if cancelled.
    func askPassword(title: String, message: String, confirm: Bool) async -> String? {
        while true {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            let field = NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 260, height: 24))
            field.placeholderString = "Password"
            let again = NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 260, height: 24))
            again.placeholderString = "Repeat password"
            if confirm {
                let stack = NSStackView(views: [field, again])
                stack.orientation = .vertical
                stack.frame = CGRect(x: 0, y: 0, width: 260, height: 56)
                alert.accessoryView = stack
            } else {
                alert.accessoryView = field
            }
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            guard await runModal(alert) == .alertFirstButtonReturn else { return nil }
            let password = field.stringValue
            if password.isEmpty { continue }
            if confirm, password != again.stringValue {
                let mismatch = NSAlert()
                mismatch.messageText = "The passwords don't match."
                _ = await runModal(mismatch)
                continue
            }
            return password
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let id = (notification.object as? NSWindow)?.identifier?.rawValue else { return }
        windows[id] = nil
        updateActivationPolicy()
    }
}
