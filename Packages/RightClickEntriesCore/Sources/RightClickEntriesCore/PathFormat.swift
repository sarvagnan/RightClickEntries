import Darwin
import Foundation
import Synchronization

/// The volume a path lives on, as far as path formatting cares.
public struct VolumeInfo: Equatable, Sendable {
    /// Where it's mounted, for example `/` or `/Volumes/Backup`.
    public var mountPath: String
    public var name: String
    /// `smb://server/share` (or similar) for network volumes.
    public var remoteURL: URL?

    public init(mountPath: String, name: String, remoteURL: URL? = nil) {
        self.mountPath = mountPath
        self.name = name
        self.remoteURL = remoteURL
    }
}

/// What formatting needs from the system, injected so formats can be tested.
public struct PathContext: Sendable {
    private final class LazyBox<Value: Sendable>: @unchecked Sendable {
        private let lock: Mutex<Value?>
        private let compute: @Sendable () -> Value

        init(value: Value) {
            lock = Mutex(value)
            compute = { value }
        }

        init(_ compute: @escaping @Sendable () -> Value) {
            lock = Mutex(nil)
            self.compute = compute
        }

        var value: Value {
            lock.withLock { cached in
                if let cached { return cached }
                let resolved = compute()
                cached = resolved
                return resolved
            }
        }
    }

    private var _homeDirectory: LazyBox<String>
    private var _startupVolume: LazyBox<VolumeInfo>
    public var volume: @Sendable (String) -> VolumeInfo?

    public var homeDirectory: String {
        get { _homeDirectory.value }
        set { _homeDirectory = LazyBox(value: newValue) }
    }

    public var startupVolume: VolumeInfo {
        get { _startupVolume.value }
        set { _startupVolume = LazyBox(value: newValue) }
    }

    public init(homeDirectory: String, startupVolume: VolumeInfo, volume: @escaping @Sendable (String) -> VolumeInfo?) {
        _homeDirectory = LazyBox(value: homeDirectory)
        _startupVolume = LazyBox(value: startupVolume)
        self.volume = volume
    }

    private init(homeDirectory: LazyBox<String>, startupVolume: LazyBox<VolumeInfo>, volume: @escaping @Sendable (String) -> VolumeInfo?) {
        _homeDirectory = homeDirectory
        _startupVolume = startupVolume
        self.volume = volume
    }

    private static let volumeKeys: Set<URLResourceKey> = [.volumeURLKey, .volumeNameKey, .volumeURLForRemountingKey]

    private static func readVolumeInfo(at path: String) -> VolumeInfo? {
        guard let values = try? URL(filePath: path).resourceValues(forKeys: volumeKeys),
              let volumeURL = values.volume else { return nil }
        return VolumeInfo(mountPath: volumeURL.path(percentEncoded: false), name: values.volumeName ?? "",
                          remoteURL: values.volumeURLForRemounting)
    }

    /// Reads volume details from the file system, caching per mounted volume.
    public static func live() -> PathContext {
        let cache = Mutex<[UInt64: VolumeInfo?]>([:])
        let lookup: @Sendable (String) -> VolumeInfo? = { path in
            var sfs = statfs()
            if statfs(path, &sfs) == 0 {
                let fsid = UInt64(UInt32(bitPattern: sfs.f_fsid.val.0)) | (UInt64(UInt32(bitPattern: sfs.f_fsid.val.1)) << 32)
                if let cached = cache.withLock({ $0[fsid] }) { return cached }
                let mount = withUnsafePointer(to: &sfs.f_mntonname) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                        String(cString: $0)
                    }
                }
                let info = readVolumeInfo(at: mount)
                cache.withLock { _ = $0.updateValue(info, forKey: fsid) }
                return info
            }
            return errno == ENOENT ? nil : readVolumeInfo(at: path)
        }
        return PathContext(
            homeDirectory: LazyBox { MenuConfigStore.realHomeDirectory.path(percentEncoded: false) },
            startupVolume: LazyBox { lookup("/") ?? VolumeInfo(mountPath: "/", name: "Macintosh HD") },
            volume: lookup
        )
    }
}

public enum PathFormat {
    public enum FormatError: Error, Equatable, CustomStringConvertible {
        case notOnNetworkVolume(String)

        public var description: String {
            switch self {
            case let .notOnNetworkVolume(path): "\(path) isn’t on a network volume."
            }
        }
    }

    /// Formats each URL and joins them: with spaces for shell-escaped paths (ready to paste
    /// into a command line), one per line otherwise.
    public static func format(_ urls: [URL], as style: PathStyle, context: PathContext) throws -> String {
        if style == .tilde {
            let rawHome = context.homeDirectory
            let cleanHome = rawHome.hasSuffix("/") ? String(rawHome.dropLast()) : rawHome
            let homePrefix = cleanHome + "/"
            let parts = urls.map { tildeAbbreviated(posixPath($0), cleanHome: cleanHome, homePrefix: homePrefix) }
            return parts.joined(separator: "\n")
        }
        let parts = try urls.map { try format($0, as: style, context: context) }
        return parts.joined(separator: style == .shellEscaped ? " " : "\n")
    }

    public static func format(_ url: URL, as style: PathStyle, context: PathContext) throws -> String {
        let raw = url.path(percentEncoded: false)
        let isDirectory = url.isFileURL ? raw.utf8.last == 0x2F : url.hasDirectoryPath
        let path = posixPath(url, rawPath: raw)
        switch style {
        case .posix: return path
        case .shellEscaped: return shellEscaped(path)
        case .quoted: return quoted(path)
        case .tilde: return tildeAbbreviated(path, home: context.homeDirectory)
        case .fileURL: return URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory).absoluteString
        case .hfs: return hfs(path, isDirectory: isDirectory, context: context)
        case .windows: return windows(path, context: context)
        case .name: return path == "/" ? context.startupVolume.name : (path as NSString).lastPathComponent
        case .smbURL: return try smbURL(path, context: context)
        }
    }

    /// One POSIX path per line, without a trailing slash on folders (matching Finder's
    /// own "Copy as Pathname").
    public static func posix(_ urls: [URL]) -> String {
        urls.map { posixPath($0) }.joined(separator: "\n")
    }

    public static func posixPath(_ url: URL) -> String {
        posixPath(url, rawPath: url.path(percentEncoded: false))
    }

    private static func posixPath(_ url: URL, rawPath raw: String) -> String {
        let path = needsStandardization(raw) ? url.standardizedFileURL.path(percentEncoded: false) : raw
        let bytes = path.utf8
        guard bytes.count > 1, bytes.last == 0x2F else { return path }
        return String(path[..<bytes.index(before: bytes.endIndex)])
    }

    private static func needsStandardization(_ path: String) -> Bool {
        let bytes = path.utf8
        guard bytes.first == 0x2F else { return true }
        var prevWasSlash = false
        for byte in bytes {
            if prevWasSlash && (byte == 0x2E || byte == 0x2F) { return true }
            prevWasSlash = byte == 0x2F
        }
        return false
    }

    // MARK: Styles

    private static let shellSafeMask: (UInt64, UInt64) = {
        var low: UInt64 = 0
        var high: UInt64 = 0
        for byte in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-+,:@%=".utf8 {
            if byte < 64 {
                low |= 1 &<< UInt64(byte)
            } else {
                high |= 1 &<< UInt64(byte - 64)
            }
        }
        return (low, high)
    }()

    @inline(__always)
    private static func isShellSafeASCII(_ byte: UInt8) -> Bool {
        if byte < 64 {
            return (shellSafeMask.0 & (1 &<< UInt64(byte))) != 0
        }
        return (shellSafeMask.1 & (1 &<< UInt64(byte - 64))) != 0
    }

    /// Letters outside ASCII (é, ü, 日本) are safe unquoted; ASCII punctuation and spaces aren't.
    @inline(__always)
    private static func isShellSafe(_ character: Character) -> Bool {
        if let ascii = character.asciiValue {
            return isShellSafeASCII(ascii)
        }
        return !character.isASCII && !character.isWhitespace
    }

    static func shellEscaped(_ path: String) -> String {
        var hasNewline = false
        var hasNonASCII = false
        var unsafeASCIICount = 0
        for byte in path.utf8 {
            if byte == 0x0A {
                hasNewline = true
                break
            }
            if byte >= 0x80 {
                hasNonASCII = true
            } else if !isShellSafeASCII(byte) {
                unsafeASCIICount += 1
            }
        }
        // A backslash before a newline means "continue the line", so newlines need quotes.
        if hasNewline {
            return "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }
        if !hasNonASCII {
            if unsafeASCIICount == 0 { return path }
            let utf8 = path.utf8
            return String(unsafeUninitializedCapacity: utf8.count + unsafeASCIICount) { dst in
                var o = 0
                for byte in utf8 {
                    if !isShellSafeASCII(byte) {
                        dst[o] = 0x5C
                        o += 1
                    }
                    dst[o] = byte
                    o += 1
                }
                return o
            }
        }
        if path.allSatisfy(isShellSafe) { return path }
        var escaped = String()
        escaped.reserveCapacity(path.utf8.count + unsafeASCIICount + 4)
        for character in path {
            if !isShellSafe(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    static func quoted(_ path: String) -> String {
        var needsEscape = false
        for byte in path.utf8 {
            if byte == 0x5C || byte == 0x22 || byte == 0x24 || byte == 0x60 {
                needsEscape = true
                break
            }
        }
        if !needsEscape { return "\"\(path)\"" }
        var escaped = String()
        escaped.reserveCapacity(path.utf8.count + 8)
        escaped.append("\"")
        for character in path {
            switch character {
            case "\\", "\"", "$", "`": escaped.append("\\")
            default: break
            }
            escaped.append(character)
        }
        escaped.append("\"")
        return escaped
    }

    static func tildeAbbreviated(_ path: String, home: String) -> String {
        let cleanHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        return tildeAbbreviated(path, cleanHome: cleanHome, homePrefix: cleanHome + "/")
    }

    private static func tildeAbbreviated(_ path: String, cleanHome: String, homePrefix: String) -> String {
        if path == cleanHome { return "~" }
        if path.hasPrefix(homePrefix) { return "~" + path.dropFirst(cleanHome.count) }
        return path
    }

    /// The volume a path is on and the components below its mount point. Paths that
    /// reach the data volume through a firmlink (such as /Users) count as the startup volume.
    static func split(_ path: String, context: PathContext) -> (VolumeInfo, [String]) {
        let (volume, rest) = splitSubstring(path, context: context)
        return (volume, rest.split(separator: "/").map(String.init))
    }

    private static let systemVolumesPrefix = Array("/System/Volumes/".utf8)

    private static func hasUTF8Prefix(_ haystack: Substring.UTF8View, _ needle: [UInt8]) -> Bool {
        guard haystack.count >= needle.count else { return false }
        var index = haystack.startIndex
        for byte in needle {
            if haystack[index] != byte { return false }
            index = haystack.index(after: index)
        }
        return true
    }

    private static func splitSubstring(_ path: String, context: PathContext) -> (VolumeInfo, Substring) {
        if let volume = context.volume(path), volume.mountPath != "/" {
            let mountBytes = volume.mountPath.utf8
            let mountEnd = mountBytes.last == 0x2F ? mountBytes.index(before: mountBytes.endIndex) : mountBytes.endIndex
            let mount = volume.mountPath[..<mountEnd]
            if !hasUTF8Prefix(mount.utf8, systemVolumesPrefix) {
                let pathBytes = path.utf8
                let trimmedMountBytes = mount.utf8
                if pathBytes.count >= trimmedMountBytes.count {
                    var pIdx = pathBytes.startIndex
                    var mIdx = trimmedMountBytes.startIndex
                    var matched = true
                    while mIdx < trimmedMountBytes.endIndex {
                        if pathBytes[pIdx] != trimmedMountBytes[mIdx] {
                            matched = false
                            break
                        }
                        pIdx = pathBytes.index(after: pIdx)
                        mIdx = trimmedMountBytes.index(after: mIdx)
                    }
                    if matched {
                        if pIdx == pathBytes.endIndex {
                            return (volume, path[path.endIndex...])
                        }
                        if pathBytes[pIdx] == 0x2F {
                            return (volume, path[pIdx...])
                        }
                    }
                }
            }
        }
        return (context.startupVolume, path[...])
    }

    static func hfs(_ path: String, isDirectory: Bool, context: PathContext) -> String {
        let (volume, rest) = splitSubstring(path, context: context)
        // HFS separates with colons, so a colon in a name shows up as a slash.
        let volBytes = volume.name.utf8
        let restBytes = rest.utf8
        let maxCount = volBytes.count + restBytes.count + 3
        return String(unsafeUninitializedCapacity: maxCount) { dst in
            var o = 0
            for byte in volBytes {
                dst[o] = byte
                o += 1
            }
            var hasComponents = false
            var inComponent = false
            for byte in restBytes {
                if byte == 0x2F {
                    inComponent = false
                } else {
                    if !inComponent {
                        dst[o] = 0x3A
                        o += 1
                        inComponent = true
                        hasComponents = true
                    }
                    dst[o] = byte == 0x3A ? 0x2F : byte
                    o += 1
                }
            }
            if isDirectory || !hasComponents {
                dst[o] = 0x3A
                o += 1
            }
            return o
        }
    }

    static func windows(_ path: String, context: PathContext) -> String {
        let (volume, rest) = splitSubstring(path, context: context)
        if let remote = volume.remoteURL, let host = remote.host() {
            let share = remote.path(percentEncoded: false).split(separator: "/")
            var result = #"\\"#
            result.reserveCapacity(host.utf8.count + rest.utf8.count + 16)
            result.append(host)
            for part in share {
                result.append(#"\"#)
                result.append(contentsOf: part)
            }
            for part in rest.split(separator: "/") {
                result.append(#"\"#)
                result.append(contentsOf: part)
            }
            return result
        }
        let pathBytes = path.utf8
        return String(unsafeUninitializedCapacity: pathBytes.count + 2) { dst in
            dst[0] = 0x5C
            var o = 1
            var hasComponent = false
            var inComponent = false
            for byte in pathBytes {
                if byte == 0x2F {
                    inComponent = false
                } else {
                    if !inComponent {
                        if hasComponent {
                            dst[o] = 0x5C
                            o += 1
                        }
                        inComponent = true
                        hasComponent = true
                    }
                    dst[o] = byte
                    o += 1
                }
            }
            return o
        }
    }

    static func smbURL(_ path: String, context: PathContext) throws -> String {
        let (volume, rest) = splitSubstring(path, context: context)
        guard let remote = volume.remoteURL else { throw FormatError.notOnNetworkVolume(path) }
        var url = remote
        for component in rest.split(separator: "/") { url.append(path: component) }
        return url.absoluteString
    }
}
