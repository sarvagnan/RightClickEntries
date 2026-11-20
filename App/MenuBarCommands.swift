import FinderToolsCore
import SwiftUI

/// The app’s commands in the menu bar, which shows while one of its windows is open. Every
/// action in the windows is here too, dimmed where it doesn’t apply, so each has a fixed
/// place, a shortcut where it’s common, and a name that Help’s search can find.
struct MenuBarCommands: Commands {
    @AppStorage("guideSearch") private var guideSearch = ""
    @AppStorage("commandPickerSearch") private var pickerSearch = ""
    let app: AppModel

    /// The Finder Menu editor's preview is on screen, so its controls apply.
    private var previewShown: Bool {
        app.section == .menu && app.keyWindowMenu == nil && app.showsMenuPreview && app.menuEditor.previewFits
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { app.showSettings() }
                .keyboardShortcut(",")
        }

        // MARK: File

        CommandGroup(replacing: .newItem) {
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
            Button("Open Scripts Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
            Button("Open Templates Folder") { app.openTemplatesFolder() }
        }

        // MARK: Edit

        CommandGroup(replacing: .undoRedo) {
            UndoCommands(app: app, editing: app.textEditing)
            Divider()
            let last = app.jobs.undoable.last
            Button(last.map { $0.undoTitle(" in Finder") } ?? "Undo File Change") {
                Task { await app.jobs.undoLast() }
            }
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(last == nil)
            let redo = app.jobs.redoable
            Button(redo.map { $0.redoTitle(" in Finder") } ?? "Redo File Change") {
                Task { await app.jobs.redoLast() }
            }
            .keyboardShortcut("z", modifiers: [.command, .option, .shift])
            .disabled(redo == nil)
            Button("Undo History") { app.showMain(.undo) }
            Button("Clear Undo History…") { app.confirmClearUndo() }
                .disabled(last == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                // In script output, Find searches the output; elsewhere it finds a command.
                if app.keyWindowID?.hasPrefix("script-") == true {
                    Button("Find…") { Self.findPanel(.showFindInterface) }
                        .keyboardShortcut("f")
                    Button("Find Next") { Self.findPanel(.nextMatch) }
                        .keyboardShortcut("g")
                    Button("Find Previous") { Self.findPanel(.previousMatch) }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    Divider()
                    Button("Find Command…") { app.request(.focusSearch, in: .guide) }
                } else {
                    Button("Find Command…") { app.request(.focusSearch, in: .guide) }
                        .keyboardShortcut("f")
                }
                // The Clear Search buttons: the Add Command picker's while it's open, else the Guide's.
                Button("Clear Search") { if pickerSearch.isEmpty { guideSearch = "" } else { pickerSearch = "" } }
                    .disabled(guideSearch.isEmpty && pickerSearch.isEmpty)
            }
            TextMenus(state: app.textEditing)
        }

        // MARK: View

        CommandGroup(replacing: .sidebar) {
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
            Menu("Preview Selection") {
                ForEach(MenuEditorModel.builtInSamples, id: \.self) { path in
                    Toggle((path as NSString).lastPathComponent, isOn: Binding(
                        get: { app.menuEditor.previewSamples.map { $0.path(percentEncoded: false) } == [path] },
                        set: { _ in app.menuEditor.previewSample(path) }))
                }
                Divider()
                Button("Choose Files…") { app.menuEditor.choosePreviewFiles() }
            }
            .disabled(!previewShown)
            Picker("Preview Menu", selection: Binding(get: { app.menuEditor.previewKind }, set: { app.menuEditor.previewKind = $0 })) {
                ForEach(MenuKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(!previewShown)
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
            // Operations running in the background, as in the progress window and the menu bar
            // item; ⌘. stops the first unless a command window's own Stop is in front.
            // With nothing running, a dimmed Stop keeps the group in place.
            Divider()
            if app.jobs.jobs.isEmpty {
                Button("Stop") {}
                    .disabled(true)
            } else {
                ForEach(Array(app.jobs.jobs.enumerated()), id: \.element.id) { index, job in
                    Button("Stop \(job.title)") { job.cancel.cancel() }
                        .disabled(!job.canStop)
                        .keyboardShortcut(index == 0 && app.keyWindowMenu == nil ? KeyboardShortcut(".") : nil)
                }
            }
            Divider()
        }

        // MARK: Finder Selection

        CommandMenu("Finder Selection") {
            FinderSelectionMenu(app: app)
        }

        // MARK: Rule, or the frontmost command window's own menu

        CommandMenu(app.keyWindowMenu?.title ?? sectionMenuTitle) {
            if let menu = app.keyWindowMenu {
                WindowMenuItems(items: menu.items)
            } else if app.section == .guide {
                GuideCommands(app: app)
            } else if app.section == .scripts {
                ScriptCommands(app: app)
            } else if app.section == .setup {
                SetupCommands(app: app)
            } else if app.section == .templates {
                TemplateCommands(app: app)
            } else if app.section == .undo {
                HistoryCommands(app: app)
            } else {
                RuleCommands(app: app, editor: app.menuEditor)
            }
        }

        CommandGroup(replacing: .help) {
            Button("Finder Tools Help") { app.showGuide() }
            // The frontmost command window's own page in the Command Guide (its ? button).
            if let command = app.keyWindowID.flatMap({ app.windowCommands[$0] }) {
                Button("\(command.plainTitle) Help") { app.showGuide(command) }
            }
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

    /// Sends a find-bar action to the focused text view (script output).
    private static func findPanel(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: nil, from: item)
    }

    /// The fifth menu's title for the main window's section.
    private var sectionMenuTitle: String {
        switch app.section {
        case .guide: "Command"
        case .scripts: "Script"
        case .setup: "Setup"
        case .templates: "Template"
        case .undo: "History"
        default: "Rule"
        }
    }

    /// A script or template is selected in its own section.
    private var hasFileSelection: Bool {
        (app.section == .scripts && app.scriptSelection != nil) || (app.section == .templates && app.templateSelection != nil)
    }

    private func fileRequest(_ request: AppModel.PaneRequest) {
        guard let section = app.section else { return }
        app.request(request, in: section)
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
        let window = editing.windowUndo
        let typing = editing.settings != nil
        let file = window.undo == nil && !typing ? app.jobs.undoable.last : nil
        Button(window.undo ?? file?.undoTitle() ?? "Undo") {
            if window.undo != nil { TextEditingState.send(Selector(("undo:"))) } else { Task { await app.jobs.undoLast() } }
        }
        .keyboardShortcut("z")
        .disabled(window.undo == nil && file == nil)
        let fileRedo = window.redo == nil && window.undo == nil && !typing ? app.jobs.redoable : nil
        Button(window.redo ?? fileRedo?.redoTitle() ?? "Redo") {
            if window.redo != nil { TextEditingState.send(Selector(("redo:"))) } else { Task { await app.jobs.redoLast() } }
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        .disabled(window.redo == nil && fileRedo == nil)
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
        Menu("Add Script") {
            let scripts = editor.context.scripts
            if scripts.isEmpty { Text("No Scripts") }
            ForEach(scripts, id: \.url) { script in
                Button(script.title) { add(.script(path: script.url.path(percentEncoded: false))) }
            }
        }
        .disabled(!editing && sheet == nil)
        Button("Add Submenu…") { ask(.addSubmenu) }.disabled(!editing)
        Button("Add Separator") { add(.separator) }.disabled(!editing && sheet == nil)
        Menu("Add Condition") {
            ForEach(ConditionField.allCases, id: \.self) { field in
                Button(field.rawValue) { editor.addCondition(field) }
            }
        }
        .disabled(!editing)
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
        Menu("Match Conditions") {
            Toggle("All", isOn: Binding(get: { match == .all }, set: { _ in editor.setSelectedMatch(.all) }))
            Toggle("Any", isOn: Binding(get: { match == .any }, set: { _ in editor.setSelectedMatch(.any) }))
        }
        .disabled(!editing || (editor.selectedRule?.visibility.conditions.count ?? 0) < 2)
        Menu("Remove Condition") {
            let conditions = editor.selectedRule?.visibility.conditions ?? []
            ForEach(Array(conditions.enumerated()), id: \.offset) { index, condition in
                Button(condition.title) { editor.removeCondition(at: index) }
            }
        }
        .disabled(!editing || (editor.selectedRule?.visibility.conditions.isEmpty ?? true))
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
        Button("Reset Finder Menu to Standard…") {
            app.showMain(.menu)
            app.confirmResetMenu()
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
private struct GuideCommands: View {
    let app: AppModel

    var body: some View {
        let command = app.guideCommand
        Button("Show in Finder Menu Editor") { app.showMain(.menu) }
            .disabled(command == nil)
        Button("Add a Keyboard Shortcut…") { app.showSettings(.shortcuts) }
            .disabled(!HotKeyCommand.allCases.contains { $0.builtIn == command })
        Divider()
        Button("Find Command…") { app.request(.focusSearch, in: .guide) }
    }
}

/// The Scripts section's commands, for the selected script.
private struct ScriptCommands: View {
    let app: AppModel

    var body: some View {
        let selected = app.scriptSelection != nil
        Menu("New Script") {
            Button("Shell Script") { app.request(.newScript("sh"), in: .scripts) }
            Button("Python Script") { app.request(.newScript("py"), in: .scripts) }
            Button("AppleScript") { app.request(.newScript("applescript"), in: .scripts) }
        }
        Divider()
        Button("Open in \(Editing.editorName)") { app.request(.editSelected, in: .scripts) }.disabled(!selected)
        Button("Show in Finder") { app.request(.revealSelected, in: .scripts) }.disabled(!selected)
        Button("Choose Icon…") { app.request(.chooseIcon, in: .scripts) }.disabled(!selected)
        Button("Use Default Icon") { app.request(.useDefaultIcon, in: .scripts) }.disabled(!selected)
        Button("Try Saving Again") { app.request(.saveScriptOptions, in: .scripts) }
            .disabled(app.scriptSelection.map { app.unsavedScriptManifests[$0] == nil } ?? true)
        let always = app.menuEditor.context.scripts.first { $0.url == app.scriptSelection }?.manifest.showOutput == true
        let manifest = app.menuEditor.context.scripts.first { $0.url == app.scriptSelection }?.manifest
        Menu("Shows For") {
            ForEach(ScriptEditor.requirements, id: \.self) { requirement in
                Toggle(ScriptEditor.requirementTitle(requirement), isOn: Binding(
                    get: { (manifest?.requires ?? Requirement.none) == (requirement ?? Requirement.none) },
                    set: { _ in app.request(.scriptRequirement(requirement), in: .scripts) }))
            }
        }
        .disabled(!selected)
        Menu("Shows In") {
            ForEach(MenuKind.allCases, id: \.self) { kind in
                Toggle("Finder’s \(kind.title) Menu", isOn: Binding(
                    get: { manifest?.menus?.contains(kind) ?? true },
                    set: { _ in app.request(.scriptMenu(kind), in: .scripts) }))
                // The only menu still chosen can't be turned off, as in the pane.
                .disabled((manifest?.menus ?? MenuKind.allCases) == [kind])
            }
        }
        .disabled(!selected)
        Menu("Output Window") {
            Toggle("Only on Failure", isOn: Binding(get: { !always }, set: { _ in app.request(.outputWindow(always: false), in: .scripts) }))
            Toggle("Always", isOn: Binding(get: { always }, set: { _ in app.request(.outputWindow(always: true), in: .scripts) }))
        }
        .disabled(!selected)
        Divider()
        Button("Move to Trash") { app.request(.trashSelected, in: .scripts) }.disabled(!selected)
    }
}

/// The Templates section's commands, for the selected template.
private struct TemplateCommands: View {
    let app: AppModel

    var body: some View {
        let selected = app.templateSelection != nil
        Button("Add Template Files…") { app.request(.addTemplates, in: .templates) }
        Divider()
        Button("Open in \(Editing.editorName)") { app.request(.editSelected, in: .templates) }.disabled(!selected)
        Button("Show in Finder") { app.request(.revealSelected, in: .templates) }.disabled(!selected)
        Button("Rename Template…") { app.request(.renameSelected, in: .templates) }.disabled(!selected)
        Button("Duplicate Template") { app.request(.duplicateSelected, in: .templates) }.disabled(!selected)
        Divider()
        Button("Move to Trash") { app.request(.trashSelected, in: .templates) }.disabled(!selected)
        Divider()
        Button("Open Templates Folder") { app.openTemplatesFolder() }
    }
}

/// The Undo section's commands: the newest change, and clearing the list.
private struct HistoryCommands: View {
    let app: AppModel

    var body: some View {
        let last = app.jobs.undoable.last
        Button(last.map { $0.undoTitle() } ?? "Undo File Change") { Task { await app.jobs.undoLast() } }
            .disabled(last == nil)
        Divider()
        Button("Clear Undo History…") { app.confirmClearUndo() }
            .disabled(app.jobs.undoable.isEmpty)
    }
}

/// Setup's commands: check again, and each fix the checks offer.
private struct SetupCommands: View {
    let app: AppModel

    var body: some View {
        Button("Check Again") { app.showSetup() }
        let fixes = app.health.checks.compactMap { check in check.fix.map { (check.title, $0) } }
        if !fixes.isEmpty {
            Divider()
            ForEach(fixes, id: \.0) { title, fix in
                Section(title) {
                    Button(fix.title) { app.health.perform(fix) }
                }
            }
        }
    }
}
