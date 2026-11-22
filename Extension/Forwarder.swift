import AppKit
import RightClickEntriesCore
import os

/// Sends a command to the host app over the `rightclickentries://` URL scheme. macOS launches
/// the host if it isn’t running.
enum Forwarder {
    private static let log = Logger(subsystem: "local.rightclickentries.RightClickEntries.Extension", category: "Forwarder")

    static func send(_ envelope: CommandEnvelope) {
        let url: URL
        do {
            url = try CommandURL.encode(envelope)
        } catch {
            log.error("Couldn’t encode \(String(describing: envelope.action), privacy: .public): \(error)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        // macOS only lets the host take focus if the launch asks for it.
        configuration.activates = envelope.needsActivation
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            if let error {
                log.error("Couldn’t reach the host app: \(error)")
            }
        }
    }
}
