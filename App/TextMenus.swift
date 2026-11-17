import AppKit

/// The standard Spelling and Grammar, Substitutions, Transformations and Speech submenus, as
/// plain AppKit items with the system's actions. AppKit then enables them only when a text
/// field is being edited and shows each setting's checkmark, as in any Mac app.
@MainActor
enum TextMenus {
    private static let tag = 0x4654_5458  // "FTTX"

    /// Adds the submenus to the Edit menu if they aren't there (SwiftUI can rebuild it).
    static func install() {
        // SwiftUI names the menu bar item "Edit" but may leave its menu untitled.
        guard let edit = NSApp.mainMenu?.items.first(where: { $0.title == "Edit" || $0.submenu?.title == "Edit" })?.submenu,
              edit.item(withTag: tag) == nil else { return }
        let separator = NSMenuItem.separator()
        separator.tag = tag
        edit.addItem(separator)
        edit.addItem(submenu("Spelling and Grammar", [
            item("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":"),
            item("Check Document Now", #selector(NSText.checkSpelling(_:)), ";"),
            .separator(),
            item("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:))),
            item("Check Grammar With Spelling", #selector(NSTextView.toggleGrammarChecking(_:))),
            item("Correct Spelling Automatically", #selector(NSTextView.toggleAutomaticSpellingCorrection(_:))),
        ]))
        edit.addItem(submenu("Substitutions", [
            item("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:))),
            .separator(),
            item("Smart Copy/Paste", #selector(NSTextView.toggleSmartInsertDelete(_:))),
            item("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:))),
            item("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:))),
            item("Smart Links", #selector(NSTextView.toggleAutomaticLinkDetection(_:))),
            item("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:))),
        ]))
        edit.addItem(submenu("Transformations", [
            item("Make Uppercase", #selector(NSTextView.uppercaseWord(_:))),
            item("Make Lowercase", #selector(NSTextView.lowercaseWord(_:))),
            item("Capitalize", #selector(NSTextView.capitalizeWord(_:))),
        ]))
        edit.addItem(submenu("Speech", [
            item("Start Speaking", #selector(NSTextView.startSpeaking(_:))),
            item("Stop Speaking", #selector(NSTextView.stopSpeaking(_:))),
        ]))
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        // No target: the action goes to the first responder, normally the field being edited.
        NSMenuItem(title: title, action: action, keyEquivalent: key)
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        item.tag = tag + 1
        return item
    }
}
