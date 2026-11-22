import Foundation

public enum Flags {
    public static func value(_ flag: FileFlag, of url: URL) throws -> Bool {
        if flag == .excludedFromBackup { return try BackupExclusion.isExcluded(url) }
        let url = URL(filePath: PathFormat.posixPath(url))  // fresh URL: no cached values
        let values = try url.resourceValues(forKeys: [flag.key])
        switch flag {
        case .hidden: return values.isHidden ?? false
        case .extensionHidden: return values.hasHiddenExtension ?? false
        case .locked: return values.isUserImmutable ?? false
        case .excludedFromBackup: return values.isExcludedFromBackup ?? false
        }
    }

    public static func set(_ flag: FileFlag, to value: Bool, on url: URL) throws {
        if flag == .excludedFromBackup { return try BackupExclusion.set(value, on: url) }
        var url = URL(filePath: PathFormat.posixPath(url))
        var values = URLResourceValues()
        switch flag {
        case .hidden: values.isHidden = value
        case .extensionHidden: values.hasHiddenExtension = value
        case .locked: values.isUserImmutable = value
        case .excludedFromBackup: break
        }
        try url.setResourceValues(values)
    }

    /// Sets the flag on every item to the opposite of the first item’s current value, so a
    /// mixed selection ends up consistent. Returns the value that was set.
    @discardableResult
    public static func toggle(_ flag: FileFlag, on urls: [URL]) throws -> Bool {
        try toggleRecording(flag, on: urls).value
    }

    /// Toggles like `toggle`, and returns the journal entry that undoes it. A failure partway
    /// throws `PartialFailure` with what was changed so far.
    public static func toggleRecording(_ flag: FileFlag, on urls: [URL]) throws -> (value: Bool, entry: JournalEntry) {
        guard let first = urls.first else { return (false, JournalEntry(title: "", steps: [])) }
        let newValue = try !value(flag, of: first)
        let what = urls.count == 1 ? "“\(first.lastPathComponent)”" : "\(urls.count) Items"
        let title = "\(flag.verb(newValue)) \(what)"
        var steps: [UndoStep] = []
        for url in urls {
            let was = try value(flag, of: url)
            do {
                try set(flag, to: newValue, on: url)
            } catch {
                guard !steps.isEmpty else { throw error }
                throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
            }
            if was != newValue { steps.append(.flag(path: PathFormat.posixPath(url), flag: flag, was: was)) }
        }
        return (newValue, JournalEntry(title: title, steps: steps))
    }
}

/// Time Machine’s "sticky" exclusion: the extended attribute `tmutil addexclusion` writes.
///
/// Used instead of `URLResourceValues.isExcludedFromBackup`, which sometimes leaves the
/// attribute in place when asked to clear it (about 1 in 100 toggles in testing).
enum BackupExclusion {
    static let attribute = "com.apple.metadata:com_apple_backup_excludeItem"
    static let value = try! PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .binary, options: 0)

    static func isExcluded(_ url: URL) throws -> Bool {
        let path = PathFormat.posixPath(url)
        if getxattr(path, attribute, nil, 0, 0, 0) >= 0 { return true }
        if errno == ENOATTR { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func set(_ excluded: Bool, on url: URL) throws {
        let path = PathFormat.posixPath(url)
        let result = excluded
            ? value.withUnsafeBytes { setxattr(path, attribute, $0.baseAddress, $0.count, 0, 0) }
            : removexattr(path, attribute, 0)
        if result != 0, !(errno == ENOATTR && !excluded) {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

extension FileFlag {
    var key: URLResourceKey {
        switch self {
        case .hidden: .isHiddenKey
        case .extensionHidden: .hasHiddenExtensionKey
        case .locked: .isUserImmutableKey
        case .excludedFromBackup: .isExcludedFromBackupKey
        }
    }
}
