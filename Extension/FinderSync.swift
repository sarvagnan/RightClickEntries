import AppKit
import FinderSync
import FinderToolsCore
import os

/// Builds Finder's menus and forwards clicks to the host app. Does no file I/O.
///
/// Finder may run an item's action on a different instance from the one that built the
/// menu, so everything the action needs is packed into the item's tag.
final class FinderSync: FIFinderSync {
    private static let log = Logger(subsystem: "local.findertools.FinderTools.Extension", category: "FinderSync")
    private var log: Logger { Self.log }
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        Self.updateMonitoredDirectories()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Self.updateMonitoredDirectories()
            })
        }
    }

    /// The menu only appears inside monitored directories, and "/" doesn't cover other volumes.
    private static func updateMonitoredDirectories() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                            options: [.skipHiddenVolumes]) ?? []
        let directories = Set([URL(filePath: "/")] + volumes)
        FIFinderSyncController.default().directoryURLs = directories
        log.info("Monitoring \(directories.count) directories")
    }

    // MARK: Toolbar button

    override var toolbarItemName: String { "Finder Tools" }
    override var toolbarItemToolTip: String { "Finder Tools" }
    override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: "Finder Tools")!
    }

    // MARK: Menus

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard let kind = MenuKind(rawValue: Int(menuKind.rawValue)) else { return nil }
        return MenuBuilder.menu(for: kind, action: #selector(runCommand(_:)))
    }

    @objc func runCommand(_ sender: AnyObject?) {
        guard let tag = (sender as? NSMenuItem)?.tag,
              let (command, kind) = MenuBuilder.decode(tag: tag) else {
            log.error("Menu action with an unknown tag")
            return
        }
        let urls = targetURLs(for: kind)
        guard !urls.isEmpty else {
            log.error("No target URLs for \(command.rawValue)")
            return
        }
        Forwarder.send(CommandEnvelope(command: command, menuKind: kind,
                                       paths: urls.map { $0.path(percentEncoded: false) }))
    }

    private func targetURLs(for kind: MenuKind) -> [URL] {
        let controller = FIFinderSyncController.default()
        let selected = controller.selectedItemURLs() ?? []
        let targeted = controller.targetedURL().map { [$0] } ?? []
        switch kind {
        case .items, .toolbar: return selected.isEmpty ? targeted : selected
        case .container, .sidebar: return targeted
        }
    }
}
