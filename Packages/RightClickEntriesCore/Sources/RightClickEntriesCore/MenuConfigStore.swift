import Foundation

/// Where the host keeps the menu config and templates.
///
/// Until there’s a Team ID for an App Group, the extension reads this folder through a
/// read-only sandbox exception (`temporary-exception.files.home-relative-path.read-only`).
public enum MenuConfigStore {
    /// `~/Library/Application Support/RightClickEntries`, using the real home folder even inside
    /// the extension’s sandbox, where `NSHomeDirectory()` points at its container.
    public static var directory: URL {
        realHomeDirectory.appending(path: "Library/Application Support/RightClickEntries", directoryHint: .isDirectory)
    }

    public static var configURL: URL { directory.appending(path: "MenuConfig.json") }
    public static var templatesURL: URL { directory.appending(path: "Templates", directoryHint: .isDirectory) }

    public static var realHomeDirectory: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public enum LoadError: Error {
        case unsupportedVersion(Int)
    }

    public static func load(from url: URL = configURL) throws -> MenuConfig {
        let config = try JSONDecoder().decode(MenuConfig.self, from: Data(contentsOf: url))
        guard config.version == MenuConfig.currentVersion else { throw LoadError.unsupportedVersion(config.version) }
        return config
    }

    public static func save(_ config: MenuConfig, to url: URL = configURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: url, options: .atomic)
    }
}
