import AppKit
import FinderToolsCore

/// Turns the command list into an NSMenu. Phase 0 shows every command in every menu;
/// Phase 1 replaces this with the shared MenuConfig.
enum MenuBuilder {
    /// Tags carry the menu kind as well as the command, because the action can't ask
    /// Finder which menu it came from.
    private static let kindStride = 1_000

    static func menu(for kind: MenuKind, action: Selector) -> NSMenu {
        let menu = NSMenu(title: "")
        for command in CommandID.allCases {
            let item = NSMenuItem(title: command.title, action: action, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: command.symbolName, accessibilityDescription: nil)
            item.tag = kind.rawValue * kindStride + command.index
            menu.addItem(item)
        }
        return menu
    }

    static func decode(tag: Int) -> (CommandID, MenuKind)? {
        guard let kind = MenuKind(rawValue: tag / kindStride),
              let command = CommandID(index: tag % kindStride) else { return nil }
        return (command, kind)
    }
}
