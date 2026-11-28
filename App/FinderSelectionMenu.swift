import AppKit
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
        let terminal = app.publisher.currentContext().terminal
        let nodesByBuiltIn = app.publisher.finderSelectionNodes()
        let shortcuts: [MenuAction: KeyboardShortcut] = Dictionary(uniqueKeysWithValues: app.hotKeys.combos.compactMap { command, combo in
            guard let action = command.action(terminal: terminal), let shortcut = combo.keyboardShortcut else { return nil }
            return (action, shortcut)
        })
        // Groups as in the Command Guide, set apart by separators. No section headings: macOS
        // draws menu headings too faint to read (about 2:1).
        ForEach(Array(BuiltIn.Group.allCases.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            let nodes = BuiltIn.allCases.filter { $0.group == group }.flatMap { nodesByBuiltIn[$0] ?? [] }
            if flat {
                ForEach(Array(Self.flatten(nodes).enumerated()), id: \.offset) { _, item in
                    FinderSelectionItem(node: .entry(item.entry), app: app, shortcuts: shortcuts, title: item.title)
                }
            } else {
                ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                    FinderSelectionItem(node: node, app: app, shortcuts: shortcuts)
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
    let shortcuts: [MenuAction: KeyboardShortcut]
    /// The entry's title as shown, when it differs from its own (a flattened submenu's).
    var title: String? = nil

    var body: some View {
        switch node {
        case let .entry(entry):
            Button { app.runOnFinderSelection(entry.action, title: entry.title) } label: {
                if let symbol = entry.symbolName { Label(title ?? entry.title, systemImage: symbol) } else { Text(title ?? entry.title) }
            }
            // The global shortcut set for this command in Settings, shown where the command is.
            .keyboardShortcut(shortcuts[entry.action])
        case let .submenu(title, symbol, children):
            Menu {
                ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                    AnyView(FinderSelectionItem(node: child, app: app, shortcuts: shortcuts))
                }
            } label: {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
        case .separator:
            Divider()
        case let .group(_, _, children):
            ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                AnyView(FinderSelectionItem(node: child, app: app, shortcuts: shortcuts))
            }
        }
    }
}

extension AppModel {
    /// Runs a command on Finder's selection (or, with nothing selected, its front window's
    /// folder), as the global keyboard shortcuts do.
    func runOnFinderSelection(_ resolveAction: @autoclosure @escaping @Sendable () -> MenuAction?, title: String) {
        FinderSelection.queue.async {
            guard let action = resolveAction() else { return }
            let result = Result { try FinderSelection.query() }
            DispatchQueue.main.async {
                switch result {
                case let .success(selection):
                    self.router.perform(CommandEnvelope(action: action,
                                                        menuKind: selection.paths.isEmpty ? .container : .items,
                                                        selection: selection.paths, folder: selection.folder))
                case let .failure(error):
                    Notifier.post("\(title): \(error.localizedDescription)")
                }
            }
        }
    }
}

/// Finder queries can wait for an Automation decision. NSAppleScript must run on a
/// process's main thread, so run it in a headless invocation of the same signed app.
struct FinderSelection: Codable, Sendable {
    static let workerArgument = "--finder-selection-worker"
    // Keep queries in the order requested and avoid overlapping Automation requests.
    fileprivate static let queue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.finder-selection", qos: .userInitiated)

    let paths: [String]
    let folder: String

    private enum Reply: Codable {
        case selection(FinderSelection)
        case failure(String)
    }

    private struct QueryError: LocalizedError {
        var message = "Finder didn’t answer."

        var errorDescription: String? {
            "Couldn’t get Finder’s selection: \(message) Allow RightClickEntries under System Settings ▸ Privacy & Security ▸ Automation."
        }
    }

    fileprivate static func query() throws -> FinderSelection {
        guard let executable = Bundle.main.executableURL else { throw QueryError() }
        let worker = Process()
        let output = Pipe()
        worker.executableURL = executable
        worker.arguments = [workerArgument]
        worker.standardOutput = output
        let reply: Reply
        do {
            try worker.run()
            // Drain the pipe before waiting for exit, including for large selections.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            worker.waitUntilExit()
            guard worker.terminationStatus == EXIT_SUCCESS else { throw QueryError() }
            reply = try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw QueryError()
        }
        switch reply {
        case let .selection(selection): return selection
        case let .failure(message): throw QueryError(message: message)
        }
    }

    @MainActor static func writeWorkerReply() -> Int32 {
        guard !Edition.isAppStore else { return EXIT_FAILURE }
        do {
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(scriptReply()))
            return EXIT_SUCCESS
        } catch {
            return EXIT_FAILURE
        }
    }

    @MainActor private static func scriptReply() -> Reply {
        let source = """
        tell application "Finder"
            set selectedPaths to {}
            repeat with anItem in (selection as alias list)
                set end of selectedPaths to POSIX path of anItem
            end repeat
            return {selectedPaths, POSIX path of (insertion location as alias)}
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error),
              let selectedPaths = result.atIndex(1),
              let folder = result.atIndex(2)?.stringValue else {
            return .failure(error?[NSAppleScript.errorMessage] as? String ?? "Finder didn’t answer.")
        }
        let paths = (0..<selectedPaths.numberOfItems).compactMap { selectedPaths.atIndex($0 + 1)?.stringValue }
        guard paths.count == selectedPaths.numberOfItems else { return .failure("Finder didn’t answer.") }
        return .selection(FinderSelection(paths: paths, folder: folder))
    }
}
