import RightClickEntriesCore
import SwiftUI

/// The app’s commands in the menu bar, which shows while one of its windows is open. Every
/// action in the windows is here too, dimmed where it doesn’t apply, so each has a fixed
/// place, a shortcut where it’s common, and a name that Help’s search can find.
struct MenuBarCommands: Commands {
    let app: AppModel?

    var body: some Commands {
        // SwiftUI creates File only if this group is present when the scene is installed.
        CommandGroup(replacing: .newItem) {
            if let app {
                FileMenuItems(app: app)
            } else {
                Button("New Rule") {}.disabled(true)
            }
        }

        if let app { menus(for: app) }
    }

    @CommandsBuilder
    private func menus(for app: AppModel) -> some Commands {
        // After About, as in other Mac apps. Only where there's an updater: the App Store
        // edition has none, and the Developer ID edition needs its release key (AppUpdates).
        if app.updates.isAvailable {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updates: app.updates)
            }
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { app.showSettings() }
                .keyboardShortcut(",")
        }

        // MARK: Edit

        CommandGroup(replacing: .undoRedo) {
            EditUndoMenuItems(app: app)
        }

        CommandGroup(after: .pasteboard) {
            EditFindMenuItems(app: app)
        }

        // MARK: View

        CommandGroup(replacing: .sidebar) {
            ViewMenuItems(app: app)
        }

        // MARK: Finder Selection

        // Not in the App Store edition: it asks Finder for the selection over Apple Events.
        if !Edition.isAppStore {
            CommandMenu("Finder Selection") {
                FinderSelectionMenu(app: app)
            }
        }

        // MARK: Rule, or the frontmost command window's own menu

        // The same Rule menu in every section, dimmed outside Finder Menu; the other sections'
        // commands are in File, Edit, View and Help, which keep their items too.
        CommandMenu(app.keyWindowMenu?.title ?? "Rule") {
            FifthMenuItems(app: app)
        }

        CommandGroup(replacing: .help) {
            HelpMenuItems(app: app)
        }
    }
}

/// Edit ▸ Undo and Redo (⌘Z, ⇧⌘Z). The front window comes first: typing, and changes made in
/// the editors. When it has nothing to undo, they undo and redo the last change to files, so
/// ⌘Z reaches a rename or a sync too. Never while a field is being edited, where one ⌘Z too
/// many would otherwise reverse files instead of text.
private struct UndoCommands: View {
    let app: AppModel
    let editing: TextEditingState

    var body: some View {
        // While the front window's change runs (a rename, an ACL apply), its own Undo waits, so
        // it can't change what's being applied; its steps stay for afterwards.
        let busy = app.keyWindowID.flatMap { app.windows.busy[$0] }?() ?? false
        let window = busy ? TextEditingState.WindowUndo() : editing.windowUndo
        let typing = editing.settings != nil
        let changingPaneFiles = app.keyWindowID == "main" && app.paneFiles.changesInProgress > 0
        let file = window.undo == nil && !typing ? app.jobs.undoable.last : nil
        Button(window.undo ?? file?.undoTitle() ?? "Undo") {
            guard app.keyWindowID != "main" || app.paneFiles.changesInProgress == 0 else { return }
            if window.undo != nil { TextEditingState.send(Selector(("undo:"))) } else { Task { await app.jobs.undoLast() } }
        }
        .keyboardShortcut("z")
        // An undo already running finishes first.
        .disabled(changingPaneFiles || (window.undo == nil && (file == nil || app.jobs.undoing)))
        let fileRedo = window.redo == nil && window.undo == nil && !typing ? app.jobs.redoable : nil
        Button(window.redo ?? fileRedo?.redoTitle() ?? "Redo") {
            guard app.keyWindowID != "main" || app.paneFiles.changesInProgress == 0 else { return }
            if window.redo != nil { TextEditingState.send(Selector(("redo:"))) } else { Task { await app.jobs.redoLast() } }
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        .disabled(changingPaneFiles || (window.redo == nil && (fileRedo == nil || app.jobs.undoing)))
    }
}

/// The Finder Menu editor’s commands, for the selected rule and the selected item in it.
private struct RuleCommands: View {
    let app: AppModel
    let editor: MenuEditorModel

    var body: some View {
        // While Edit Submenu is open, the item commands act on the sheet's list, and the
        // rule's own commands wait until it closes.
        let sheet = editor.submenuSheet
        let editing = app.section == .menu && editor.selectedRule != nil && sheet == nil
        let item = sheet?.selected ?? (editing ? editor.selectedEntry : nil)
        Button("Add Command…") { if let sheet { sheet.request = .addCommand } else { ask(.addCommand) } }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!editing && sheet == nil)
        Button("Add App…") { if let sheet { sheet.request = .addApp } else { ask(.addApp) } }
            .disabled(!editing && sheet == nil)
        DimmableMenu("Add Script", enabled: editing || sheet != nil) {
            let scripts = editor.context.scripts
            if scripts.isEmpty { Text("No Scripts") }
            ForEach(scripts, id: \.url) { script in
                Button(script.title) { add(.script(path: script.url.path(percentEncoded: false))) }
            }
        }
        Button("Add Submenu…") { ask(.addSubmenu) }.disabled(!editing)
        Button("Add Separator") { add(.separator) }.disabled(!editing && sheet == nil)
        DimmableMenu("Add Condition", enabled: editing) {
            ForEach(ConditionField.allCases, id: \.self) { field in
                Button(field.rawValue) { editor.addCondition(field) }
            }
        }
        Divider()
        Button("Move Item Up") { if let sheet { sheet.move(by: -1) } else { editor.moveSelectedItem(by: -1) } }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(sheet.map { !$0.canMove(by: -1) } ?? (!editor.canMoveSelectedItem(by: -1) || !editing))
        Button("Move Item Down") { if let sheet { sheet.move(by: 1) } else { editor.moveSelectedItem(by: 1) } }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(sheet.map { !$0.canMove(by: 1) } ?? (!editor.canMoveSelectedItem(by: 1) || !editing))
        // Items inside a submenu keep no icon setting.
        Button(item?.hideIcon == true ? "Show Icon in Finder’s Menu" : "Hide Icon in Finder’s Menu") { editor.toggleSelectedIcon() }
            .disabled(sheet != nil || item == nil || item?.item == .separator)
        // The same as Option-dragging the item: a copy right after it.
        Button("Duplicate Item") { if let sheet { sheet.duplicateSelected() } else { editor.duplicateSelectedItem() } }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(item == nil)
        Button("Remove Item") { if let sheet { sheet.removeSelected() } else { editor.removeSelectedItem() } }
            .disabled(item == nil)
        // The item's ⓘ: what the command does, in the Command Guide.
        if case let .builtIn(command)? = item?.item {
            Button("About \(command.plainTitle)") { app.showGuide(command) }
        } else {
            Button("About Item") {}.disabled(true)
        }
        Button("Edit Submenu…") { ask(.editSubmenu) }
            .disabled(sheet != nil || { if case .submenu? = item?.item { false } else { true } }())
        // The "Match all/any of these" picker, once there's more than one condition.
        let match = editor.selectedRule?.visibility.match
        DimmableMenu("Match Conditions", enabled: editing && (editor.selectedRule?.visibility.conditions.count ?? 0) >= 2) {
            Toggle("All", isOn: Binding(get: { match == .all }, set: { _ in editor.setSelectedMatch(.all) }))
            Toggle("Any", isOn: Binding(get: { match == .any }, set: { _ in editor.setSelectedMatch(.any) }))
        }
        // Each condition row's first picker: what it tests.
        DimmableMenu("Change Condition", enabled: editing && !(editor.selectedRule?.visibility.conditions.isEmpty ?? true)) {
            let conditions = editor.selectedRule?.visibility.conditions ?? []
            // One level, numbered as the condition rows are: "2. Name" makes condition 2 test
            // the name. No section headings: macOS draws those too faint to read.
            ForEach(Array(conditions.enumerated()), id: \.offset) { index, condition in
                if index > 0 { Divider() }
                ForEach(ConditionField.allCases, id: \.self) { field in
                    Toggle("\(index + 1). \(field.rawValue)", isOn: Binding(get: { ConditionField(condition) == field },
                                                                         set: { _ in editor.changeCondition(at: index, to: field) }))
                }
            }
        }
        DimmableMenu("Remove Condition", enabled: editing && !(editor.selectedRule?.visibility.conditions.isEmpty ?? true)) {
            let conditions = editor.selectedRule?.visibility.conditions ?? []
            ForEach(Array(conditions.enumerated()), id: \.offset) { index, condition in
                Button(condition.title) { editor.removeCondition(at: index) }
            }
        }
        Divider()
        Button("Move Rule Up") { editor.moveSelectedRule(by: -1) }
            .disabled(!editing || !editor.canMoveSelectedRule(by: -1))
        Button("Move Rule Down") { editor.moveSelectedRule(by: 1) }
            .disabled(!editing || !editor.canMoveSelectedRule(by: 1))
        Button(editor.selectedRule?.enabled == false ? "Turn Rule On" : "Turn Rule Off") { editor.toggleSelectedRule() }
            .disabled(!editing)
        Button("Duplicate Rule") { editor.selection.map(editor.duplicate) }
            .keyboardShortcut("d")
            .disabled(!editing)
        Button("Delete Rule") { editor.selection.map(editor.remove) }
            .disabled(!editing)
        Divider()
        Button("Try Saving Again") { editor.saveAgain() }
            .disabled(editor.error == nil)
        Button("Reset Finder Menu to Standard") {
            app.showMain(.menu)
            app.resetMenu()
        }
        .disabled(editor.submenuSheet != nil)
    }

    /// Adds to the Edit Submenu sheet while it's open, else to the selected rule.
    private func add(_ item: LayoutItem) {
        if let sheet = editor.submenuSheet { sheet.add(item) } else { editor.addItem(item) }
    }

    private func ask(_ request: MenuEditorModel.Request) {
        app.showMain(.menu)
        editor.request = request
    }
}

/// The Command Guide's commands, for the command it shows.
/// The selected script's options, in the File menu: dimmed unless a script is selected in
/// the Scripts section.
private struct ScriptOptionCommands: View {
    let app: AppModel

    var body: some View {
        let selected = app.section == .scripts
            && app.scriptSelection.map { !app.scriptOptions.isChangingFile($0) } == true
        let manifest = app.scriptSelection.flatMap { app.scriptOptions.draft(for: $0) }
            ?? app.menuEditor.context.scripts.first { $0.url == app.scriptSelection }?.manifest
        let always = manifest?.showOutput == true
        Button("Choose Script Icon…") { app.request(.chooseIcon, in: .scripts) }.disabled(!selected)
        Button("Use Default Script Icon") { app.request(.useDefaultIcon, in: .scripts) }.disabled(!selected)
        DimmableMenu("Script Shows For", enabled: selected) {
            ForEach(ScriptEditor.requirements, id: \.self) { requirement in
                Toggle(ScriptEditor.requirementTitle(requirement), isOn: Binding(
                    get: { (manifest?.requires ?? Requirement.none) == (requirement ?? Requirement.none) },
                    set: { _ in app.request(.scriptRequirement(requirement), in: .scripts) }))
            }
        }
        DimmableMenu("Script Shows In", enabled: selected) {
            ForEach(MenuKind.allCases, id: \.self) { kind in
                Toggle("Finder’s \(kind.title) Menu", isOn: Binding(
                    get: { manifest?.menus?.contains(kind) ?? true },
                    set: { _ in app.request(.scriptMenu(kind), in: .scripts) }))
                // The only menu still chosen can't be turned off, as in the pane.
                .disabled((manifest?.menus ?? MenuKind.allCases) == [kind])
            }
        }
        DimmableMenu("Script Output Window", enabled: selected) {
            Toggle("Only on Failure", isOn: Binding(get: { !always }, set: { _ in app.request(.outputWindow(always: false), in: .scripts) }))
            Toggle("Always", isOn: Binding(get: { always }, set: { _ in app.request(.outputWindow(always: true), in: .scripts) }))
        }
        Button("Try Saving Script Options Again") { app.request(.saveScriptOptions, in: .scripts) }
            .disabled(!selected || app.scriptSelection.flatMap { app.scriptOptions.error(for: $0) } == nil)
    }
}

// Each menu is its own view, so a change re-evaluates only the menus that read it (a
// section change no longer rebuilds the whole menu bar).

/// File: new items, the selected script or template, and the folders.
private struct FileMenuItems: View {
    let app: AppModel
    /// Redraws "Open in …" when Settings changes the editor (Editing reads it directly).
    @AppStorage(Editing.editorKey) private var editorPath = ""
    /// A script or template is selected in its own section.
    private var hasFileSelection: Bool {
        (app.section == .scripts && app.scriptSelection != nil) || (app.section == .templates && app.templateSelection != nil)
    }

    private func fileRequest(_ request: AppModel.PaneRequest) {
        guard let section = app.section else { return }
        app.request(request, in: section)
    }

    var body: some View {
        Button("New Rule") {
            app.showMain(.menu)
            app.menuEditor.addRule()
        }
        .keyboardShortcut("n")
        // Not while Edit Submenu is open: a new rule would close the sheet and lose its edits.
        .disabled(app.menuEditor.submenuSheet != nil)
        Menu("New Script") {
            Button("Shell Script") { app.request(.newScript("sh"), in: .scripts) }
            Button("Python Script") { app.request(.newScript("py"), in: .scripts) }
            Button("AppleScript") { app.request(.newScript("applescript"), in: .scripts) }
        }
        Button("Add Template Files…") { app.request(.addTemplates, in: .templates) }
            .keyboardShortcut("n", modifiers: [.command, .option])
        Divider()
        Button("Open in \(Editing.editorName)") { fileRequest(.editSelected) }
            .keyboardShortcut("o")
            .disabled(!hasFileSelection)
        Button("Show in Finder") { fileRequest(.revealSelected) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!hasFileSelection)
        Button("Rename Template…") { fileRequest(.renameSelected) }
            .disabled(!(app.section == .templates && app.templateSelection != nil))
        Button("Duplicate Template") { fileRequest(.duplicateSelected) }
            .disabled(!(app.section == .templates && app.templateSelection != nil))
        Button("Move to Trash") { fileRequest(.trashSelected) }
            .disabled(!hasFileSelection)
        Divider()
        // The selected script's options (Scripts section), dimmed otherwise.
        ScriptOptionCommands(app: app)
        Divider()
        Button("Open Scripts Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
        Button("Open Templates Folder") { app.openTemplatesFolder() }
    }
}

/// Edit: Undo and Redo, file changes in Finder, and the undo history.
private struct EditUndoMenuItems: View {
    let app: AppModel

    var body: some View {
        UndoCommands(app: app, editing: app.textEditing)
        Divider()
        let last = app.jobs.undoable.last
        Button(last.map { $0.undoTitle(" in Finder") } ?? "Undo File Change") {
            Task { await app.jobs.undoLast() }
        }
        .keyboardShortcut("z", modifiers: [.command, .option])
        .disabled(last == nil || app.jobs.undoing)
        let redo = app.jobs.redoable
        Button(redo.map { $0.redoTitle(" in Finder") } ?? "Redo File Change") {
            Task { await app.jobs.redoLast() }
        }
        .keyboardShortcut("z", modifiers: [.command, .option, .shift])
        .disabled(redo == nil || app.jobs.undoing)
        Button("Undo History") { app.showMain(.undo) }
        Button("Clear Undo History…") { app.confirmClearUndo() }
            .disabled(last == nil)
    }
}

/// Edit ▸ Find, and the text menus.
private struct EditFindMenuItems: View {
    let app: AppModel
    @AppStorage("guideSearch") private var guideSearch = ""
    @AppStorage("commandPickerSearch") private var pickerSearch = ""

    /// Sends a find-bar action to the focused text view (script output).
    private static func findPanel(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: nil, from: item)
    }

    var body: some View {
        Divider()
        Menu("Find") {
            // Find… searches script output (dimmed elsewhere); ⌘F goes to it there and to
            // Find Command… otherwise. The items stay the same either way.
            let output = app.keyWindowID?.hasPrefix("script-") == true
            Button("Find…") { Self.findPanel(.showFindInterface) }
                .keyboardShortcut(output ? KeyboardShortcut("f") : nil)
                .disabled(!output)
            Button("Find Next") { Self.findPanel(.nextMatch) }
                .keyboardShortcut("g")
                .disabled(!output)
            Button("Find Previous") { Self.findPanel(.previousMatch) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!output)
            Divider()
            Button("Find Command…") { app.request(.focusSearch, in: .guide) }
                .keyboardShortcut(output ? nil : KeyboardShortcut("f"))
            // The Clear Search buttons: the Add Command picker's while it's open, else the Guide's.
            Button("Clear Search") { if pickerSearch.isEmpty { guideSearch = "" } else { pickerSearch = "" } }
                .disabled(guideSearch.isEmpty && pickerSearch.isEmpty)
        }
        TextMenus(state: app.textEditing)
    }
}

/// View: the sidebar and sections, the menu preview, text size, setup and running work.
private struct ViewMenuItems: View {
    let app: AppModel
    /// The Finder Menu editor's preview is on screen, so its controls apply.
    private var previewShown: Bool {
        app.section == .menu && app.keyWindowMenu == nil && app.showsMenuPreview && app.menuEditor.previewFits
    }

    var body: some View {
        Button(app.sidebarVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar") {
            withAnimation { app.sidebarVisibility = app.sidebarVisibility == .detailOnly ? .all : .detailOnly }
        }
        .keyboardShortcut("s", modifiers: [.control, .command])
        Divider()
        ForEach(Array(MainSection.sidebar.enumerated()), id: \.element) { index, section in
            Button(section.title) { app.showMain(section) }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
        }
        Divider()
        Button(app.showsMenuPreview && app.menuEditor.previewFits ? "Hide Menu Preview" : "Show Menu Preview") { app.showsMenuPreview.toggle() }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(app.section != .menu || app.keyWindowMenu != nil || !app.menuEditor.previewFits)
        // The preview's own controls, so they can be found from the menu bar too.
        DimmableMenu("Preview Selection", enabled: previewShown) {
            ForEach(MenuEditorModel.builtInSamples, id: \.self) { path in
                Toggle((path as NSString).lastPathComponent, isOn: Binding(
                    get: { app.menuEditor.previewSamples.map { $0.path(percentEncoded: false) } == [path] },
                    set: { _ in app.menuEditor.previewSample(path) }))
            }
            Divider()
            Button("Choose Files…") { app.menuEditor.choosePreviewFiles() }
        }
        DimmableMenu("Preview Menu", enabled: previewShown) {
            Picker("Preview Menu", selection: Binding(get: { app.menuEditor.previewKind }, set: { app.menuEditor.previewKind = $0 })) {
                ForEach(MenuKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        }
        Divider()
        Button("Make Text Bigger") { app.textScaleStep += 1 }
            .keyboardShortcut("+")
            .disabled(app.textScaleStep >= TextScale.steps.count - 1)
        Button("Make Text Smaller") { app.textScaleStep -= 1 }
            .keyboardShortcut("-")
            .disabled(app.textScaleStep <= 0)
        Button("Actual Size") { app.textScaleStep = 0 }
            .keyboardShortcut("0")
            .disabled(app.textScaleStep == 0)
        Divider()
        Button("Check Setup Again") {
            app.showSetup()
        }
        // A command window's own ⌘R (Scan Again, Compare Again) wins while it's in front.
        .keyboardShortcut(app.keyWindowMenu == nil ? KeyboardShortcut("r") : nil)
        // Setup's Fix buttons, for whatever needs attention.
        let fixes = app.health.checks.compactMap { check in check.fix.map { (check.title, $0) } }
        DimmableMenu("Fix Setup", enabled: !fixes.isEmpty) {
            ForEach(fixes, id: \.0) { title, fix in
                Button("\(title): \(fix.title)") { app.health.perform(fix) }
            }
        }
        // Operations running in the background, as in the progress window and the menu bar
        // item; ⌘. stops the first unless a command window's own Stop is in front.
        // One Stop for the oldest operation that can stop (the progress window lists them
        // all), dimmed when there's none, so the menu keeps its shape.
        Divider()
        let stoppable = app.jobs.jobs.first(where: \.canStop)
        Button(stoppable.map { "Stop \($0.title)" } ?? "Stop") { stoppable?.cancel.cancel() }
            .disabled(stoppable == nil)
            .keyboardShortcut(app.keyWindowMenu == nil ? KeyboardShortcut(".") : nil)
        // Every operation that can stop, each on its own (the progress window's Stop buttons).
        DimmableMenu("Stop Operation", enabled: app.jobs.jobs.contains(where: \.canStop)) {
            ForEach(app.jobs.jobs) { job in
                Button(job.title) { job.cancel.cancel() }
                    .disabled(!job.canStop)
            }
        }
        Button("Show Progress") { app.showProgress() }
            .disabled(app.jobs.jobs.isEmpty)
        Divider()
    }
}

/// The fifth menu: the frontmost command window's own menu, or Rule.
private struct FifthMenuItems: View {
    let app: AppModel

    var body: some View {
        if let menu = app.keyWindowMenu {
            WindowMenuItems(items: menu.items)
        } else {
            RuleCommands(app: app, editor: app.menuEditor)
        }
    }
}

/// Help.
private struct HelpMenuItems: View {
    let app: AppModel

    var body: some View {
        Button("RightClickEntries Help") { app.showGuide() }
        Divider()
        // The Command Guide's buttons for the command it shows.
        Button("Show \(app.guideCommand?.plainTitle ?? "Command") in Finder Menu Editor") { app.showMain(.menu) }
            .disabled(app.section != .guide || app.guideCommand == nil)
        Button("Add a Keyboard Shortcut for \(app.guideCommand?.plainTitle ?? "Command")…") { app.showSettings(.shortcuts) }
            .disabled(app.section != .guide || !HotKeyCommand.allCases.contains { $0.builtIn == app.guideCommand })
        Button("Copy Link to \(app.guideCommand?.plainTitle ?? "Command") Guide Page") { app.guideCommand.map(app.copyGuideLink) }
            .disabled(app.section != .guide || app.guideCommand == nil)
        Divider()
        // The frontmost command window's own page in the Command Guide (its ? button),
        // dimmed when no command window is in front.
        let command = app.keyWindowID.flatMap { app.windowCommands[$0] }
        Button(command.map { "\($0.plainTitle) Help" } ?? "Command Window Help") { command.map { app.showGuide($0) } }
            .disabled(command == nil)
        Button("Set Shortcuts for Services…") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
        }
        Button("Keyboard Shortcuts") {
            app.windows.show(id: "shortcuts-reference", title: "Keyboard Shortcuts", size: CGSize(width: 560, height: 640)) {
                ShortcutsReference()
            }
        }
    }
}

/// A submenu that shows dimmed when it doesn't apply. In the menu bar, SwiftUI's `.disabled`
/// on a `Menu` dims its items but leaves the submenu itself looking available; a dimmed item
/// with the same title stands in for it instead.
private struct DimmableMenu<Content: View>: View {
    let title: String
    let enabled: Bool
    @ViewBuilder let content: () -> Content

    init(_ title: String, enabled: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.enabled = enabled
        self.content = content
    }

    var body: some View {
        if enabled {
            Menu(title, content: content)
        } else {
            Button(title) {}.disabled(true)
        }
    }
}

/// RightClickEntries ▸ Check for Updates…, also in the menu bar item's menu. Dimmed while Sparkle
/// is already checking or showing an update.
struct CheckForUpdatesButton: View {
    let updates: AppUpdates

    var body: some View {
        Button("Check for Updates…") { updates.checkForUpdates() }
            .disabled(!updates.canCheck)
            .accessibilityIdentifier("check-for-updates")
    }
}
