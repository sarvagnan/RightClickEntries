import CMembership
import Darwin
import Foundation
import Synchronization

public struct ACLPrincipal: Hashable, Codable, Sendable, Identifiable {
    public var name: String
    public var isGroup: Bool
    /// The membership UUID the ACL stores.
    public var uuid: String
    public var id: String { uuid }

    public var displayName: String { isGroup ? "\(name) (group)" : name }
}

public enum ACLPermission: String, CaseIterable, Codable, Sendable {
    case readData, writeData, execute, appendData, delete, deleteChild,
         readAttributes, writeAttributes, readExtAttributes, writeExtAttributes,
         readSecurity, writeSecurity, changeOwner

    /// Folders name the same bits differently.
    public func title(forFolder folder: Bool) -> String {
        switch self {
        case .readData: folder ? "List folder contents" : "Read data"
        case .writeData: folder ? "Add files" : "Write data"
        case .execute: folder ? "Search (open) folder" : "Execute"
        case .appendData: folder ? "Add subfolders" : "Append data"
        case .delete: "Delete"
        case .deleteChild: "Delete items inside"
        case .readAttributes: "Read attributes"
        case .writeAttributes: "Write attributes"
        case .readExtAttributes: "Read extended attributes"
        case .writeExtAttributes: "Write extended attributes"
        case .readSecurity: "Read permissions"
        case .writeSecurity: "Change permissions"
        case .changeOwner: "Change owner"
        }
    }

    var perm: acl_perm_t {
        switch self {
        case .readData: ACL_READ_DATA
        case .writeData: ACL_WRITE_DATA
        case .execute: ACL_EXECUTE
        case .appendData: ACL_APPEND_DATA
        case .delete: ACL_DELETE
        case .deleteChild: ACL_DELETE_CHILD
        case .readAttributes: ACL_READ_ATTRIBUTES
        case .writeAttributes: ACL_WRITE_ATTRIBUTES
        case .readExtAttributes: ACL_READ_EXTATTRIBUTES
        case .writeExtAttributes: ACL_WRITE_EXTATTRIBUTES
        case .readSecurity: ACL_READ_SECURITY
        case .writeSecurity: ACL_WRITE_SECURITY
        case .changeOwner: ACL_CHANGE_OWNER
        }
    }

    /// Common sets for the editor.
    public static let readOnly: Set<ACLPermission> = [.readData, .execute, .readAttributes, .readExtAttributes, .readSecurity]
    public static let readWrite: Set<ACLPermission> = readOnly.union([.writeData, .appendData, .writeAttributes,
                                                                      .writeExtAttributes, .delete, .deleteChild])
}

public enum ACLInheritance: String, CaseIterable, Codable, Sendable {
    case fileInherit, directoryInherit, limitInherit, onlyInherit

    public var title: String {
        switch self {
        case .fileInherit: "Files inherit"
        case .directoryInherit: "Folders inherit"
        case .limitInherit: "Only one level"
        case .onlyInherit: "Only inherited (not this item)"
        }
    }

    var flag: acl_flag_t {
        switch self {
        case .fileInherit: ACL_ENTRY_FILE_INHERIT
        case .directoryInherit: ACL_ENTRY_DIRECTORY_INHERIT
        case .limitInherit: ACL_ENTRY_LIMIT_INHERIT
        case .onlyInherit: ACL_ENTRY_ONLY_INHERIT
        }
    }
}

public struct ACLEntry: Hashable, Codable, Sendable, Identifiable {
    public var id = UUID()
    public var allow: Bool
    public var principal: ACLPrincipal
    public var permissions: Set<ACLPermission>
    public var inheritance: Set<ACLInheritance>
    /// Came from a parent folder rather than being set on this item.
    public var inherited: Bool

    public init(allow: Bool, principal: ACLPrincipal, permissions: Set<ACLPermission>,
                inheritance: Set<ACLInheritance> = [], inherited: Bool = false) {
        self.allow = allow
        self.principal = principal
        self.permissions = permissions
        self.inheritance = inheritance
        self.inherited = inherited
    }
}

public struct ACLError: Error, CustomStringConvertible, Sendable {
    public var description: String
    public let requiresAdministrator: Bool

    init(_ description: String, requiresAdministrator: Bool = false) {
        self.description = description
        self.requiresAdministrator = requiresAdministrator
    }

    static let conflict = ACLError("The item or its ACL has changed. Reopen Access Control to review the current entries.")

    static func posix(_ action: String, writing: Bool = false) -> ACLError {
        let code = errno
        return ACLError("\(action): \(String(cString: strerror(code)))",
                        requiresAdministrator: writing && (code == EPERM || code == EACCES))
    }
}

public enum ACL {
    public struct Snapshot: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let text: String?
    }

    // MARK: Reading

    public static func read(_ url: URL) throws -> [ACLEntry] {
        try withACL(on: url) { acl in acl.map(readEntries) ?? [] }
    }

    /// Reads the entries and the conflict/Undo snapshot from the same native ACL.
    public static func inspect(_ url: URL) throws -> (entries: [ACLEntry], snapshot: Snapshot) {
        try inspect(url, entries: { $0.map(readEntries) ?? [] })
    }

    static func snapshot(_ url: URL) throws -> Snapshot {
        try inspect(url, entries: { _ in () }).snapshot
    }

    private static func inspect<T>(_ url: URL, entries: (acl_t?) -> T) throws -> (entries: T, snapshot: Snapshot) {
        let path = PathFormat.posixPath(url)
        var item = stat()
        guard lstat(path, &item) == 0 else { throw ACLError.posix("Couldn’t find the item") }
        return try withACL(on: url) { acl in
            let snapshot = Snapshot(device: item.st_dev, inode: item.st_ino, text: try acl.map(encode))
            guard lstat(path, &item) == 0 else { throw ACLError.posix("Couldn’t find the item") }
            guard item.st_dev == snapshot.device, item.st_ino == snapshot.inode else { throw ACLError.conflict }
            return (entries(acl), snapshot)
        }
    }

    private static func withACL<T>(on url: URL, _ body: (acl_t?) throws -> T) throws -> T {
        let acl = acl_get_link_np(PathFormat.posixPath(url), ACL_TYPE_EXTENDED)
        if let acl {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            return try body(acl)
        }
        guard errno == ENOENT else { throw ACLError.posix("Couldn’t read the ACL") }
        return try body(nil)
    }

    private static func readEntries(_ acl: acl_t) -> [ACLEntry] {
        var entries: [ACLEntry] = []
        var resolvedPrincipals: [String: ACLPrincipal] = [:]
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0, let current = entry {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            acl_get_tag_type(current, &tag)
            guard tag == ACL_EXTENDED_ALLOW || tag == ACL_EXTENDED_DENY,
                  let qualifier = acl_get_qualifier(current) else { continue }
            let uuid = qualifier.assumingMemoryBound(to: uuid_t.self).pointee
            acl_free(qualifier)
            let key = uuidString(uuid)
            let principal: ACLPrincipal
            if let cached = resolvedPrincipals[key] {
                principal = cached
            } else if let resolved = self.principal(for: uuid, uuidText: key) {
                resolvedPrincipals[key] = resolved
                principal = resolved
            } else {
                continue
            }

            var permset: acl_permset_t?
            acl_get_permset(current, &permset)
            let permissions = Set(ACLPermission.allCases.filter { acl_get_perm_np(permset, $0.perm) == 1 })
            var flagset: acl_flagset_t?
            acl_get_flagset_np(UnsafeMutableRawPointer(current), &flagset)
            let inheritance = Set(ACLInheritance.allCases.filter { acl_get_flag_np(flagset, $0.flag) == 1 })
            let inherited = acl_get_flag_np(flagset, ACL_ENTRY_INHERITED) == 1
            entries.append(ACLEntry(allow: tag == ACL_EXTENDED_ALLOW, principal: principal, permissions: permissions,
                                    inheritance: inheritance, inherited: inherited))
        }
        return entries
    }

    /// The ACL as `acl_to_text` writes it, for undo; nil when there’s none.
    public static func text(_ url: URL) -> String? {
        try? withACL(on: url) { try $0.map(encode) }
    }

    private static func encode(_ acl: acl_t) throws -> String {
        guard let text = acl_to_text(acl, nil) else { throw ACLError.posix("Couldn’t save the ACL") }
        defer { acl_free(text) }
        return String(cString: text)
    }

    // MARK: Writing

    /// Replaces the item’s ACL with `entries` (in order) and returns how to undo it.
    @discardableResult
    public static func write(_ entries: [ACLEntry], to url: URL, expecting expected: Snapshot? = nil) throws -> JournalEntry {
        let acl = try makeACL(entries)
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let previous = try snapshot(url)
        if let expected, expected != previous { throw ACLError.conflict }
        let path = PathFormat.posixPath(url)
        guard acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else {
            throw ACLError.posix("Couldn’t change the ACL of \(url.lastPathComponent)", writing: true)
        }
        return JournalEntry(title: "Change ACL of \(url.lastPathComponent)", steps: [.acl(path: path, text: previous.text)])
    }

    static func replacementText(_ entries: [ACLEntry]) throws -> String? {
        guard !entries.isEmpty else { return nil }
        let acl = try makeACL(entries)
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return try encode(acl)
    }

    private static func makeACL(_ entries: [ACLEntry]) throws -> acl_t {
        guard entries.count <= ACL_MAX_ENTRIES else { throw ACLError("The ACL has too many entries.") }
        guard let acl = acl_init(Int32(entries.count)) else { throw ACLError.posix("Couldn’t create an ACL") }
        var working: acl_t? = acl
        var complete = false
        defer { if !complete, let working { acl_free(UnsafeMutableRawPointer(working)) } }
        for item in entries {
            var entry: acl_entry_t?
            guard acl_create_entry(&working, &entry) == 0, let entry else { throw ACLError.posix("Couldn’t add an entry") }
            acl_set_tag_type(entry, item.allow ? ACL_EXTENDED_ALLOW : ACL_EXTENDED_DENY)
            guard var uuid = uuid(of: item.principal) else { throw ACLError("Unknown user or group \(item.principal.name)") }
            guard acl_set_qualifier(entry, &uuid) == 0 else { throw ACLError.posix("Couldn’t set \(item.principal.name)") }
            var permset: acl_permset_t?
            acl_get_permset(entry, &permset)
            acl_clear_perms(permset)
            for permission in item.permissions { acl_add_perm(permset, permission.perm) }
            acl_set_permset(entry, permset)
            var flagset: acl_flagset_t?
            acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flagset)
            acl_clear_flags_np(flagset)
            for flag in item.inheritance { acl_add_flag_np(flagset, flag.flag) }
            if item.inherited { acl_add_flag_np(flagset, ACL_ENTRY_INHERITED) }
            acl_set_flagset_np(UnsafeMutableRawPointer(entry), flagset)
        }
        guard let working else { throw ACLError("Couldn’t create an ACL") }
        complete = true
        return working
    }

    /// Used behind authorization. Pin the item (including a symlink itself), check its ACL,
    /// then replace it with one filesystem write.
    static func replace(on url: URL, expecting expected: Snapshot, with replacement: String?) throws {
        let acl = try decode(replacement)
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let fd = open(PathFormat.posixPath(url), O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard fd >= 0 else { throw ACLError.posix("Couldn’t open the item") }
        defer { close(fd) }
        var item = stat()
        guard fstat(fd, &item) == 0 else { throw ACLError.posix("Couldn’t identify the item") }
        guard item.st_dev == expected.device, item.st_ino == expected.inode else { throw ACLError.conflict }

        let current = acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
        if let current {
            defer { acl_free(UnsafeMutableRawPointer(current)) }
            guard let text = expected.text else { throw ACLError.conflict }
            let saved = try decode(text)
            defer { acl_free(UnsafeMutableRawPointer(saved)) }
            // Native comparison ignores names and numeric IDs resolved from the stored UUIDs.
            guard try binary(current) == binary(saved) else { throw ACLError.conflict }
        } else {
            guard errno == ENOENT else { throw ACLError.posix("Couldn’t read the ACL") }
            guard expected.text == nil else { throw ACLError.conflict }
        }
        guard acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else { throw ACLError.posix("Couldn’t change the ACL") }
    }

    private static func binary(_ acl: acl_t) throws -> Data {
        let size = acl_size(acl)
        guard size > 0 else { throw ACLError.posix("Couldn’t compare the ACL") }
        var data = Data(count: size)
        let copied = data.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress, acl, size) }
        guard copied == size else { throw ACLError.posix("Couldn’t compare the ACL") }
        return data
    }

    private static func decode(_ text: String?) throws -> acl_t {
        let acl = text.map { acl_from_text($0) } ?? acl_init(0)
        guard let acl else { throw ACLError.posix("Couldn’t parse the saved ACL") }
        return acl
    }

    /// Puts back an ACL saved by `text(_:)`; nil removes every entry.
    public static func restore(text: String?, on url: URL) throws {
        let path = PathFormat.posixPath(url)
        let acl = try decode(text)
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else { throw ACLError.posix("Couldn’t restore the ACL") }
    }

    // MARK: Principals

    static func principal(for uuid: uuid_t) -> ACLPrincipal? {
        principal(for: uuid, uuidText: uuidString(uuid))
    }

    private static func principal(for uuid: uuid_t, uuidText: String) -> ACLPrincipal? {
        var copy = uuid
        var id: id_t = 0
        var type: Int32 = 0
        guard mbr_uuid_to_id(&copy, &id, &type) == 0 else { return nil }
        if type == ID_TYPE_UID, let name = POSIXIdentityCache.userName(for: id) {
            return ACLPrincipal(name: name, isGroup: false, uuid: uuidText)
        }
        if type == ID_TYPE_GID, let name = POSIXIdentityCache.groupName(for: id) {
            return ACLPrincipal(name: name, isGroup: true, uuid: uuidText)
        }
        return ACLPrincipal(name: uuidText, isGroup: type == ID_TYPE_GID, uuid: uuidText)
    }

    static func uuid(of principal: ACLPrincipal) -> uuid_t? {
        parseUUID(principal.uuid)
    }

    private static func parseUUID(_ text: String) -> uuid_t? {
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &uuid) { raw in
            uuid_parse(text, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        guard status == 0 else { return nil }
        return uuid
    }

    static func uuidString(_ uuid: uuid_t) -> String {
        var copy = uuid
        var buffer = [CChar](repeating: 0, count: 37)
        withUnsafeBytes(of: &copy) { raw in
            uuid_unparse_upper(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), &buffer)
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static func user(named name: String) -> ACLPrincipal? {
        guard let uid = POSIXIdentityCache.userID(for: name) else { return nil }
        return userPrincipal(name: name, uid: uid)
    }

    public static func group(named name: String) -> ACLPrincipal? {
        guard let gid = POSIXIdentityCache.groupID(for: name) else { return nil }
        return groupPrincipal(name: name, gid: gid)
    }

    private static func userPrincipal(name: String, uid: uid_t) -> ACLPrincipal? {
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &uuid) { raw in
            mbr_uid_to_uuid(uid, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        guard status == 0 else { return nil }
        return ACLPrincipal(name: name, isGroup: false, uuid: uuidString(uuid))
    }

    private static func groupPrincipal(name: String, gid: gid_t) -> ACLPrincipal? {
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &uuid) { raw in
            mbr_gid_to_uuid(gid, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        guard status == 0 else { return nil }
        return ACLPrincipal(name: name, isGroup: true, uuid: uuidString(uuid))
    }

    private static func checkMembership(userUUID: uuid_t, groupUUID: uuid_t) -> Bool {
        var uCopy = userUUID
        var gCopy = groupUUID
        var member: Int32 = 0
        let status = withUnsafeBytes(of: &uCopy) { uRaw in
            withUnsafeBytes(of: &gCopy) { gRaw in
                mbr_check_membership(uRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                     gRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                     &member)
            }
        }
        return status == 0 && member == 1
    }

    private struct CachedPrincipals: Sendable {
        var at: Date
        var rawUsers: [(name: String, uid: uid_t)]
        var rawGroups: [(name: String, gid: gid_t)]
        var nonSystem: [ACLPrincipal]?
        var all: [ACLPrincipal]?
    }

    /// Local users and groups for the picker. Names starting with "_" are system accounts and
    /// are left out unless asked for.
    /// The last listing, kept for five minutes: reading the directory takes long enough to
    /// delay a window, and the Permissions and Access Control windows each ask for it.
    private static let principalCache = Mutex<CachedPrincipals?>(nil)

    private static func isNonSystemAccount(_ name: String) -> Bool {
        !name.hasPrefix("_") && name != "nobody" && name != "nogroup"
    }

    public static func principals(includeSystem: Bool = false) -> [ACLPrincipal] {
        principalCache.withLock { cache in
            let now = Date()
            if var existing = cache, now.timeIntervalSince(existing.at) < 300 {
                if includeSystem, let all = existing.all { return all }
                if !includeSystem, let nonSystem = existing.nonSystem { return nonSystem }
                if includeSystem {
                    let reused = Dictionary(uniqueKeysWithValues: (existing.nonSystem ?? []).map {
                        (($0.isGroup ? "g:" : "u:") + $0.name, $0)
                    })
                    let list = resolvePrincipals(users: existing.rawUsers, groups: existing.rawGroups,
                                                 includeSystem: true, existing: reused)
                    existing.all = list
                    cache = existing
                    return list
                } else if let all = existing.all {
                    let list = all.filter { isNonSystemAccount($0.name) }
                    existing.nonSystem = list
                    cache = existing
                    return list
                }
            }
            // Startup and multiple windows can request a cold listing at the same time.
            let (rawUsers, rawGroups) = scanDirectoryAccounts()
            let list = resolvePrincipals(users: rawUsers, groups: rawGroups, includeSystem: includeSystem, existing: [:])
            if includeSystem {
                let filtered = list.filter { isNonSystemAccount($0.name) }
                cache = CachedPrincipals(at: now, rawUsers: rawUsers, rawGroups: rawGroups,
                                         nonSystem: filtered, all: list)
            } else {
                cache = CachedPrincipals(at: now, rawUsers: rawUsers, rawGroups: rawGroups,
                                         nonSystem: list, all: nil)
            }
            return list
        }
    }

    private static func scanDirectoryAccounts() -> (users: [(name: String, uid: uid_t)], groups: [(name: String, gid: gid_t)]) {
        let sorted: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
        var seenUsers: [String: uid_t] = [:]
        setpwent()
        while let entry = getpwent() {
            let name = String(cString: entry.pointee.pw_name)
            if seenUsers[name] == nil { seenUsers[name] = entry.pointee.pw_uid }
        }
        endpwent()

        var seenGroups: [String: gid_t] = [:]
        setgrent()
        while let entry = getgrent() {
            let name = String(cString: entry.pointee.gr_name)
            if seenGroups[name] == nil { seenGroups[name] = entry.pointee.gr_gid }
        }
        endgrent()

        let users = seenUsers.keys.sorted(by: sorted).compactMap { name in
            seenUsers[name].map { (name: name, uid: $0) }
        }
        let groups = seenGroups.keys.sorted(by: sorted).compactMap { name in
            seenGroups[name].map { (name: name, gid: $0) }
        }
        return (users, groups)
    }

    private static func resolvePrincipals(users: [(name: String, uid: uid_t)], groups: [(name: String, gid: gid_t)],
                                          includeSystem: Bool, existing: [String: ACLPrincipal]) -> [ACLPrincipal] {
        enum Pending: Sendable {
            case user(name: String, uid: uid_t)
            case group(name: String, gid: gid_t)
            case cached(ACLPrincipal)
        }
        var work: [Pending] = []
        work.reserveCapacity(users.count + groups.count)
        var uncachedCount = 0
        for user in users where includeSystem || isNonSystemAccount(user.name) {
            if let cached = existing["u:" + user.name] {
                work.append(.cached(cached))
            } else {
                work.append(.user(name: user.name, uid: user.uid))
                uncachedCount += 1
            }
        }
        for group in groups where includeSystem || isNonSystemAccount(group.name) {
            if let cached = existing["g:" + group.name] {
                work.append(.cached(cached))
            } else {
                work.append(.group(name: group.name, gid: group.gid))
                uncachedCount += 1
            }
        }
        guard uncachedCount > 32 else {
            return work.compactMap { item in
                switch item {
                case let .cached(principal): principal
                case let .user(name, uid): userPrincipal(name: name, uid: uid)
                case let .group(name, gid): groupPrincipal(name: name, gid: gid)
                }
            }
        }
        let items = work
        let workers = ParallelWork.workerCount(for: items.count)
        let slices = Mutex<[[ACLPrincipal]]>(Array(repeating: [], count: workers))
        ParallelWork.runChunks(count: items.count) { worker, range in
            var local: [ACLPrincipal] = []
            local.reserveCapacity(range.count)
            for index in range {
                switch items[index] {
                case let .cached(principal): local.append(principal)
                case let .user(name, uid):
                    if let principal = userPrincipal(name: name, uid: uid) { local.append(principal) }
                case let .group(name, gid):
                    if let principal = groupPrincipal(name: name, gid: gid) { local.append(principal) }
                }
            }
            slices.withLock { $0[worker] = local }
        }
        var result: [ACLPrincipal] = []
        result.reserveCapacity(work.count)
        slices.withLock { all in
            for slice in all { result.append(contentsOf: slice) }
        }
        return result
    }

    // MARK: Effective access

    public struct Access: Equatable, Sendable, Identifiable {
        public var permission: ACLPermission
        public var allowed: Bool
        public var reason: String
        public var id: ACLPermission { permission }
    }

    /// What `user` can do with the item, worked out the way the kernel does: the first ACL
    /// entry that names the user (or a group they’re in) and covers the permission decides;
    /// otherwise the POSIX bits for owner, group or everyone apply. Deleting also depends on
    /// the parent folder. Root can do everything.
    public static func effectiveAccess(for user: ACLPrincipal, on url: URL) throws -> [Access] {
        try effectiveAccess(for: user, on: url, includeDelete: true)
    }

    /// `includeDelete: false` skips the parent-folder check, which would otherwise recurse to /.
    static func effectiveAccess(for user: ACLPrincipal, on url: URL, includeDelete: Bool) throws -> [Access] {
        guard !user.isGroup, let uid = POSIXIdentityCache.userID(for: user.name) else {
            throw ACLError("\(user.name) isn’t a user.")
        }
        let path = PathFormat.posixPath(url)
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if uid == 0 {
            return ACLPermission.allCases
                .filter { includeDelete || $0 != .delete }
                .map { Access(permission: $0, allowed: true, reason: "root") }
        }

        let entries = try read(url)
        let permissions = Int(st.st_mode & 0o7777)
        let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
        let ownerID = st.st_uid
        let groupID = st.st_gid
        let isOwner = uid == ownerID

        let userUUID = uuid(of: user)
        var groupMembershipCache: [String: Bool] = [:]

        func isMemberOfGroupUUID(_ groupUUIDText: String) -> Bool {
            if let cached = groupMembershipCache[groupUUIDText] { return cached }
            let result: Bool
            if let uUUID = userUUID, let gUUID = parseUUID(groupUUIDText) {
                result = checkMembership(userUUID: uUUID, groupUUID: gUUID)
            } else {
                result = false
            }
            groupMembershipCache[groupUUIDText] = result
            return result
        }

        func isMemberOfGID(_ gid: gid_t) -> Bool {
            guard let uUUID = userUUID else { return false }
            var gUUID: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            let status = withUnsafeMutableBytes(of: &gUUID) { raw in
                mbr_gid_to_uuid(gid, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
            guard status == 0 else { return false }
            return checkMembership(userUUID: uUUID, groupUUID: gUUID)
        }

        let relevantEntries = entries.filter { entry in
            guard !entry.inheritance.contains(.onlyInherit) else { return false }
            return entry.principal.isGroup ? isMemberOfGroupUUID(entry.principal.uuid) : entry.principal.uuid == user.uuid
        }

        var cachedInGroup: Bool?
        func userInGroup() -> Bool {
            if let cached = cachedInGroup { return cached }
            let value = isMemberOfGID(groupID)
            cachedInGroup = value
            return value
        }

        var cachedSymbolic: String?
        func posixBit(_ bit: Int) -> (Bool, String) {
            let (shift, who) = isOwner ? (6, "owner") : userInGroup() ? (3, "group") : (0, "everyone")
            let sym = cachedSymbolic ?? {
                let s = FileAttributes.symbolic(permissions)
                cachedSymbolic = s
                return s
            }()
            return ((permissions >> shift) & bit != 0, "POSIX \(who) bits (\(sym))")
        }

        func aclDecision(_ permission: ACLPermission) -> Access? {
            for entry in relevantEntries where entry.permissions.contains(permission) {
                return Access(permission: permission, allowed: entry.allow,
                              reason: "ACL: \(entry.allow ? "allow" : "deny") \(entry.principal.displayName)")
            }
            return nil
        }

        func evaluateDeleteAccess() throws -> (Bool, String) {
            let parent = URL(filePath: path).deletingLastPathComponent()
            let parentPath = PathFormat.posixPath(parent)
            var parentStat = stat()
            guard lstat(parentPath, &parentStat) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let parentEntries = try read(parent)
            let parentPerms = Int(parentStat.st_mode & 0o7777)
            let parentIsDir = (parentStat.st_mode & S_IFMT) == S_IFDIR
            let parentIsOwner = uid == parentStat.st_uid
            var parentInGroupCached: Bool?
            func parentPosixAllowed(_ bit: Int) -> Bool {
                let shift: Int
                if parentIsOwner {
                    shift = 6
                } else {
                    let inParentGroup = parentInGroupCached ?? {
                        let v = isMemberOfGID(parentStat.st_gid)
                        parentInGroupCached = v
                        return v
                    }()
                    shift = inParentGroup ? 3 : 0
                }
                return (parentPerms >> shift) & bit != 0
            }

            var deleteChildAllowed: Bool?
            var executeAllowed: Bool?
            for entry in parentEntries where !entry.inheritance.contains(.onlyInherit) {
                let wantsDeleteChild = deleteChildAllowed == nil && entry.permissions.contains(.deleteChild)
                let wantsExecute = executeAllowed == nil && entry.permissions.contains(.execute)
                guard wantsDeleteChild || wantsExecute else { continue }
                let matches = entry.principal.isGroup
                    ? isMemberOfGroupUUID(entry.principal.uuid)
                    : entry.principal.uuid == user.uuid
                guard matches else { continue }
                if wantsDeleteChild { deleteChildAllowed = entry.allow }
                if wantsExecute { executeAllowed = entry.allow }
                if deleteChildAllowed != nil, executeAllowed != nil { break }
            }

            let canDeleteChild = deleteChildAllowed ?? (parentIsDir ? parentPosixAllowed(2) : false)
            let canSearch = executeAllowed ?? parentPosixAllowed(1)
            let parentName = parent.lastPathComponent
            guard canDeleteChild, canSearch else {
                return (false, "The folder \(parentName) doesn’t allow it")
            }
            if parentPerms & 0o1000 != 0, uid != ownerID, uid != parentStat.st_uid {
                return (false, "Sticky folder: only the owner may delete")
            }
            return (true, "Allowed by the folder \(parentName)")
        }

        return try ACLPermission.allCases.filter { includeDelete || $0 != .delete }.map { permission in
            if let decision = aclDecision(permission) { return decision }
            let (allowed, reason): (Bool, String) = switch permission {
            case .readData: posixBit(4)
            case .writeData, .appendData, .writeAttributes, .writeExtAttributes: posixBit(2)
            case .execute: posixBit(1)
            case .deleteChild: isDirectory ? posixBit(2) : (false, "Only applies to folders")
            case .readAttributes, .readExtAttributes, .readSecurity: (true, "Anyone who can reach the item")
            case .writeSecurity: (isOwner, isOwner ? "Owner" : "Only the owner")
            case .changeOwner: (false, "Only an administrator (root)")
            case .delete: try evaluateDeleteAccess()
            }
            return Access(permission: permission, allowed: allowed, reason: reason)
        }
    }

    static func isMember(_ user: ACLPrincipal, gid: gid_t) -> Bool {
        guard let userUUID = uuid(of: user) else { return false }
        var groupUUID: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &groupUUID) { raw in
            mbr_gid_to_uuid(gid, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        guard status == 0 else { return false }
        return checkMembership(userUUID: userUUID, groupUUID: groupUUID)
    }

    static func isMember(_ user: ACLPrincipal, groupUUID: String) -> Bool {
        guard let userUUID = uuid(of: user), let group = parseUUID(groupUUID) else { return false }
        return checkMembership(userUUID: userUUID, groupUUID: group)
    }
}
