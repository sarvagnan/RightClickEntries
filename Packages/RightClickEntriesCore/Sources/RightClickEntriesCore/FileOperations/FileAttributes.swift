import Darwin
import Dispatch
import Foundation
import Synchronization

/// Thread-safe cached POSIX uid/gid/name resolution backed by `getpwuid_r`/`getgrgid_r`/`getpwnam_r`/`getgrnam_r`.
enum POSIXIdentityCache {
    private static let userNames = Mutex<[uid_t: String?]>([:])
    private static let groupNames = Mutex<[gid_t: String?]>([:])

    static func userName(for uid: uid_t) -> String? {
        if let cached = userNames.withLock({ $0[uid] }) {
            return cached
        }
        let resolved = lookupUserName(uid)
        userNames.withLock { $0[uid] = resolved }
        return resolved
    }

    static func groupName(for gid: gid_t) -> String? {
        if let cached = groupNames.withLock({ $0[gid] }) {
            return cached
        }
        let resolved = lookupGroupName(gid)
        groupNames.withLock { $0[gid] = resolved }
        return resolved
    }

    static func userID(for name: String) -> uid_t? {
        var bufferSize = 4096
        while bufferSize <= 65_536 {
            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let status = getpwnam_r(name, &pwd, &buffer, bufferSize, &result)
            if status == 0 {
                return result != nil ? pwd.pw_uid : nil
            }
            guard status == ERANGE else { return nil }
            bufferSize *= 2
        }
        return nil
    }

    static func groupID(for name: String) -> gid_t? {
        var bufferSize = 4096
        while bufferSize <= 65_536 {
            var grp = group()
            var result: UnsafeMutablePointer<group>?
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let status = getgrnam_r(name, &grp, &buffer, bufferSize, &result)
            if status == 0 {
                return result != nil ? grp.gr_gid : nil
            }
            guard status == ERANGE else { return nil }
            bufferSize *= 2
        }
        return nil
    }

    private static func lookupUserName(_ uid: uid_t) -> String? {
        var bufferSize = 4096
        while bufferSize <= 65_536 {
            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let (status, name): (Int32, String?) = buffer.withUnsafeMutableBufferPointer { raw in
                let code = getpwuid_r(uid, &pwd, raw.baseAddress, raw.count, &result)
                guard code == 0 else { return (code, nil) }
                guard result != nil, let namePtr = pwd.pw_name else { return (0, nil) }
                return (0, String(cString: namePtr))
            }
            if status == 0 { return name }
            guard status == ERANGE else { return nil }
            bufferSize *= 2
        }
        return nil
    }

    private static func lookupGroupName(_ gid: gid_t) -> String? {
        var bufferSize = 4096
        while bufferSize <= 65_536 {
            var grp = group()
            var result: UnsafeMutablePointer<group>?
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let (status, name): (Int32, String?) = buffer.withUnsafeMutableBufferPointer { raw in
                let code = getgrgid_r(gid, &grp, raw.baseAddress, raw.count, &result)
                guard code == 0 else { return (code, nil) }
                guard result != nil, let namePtr = grp.gr_name else { return (0, nil) }
                return (0, String(cString: namePtr))
            }
            if status == 0 { return name }
            guard status == ERANGE else { return nil }
            bufferSize *= 2
        }
        return nil
    }
}

/// Bounded synchronous parallel worker helper for large batches.
enum ParallelWork {
    static let maxWorkers = 8

    static func workerCount(for itemCount: Int) -> Int {
        min(max(1, ProcessInfo.processInfo.activeProcessorCount), maxWorkers, itemCount)
    }

    static func runChunks(count: Int, body: @Sendable (Int, Range<Int>) -> Void) {
        let workers = workerCount(for: count)
        guard workers > 1 else {
            body(0, 0..<count)
            return
        }
        let chunkSize = (count + workers - 1) / workers
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = worker * chunkSize
            guard start < count else { return }
            let end = min(start + chunkSize, count)
            body(worker, start..<end)
        }
    }
}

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
                throw readError(error, name: url.lastPathComponent)
            }
        }
    }

    private static func readError(_ error: any Error, name: String) -> NSError {
        let failure = error as NSError
        var details = failure.userInfo
        details[NSLocalizedDescriptionKey] = "Couldn’t read “\(name)”. \(failure.localizedDescription)"
        return NSError(domain: failure.domain, code: failure.code, userInfo: details)
    }

    /// Permissions as `chmod` and `chown` see them: the mode, owner and group of what a
    /// symbolic link points to (the link's own when it's dangling). `isDirectory` is the
    /// item's own, so a link to a folder isn't one and its contents aren't changed.
    static func readPermissions(_ url: URL, fileManager: FileManager) throws -> Info {
        let url = URL(filePath: PathFormat.posixPath(url))
        let path = url.path(percentEncoded: false)
        let item = try fileManager.attributesOfItem(atPath: path)
        var attributes = item
        if item[.type] as? FileAttributeType == .typeSymbolicLink,
           let target = try? fileManager.attributesOfItem(atPath: url.resolvingSymlinksInPath().path(percentEncoded: false)) {
            attributes = target
        }
        let ownerID = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        return Info(url: url, created: nil, modified: nil, accessed: nil, added: nil,
                    permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0,
                    owner: attributes[.ownerAccountName] as? String ?? ownerID.map(String.init) ?? "?",
                    group: attributes[.groupOwnerAccountName] as? String ?? "?",
                    isDirectory: item[.type] as? FileAttributeType == .typeDirectory,
                    isOwnedByCurrentUser: ownerID == getuid())
    }

    /// Reads permissions (no dates) for every selected item in order, like `readSelection`.
    public static func readPermissionsSelection(_ urls: [URL], fileManager: FileManager = .default,
                                                isCancelled: () -> Bool = { false }) throws -> [Info] {
        try urls.map { url in
            if isCancelled() { throw CancellationError() }
            try Task.checkCancellation()
            do {
                return try readPermissions(url, fileManager: fileManager)
            } catch {
                throw readError(error, name: url.lastPathComponent)
            }
        }
    }

    /// The mode `chmod` would change.
    public static func readPermissionMode(_ url: URL, fileManager: FileManager = .default) throws -> Int {
        try readPermissions(url, fileManager: fileManager).permissions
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
        // The link itself, like the other dates.
        if setattrlist(url.path(percentEncoded: false), &list, &time, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) != 0 {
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
        let infos = try readPermissionsSelection(targets.map(\.url), isCancelled: isCancelled)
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
                let before = try readPermissions(url, fileManager: fileManager)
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

    /// The same permissions in words, for VoiceOver: "Owner can read and write; group can read;
    /// everyone else has no access".
    public static func spoken(_ mode: Int) -> String {
        func access(_ who: String, _ shift: Int) -> String {
            let verbs = [(4, "read"), (2, "write"), (1, "run")].filter { (mode >> shift) & $0.0 != 0 }.map(\.1)
            return switch verbs.count {
            case 0: "\(who) has no access"
            case 1: "\(who) can \(verbs[0])"
            case 2: "\(who) can \(verbs[0]) and \(verbs[1])"
            default: "\(who) can \(verbs[0]), \(verbs[1]) and \(verbs[2])"
            }
        }
        let special = [(0o4000, "set user ID"), (0o2000, "set group ID"), (0o1000, "sticky")]
            .filter { mode & $0.0 != 0 }.map(\.1)
        return ([access("Owner", 6), access("group", 3), access("everyone else", 0)] + special).joined(separator: "; ")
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

    public init(entry: JournalEntry, underlying: any Error) {
        self.entry = entry
        self.underlying = underlying
    }

    public var message: String { (underlying as NSError).localizedDescription }
}
