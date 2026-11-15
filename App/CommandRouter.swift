import AppKit
import FinderToolsCore
import Observation
import os
import UserNotifications

/// Validates commands from the extension and runs them.
@MainActor @Observable
final class CommandRouter {
    struct Event {
        var summary: String
        var failed: Bool
    }

    private(set) var lastEvent: Event?
    @ObservationIgnored private let log = Logger(subsystem: "local.findertools.FinderTools", category: "CommandRouter")

    func handle(_ url: URL) {
        let envelope: CommandEnvelope
        do {
            envelope = try CommandURL.decode(url)
        } catch {
            fail(error.description)
            return
        }
        log.info("\(envelope.command.rawValue, privacy: .public) from \(String(describing: envelope.menuKind), privacy: .public) with \(envelope.paths.count) items")
        run(envelope)
    }

    private func run(_ envelope: CommandEnvelope) {
        switch envelope.command {
        case .copyPOSIXPath:
            let text = PathFormat.posix(envelope.urls)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                fail("Couldn't write to the clipboard.")
                return
            }
            let noun = envelope.paths.count == 1 ? "path" : "paths"
            lastEvent = Event(summary: "Copied \(envelope.paths.count) \(noun)", failed: false)
        }
    }

    /// Instant commands stay quiet on success and post a notification on failure.
    private func fail(_ message: String) {
        log.error("\(message)")
        lastEvent = Event(summary: "Failed: \(message)", failed: true)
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
