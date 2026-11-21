import FinderToolsCore
import SwiftUI

/// Every Finder Tools command, acting on what's selected in Finder. Finder's own menu bar
/// can't hold an extension's commands, so this is their menu bar route: in the app's menu
/// bar and in the menu bar item. Grouped as in the Command Guide; submenus as in Finder's.
struct FinderSelectionMenu: View {
    let app: AppModel
    /// One level only: each command's submenu becomes a section headed by its title. For the
    /// menu bar item, where this menu is already a submenu.
    var flat = false

    var body: some View {
        let context = app.publisher.currentContext()
        ForEach(BuiltIn.Group.allCases, id: \.self) { group in
            let nodes = BuiltIn.allCases.filter { $0.group == group }.flatMap { MenuLayout.nodes(for: $0, context) }
            if flat {
                ForEach(Array(Self.blocks(header: group.rawValue, nodes: nodes).enumerated()), id: \.offset) { _, block in
                    Section(block.header) {
                        ForEach(Array(block.nodes.enumerated()), id: \.offset) { _, node in
                            FinderSelectionItem(node: node, app: app)
                        }
                    }
                }
            } else {
                Section(group.rawValue) {
                    ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                        FinderSelectionItem(node: node, app: app)
                    }
                }
            }
        }
        // Apps added to Finder's menu with Add ▸ App….
        let apps = app.publisher.customApps()
        if !apps.isEmpty {
            Section("Your Apps") {
                ForEach(apps, id: \.path) { appRef in
                    Button("Open in \(appRef.name)") { app.runOnFinderSelection(.openWith(appPath: appRef.path), title: "Open in \(appRef.name)") }
                }
            }
        }
        Divider()
        Button("Command Guide") { app.showGuide() }
    }
}

extension FinderSelectionMenu {
    struct Block { let header: String; let nodes: [MenuNode] }

    /// The commands under `header`, then each submenu as its own headed block.
    static func blocks(header: String, nodes: [MenuNode]) -> [Block] {
        var plain: [MenuNode] = []
        var submenus: [Block] = []
        func walk(_ node: MenuNode) {
            switch node {
            case .entry: plain.append(node)
            case .separator: break
            case let .group(_, _, children): children.forEach(walk)
            case let .submenu(title, _, children): submenus += blocks(header: title, nodes: children)
            }
        }
        nodes.forEach(walk)
        return (plain.isEmpty ? [] : [Block(header: header, nodes: plain)]) + submenus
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
