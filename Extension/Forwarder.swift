import AppKit
import FinderToolsCore
import os

/// Sends a command to the host app over the `findertools://` URL scheme. macOS launches
/// the host if it isn't running.
enum Forwarder {
    private static let log = Logger(subsystem: "local.findertools.FinderTools.Extension", category: "Forwarder")

    static func send(_ envelope: CommandEnvelope) {
        let url: URL
        do {
            url = try CommandURL.encode(envelope)
        } catch {
            log.error("Couldn't encode \(envelope.command.rawValue): \(error)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            if let error {
                log.error("Couldn't reach the host app: \(error)")
            }
        }
    }
}
