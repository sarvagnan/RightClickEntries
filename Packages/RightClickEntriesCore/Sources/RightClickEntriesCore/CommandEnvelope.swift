import Foundation

/// What the extension sends to the host for one menu click.
public struct CommandEnvelope: Codable, Equatable, Sendable {
    /// Bump whenever the envelope or action meanings change, so a stale extension and a
    /// new host (or the reverse) fail loudly instead of doing the wrong thing.
    public static let currentProtocolVersion = 5

    public var protocolVersion: Int
    public var action: MenuAction
    public var menuKind: MenuKind
    /// The selected items. Empty for the container and sidebar menus.
    public var selection: [String]
    /// The folder Finder is showing, or the sidebar item that was clicked.
    public var folder: String?

    public init(action: MenuAction, menuKind: MenuKind, selection: [String], folder: String?,
                protocolVersion: Int = CommandEnvelope.currentProtocolVersion) {
        self.protocolVersion = protocolVersion
        self.action = action
        self.menuKind = menuKind
        self.selection = selection
        self.folder = folder
    }

    /// What most actions work on: the selection, or the folder when nothing is selected.
    public var items: [URL] {
        if !selection.isEmpty { return selection.map { URL(filePath: $0) } }
        return folder.map { [URL(filePath: $0, directoryHint: .isDirectory)] } ?? []
    }

    /// Whether the host needs to come to the front for this command (it shows a window or a
    /// confirmation). Everything else runs in the background so Finder keeps focus.
    public var needsActivation: Bool {
        switch action {
        case .checksums, .rename, .editDates, .editPermissions, .compareFolders, .showSizes, .editACL: true
        case let .runScript(_, showsOutput): showsOutput
        case let .compress(_, withPassword): withPassword
        default: false
        }
    }

    /// Where new files go and where a terminal opens: a single selected folder, otherwise
    /// the folder Finder is showing, otherwise the parent of the first selected item.
    public var workingFolder: URL? {
        let selected = selection.map { URL(filePath: $0) }
        if selected.count == 1, selected[0].hasDirectoryPath { return selected[0] }
        if let folder { return URL(filePath: folder, directoryHint: .isDirectory) }
        return selected.first?.deletingLastPathComponent()
    }
}

/// Encodes envelopes as `rightclickentries://run?p=<base64url JSON>` and back.
public enum CommandURL {
    public static let scheme = "rightclickentries"
    static let host = "run"
    static let payloadKey = "p"

    /// Any web page can open this scheme, so decoding is bounded before it allocates in
    /// proportion to the URL. 16 MiB is about 80,000 paths of 150 characters.
    static let maxURLLength = 16 << 20
    static let maxSelection = 250_000

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notACommandURL
        case badPayload
        case versionMismatch(received: Int, expected: Int)

        public var description: String {
            switch self {
            case .notACommandURL:
                "The URL isn’t a RightClickEntries command."
            case .badPayload:
                "The command payload couldn’t be read."
            case let .versionMismatch(received, expected):
                "The Finder extension speaks protocol \(received) but the app expects \(expected). "
                    + "Reinstall so both come from the same build."
            }
        }
    }

    public static func encode(_ envelope: CommandEnvelope) throws -> URL {
        let json = try JSONEncoder().encode(envelope)
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [URLQueryItem(name: payloadKey, value: json.base64URLEncodedString())]
        return components.url!
    }

    public static func decode(_ url: URL) throws(DecodeError) -> CommandEnvelope {
        guard url.scheme == scheme, url.host() == host else { throw .notACommandURL }
        // `encode` writes exactly `p=<base64url>`. Reading the raw query, rather than every
        // query item, keeps a URL of millions of `&`s from becoming millions of items.
        guard url.absoluteString.utf8.count <= maxURLLength,
              let query = url.query(percentEncoded: true), query.hasPrefix("\(payloadKey)="),
              let data = Data(base64URLEncoded: String(query.dropFirst(payloadKey.count + 1))) else {
            throw .badPayload
        }
        // JSON separates array elements with commas, so this caps the selection (or any list a
        // hostile payload swaps in) before the decoder builds it.
        guard data.count(where: { $0 == UInt8(ascii: ",") }) <= maxSelection else {
            throw .badPayload
        }
        // Read the version on its own first, so a newer envelope with fields this build
        // doesn’t know still yields a version error rather than a generic decode failure.
        struct VersionOnly: Decodable { var protocolVersion: Int }
        guard let version = try? JSONDecoder().decode(VersionOnly.self, from: data) else {
            throw .badPayload
        }
        guard version.protocolVersion == CommandEnvelope.currentProtocolVersion else {
            throw .versionMismatch(received: version.protocolVersion,
                                   expected: CommandEnvelope.currentProtocolVersion)
        }
        guard let envelope = try? JSONDecoder().decode(CommandEnvelope.self, from: data) else {
            throw .badPayload
        }
        return envelope
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
