import AppKit
import SwiftUI

/// Opens SwiftUI views in plain AppKit windows. A menu bar app has no window scene that’s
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
    /// `takesFocus` false shows the window without bringing the app forward (progress).
    func show<Content: View>(id: String, title: String, size: CGSize, hidesTitle: Bool = false, takesFocus: Bool = true,
                             @ViewBuilder content: () -> Content) {
        defer { updateActivationPolicy() }
        if takesFocus { NSApp.activate() }
        if let window = windows[id] {
            if takesFocus { window.makeKeyAndOrderFront(nil) }
            window.orderFrontRegardless()
            return
        }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(id)
        let controller = NSHostingController(rootView: content())
        // The window’s minimum comes from the view’s .frame(minWidth:minHeight:).
        controller.sizingOptions = [.minSize]
        // SwiftUI .toolbar items become the window’s toolbar.
        controller.sceneBridgingOptions = [.toolbars]
        window.contentViewController = controller
        window.toolbarStyle = .unified
        if hidesTitle {
            // The main window: its sidebar runs the full height, under the traffic lights, as
            // in the system’s own apps.
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
        }
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        restoreFrame(of: window, kind: String(id.prefix { $0 != "-" }))
        windows[id] = window
        if takesFocus { window.makeKeyAndOrderFront(nil) }
        window.orderFrontRegardless()
        if Measure.enabled {
            window.displayIfNeeded()
            Measure.recordAfterDisplay("command to \(id.prefix { $0 != "-" }) window", since: Measure.commandArrived)
            Measure.commandArrived = nil
        }
    }

    /// The Settings window: toolbar tabs, a fixed size per tab, no zoom, and the tab’s name as
    /// its title, like other Mac apps' settings.
    func showSettings(selecting index: Int, tabs: [(title: String, symbol: String, view: AnyView, size: CGSize)]) {
        defer { updateActivationPolicy() }
        NSApp.activate()
        if let window = windows["settings"], let tabs = window.contentViewController as? NSTabViewController {
            tabs.selectedTabViewItemIndex = index
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        let controller = NSTabViewController()
        controller.tabStyle = .toolbar
        for tab in tabs {
            let host = NSHostingController(rootView: tab.view)
            // The tab view controller shows the selected tab's title as the window's.
            host.title = tab.title
            host.sceneBridgingOptions = []
            host.preferredContentSize = tab.size
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            controller.addTabViewItem(item)
        }
        controller.selectedTabViewItemIndex = index
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.identifier = NSUserInterfaceItemIdentifier("settings")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        restoreFrame(of: window, kind: "settings")
        windows["settings"] = window
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Each kind of window (main, rename, checksums, …) reopens where and at the size it was
    /// last left. Only one open window can own the saved frame; others of the same kind open
    /// at it and cascade, without saving.
    private func restoreFrame(of window: NSWindow, kind: String) {
        let name = "FinderTools \(kind)"
        // Restore first: taking the autosave name saves the current frame over the old one.
        let restored = window.setFrameUsingName(name)
        if !window.setFrameAutosaveName(name), restored {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: window.frame.origin))
        }
        // A saved frame never goes below what the view needs.
        window.contentViewController?.view.layoutSubtreeIfNeeded()
        let minimum = window.contentMinSize
        let content = window.contentRect(forFrameRect: window.frame).size
        if content.width < minimum.width || content.height < minimum.height {
            let top = window.frame.maxY
            window.setContentSize(CGSize(width: max(content.width, minimum.width), height: max(content.height, minimum.height)))
            window.setFrameTopLeftPoint(CGPoint(x: window.frame.minX, y: top))
        }
        keepOnScreen(window)
        // SwiftUI can still grow the window to its minimum during the first layout pass,
        // downwards from the top edge, so check again once that’s done.
        DispatchQueue.main.async { [weak self] in self?.keepOnScreen(window) }
    }

    /// Keeps a window clear of the menu bar and the Dock, after a display change or a frame
    /// saved on a bigger screen.
    private func keepOnScreen(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame, !visible.contains(window.frame) else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true)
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

    /// Asks for a password (twice when `confirm` is set). `action` names the button that
    /// goes ahead, such as "Compress". Nil if cancelled.
    func askPassword(title: String, message: String, action: String, confirm: Bool) async -> String? {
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
            alert.addButton(withTitle: action)
            alert.addButton(withTitle: "Cancel")
            guard await runModal(alert) == .alertFirstButtonReturn else { return nil }
            let password = field.stringValue
            if password.isEmpty { continue }
            if confirm, password != again.stringValue {
                let mismatch = NSAlert()
                mismatch.messageText = "The passwords don’t match."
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
