import AppKit
import FinderToolsCore
import os

/// Writes the menu config the extension reads, and rewrites it when templates or settings change.
@MainActor
final class ConfigPublisher {
    static let terminalPathKey = "terminalAppPath"

    /// Terminals offered in Settings, by bundle identifier.
    static let knownTerminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty",
    ]

    /// Editors added to Open With when installed.
    static let knownEditors = [
        "com.apple.TextEdit", "com.microsoft.VSCode", "dev.zed.Zed", "com.barebones.bbedit",
        "com.sublimetext.4", "com.panic.Nova", "com.apple.dt.Xcode",
    ]

    private let log = Logger(subsystem: "local.findertools.FinderTools", category: "ConfigPublisher")
    private var watcher: DispatchSourceFileSystemObject?
    private(set) var lastPublished: MenuConfig?
    private(set) var lastError: String?

    static func installedApps(_ bundleIDs: [String]) -> [AppRef] {
        bundleIDs.compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            let name = FileManager.default.displayName(atPath: url.path(percentEncoded: false))
            return AppRef(name: (name as NSString).deletingPathExtension, path: url.path(percentEncoded: false))
        }
    }

    var terminal: AppRef {
        let installed = Self.installedApps(Self.knownTerminals)
        let chosen = UserDefaults.standard.string(forKey: Self.terminalPathKey)
        return installed.first { $0.path == chosen } ?? installed.first ?? .terminal
    }

    func makeConfig() -> MenuConfig {
        let recents = (UserDefaults.standard.stringArray(forKey: AppModel.recentFoldersKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
        return MenuConfig.makeDefault(templates: Templates.list(in: MenuConfigStore.templatesURL),
                                      openWithApps: Self.installedApps(Self.knownEditors),
                                      terminal: terminal, recentFolders: recents,
                                      sevenZip: Archiver.sevenZipPath() != nil)
    }

    /// Seeds templates on first run, then writes the config if it changed.
    func publish() {
        do {
            try Templates.seedIfNeeded(at: MenuConfigStore.templatesURL)
            let config = makeConfig()
            if (try? MenuConfigStore.load()) != config {
                try MenuConfigStore.save(config)
                log.info("Published menu config with \(config.entries.count) entries")
            }
            lastPublished = config
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            log.error("Couldn't publish the menu config: \(error.localizedDescription, privacy: .public)")
        }
        watchTemplates()
    }

    /// Republishes when a template is added, removed or renamed.
    private func watchTemplates() {
        guard watcher == nil else { return }
        let fd = open(MenuConfigStore.templatesURL.path(percentEncoded: false), O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.watcher?.cancel()
                self?.watcher = nil
                self?.publish()
            }
        }
        source.setCancelHandler { close(fd) }
        watcher = source
        source.resume()
    }
}
