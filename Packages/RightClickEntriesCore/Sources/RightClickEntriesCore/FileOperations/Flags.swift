import Darwin
import Foundation
import Synchronization

public enum Flags {
    private static let finderInfoAttribute = "com.apple.FinderInfo"
    private static let invisibleFlagHighByte: UInt8 = 0x40  // kIsInvisible (0x4000) big-endian high byte at offset 8
    private static let hiddenAttrMask: attrgroup_t = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        | attrgroup_t(ATTR_CMN_FNDRINFO)
        | attrgroup_t(ATTR_CMN_FLAGS)

    public static func value(_ flag: FileFlag, of url: URL) throws -> Bool {
        try value(flag, atPath: FileAttributes.fastPosixPath(url))
    }

    public static func set(_ flag: FileFlag, to value: Bool, on url: URL) throws {
        try set(flag, to: value, atPath: FileAttributes.fastPosixPath(url))
    }

    /// Reads both `st_flags` and FinderInfo `kIsInvisible` in a single `getattrlist` syscall.
    private static func readHiddenState(atPath path: String) throws -> (stFlags: UInt32, hasFinderInvisible: Bool) {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = hiddenAttrMask

        let parsed: (stFlags: UInt32, hasFinderInvisible: Bool)? = try withUnsafeTemporaryAllocation(byteCount: 64, alignment: 4) { raw in
            let status = getattrlist(path, &list, raw.baseAddress, raw.count, 0)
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

            var hasFinderInvisible = false
            if flags & attrgroup_t(ATTR_CMN_FNDRINFO) != 0 {
                let byte8 = raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt8.self)
                hasFinderInvisible = (byte8 & invisibleFlagHighByte) != 0
                offset += 32
            }
            var stFlags: UInt32 = 0
            if flags & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                stFlags = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                offset += MemoryLayout<UInt32>.size
            } else {
                return nil
            }
            return (stFlags, hasFinderInvisible)
        }

        if let parsed { return parsed }
        var st = stat()
        guard stat(path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (st.st_flags, hasFinderInvisibleFlag(atPath: path))
    }

    private static func value(_ flag: FileFlag, atPath path: String) throws -> Bool {
        switch flag {
        case .excludedFromBackup:
            return try BackupExclusion.isExcluded(atPath: path)
        case .locked:
            var st = stat()
            guard stat(path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
        case .hidden:
            let state = try readHiddenState(atPath: path)
            if (state.stFlags & UInt32(UF_HIDDEN)) != 0 { return true }
            if state.hasFinderInvisible { return true }
            return isDotfile(path)
        case .extensionHidden:
            let url = URL(filePath: path)  // fresh URL: no cached values
            let values = try url.resourceValues(forKeys: [.hasHiddenExtensionKey])
            return values.hasHiddenExtension ?? false
        }
    }

    private static func set(_ flag: FileFlag, to value: Bool, atPath path: String) throws {
        switch flag {
        case .excludedFromBackup:
            try BackupExclusion.set(value, atPath: path)
        case .locked:
            var st = stat()
            guard stat(path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let newFlags = value ? (st.st_flags | UInt32(UF_IMMUTABLE)) : (st.st_flags & ~UInt32(UF_IMMUTABLE))
            if newFlags != st.st_flags, chflags(path, newFlags) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        case .hidden:
            let state = try readHiddenState(atPath: path)
            let newFlags = value ? (state.stFlags | UInt32(UF_HIDDEN)) : (state.stFlags & ~UInt32(UF_HIDDEN))
            if newFlags != state.stFlags, chflags(path, newFlags) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if !value, state.hasFinderInvisible {
                try clearFinderInvisibleFlagIfSet(atPath: path)
            }
        case .extensionHidden:
            var url = URL(filePath: path)
            var values = URLResourceValues()
            values.hasHiddenExtension = value
            try url.setResourceValues(values)
        }
    }

    /// Reads the current flag and applies `newValue` only if it differs. Returns whether the item changed.
    private static func applyIfNeeded(_ flag: FileFlag, to newValue: Bool, atPath path: String, knownWas: Bool? = nil) throws -> Bool {
        switch flag {
        case .locked:
            var st = stat()
            guard stat(path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let was = (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
            guard was != newValue else { return false }
            let newFlags = newValue ? (st.st_flags | UInt32(UF_IMMUTABLE)) : (st.st_flags & ~UInt32(UF_IMMUTABLE))
            if chflags(path, newFlags) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return true
        case .hidden:
            let state = try readHiddenState(atPath: path)
            let hasUFHidden = (state.stFlags & UInt32(UF_HIDDEN)) != 0
            let was = knownWas ?? (hasUFHidden || state.hasFinderInvisible || isDotfile(path))
            guard was != newValue else { return false }
            let newFlags = newValue ? (state.stFlags | UInt32(UF_HIDDEN)) : (state.stFlags & ~UInt32(UF_HIDDEN))
            if newFlags != state.stFlags, chflags(path, newFlags) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if !newValue, state.hasFinderInvisible {
                try clearFinderInvisibleFlagIfSet(atPath: path)
            }
            return true
        case .excludedFromBackup, .extensionHidden:
            let was: Bool
            if let knownWas {
                was = knownWas
            } else {
                was = try value(flag, atPath: path)
            }
            guard was != newValue else { return false }
            try set(flag, to: newValue, atPath: path)
            return true
        }
    }

    private static func isDotfile(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard !utf8.isEmpty else { return false }
        var start = utf8.startIndex
        var index = utf8.endIndex
        while index > utf8.startIndex {
            index = utf8.index(before: index)
            if utf8[index] == 0x2F {  // '/'
                start = utf8.index(after: index)
                break
            }
        }
        return start < utf8.endIndex && utf8[start] == 0x2E  // '.'
    }

    private static func hasFinderInvisibleFlag(atPath path: String) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32)
        let size = getxattr(path, finderInfoAttribute, &buffer, buffer.count, 0, 0)
        return size >= 10 && (buffer[8] & invisibleFlagHighByte) != 0
    }

    private static func clearFinderInvisibleFlagIfSet(atPath path: String) throws {
        var buffer = [UInt8](repeating: 0, count: 32)
        let size = getxattr(path, finderInfoAttribute, &buffer, buffer.count, 0, 0)
        guard size >= 10, (buffer[8] & invisibleFlagHighByte) != 0 else { return }
        buffer[8] &= ~invisibleFlagHighByte
        let allZero = buffer.prefix(size).allSatisfy { $0 == 0 }
        let status = allZero
            ? removexattr(path, finderInfoAttribute, 0)
            : setxattr(path, finderInfoAttribute, &buffer, size, 0, 0)
        if status != 0, !(allZero && errno == ENOATTR) {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
        let firstPath = FileAttributes.fastPosixPath(first)
        let firstWas = try value(flag, atPath: firstPath)
        let newValue = !firstWas
        let what = urls.count == 1 ? "“\(first.lastPathComponent)”" : "\(urls.count) Items"
        let title = "\(flag.verb(newValue)) \(what)"

        guard urls.count > 16 else {
            var steps: [UndoStep] = []
            steps.reserveCapacity(urls.count)
            for index in urls.indices {
                let path = index == 0 ? firstPath : FileAttributes.fastPosixPath(urls[index])
                let knownWas: Bool? = index == 0 ? firstWas : nil
                do {
                    if try applyIfNeeded(flag, to: newValue, atPath: path, knownWas: knownWas) {
                        steps.append(.flag(path: path, flag: flag, was: !newValue))
                    }
                } catch {
                    guard !steps.isEmpty else { throw error }
                    throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
                }
            }
            return (newValue, JournalEntry(title: title, steps: steps))
        }

        let workers = ParallelWork.workerCount(for: urls.count)
        let stepSlices = Mutex<[[UndoStep]]>(Array(repeating: [], count: workers))
        let failure = Mutex<(stopped: Bool, firstError: (index: Int, error: any Error)?)>((false, nil))

        ParallelWork.runChunks(count: urls.count) { worker, range in
            var localSteps: [UndoStep] = []
            localSteps.reserveCapacity(range.count)
            for index in range {
                if failure.withLock({ $0.stopped }) { break }
                let path = index == 0 ? firstPath : FileAttributes.fastPosixPath(urls[index])
                let knownWas: Bool? = index == 0 ? firstWas : nil
                do {
                    if try applyIfNeeded(flag, to: newValue, atPath: path, knownWas: knownWas) {
                        localSteps.append(.flag(path: path, flag: flag, was: !newValue))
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

        var steps: [UndoStep] = []
        steps.reserveCapacity(urls.count)
        stepSlices.withLock { slices in
            for slice in slices { steps.append(contentsOf: slice) }
        }
        if let firstError = failure.withLock({ $0.firstError }) {
            guard !steps.isEmpty else { throw firstError.error }
            throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: firstError.error)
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
        try isExcluded(atPath: FileAttributes.fastPosixPath(url))
    }

    static func isExcluded(atPath path: String) throws -> Bool {
        if getxattr(path, attribute, nil, 0, 0, 0) >= 0 { return true }
        if errno == ENOATTR { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func set(_ excluded: Bool, on url: URL) throws {
        try set(excluded, atPath: FileAttributes.fastPosixPath(url))
    }

    static func set(_ excluded: Bool, atPath path: String) throws {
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
