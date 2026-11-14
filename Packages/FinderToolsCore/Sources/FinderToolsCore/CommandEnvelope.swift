import Foundation

/// What the extension sends to the host for one menu click.
public struct CommandEnvelope: Codable, Equatable, Sendable {
    /// Bump whenever the envelope or command meanings change, so a stale extension
    /// and a new host (or the reverse) fail loudly instead of doing the wrong thing.
    public static let currentProtocolVersion = 1

    public var protocolVersion: Int
    public var command: CommandID
    public var menuKind: MenuKind
    public var paths: [String]

    public init(command: CommandID, menuKind: MenuKind, paths: [String],
                protocolVersion: Int = CommandEnvelope.currentProtocolVersion) {
        self.protocolVersion = protocolVersion
        self.command = command
        self.menuKind = menuKind
        self.paths = paths
    }

    public var urls: [URL] { paths.map { URL(filePath: $0) } }
}

/// Encodes envelopes as `findertools://run?p=<base64url JSON>` and back.
public enum CommandURL {
    public static let scheme = "findertools"
    static let host = "run"
    static let payloadKey = "p"

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notACommandURL
        case badPayload
        case versionMismatch(received: Int, expected: Int)

        public var description: String {
            switch self {
            case .notACommandURL:
                "The URL isn't a Finder Tools command."
            case .badPayload:
                "The command payload couldn't be read."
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
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == scheme, components.host == host else {
            throw .notACommandURL
        }
        guard let value = components.queryItems?.first(where: { $0.name == payloadKey })?.value,
              let data = Data(base64URLEncoded: value) else {
            throw .badPayload
        }
        // Read the version on its own first, so a newer envelope with fields this build
        // doesn't know still yields a version error rather than a generic decode failure.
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
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
