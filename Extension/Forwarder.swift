import AppKit
import RightClickEntriesCore
import os

/// Sends a command to the host app over the `rightclickentries://` URL scheme. macOS launches
/// the host if it isn’t running.
enum Forwarder {
    private static let log = Logger(subsystem: "com.sarvagnan.RightClickEntries.Extension", category: "Forwarder")
    private static let schemeURL = URL(string: "\(CommandURL.scheme)://run")!

    static func send(_ envelope: CommandEnvelope) {
        let hostURL = NSWorkspace.shared.urlForApplication(toOpen: schemeURL)
        let compressed = ConfigCache.shared.config.commandProtocolVersion == CommandEnvelope.currentProtocolVersion
            && CommandURL.hostSupportsCompressedCommands(at: hostURL)
        let url: URL
        do {
            url = try CommandURL.encode(envelope, compressed: compressed)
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
