import AppKit
import RightClickEntriesCore

/// The App Store edition keeps its settings in its sandbox container and App Group, apart from
/// the Developer ID download's. Once the user has allowed the home folder, it copies the
/// download's menu, templates and settings across, once, if there are any.
@MainActor
enum DeveloperIDImport {
    nonisolated static let doneKey = "importedDeveloperIDSettings"
    private(set) static var acceptedCopy: Task<Void, Never>?

    static func needsRestoredAccess(_ access: FileAccess) -> Bool {
        access.hasSavedGrants && !UserDefaults.standard.bool(forKey: doneKey)
    }

    /// Whether the Developer ID download left settings to bring over.
    private nonisolated static var isAvailable: Bool {
        guard Edition.isAppStore, !UserDefaults.standard.bool(forKey: doneKey) else { return false }
        return FileManager.default.fileExists(atPath: oldFolder.appending(path: "MenuLayout.json").path(percentEncoded: false))
            || FileManager.default.fileExists(atPath: oldPreferences.path(percentEncoded: false))
    }

    /// Copies everything across. Runs before AppModel reads its settings.
    static func run(_ access: FileAccess) async {
        guard await access.homeGranted else { return }
        await Task.detached(priority: .userInitiated) {
            if isAvailable { importSettings() }
        }.value
    }

    private nonisolated static func importSettings() {
        // The menu layout and templates replace the standard ones the first launch wrote. The
        // compiled config is rewritten from them, and the undo journal isn't kept.
        importCatalogs()
        if let old = NSDictionary(contentsOf: oldPreferences) as? [String: Any] {
            let defaults = UserDefaults.standard
            let skipped: Set<String> = [doneKey, "grantedFolders", "launchedBefore", Permissions.welcomeDoneKey]
            for (key, value) in old where !skipped.contains(key) && !key.hasPrefix("migrated") {
                defaults.set(value, forKey: key)
            }
        }
        UserDefaults.standard.set(true, forKey: doneKey)
    }

    private nonisolated static func importCatalogs() {
        let fileManager = FileManager.default
        let newFolder = MenuConfigStore.directory
        let staging = newFolder.appending(path: ".import-\(UUID())", directoryHint: .isDirectory)
        guard (try? fileManager.createDirectory(at: staging, withIntermediateDirectories: true)) != nil else { return }
        defer { try? fileManager.removeItem(at: staging) }

        // Keep the current menu and templates available until the replacements have been copied.
        let copied = ["MenuLayout.json", "Templates"].filter { name in
            let source = oldFolder.appending(path: name)
            return (try? fileManager.copyItem(at: source, to: staging.appending(path: name))) != nil
        }
        for name in copied {
            let staged = staging.appending(path: name)
            let destination = newFolder.appending(path: name)
            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                _ = try? fileManager.replaceItemAt(destination, withItemAt: staged, options: .usingNewMetadataOnly)
            } else {
                try? fileManager.moveItem(at: staged, to: destination)
            }
        }
    }

    /// After the user allows the home folder: offers to bring the settings over, which needs a
    /// relaunch because the windows have already read the current ones.
    static func offer() async {
        let available = await Task.detached(priority: .userInitiated) { isAvailable }.value
        guard available else { return }
        let alert = NSAlert()
        alert.messageText = "Bring over your settings from your other copy of RightClickEntries?"
        alert.informativeText = "RightClickEntries found the Finder menu, templates and settings of a copy you used before. Bringing them over replaces the ones here and reopens RightClickEntries. Scripts stay where they are: add them to the Scripts folder again."
        alert.addButton(withTitle: "Bring Over and Reopen")
        alert.addButton(withTitle: "Keep These")
        let response: NSApplication.ModalResponse
        if let windows = AppModel.current?.windows {
            response = await windows.runModal(alert)
        } else {
            NSApp.activate()
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else {
            UserDefaults.standard.set(true, forKey: doneKey)
            return
        }
        let copy = Task.detached(priority: .userInitiated) { importSettings() }
        acceptedCopy = copy
        await copy.value
        acceptedCopy = nil
        relaunch()
    }

    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private nonisolated static var oldFolder: URL { MenuConfigStore.developerIDDirectory }

    private nonisolated static var oldPreferences: URL {
        MenuConfigStore.realHomeDirectory.appending(path: "Library/Preferences/\(Edition.hostBundleID).plist")
    }
}
