import AppKit
import FinderSync
import Observation
import RightClickEntriesCore
import UserNotifications

/// What RightClickEntries needs from macOS, for the welcome window: each permission, why it's
/// needed, and whether it's been given. The list differs by edition: the App Store edition
/// asks for folder access and can't use Full Disk Access, Finder automation or an
/// administrator password.
@MainActor @Observable
final class Permissions {
    enum Need {
        case required, recommended, optional, whenUsed

        var label: String {
            switch self {
            case .required: "Required"
            case .recommended: "Recommended"
            case .optional: "Optional"
            case .whenUsed: "Asked when needed"
            }
        }
    }

    enum State { case allowed, notAllowed, denied, informational }

    enum Action {
        case turnOnExtension, allowHome, allowNotifications, openNotificationSettings
        case openFullDiskAccess, allowFinderAutomation, openAutomationSettings
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let symbol: String
        let color: NSColor
        let title: String
        let need: Need
        let detail: String
        let state: State
        var action: Action?
    }

    nonisolated static let welcomeDoneKey = "welcomeDone"

    private(set) var items: [Item] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private let fileAccess: FileAccess

    init(fileAccess: FileAccess) {
        self.fileAccess = fileAccess
    }

    /// Whether everything marked Required has been given.
    var requiredAllowed: Bool {
        !items.isEmpty && items.allSatisfy { $0.need != .required || $0.state == .allowed }
    }

    var allGranted: Bool {
        !items.isEmpty && items.allSatisfy { $0.state == .allowed || $0.state == .informational }
    }

    /// Activation and completed permission requests need a snapshot taken after the change.
    func refresh(afterCurrent: Bool = false) async {
        if afterCurrent { await refreshTask?.value }
        guard !Task.isCancelled else { return }
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task {
            await updateItems()
            refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func updateItems() async {
        let isAppStore = Edition.isAppStore
        async let authorizationTask = UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        async let homeGrantedTask = isAppStore ? fileAccess.homeGranted : false
        async let systemTask: (OSStatus?, Bool, Bool) = Task.detached {
            async let automation: OSStatus? = isAppStore ? nil : Self.finderAutomation(ask: false)
            async let extensionEnabled = FIFinderSyncController.isExtensionEnabled
            async let hasFullDiskAccess = !isAppStore && Self.hasFullDiskAccess
            return await (automation, extensionEnabled, hasFullDiskAccess)
        }.value
        let (authorization, homeGranted, (automation, extensionEnabled, hasFullDiskAccess)) =
            await (authorizationTask, homeGrantedTask, systemTask)
        let extensionItem = finderExtension(enabled: extensionEnabled)
        let notifications = notificationsItem(authorization)
        let updatedItems: [Item]
        if let automation {
            updatedItems = [extensionItem, notifications, fullDiskAccess(granted: hasFullDiskAccess), finderAutomation(automation), administrator()]
        } else {
            updatedItems = [extensionItem, homeFolder(granted: homeGranted), notifications, otherDisks()]
        }
        if items != updatedItems { items = updatedItems }
    }

    func perform(_ action: Action) {
        switch action {
        case .turnOnExtension:
            FIFinderSyncController.showExtensionManagementInterface()
        case .allowHome:
            Task {
                await fileAccess.requestHome()
                await refresh(afterCurrent: true)
            }
            return
        case .allowNotifications:
            Task {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                await refresh(afterCurrent: true)
            }
            return
        case .openNotificationSettings:
            open("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? Edition.hostBundleID)")
        case .openFullDiskAccess:
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        case .allowFinderAutomation:
            // macOS shows its own question; it blocks until answered, so not on the main thread.
            Task {
                _ = await Task.detached { Self.finderAutomation(ask: true) }.value
                await refresh(afterCurrent: true)
            }
            return
        case .openAutomationSettings:
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        }
        Task { await refresh() }
    }

    private func open(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    // MARK: Items

    private func finderExtension(enabled: Bool) -> Item {
        return Item(id: "extension", symbol: "puzzlepiece.extension.fill", color: .systemBlue,
                    title: "Finder extension", need: .required,
                    detail: "Puts RightClickEntries’ commands in Finder’s right-click menu. Turn it on in System Settings → General → Login Items & Extensions.",
                    state: enabled ? .allowed : .notAllowed, action: enabled ? nil : .turnOnExtension)
    }

    private func homeFolder(granted: Bool) -> Item {
        return Item(id: "home", symbol: "house.fill", color: .systemGreen,
                    title: "Your home folder", need: .required,
                    detail: "Lets commands work on the files you right-click. macOS only lets an App Store app open folders you choose, so you choose your home folder once.",
                    state: granted ? .allowed : .notAllowed, action: granted ? nil : .allowHome)
    }

    private func notificationsItem(_ status: UNAuthorizationStatus) -> Item {
        let (state, action): (State, Action?) = switch status {
        case .authorized, .provisional, .ephemeral: (.allowed, nil)
        case .denied: (.denied, .openNotificationSettings)
        default: (.notAllowed, .allowNotifications)
        }
        return Item(id: "notifications", symbol: "bell.badge.fill", color: .systemRed,
                    title: "Notifications", need: .recommended,
                    detail: state == .denied
                        ? "Turned off. RightClickEntries tells you when a command fails; without notifications it shows an alert instead."
                        : "RightClickEntries tells you when a command fails. Successes stay quiet. Without notifications it shows an alert instead.",
                    state: state, action: action)
    }

    nonisolated static var hasFullDiskAccess: Bool {
        #if RIGHTCLICKENTRIES_UI_TESTS
        // The disposable VM has SIP disabled, so it can read the database without a grant.
        if ProcessInfo.processInfo.environment["RIGHTCLICKENTRIES_TEST_NO_FULL_DISK_ACCESS"] == "1" { return false }
        #endif
        return FileManager.default.isReadableFile(atPath: "/Library/Application Support/com.apple.TCC/TCC.db")
    }

    private func fullDiskAccess(granted: Bool) -> Item {
        return Item(id: "fda", symbol: "externaldrive.fill", color: .systemGray,
                    title: "Full Disk Access", need: .optional,
                    detail: "Without it, macOS asks the first time a command works in Desktop, Documents, Downloads, iCloud Drive or another disk, and Show Sizes can’t count other apps’ private data.",
                    state: granted ? .allowed : .notAllowed, action: granted ? nil : .openFullDiskAccess)
    }

    private func finderAutomation(_ status: OSStatus) -> Item {
        let state: State = switch Int(status) {
        case Int(noErr): .allowed
        case Int(errAEEventNotPermitted): .denied
        default: .notAllowed
        }
        return Item(id: "automation", symbol: "gearshape.2.fill", color: .systemIndigo,
                    title: "Control Finder", need: .optional,
                    detail: state == .denied
                        ? "Turned off, so the Finder Selection menu and keyboard shortcuts can’t see what’s selected. Turn on Finder for RightClickEntries under Automation."
                        : "Lets the Finder Selection menu and keyboard shortcuts ask Finder what’s selected. The right-click menu doesn’t need it.",
                    state: state, action: state == .allowed ? nil : state == .denied ? .openAutomationSettings : .allowFinderAutomation)
    }

    private func administrator() -> Item {
        Item(id: "admin", symbol: "lock.fill", color: .systemOrange,
             title: "Administrator password", need: .whenUsed,
             detail: "Only when you change the owner or permissions of an item you don’t own. macOS asks each time; RightClickEntries never keeps it.",
             state: .informational)
    }

    private func otherDisks() -> Item {
        Item(id: "disks", symbol: "externaldrive.fill", color: .systemGray,
             title: "Other disks", need: .whenUsed,
             detail: "The first time a command works on another disk or a network drive, you choose it once, as with your home folder.",
             state: .informational)
    }

    /// Whether this app may send Finder Apple Events. With `ask`, macOS asks the user if they
    /// haven't decided, and this waits for the answer.
    nonisolated static func finderAutomation(ask: Bool) -> OSStatus {
        let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        guard let target = finder.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(target, typeWildCard, typeWildCard, ask)
    }
}
