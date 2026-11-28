import Foundation

/// Dates and POSIX permissions: reading, planned changes, applying with a journal, restoring.
public enum FileAttributes {
    public struct Info: Equatable, Sendable {
        public var url: URL
        public var created: Date?
        public var modified: Date?
        public var accessed: Date?
        /// When the item arrived in its folder (Finder’s "Date Added").
        public var added: Date?
        public var permissions: Int
        public var owner: String
        public var group: String
        public var isDirectory: Bool
        public var isOwnedByCurrentUser: Bool
    }

    public static func read(_ url: URL, fileManager: FileManager = .default) throws -> Info {
        let url = URL(filePath: PathFormat.posixPath(url))
        let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey,
                                                      .contentAccessDateKey, .addedToDirectoryDateKey, .isDirectoryKey])
        let attributes = try fileManager.attributesOfItem(atPath: url.path(percentEncoded: false))
        let ownerID = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        return Info(url: url, created: values.creationDate, modified: values.contentModificationDate,
                    accessed: values.contentAccessDate, added: values.addedToDirectoryDate,
                    permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0,
                    owner: attributes[.ownerAccountName] as? String ?? ownerID.map(String.init) ?? "?",
                    group: attributes[.groupOwnerAccountName] as? String ?? "?",
                    isDirectory: values.isDirectory ?? false,
                    isOwnedByCurrentUser: ownerID == getuid())
    }

    /// Reads every selected item in order. A missing or unreadable item fails the selection.
    public static func readSelection(_ urls: [URL], fileManager: FileManager = .default,
                                     isCancelled: () -> Bool = { false }) throws -> [Info] {
        try urls.map { url in
            if isCancelled() { throw CancellationError() }
            try Task.checkCancellation()
            do {
                return try read(url, fileManager: fileManager)
            } catch {
                let failure = error as NSError
                var details = failure.userInfo
                details[NSLocalizedDescriptionKey] = "Couldn’t read “\(url.lastPathComponent)”. \(failure.localizedDescription)"
                throw NSError(domain: failure.domain, code: failure.code, userInfo: details)
            }
        }
    }

    /// Puts back whatever `saved` recorded; nil fields are left alone.
    public static func restore(_ saved: SavedAttributes, on url: URL, fileManager: FileManager = .default) throws {
        var url = URL(filePath: PathFormat.posixPath(url))
        if let permissions = saved.permissions {
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path(percentEncoded: false))
        }
        var values = URLResourceValues()
        values.creationDate = saved.created
        values.contentModificationDate = saved.modified
        values.contentAccessDate = saved.accessed
        if saved.created != nil || saved.modified != nil || saved.accessed != nil {
            try url.setResourceValues(values)
        }
        if let added = saved.added { try setDateAdded(added, on: url) }
    }

    /// Finder’s "Date Added", through `setattrlist(ATTR_CMN_ADDEDTIME)`.
    static func setDateAdded(_ date: Date, on url: URL) throws {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        // Split the reference-date seconds (what Date stores) before shifting to the Unix
        // epoch, so a date read from the file system writes back to the same nanosecond.
        let reference = date.timeIntervalSinceReferenceDate
        let whole = reference.rounded(.down)
        var nanoseconds = Int(((reference - whole) * 1e9).rounded())
        var seconds = Int(whole) + Int(Date.timeIntervalBetween1970AndReferenceDate)
        if nanoseconds >= 1_000_000_000 { seconds += 1; nanoseconds -= 1_000_000_000 }
        var time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
        if setattrlist(url.path(percentEncoded: false), &list, &time, MemoryLayout<timespec>.size, 0) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Dates

    /// New dates for every item; nil leaves that date unchanged.
    public struct DateChange: Equatable, Sendable {
        public var created: Date?
        public var modified: Date?
        public var accessed: Date?
        public var added: Date?

        public init(created: Date? = nil, modified: Date? = nil, accessed: Date? = nil, added: Date? = nil) {
            self.created = created
            self.modified = modified
            self.accessed = accessed
            self.added = added
        }

        /// "Touch": modification and access dates set to `now`.
        public static func touch(_ now: Date = Date()) -> DateChange { DateChange(modified: now, accessed: now) }

        public var isEmpty: Bool { created == nil && modified == nil && accessed == nil && added == nil }
    }

    @discardableResult
    public static func setDates(_ change: DateChange, on urls: [URL], fileManager: FileManager = .default) throws -> JournalEntry {
        // Make sure every selected item can be read before writing any dates.
        let infos = try readSelection(urls, fileManager: fileManager)
        var steps: [UndoStep] = []
        for before in infos {
            var target = before.url
            var values = URLResourceValues()
            values.creationDate = change.created
            values.contentModificationDate = change.modified
            values.contentAccessDate = change.accessed
            // Record first, so a failure partway still undoes what changed.
            steps.append(.attributes(path: target.path(percentEncoded: false),
                                     saved: SavedAttributes(created: before.created, modified: before.modified,
                                                            accessed: before.accessed, added: before.added)))
            do {
                if change.created != nil || change.modified != nil || change.accessed != nil {
                    try target.setResourceValues(values)
                }
                if let added = change.added { try setDateAdded(added, on: target) }
            } catch {
                throw PartialFailure(entry: JournalEntry(title: dateTitle(urls), steps: steps), underlying: error)
            }
        }
        return JournalEntry(title: dateTitle(urls), steps: steps)
    }

    private static func dateTitle(_ urls: [URL]) -> String {
        urls.count == 1 ? "Change Dates of \(urls[0].lastPathComponent)" : "Change Dates of \(urls.count) Items"
    }

    // MARK: Permissions

    public enum SecurityAccess: Equatable, Sendable {
        case ordinary
        case administrator
        case unavailable(String)

        public var blockingReason: String? {
            switch self {
            case let .unavailable(reason): reason
            case .administrator where Edition.isAppStore: Admin.appStoreRefusal
            default: nil
            }
        }

        public static func required(by items: some Sequence<Self>) -> Self {
            var result = Self.ordinary
            for item in items {
                switch item {
                case .ordinary: continue
                case .administrator: result = item
                case .unavailable: return item
                }
            }
            return result
        }
    }

    /// A preflight for writing permission metadata, independent of data access and ownership.
    /// The actual write still checks filesystem and sandbox policy.
    public static func securityAccess(on url: URL, followSymbolicLink: Bool = false) -> SecurityAccess {
        let path = PathFormat.posixPath(url)
        var info = stat()
        let status = followSymbolicLink ? stat(path, &info) : lstat(path, &info)
        guard status == 0 else { return .ordinary }
        let name = url.lastPathComponent
        if info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 {
            return .unavailable("“\(name)” is locked. Unlock it before changing permissions.")
        }
        if info.st_flags & UInt32(UF_APPEND | SF_APPEND) != 0 {
            return .unavailable("“\(name)” is append-only. Clear that flag before changing permissions.")
        }
        let flags = followSymbolicLink ? AT_EACCESS : AT_EACCESS | AT_SYMLINK_NOFOLLOW
        if faccessat(AT_FDCWD, path, _WPERM_OK, flags) == 0 { return .ordinary }
        switch errno {
        case EACCES, EPERM: return .administrator
        case EROFS: return .unavailable("“\(name)” is on a read-only volume.")
        default: return .ordinary
        }
    }

    /// Bits a permissions change sets. With `recursive`, the same mode goes to everything
    /// inside folders, except that files only keep execute bits if they already had one
    /// (like chmod’s `X`), so documents don’t become executable.
    public struct PermissionChange: Equatable, Sendable {
        public var mode: Int
        public var recursive: Bool

        public init(mode: Int, recursive: Bool = false) {
            self.mode = mode & 0o7777
            self.recursive = recursive
        }

        func mode(for info: Info, isTopLevel: Bool) -> Int {
            if info.isDirectory || isTopLevel { return mode }
            let executable = info.permissions & 0o111 != 0
            return executable ? mode : mode & ~0o111
        }

        public func requiredAccess(for info: Info, isTopLevel: Bool = true, owner: String?, group: String?,
                                   checking access: @autoclosure () -> SecurityAccess) -> SecurityAccess {
            let changesOwnerOrGroup = owner.map { $0 != info.owner } == true || group.map { $0 != info.group } == true
            guard changesOwnerOrGroup || mode(for: info, isTopLevel: isTopLevel) != info.permissions else {
                return .ordinary
            }
            let currentAccess = access()
            return changesOwnerOrGroup && currentAccess == .ordinary ? .administrator : currentAccess
        }
    }

    /// Recheck every affected item before choosing whether the current request needs authorization.
    public static func permissionAccess(_ change: PermissionChange, owner: String?, group: String?,
                                        on urls: [URL], isCancelled: @escaping () -> Bool = { false }) throws -> SecurityAccess {
        let targets = try permissionTargets(change, on: urls, isCancelled: isCancelled)
        let infos = try readSelection(targets.map(\.url), isCancelled: isCancelled)
        let pending = zip(targets, infos).lazy.prefix { _ in !isCancelled() }
        let access = SecurityAccess.required(by: pending.map { target, info in
            change.requiredAccess(for: info, isTopLevel: target.isTopLevel, owner: owner, group: group,
                                  checking: securityAccess(on: info.url, followSymbolicLink: true))
        })
        if isCancelled() { throw CancellationError() }
        return access
    }

    /// Every item the change touches: the items themselves, plus their contents if recursive.
    public static func permissionTargets(_ change: PermissionChange, on urls: [URL],
                                         fileManager: FileManager = .default,
                                         isCancelled: () -> Bool = { false }) throws -> [(url: URL, isTopLevel: Bool)] {
        var targets: [(URL, Bool)] = []
        for url in urls {
            if isCancelled() { throw CancellationError() }
            let item = URL(filePath: PathFormat.posixPath(url))
            targets.append((item, true))
            guard change.recursive, (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let enumerator = fileManager.enumerator(at: item, includingPropertiesForKeys: nil) else { continue }
            while true {
                if isCancelled() { throw CancellationError() }
                guard let child = enumerator.nextObject() as? URL else { break }
                targets.append((child, false))
            }
        }
        return targets
    }

    @discardableResult
    /// Stop (`isCancelled`, checked before each item) ends it there; what was changed is
    /// returned in a `PartialFailure`, so it can be undone.
    public static func setPermissions(_ change: PermissionChange, on urls: [URL],
                                      fileManager: FileManager = .default,
                                      isCancelled: () -> Bool = { false }) throws -> JournalEntry {
        let title = urls.count == 1 ? "Change Permissions of \(urls[0].lastPathComponent)"
            : "Change Permissions of \(urls.count) Items"
        var steps: [UndoStep] = []
        let targets = try permissionTargets(change, on: urls, fileManager: fileManager, isCancelled: isCancelled)
        for (url, isTopLevel) in targets {
            do {
                if isCancelled() { throw CancellationError() }
                let before = try read(url, fileManager: fileManager)
                let newMode = change.mode(for: before, isTopLevel: isTopLevel)
                guard newMode != before.permissions else { continue }
                let path = before.url.path(percentEncoded: false)
                try fileManager.setAttributes([.posixPermissions: newMode], ofItemAtPath: path)
                steps.append(.attributes(path: path, saved: SavedAttributes(permissions: before.permissions)))
            } catch {
                throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
            }
        }
        return JournalEntry(title: title, steps: steps)
    }

    /// `rwxr-x---` style, with s/S and t/T for the special bits, like `ls -l`.
    public static func symbolic(_ mode: Int) -> String {
        func triad(_ shift: Int, special: Bool, specialChar: Character) -> String {
            let bits = (mode >> shift) & 0o7
            let r = bits & 4 != 0 ? "r" : "-"
            let w = bits & 2 != 0 ? "w" : "-"
            let executable = bits & 1 != 0
            let x: Character = special ? (executable ? specialChar : Character(specialChar.uppercased())) : (executable ? "x" : "-")
            return r + w + String(x)
        }
        return triad(6, special: mode & 0o4000 != 0, specialChar: "s")
            + triad(3, special: mode & 0o2000 != 0, specialChar: "s")
            + triad(0, special: mode & 0o1000 != 0, specialChar: "t")
    }

    /// Parses "755", "0755" or "4755"; nil if it isn’t octal or is out of range.
    public static func parseOctal(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard (1...4).contains(trimmed.count), let value = Int(trimmed, radix: 8), value <= 0o7777 else { return nil }
        return value
    }
}

/// An operation that stopped partway. `entry` records what was done, so it can be undone.
public struct PartialFailure: Error, Sendable {
    public var entry: JournalEntry
    public var underlying: any Error
    /// The work a transfer still has to do, including any published copy awaiting source removal.
    public let transferRetry: TransferPlan?

    public init(entry: JournalEntry, underlying: any Error, transferRetry: TransferPlan? = nil) {
        self.entry = entry
        self.underlying = underlying
        self.transferRetry = transferRetry
    }

    public var message: String { (underlying as NSError).localizedDescription }
}
