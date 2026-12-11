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

/// Serializes a non-Sendable cancellation closure across synchronous worker threads.
final class CancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let check: () -> Bool

    init(_ check: @escaping () -> Bool) {
        self.check = check
    }

    func isCancelled() -> Bool {
        lock.withLock {
            if !cancelled, check() { cancelled = true }
            return cancelled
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

    static func timespec(from date: Date) -> Darwin.timespec {
        // Split the reference-date seconds (what Date stores) before shifting to the Unix
        // epoch, so a date read from the file system writes back to the same nanosecond.
        let reference = date.timeIntervalSinceReferenceDate
        let whole = reference.rounded(.down)
        var nanoseconds = Int(((reference - whole) * 1e9).rounded())
        var seconds = Int(whole) + Int(Date.timeIntervalBetween1970AndReferenceDate)
        if nanoseconds >= 1_000_000_000 { seconds += 1; nanoseconds -= 1_000_000_000 }
        return Darwin.timespec(tv_sec: seconds, tv_nsec: nanoseconds)
    }

    static func date(from ts: Darwin.timespec) -> Date {
        let refSeconds = Double(ts.tv_sec - Int(Date.timeIntervalBetween1970AndReferenceDate))
        return Date(timeIntervalSinceReferenceDate: refSeconds + Double(ts.tv_nsec) / 1e9)
    }

    static func fastPosixPath(_ url: URL) -> String {
        let raw = url.path(percentEncoded: false)
        let utf8 = raw.utf8
        if utf8.first == 0x2F, !raw.contains("//"), !raw.contains("/.") {
            if utf8.count > 1, utf8.last == 0x2F {
                return String(raw.dropLast())
            }
            return raw
        }
        return PathFormat.posixPath(url)
    }

    public static func read(_ url: URL, fileManager: FileManager = .default) throws -> Info {
        let path = fastPosixPath(url)
        let normalized = URL(filePath: path)
        if fileManager === FileManager.default {
            return try readFast(path: path, url: normalized, currentUID: getuid())
        }
        return try readFallback(url: normalized, path: path, fileManager: fileManager)
    }

    private static func readFallback(url: URL, path: String, fileManager: FileManager) throws -> Info {
        let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey,
                                                      .contentAccessDateKey, .addedToDirectoryDateKey, .isDirectoryKey])
        let attributes = try fileManager.attributesOfItem(atPath: path)
        let ownerID = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        return Info(url: url, created: values.creationDate, modified: values.contentModificationDate,
                    accessed: values.contentAccessDate, added: values.addedToDirectoryDate,
                    permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0,
                    owner: attributes[.ownerAccountName] as? String ?? ownerID.map(String.init) ?? "?",
                    group: attributes[.groupOwnerAccountName] as? String ?? "?",
                    isDirectory: values.isDirectory ?? false,
                    isOwnedByCurrentUser: ownerID == getuid())
    }

    private static let readCommonAttrs: attrgroup_t = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        | attrgroup_t(ATTR_CMN_OBJTYPE)
        | attrgroup_t(ATTR_CMN_CRTIME)
        | attrgroup_t(ATTR_CMN_MODTIME)
        | attrgroup_t(ATTR_CMN_ACCTIME)
        | attrgroup_t(ATTR_CMN_OWNERID)
        | attrgroup_t(ATTR_CMN_GRPID)
        | attrgroup_t(ATTR_CMN_ACCESSMASK)
        | attrgroup_t(ATTR_CMN_ADDEDTIME)

    private static func readFast(path: String, url: URL, currentUID: uid_t) throws -> Info {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = readCommonAttrs

        let parsed: (
            isDirectory: Bool, created: Date?, modified: Date?, accessed: Date?,
            added: Date?, ownerID: uid_t?, groupID: gid_t?, permissions: Int
        )? = try withUnsafeTemporaryAllocation(byteCount: 128, alignment: 4) { raw in
            let status = getattrlist(path, &list, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW))
            if status != 0 {
                let code = errno
                if code == ENOTSUP || code == EINVAL { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            var offset = 0
            let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            offset += MemoryLayout<UInt32>.size
            guard length >= offset + MemoryLayout<attribute_set_t>.size else {
                throw POSIXError(.EIO)
            }
            let returned = raw.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
            offset += MemoryLayout<attribute_set_t>.size
            let flags = returned.commonattr

            var isDirectory = false
            if flags & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                let objType = raw.loadUnaligned(fromByteOffset: offset, as: fsobj_type_t.self)
                offset += MemoryLayout<fsobj_type_t>.size
                isDirectory = objType == VDIR.rawValue
            }
            var created: Date?
            if flags & attrgroup_t(ATTR_CMN_CRTIME) != 0 {
                let ts = raw.loadUnaligned(fromByteOffset: offset, as: Darwin.timespec.self)
                offset += MemoryLayout<Darwin.timespec>.size
                created = date(from: ts)
            }
            var modified: Date?
            if flags & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                let ts = raw.loadUnaligned(fromByteOffset: offset, as: Darwin.timespec.self)
                offset += MemoryLayout<Darwin.timespec>.size
                modified = date(from: ts)
            }
            var accessed: Date?
            if flags & attrgroup_t(ATTR_CMN_ACCTIME) != 0 {
                let ts = raw.loadUnaligned(fromByteOffset: offset, as: Darwin.timespec.self)
                offset += MemoryLayout<Darwin.timespec>.size
                accessed = date(from: ts)
            }
            var ownerID: uid_t?
            if flags & attrgroup_t(ATTR_CMN_OWNERID) != 0 {
                ownerID = raw.loadUnaligned(fromByteOffset: offset, as: uid_t.self)
                offset += MemoryLayout<uid_t>.size
            }
            var groupID: gid_t?
            if flags & attrgroup_t(ATTR_CMN_GRPID) != 0 {
                groupID = raw.loadUnaligned(fromByteOffset: offset, as: gid_t.self)
                offset += MemoryLayout<gid_t>.size
            }
            var permissions = 0
            if flags & attrgroup_t(ATTR_CMN_ACCESSMASK) != 0 {
                let mask = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                offset += MemoryLayout<UInt32>.size
                permissions = Int(mask & 0o7777)
            }
            var added: Date?
            if flags & attrgroup_t(ATTR_CMN_ADDEDTIME) != 0 {
                let ts = raw.loadUnaligned(fromByteOffset: offset, as: Darwin.timespec.self)
                offset += MemoryLayout<Darwin.timespec>.size
                if ts.tv_sec != 0 || ts.tv_nsec != 0 {
                    added = date(from: ts)
                }
            }
            return (isDirectory, created, modified, accessed, added, ownerID, groupID, permissions)
        }

        guard let parsed else {
            return try readFallback(url: url, path: path, fileManager: .default)
        }
        let owner = parsed.ownerID.map { POSIXIdentityCache.userName(for: $0) ?? String($0) } ?? "?"
        let group = parsed.groupID.flatMap { POSIXIdentityCache.groupName(for: $0) } ?? "?"
        return Info(url: url, created: parsed.created, modified: parsed.modified, accessed: parsed.accessed,
                    added: parsed.added, permissions: parsed.permissions, owner: owner, group: group,
                    isDirectory: parsed.isDirectory, isOwnedByCurrentUser: parsed.ownerID == currentUID)
    }

    private static func wrapReadError(_ error: any Error, name: String) -> NSError {
        let failure = error as NSError
        var details = failure.userInfo
        details[NSLocalizedDescriptionKey] = "Couldn’t read “\(name)”. \(failure.localizedDescription)"
        return NSError(domain: failure.domain, code: failure.code, userInfo: details)
    }

    /// Reads every selected item in order. A missing or unreadable item fails the selection.
    public static func readSelection(_ urls: [URL], fileManager: FileManager = .default,
                                     isCancelled: () -> Bool = { false }) throws -> [Info] {
        guard urls.count > 16, fileManager === FileManager.default else {
            return try urls.map { url in
                if isCancelled() { throw CancellationError() }
                try Task.checkCancellation()
                do {
                    return try read(url, fileManager: fileManager)
                } catch {
                    throw wrapReadError(error, name: url.lastPathComponent)
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        try Task.checkCancellation()

        let currentUID = getuid()
        let workers = ParallelWork.workerCount(for: urls.count)
        let results = Mutex<[[Info]]>(Array(repeating: [], count: workers))
        let failure = Mutex<(cancelled: Bool, firstError: (index: Int, error: any Error)?)>((false, nil))

        withoutActuallyEscaping(isCancelled) { escapingCancel in
            let cancelGate = CancelGate(escapingCancel)
            ParallelWork.runChunks(count: urls.count) { worker, range in
                var local: [Info] = []
                local.reserveCapacity(range.count)
                for index in range {
                    if cancelGate.isCancelled() {
                        failure.withLock { $0.cancelled = true }
                        return
                    }
                    let shouldStop = failure.withLock { state in
                        if state.cancelled { return true }
                        if let existing = state.firstError, index >= existing.index { return true }
                        return false
                    }
                    if shouldStop { return }
                    let url = urls[index]
                    let path = fastPosixPath(url)
                    do {
                        local.append(try readFast(path: path, url: URL(filePath: path), currentUID: currentUID))
                    } catch {
                        let wrapped = wrapReadError(error, name: url.lastPathComponent)
                        failure.withLock { state in
                            if state.firstError == nil || index < state.firstError!.index {
                                state.firstError = (index, wrapped)
                            }
                        }
                        return
                    }
                }
                results.withLock { $0[worker] = local }
            }
        }

        let outcome = failure.withLock { $0 }
        if outcome.cancelled { throw CancellationError() }
        try Task.checkCancellation()
        if let firstError = outcome.firstError { throw firstError.error }

        var combined: [Info] = []
        combined.reserveCapacity(urls.count)
        results.withLock { slices in
            for slice in slices { combined.append(contentsOf: slice) }
        }
        return combined
    }

    /// Lightweight selection reader for permissions/ownership only (skips reading all 4 dates).
    public static func readPermissionsSelection(_ urls: [URL], fileManager: FileManager = .default,
                                                isCancelled: () -> Bool = { false }) throws -> [Info] {
        guard fileManager === FileManager.default else {
            return try urls.map { url in
                if isCancelled() { throw CancellationError() }
                try Task.checkCancellation()
                do {
                    return try readPermissions(url, fileManager: fileManager)
                } catch {
                    throw wrapReadError(error, name: url.lastPathComponent)
                }
            }
        }
        let currentUID = getuid()
        guard urls.count > 16 else {
            return try urls.map { url in
                if isCancelled() { throw CancellationError() }
                try Task.checkCancellation()
                let path = fastPosixPath(url)
                do {
                    return try readPermissionsFast(path: path, url: URL(filePath: path), currentUID: currentUID)
                } catch {
                    throw wrapReadError(error, name: url.lastPathComponent)
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        try Task.checkCancellation()

        let workers = ParallelWork.workerCount(for: urls.count)
        let results = Mutex<[[Info]]>(Array(repeating: [], count: workers))
        let failure = Mutex<(cancelled: Bool, firstError: (index: Int, error: any Error)?)>((false, nil))

        withoutActuallyEscaping(isCancelled) { escapingCancel in
            let cancelGate = CancelGate(escapingCancel)
            ParallelWork.runChunks(count: urls.count) { worker, range in
                var local: [Info] = []
                local.reserveCapacity(range.count)
                for index in range {
                    if cancelGate.isCancelled() {
                        failure.withLock { $0.cancelled = true }
                        return
                    }
                    let shouldStop = failure.withLock { state in
                        if state.cancelled { return true }
                        if let existing = state.firstError, index >= existing.index { return true }
                        return false
                    }
                    if shouldStop { return }
                    let url = urls[index]
                    let path = fastPosixPath(url)
                    do {
                        local.append(try readPermissionsFast(path: path, url: URL(filePath: path), currentUID: currentUID))
                    } catch {
                        let wrapped = wrapReadError(error, name: url.lastPathComponent)
                        failure.withLock { state in
                            if state.firstError == nil || index < state.firstError!.index {
                                state.firstError = (index, wrapped)
                            }
                        }
                        return
                    }
                }
                results.withLock { $0[worker] = local }
            }
        }

        let outcome = failure.withLock { $0 }
        if outcome.cancelled { throw CancellationError() }
        try Task.checkCancellation()
        if let firstError = outcome.firstError { throw firstError.error }

        var combined: [Info] = []
        combined.reserveCapacity(urls.count)
        results.withLock { slices in
            for slice in slices { combined.append(contentsOf: slice) }
        }
        return combined
    }

    private static func attributesFollowingSymlink(at path: String, fileManager: FileManager) throws -> [FileAttributeKey: Any] {
        let resolved = URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
        if let attrs = try? fileManager.attributesOfItem(atPath: resolved) {
            return attrs
        }
        return try fileManager.attributesOfItem(atPath: path)
    }

    private static func readPermissions(_ url: URL, fileManager: FileManager) throws -> Info {
        let path = PathFormat.posixPath(url)
        let normalized = URL(filePath: path)
        let attributes = try attributesFollowingSymlink(at: path, fileManager: fileManager)
        let ownerID = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        let type = attributes[.type] as? FileAttributeType
        return Info(url: normalized, created: nil, modified: nil, accessed: nil, added: nil,
                    permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0,
                    owner: attributes[.ownerAccountName] as? String ?? ownerID.map(String.init) ?? "?",
                    group: attributes[.groupOwnerAccountName] as? String ?? "?",
                    isDirectory: type == .typeDirectory,
                    isOwnedByCurrentUser: ownerID == getuid())
    }

    /// Reads the POSIX permission mode following symlinks (matching `chmod`), with an `lstat`
    /// fallback for dangling links.
    public static func readPermissionMode(_ url: URL, fileManager: FileManager = .default) throws -> Int {
        let path = fastPosixPath(url)
        if fileManager === FileManager.default {
            var st = stat()
            if stat(path, &st) != 0, lstat(path, &st) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return Int(st.st_mode & 0o7777)
        }
        let attributes = try attributesFollowingSymlink(at: path, fileManager: fileManager)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    private static func readPermissionsFast(path: String, url: URL, currentUID: uid_t) throws -> Info {
        var st = stat()
        // Follow symlinks so the permissions editor and snapshots match `chmod`, falling back
        // to `lstat` for dangling symlinks.
        if stat(path, &st) != 0, lstat(path, &st) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let owner = POSIXIdentityCache.userName(for: st.st_uid) ?? String(st.st_uid)
        let group = POSIXIdentityCache.groupName(for: st.st_gid) ?? "?"
        return Info(url: url, created: nil, modified: nil, accessed: nil, added: nil,
                    permissions: Int(st.st_mode & 0o7777), owner: owner, group: group,
                    isDirectory: (st.st_mode & S_IFMT) == S_IFDIR,
                    isOwnedByCurrentUser: st.st_uid == currentUID)
    }

    /// Packs attributes in canonical `attrlist` ascending bit order for a single `setattrlist` call.
    private struct PackedAttributes: Sendable {
        var commonattr: attrgroup_t
        var bytes: [UInt8]

        init(created: Date?, modified: Date?, accessed: Date?, permissions: Int?, added: Date?) {
            var attrs: attrgroup_t = 0
            var buffer: [UInt8] = []
            buffer.reserveCapacity(68)
            func append<T>(_ value: T) {
                var copy = value
                withUnsafeBytes(of: &copy) { buffer.append(contentsOf: $0) }
            }
            if let created {
                attrs |= attrgroup_t(ATTR_CMN_CRTIME)
                append(FileAttributes.timespec(from: created))
            }
            if let modified {
                attrs |= attrgroup_t(ATTR_CMN_MODTIME)
                append(FileAttributes.timespec(from: modified))
            }
            if let accessed {
                attrs |= attrgroup_t(ATTR_CMN_ACCTIME)
                append(FileAttributes.timespec(from: accessed))
            }
            if let permissions {
                attrs |= attrgroup_t(ATTR_CMN_ACCESSMASK)
                append(UInt32(permissions & 0o7777))
            }
            if let added {
                attrs |= attrgroup_t(ATTR_CMN_ADDEDTIME)
                append(FileAttributes.timespec(from: added))
            }
            self.commonattr = attrs
            self.bytes = buffer
        }

        var isEmpty: Bool { commonattr == 0 }

        func apply(to path: String, followSymbolicLink: Bool = false) throws {
            guard !isEmpty else { return }
            var list = attrlist()
            list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            list.commonattr = commonattr
            var buffer = bytes
            let options: UInt32 = followSymbolicLink ? 0 : UInt32(FSOPT_NOFOLLOW)
            let status = buffer.withUnsafeMutableBytes { raw in
                setattrlist(path, &list, raw.baseAddress, raw.count, options)
            }
            if status != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Puts back whatever `saved` recorded; nil fields are left alone.
    public static func restore(_ saved: SavedAttributes, on url: URL, fileManager: FileManager = .default) throws {
        let path = fastPosixPath(url)
        if fileManager === FileManager.default {
            if let permissions = saved.permissions {
                // Permissions follow symlinks (matching `setPermissions` / `chmod`).
                if chmod(path, mode_t(permissions)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            let packedDates = PackedAttributes(created: saved.created, modified: saved.modified, accessed: saved.accessed,
                                               permissions: nil, added: saved.added)
            if packedDates.isEmpty { return }
            do {
                // Dates use FSOPT_NOFOLLOW (matching `readFast` snapshot and `setDates`).
                try packedDates.apply(to: path, followSymbolicLink: false)
                return
            } catch let error as POSIXError where error.code == .ENOTSUP || error.code == .EINVAL {
                // Fall back to individual attribute writes on filesystems that don't support combined setattrlist.
            }
        }
        var target = URL(filePath: path)
        if fileManager !== FileManager.default, let permissions = saved.permissions {
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        }
        var values = URLResourceValues()
        values.creationDate = saved.created
        values.contentModificationDate = saved.modified
        values.contentAccessDate = saved.accessed
        if saved.created != nil || saved.modified != nil || saved.accessed != nil {
            try target.setResourceValues(values)
        }
        if let added = saved.added { try setDateAdded(added, on: target) }
    }

    /// Finder’s "Date Added", through `setattrlist(ATTR_CMN_ADDEDTIME)`.
    static func setDateAdded(_ date: Date, on url: URL) throws {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        var time = timespec(from: date)
        if setattrlist(url.path(percentEncoded: false), &list, &time, MemoryLayout<Darwin.timespec>.size, UInt32(FSOPT_NOFOLLOW)) != 0 {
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

    private static func applyDates(_ change: DateChange, packed: PackedAttributes, to path: String, url: URL) throws {
        guard !packed.isEmpty else { return }
        do {
            try packed.apply(to: path)
        } catch let error as POSIXError where error.code == .ENOTSUP || error.code == .EINVAL {
            var target = url
            var values = URLResourceValues()
            values.creationDate = change.created
            values.contentModificationDate = change.modified
            values.contentAccessDate = change.accessed
            if change.created != nil || change.modified != nil || change.accessed != nil {
                try target.setResourceValues(values)
            }
            if let added = change.added { try setDateAdded(added, on: target) }
        }
    }

    @discardableResult
    public static func setDates(_ change: DateChange, on urls: [URL], fileManager: FileManager = .default) throws -> JournalEntry {
        // Make sure every selected item can be read before writing any dates.
        let infos = try readSelection(urls, fileManager: fileManager)
        let packed = PackedAttributes(created: change.created, modified: change.modified, accessed: change.accessed,
                                      permissions: nil, added: change.added)
        let title = dateTitle(urls)

        guard infos.count > 16, fileManager === FileManager.default else {
            var steps: [UndoStep] = []
            steps.reserveCapacity(infos.count)
            for before in infos {
                let path = before.url.path(percentEncoded: false)
                // Record first, so a failure partway still undoes what changed.
                steps.append(.attributes(path: path,
                                         saved: SavedAttributes(created: before.created, modified: before.modified,
                                                                accessed: before.accessed, added: before.added)))
                do {
                    try applyDates(change, packed: packed, to: path, url: before.url)
                } catch {
                    throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
                }
            }
            return JournalEntry(title: title, steps: steps)
        }

        let workers = ParallelWork.workerCount(for: infos.count)
        let stepSlices = Mutex<[[UndoStep]]>(Array(repeating: [], count: workers))
        let failure = Mutex<(stopped: Bool, firstError: (index: Int, error: any Error)?)>((false, nil))

        ParallelWork.runChunks(count: infos.count) { worker, range in
            var localSteps: [UndoStep] = []
            localSteps.reserveCapacity(range.count)
            for index in range {
                if failure.withLock({ $0.stopped }) { break }
                let before = infos[index]
                let path = before.url.path(percentEncoded: false)
                localSteps.append(.attributes(path: path,
                                              saved: SavedAttributes(created: before.created, modified: before.modified,
                                                                     accessed: before.accessed, added: before.added)))
                do {
                    try applyDates(change, packed: packed, to: path, url: before.url)
                } catch {
                    failure.withLock { state in
                        state.stopped = true
                        if state.firstError == nil || index < state.firstError!.index {
                            state.firstError = (index, error)
                        }
                    }
                    break
                }
            }
            stepSlices.withLock { $0[worker] = localSteps }
        }

        var steps: [UndoStep] = []
        steps.reserveCapacity(infos.count)
        stepSlices.withLock { slices in
            for slice in slices { steps.append(contentsOf: slice) }
        }
        if let firstError = failure.withLock({ $0.firstError }) {
            throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: firstError.error)
        }
        return JournalEntry(title: title, steps: steps)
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

    private static func securityAccess(path: String, name: String, stFlags: UInt32, followSymbolicLink: Bool) -> SecurityAccess {
        if stFlags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 {
            return .unavailable("“\(name)” is locked. Unlock it before changing permissions.")
        }
        if stFlags & UInt32(UF_APPEND | SF_APPEND) != 0 {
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

    /// A preflight for writing permission metadata, independent of data access and ownership.
    /// The actual write still checks filesystem and sandbox policy.
    public static func securityAccess(on url: URL, followSymbolicLink: Bool = false) -> SecurityAccess {
        let path = fastPosixPath(url)
        var info = stat()
        let status = followSymbolicLink ? stat(path, &info) : lstat(path, &info)
        guard status == 0 else { return .ordinary }
        return securityAccess(path: path, name: url.lastPathComponent, stFlags: info.st_flags,
                              followSymbolicLink: followSymbolicLink)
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
            mode(isDirectory: info.isDirectory, currentPermissions: info.permissions, isTopLevel: isTopLevel)
        }

        func mode(isDirectory: Bool, currentPermissions: Int, isTopLevel: Bool) -> Int {
            if isDirectory || isTopLevel { return mode }
            let executable = currentPermissions & 0o111 != 0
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

    private static func lastComponent(of path: String) -> String {
        if path == "/" { return "/" }
        let utf8 = path.utf8
        guard let slash = utf8.lastIndex(of: 0x2F) else { return path }
        let start = utf8.index(after: slash)
        return start < utf8.endIndex ? String(decoding: utf8[start...], as: UTF8.self) : path
    }

    private static func evaluatePermissionAccess(_ change: PermissionChange, owner: String?, group: String?,
                                                 path: String, isTopLevel: Bool) throws -> SecurityAccess {
        var st = stat()
        var statSucceeded = stat(path, &st) == 0
        if !statSucceeded {
            let statErrno = errno
            if lstat(path, &st) != 0 {
                throw wrapReadError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO), name: lastComponent(of: path))
            }
            // Broken symlink: match original readSelection (lstat succeeds) + securityAccess (stat != 0 -> .ordinary).
            if statErrno != ENOENT && statErrno != ELOOP {
                statSucceeded = false
            }
        }
        let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
        let permissions = Int(st.st_mode & 0o7777)
        let changesOwner = owner.map { $0 != (POSIXIdentityCache.userName(for: st.st_uid) ?? String(st.st_uid)) } == true
        let changesGroup = group.map { $0 != (POSIXIdentityCache.groupName(for: st.st_gid) ?? "?") } == true
        let changesOwnerOrGroup = changesOwner || changesGroup
        guard changesOwnerOrGroup || change.mode(isDirectory: isDirectory, currentPermissions: permissions, isTopLevel: isTopLevel) != permissions else {
            return .ordinary
        }
        let currentAccess: SecurityAccess = statSucceeded
            ? securityAccess(path: path, name: lastComponent(of: path), stFlags: st.st_flags, followSymbolicLink: true)
            : .ordinary
        return changesOwnerOrGroup && currentAccess == .ordinary ? .administrator : currentAccess
    }

    /// Recheck every affected item before choosing whether the current request needs authorization.
    public static func permissionAccess(_ change: PermissionChange, owner: String?, group: String?,
                                        on urls: [URL], isCancelled: @escaping () -> Bool = { false }) throws -> SecurityAccess {
        let targets = try permissionTargetPaths(recursive: change.recursive, on: urls, isCancelled: isCancelled)
        guard targets.count > 16 else {
            var result = SecurityAccess.ordinary
            for target in targets {
                if isCancelled() { throw CancellationError() }
                let access = try evaluatePermissionAccess(change, owner: owner, group: group,
                                                          path: target.path, isTopLevel: target.isTopLevel)
                switch access {
                case .ordinary: continue
                case .administrator: result = .administrator
                case .unavailable: return access
                }
            }
            if isCancelled() { throw CancellationError() }
            return result
        }

        let cancelGate = CancelGate(isCancelled)
        struct State {
            var cancelled = false
            var needsAdmin = false
            var stopIndex = Int.max
            var firstError: (index: Int, error: any Error)?
            var firstUnavailable: (index: Int, access: SecurityAccess)?
        }
        let shared = Mutex<State>(State())

        ParallelWork.runChunks(count: targets.count) { _, range in
            for index in range {
                if cancelGate.isCancelled() {
                    shared.withLock { $0.cancelled = true }
                    return
                }
                let shouldStop = shared.withLock { $0.cancelled || index >= $0.stopIndex }
                if shouldStop { return }
                let target = targets[index]
                do {
                    let access = try evaluatePermissionAccess(change, owner: owner, group: group,
                                                              path: target.path, isTopLevel: target.isTopLevel)
                    switch access {
                    case .ordinary:
                        continue
                    case .administrator:
                        shared.withLock { $0.needsAdmin = true }
                    case .unavailable:
                        shared.withLock { state in
                            if index < state.stopIndex { state.stopIndex = index }
                            if state.firstUnavailable == nil || index < state.firstUnavailable!.index {
                                state.firstUnavailable = (index, access)
                            }
                        }
                        return
                    }
                } catch {
                    shared.withLock { state in
                        if index < state.stopIndex { state.stopIndex = index }
                        if state.firstError == nil || index < state.firstError!.index {
                            state.firstError = (index, error)
                        }
                    }
                    return
                }
            }
        }

        let finalState = shared.withLock { $0 }
        if finalState.cancelled || isCancelled() { throw CancellationError() }
        if let err = finalState.firstError, let unavail = finalState.firstUnavailable {
            if err.index < unavail.index { throw err.error }
            return unavail.access
        }
        if let err = finalState.firstError { throw err.error }
        if let unavail = finalState.firstUnavailable { return unavail.access }
        return finalState.needsAdmin ? .administrator : .ordinary
    }

    /// Fast POSIX directory traversal returning `(path, isTopLevel)` without allocating `URL`s or reading dates.
    static func permissionTargetPaths(recursive: Bool, on urls: [URL],
                                      isCancelled: () -> Bool = { false }) throws -> [(path: String, isTopLevel: Bool)] {
        if !recursive, urls.count > 32 {
            if isCancelled() { throw CancellationError() }
            let workers = ParallelWork.workerCount(for: urls.count)
            let slices = Mutex<[[(path: String, isTopLevel: Bool)]]>(Array(repeating: [], count: workers))
            let cancelled = Mutex<Bool>(false)
            withoutActuallyEscaping(isCancelled) { escapingCancel in
                let cancelGate = CancelGate(escapingCancel)
                ParallelWork.runChunks(count: urls.count) { worker, range in
                    var local: [(path: String, isTopLevel: Bool)] = []
                    local.reserveCapacity(range.count)
                    for index in range {
                        if cancelGate.isCancelled() {
                            cancelled.withLock { $0 = true }
                            return
                        }
                        local.append((fastPosixPath(urls[index]), true))
                    }
                    slices.withLock { $0[worker] = local }
                }
            }
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            var combined: [(path: String, isTopLevel: Bool)] = []
            combined.reserveCapacity(urls.count)
            slices.withLock { all in
                for slice in all { combined.append(contentsOf: slice) }
            }
            return combined
        }
        var targets: [(path: String, isTopLevel: Bool)] = []
        targets.reserveCapacity(urls.count)
        for url in urls {
            if isCancelled() { throw CancellationError() }
            let path = fastPosixPath(url)
            targets.append((path, true))
            guard recursive else { continue }
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            var stack: [String] = [path]
            while let directory = stack.popLast() {
                if isCancelled() { throw CancellationError() }
                guard let dir = opendir(directory) else { continue }
                defer { closedir(dir) }
                let prefix = directory == "/" ? "/" : directory + "/"
                var subdirectories: [String] = []
                while let entry = readdir(dir) {
                    if isCancelled() { throw CancellationError() }
                    let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                        ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." { continue }
                    let childPath = prefix + name
                    targets.append((childPath, false))
                    let dType = Int32(entry.pointee.d_type)
                    if dType == DT_DIR {
                        subdirectories.append(childPath)
                    } else if dType == DT_UNKNOWN {
                        var childStat = stat()
                        if lstat(childPath, &childStat) == 0, (childStat.st_mode & S_IFMT) == S_IFDIR {
                            subdirectories.append(childPath)
                        }
                    }
                }
                if !subdirectories.isEmpty {
                    stack.append(contentsOf: subdirectories.reversed())
                }
            }
        }
        return targets
    }

    /// Every item the change touches: the items themselves, plus their contents if recursive.
    public static func permissionTargets(_ change: PermissionChange, on urls: [URL],
                                         fileManager: FileManager = .default,
                                         isCancelled: () -> Bool = { false }) throws -> [(url: URL, isTopLevel: Bool)] {
        if fileManager === FileManager.default {
            return try permissionTargetPaths(recursive: change.recursive, on: urls, isCancelled: isCancelled)
                .map { (URL(filePath: $0.path), $0.isTopLevel) }
        }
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
        guard fileManager === FileManager.default else {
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

        let targets = try permissionTargetPaths(recursive: change.recursive, on: urls, isCancelled: isCancelled)

        @Sendable func applyOne(path: String, isTopLevel: Bool) throws -> UndoStep? {
            var st = stat()
            if stat(path, &st) != 0, lstat(path, &st) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
            let beforePerms = Int(st.st_mode & 0o7777)
            let newMode = change.mode(isDirectory: isDirectory, currentPermissions: beforePerms, isTopLevel: isTopLevel)
            guard newMode != beforePerms else { return nil }
            guard chmod(path, mode_t(newMode)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return .attributes(path: path, saved: SavedAttributes(permissions: beforePerms))
        }

        guard targets.count > 16 else {
            var steps: [UndoStep] = []
            steps.reserveCapacity(targets.count)
            for target in targets {
                do {
                    if isCancelled() { throw CancellationError() }
                    if let step = try applyOne(path: target.path, isTopLevel: target.isTopLevel) {
                        steps.append(step)
                    }
                } catch {
                    throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
                }
            }
            return JournalEntry(title: title, steps: steps)
        }

        let workers = ParallelWork.workerCount(for: targets.count)
        let stepSlices = Mutex<[[UndoStep]]>(Array(repeating: [], count: workers))
        let failure = Mutex<(stopped: Bool, firstError: (index: Int, error: any Error)?)>((false, nil))

        withoutActuallyEscaping(isCancelled) { escapingCancel in
            let cancelGate = CancelGate(escapingCancel)
            ParallelWork.runChunks(count: targets.count) { worker, range in
                var localSteps: [UndoStep] = []
                localSteps.reserveCapacity(range.count)
                for index in range {
                    if failure.withLock({ $0.stopped }) { break }
                    if cancelGate.isCancelled() {
                        failure.withLock { state in
                            state.stopped = true
                            if state.firstError == nil || index < state.firstError!.index {
                                state.firstError = (index, CancellationError())
                            }
                        }
                        break
                    }
                    let target = targets[index]
                    do {
                        if let step = try applyOne(path: target.path, isTopLevel: target.isTopLevel) {
                            localSteps.append(step)
                        }
                    } catch {
                        failure.withLock { state in
                            state.stopped = true
                            if state.firstError == nil || index < state.firstError!.index {
                                state.firstError = (index, error)
                            }
                        }
                        break
                    }
                }
                stepSlices.withLock { $0[worker] = localSteps }
            }
        }

        var steps: [UndoStep] = []
        steps.reserveCapacity(targets.count)
        stepSlices.withLock { slices in
            for slice in slices { steps.append(contentsOf: slice) }
        }
        if let firstError = failure.withLock({ $0.firstError }) {
            throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: firstError.error)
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

    public init(entry: JournalEntry, underlying: any Error) {
        self.entry = entry
        self.underlying = underlying
    }

    public var message: String { (underlying as NSError).localizedDescription }
}
