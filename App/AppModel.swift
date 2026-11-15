import AppKit
import FinderToolsCore
import Observation
import UserNotifications

/// Everything the menu bar, Settings and windows share.
@MainActor @Observable
final class AppModel {
    let activity = ActivityLog()
    let health: HealthMonitor
    let publisher = ConfigPublisher()
    let windows = WindowManager()
    @ObservationIgnored private(set) lazy var router = CommandRouter(app: self)

    init() {
        health = HealthMonitor(publisher: publisher)
    }

    /// Problems worth a badge on the menu bar icon.
    var needsAttention: Bool { health.hasFailures || activity.unseenErrors > 0 }

    func showSetup() {
        activity.markSeen()
        windows.show(id: "setup", title: "Finder Tools Setup", size: CGSize(width: 620, height: 520)) {
            SetupView(app: self)
        }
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
