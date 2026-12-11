import AppKit
import FinderSync
import RightClickEntriesCore
import os

/// Builds Finder’s menus from the host’s config and forwards clicks to the host app.
/// Menu requests use the config snapshot maintained by the background watcher.
///
/// Finder may run an item’s action on a different instance from the one that built the
/// menu, so the item’s tag resolves through a process-wide registry.
final class FinderSync: FIFinderSync {
    private static let log = Logger(subsystem: "com.sarvagnan.RightClickEntries.Extension", category: "FinderSync")
    private static let toolbarImage = NSImage(
        systemSymbolName: "folder.badge.gearshape",
        accessibilityDescription: "RightClickEntries"
    )!
    private var log: Logger { Self.log }

    override init() {
        super.init()
        _ = ConfigCache.shared
        VolumeMonitor.start()
        UndoCache.shared.start()
    }

    // MARK: Toolbar button

    override var toolbarItemName: String { "RightClickEntries" }
    override var toolbarItemToolTip: String { "RightClickEntries" }
    override var toolbarItemImage: NSImage { Self.toolbarImage }

    // MARK: Menus

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard let kind = MenuKind(rawValue: Int(menuKind.rawValue)) else { return nil }
        let selection = selection(for: kind)
        let config = ConfigCache.shared.config
        let menu = MenuBuilder.menu(for: kind, selection: selection, config: config, action: #selector(runCommand(_:)))
        // Undo the last RightClickEntries change from where it was made. Not in the sidebar's menu,
        // which is about the item clicked.
        if kind != .sidebar, let undo = UndoCache.shared.current {
            MenuBuilder.addUndo(undo, to: menu, kind: kind, action: #selector(runCommand(_:)))
        }
        log.debug("Menu \(String(describing: kind), privacy: .public): \(selection.count) selected (\(selection.prefix(5).map(\.pathExtension).joined(separator: ","), privacy: .public)), \(config.nodes.count) nodes, \(menu.numberOfItems) shown")
        return menu
    }

    @objc func runCommand(_ sender: AnyObject?) {
        guard let tag = (sender as? NSMenuItem)?.tag,
              let click = MenuBuilder.resolve(tag: tag, currentUndo: UndoCache.shared.current) else {
            log.error("Menu action with an unknown or expired tag")
            return
        }
        let kind = click.kind
        if case .undo = click.action {
            Forwarder.send(CommandEnvelope(action: click.action, menuKind: kind, selection: [], folder: nil))
            return
        }
        let folder = FIFinderSyncController.default().targetedURL()
        let envelope = CommandEnvelope(
            action: click.action,
            menuKind: kind,
            selection: selection(for: kind).map { $0.path(percentEncoded: false) },
            folder: folder?.path(percentEncoded: false)
        )
        guard !envelope.selection.isEmpty || envelope.folder != nil else {
            log.error("Nothing to act on for \(click.title, privacy: .public)")
            return
        }
        Forwarder.send(envelope)
    }

    /// Finder keeps the window’s selection while you right-click empty space, so that menu
    /// acts on the folder instead. For the sidebar, Finder reports the item right-clicked
    /// as the selection (and the window's folder as the target).
    private func selection(for kind: MenuKind) -> [URL] {
        switch kind {
        case .items, .toolbar, .sidebar: FIFinderSyncController.default().selectedItemURLs() ?? []
        case .container: []
        }
    }
}

/// Keeps the process-wide Finder controller registered for "/" and the other visible volumes.
@MainActor
private final class VolumeMonitor {
    private static let shared = VolumeMonitor()
    private static let root = URL(filePath: "/", directoryHint: .isDirectory)
    private static let log = Logger(subsystem: "com.sarvagnan.RightClickEntries.Extension", category: "VolumeMonitor")

    private var scanInProgress = false
    private var needsRescan = false
    private var registeredDirectories: Set<URL> = []

    nonisolated static func start() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { _ = shared }
        } else {
            DispatchQueue.main.async { _ = shared }
        }
    }

    private init() {
        register([Self.root])
        let center = NSWorkspace.shared.notificationCenter
        // The monitor and these observers live for the extension process.
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        refresh()
    }

    private func refresh() {
        if scanInProgress {
            needsRescan = true
            return
        }
        scanInProgress = true
        let root = Self.root
        DispatchQueue.global(qos: .utility).async {
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                                options: [.skipHiddenVolumes]) ?? []
            let directories = Set([root] + volumes)
            DispatchQueue.main.async { self.finishScan(directories) }
        }
    }

    private func finishScan(_ directories: Set<URL>) {
        scanInProgress = false
        // A notification delivered during the scan supersedes its snapshot.
        if needsRescan {
            needsRescan = false
            refresh()
            return
        }
        register(directories)
    }

    private func register(_ directories: Set<URL>) {
        guard directories != registeredDirectories else { return }
        registeredDirectories = directories
        FIFinderSyncController.default().directoryURLs = directories
        Self.log.info("Monitoring \(directories.count) directories")
    }
}
