import FinderToolsCore
import SwiftUI

/// Every Finder Tools command, acting on what's selected in Finder. Finder's own menu bar
/// can't hold an extension's commands, so this is their menu bar route: in the app's menu
/// bar and in the menu bar item. Grouped as in the Command Guide; submenus as in Finder's.
struct FinderSelectionMenu: View {
    let app: AppModel

    var body: some View {
        let context = app.publisher.currentContext()
        ForEach(BuiltIn.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
                ForEach(BuiltIn.allCases.filter { $0.group == group }, id: \.self) { command in
                    ForEach(Array(MenuLayout.nodes(for: command, context).enumerated()), id: \.offset) { _, node in
                        FinderSelectionItem(node: node, app: app)
                    }
                }
            }
        }
        // Apps added to Finder's menu with Add ▸ App….
        let apps = app.publisher.customApps()
        if !apps.isEmpty {
            Section("Your apps") {
                ForEach(apps, id: \.path) { appRef in
                    Button("Open in \(appRef.name)") { app.runOnFinderSelection(.openWith(appPath: appRef.path), title: "Open in \(appRef.name)") }
                }
            }
        }
        Divider()
        Button("Command Guide") { app.showGuide() }
    }
}

/// One entry, or a submenu of them.
private struct FinderSelectionItem: View {
    let node: MenuNode
    let app: AppModel

    private func shortcut(for action: MenuAction) -> KeyboardShortcut? {
        let terminal = app.publisher.terminal
        guard let (_, combo) = app.hotKeys.combos.first(where: { $0.key.action(terminal: terminal) == action }) else { return nil }
        return combo.keyboardShortcut
    }

    var body: some View {
        switch node {
        case let .entry(entry):
            Button { app.runOnFinderSelection(entry.action, title: entry.title) } label: {
                if let symbol = entry.symbolName { Label(entry.title, systemImage: symbol) } else { Text(entry.title) }
            }
            // The global shortcut set for this command in Settings, shown where the command is.
            .keyboardShortcut(shortcut(for: entry.action))
        case let .submenu(title, symbol, children):
            Menu {
                ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                    AnyView(FinderSelectionItem(node: child, app: app))
                }
            } label: {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
        case .separator:
            Divider()
        case let .group(_, _, children):
            ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                AnyView(FinderSelectionItem(node: child, app: app))
            }
        }
    }
}

extension AppModel {
    /// Runs a command on Finder's selection (or, with nothing selected, its front window's
    /// folder), as the global keyboard shortcuts do.
    func runOnFinderSelection(_ action: MenuAction, title: String) {
        do {
            let (selection, folder) = try HotKeyCenter.finderSelection()
            router.perform(CommandEnvelope(action: action, menuKind: selection.isEmpty ? .container : .items,
                                           selection: selection, folder: folder))
        } catch {
            Notifier.post("\(title): \(error.localizedDescription)")
        }
    }
}
