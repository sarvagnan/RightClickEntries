import AppKit
import FinderSync
import RightClickEntriesCore
import os

/// Builds Finder’s menus from the host’s config and forwards clicks to the host app.
/// Reads nothing from disk except the cached config.
///
/// Finder may run an item’s action on a different instance from the one that built the
/// menu, so everything the action needs is packed into the item’s tag.
final class FinderSync: FIFinderSync {
    private static let log = Logger(subsystem: "com.sarvagnan.RightClickEntries.Extension", category: "FinderSync")
    private var log: Logger { Self.log }
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        Self.updateMonitoredDirectories()
        UndoCache.shared.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Self.updateMonitoredDirectories()
            })
        }
    }

    /// The menu only appears inside monitored directories, and "/" doesn’t cover other volumes.
    private static func updateMonitoredDirectories() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                            options: [.skipHiddenVolumes]) ?? []
        let directories = Set([URL(filePath: "/")] + volumes)
        FIFinderSyncController.default().directoryURLs = directories
        log.info("Monitoring \(directories.count) directories")
    }

    // MARK: Toolbar button

    override var toolbarItemName: String { "RightClickEntries" }
    override var toolbarItemToolTip: String { "RightClickEntries" }
    override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: "RightClickEntries")!
    }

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
        log.debug("Menu \(String(describing: kind), privacy: .public): \(selection.count) selected (\(selection.map(\.pathExtension).joined(separator: ","), privacy: .public)), \(config.entries.count) entries, \(menu.items.count) shown")
        return menu
    }

    @objc func runCommand(_ sender: AnyObject?) {
        if let tag = (sender as? NSMenuItem)?.tag, let kind = MenuBuilder.undoKind(tag: tag) {
            guard let undo = UndoCache.shared.current else { return }
            Forwarder.send(CommandEnvelope(action: .undo(id: undo.id), menuKind: kind, selection: [], folder: nil))
            return
        }
        guard let tag = (sender as? NSMenuItem)?.tag,
              let (entry, kind) = MenuBuilder.decode(tag: tag, config: ConfigCache.shared.config) else {
            log.error("Menu action with an unknown tag")
            return
        }
        let folder = FIFinderSyncController.default().targetedURL()
        let envelope = CommandEnvelope(
            action: entry.action,
            menuKind: kind,
            selection: selection(for: kind).map { $0.path(percentEncoded: false) },
            folder: folder?.path(percentEncoded: false)
        )
        guard !envelope.items.isEmpty else {
            log.error("Nothing to act on for \(entry.title, privacy: .public)")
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
