import RightClickEntriesCore
import SwiftUI

/// Every RightClickEntries command, acting on what's selected in Finder. Finder's own menu bar
/// can't hold an extension's commands, so this is their menu bar route: in the app's menu
/// bar and in the menu bar item. Grouped as in the Command Guide; submenus as in Finder's.
struct FinderSelectionMenu: View {
    let app: AppModel
    /// One level only: each command's submenu items are listed in its place, named with the
    /// command ("Copy Path: POSIX Path"). For the menu bar item, where this menu is already a
    /// submenu.
    var flat = false

    var body: some View {
        let context = app.publisher.currentContext()
        // Groups as in the Command Guide, set apart by separators. No section headings: macOS
        // draws menu headings too faint to read (about 2:1).
        ForEach(Array(BuiltIn.Group.allCases.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            let nodes = BuiltIn.allCases.filter { $0.group == group }.flatMap { MenuLayout.nodes(for: $0, context) }
            if flat {
                ForEach(Array(Self.flatten(nodes).enumerated()), id: \.offset) { _, item in
                    FinderSelectionItem(node: .entry(item.entry), app: app, title: item.title)
                }
            } else {
                ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                    FinderSelectionItem(node: node, app: app)
                }
            }
        }
        // Apps added to Finder's menu with Add ▸ App….
        let apps = app.publisher.customApps()
        if !apps.isEmpty {
            Divider()
            ForEach(apps, id: \.path) { appRef in
                Button("Open in \(appRef.name)") { app.runOnFinderSelection(.openWith(appPath: appRef.path), title: "Open in \(appRef.name)") }
            }
        }
        Divider()
        Button("Command Guide") { app.showGuide() }
    }
}

extension FinderSelectionMenu {
    /// Every entry, in order, with a submenu's entries named after it ("Copy Path: POSIX Path").
    static func flatten(_ nodes: [MenuNode], prefix: String? = nil) -> [(entry: MenuEntry, title: String)] {
        nodes.flatMap { node -> [(entry: MenuEntry, title: String)] in
            switch node {
            case let .entry(entry): [(entry, prefix.map { "\($0): \(entry.title)" } ?? entry.title)]
            case .separator: []
            case let .group(_, _, children): flatten(children, prefix: prefix)
            case let .submenu(title, _, children): flatten(children, prefix: prefix.map { "\($0): \(title)" } ?? title)
            }
        }
    }
}

/// One entry, or a submenu of them.
private struct FinderSelectionItem: View {
    let node: MenuNode
    let app: AppModel
    /// The entry's title as shown, when it differs from its own (a flattened submenu's).
    var title: String? = nil

    private func shortcut(for action: MenuAction) -> KeyboardShortcut? {
        let terminal = app.publisher.terminal
        guard let (_, combo) = app.hotKeys.combos.first(where: { $0.key.action(terminal: terminal) == action }) else { return nil }
        return combo.keyboardShortcut
    }

    var body: some View {
        switch node {
        case let .entry(entry):
            Button { app.runOnFinderSelection(entry.action, title: entry.title) } label: {
                if let symbol = entry.symbolName { Label(title ?? entry.title, systemImage: symbol) } else { Text(title ?? entry.title) }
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
