import AppKit
import Darwin
import RightClickEntriesCore
import os

/// The App Store edition's sandbox lets the app touch only folders the user has chosen in an
/// open panel. Each choice is kept as a security-scoped bookmark and reopened at launch, so
/// granting the home folder once covers nearly everything. The Developer ID build isn't
/// sandboxed and never asks.
@MainActor
final class FileAccess {
    private let fastState = OSAllocatedUnfairLock(initialState: Bookmarks.FastState())
    private let bookmarks: Bookmarks
    private let restoration: Task<Void, Never>?
    private var pendingRequest: Task<Bool, Never>?
    private var pendingCount = 0
    private var activePanel: NSOpenPanel?
    private var generation = 0
    private var mountObserver: NSObjectProtocol?

    init() {
        let fastState = self.fastState
        bookmarks = Bookmarks(fastState: fastState)
        let saved = Edition.isAppStore ? UserDefaults.standard.array(forKey: Bookmarks.key) as? [Data] ?? [] : []
        if saved.isEmpty {
            fastState.withLock { $0.restored = true }
            restoration = nil
        } else {
            restoration = Task { [bookmarks] in await bookmarks.restore(saved) }
        }
        if Edition.isAppStore {
            let bookmarks = self.bookmarks
            mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didMountNotification, object: nil, queue: nil
            ) { _ in
                Task { await bookmarks.retryDeferred() }
            }
        }
    }

    var hasSavedGrants: Bool { restoration != nil }
    var home: URL { MenuConfigStore.realHomeDirectory }

    var homeGranted: Bool {
        get async {
            guard Edition.isAppStore else { return true }
            if pendingCount == 0 {
                let snapshot = fastState.withLock { $0 }
                if snapshot.restored {
                    let homePath = Bookmarks.canonicalHomePath
                    return snapshot.grants.contains { homePath == $0.basePath || homePath.hasPrefix($0.prefix) }
                }
            }
            await restoration?.value
            return await bookmarks.covers(home)
        }
    }

    /// Before a command touches `urls`, asks for any folder not yet granted. False if the
    /// user cancelled, in which case the command shouldn't run.
    func ensure(_ urls: [URL], for purpose: String) async -> Bool {
        guard Edition.isAppStore else { return true }
        let generation = generation
        // Fast path: once restoration finished and no panel/queue is active, run path/symlink
        // checks off the main actor on `bookmarks` and recheck `generation` before accepting.
        if pendingCount == 0, activePanel == nil {
            let snapshot = fastState.withLock { $0 }
            if snapshot.restored, !snapshot.grants.isEmpty,
               await bookmarks.allCovered(urls) {
                return self.generation == generation
            }
        }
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
            guard !(await self.bookmarks.coversOrRetryDeferred(home)),
                  await self.request(home, message: "RightClickEntries works on the files you right-click. Click Allow Access to let it reach your home folder; other disks are asked for the first time you use them.", generation: generation),
                  await self.bookmarks.covers(home), self.generation == generation
            else { return false }
            await DeveloperIDImport.offer()
            return true
        }
    }

    func revokeAll() async {
        generation += 1
        fastState.withLock { $0.grants.removeAll() }
        activePanel?.cancel(nil)
        _ = await enqueue {
            await self.bookmarks.revokeAll()
            return true
        }
    }

    /// Serializes decisions so overlapping commands see the preceding grant before asking.
    private func enqueue(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = pendingRequest
        pendingCount += 1
        let request = Task {
            _ = await previous?.value
            await restoration?.value
            let result = await operation()
            pendingCount -= 1
            if pendingCount == 0 { pendingRequest = nil }
            return result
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
    nonisolated static let canonicalHomePath = canonicalPath(MenuConfigStore.realHomeDirectory)
    private nonisolated static let canonicalHomePrefix = canonicalHomePath == "/" ? "/" : canonicalHomePath + "/"

    struct PrefixEntry: Sendable {
        let basePath: String
        let prefix: String
    }

    struct FastState: Sendable {
        var restored = false
        var grants: [PrefixEntry] = []
    }

    private struct Grant {
        let url: URL
        let basePath: String
        let prefix: String
        let startedScope: Bool
        let bookmarkData: Data

        init(url: URL, basePath: String, startedScope: Bool, bookmarkData: Data) {
            self.url = url
            self.basePath = basePath
            self.prefix = basePath == "/" ? "/" : basePath + "/"
            self.startedScope = startedScope
            self.bookmarkData = bookmarkData
        }
    }

    private enum RestoreOutcome: Sendable {
        case granted(url: URL, basePath: String, bookmarkData: Data, refreshed: Bool)
        case deferred(Data)
        case invalid
    }

    private let fastState: OSAllocatedUnfairLock<FastState>
    private var grants: [Grant] = []
    /// Bookmarks for temporarily unmounted volumes kept intact until they return.
    private var deferredBookmarks: [Data] = []
    private var revokeEpoch = 0

    init(fastState: OSAllocatedUnfairLock<FastState>) {
        self.fastState = fastState
    }

    func restore(_ saved: [Data]) async {
        guard !saved.isEmpty else {
            syncFastState(restored: true)
            return
        }
        // Resolve the first saved grant (kept as Home when present) immediately, then any
        // remaining volume bookmarks concurrently without auto-mounting offline volumes.
        var outcomes = [RestoreOutcome](repeating: .invalid, count: saved.count)
        outcomes[0] = Self.resolveBookmark(saved[0])
        if saved.count > 1 {
            await withTaskGroup(of: (Int, RestoreOutcome).self) { group in
                for index in 1..<saved.count {
                    let data = saved[index]
                    group.addTask { (index, Self.resolveBookmark(data)) }
                }
                for await (index, outcome) in group {
                    outcomes[index] = outcome
                }
            }
        }

        var changed = false
        for outcome in outcomes {
            switch outcome {
            case let .granted(url, basePath, data, refreshed):
                if refreshed { changed = true }
                if coversPath(basePath) {
                    url.stopAccessingSecurityScopedResource()
                    changed = true
                    continue
                }
                if pruneChildren(coveredBy: basePath) { changed = true }
                grants.append(Grant(url: url, basePath: basePath, startedScope: true, bookmarkData: data))
            case let .deferred(data):
                deferredBookmarks.append(data)
            case .invalid:
                changed = true
            }
        }

        let kept = persistedBookmarks()
        if changed || kept != saved {
            UserDefaults.standard.set(kept, forKey: Self.key)
        }
        syncFastState(restored: true)
    }

    func add(_ url: URL) {
        let basePath = Self.canonicalPath(url)
        guard !coversPath(basePath),
              let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return }
        _ = pruneChildren(coveredBy: basePath)
        // The panel itself grants access to its selection. Balance explicit scopes that start.
        let grant = Grant(url: url, basePath: basePath, startedScope: url.startAccessingSecurityScopedResource(), bookmarkData: data)
        if basePath == Self.canonicalHomePath || Self.canonicalHomePath.hasPrefix(grant.prefix) {
            grants.insert(grant, at: 0)
        } else {
            grants.append(grant)
        }
        UserDefaults.standard.set(persistedBookmarks(), forKey: Self.key)
        syncFastState(restored: true)
    }

    func revokeAll() {
        revokeEpoch += 1
        for grant in grants where grant.startedScope { grant.url.stopAccessingSecurityScopedResource() }
        grants.removeAll()
        deferredBookmarks.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.key)
        syncFastState(restored: true)
    }

    func covers(_ url: URL) -> Bool {
        var parentCache: [String: String] = [:]
        return coversPath(Self.resolvePath(url, parentCache: &parentCache))
    }

    func coversOrRetryDeferred(_ url: URL) async -> Bool {
        var parentCache: [String: String] = [:]
        let path = Self.resolvePath(url, parentCache: &parentCache)
        if coversPath(path) { return true }
        if !deferredBookmarks.isEmpty {
            await retryDeferred()
            return coversPath(path)
        }
        return false
    }

    func firstUncovered(in urls: ArraySlice<URL>, home: URL) async -> (index: Int, suggestion: URL)? {
        var parentCache: [String: String] = [:]
        var retriedDeferred = false
        let homePath: String
        let homePrefix: String
        if home == MenuConfigStore.realHomeDirectory {
            homePath = Self.canonicalHomePath
            homePrefix = Self.canonicalHomePrefix
        } else {
            homePath = Self.canonicalPath(home)
            homePrefix = homePath == "/" ? "/" : homePath + "/"
        }
        for index in urls.indices {
            let url = urls[index]
            let path = Self.resolvePath(url, parentCache: &parentCache)
            if !coversPath(path) {
                if !retriedDeferred, !deferredBookmarks.isEmpty {
                    retriedDeferred = true
                    await retryDeferred()
                    if coversPath(path) { continue }
                }
                let suggestion = (path == homePath || path.hasPrefix(homePrefix)) ? home : Self.suggestion(for: url)
                return (index, suggestion)
            }
        }
        return nil
    }

    func allCovered(_ urls: [URL]) -> Bool {
        var parentCache: [String: String] = [:]
        for url in urls {
            let path = Self.resolvePath(url, parentCache: &parentCache)
            if !coversPath(path) { return false }
        }
        return true
    }

    /// Re-attempts previously deferred bookmarks (e.g. external volumes that mounted later).
    func retryDeferred() async {
        guard !deferredBookmarks.isEmpty else { return }
        let epoch = revokeEpoch
        let candidates = deferredBookmarks
        var outcomes = [RestoreOutcome](repeating: .invalid, count: candidates.count)
        await withTaskGroup(of: (Int, RestoreOutcome).self) { group in
            for (index, data) in candidates.enumerated() {
                group.addTask { (index, Self.resolveBookmark(data)) }
            }
            for await (index, outcome) in group {
                outcomes[index] = outcome
            }
        }
        guard revokeEpoch == epoch else {
            for case let .granted(url, _, _, _) in outcomes { url.stopAccessingSecurityScopedResource() }
            return
        }
        var remaining: [Data] = []
        var changed = false
        for outcome in outcomes {
            switch outcome {
            case let .granted(url, basePath, data, refreshed):
                if refreshed { changed = true }
                if coversPath(basePath) {
                    url.stopAccessingSecurityScopedResource()
                    changed = true
                    continue
                }
                if pruneChildren(coveredBy: basePath) { changed = true }
                grants.append(Grant(url: url, basePath: basePath, startedScope: true, bookmarkData: data))
                changed = true
            case let .deferred(data):
                remaining.append(data)
            case .invalid:
                changed = true
            }
        }
        deferredBookmarks = remaining
        if changed {
            UserDefaults.standard.set(persistedBookmarks(), forKey: Self.key)
            syncFastState(restored: true)
        }
    }

    private func coversPath(_ path: String) -> Bool {
        grants.contains { path == $0.basePath || path.hasPrefix($0.prefix) }
    }

    /// Stops and removes any narrower child grants covered by `parentPath`.
    private func pruneChildren(coveredBy parentPath: String) -> Bool {
        let prefix = parentPath == "/" ? "/" : parentPath + "/"
        var pruned = false
        grants.removeAll { grant in
            let covered = grant.basePath == parentPath || grant.basePath.hasPrefix(prefix)
            if covered {
                if grant.startedScope { grant.url.stopAccessingSecurityScopedResource() }
                pruned = true
            }
            return covered
        }
        return pruned
    }

    private func persistedBookmarks() -> [Data] {
        grants.map(\.bookmarkData) + deferredBookmarks
    }

    private func syncFastState(restored: Bool) {
        let entries = grants.map { PrefixEntry(basePath: $0.basePath, prefix: $0.prefix) }
        fastState.withLock { state in
            state.restored = restored
            state.grants = entries
        }
    }

    private nonisolated static func resolveBookmark(_ data: Data) -> RestoreOutcome {
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else { return .invalid }
            let basePath = canonicalPath(url)
            let fresh = stale ? try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            return .granted(url: url, basePath: basePath, bookmarkData: fresh ?? data, refreshed: fresh != nil)
        } catch {
            return volumeIsUnmounted(data) ? .deferred(data) : .invalid
        }
    }

    /// Whether the bookmark was made on a volume other than the startup disk that isn't mounted
    /// now. Its folder can't be resolved then, as when it's been deleted, but it's kept for when
    /// the volume comes back.
    private nonisolated static func volumeIsUnmounted(_ data: Data) -> Bool {
        func trimmed(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        guard let values = URL.resourceValues(forKeys: [.volumeURLKey, .pathKey], fromBookmarkData: data) else { return false }
        let volume: String
        if let url = values.volume {
            volume = trimmed(url.path(percentEncoded: false))
        } else if let components = values.path.map({ $0.split(separator: "/", omittingEmptySubsequences: true) }),
                  components.count >= 2, components[0] == "Volumes" {
            volume = "/Volumes/\(components[1])"
        } else {
            return false
        }
        guard volume != "/" else { return false }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        return !mounted.contains { trimmed($0.path(percentEncoded: false)) == volume }
    }

    /// Outside the home folder: the volume for another disk, else the item's folder.
    private nonisolated static func suggestion(for url: URL) -> URL {
        if let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume, canonicalPath(volume) != "/" {
            return volume
        }
        return url.hasDirectoryPath ? url : url.deletingLastPathComponent()
    }

    /// Resolves `url` to its canonical path, caching resolved parent directories and calling
    /// `resolvingSymlinksInPath()` on the leaf only when `lstat()` shows it is a symlink.
    private nonisolated static func resolvePath(_ url: URL, parentCache: inout [String: String]) -> String {
        var raw = url.standardizedFileURL.path(percentEncoded: false)
        if raw.count > 1 && raw.hasSuffix("/") { raw.removeLast() }
        guard raw != "/", let slash = raw.lastIndex(of: "/") else { return raw }
        let parent = slash == raw.startIndex ? "/" : String(raw[..<slash])
        let leaf = raw[raw.index(after: slash)...]
        let resolvedParent: String
        if let cached = parentCache[parent] {
            resolvedParent = cached
        } else {
            let canonical = canonicalPath(URL(filePath: parent))
            parentCache[parent] = canonical
            resolvedParent = canonical
        }
        let candidate = resolvedParent == "/" ? "/\(leaf)" : "\(resolvedParent)/\(leaf)"
        var st = stat()
        if lstat(candidate, &st) == 0 {
            if (st.st_mode & S_IFMT) != S_IFLNK { return candidate }
            return canonicalPath(url)
        }
        if errno == ENOENT { return candidate }
        return canonicalPath(url)
    }

    private nonisolated static func canonicalPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
