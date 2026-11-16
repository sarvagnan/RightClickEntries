import AppKit
import FinderToolsCore
import Observation
import UserNotifications

/// Everything the menu bar, the main window and the command windows share.
@MainActor @Observable
final class AppModel {
    static let recentFoldersKey = "recentFolders"
    static let verifyCopiesKey = "verifyCopies"

    let activity = ActivityLog()
    let health: HealthMonitor
    let publisher = ConfigPublisher()
    let windows = WindowManager()
    let jobs: JobCenter
    @ObservationIgnored private(set) lazy var router = CommandRouter(app: self)
    @ObservationIgnored private(set) lazy var hotKeys = HotKeyCenter(app: self)
    @ObservationIgnored private(set) lazy var services = ServiceProvider(app: self)

    /// The running app's model, for App Intents that run in this process.
    @ObservationIgnored nonisolated(unsafe) static weak var current: AppModel?

    init() {
        health = HealthMonitor(publisher: publisher)
        jobs = JobCenter(activity: activity)
        AppModel.current = self
    }

    /// Remembers a Copy To / Move To destination for the menu (newest first, five kept).
    func rememberFolder(_ folder: URL) {
        let path = PathFormat.posixPath(folder)
        var recents = UserDefaults.standard.stringArray(forKey: Self.recentFoldersKey) ?? []
        recents.removeAll { $0 == path }
        recents.insert(path, at: 0)
        UserDefaults.standard.set(Array(recents.prefix(5)), forKey: Self.recentFoldersKey)
        publisher.publish()
    }

    /// Problems worth a badge on the menu bar icon.
    var needsAttention: Bool { health.hasFailures || activity.unseenErrors > 0 }
    var isBusy: Bool { !jobs.jobs.isEmpty }

    /// The main window's current section.
    var section: MainSection? = .menu

    /// Opens the main window, switching to `section` if one is given.
    func showMain(_ section: MainSection? = nil) {
        if let section { self.section = section }
        windows.show(id: "main", title: "Finder Tools", size: CGSize(width: 1040, height: 700)) {
            MainWindowView(app: self)
        }
    }

    func showSetup() {
        activity.markSeen()
        showMain(.setup)
        Task { await health.refresh() }
    }

    func openTemplatesFolder() {
        NSWorkspace.shared.open(MenuConfigStore.templatesURL)
    }
}

/// Recent results, newest first, for the menu bar.
@MainActor @Observable
final class ActivityLog {
    struct Entry: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
        let failed: Bool
    }

    private(set) var entries: [Entry] = []
    private(set) var unseenErrors = 0

    func record(_ message: String, failed: Bool = false) {
        entries.insert(Entry(message: message, failed: failed), at: 0)
        if entries.count > 20 { entries.removeLast() }
        if failed { unseenErrors += 1 }
    }

    func markSeen() { unseenErrors = 0 }
}

enum Notifier {
    /// Failures notify; successes stay quiet.
    static func post(_ message: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Finder Tools"
            content.body = message
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
