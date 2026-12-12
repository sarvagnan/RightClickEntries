import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI
import UserNotifications

/// Everything the menu bar, the main window and the command windows share.
@MainActor @Observable
final class AppModel {

    let health: HealthMonitor
    /// What the welcome window lists.
    let permissions: Permissions
    let publisher: ConfigPublisher
    /// Folders the App Store edition's sandbox may reach.
    let fileAccess: FileAccess
    let windows = WindowManager()
    let jobs: JobCenter
    /// Whether a text field is being edited, and its settings, for Edit's text submenus.
    let textEditing = TextEditingState()
    let scrollOffsets: ScrollOffsets
    /// The Finder Menu editor’s model, shared by the main window and the menu bar commands.
    let menuEditor: MenuEditorModel
    let scriptOptions: ScriptOptions
    let paneFiles = PaneFileActions()
    /// Check for Updates… and its setting (Developer ID edition, once the release key is set).
    let updates = AppUpdates()
    @ObservationIgnored private(set) lazy var router = CommandRouter(app: self)
    @ObservationIgnored private(set) lazy var hotKeys = HotKeyCenter(app: self)

    /// The running app’s model, for App Intents that run in this process.
    @ObservationIgnored nonisolated(unsafe) static weak var current: AppModel?
    private static var pendingIntentUndo = Journal()

    init(fileAccess: FileAccess = FileAccess(), initialLayout: MenuLayout) {
        publisher = ConfigPublisher(initialLayout: initialLayout)
        self.fileAccess = fileAccess
        health = HealthMonitor(publisher: publisher, fileAccess: fileAccess)
        permissions = Permissions(fileAccess: fileAccess)
        jobs = JobCenter()
        let scrollOffsets = ScrollOffsets()
        self.scrollOffsets = scrollOffsets
        menuEditor = MenuEditorModel(publisher: publisher, savedLayout: initialLayout, scrollOffsets: scrollOffsets)
        scriptOptions = ScriptOptions(publisher: publisher, fileActions: paneFiles, fileAccess: fileAccess)
        sidebarSelection = section
        AppModel.current = self
        jobs.onLongJob = { [weak self] in self?.showProgress() }
        for entry in Self.pendingIntentUndo.entries { jobs.record(entry) }
        Self.pendingIntentUndo.removeAll()
    }

    static func recordIntentUndo(_ entry: JournalEntry) {
        if let current {
            current.jobs.record(entry)
        } else {
            pendingIntentUndo.append(entry)
        }
    }

    /// Setup problems, shown as a warning on the menu bar icon.
    var needsAttention: Bool { health.hasFailures }
    var isBusy: Bool { jobs.isBusy }

    /// How much content text is enlarged (View ▸ Make Text Bigger), kept between launches.
    var textScaleStep = UserDefaults.standard.integer(forKey: TextScale.key) {
        didSet {
            guard textScaleStep != oldValue else { return }
            UserDefaults.standard.set(textScaleStep, forKey: TextScale.key)
        }
    }

    var textScale: CGFloat { TextScale.steps[min(max(textScaleStep, 0), TextScale.steps.count - 1)] }

    /// Whether Finder Menu shows its menu preview (View ▸ Show/Hide Menu Preview). It also
    /// steps aside when the window is too narrow for it.
    var showsMenuPreview = UserDefaults.standard.object(forKey: "showsMenuPreview") as? Bool ?? true {
        didSet {
            guard showsMenuPreview != oldValue else { return }
            UserDefaults.standard.set(showsMenuPreview, forKey: "showsMenuPreview")
        }
    }

    /// The main window’s current section, restored at the next launch.
    var section: MainSection? = UserDefaults.standard.string(forKey: "mainSection").flatMap(MainSection.init(rawValue:))
        .flatMap { MainSection.sidebar.contains($0) ? $0 : nil } ?? .menu {
        didSet {
            guard section != oldValue else { return }
            UserDefaults.standard.set(section?.rawValue, forKey: "mainSection")
            windows.setTitle(section?.title ?? "RightClickEntries", of: "main")
            if sidebarSelection != section { sidebarSelection = section }
        }
    }

    /// The sidebar's highlighted row. A click changes it at once, and `section`, which builds
    /// the pane, follows on the next run-loop turn, so the highlight draws without waiting for
    /// the pane (a few hundred milliseconds for Finder Menu).
    var sidebarSelection: MainSection?

    func selectFromSidebar(_ selection: MainSection?) {
        sidebarSelection = selection
        guard selection != section else { return }
        let clicked = Measure.now()
        Self.afterFrameCommits { [self] in
            Measure.record("sidebar click to highlight drawn", since: clicked)
            // A later click (or arrow key) wins.
            guard sidebarSelection == selection, section != selection else { return }
            section = selection
            Self.afterFrameCommits { Measure.record("sidebar click to pane drawn (\(selection?.rawValue ?? "none"))", since: clicked) }
        }
    }

    /// Runs `work` once Core Animation has committed the frame being built, so what changed
    /// before it is on screen first. A run-loop observer ordered after Core Animation's commit;
    /// `DispatchQueue.main.async` alone can run before that commit.
    static func afterFrameCommits(_ work: @escaping @MainActor () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// Whether the main window’s sidebar shows (View ▸ Show/Hide Sidebar), restored at launch.
    var sidebarVisibility: NavigationSplitViewVisibility =
        UserDefaults.standard.bool(forKey: "sidebarHidden") ? .detailOnly : .all {
        didSet {
            guard sidebarVisibility != oldValue else { return }
            UserDefaults.standard.set(sidebarVisibility == .detailOnly, forKey: "sidebarHidden")
        }
    }

    /// Something a menu bar command asked a section to do; the section performs it and clears it.
    enum PaneRequest: Equatable {
        case newScript(String)
        case addTemplates
        /// File-menu commands for the script or template selected in its section.
        case editSelected, revealSelected, renameSelected, duplicateSelected, trashSelected
        /// File ▸ Choose Script Icon…, Use Default Script Icon and Script Output Window.
        case chooseIcon, useDefaultIcon, outputWindow(always: Bool)
        /// File ▸ Script Shows For and Script Shows In (the Selection picker and the Menus checkboxes).
        case scriptRequirement(Requirement?), scriptMenu(MenuKind)
        /// File ▸ Try Saving Script Options Again, after the selected script's options couldn't be saved.
        case saveScriptOptions
        /// Edit ▸ Find in the Command Guide.
        case focusSearch
    }

    @ObservationIgnored private var _windowMenus: [String: WindowMenu] = [:]
    private(set) var fifthMenuTitle: String = "Rule"
    private(set) var hasKeyWindowMenu: Bool = false
    private(set) var keyWindowMenuItems: [WindowMenu.Item] = []
    private(set) var keyWindowMenuToken = 0
    @ObservationIgnored private var lastSyncedKeyWindowID: String?

    /// Each command window's own menu, by window identifier, and the window that's key.
    var windowMenus: [String: WindowMenu] {
        get { _windowMenus }
        set {
            _windowMenus = newValue
            syncKeyWindowMenu()
        }
    }
    /// The command each command window is for, so Help can open its Guide page.
    var windowCommands: [String: BuiltIn] = [:]
    var keyWindowID: String? {
        didSet {
            guard keyWindowID != oldValue else { return }
            syncKeyWindowMenu()
        }
    }

    /// The menu of the frontmost command window, if it has one.
    var keyWindowMenu: WindowMenu? { keyWindowID.flatMap { _windowMenus[$0] } }

    private func syncKeyWindowMenu() {
        let menu = keyWindowID.flatMap { _windowMenus[$0] }
        let title = menu?.title ?? "Rule"
        let hasMenu = menu != nil
        let items = menu?.items ?? []
        let windowChanged = keyWindowID != lastSyncedKeyWindowID
        lastSyncedKeyWindowID = keyWindowID
        if fifthMenuTitle != title { fifthMenuTitle = title }
        if hasKeyWindowMenu != hasMenu { hasKeyWindowMenu = hasMenu }
        if windowChanged || keyWindowMenuItems != items {
            keyWindowMenuItems = items
            keyWindowMenuToken &+= 1
        }
    }

    /// The script selected in Scripts and the template selected in Templates, for the File
    /// menu; both come back at the next launch.
    var scriptSelection: URL? = UserDefaults.standard.url(forKey: "scriptSelection") {
        didSet {
            guard scriptSelection != oldValue else { return }
            if let oldValue { scriptOptions.flushPending(for: oldValue) }
            UserDefaults.standard.set(scriptSelection, forKey: "scriptSelection")
        }
    }
    /// A template rename that was being typed when the Templates section closed and couldn't
    /// be applied: the template, and the name typed so far. Templates resumes it.
    var templateRenameDraft: (template: String, name: String)?
    /// A template's name field is open in the Templates section.
    var templateRenaming = false

    var templateSelection: String? = UserDefaults.standard.string(forKey: "templateSelection") {
        didSet {
            guard templateSelection != oldValue else { return }
            UserDefaults.standard.set(templateSelection, forKey: "templateSelection")
        }
    }

    var paneRequest: PaneRequest?

    /// Opens `section` and asks it to do `request`.
    func request(_ request: PaneRequest, in section: MainSection) {
        guard !submenuSheetBlocks(section) else { return }
        paneRequest = request
        showMain(section)
    }

    /// Asks before emptying the undo list, which can't itself be undone.
    func confirmClearUndo() {
        let count = jobs.undoable.count
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "Clear the undo history?"
        alert.informativeText = count == 1 ? "The change in it can no longer be undone." : "The \(count) changes in it can no longer be undone."
        // Cancel first, so it's the default: this can't be undone (or only until quit).
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Clear Undo History")
        // NSAlert gives a button titled Cancel the Esc key, not Return; make it the default.
        alert.buttons[0].keyEquivalent = "\r"
        Task {
            guard await windows.ask(alert) == .alertSecondButtonReturn else { return }
            jobs.clearUndo()
        }
    }

    /// Asks before replacing every rule with the standard menu, which can’t be undone.
    func resetMenu() {
        // No question first: Edit ▸ Undo Reset Finder Menu brings the rules back, as for any
        // other change in the editor.
        menuEditor.reset()
    }

    /// Opens the main window, switching to `section` if one is given. General and Shortcuts
    /// live in the Settings window, so they open that instead.
    func showMain(_ section: MainSection? = nil) {
        if let section, let tab = SettingsTab(section) { return showSettings(tab) }
        guard !submenuSheetBlocks(section) else { return }
        if let section { self.section = section }
        windows.show(id: "main", title: self.section?.title ?? "RightClickEntries", size: CGSize(width: 1200, height: 740), hidesTitle: true) {
            MainWindowView(app: self)
        }
    }

    enum SettingsTab: Int {
        case general, shortcuts

        init?(_ section: MainSection) {
            switch section {
            case .general: self = .general
            case .shortcuts: self = .shortcuts
            default: return nil
            }
        }
    }

    /// RightClickEntries ▸ Settings… (⌘,): General and Shortcuts.
    /// Opens Settings at `tab`, or where it was last left.
    func showSettings(_ tab: SettingsTab? = nil) {
        windows.showSettings(selecting: tab?.rawValue) {
            [
                ("General", "gearshape", AnyView(GeneralSettings(app: self).frame(width: 620, height: 730)), CGSize(width: 620, height: 730)),
                ("Shortcuts", "command", AnyView(ShortcutsPane(app: self).frame(width: 620, height: 480)), CGSize(width: 620, height: 480)),
            ]
        }
    }

    /// The command the Command Guide shows, restored at launch.
    var guideCommand: BuiltIn? = UserDefaults.standard.string(forKey: "guideCommand").flatMap(BuiltIn.init(rawValue:)) ?? .copyPath {
        didSet {
            guard guideCommand != oldValue else { return }
            UserDefaults.standard.set(guideCommand?.rawValue, forKey: "guideCommand")
        }
    }

    /// Opens the Command Guide, at `command` if one is given.
    /// The link that opens a Command Guide page (`rightclickentries://guide/<command>`).
    static func guideLink(_ command: BuiltIn) -> String { "rightclickentries://guide/\(command.rawValue)" }

    /// Help ▸ Copy Link to Guide Page, the Guide row's context menu and Edit ▸ Copy in its list.
    func copyGuideLink(_ command: BuiltIn) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.guideLink(command), forType: .string)
    }

    func showGuide(_ command: BuiltIn? = nil) {
        guard !submenuSheetBlocks(.guide) else { return }
        if let command {
            guideCommand = command
            guideRevealsCommand = true
        }
        showMain(.guide)
    }

    /// Set when the Guide was opened at a command (a ? button), so its list scrolls to that
    /// command instead of back to where it was left.
    var guideRevealsCommand = false

    /// While the Edit Submenu sheet is open, leaving the Finder Menu section would close it and
    /// lose its edits: instead the sheet comes forward with a beep, to be finished first.
    private func submenuSheetBlocks(_ section: MainSection?) -> Bool {
        guard let section, section != .menu, menuEditor.submenuSheet != nil else { return false }
        NSSound.beep()
        windows.bringForward("main")
        return true
    }

    /// The welcome window: the permissions RightClickEntries needs, shown at the first launch
    /// and from Setup.
    func showWelcome() {
        windows.show(id: "welcome", title: "Welcome to RightClickEntries", size: CGSize(width: 640, height: 640)) {
            WelcomeView(app: self)
        }
    }

    func showSetup() {
        showMain(.setup)
        Task { await health.refresh() }
    }

    /// Long operations show their progress and Cancel in a small window, as Finder does for
    /// copies, so they’re visible even when the menu bar item is hidden.
    func showProgress() {
        windows.show(id: "progress", title: "RightClickEntries Progress", size: CGSize(width: 440, height: 120), takesFocus: false) {
            ProgressWindow(jobs: jobs) { [weak self] in self?.windows.close("progress") }
        }
    }

    func openTemplatesFolder() {
        NSWorkspace.shared.open(MenuConfigStore.templatesURL)
    }
}

enum Notifier {
    /// Failures notify; successes stay quiet.
    /// `alertIfSilenced`: when notifications are off, say it in an alert (unless a window shows it).
    static func post(_ message: String, alertIfSilenced: Bool = true) {
        let (title, body) = split(message)
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else {
                guard alertIfSilenced else { return }
                // Notifications are off for RightClickEntries: say it in an alert instead, so a
                // failure is never silent.
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = body
                _ = await AppModel.current?.windows.runModal(alert)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// "Couldn’t rename a.txt: the disk is full." → the part before the colon as the title,
    /// so it names the operation; the rest, capitalized, as the body.
    static func split(_ message: String) -> (title: String, body: String) {
        guard let colon = message.range(of: ": "), message.distance(from: message.startIndex, to: colon.lowerBound) <= 80
        else { return ("RightClickEntries Couldn’t Finish", message) }
        let rest = String(message[colon.upperBound...])
        return (String(message[..<colon.lowerBound]), rest.prefix(1).uppercased() + rest.dropFirst())
    }
}
