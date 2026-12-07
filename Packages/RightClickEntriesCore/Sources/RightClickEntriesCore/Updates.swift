import Foundation

/// Whether the app may start its updater (Sparkle), and if not, why.
///
/// Only the Developer ID edition updates itself; the App Store edition is updated by the App
/// Store, and App Review rejects apps that replace themselves. The Developer ID edition also
/// needs Sparkle's public EdDSA key in Info.plist (`SUPublicEDKey`, from the
/// `SPARKLE_PUBLIC_ED_KEY` build setting): Sparkle refuses an update it can't verify, so
/// without the key every check would end in an error alert. Until the key is filled in, the
/// updater stays off and the app shows no update commands.
public enum UpdateAvailability: Equatable, Sendable {
    case available
    /// The App Store edition, which never contains the updater.
    case appStore
    /// `SUPublicEDKey` is missing or empty: the key pair hasn't been generated yet.
    case noPublicKey
    /// `SUPublicEDKey` isn't a base64-encoded 32-byte Ed25519 public key.
    case invalidPublicKey
    /// `SUFeedURL` is missing, or not an https (or, for tests, file or loopback http) URL.
    case invalidFeed

    public var isAvailable: Bool { self == .available }

    public static func evaluate(isAppStore: Bool, publicKey: String?, feedURL: String?) -> UpdateAvailability {
        if isAppStore { return .appStore }
        let key = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An unexpanded build setting means the key was never set.
        if key.isEmpty || key.hasPrefix("$(") { return .noPublicKey }
        guard let data = Data(base64Encoded: key), data.count == 32 else { return .invalidPublicKey }
        guard let feed = feedURL.flatMap(URL.init(string:)), isAllowedFeed(feed) else { return .invalidFeed }
        return .available
    }

    /// The published feed is https. The VM's update test serves its own feed from this Mac's
    /// loopback address or a file, and is the only reason the others pass.
    static func isAllowedFeed(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "file": return true
        case "http": return ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "")
        default: return false
        }
    }

    public static func evaluate(isAppStore: Bool, infoDictionary: [String: Any]?) -> UpdateAvailability {
        evaluate(isAppStore: isAppStore, publicKey: infoDictionary?["SUPublicEDKey"] as? String,
                 feedURL: infoDictionary?["SUFeedURL"] as? String)
    }
}

/// After the app is replaced in place (a Sparkle update, or a new copy dragged over the old one),
/// Finder can keep running the previous version's extension, and pluginkit can keep the previous
/// version's registration. On the first launch of a new build, the Developer ID app registers its
/// own extension again and stops extension processes that started before it, so Finder starts
/// the new one the next time it needs the menu. Finder itself is never restarted.
public enum ExtensionRefresh {
    /// The build (`CFBundleVersion`) that last launched, in the app's defaults.
    public static let lastBuildKey = "RightClickEntries.lastLaunchedBuild"

    /// True when this build hasn't launched before. A first launch counts too: an earlier build
    /// without this check may have been replaced, and registering again is harmless.
    public static func isNeeded(lastBuild: String?, currentBuild: String) -> Bool {
        lastBuild != currentBuild
    }

    public struct RunningProcess: Equatable, Sendable {
        public let pid: Int32
        public let name: String
        public let userID: UInt32
        public let started: Date

        public init(pid: Int32, name: String, userID: UInt32, started: Date) {
            self.pid = pid
            self.name = name
            self.userID = userID
            self.started = started
        }
    }

    /// The extension's processes to stop: this user's, under the extension's executable name,
    /// started before the app was (so from before the update). One that Finder started after the
    /// app launched already runs the new code.
    public static func staleExtensionProcesses(_ processes: [RunningProcess], executableName: String,
                                               userID: UInt32, appStarted: Date) -> [Int32] {
        processes.filter { $0.name == executableName && $0.userID == userID && $0.started < appStarted }.map(\.pid)
    }
}
