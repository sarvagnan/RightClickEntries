import SwiftUI

/// Help ▸ Keyboard Shortcuts: every shortcut in RightClickEntries, by where it works.
struct ShortcutsReference: View {
    private struct Group: Identifiable {
        let title: String
        let rows: [(String, String)]
        var id: String { title }
    }

    private static let groups: [Group] = [
        Group(title: "Anywhere in RightClickEntries", rows: [
            ("Settings", "⌘,"), ("New Rule", "⌘N"), ("Add Template Files", "⌥⌘N"),
            ("Undo or Redo the latest change", "⌘Z  ⇧⌘Z"), ("Undo or Redo a file operation", "⌥⌘Z  ⌥⇧⌘Z"),
            ("Find Command in the Guide", "⌘F"), ("Show the sections", "⌘1 … ⌘6"), ("Show or Hide Sidebar", "⌃⌘S"),
            ("Show or Hide Menu Preview", "⌥⌘P"), ("Make Text Bigger, Smaller, Actual Size", "⌘+  ⌘−  ⌘0"),
            ("Check Setup Again", "⌘R"), ("Close Window", "⌘W"),
        ]),
        Group(title: "Scripts and Templates", rows: [
            ("Open in the editor", "⌘O"), ("Show in Finder", "⇧⌘R"), ("Move the selection", "Arrow keys"),
            ("Jump to a name", "Type its first letters"), ("Rename a template", "Return"), ("Move to Trash", "Delete"),
            ("Copy the path", "⌘C"),
        ]),
        Group(title: "Finder Menu", rows: [
            ("Add Command", "⇧⌘K"), ("Move Item Up or Down", "⌥⌘↑  ⌥⌘↓"), ("Duplicate Rule", "⌘D"),
            ("Select an item", "Arrow keys, or type its first letters"), ("Remove the item", "Delete"),
            ("Edit a submenu", "Return"),
        ]),
        Group(title: "Command windows", rows: [
            ("Apply or Rename", "Return or ⌘↩"), ("Cancel or close", "Esc, ⌘W"),
            ("Show Sizes: enclosing folder, open folder", "⌘↑  ⌘↓ or Return"), ("Show Sizes: Scan Again, Compare: Compare Again", "⌘R"),
            ("Show Sizes: Show in Finder, Copy Path, Move to Trash", "⇧⌘R  ⌥⌘C  ⌘⌫ or Delete"), ("Checksums: Stop, Script output: Stop", "⌘."),
            ("Access Control: Add Entry, Move Entry", "⇧⌘N  ⌥⌘↑  ⌥⌘↓"), ("Script output: Copy Output", "⇧⌘C"),
        ]),
        Group(title: "In any app", rows: [
            ("Your own shortcuts for RightClickEntries commands", "Settings ▸ Shortcuts"),
        ]),
    ]

    var body: some View {
        Form {
            ForEach(Self.groups) { group in
                Section {
                    ForEach(group.rows, id: \.0) { row in
                        LabeledContent(row.0) {
                            Text(row.1).font(.body.monospaced()).foregroundStyle(Color.secondaryText)
                        }
                    }
                } header: {
                    Text(group.title).accessibilityAddTraits(.isHeader)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 480)
    }
}
