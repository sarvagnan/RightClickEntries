import Foundation

/// Which build is running: the Developer ID download or the Mac App Store edition.
///
/// The App Store edition is sandboxed with no exceptions. Its app and extension both name the
/// App Group they share in Info.plist (`RightClickEntriesAppGroup`); the Developer ID build
/// leaves that key empty.
public enum Edition {
    public static let appGroup: String? = {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "RightClickEntriesAppGroup") as? String,
              !id.isEmpty else { return nil }
        return id
    }()

    public static var isAppStore: Bool { appGroup != nil }

    /// The host app's bundle ID, also from inside the extension.
    public static let hostBundleID = "com.sarvagnan.RightClickEntries"
}
