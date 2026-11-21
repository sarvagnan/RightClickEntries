import Foundation
import RightClickToolsCore

/// The app used to be Finder Tools, with the bundle ID `local.findertools.FinderTools` and its
/// files in `~/Library/Application Support/FinderTools`. The first launch as RightClickTools
/// brings both across, so settings, shortcuts, the menu layout, templates and scripts carry over.
enum LegacyMigration {
    static let oldDomain = "local.findertools.FinderTools"
    static let doneKey = "migratedFromFinderTools"

    /// Runs before anything reads the defaults or the support folder.
    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        if let old = defaults.persistentDomain(forName: oldDomain) {
            for (key, value) in old {
                // Window frames were saved as "NSWindow Frame FinderTools <kind>".
                let key = key.replacingOccurrences(of: "FinderTools", with: "RightClickTools")
                if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
            }
        }
        let fileManager = FileManager.default
        let oldFolder = MenuConfigStore.realHomeDirectory
            .appending(path: "Library/Application Support/FinderTools", directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: oldFolder.path),
           !fileManager.fileExists(atPath: MenuConfigStore.directory.path) {
            try? fileManager.moveItem(at: oldFolder, to: MenuConfigStore.directory)
        }
        defaults.set(true, forKey: doneKey)
    }
}
