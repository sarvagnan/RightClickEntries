import AppKit
import RightClickEntriesCore

/// The App Store edition's sandbox lets the app touch only folders the user has chosen in an
/// open panel. Each choice is kept as a security-scoped bookmark and reopened at launch, so
/// granting the home folder once covers nearly everything. The Developer ID build isn't
/// sandboxed and never asks.
@MainActor @Observable
final class FileAccess {
    private static let key = "grantedFolders"

    /// Folders the app can reach, each opened for this session.
    private(set) var granted: [URL] = []

    init() {
        if Edition.isAppStore { restore() }
    }

    var home: URL { MenuConfigStore.realHomeDirectory }

    var homeGranted: Bool { !Edition.isAppStore || covers(home) }

    func covers(_ url: URL) -> Bool {
        let path = Self.path(url)
        return granted.contains { folder in
            let base = Self.path(folder)
            return path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
        }
    }

    /// Before a command touches `urls`, asks for any folder not yet granted. False if the
    /// user cancelled, in which case the command shouldn't run.
    func ensure(_ urls: [URL], for purpose: String) -> Bool {
        guard Edition.isAppStore else { return true }
        for url in urls where !covers(url) {
            let suggestion = Self.path(url).hasPrefix(Self.path(home) + "/") ? home : Self.suggestion(for: url)
            let message = "To \(purpose), RightClickEntries needs access to “\(suggestion.lastPathComponent.isEmpty ? "/" : suggestion.lastPathComponent)”. Click Allow Access, or choose a folder that contains it. You’re only asked once."
            guard request(suggestion, message: message) else { return false }
            if !covers(url) { return false }
        }
        return true
    }

    /// Shows an open panel at `folder`; keeps whatever the user picks. False if cancelled.
    @discardableResult
    func request(_ folder: URL, message: String) -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = folder
        panel.message = message
        panel.prompt = "Allow Access"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        add(url)
        return true
    }

    /// Asks for the home folder, from Setup.
    func requestHome() {
        guard request(home, message: "RightClickEntries works on the files you right-click. Click Allow Access to let it reach your home folder; other disks are asked for the first time you use them.") else { return }
        DeveloperIDImport.offer(self)
    }

    /// Keeps a folder the user chose, such as a Copy To destination picked in an open panel.
    func add(_ url: URL) {
        guard Edition.isAppStore, !covers(url),
              let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return }
        _ = url.startAccessingSecurityScopedResource()
        granted.append(url)
        var saved = UserDefaults.standard.array(forKey: Self.key) as? [Data] ?? []
        saved.append(data)
        UserDefaults.standard.set(saved, forKey: Self.key)
    }

    func revokeAll() {
        for url in granted { url.stopAccessingSecurityScopedResource() }
        granted = []
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    private func restore() {
        var kept: [Data] = []
        for data in UserDefaults.standard.array(forKey: Self.key) as? [Data] ?? [] {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                                     bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            granted.append(url)
            let fresh = stale ? try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            kept.append(fresh ?? data)
        }
        UserDefaults.standard.set(kept, forKey: Self.key)
    }

    /// Outside the home folder: the volume for another disk, else the item's folder.
    private static func suggestion(for url: URL) -> URL {
        if let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume, path(volume) != "/" {
            return volume
        }
        return url.hasDirectoryPath ? url : url.deletingLastPathComponent()
    }

    private static func path(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
