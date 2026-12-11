import Foundation
import Synchronization
import UniformTypeIdentifiers

// MARK: Visibility rules

/// When a rule’s items appear. Evaluated by the extension while Finder waits, so every
/// condition looks only at the URLs (names, extensions, a trailing slash for folders).
public struct VisibilityRule: Codable, Hashable, Sendable {
    public enum Match: String, Codable, CaseIterable, Sendable {
        case all, any
        public var title: String { self == .all ? "All conditions" : "Any condition" }
    }

    public var match: Match
    public var conditions: [Condition]

    public init(match: Match = .all, conditions: [Condition] = []) {
        self.match = match
        self.conditions = conditions
    }

    /// No conditions: always shown.
    public func matches(kind: MenuKind, selection: [URL]) -> Bool {
        var traits = SelectionTraits(selection: selection)
        return matches(kind: kind, traits: &traits)
    }

    func matches(kind: MenuKind, traits: inout SelectionTraits) -> Bool {
        guard !conditions.isEmpty else { return true }
        if conditions.count == 1 {
            return conditions[0].matches(kind: kind, traits: &traits)
        }
        // Evaluate cheaper predicates first so O(1) and extension checks short-circuit before filename or regex scans.
        var isOrdered = true
        var prevPriority = conditions[0].evaluationPriority
        for i in 1..<conditions.count {
            let priority = conditions[i].evaluationPriority
            if priority < prevPriority {
                isOrdered = false
                break
            }
            prevPriority = priority
        }
        if isOrdered {
            if match == .all {
                for condition in conditions {
                    if !condition.matches(kind: kind, traits: &traits) { return false }
                }
                return true
            }
            for condition in conditions {
                if condition.matches(kind: kind, traits: &traits) { return true }
            }
            return false
        }
        var currentPriority = Int.min
        while true {
            var nextPriority = Int.max
            for condition in conditions {
                let priority = condition.evaluationPriority
                if priority > currentPriority && priority < nextPriority {
                    nextPriority = priority
                }
            }
            if nextPriority == Int.max { break }
            for condition in conditions where condition.evaluationPriority == nextPriority {
                let matched = condition.matches(kind: kind, traits: &traits)
                if match == .all {
                    if !matched { return false }
                } else if matched {
                    return true
                }
            }
            currentPriority = nextPriority
        }
        return match == .all
    }
}

/// Lazily computed properties of a Finder selection, reused across all rules and entries in one evaluation.
struct SelectionTraits {
    static let fileBit: UInt8 = 1 << 0
    static let folderBit: UInt8 = 1 << 1
    static let appBit: UInt8 = 1 << 2
    static let packageBit: UInt8 = 1 << 3

    let selection: [URL]
    var isEmpty: Bool { selection.isEmpty }
    var count: Int { selection.count }

    private var computedDirectoryFlags = false
    private var _allFiles = false
    private var _allFolders = false
    private var _hasDirectories = false

    private var computedExtensionInfo = false
    private var _kindsPresent: UInt8 = 0
    private var _allDirectoriesAreFolders = false
    private var _distinctLowercasedExtensions: Set<String> = []
    private var _distinctRawExtensions: [Data: String] = [:]

    private var _allArchives: Bool?
    private var _names: [String] = []

    init(selection: [URL]) {
        self.selection = selection
    }

    var allFiles: Bool {
        mutating get {
            ensureDirectoryFlags()
            return _allFiles
        }
    }

    var allFolders: Bool {
        mutating get {
            ensureDirectoryFlags()
            return _allFolders
        }
    }

    var hasDirectories: Bool {
        mutating get {
            ensureDirectoryFlags()
            return _hasDirectories
        }
    }

    var kindsPresent: UInt8 {
        mutating get {
            ensureExtensionInfo()
            return _kindsPresent
        }
    }

    var allDirectoriesAreFolders: Bool {
        mutating get {
            ensureExtensionInfo()
            return _allDirectoriesAreFolders
        }
    }

    var distinctLowercasedExtensions: Set<String> {
        mutating get {
            ensureExtensionInfo()
            return _distinctLowercasedExtensions
        }
    }

    /// Non-directory extensions keyed by exact raw UTF-8 bytes so canonically equivalent
    /// Unicode spellings (NFC vs NFD) stay distinct for UTType resolution.
    var distinctRawExtensions: [Data: String] {
        mutating get {
            ensureExtensionInfo()
            return _distinctRawExtensions
        }
    }

    var allArchives: Bool {
        mutating get {
            if let cached = _allArchives { return cached }
            guard allFiles else {
                _allArchives = false
                return false
            }
            let result = allNamesSatisfy { Archiver.archiveExtension(of: $0) != nil }
            _allArchives = result
            return result
        }
    }

    /// Evaluates `predicate` over selected filenames in order, extracting and caching filenames
    /// incrementally so an early mismatch avoids extracting the remaining URLs.
    mutating func allNamesSatisfy(_ predicate: (String) -> Bool) -> Bool {
        let total = selection.count
        guard total > 0 else { return false }
        let cachedCount = _names.count
        for i in 0..<cachedCount {
            if !predicate(_names[i]) { return false }
        }
        if cachedCount < total {
            if cachedCount == 0 {
                let first = Self.fileName(of: selection[0])
                _names.append(first)
                if !predicate(first) { return false }
                if total > 1 {
                    _names.reserveCapacity(total)
                    for i in 1..<total {
                        let name = Self.fileName(of: selection[i])
                        _names.append(name)
                        if !predicate(name) { return false }
                    }
                }
                return true
            }
            if _names.capacity < total {
                _names.reserveCapacity(total)
            }
            for i in cachedCount..<total {
                let name = Self.fileName(of: selection[i])
                _names.append(name)
                if !predicate(name) { return false }
            }
        }
        return true
    }

    private mutating func ensureDirectoryFlags() {
        guard !computedDirectoryFlags else { return }
        computedDirectoryFlags = true
        guard !selection.isEmpty else { return }
        var hasDir = false
        var hasFile = false
        for url in selection {
            if Self.isDirectoryURL(url) {
                hasDir = true
            } else {
                hasFile = true
            }
            if hasDir && hasFile { break }
        }
        _hasDirectories = hasDir
        _allFiles = !hasDir
        _allFolders = !hasFile
    }

    private mutating func ensureExtensionInfo() {
        guard !computedExtensionInfo else { return }
        computedExtensionInfo = true
        computedDirectoryFlags = true
        guard !selection.isEmpty else { return }

        var hasDir = false
        var hasFile = false
        var kinds: UInt8 = 0
        var allDirsAreFolders = true
        var lowerExts: Set<String> = []
        var rawFileExts: [Data: String] = [:]
        var seenASCIIFileExts: Set<String> = []
        var seenASCIIDirExts: Set<String> = []

        for url in selection {
            let (isDir, rawExt, isASCII) = Self.extractExtensionInfo(of: url)

            if isDir { hasDir = true } else { hasFile = true }

            if isDir {
                if isASCII, !seenASCIIDirExts.insert(rawExt).inserted { continue }
                let lower = rawExt.lowercased()
                lowerExts.insert(lower)
                if lower == "app" {
                    kinds |= Self.appBit
                    allDirsAreFolders = false
                } else if Condition.packageExtensions.contains(lower) {
                    kinds |= Self.packageBit
                    allDirsAreFolders = false
                } else {
                    kinds |= Self.folderBit
                }
            } else {
                if isASCII, !seenASCIIFileExts.insert(rawExt).inserted { continue }
                let lower = rawExt.lowercased()
                lowerExts.insert(lower)
                if lower == "app" {
                    kinds |= Self.appBit
                } else {
                    kinds |= Self.fileBit
                }
                let key = Data(rawExt.utf8)
                if rawFileExts[key] == nil {
                    rawFileExts[key] = rawExt
                }
            }
        }

        _hasDirectories = hasDir
        _allFiles = !hasDir
        _allFolders = !hasFile
        _kindsPresent = kinds
        _allDirectoriesAreFolders = allDirsAreFolders
        _distinctLowercasedExtensions = lowerExts
        _distinctRawExtensions = rawFileExts
    }

    private static func hasFileURLPrefix(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        buf.count >= 8
            && buf[0] == 0x66 && buf[1] == 0x69 && buf[2] == 0x6C && buf[3] == 0x65
            && buf[4] == 0x3A && buf[5] == 0x2F && buf[6] == 0x2F && buf[7] == 0x2F
    }

    private static func isDirectoryURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return url.hasDirectoryPath }
        var abs = url.absoluteString
        let fast: Bool? = abs.withUTF8 { buf in
            guard hasFileURLPrefix(buf) else { return nil }
            for i in 7..<buf.count {
                let byte = buf[i]
                if byte == 0x3F || byte == 0x23 { return nil }
            }
            return buf[buf.count - 1] == 0x2F
        }
        if let fast { return fast }
        return url.path(percentEncoded: false).utf8.last == 0x2F
    }

    private static func fileName(of url: URL) -> String {
        guard url.isFileURL else { return url.lastPathComponent }
        var abs = url.absoluteString
        let fastName: String? = abs.withUTF8 { buf in
            guard hasFileURLPrefix(buf) else { return nil }
            let pathStart = 7
            var end = buf.count
            while end > pathStart && buf[end - 1] == 0x2F {
                end -= 1
            }
            if end == pathStart { return "/" }
            var start = end
            while start > pathStart {
                let byte = buf[start - 1]
                if byte == 0x2F { break }
                if byte == 0x25 || byte == 0x3F || byte == 0x23 { return nil }
                start -= 1
            }
            let len = end - start
            if (len == 1 && buf[start] == 0x2E) || (len == 2 && buf[start] == 0x2E && buf[start + 1] == 0x2E) {
                return nil
            }
            var check = start
            while check > pathStart {
                check -= 1
                let byte = buf[check]
                if byte == 0x3F || byte == 0x23 { return nil }
            }
            return String(decoding: buf[start..<end], as: UTF8.self)
        }
        if let fastName { return fastName }
        return fileName(fromPath: url.path(percentEncoded: false))
    }

    private static func fileName(fromPath path: String) -> String {
        let bytes = path.utf8
        guard !bytes.isEmpty else { return "" }
        var end = bytes.endIndex
        while end > bytes.startIndex {
            let prev = bytes.index(before: end)
            if bytes[prev] != 0x2F { break }
            end = prev
        }
        if end == bytes.startIndex { return "/" }
        var start = end
        while start > bytes.startIndex {
            let prev = bytes.index(before: start)
            if bytes[prev] == 0x2F { break }
            start = prev
        }
        return String(path[start..<end])
    }

    private static func extractExtensionInfo(of url: URL) -> (isDir: Bool, rawExt: String, isASCII: Bool) {
        guard url.isFileURL else {
            let ext = url.pathExtension
            return (url.hasDirectoryPath, ext, ext.utf8.allSatisfy { $0 < 0x80 })
        }
        var abs = url.absoluteString
        let fast: (Bool, String, Bool)? = abs.withUTF8 { buf in
            guard hasFileURLPrefix(buf) else { return nil }
            let pathStart = 7
            var end = buf.count
            let isDir = end > pathStart && buf[end - 1] == 0x2F
            while end > pathStart && buf[end - 1] == 0x2F {
                end -= 1
            }
            var start = end
            var dotIndex: Int?
            var extASCII = true
            while start > pathStart {
                let prev = start - 1
                let byte = buf[prev]
                if byte == 0x2F { break }
                if byte == 0x25 || byte == 0x3F || byte == 0x23 { return nil }
                if byte == 0x2E && dotIndex == nil {
                    dotIndex = prev
                } else if dotIndex == nil && byte >= 0x80 {
                    extASCII = false
                }
                start = prev
            }
            let len = end - start
            if (len == 1 && buf[start] == 0x2E) || (len == 2 && buf[start] == 0x2E && buf[start + 1] == 0x2E) {
                return nil
            }
            var check = start
            while check > pathStart {
                check -= 1
                let byte = buf[check]
                if byte == 0x3F || byte == 0x23 { return nil }
            }
            if let dot = dotIndex, dot > start {
                let extStart = dot + 1
                if extStart < end {
                    return (isDir, String(decoding: buf[extStart..<end], as: UTF8.self), extASCII)
                }
            }
            return (isDir, "", true)
        }
        if let fast { return fast }
        return extractExtensionInfo(fromPath: url.path(percentEncoded: false))
    }

    private static func extractExtensionInfo(fromPath path: String) -> (isDir: Bool, rawExt: String, isASCII: Bool) {
        let bytes = path.utf8
        var end = bytes.endIndex
        let isDir = end > bytes.startIndex && bytes[bytes.index(before: end)] == 0x2F
        while end > bytes.startIndex && bytes[bytes.index(before: end)] == 0x2F {
            end = bytes.index(before: end)
        }
        var idx = end
        var dotIndex: String.UTF8View.Index?
        var extASCII = true
        while idx > bytes.startIndex {
            let prev = bytes.index(before: idx)
            let byte = bytes[prev]
            if byte == 0x2F { break }
            if byte == 0x2E && dotIndex == nil {
                dotIndex = prev
            } else if dotIndex == nil && byte >= 0x80 {
                extASCII = false
            }
            idx = prev
        }
        if let dot = dotIndex, dot > idx {
            let extStart = bytes.index(after: dot)
            if extStart < end {
                return (isDir, String(path[extStart..<end]), extASCII)
            }
        }
        return (isDir, "", true)
    }
}

public enum ItemKind: String, Codable, CaseIterable, Sendable {
    case file, folder, app, package

    public var title: String { rawValue.capitalized }
}

public enum Condition: Codable, Hashable, Sendable {
    /// Every selected item is of this kind.
    case kind(ItemKind)
    case nameContains(String)
    case nameBeginsWith(String)
    case nameEndsWith(String)
    case nameMatches(regex: String)
    /// Every selected item has one of these extensions (no leading dot, any case).
    case fileExtension([String])
    /// Every selected item’s type conforms to this UTI, e.g. `public.image`.
    case conformsTo(String)
    case count(min: Int, max: Int?)
    case menu(Set<MenuKind>)

    public var title: String {
        switch self {
        case let .kind(kind): "Kind is \(kind.title)"
        case let .nameContains(text): "Name contains “\(text)”"
        case let .nameBeginsWith(text): "Name begins with “\(text)”"
        case let .nameEndsWith(text): "Name ends with “\(text)”"
        case let .nameMatches(regex): "Name matches /\(regex)/"
        case let .fileExtension(list): "Extension is \(list.joined(separator: ", "))"
        case let .conformsTo(uti): "Type is \(UTType(uti)?.localizedDescription ?? uti)"
        case let .count(min, max): max.map { "\(min)–\($0) items selected" } ?? "At least \(min) selected"
        case let .menu(kinds): "Menu is \(kinds.map(\.title).sorted().joined(separator: " or "))"
        }
    }

    public func matches(kind menuKind: MenuKind, selection: [URL]) -> Bool {
        var traits = SelectionTraits(selection: selection)
        return matches(kind: menuKind, traits: &traits)
    }

    var evaluationPriority: Int {
        switch self {
        case .menu, .count: 0
        case .kind, .fileExtension: 1
        case .conformsTo: 2
        case .nameBeginsWith, .nameEndsWith: 3
        case .nameContains: 4
        case .nameMatches: 5
        }
    }

    func matches(kind menuKind: MenuKind, traits: inout SelectionTraits) -> Bool {
        switch self {
        case let .kind(kind):
            guard !traits.isEmpty else { return false }
            let allowed: UInt8 = switch kind {
            case .file: SelectionTraits.fileBit
            case .folder: SelectionTraits.folderBit
            case .app: SelectionTraits.appBit
            case .package: SelectionTraits.packageBit | SelectionTraits.appBit
            }
            return (traits.kindsPresent & ~allowed) == 0
        case let .nameContains(text):
            guard !traits.isEmpty, !text.isEmpty else { return false }
            if let lowerNeedle = Self.asciiLowercasedBytes(text),
               !lowerNeedle.contains(0x69) || !Self.isTurkicLocale() {
                return traits.allNamesSatisfy { Self.asciiCaseInsensitiveContains($0, lowerNeedle: lowerNeedle, fallbackText: text) }
            }
            return traits.allNamesSatisfy { $0.localizedCaseInsensitiveContains(text) }
        case let .nameBeginsWith(text):
            guard !traits.isEmpty else { return false }
            if text.isEmpty { return true }
            let needle = text.lowercased()
            if let lowerNeedle = Self.asciiLowercasedBytes(text) {
                let endsWithCR = lowerNeedle.last == 0x0D
                return traits.allNamesSatisfy {
                    Self.asciiCaseInsensitiveHasPrefix($0, lowerNeedle: lowerNeedle, needleEndsWithCR: endsWithCR, fallbackNeedle: needle)
                }
            }
            return traits.allNamesSatisfy { $0.lowercased().hasPrefix(needle) }
        case let .nameEndsWith(text):
            guard !traits.isEmpty else { return false }
            if text.isEmpty { return true }
            let needle = text.lowercased()
            if let lowerNeedle = Self.asciiLowercasedBytes(text) {
                let startsWithLF = lowerNeedle.first == 0x0A
                return traits.allNamesSatisfy {
                    Self.asciiCaseInsensitiveHasSuffix($0, lowerNeedle: lowerNeedle, needleStartsWithLF: startsWithLF, fallbackNeedle: needle)
                }
            }
            return traits.allNamesSatisfy { $0.lowercased().hasSuffix(needle) }
        case let .nameMatches(pattern):
            guard !traits.isEmpty, let regex = Self.cachedRegex(for: pattern) else { return false }
            return traits.allNamesSatisfy { regex.matches($0) }
        case let .fileExtension(list):
            guard !traits.isEmpty else { return false }
            var allowed = Set<String>(minimumCapacity: list.count)
            for ext in list {
                allowed.insert(Self.normalizedExtension(ext))
            }
            return traits.distinctLowercasedExtensions.isSubset(of: allowed)
        case let .conformsTo(identifier):
            guard !traits.isEmpty, let target = Self.cachedUTType(identifier: identifier) else { return false }
            if traits.hasDirectories {
                guard UTType.folder.conforms(to: target), traits.allDirectoriesAreFolders else { return false }
            }
            for (key, ext) in traits.distinctRawExtensions {
                guard let type = Self.cachedFileType(for: ext, rawKey: key), type.conforms(to: target) else { return false }
            }
            return true
        case let .count(min, max):
            return traits.count >= min && max.map { traits.count <= $0 } ?? true
        case let .menu(kinds):
            return kinds.contains(menuKind)
        }
    }

    private static let fileTypeCache = Mutex<[Data: UTType?]>([:])
    private static let identifierTypeCache = Mutex<[String: UTType?]>([:])
    private static let regexCache = Mutex<[String: CompiledRegex?]>([:])

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func asciiLowercasedBytes(_ text: String) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            if byte >= 0x80 { return nil }
            result.append(asciiLower(byte))
        }
        return result
    }

    private static func isTurkicLocale() -> Bool {
        let code = Locale.current.language.languageCode?.identifier
        return code == "tr" || code == "az"
    }

    private static func normalizedExtension(_ ext: String) -> String {
        let bytes = ext.utf8
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end && (bytes[start] == 0x2E || bytes[start] == 0x20) {
            start = bytes.index(after: start)
        }
        while end > start {
            let prev = bytes.index(before: end)
            if bytes[prev] != 0x2E && bytes[prev] != 0x20 { break }
            end = prev
        }
        return ext[start..<end].lowercased()
    }

    private static func asciiCaseInsensitiveContains(_ name: String, lowerNeedle: [UInt8], fallbackText: String) -> Bool {
        let needleCount = lowerNeedle.count
        var copy = name
        let fastResult: Bool? = copy.withUTF8 { buf in
            let nameCount = buf.count
            for i in 0..<nameCount where buf[i] >= 0x80 { return nil }
            guard nameCount >= needleCount else { return false }
            let first = lowerNeedle[0]
            let limit = nameCount - needleCount
            var i = 0
            while i <= limit {
                if asciiLower(buf[i]) == first {
                    var j = 1
                    while j < needleCount && asciiLower(buf[i + j]) == lowerNeedle[j] {
                        j += 1
                    }
                    if j == needleCount { return true }
                }
                i += 1
            }
            return false
        }
        return fastResult ?? name.localizedCaseInsensitiveContains(fallbackText)
    }

    private static func asciiCaseInsensitiveHasPrefix(_ name: String, lowerNeedle: [UInt8],
                                                      needleEndsWithCR: Bool, fallbackNeedle: String) -> Bool {
        let needleCount = lowerNeedle.count
        var copy = name
        let fastResult: Bool? = copy.withUTF8 { buf in
            let nameCount = buf.count
            if nameCount < needleCount {
                for i in 0..<nameCount where buf[i] >= 0x80 { return nil }
                return false
            }
            for i in 0..<needleCount {
                let byte = buf[i]
                if byte >= 0x80 { return nil }
                if asciiLower(byte) != lowerNeedle[i] { return false }
            }
            if nameCount > needleCount {
                let next = buf[needleCount]
                if next >= 0x80 || (needleEndsWithCR && next == 0x0A) { return nil }
            }
            return true
        }
        return fastResult ?? name.lowercased().hasPrefix(fallbackNeedle)
    }

    private static func asciiCaseInsensitiveHasSuffix(_ name: String, lowerNeedle: [UInt8],
                                                      needleStartsWithLF: Bool, fallbackNeedle: String) -> Bool {
        let needleCount = lowerNeedle.count
        var copy = name
        let fastResult: Bool? = copy.withUTF8 { buf in
            let nameCount = buf.count
            if nameCount < needleCount {
                for i in 0..<nameCount where buf[i] >= 0x80 { return nil }
                return false
            }
            let offset = nameCount - needleCount
            for i in 0..<needleCount {
                let byte = buf[offset + i]
                if byte >= 0x80 { return nil }
                if asciiLower(byte) != lowerNeedle[i] { return false }
            }
            if offset > 0 {
                let prev = buf[offset - 1]
                if prev >= 0x80 || (needleStartsWithLF && prev == 0x0D) { return nil }
            }
            return true
        }
        return fastResult ?? name.lowercased().hasSuffix(fallbackNeedle)
    }

    private static func cachedFileType(for filenameExtension: String, rawKey: Data) -> UTType? {
        if let hit = fileTypeCache.withLock({ $0[rawKey] }) { return hit }
        let resolved = UTType(filenameExtension: filenameExtension)
        fileTypeCache.withLock { cache in
            if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
            cache.updateValue(resolved, forKey: rawKey)
        }
        return resolved
    }

    private static func cachedUTType(identifier: String) -> UTType? {
        if let hit = identifierTypeCache.withLock({ $0[identifier] }) { return hit }
        let resolved = UTType(identifier)
        identifierTypeCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
            cache.updateValue(resolved, forKey: identifier)
        }
        return resolved
    }

    private static func cachedRegex(for pattern: String) -> CompiledRegex? {
        if let hit = regexCache.withLock({ $0[pattern] }) { return hit }
        let resolved: CompiledRegex? = (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])).map {
            CompiledRegex(nsRegex: $0, asciiFastPath: ASCIIGlushkovRegex.compile(pattern))
        }
        regexCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
            cache.updateValue(resolved, forKey: pattern)
        }
        return resolved
    }

    private struct CompiledRegex: Sendable {
        let nsRegex: NSRegularExpression
        let asciiFastPath: ASCIIGlushkovRegex?

        func matches(_ fileName: String) -> Bool {
            if let asciiFastPath, let result = asciiFastPath.matchesASCII(fileName) {
                return result
            }
            return nsRegex.rangeOfFirstMatch(in: fileName, range: NSRange(location: 0, length: fileName.utf16.count)).location != NSNotFound
        }
    }

    /// 64-state bit-parallel Glushkov NFA for case-insensitive printable-ASCII regexes.
    /// Avoids Swift-to-NSString UTF-16 bridging and ObjC allocations; patterns or filenames
    /// outside this subset fall back to `NSRegularExpression`.
    private struct ASCIIGlushkovRegex: Sendable {
        let byteMask: [UInt64]
        let follow: [UInt64]
        let first: UInt64
        let accept: UInt64
        let matchesEmpty: Bool
        let anchoredStart: Bool
        let anchoredEnd: Bool

        func matchesASCII(_ name: String) -> Bool? {
            var copy = name
            return copy.withUTF8 { buf in
                let count = buf.count
                for i in 0..<count {
                    let byte = buf[i]
                    if byte < 0x20 || byte >= 0x80 { return nil }
                }
                if matchesEmpty && (!anchoredStart || !anchoredEnd || count == 0) {
                    return true
                }
                guard count > 0 else { return false }
                return byteMask.withUnsafeBufferPointer { maskPtr in
                    follow.withUnsafeBufferPointer { followPtr in
                        var active = first
                        for i in 0..<count {
                            let matched = active & maskPtr[Int(buf[i])]
                            if !anchoredEnd && (matched & accept) != 0 {
                                return true
                            }
                            if i == count - 1 {
                                return (matched & accept) != 0
                            }
                            var next: UInt64 = anchoredStart ? 0 : first
                            var remaining = matched
                            while remaining != 0 {
                                let pos = remaining.trailingZeroBitCount
                                remaining &= remaining - 1
                                next |= followPtr[pos]
                            }
                            if next == 0 { return false }
                            active = next
                        }
                        return false
                    }
                }
            }
        }

        static func compile(_ pattern: String) -> ASCIIGlushkovRegex? {
            let bytes = Array(pattern.utf8)
            guard !bytes.isEmpty else { return nil }
            for byte in bytes where byte >= 0x80 { return nil }

            var startIdx = 0
            var endIdx = bytes.count
            var anchoredStart = false
            var anchoredEnd = false

            if bytes[startIdx] == 0x5E {
                anchoredStart = true
                startIdx += 1
            }
            if endIdx > startIdx && bytes[endIdx - 1] == 0x24 {
                var slashes = 0
                var k = endIdx - 2
                while k >= startIdx && bytes[k] == 0x5C {
                    slashes += 1
                    k -= 1
                }
                if slashes.isMultiple(of: 2) {
                    anchoredEnd = true
                    endIdx -= 1
                }
            }

            // Anchors at top level bind per branch when '|' appears outside groups (e.g. ^a|b$).
            // Let the parser itself reject top-level alternation when anchored so character-class
            // syntax (escapes, double negation `[^^]`, leading `]`, etc.) always matches the compiler.
            var compiler = Compiler(bytes: bytes, pos: startIdx, end: endIdx)
            guard let frag = compiler.parseAlternation(rejectAlternation: anchoredStart || anchoredEnd),
                  compiler.pos == endIdx else { return nil }
            return ASCIIGlushkovRegex(
                byteMask: compiler.byteMask,
                follow: compiler.follow,
                first: frag.first,
                accept: frag.last,
                matchesEmpty: frag.nullable,
                anchoredStart: anchoredStart,
                anchoredEnd: anchoredEnd
            )
        }

        private struct Fragment {
            var first: UInt64
            var last: UInt64
            var nullable: Bool
        }

        private struct CharSet {
            var lo: UInt64 = 0
            var hi: UInt64 = 0

            mutating func insert(_ byte: UInt8) {
                if byte < 64 {
                    lo |= UInt64(1) &<< byte
                } else if byte < 128 {
                    hi |= UInt64(1) &<< (byte - 64)
                }
            }

            mutating func insertCaseInsensitive(_ byte: UInt8) {
                insert(byte)
                if byte >= 0x41 && byte <= 0x5A {
                    insert(byte | 0x20)
                } else if byte >= 0x61 && byte <= 0x7A {
                    insert(byte & ~0x20)
                }
            }

            mutating func formUnion(_ other: CharSet) {
                lo |= other.lo
                hi |= other.hi
            }

            var inverted: CharSet { CharSet(lo: ~lo, hi: ~hi) }

            static let digit: CharSet = {
                var set = CharSet()
                for byte: UInt8 in 0x30...0x39 { set.insert(byte) }
                return set
            }()

            static let word: CharSet = {
                var set = CharSet()
                for byte: UInt8 in 0x30...0x39 { set.insert(byte) }
                for byte: UInt8 in 0x41...0x5A { set.insert(byte) }
                for byte: UInt8 in 0x61...0x7A { set.insert(byte) }
                set.insert(0x5F)
                return set
            }()

            static let space: CharSet = {
                var set = CharSet()
                for byte: UInt8 in [9, 10, 11, 12, 13, 32] { set.insert(byte) }
                return set
            }()

            static let dot: CharSet = {
                var set = CharSet(lo: ~0, hi: ~0)
                set.lo &= ~(UInt64(1) &<< 10)
                set.lo &= ~(UInt64(1) &<< 11)
                set.lo &= ~(UInt64(1) &<< 12)
                set.lo &= ~(UInt64(1) &<< 13)
                return set
            }()
        }

        private struct Compiler {
            let bytes: [UInt8]
            var pos: Int
            let end: Int
            var byteMask = [UInt64](repeating: 0, count: 128)
            var follow: [UInt64] = []

            private mutating func addState(_ set: CharSet) -> Int? {
                let idx = follow.count
                guard idx < 64 else { return nil }
                follow.append(0)
                let bit = UInt64(1) &<< idx
                var lo = set.lo
                while lo != 0 {
                    let byte = lo.trailingZeroBitCount
                    lo &= lo - 1
                    byteMask[byte] |= bit
                }
                var hi = set.hi
                while hi != 0 {
                    let byte = hi.trailingZeroBitCount
                    hi &= hi - 1
                    byteMask[64 + byte] |= bit
                }
                return idx
            }

            private mutating func addEdge(from sources: UInt64, to targets: UInt64) {
                var remaining = sources
                while remaining != 0 {
                    let idx = remaining.trailingZeroBitCount
                    remaining &= remaining - 1
                    follow[idx] |= targets
                }
            }

            private mutating func concat(_ lhs: Fragment, _ rhs: Fragment) -> Fragment {
                addEdge(from: lhs.last, to: rhs.first)
                return Fragment(
                    first: lhs.nullable ? (lhs.first | rhs.first) : lhs.first,
                    last: rhs.nullable ? (lhs.last | rhs.last) : rhs.last,
                    nullable: lhs.nullable && rhs.nullable
                )
            }

            mutating func parseAlternation(rejectAlternation: Bool = false) -> Fragment? {
                guard var left = parseConcat() else { return nil }
                while pos < end && bytes[pos] == 0x7C {
                    if rejectAlternation { return nil }
                    pos += 1
                    guard let right = parseConcat() else { return nil }
                    left = Fragment(
                        first: left.first | right.first,
                        last: left.last | right.last,
                        nullable: left.nullable || right.nullable
                    )
                }
                return left
            }

            mutating func parseConcat() -> Fragment? {
                var result: Fragment?
                while pos < end {
                    let byte = bytes[pos]
                    if byte == 0x7C || byte == 0x29 { break }
                    if byte == 0x5E || byte == 0x24 { return nil }
                    guard let piece = parseQuantified() else { return nil }
                    result = result.map { concat($0, piece) } ?? piece
                }
                return result ?? Fragment(first: 0, last: 0, nullable: true)
            }

            mutating func parseQuantified() -> Fragment? {
                let atomStart = pos
                guard var frag = parseAtom() else { return nil }
                guard pos < end else { return frag }

                let quantifier = bytes[pos]
                if quantifier == 0x3F {
                    pos += 1
                    if pos < end && (bytes[pos] == 0x3F || bytes[pos] == 0x2B) { return nil }
                    frag.nullable = true
                    return frag
                }
                if quantifier == 0x2A {
                    pos += 1
                    if pos < end && (bytes[pos] == 0x3F || bytes[pos] == 0x2B) { return nil }
                    addEdge(from: frag.last, to: frag.first)
                    frag.nullable = true
                    return frag
                }
                if quantifier == 0x2B {
                    pos += 1
                    if pos < end && (bytes[pos] == 0x3F || bytes[pos] == 0x2B) { return nil }
                    addEdge(from: frag.last, to: frag.first)
                    return frag
                }
                if quantifier == 0x7B {
                    guard let (minCount, maxCount) = parseBraceQuantifier() else { return nil }
                    if pos < end && (bytes[pos] == 0x3F || bytes[pos] == 0x2B) { return nil }
                    let afterQuantifier = pos
                    if minCount == 0 && maxCount == 0 {
                        return Fragment(first: 0, last: 0, nullable: true)
                    }
                    if minCount == 0 && maxCount == nil {
                        addEdge(from: frag.last, to: frag.first)
                        frag.nullable = true
                        return frag
                    }
                    let totalCopies = maxCount ?? minCount
                    guard totalCopies <= 32 else { return nil }

                    var lastCopy = frag
                    if minCount == 0 {
                        lastCopy.nullable = true
                    }
                    var acc = lastCopy
                    for copyIdx in 1..<totalCopies {
                        pos = atomStart
                        guard var copy = parseAtom() else { return nil }
                        if copyIdx >= minCount {
                            copy.nullable = true
                        }
                        lastCopy = copy
                        acc = concat(acc, copy)
                    }
                    if maxCount == nil {
                        addEdge(from: lastCopy.last, to: lastCopy.first)
                    }
                    pos = afterQuantifier
                    return acc
                }
                return frag
            }

            private mutating func parseBraceQuantifier() -> (Int, Int?)? {
                guard pos < end && bytes[pos] == 0x7B else { return nil }
                let saved = pos
                pos += 1
                guard let minVal = parseDigits(), pos < end else { pos = saved; return nil }
                if bytes[pos] == 0x7D {
                    pos += 1
                    return (minVal, minVal)
                }
                guard bytes[pos] == 0x2C else { pos = saved; return nil }
                pos += 1
                if pos < end && bytes[pos] == 0x7D {
                    pos += 1
                    return (minVal, nil)
                }
                guard let maxVal = parseDigits(), pos < end, bytes[pos] == 0x7D, maxVal >= minVal else {
                    pos = saved
                    return nil
                }
                pos += 1
                return (minVal, maxVal)
            }

            private mutating func parseDigits() -> Int? {
                var value = 0
                var count = 0
                while pos < end && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                    value = value * 10 + Int(bytes[pos] - 0x30)
                    if value > 64 { return nil }
                    pos += 1
                    count += 1
                }
                return count > 0 ? value : nil
            }

            private mutating func parseAtom() -> Fragment? {
                guard pos < end else { return nil }
                let byte = bytes[pos]
                switch byte {
                case 0x28:
                    pos += 1
                    if pos < end && bytes[pos] == 0x3F {
                        guard pos + 1 < end && bytes[pos + 1] == 0x3A else { return nil }
                        pos += 2
                    }
                    guard let inner = parseAlternation(), pos < end, bytes[pos] == 0x29 else { return nil }
                    pos += 1
                    return inner
                case 0x5B:
                    guard let set = parseCharClass(), let idx = addState(set) else { return nil }
                    let bit = UInt64(1) &<< idx
                    return Fragment(first: bit, last: bit, nullable: false)
                case 0x2E:
                    pos += 1
                    guard let idx = addState(.dot) else { return nil }
                    let bit = UInt64(1) &<< idx
                    return Fragment(first: bit, last: bit, nullable: false)
                case 0x5C:
                    guard let set = parseEscape(), let idx = addState(set) else { return nil }
                    let bit = UInt64(1) &<< idx
                    return Fragment(first: bit, last: bit, nullable: false)
                case 0x2A, 0x2B, 0x3F, 0x7B, 0x7D, 0x29, 0x7C, 0x5E, 0x24:
                    return nil
                default:
                    pos += 1
                    var set = CharSet()
                    set.insertCaseInsensitive(byte)
                    guard let idx = addState(set) else { return nil }
                    let bit = UInt64(1) &<< idx
                    return Fragment(first: bit, last: bit, nullable: false)
                }
            }

            private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            }

            private mutating func parseEscape() -> CharSet? {
                guard pos + 1 < end && bytes[pos] == 0x5C else { return nil }
                let next = bytes[pos + 1]
                pos += 2
                switch next {
                case 0x64: return .digit
                case 0x44: return CharSet.digit.inverted
                case 0x77: return .word
                case 0x57: return CharSet.word.inverted
                case 0x73: return .space
                case 0x53: return CharSet.space.inverted
                case 0x74:
                    var set = CharSet()
                    set.insert(0x09)
                    return set
                default:
                    guard !Self.isASCIIAlphaNum(next) else { return nil }
                    var set = CharSet()
                    set.insertCaseInsensitive(next)
                    return set
                }
            }

            private mutating func parseCharClass() -> CharSet? {
                guard pos < end && bytes[pos] == 0x5B else { return nil }
                pos += 1
                var negated = false
                if pos < end && bytes[pos] == 0x5E {
                    negated = true
                    pos += 1
                }
                var set = CharSet()
                var hasItem = false
                while pos < end {
                    let byte = bytes[pos]
                    if byte == 0x5D && hasItem {
                        pos += 1
                        return negated ? set.inverted : set
                    }
                    if byte == 0x5B { return nil }
                    if byte == 0x26 && pos + 1 < end && bytes[pos + 1] == 0x26 { return nil }
                    if byte == 0x2D && pos + 1 < end && bytes[pos + 1] == 0x2D { return nil }
                    hasItem = true

                    let startByte: UInt8
                    if byte == 0x5C {
                        guard pos + 1 < end else { return nil }
                        let esc = bytes[pos + 1]
                        switch esc {
                        case 0x64:
                            set.formUnion(.digit)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        case 0x44:
                            set.formUnion(CharSet.digit.inverted)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        case 0x77:
                            set.formUnion(.word)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        case 0x57:
                            set.formUnion(CharSet.word.inverted)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        case 0x73:
                            set.formUnion(.space)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        case 0x53:
                            set.formUnion(CharSet.space.inverted)
                            pos += 2
                            if pos < end && bytes[pos] == 0x2D { return nil }
                            continue
                        default:
                            guard !Self.isASCIIAlphaNum(esc) else { return nil }
                            startByte = esc
                            pos += 2
                        }
                    } else {
                        startByte = byte
                        pos += 1
                    }

                    if pos + 1 < end && bytes[pos] == 0x2D && bytes[pos + 1] != 0x5D {
                        pos += 1
                        let endByte: UInt8
                        if bytes[pos] == 0x5C {
                            guard pos + 1 < end else { return nil }
                            let esc = bytes[pos + 1]
                            guard !Self.isASCIIAlphaNum(esc) else { return nil }
                            endByte = esc
                            pos += 2
                        } else {
                            if bytes[pos] == 0x5B { return nil }
                            endByte = bytes[pos]
                            pos += 1
                        }
                        guard startByte <= endByte else { return nil }
                        for code in startByte...endByte { set.insertCaseInsensitive(code) }
                        if pos < end && bytes[pos] == 0x2D { return nil }
                    } else {
                        set.insertCaseInsensitive(startByte)
                    }
                }
                return nil
            }
        }
    }

    static let packageExtensions: Set<String> = ["bundle", "framework", "plugin", "pkg", "rtfd", "xcodeproj",
                                                  "photoslibrary", "musiclibrary", "key", "pages", "numbers", "playground"]

    /// Judged from the name only: ".app" is an app, known bundle extensions are packages.
    static func kind(of url: URL) -> ItemKind {
        let ext = url.pathExtension.lowercased()
        if ext == "app" { return .app }
        if url.hasDirectoryPath { return packageExtensions.contains(ext) ? .package : .folder }
        return .file
    }
}

extension MenuKind {
    public var title: String {
        switch self {
        case .items: "Items"
        case .container: "Empty Space"
        case .sidebar: "Sidebar"
        case .toolbar: "Toolbar"
        }
    }
}

// MARK: Layout

/// Built-in commands the editor can place. Some expand into submenus of things the host
/// discovers (templates, editors, scripts).
public enum BuiltIn: String, Codable, CaseIterable, Sendable {
    case copyPath, newFile, makeSymlink, openInTerminal, openWith, rename, dates, permissions, flags, checksums,
         accessControl, compareFiles, compareFolders, showSizes, compress, scripts

    public var title: String {
        switch self {
        case .copyPath: "Copy Path ▸"
        case .newFile: "New File ▸"
        case .makeSymlink: "Make Symlink"
        case .openInTerminal: "Open in Terminal"
        case .openWith: "Open in Editor ▸"
        case .rename: "Batch Rename…"
        case .dates: "Change Dates…"
        case .permissions: "Permissions…"
        case .flags: "Toggle Flag ▸"
        case .checksums: "Checksums…"
        case .accessControl: "Access Control…"
        case .compareFiles: "Compare Files"
        case .compareFolders: "Compare Folders…"
        case .showSizes: "Show Sizes…"
        case .compress: "Compress ▸"
        case .scripts: "Scripts ▸"
        }
    }
}

public indirect enum LayoutItem: Codable, Hashable, Sendable {
    case builtIn(BuiltIn)
    /// Opens the selection in an app you chose.
    case app(AppRef)
    case script(path: String)
    case separator
    case submenu(title: String, items: [LayoutItem])
}

/// A layout item plus its per-item options.
public struct LayoutEntry: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var item: LayoutItem
    public var hideIcon = false

    public init(_ item: LayoutItem, hideIcon: Bool = false) {
        self.item = item
        self.hideIcon = hideIcon
    }
}

public struct MenuRule: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var enabled = true
    public var visibility: VisibilityRule
    public var entries: [LayoutEntry]

    public init(name: String, visibility: VisibilityRule = .init(), entries: [LayoutEntry]) {
        self.name = name
        self.visibility = visibility
        self.entries = entries
    }
}

/// The user’s menu, as edited in Settings. Rules show in order; every matching rule adds its
/// items. The host compiles it, with what it discovers, into the `MenuConfig` the extension reads.
public struct MenuLayout: Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var version = MenuLayout.currentVersion
    public var rules: [MenuRule]

    public init(rules: [MenuRule]) { self.rules = rules }

    /// The Phase 3 menu as one always-visible rule.
    public static let standard = MenuLayout(rules: [MenuRule(name: "Everything", entries: [
        .builtIn(.copyPath), .builtIn(.newFile), .builtIn(.makeSymlink), .builtIn(.openInTerminal), .builtIn(.openWith),
        .separator,
        .builtIn(.rename), .builtIn(.dates), .builtIn(.permissions), .builtIn(.flags), .builtIn(.checksums),
        .builtIn(.accessControl), .builtIn(.compareFiles), .builtIn(.compareFolders), .builtIn(.showSizes),
        .separator,
        .builtIn(.compress), .builtIn(.scripts),
    ].map { LayoutEntry($0) })])

    public static var url: URL { MenuConfigStore.directory.appending(path: "MenuLayout.json") }

    public static func load(from url: URL = url) -> MenuLayout {
        guard let data = try? Data(contentsOf: url) else { return .standard }
        let decoder = JSONDecoder()
        if let layout = try? decoder.decode(MenuLayout.self, from: data) {
            return layout.version == currentVersion ? layout : .standard
        }
        guard let layout = try? decoder.decode(MenuLayout.self, from: removingRetiredBuiltIns(data)),
              layout.version == currentVersion else { return .standard }
        return layout
    }

    /// Built-ins that no longer exist. Saved layouts drop them, rather than failing to load and
    /// falling back to the standard menu.
    static let retiredBuiltIns: Set<String> = ["deletePermanently", "expand", "copyTo", "moveTo"]

    /// Removes retired built-ins from saved layout JSON, plus any separators left at the end of a list.
    static func removingRetiredBuiltIns(_ data: Data) -> Data {
        func item(_ value: Any) -> [String: Any]? {
            guard let object = value as? [String: Any] else { return nil }
            return object["item"] as? [String: Any] ?? object
        }
        func isRetired(_ value: Any) -> Bool {
            guard let builtIn = item(value)?["builtIn"] as? [String: Any], let name = builtIn["_0"] as? String else { return false }
            return retiredBuiltIns.contains(name)
        }
        func prune(_ value: Any) -> Any {
            if let array = value as? [Any] {
                var kept = array.filter { !isRetired($0) }
                if kept.count < array.count {
                    while let last = kept.last, item(last)?["separator"] != nil { kept.removeLast() }
                }
                return kept.map(prune)
            }
            if let object = value as? [String: Any] { return object.mapValues(prune) }
            return value
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let cleaned = try? JSONSerialization.data(withJSONObject: prune(json)) else { return data }
        return cleaned
    }

    public func save(to url: URL = MenuLayout.url) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// What the host found on this Mac, for expanding built-ins.
public struct MenuContext: Equatable, Sendable {
    public var templates: [String] = []
    public var openWithApps: [AppRef] = []
    public var terminal: AppRef = .terminal
    public var sevenZip = false
    public var compareTool: AppRef?
    public var scripts: [Script] = []

    public init(templates: [String] = [], openWithApps: [AppRef] = [], terminal: AppRef = .terminal,
                sevenZip: Bool = false, compareTool: AppRef? = nil, scripts: [Script] = []) {
        self.templates = templates
        self.openWithApps = openWithApps
        self.terminal = terminal
        self.sevenZip = sevenZip
        self.compareTool = compareTool
        self.scripts = scripts
    }
}

extension MenuLayout {
    @usableFromInline static let allMenus = Set(MenuKind.allCases)

    public func compile(_ context: MenuContext) -> MenuConfig {
        // All built-ins in this layout expand against the same discovered context.
        var builtInTable: [BuiltIn: [MenuNode]]?
        func builtInNodes(_ builtIn: BuiltIn) -> [MenuNode] {
            let table = builtInTable ?? Self.nodesByBuiltIn(context)
            builtInTable = table
            return table[builtIn] ?? []
        }
        let scriptsByPath: [String: Script] = Dictionary(
            context.scripts.map { ($0.url.path(percentEncoded: false), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let nodes: [MenuNode] = rules.filter(\.enabled).map { rule in
            let children = rule.entries.flatMap { Self.nodes(for: $0, scriptsByPath: scriptsByPath, builtInNodes: builtInNodes) }
            return .group(name: rule.name, visibility: rule.visibility, children: children)
        }
        return MenuConfig(nodes: nodes)
    }

    private static func nodes(for entry: LayoutEntry, scriptsByPath: [String: Script],
                              builtInNodes: (BuiltIn) -> [MenuNode]) -> [MenuNode] {
        let nodes: [MenuNode]
        switch entry.item {
        case .separator: return [.separator]
        case let .builtIn(builtIn): nodes = builtInNodes(builtIn)
        case let .app(app):
            nodes = [.entry(MenuEntry("Open in \(app.name)", symbol: "arrow.up.forward.app", action: .openWith(appPath: app.path),
                                      menus: [.items, .toolbar], requires: .selection))]
        case let .script(path):
            guard let script = scriptsByPath[path] else { return [] }
            nodes = [scriptEntry(script)]
        case let .submenu(title, items):
            let children = items.flatMap {
                Self.nodes(for: LayoutEntry($0, hideIcon: entry.hideIcon), scriptsByPath: scriptsByPath, builtInNodes: builtInNodes)
            }
            nodes = children.isEmpty ? [] : [.submenu(title: title, symbolName: "folder", children: children)]
        }
        return entry.hideIcon ? nodes.map(\.withoutIcons) : nodes
    }

    static func scriptEntry(_ script: Script) -> MenuNode {
        let manifest = script.manifest
        return .entry(MenuEntry(script.title, symbol: manifest.symbol,
                                action: .runScript(path: script.url.path(percentEncoded: false), showsOutput: script.showsOutput),
                                menus: manifest.menus.map(Set.init) ?? allMenus,
                                requires: manifest.requires ?? .none, extensions: manifest.extensions))
    }

    /// Each built-in, exactly as `MenuConfig.makeDefault` builds it.
    public static func nodes(for builtIn: BuiltIn, _ context: MenuContext) -> [MenuNode] {
        nodes(for: builtIn, in: defaultNodes(context))
    }

    /// Expands all built-ins from one default menu for the given context.
    public static func nodesByBuiltIn(_ context: MenuContext) -> [BuiltIn: [MenuNode]] {
        let defaults = defaultNodes(context)
        var result: [BuiltIn: [MenuNode]] = Dictionary(minimumCapacity: BuiltIn.allCases.count)
        for builtIn in BuiltIn.allCases { result[builtIn] = [] }
        for node in defaults {
            switch node {
            case let .submenu(title, _, _):
                switch title {
                case "Copy Path": result[.copyPath, default: []].append(node)
                case "New File": result[.newFile, default: []].append(node)
                case "Open in Editor": result[.openWith, default: []].append(node)
                case "Toggle Flag": result[.flags, default: []].append(node)
                case "Compress": result[.compress, default: []].append(node)
                case "Scripts": result[.scripts, default: []].append(node)
                default: break
                }
            case let .entry(entry):
                switch entry.action {
                case .makeSymlink: result[.makeSymlink, default: []].append(node)
                case .openInTerminal: result[.openInTerminal, default: []].append(node)
                case .rename: result[.rename, default: []].append(node)
                case .editDates: result[.dates, default: []].append(node)
                case .editPermissions: result[.permissions, default: []].append(node)
                case .checksums: result[.checksums, default: []].append(node)
                case .editACL: result[.accessControl, default: []].append(node)
                case .compareFiles: result[.compareFiles, default: []].append(node)
                case .compareFolders: result[.compareFolders, default: []].append(node)
                case .showSizes: result[.showSizes, default: []].append(node)
                default: break
                }
            case .separator, .group:
                break
            }
        }
        return result
    }

    private static func defaultNodes(_ context: MenuContext) -> [MenuNode] {
        MenuConfig.makeDefault(templates: context.templates, openWithApps: context.openWithApps,
                               terminal: context.terminal,
                               sevenZip: context.sevenZip, compareTool: context.compareTool, scripts: context.scripts).nodes
    }

    private static func nodes(for builtIn: BuiltIn, in nodes: [MenuNode]) -> [MenuNode] {
        func entry(where test: (MenuAction) -> Bool) -> [MenuNode] {
            nodes.filter { node in
                if case let .entry(entry) = node { return test(entry.action) }
                return false
            }
        }
        func submenu(_ title: String) -> [MenuNode] {
            nodes.filter { if case let .submenu(t, _, _) = $0 { return t == title } else { return false } }
        }
        switch builtIn {
        case .copyPath: return submenu("Copy Path")
        case .newFile: return submenu("New File")
        case .openWith: return submenu("Open in Editor")
        case .flags: return submenu("Toggle Flag")
        case .compress: return submenu("Compress")
        case .scripts: return submenu("Scripts")
        case .makeSymlink: return entry { $0 == .makeSymlink }
        case .openInTerminal: return entry { if case .openInTerminal = $0 { true } else { false } }
        case .rename: return entry { $0 == .rename }
        case .dates: return entry { $0 == .editDates }
        case .permissions: return entry { $0 == .editPermissions }
        case .checksums: return entry { $0 == .checksums }
        case .accessControl: return entry { $0 == .editACL }
        case .compareFiles: return entry { if case .compareFiles = $0 { true } else { false } }
        case .compareFolders: return entry { $0 == .compareFolders }
        case .showSizes: return entry { $0 == .showSizes }
        }
    }
}

extension MenuNode {
    var withoutIcons: MenuNode {
        switch self {
        case var .entry(entry):
            entry.symbolName = nil
            return .entry(entry)
        case let .submenu(title, _, children): return .submenu(title: title, symbolName: nil, children: children.map(\.withoutIcons))
        case let .group(name, visibility, children): return .group(name: name, visibility: visibility, children: children.map(\.withoutIcons))
        case .separator: return .separator
        }
    }
}
