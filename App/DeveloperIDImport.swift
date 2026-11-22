import AppKit
import RightClickEntriesCore

/// The App Store edition keeps its settings in its sandbox container and App Group, apart from
/// the Developer ID download's. Once the user has allowed the home folder, it copies the
/// download's menu, templates and settings across, once, if there are any.
enum DeveloperIDImport {
    static let doneKey = "importedDeveloperIDSettings"

    /// Whether the Developer ID download left settings to bring over.
    @MainActor static func isAvailable(_ access: FileAccess) -> Bool {
        guard Edition.isAppStore, !UserDefaults.standard.bool(forKey: doneKey), access.homeGranted else { return false }
        return FileManager.default.fileExists(atPath: oldFolder.appending(path: "MenuLayout.json").path(percentEncoded: false))
            || FileManager.default.fileExists(atPath: oldPreferences.path(percentEncoded: false))
    }

    /// Copies everything across. Runs before AppModel reads its settings.
    @MainActor static func run(_ access: FileAccess) {
        guard isAvailable(access) else { return }
        let fileManager = FileManager.default
        let newFolder = MenuConfigStore.directory
        try? fileManager.createDirectory(at: newFolder, withIntermediateDirectories: true)
        // The menu layout and templates replace the standard ones the first launch wrote. The
        // compiled config is rewritten from them, and the undo journal isn't kept.
        for name in ["MenuLayout.json", "Templates"] {
            let source = oldFolder.appending(path: name)
            guard fileManager.fileExists(atPath: source.path(percentEncoded: false)) else { continue }
            let destination = newFolder.appending(path: name)
            try? fileManager.removeItem(at: destination)
            try? fileManager.copyItem(at: source, to: destination)
        }
        if let old = NSDictionary(contentsOf: oldPreferences) as? [String: Any] {
            let defaults = UserDefaults.standard
            let skipped: Set<String> = [doneKey, "grantedFolders", "launchedBefore", Permissions.welcomeDoneKey]
            for (key, value) in old where !skipped.contains(key) && !key.hasPrefix("migrated") {
                defaults.set(value, forKey: key)
            }
        }
        UserDefaults.standard.set(true, forKey: doneKey)
    }

    /// After the user allows the home folder: offers to bring the settings over, which needs a
    /// relaunch because the windows have already read the current ones.
    @MainActor static func offer(_ access: FileAccess) {
        guard isAvailable(access) else { return }
        let alert = NSAlert()
        alert.messageText = "Bring over your settings from the GitHub version?"
        alert.informativeText = "RightClickEntries found the Finder menu, templates and settings of the version from GitHub. Bringing them over replaces the ones here and reopens RightClickEntries. Scripts stay where they are: add them to the Scripts folder again."
        alert.addButton(withTitle: "Bring Over and Reopen")
        alert.addButton(withTitle: "Keep These")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(true, forKey: doneKey)
            return
        }
        run(access)
        relaunch()
    }

    @MainActor static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private static var oldFolder: URL { MenuConfigStore.developerIDDirectory }

    private static var oldPreferences: URL {
        MenuConfigStore.realHomeDirectory.appending(path: "Library/Preferences/\(Edition.hostBundleID).plist")
    }
}
