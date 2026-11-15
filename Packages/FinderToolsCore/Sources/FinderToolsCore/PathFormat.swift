import Foundation

/// The volume a path lives on, as far as path formatting cares.
public struct VolumeInfo: Equatable, Sendable {
    /// Where it's mounted, for example `/` or `/Volumes/Backup`.
    public var mountPath: String
    public var name: String
    /// `smb://server/share` (or similar) for network volumes.
    public var remoteURL: URL?

    public init(mountPath: String, name: String, remoteURL: URL? = nil) {
        self.mountPath = mountPath
        self.name = name
        self.remoteURL = remoteURL
    }
}

/// What formatting needs from the system, injected so formats can be tested.
public struct PathContext: Sendable {
    public var homeDirectory: String
    public var startupVolume: VolumeInfo
    public var volume: @Sendable (String) -> VolumeInfo?

    public init(homeDirectory: String, startupVolume: VolumeInfo, volume: @escaping @Sendable (String) -> VolumeInfo?) {
        self.homeDirectory = homeDirectory
        self.startupVolume = startupVolume
        self.volume = volume
    }

    /// Reads volume details from the file system.
    public static func live() -> PathContext {
        let lookup: @Sendable (String) -> VolumeInfo? = { path in
            let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeNameKey, .volumeURLForRemountingKey]
            guard let values = try? URL(filePath: path).resourceValues(forKeys: keys),
                  let volumeURL = values.volume else { return nil }
            return VolumeInfo(mountPath: volumeURL.path(percentEncoded: false), name: values.volumeName ?? "",
                              remoteURL: values.volumeURLForRemounting)
        }
        let startup = lookup("/") ?? VolumeInfo(mountPath: "/", name: "Macintosh HD")
        return PathContext(homeDirectory: MenuConfigStore.realHomeDirectory.path(percentEncoded: false),
                           startupVolume: startup, volume: lookup)
    }
}

public enum PathFormat {
    public enum FormatError: Error, Equatable, CustomStringConvertible {
        case notOnNetworkVolume(String)

        public var description: String {
            switch self {
            case let .notOnNetworkVolume(path): "\(path) isn't on a network volume."
            }
        }
    }

    /// Formats each URL and joins them: with spaces for shell-escaped paths (ready to paste
    /// into a command line), one per line otherwise.
    public static func format(_ urls: [URL], as style: PathStyle, context: PathContext) throws -> String {
        let parts = try urls.map { try format($0, as: style, context: context) }
        return parts.joined(separator: style == .shellEscaped ? " " : "\n")
    }

    public static func format(_ url: URL, as style: PathStyle, context: PathContext) throws -> String {
        let path = posixPath(url)
        switch style {
        case .posix: return path
        case .shellEscaped: return shellEscaped(path)
        case .quoted: return quoted(path)
        case .tilde: return tildeAbbreviated(path, home: context.homeDirectory)
        case .fileURL: return URL(filePath: path, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory).absoluteString
        case .hfs: return hfs(path, isDirectory: url.hasDirectoryPath, context: context)
        case .windows: return windows(path, context: context)
        case .name: return path == "/" ? context.startupVolume.name : (path as NSString).lastPathComponent
        case .smbURL: return try smbURL(path, context: context)
        }
    }

    /// One POSIX path per line, without a trailing slash on folders (matching Finder's
    /// own "Copy as Pathname").
    public static func posix(_ urls: [URL]) -> String {
        urls.map { posixPath($0) }.joined(separator: "\n")
    }

    public static func posixPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }

    // MARK: Styles

    private static let shellSafe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-+,:@%=")

    /// Letters outside ASCII (é, ü, 日本) are safe unquoted; ASCII punctuation and spaces aren't.
    private static func isShellSafe(_ character: Character) -> Bool {
        shellSafe.contains(character) || (!character.isASCII && !character.isWhitespace)
    }

    static func shellEscaped(_ path: String) -> String {
        if path.allSatisfy(isShellSafe) { return path }
        // A backslash before a newline means "continue the line", so newlines need quotes.
        if path.contains("\n") { return "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        return path.map { isShellSafe($0) ? String($0) : "\\\($0)" }.joined()
    }

    static func quoted(_ path: String) -> String {
        var escaped = ""
        for character in path {
            if "\\\"$`".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return "\"\(escaped)\""
    }

    static func tildeAbbreviated(_ path: String, home: String) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The volume a path is on and the components below its mount point. Paths that
    /// reach the data volume through a firmlink (such as /Users) count as the startup volume.
    static func split(_ path: String, context: PathContext) -> (VolumeInfo, [String]) {
        if let volume = context.volume(path), volume.mountPath != "/" {
            let mount = volume.mountPath.hasSuffix("/") ? String(volume.mountPath.dropLast()) : volume.mountPath
            if path == mount || path.hasPrefix(mount + "/"), !mount.hasPrefix("/System/Volumes/") {
                let rest = path.dropFirst(mount.count).split(separator: "/").map(String.init)
                return (volume, rest)
            }
        }
        return (context.startupVolume, path.split(separator: "/").map(String.init))
    }

    static func hfs(_ path: String, isDirectory: Bool, context: PathContext) -> String {
        let (volume, components) = split(path, context: context)
        // HFS separates with colons, so a colon in a name shows up as a slash.
        let names = [volume.name] + components.map { $0.replacingOccurrences(of: ":", with: "/") }
        let joined = names.joined(separator: ":")
        return isDirectory || components.isEmpty ? joined + ":" : joined
    }

    static func windows(_ path: String, context: PathContext) -> String {
        let (volume, components) = split(path, context: context)
        if let remote = volume.remoteURL, let host = remote.host() {
            let share = remote.path(percentEncoded: false).split(separator: "/").map(String.init)
            return #"\\"# + ([host] + share + components).joined(separator: #"\"#)
        }
        return #"\"# + path.split(separator: "/").joined(separator: #"\"#)
    }

    static func smbURL(_ path: String, context: PathContext) throws -> String {
        let (volume, components) = split(path, context: context)
        guard let remote = volume.remoteURL else { throw FormatError.notOnNetworkVolume(path) }
        var url = remote
        for component in components { url.append(path: component) }
        return url.absoluteString
    }
}
