import AppKit
import SwiftUI

/// Opens SwiftUI views in plain AppKit windows. A menu bar app has no window scene that’s
/// always alive to call `openWindow` from, so commands open windows this way.
///
/// While any window or alert is up, the app becomes a regular app (Dock icon, ⌘-Tab), and
/// goes back to menu-bar-only once the last one has closed.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]
    /// For windows that hold unapplied edits: returns the question to ask before closing
    /// (⌘W or the close button), or nil when there's nothing to lose.
    var unappliedChanges: [String: @MainActor () -> String?] = [:]
    /// For windows whose change is being applied: true while closing would leave it running
    /// with nowhere to report. The close button and ⌘W beep until it ends.
    var busy: [String: @MainActor () -> Bool] = [:]
    private var closeActions: [String: @MainActor () -> Void] = [:]
    private var alerts = 0
    /// Windows that other code puts up (Sparkle's update windows and alerts), by reason. Like
    /// the app's own windows, each keeps it a regular app until it's gone.
    private var outsideWindows: Set<String> = []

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
            if wantsMenuBarOnly { leaveOnceNothingIsOpen() }
        }
        return await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                MainActor.assumeIsolated { continuation.resume(returning: alert.runModal()) }
            }
        }
    }

    override init() {
        super.init()
        // Going menu-bar-only waits until the app isn't active; see updateActivationPolicy().
        // Not at once: macOS is still handing the menu bar to the app the user switched to, and
        // dropping out of it mid-handover makes the menu bar slide up and back. The new app's
        // menus are in place well within 0.6 s.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                MainActor.assumeIsolated { self?.updateActivationPolicy() }
            }
        }
        // Anything that brings the app forward again (an alert, a folder panel) shows it.
        NotificationCenter.default.addObserver(forName: NSApplication.willBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if NSApp.isHidden { NSApp.unhideWithoutActivation() } }
        }
    }

    /// Menu-bar-only unless a window or alert is open, or General ▸ Keep in Dock is on.
    ///
    /// Going menu-bar-only waits until the app isn't active. Switching while it's active would
    /// make macOS bring the next app forward at once, while a closing window is still on screen,
    /// so the window drops behind other apps' windows before it disappears.
    func updateActivationPolicy() {
        if wantsMenuBarOnly {
            guard !NSApp.isActive else { return }
            NSApp.setActivationPolicy(.accessory)
            // Hidden only to hand the focus on; see leaveOnceNothingIsOpen().
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        } else {
            NSApp.setActivationPolicy(.regular)
        }
    }

    private var wantsMenuBarOnly: Bool {
        windows.isEmpty && alerts == 0 && outsideWindows.isEmpty && !UserDefaults.standard.bool(forKey: "keepsInDock")
    }

    /// Keeps the app regular (Dock icon, ⌘-Tab, not hidden) while windows it doesn't manage are
    /// up, such as Sparkle's: a menu-bar-only app's windows fall behind other apps' and can't be
    /// brought back. `reason` names them; keeping or releasing the same reason twice changes
    /// nothing. Releasing the last one leaves the app as closing its last window does.
    func keepRegular(for reason: String, _ keep: Bool) {
        if keep {
            guard outsideWindows.insert(reason).inserted else { return }
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            updateActivationPolicy()
        } else {
            guard outsideWindows.remove(reason) != nil else { return }
            updateActivationPolicy()
            if wantsMenuBarOnly { leaveOnceNothingIsOpen() }
        }
    }

    /// Closing the last window or alert closes the app as far as the user can tell: once it's
    /// off screen, the app hides, so macOS brings the next app forward, and the Dock icon goes
    /// when the app resigns (see init). Hiding first rather than switching to menu-bar-only
    /// keeps the window from dropping behind other apps' windows on its way out.
    private func leaveOnceNothingIsOpen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wantsMenuBarOnly, NSApp.isActive else { return }
                NSApp.hide(nil)
            }
        }
    }

    /// Brings the window with `id` forward, or creates it.
    ///
    /// The app only gets focus if macOS allows it (it asked to be activated when launched
    /// for this command); otherwise the window still comes to the front, unfocused.
    /// `hidesTitle` hides the title in the title bar (the main window names its pane in the
    /// toolbar instead); the title still names the window in the Window menu.
    /// `takesFocus` false shows the window without bringing the app forward (progress).
    func show<Content: View>(id: String, title: String, size: CGSize, hidesTitle: Bool = false, takesFocus: Bool = true,
                             onClose: (@MainActor () -> Void)? = nil,
                             @ViewBuilder content: () -> Content) {
        defer { updateActivationPolicy() }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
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
        closeActions[id] = onClose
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
    func showSettings(selecting requested: Int?, tabs: () -> [(title: String, symbol: String, view: AnyView, size: CGSize)]) {
        defer { updateActivationPolicy() }
        NSApp.activate()
        if let window = windows["settings"], let tabs = window.contentViewController as? NSTabViewController {
            if let requested, requested != tabs.selectedTabViewItemIndex { tabs.selectedTabViewItemIndex = requested }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        let controller = NSTabViewController()
        controller.tabStyle = .toolbar
        for tab in tabs() {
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
        controller.selectedTabViewItemIndex = requested ?? UserDefaults.standard.integer(forKey: "settingsTab")
        let window = NSWindow(contentViewController: controller)
        // Like the system’s Settings windows: no minimize or zoom.
        window.styleMask = [.titled, .closable]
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
        let name = "RightClickEntries \(kind)"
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

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        AppModel.current?.keyWindowID = window.identifier?.rawValue
    }

    /// Names a window, for its title bar and the Window menu.
    func setTitle(_ title: String, of id: String) {
        windows[id]?.title = title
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
            if wantsMenuBarOnly { leaveOnceNothingIsOpen() }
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
        // Why the last attempt was refused, shown in the next alert rather than a separate one.
        var problem: String?
        while true {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = problem.map { "\($0)\n\n\(message)" } ?? message
            let field = NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 220, height: 24))
            field.placeholderString = "Password"
            let again = NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 220, height: 24))
            again.placeholderString = "Repeat password"
            // Labels stay beside the fields, so the two can be told apart once typed in.
            field.setAccessibilityLabel("Password")
            again.setAccessibilityLabel("Repeat password")
            let rows = confirm ? [[NSTextField(labelWithString: "Password:"), field], [NSTextField(labelWithString: "Repeat:"), again]]
                               : [[NSTextField(labelWithString: "Password:"), field]]
            let grid = NSGridView(views: rows)
            grid.column(at: 0).xPlacement = .trailing
            grid.rowSpacing = 8
            grid.frame = CGRect(x: 0, y: 0, width: 300, height: confirm ? 56 : 24)
            alert.accessoryView = grid
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: action)
            alert.addButton(withTitle: "Cancel")
            guard await runModal(alert) == .alertFirstButtonReturn else { return nil }
            let password = field.stringValue
            if password.isEmpty {
                problem = "Type a password, or click Cancel."
                continue
            }
            if confirm, password != again.stringValue {
                problem = "The two passwords didn’t match. Type the same password in both fields."
                continue
            }
            return password
        }
    }

    /// The open windows whose edits haven't been applied, by title.
    func titlesWithUnappliedChanges() -> [String] {
        unappliedChanges.compactMap { id, question in
            guard let window = windows[id], question() != nil else { return nil }
            return window.title
        }.sorted()
    }

    /// Whether a window with this id is open.
    func isOpen(_ id: String) -> Bool { window(id) != nil }

    func window(_ id: String) -> NSWindow? { windows[id] }

    /// Brings an open window forward without rebuilding it.
    func bringForward(_ id: String) {
        guard let window = windows[id] else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// A window with unapplied edits asks first; Keep Editing is the default.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let id = sender.identifier?.rawValue, busy[id]?() == true {
            NSSound.beep()
            return false
        }
        guard let id = sender.identifier?.rawValue, let question = unappliedChanges[id]?() else { return true }
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "Your changes haven’t been applied. If you close the window, they’re lost."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes")
        let escape = Self.escapeChoosesFirstButton(of: alert)
        alert.beginSheetModal(for: sender) { [weak self] response in
            NSEvent.removeMonitor(escape)
            guard response == .alertSecondButtonReturn else { return }
            self?.unappliedChanges[id] = nil
            sender.close()
        }
        return false
    }

    /// Asks `alert`, whose first button is the safe one (so Return, Esc and ⌘. choose it), as a
    /// sheet on the frontmost titled window, like the close questions; app-modal when there's none
    /// (asked from the menu bar extra).
    func ask(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        let escape = Self.escapeChoosesFirstButton(of: alert)
        defer { NSEvent.removeMonitor(escape) }
        if let window = NSApp.keyWindow, window.isVisible, window.styleMask.contains(.titled), window.attachedSheet == nil {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        }
        return await runModal(alert)
    }

    /// Esc and ⌘. choose the alert's first, safe button (Keep Editing), as they choose Cancel
    /// in other alerts; NSAlert only does that for a button titled Cancel. Return stays on it
    /// too. Remove the returned monitor when the alert ends.
    static func escapeChoosesFirstButton(of alert: NSAlert) -> Any {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window else { return event }
            let isEscape = event.keyCode == 53
            let isCommandPeriod = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "."
            guard isEscape || isCommandPeriod else { return event }
            alert.buttons.first?.performClick(nil)
            return nil
        } as Any
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let id = window.identifier?.rawValue else { return }
        if id == "main", let app = AppModel.current {
            app.scrollOffsets.flush()
            app.menuEditor.flushPendingSave()
            app.scriptOptions.flushPending()
        }
        unappliedChanges[id] = nil
        busy[id] = nil
        closeActions.removeValue(forKey: id)?()
        if let tabs = window.contentViewController as? NSTabViewController {
            UserDefaults.standard.set(tabs.selectedTabViewItemIndex, forKey: "settingsTab")
        }
        windows[id] = nil
        AppModel.current?.windowMenus[id] = nil
        AppModel.current?.windowCommands[id] = nil
        if AppModel.current?.keyWindowID == id { AppModel.current?.keyWindowID = nil }
        updateActivationPolicy()
        if wantsMenuBarOnly { leaveOnceNothingIsOpen() }
    }
}
