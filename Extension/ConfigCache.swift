import Dispatch
import Foundation
import RightClickEntriesCore
import Synchronization

/// Keeps menu requests on a memory-only snapshot while the worker follows host saves.
final class ConfigCache: @unchecked Sendable {
    static let shared = ConfigCache()
    private static let fallback: MenuConfig = {
        var config = MenuConfig.makeDefault()
        // Wait for a host-published config before opting into compressed `?z=` URLs.
        config.commandProtocolVersion = nil
        return config
    }()

    private struct FileVersion: Equatable {
        let info: stat

        func refersToSameFile(as other: Self) -> Bool {
            info.st_dev == other.info.st_dev && info.st_ino == other.info.st_ino
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.refersToSameFile(as: rhs) && lhs.info.st_size == rhs.info.st_size
                && lhs.info.st_mtimespec.tv_sec == rhs.info.st_mtimespec.tv_sec
                && lhs.info.st_mtimespec.tv_nsec == rhs.info.st_mtimespec.tv_nsec
                && lhs.info.st_ctimespec.tv_sec == rhs.info.st_ctimespec.tv_sec
                && lhs.info.st_ctimespec.tv_nsec == rhs.info.st_ctimespec.tv_nsec
        }
    }

    private struct Watch {
        let source: DispatchSourceFileSystemObject
        let file: FileVersion
    }

    private let snapshot = Mutex(ConfigCache.fallback)
    private let queue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.Extension.ConfigCache", qos: .utility)

    // These properties are accessed only on queue, including source callbacks and retries.
    private lazy var url = MenuConfigStore.configURL
    private var watch: Watch?
    private var parentWatch: DispatchSourceFileSystemObject?
    private var loadedVersion: FileVersion?
    private var retry: DispatchWorkItem?

    private init() {
        queue.async { self.refresh() }
    }

    var config: MenuConfig { snapshot.withLock { $0 } }

    private func startWatching() -> Bool {
        let fd = open(url.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return false
        }
        let invalidated: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .attrib, invalidated], queue: queue
        )
        watch = Watch(source: source, file: FileVersion(info: info))
        stopWatchingParent()

        // Wait for the vnode registration before reading so a save cannot slip between
        // the first read and the start of event delivery.
        source.setRegistrationHandler { [weak self, weak source] in
            guard let self, let source, self.watch?.source === source else { return }
            self.refresh()
        }
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, self.watch?.source === source else { return }
            if !source.data.intersection(invalidated).isEmpty { self.stopWatching() }
            self.refresh()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return true
    }

    private func stopWatching() {
        watch?.source.cancel()
        watch = nil
    }

    private func startWatchingParent() -> Bool {
        let dirPath = url.deletingLastPathComponent().path(percentEncoded: false)
        let fd = open(dirPath, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let invalidated: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, invalidated], queue: queue
        )
        parentWatch = source
        source.setRegistrationHandler { [weak self, weak source] in
            guard let self, let source, self.parentWatch === source else { return }
            self.refresh()
        }
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, self.parentWatch === source else { return }
            if !source.data.intersection(invalidated).isEmpty { self.stopWatchingParent() }
            self.refresh()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return true
    }

    private func stopWatchingParent() {
        parentWatch?.cancel()
        parentWatch = nil
    }

    private func fileVersion() -> FileVersion? {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return nil }
        return FileVersion(info: info)
    }

    private func refresh() {
        retry?.cancel()
        retry = nil
        if watch == nil, startWatching() { return }
        guard let version = fileVersion() else {
            stopWatching()
            loadedVersion = nil
            snapshot.withLock { $0 = Self.fallback }
            if parentWatch == nil, !startWatchingParent() {
                scheduleRetry()
            }
            return
        }
        // Atomic replacement changes the inode. This also catches a replacement that
        // raced with registration, before the old vnode had a watcher.
        if let watch, !version.refersToSameFile(as: watch.file) {
            stopWatching()
            scheduleRetry(after: .milliseconds(0))
            return
        }

        if version != loadedVersion {
            let result = Result { try MenuConfigStore.load(from: url) }
            // A second save can occur while the read runs. Leave the snapshot alone
            // until it reflects the current file.
            guard fileVersion() == version else {
                scheduleRetry(after: .milliseconds(0))
                return
            }
            switch result {
            case let .success(config):
                loadedVersion = version
                snapshot.withLock { $0 = config }
            case let .failure(error):
                // Invalid content needs an edit. An I/O failure can clear on its own.
                loadedVersion = error is DecodingError || error is MenuConfigStore.LoadError ? version : nil
                snapshot.withLock { $0 = Self.fallback }
            }
        }
        if watch == nil || loadedVersion == nil { scheduleRetry() }
    }

    private func scheduleRetry(after delay: DispatchTimeInterval = .seconds(1)) {
        let item = DispatchWorkItem { [weak self] in self?.refresh() }
        retry = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
