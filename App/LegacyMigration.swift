import Foundation
import RightClickEntriesCore

/// The app was called Finder Tools, then RightClickTools and Clickwright, before
/// RightClickEntries, whose bundle ID was local.rightclickentries.RightClickEntries at first. The first launch as RightClickEntries brings across the newest earlier
/// name's settings (its defaults domain) and files (its Application Support folder), so
/// shortcuts, the menu layout, templates and scripts carry over.
enum LegacyMigration {
    /// Earlier names, newest first: the bundle ID and the Application Support folder. The
    /// first is this app before its bundle ID became com.sarvagnan.RightClickEntries; its folder
    /// is already the current one, so only its settings move.
    static let earlier: [(domain: String, name: String)] = [
        ("local.rightclickentries.RightClickEntries", "RightClickEntries"),
        ("local.clickwright.Clickwright", "Clickwright"),
        ("local.rightclicktools.RightClickTools", "RightClickTools"),
        ("local.findertools.FinderTools", "FinderTools"),
    ]
    static let doneKey = "migratedFromEarlierNames"

    /// Finishes before the app loads its migrated settings and catalog.
    static func run() async {
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        await Task.detached(priority: .userInitiated) { migrate() }.value
    }

    private static func migrate() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        let fileManager = FileManager.default
        for (domain, name) in earlier {
            if let old = defaults.persistentDomain(forName: domain) {
                // An earlier name's own "already migrated" marker isn't this app's.
                for (key, value) in old where !key.hasPrefix("migrated") {
                    // Window frames were saved as "NSWindow Frame <name> <kind>".
                    let key = key.replacingOccurrences(of: name, with: "RightClickEntries")
                    if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
                }
            }
            let oldFolder = MenuConfigStore.realHomeDirectory
                .appending(path: "Library/Application Support/\(name)", directoryHint: .isDirectory)
            if fileManager.fileExists(atPath: oldFolder.path),
               !fileManager.fileExists(atPath: MenuConfigStore.directory.path) {
                try? fileManager.moveItem(at: oldFolder, to: MenuConfigStore.directory)
            }
        }
        defaults.set(true, forKey: doneKey)
    }
}
