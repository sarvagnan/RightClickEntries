import Foundation

/// Where the host keeps the menu config and templates.
///
/// The Developer ID build uses `~/Library/Application Support/RightClickEntries`, which its
/// extension reads through a read-only sandbox exception. The App Store edition uses the
/// same path inside the App Group container the app and extension share.
public enum MenuConfigStore {
    /// The folder, using the real home folder even inside a sandbox, where
    /// `NSHomeDirectory()` points at the container.
    public static var directory: URL {
        if let group = Edition.appGroup,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return container.appending(path: "Library/Application Support/RightClickEntries", directoryHint: .isDirectory)
        }
        return developerIDDirectory
    }

    /// Where the Developer ID build keeps it; the App Store edition imports from here.
    public static var developerIDDirectory: URL {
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
