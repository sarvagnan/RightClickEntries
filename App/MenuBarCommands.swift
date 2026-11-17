import FinderToolsCore
import SwiftUI

/// The app’s commands in the menu bar, which shows while one of its windows is open. Every
/// action in the windows is here too, dimmed where it doesn’t apply, so each has a fixed
/// place, a shortcut where it’s common, and a name that Help’s search can find.
struct MenuBarCommands: Commands {
    let app: AppModel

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

        CommandGroup(after: .undoRedo) {
            Divider()
            let last = app.jobs.undoable.last
            Button(last.map { "Undo \($0.title) in Finder" } ?? "Undo File Change") {
                Task { await app.jobs.undoLast() }
            }
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(last == nil)
            let redo = app.jobs.redoable
            Button(redo.map { "Redo \($0.title) in Finder" } ?? "Redo File Change") {
                Task { await app.jobs.redoLast() }
            }
            .keyboardShortcut("z", modifiers: [.command, .option, .shift])
            .disabled(redo == nil)
            Button("Undo History…") { app.showMain(.undo) }
            Button("Clear Undo History") { app.jobs.clearUndo() }
                .disabled(last == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                Button("Find Command…") { app.request(.focusSearch, in: .guide) }
                    .keyboardShortcut("f")
            }
            TextCommands()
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
            Button(app.showsMenuPreview ? "Hide Menu Preview" : "Show Menu Preview") { app.showsMenuPreview.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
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
            .keyboardShortcut("r")
            Divider()
        }

        // MARK: Rule

        CommandMenu("Rule") {
            RuleCommands(app: app, editor: app.menuEditor)
        }

        CommandGroup(replacing: .help) {
            Button("Finder Tools Help") { app.showGuide() }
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

/// The Finder Menu editor’s commands, for the selected rule and the selected item in it.
private struct RuleCommands: View {
    let app: AppModel
    let editor: MenuEditorModel

    var body: some View {
        let editing = app.section == .menu && editor.selectedRule != nil
        let item = editing ? editor.selectedEntry : nil
        Button("Add Command…") { ask(.addCommand) }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!editing)
        Button("Add App…") { ask(.addApp) }.disabled(!editing)
        Menu("Add Script") {
            let scripts = editor.context.scripts
            if scripts.isEmpty { Text("No Scripts") }
            ForEach(scripts, id: \.url) { script in
                Button(script.title) { editor.addItem(.script(path: script.url.path(percentEncoded: false))) }
            }
        }
        .disabled(!editing)
        Button("Add Submenu…") { ask(.addSubmenu) }.disabled(!editing)
        Button("Add Separator") { editor.addItem(.separator) }.disabled(!editing)
        Menu("Add Condition") {
            ForEach(ConditionField.allCases, id: \.self) { field in
                Button(field.rawValue) { editor.addCondition(field) }
            }
        }
        .disabled(!editing)
        Divider()
        Button("Move Item Up") { editor.moveSelectedItem(by: -1) }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!editor.canMoveSelectedItem(by: -1) || !editing)
        Button("Move Item Down") { editor.moveSelectedItem(by: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!editor.canMoveSelectedItem(by: 1) || !editing)
        Button(item?.hideIcon == true ? "Show Item’s Icon" : "Hide Item’s Icon") { editor.toggleSelectedIcon() }
            .disabled(item == nil || item?.item == .separator)
        Button("Remove Item") { editor.removeSelectedItem() }
            .disabled(item == nil)
        Divider()
        Button(editor.selectedRule?.enabled == false ? "Turn Rule On" : "Turn Rule Off") { editor.toggleSelectedRule() }
            .disabled(!editing)
        Button("Duplicate Rule") { editor.selection.map(editor.duplicate) }
            .keyboardShortcut("d")
            .disabled(!editing)
        Button("Delete Rule") { editor.selection.map(editor.remove) }
            .disabled(!editing)
        Divider()
        Button("Reset Finder Menu to Standard…") {
            app.showMain(.menu)
            app.confirmResetMenu()
        }
    }

    private func ask(_ request: MenuEditorModel.Request) {
        app.showMain(.menu)
        editor.request = request
    }
}

/// The standard text commands, sent to whichever text field is being edited.
private struct TextCommands: View {
    var body: some View {
        Menu("Spelling and Grammar") {
            send("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), key: ":")
            send("Check Document Now", #selector(NSText.checkSpelling(_:)), key: ";")
            Divider()
            send("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:)))
            send("Check Grammar With Spelling", #selector(NSTextView.toggleGrammarChecking(_:)))
            send("Correct Spelling Automatically", #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)))
        }
        Menu("Substitutions") {
            send("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)))
            Divider()
            send("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)))
            send("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:)))
            send("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:)))
        }
        Menu("Transformations") {
            send("Make Upper Case", #selector(NSTextView.uppercaseWord(_:)))
            send("Make Lower Case", #selector(NSTextView.lowercaseWord(_:)))
            send("Capitalize", #selector(NSTextView.capitalizeWord(_:)))
        }
        Menu("Speech") {
            send("Start Speaking", #selector(NSTextView.startSpeaking(_:)))
            send("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)))
        }
    }

    @ViewBuilder
    private func send(_ title: String, _ action: Selector, key: Character? = nil) -> some View {
        let button = Button(title) { NSApp.sendAction(action, to: nil, from: nil) }
        if let key {
            button.keyboardShortcut(KeyEquivalent(key))
        } else {
            button
        }
    }
}
