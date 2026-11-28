// Headless regression fixture. Compile with Extension/MenuBuilder.swift and link
// RightClickEntriesCore using the same SDK and deployment target as the extension.
import AppKit
import RightClickEntriesCore

@main
struct MenuClickBindings {
    @MainActor
    static func main() {
        let a = MenuNode.entry(MenuEntry("Command A", action: .copyPath(.posix)))
        let b = MenuNode.entry(MenuEntry("Command B", action: .copyPath(.name)))
        let undoA = UndoAnnouncement.State(id: UUID(), title: "Undo A")
        let undoB = UndoAnnouncement.State(id: UUID(), title: "Undo B")
        let selector = NSSelectorFromString("runCommand:")

        func menu(_ nodes: [MenuNode], kind: MenuKind = .items) -> NSMenu {
            MenuBuilder.menu(for: kind, selection: [], config: MenuConfig(nodes: nodes), action: selector)
        }

        let first = menu([a, b])
        MenuBuilder.addUndo(undoA, to: first, kind: .items, action: selector)
        // Model Finder's copied sender using the fields it preserves.
        let displayed = first.items[0]
        let sender = NSMenuItem(title: displayed.title, action: displayed.action, keyEquivalent: "")
        sender.tag = displayed.tag
        let original = sender.tag
        let originalUndo = first.items.last!.tag
        precondition(MenuBuilder.resolve(tag: original, currentUndo: nil)?.action == .copyPath(.posix))
        precondition(MenuBuilder.resolve(tag: originalUndo, currentUndo: undoA)?.action == .undo(id: undoA.id))

        let reordered = menu([b, a])
        let toolbar = menu([a], kind: .toolbar)
        let removed = menu([b])
        MenuBuilder.addUndo(undoB, to: removed, kind: .items, action: selector)
        let newUndo = removed.items.last!.tag
        precondition(original != reordered.items[1].tag)
        precondition(MenuBuilder.resolve(tag: original, currentUndo: nil)?.kind == .items)
        precondition(MenuBuilder.resolve(tag: original, currentUndo: nil)?.action == .copyPath(.posix))
        precondition(MenuBuilder.resolve(tag: reordered.items[0].tag, currentUndo: nil)?.action == .copyPath(.name))
        precondition(MenuBuilder.resolve(tag: toolbar.items[0].tag, currentUndo: nil)?.kind == .toolbar)
        precondition(MenuBuilder.resolve(tag: removed.items[0].tag, currentUndo: nil)?.action == .copyPath(.name))
        precondition(MenuBuilder.resolve(tag: originalUndo, currentUndo: undoB) == nil)
        precondition(MenuBuilder.resolve(tag: newUndo, currentUndo: undoB)?.action == .undo(id: undoB.id))
        precondition(MenuBuilder.resolve(tag: newUndo, currentUndo: nil) == nil)
        for invalid in [-1, 0, 9999, Int.max] {
            precondition(MenuBuilder.resolve(tag: invalid, currentUndo: undoB) == nil)
        }

        for _ in 0..<4096 {
            _ = menu([b])
        }
        precondition(MenuBuilder.resolve(tag: original, currentUndo: nil) == nil)
        precondition(MenuBuilder.resolve(tag: originalUndo, currentUndo: undoA) == nil)
        let latest = menu([b]).items[0].tag
        precondition(latest != original)
        precondition(MenuBuilder.resolve(tag: latest, currentUndo: nil)?.action == .copyPath(.name))
        print("Menu click bindings passed")
    }
}
