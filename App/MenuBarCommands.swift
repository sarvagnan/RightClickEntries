import FinderToolsCore
import SwiftUI

/// The app's own commands in the menu bar, which shows while the main window is open. Each
/// also has a button or context menu in the window; these give them a fixed place, a
/// shortcut and a name that Help's search can find.
struct MenuBarCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { app.showMain(.general) }
                .keyboardShortcut(",")
        }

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
            Divider()
            Button("Open Scripts Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
            Button("Open Templates Folder") { app.openTemplatesFolder() }
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Duplicate Rule") { app.menuEditor.selection.map(app.menuEditor.duplicate) }
                .keyboardShortcut("d")
                .disabled(!editingRules)
            Button("Delete Rule") { app.menuEditor.selection.map(app.menuEditor.remove) }
                .disabled(!editingRules)
            Button("Reset Finder Menu to Standard…") {
                app.showMain(.menu)
                app.confirmResetMenu()
            }
        }

        CommandGroup(replacing: .sidebar) {
            Button(app.sidebarVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar") {
                withAnimation { app.sidebarVisibility = app.sidebarVisibility == .detailOnly ? .all : .detailOnly }
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            Divider()
            ForEach(Array(MainSection.allCases.enumerated()), id: \.element) { index, section in
                Button(section.title) { app.showMain(section) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            Divider()
        }

        CommandGroup(replacing: .help) {
            Button("Finder Tools Help") { app.showGuide() }
                .keyboardShortcut("?")
        }
    }

    /// Duplicate and Delete Rule act on the rule selected in Finder Menu.
    private var editingRules: Bool {
        app.section == .menu && app.menuEditor.selection != nil
    }
}
