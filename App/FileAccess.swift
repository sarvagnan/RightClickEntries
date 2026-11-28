import AppKit
import RightClickEntriesCore

/// The App Store edition's sandbox lets the app touch only folders the user has chosen in an
/// open panel. Each choice is kept as a security-scoped bookmark and reopened at launch, so
/// granting the home folder once covers nearly everything. The Developer ID build isn't
/// sandboxed and never asks.
@MainActor
final class FileAccess {
    private let bookmarks = Bookmarks()
    private let restoration: Task<Void, Never>?
    private var pendingRequest: Task<Bool, Never>?
    private var activePanel: NSOpenPanel?
    private var generation = 0

    init() {
        let saved = Edition.isAppStore ? UserDefaults.standard.array(forKey: Bookmarks.key) as? [Data] ?? [] : []
        restoration = saved.isEmpty ? nil : Task { [bookmarks] in await bookmarks.restore(saved) }
    }

    var hasSavedGrants: Bool { restoration != nil }
    var home: URL { MenuConfigStore.realHomeDirectory }

    var homeGranted: Bool {
        get async {
            guard Edition.isAppStore else { return true }
            await restoration?.value
            return await bookmarks.covers(home)
        }
    }

    /// Before a command touches `urls`, asks for any folder not yet granted. False if the
    /// user cancelled, in which case the command shouldn't run.
    func ensure(_ urls: [URL], for purpose: String) async -> Bool {
        guard Edition.isAppStore else { return true }
        let generation = generation
        let allowed = await enqueue {
            var remaining = urls[...]
            while self.generation == generation {
                guard let missing = await self.bookmarks.firstUncovered(in: remaining, home: self.home) else {
                    return true
                }
                let folder = missing.suggestion.lastPathComponent
                let message = "To \(purpose), RightClickEntries needs access to “\(folder.isEmpty ? "/" : folder)”. Click Allow Access, or choose a folder that contains it. You’re only asked once."
                guard await self.request(missing.suggestion, message: message, generation: generation),
                      await self.bookmarks.covers(urls[missing.index]) else { return false }
                remaining = urls[urls.index(after: missing.index)...]
            }
            return false
        }
        return allowed && self.generation == generation
    }

    /// Asks for the home folder, from Setup.
    func requestHome() async {
        guard Edition.isAppStore else { return }
        let generation = generation
        _ = await enqueue {
            let home = self.home
            guard !(await self.bookmarks.covers(home)),
                  await self.request(home, message: "RightClickEntries works on the files you right-click. Click Allow Access to let it reach your home folder; other disks are asked for the first time you use them.", generation: generation),
                  await self.bookmarks.covers(home), self.generation == generation
            else { return false }
            await DeveloperIDImport.offer()
            return true
        }
    }

    /// Keeps a folder the user chose, such as a Copy To destination picked in an open panel.
    func add(_ url: URL) async {
        guard Edition.isAppStore else { return }
        let generation = generation
        _ = await enqueue {
            guard self.generation == generation else { return false }
            await self.bookmarks.add(url)
            return true
        }
    }

    func revokeAll() async {
        generation += 1
        activePanel?.cancel(nil)
        _ = await enqueue {
            await self.bookmarks.revokeAll()
            return true
        }
    }

    /// Serializes decisions so overlapping commands see the preceding grant before asking.
    private func enqueue(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = pendingRequest
        let request = Task {
            _ = await previous?.value
            await restoration?.value
            return await operation()
        }
        pendingRequest = request
        return await request.value
    }

    /// Shows an open panel at `folder`; keeps whatever the user picks.
    private func request(_ folder: URL, message: String, generation: Int) async -> Bool {
        guard self.generation == generation else { return false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = folder
        panel.message = message
        panel.prompt = "Allow Access"
        activePanel = panel
        NSApp.activate()
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
            panel.orderFrontRegardless()
        }
        activePanel = nil
        guard self.generation == generation, response == .OK, let url = panel.url else { return false }
        await bookmarks.add(url)
        return self.generation == generation
    }
}

/// Owns the open security scopes and performs filesystem lookups away from the main actor.
private actor Bookmarks {
    static let key = "grantedFolders"

    private struct Grant {
        let url: URL
        let startedScope: Bool
    }

    private var grants: [Grant] = []

    func restore(_ saved: [Data]) {
        var kept: [Data] = []
        for data in saved {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                                     bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            grants.append(Grant(url: url, startedScope: true))
            let fresh = stale ? try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            kept.append(fresh ?? data)
        }
        UserDefaults.standard.set(kept, forKey: Self.key)
    }

    func add(_ url: URL) {
        guard !covers(url),
              let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return }
        // The panel itself grants access to its selection. Balance explicit scopes that start.
        grants.append(Grant(url: url, startedScope: url.startAccessingSecurityScopedResource()))
        var saved = UserDefaults.standard.array(forKey: Self.key) as? [Data] ?? []
        saved.append(data)
        UserDefaults.standard.set(saved, forKey: Self.key)
    }

    func revokeAll() {
        for grant in grants where grant.startedScope { grant.url.stopAccessingSecurityScopedResource() }
        grants.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    func covers(_ url: URL) -> Bool {
        var paths: [URL: String] = [:]
        return covers(Self.path(url), using: &paths)
    }

    func firstUncovered(in urls: ArraySlice<URL>, home: URL) -> (index: Int, suggestion: URL)? {
        var paths: [URL: String] = [:]
        for index in urls.indices {
            let url = urls[index]
            let path = Self.path(url)
            if !covers(path, using: &paths) {
                let suggestion = path.hasPrefix(Self.path(home) + "/") ? home : Self.suggestion(for: url)
                return (index, suggestion)
            }
        }
        return nil
    }

    private func covers(_ path: String, using paths: inout [URL: String]) -> Bool {
        grants.contains { grant in
            let base: String
            if let canonical = paths[grant.url] {
                base = canonical
            } else {
                base = Self.path(grant.url)
                paths[grant.url] = base
            }
            return path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
        }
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
