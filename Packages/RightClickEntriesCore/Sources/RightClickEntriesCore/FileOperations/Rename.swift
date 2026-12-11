import Darwin
import Foundation
import Synchronization

public enum RenameTarget: String, Codable, CaseIterable, Sendable {
    case name, fileExtension, both

    public var title: String {
        switch self {
        case .name: "Name"
        case .fileExtension: "Extension"
        case .both: "Name and Extension"
        }
    }
}

public enum RenamePosition: String, Codable, CaseIterable, Sendable {
    case start, end

    public var title: String { self == .start ? "Start" : "End" }
}

public enum Occurrence: String, Codable, CaseIterable, Sendable {
    case all, first, last

    public var title: String { rawValue.capitalized }
}

public enum TextCase: String, Codable, CaseIterable, Sendable {
    case lower, upper, title, sentence

    public var title: String {
        switch self {
        case .lower: "lowercase"
        case .upper: "UPPERCASE"
        case .title: "Title Case"
        case .sentence: "Sentence case"
        }
    }
}

public enum DateSource: String, Codable, CaseIterable, Sendable {
    case created, modified, now

    public var title: String {
        switch self {
        case .created: "Date Created"
        case .modified: "Date Modified"
        case .now: "Today"
        }
    }
}

/// One step of a batch rename. Rules run in order, each on the previous one’s result.
public enum RenameRule: Codable, Hashable, Sendable {
    case replace(find: String, with: String, caseSensitive: Bool, occurrence: Occurrence, target: RenameTarget)
    /// `template` can use `$1`, `$2`… for capture groups.
    case regex(pattern: String, template: String, caseSensitive: Bool, target: RenameTarget)
    case insert(text: String, at: RenamePosition)
    case remove(count: Int, from: RenamePosition)
    case changeCase(TextCase, target: RenameTarget)
    case trimWhitespace
    case sequence(start: Int, step: Int, padding: Int, separator: String, at: RenamePosition)
    /// `format` is a `DateFormatter` pattern such as `yyyy-MM-dd`.
    case date(format: String, source: DateSource, separator: String, at: RenamePosition)
    /// Replaces the extension; an empty string removes it.
    case setExtension(String)

    public var title: String {
        switch self {
        case .replace: "Replace Text"
        case .regex: "Regular Expression"
        case .insert: "Insert Text"
        case .remove: "Remove Characters"
        case .changeCase: "Change Case"
        case .trimWhitespace: "Trim Spaces"
        case .sequence: "Number Sequence"
        case .date: "Add Date"
        case .setExtension: "Set Extension"
        }
    }
}

public struct RenamePreset: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var rules: [RenameRule]

    public init(name: String, rules: [RenameRule]) {
        self.name = name
        self.rules = rules
    }
}

/// A file going into a rename, with the facts rules may need.
public struct RenameInput: Equatable, Sendable {
    public var url: URL
    public var isDirectory: Bool
    public var created: Date?
    public var modified: Date?

    public init(url: URL, isDirectory: Bool? = nil, created: Date? = nil, modified: Date? = nil) {
        self.url = URL(filePath: PathFormat.posixPath(url))
        self.isDirectory = isDirectory ?? url.hasDirectoryPath
        self.created = created
        self.modified = modified
    }

    private init(normalizedURL: URL, isDirectory: Bool, created: Date?, modified: Date?) {
        self.url = normalizedURL
        self.isDirectory = isDirectory
        self.created = created
        self.modified = modified
    }

    /// Reads the dates rules can use.
    public static func read(_ url: URL) -> RenameInput {
        let path = FileAttributes.fastPosixPath(url)
        let normalized = URL(filePath: path)
        var st = stat()
        if stat(path, &st) == 0 || lstat(path, &st) == 0 {
            return RenameInput(normalizedURL: normalized,
                               isDirectory: (st.st_mode & S_IFMT) == S_IFDIR,
                               created: FileAttributes.date(from: st.st_birthtimespec),
                               modified: FileAttributes.date(from: st.st_mtimespec))
        }
        return RenameInput(normalizedURL: normalized, isDirectory: url.hasDirectoryPath, created: nil, modified: nil)
    }

    /// Reads a batch of inputs in order, using a bounded worker pool for large selections.
    public static func read(_ urls: [URL]) -> [RenameInput] {
        guard urls.count > 32 else { return urls.map { read($0) } }
        let workers = ParallelWork.workerCount(for: urls.count)
        let slices = Mutex<[[RenameInput]]>(Array(repeating: [], count: workers))
        ParallelWork.runChunks(count: urls.count) { worker, range in
            var local: [RenameInput] = []
            local.reserveCapacity(range.count)
            for index in range {
                local.append(read(urls[index]))
            }
            slices.withLock { $0[worker] = local }
        }
        var combined: [RenameInput] = []
        combined.reserveCapacity(urls.count)
        slices.withLock { all in
            for slice in all { combined.append(contentsOf: slice) }
        }
        return combined
    }

    public var name: String { url.lastPathComponent }
    public var folder: URL { url.deletingLastPathComponent() }
}

public enum RenameIssue: Equatable, Sendable, CustomStringConvertible {
    case empty
    case slash
    case tooLong
    case duplicate
    case exists
    case badPattern(String)

    public var description: String {
        switch self {
        case .empty: "The new name is empty."
        case .slash: "Names can’t contain a slash."
        case .tooLong: "The new name is longer than 255 bytes."
        case .duplicate: "Another item would get the same name."
        case .exists: "An item with this name already exists."
        case let .badPattern(message): "Invalid pattern: \(message)"
        }
    }
}

public struct RenamePlan: Equatable, Sendable {
    public struct Item: Equatable, Identifiable, Sendable {
        public var id: Int
        public var source: URL
        public var newName: String
        public var issue: RenameIssue?

        public var isChange: Bool { newName != source.lastPathComponent }
        public var destination: URL { source.deletingLastPathComponent().appending(path: newName) }
    }

    public var items: [Item]

    public init(items: [Item]) { self.items = items }

    public var changes: [Item] { items.filter(\.isChange) }
    public var canApply: Bool { items.contains(where: \.isChange) && items.allSatisfy { $0.issue == nil } }
}

public enum Renamer {
    // MARK: Planning

    /// Computes every new name and flags problems. Reads nothing from disk except through `exists`.
    public static func plan(_ inputs: [RenameInput], rules: [RenameRule], now: Date = Date(),
                            caseSensitive: Bool = false, exists: (URL) -> Bool) -> RenamePlan {
        plan(inputs, rules: rules, now: now, caseSensitive: caseSensitive, checkCancellation: {}, exists: exists)
    }

    /// Allows a superseded preview to stop between items in each planning pass.
    public static func plan(_ inputs: [RenameInput], rules: [RenameRule], now: Date = Date(),
                            caseSensitive: Bool = false, checkCancellation: () throws -> Void,
                            exists: (URL) -> Bool) rethrows -> RenamePlan {
        try checkCancellation()
        let preparedRules: [PreparedRule]?
        let prepareIssue: RenameIssue?
        do {
            preparedRules = try rules.map { try prepare($0, now: now) }
            prepareIssue = nil
        } catch let issue as RenameIssue {
            preparedRules = nil
            prepareIssue = issue
        } catch {
            preparedRules = nil
            prepareIssue = .badPattern("\(error)")
        }

        let count = inputs.count
        var items: [RenamePlan.Item] = []
        items.reserveCapacity(count)
        var folderPaths: [String] = []
        folderPaths.reserveCapacity(count)
        var sourceNames: [String] = []
        sourceNames.reserveCapacity(count)
        var isChanged: [Bool] = []
        isChanged.reserveCapacity(count)

        for index in 0..<count {
            try checkCancellation()
            let input = inputs[index]
            let fullPath = input.url.path(percentEncoded: false)
            let (folderPath, sourceName) = splitParentAndName(fullPath)
            folderPaths.append(folderPath)
            sourceNames.append(sourceName)
            if let preparedRules {
                let name = newName(for: input, name: sourceName, index: index, prepared: preparedRules)
                let issue = validate(name)
                items.append(RenamePlan.Item(id: index, source: input.url, newName: name, issue: issue))
                isChanged.append(name != sourceName)
            } else {
                items.append(RenamePlan.Item(id: index, source: input.url, newName: sourceName, issue: prepareIssue))
                isChanged.append(false)
            }
        }

        struct PathKey: Hashable {
            var folderID: Int
            var name: String
        }

        // Map each unique normalized parent folder to a compact Int ID so keys don't allocate full paths.
        var folderKeyToID: [String: Int] = [:]
        var rawFolderToID: [String: Int] = [:]
        var nextFolderID = 1
        var lastFolderPath = ""
        var lastFolderID = 0
        var hasLastFolder = false

        func folderID(for folderPath: String) -> Int {
            if hasLastFolder, folderPath == lastFolderPath { return lastFolderID }
            let id: Int
            if let cached = rawFolderToID[folderPath] {
                id = cached
            } else {
                let normalizedFolder = folderPath == "/" || folderPath.isEmpty
                    ? "/"
                    : normalizeKey(folderPath, caseSensitive: caseSensitive)
                if let existing = folderKeyToID[normalizedFolder] {
                    id = existing
                } else {
                    id = nextFolderID
                    nextFolderID += 1
                    folderKeyToID[normalizedFolder] = id
                }
                rawFolderToID[folderPath] = id
            }
            lastFolderPath = folderPath
            lastFolderID = id
            hasLastFolder = true
            return id
        }

        // Count destinations and collect the places that will free up.
        var counts = [PathKey: Int](minimumCapacity: count)
        var leaving = Set<PathKey>(minimumCapacity: count)
        var destKeys: [PathKey] = []
        destKeys.reserveCapacity(count)
        var srcKeys: [PathKey] = []
        srcKeys.reserveCapacity(count)

        for index in 0..<count {
            try checkCancellation()
            let item = items[index]
            let fID = folderID(for: folderPaths[index])
            let destKey: PathKey
            if item.issue == nil {
                destKey = PathKey(folderID: fID, name: normalizeKey(item.newName, caseSensitive: caseSensitive))
            } else {
                // Invalid names may resolve to another folder (e.g., "..", "a/b"); key by resolved parent + name.
                let (destFolder, destName) = splitParentAndName(item.destination.path(percentEncoded: false))
                destKey = PathKey(folderID: folderID(for: destFolder),
                                  name: normalizeKey(destName, caseSensitive: caseSensitive))
            }
            destKeys.append(destKey)
            counts[destKey, default: 0] += 1
            if isChanged[index] {
                let srcKey = PathKey(folderID: fID, name: normalizeKey(sourceNames[index], caseSensitive: caseSensitive))
                srcKeys.append(srcKey)
                leaving.insert(srcKey)
            } else {
                srcKeys.append(PathKey(folderID: 0, name: ""))
            }
        }

        for index in 0..<count {
            try checkCancellation()
            guard items[index].issue == nil, isChanged[index] else { continue }
            let destinationKey = destKeys[index]
            if counts[destinationKey, default: 0] > 1 {
                items[index].issue = .duplicate
            } else if destinationKey != srcKeys[index], !leaving.contains(destinationKey) {
                let folder = folderPaths[index]
                let destPath = folder == "/" || folder.isEmpty ? "/" + items[index].newName : folder + "/" + items[index].newName
                if exists(URL(filePath: destPath)) {
                    items[index].issue = .exists
                }
            }
        }
        return RenamePlan(items: items)
    }

    private static func splitParentAndName(_ path: String) -> (folder: String, name: String) {
        if path == "/" { return ("", "/") }
        let utf8 = path.utf8
        var index = utf8.endIndex
        while index > utf8.startIndex {
            index = utf8.index(before: index)
            if utf8[index] == 0x2F {  // '/'
                let nameStart = utf8.index(after: index)
                let folder = index == utf8.startIndex ? "/" : String(path[..<index])
                return (folder, String(path[nameStart...]))
            }
        }
        return ("", path)
    }

    private static func normalizeKey(_ text: String, caseSensitive: Bool) -> String {
        var isASCII = true
        var hasUpperASCII = false
        for byte in text.utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if !caseSensitive, byte >= 65 && byte <= 90 {
                hasUpperASCII = true
            }
        }
        if isASCII {
            if caseSensitive || !hasUpperASCII { return text }
            return String(unsafeUninitializedCapacity: text.utf8.count) { buffer in
                var i = 0
                for byte in text.utf8 {
                    buffer[i] = (byte >= 65 && byte <= 90) ? (byte &+ 32) : byte
                    i += 1
                }
                return i
            }
        }
        let precomposed = text.precomposedStringWithCanonicalMapping
        return caseSensitive ? precomposed : precomposed.lowercased()
    }

    static func validate(_ name: String) -> RenameIssue? {
        if name.isEmpty || name == "." || name == ".." { return .empty }
        if name.utf8.contains(0x2F) { return .slash }
        if name.utf8.count > 255 { return .tooLong }
        return nil
    }

    public static func newName(for input: RenameInput, index: Int, rules: [RenameRule], now: Date) throws -> String {
        newName(for: input, name: input.name, index: index, prepared: try rules.map { try prepare($0, now: now) })
    }

    private typealias PreparedRule = (inout NameParts, RenameInput, Int) -> Void

    private static func newName(for input: RenameInput, name: String, index: Int, prepared: [PreparedRule]) -> String {
        var parts = NameParts(name, isDirectory: input.isDirectory)
        for apply in prepared { apply(&parts, input, index) }
        return parts.full
    }

    struct NameParts {
        var base: String
        var ext: String
        let isDirectory: Bool

        init(_ name: String, isDirectory: Bool) {
            self.isDirectory = isDirectory
            guard !isDirectory, !name.isEmpty else {
                self.base = name
                self.ext = ""
                return
            }
            let utf8 = name.utf8
            // Fall back to NSString if the name contains slashes (rare invalid-name edge case).
            if utf8.contains(0x2F) {
                let ext = (name as NSString).pathExtension
                self.ext = ext
                self.base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
                return
            }
            // Match NSString.pathExtension: find last '.', require non-empty tail and at least one non-'.' before it.
            var dotIndex: String.UTF8View.Index?
            var cursor = utf8.endIndex
            while cursor > utf8.startIndex {
                cursor = utf8.index(before: cursor)
                if utf8[cursor] == 0x2E {  // '.'
                    dotIndex = cursor
                    break
                }
            }
            guard let dot = dotIndex else {
                self.base = name
                self.ext = ""
                return
            }
            let afterDot = utf8.index(after: dot)
            guard afterDot < utf8.endIndex else {
                self.base = name
                self.ext = ""
                return
            }
            var hasNonDotBefore = false
            var check = utf8.startIndex
            while check < dot {
                if utf8[check] != 0x2E {
                    hasNonDotBefore = true
                    break
                }
                check = utf8.index(after: check)
            }
            if hasNonDotBefore {
                self.base = String(name[..<dot])
                self.ext = String(name[afterDot...])
            } else {
                self.base = name
                self.ext = ""
            }
        }

        var full: String { ext.isEmpty ? base : "\(base).\(ext)" }

        mutating func edit(_ target: RenameTarget, _ transform: (String) throws -> String) rethrows {
            switch target {
            case .name: base = try transform(base)
            case .fileExtension: ext = try transform(ext)
            case .both:
                let edited = try transform(full)
                // Re-split so later rules see the new extension.
                let reparsed = NameParts(edited, isDirectory: isDirectory)
                base = reparsed.base
                ext = reparsed.ext
            }
        }
    }

    private static func trimAndCollapseWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let utf8 = text.utf8
        var isASCII = true
        var needsCollapse = false
        var prevWasSpace = false
        var firstByte: UInt8 = 0
        var lastByte: UInt8 = 0
        var seenAny = false
        for byte in utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if !seenAny {
                firstByte = byte
                seenAny = true
            }
            lastByte = byte
            let isSpace = byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
            if isSpace && prevWasSpace { needsCollapse = true }
            prevWasSpace = isSpace
        }
        if isASCII {
            let trimLeading = firstByte == 0x20 || firstByte == 0x09
            let trimTrailing = lastByte == 0x20 || lastByte == 0x09
            if !trimLeading && !trimTrailing && !needsCollapse { return text }
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end, utf8[start] == 0x20 || utf8[start] == 0x09 {
                start = utf8.index(after: start)
            }
            while end > start {
                let prev = utf8.index(before: end)
                if utf8[prev] == 0x20 || utf8[prev] == 0x09 {
                    end = prev
                } else {
                    break
                }
            }
            if start == end { return "" }
            if !needsCollapse { return String(text[start..<end]) }
            var out: [UInt8] = []
            out.reserveCapacity(utf8.distance(from: start, to: end))
            var index = start
            while index < end {
                let byte = utf8[index]
                let isSpace = byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
                if isSpace {
                    var next = utf8.index(after: index)
                    var runLength = 1
                    while next < end {
                        let nextByte = utf8[next]
                        if nextByte == 0x20 || (nextByte >= 0x09 && nextByte <= 0x0D) {
                            runLength += 1
                            next = utf8.index(after: next)
                        } else {
                            break
                        }
                    }
                    out.append(runLength >= 2 ? 0x20 : byte)
                    index = next
                } else {
                    out.append(byte)
                    index = utf8.index(after: index)
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var out = ""
        out.reserveCapacity(trimmed.utf8.count)
        let scalars = trimmed.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar.properties.isWhitespace {
                var next = scalars.index(after: index)
                var runLength = 1
                while next < scalars.endIndex, scalars[next].properties.isWhitespace {
                    runLength += 1
                    next = scalars.index(after: next)
                }
                if runLength >= 2 {
                    out.append(" ")
                } else {
                    out.unicodeScalars.append(scalar)
                }
                index = next
            } else {
                out.unicodeScalars.append(scalar)
                index = scalars.index(after: index)
            }
        }
        return out
    }

    /// Builds the regexes and date formatters once per plan, outside the per-file loop.
    private static func prepare(_ rule: RenameRule, now: Date) throws -> PreparedRule {
        switch rule {
        case let .replace(find, replacement, caseSensitive, occurrence, target):
            guard !find.isEmpty else { return { _, _, _ in } }
            return { parts, _, _ in
                parts.edit(target) { replace(find, with: replacement, in: $0, caseSensitive: caseSensitive, occurrence: occurrence) }
            }

        case let .regex(pattern, template, caseSensitive, target):
            guard !pattern.isEmpty else { return { _, _, _ in } }
            let regex: NSRegularExpression
            do {
                regex = try NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
            } catch {
                throw RenameIssue.badPattern((error as NSError).localizedDescription)
            }
            return { parts, _, _ in
                parts.edit(target) { text in
                    regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
                }
            }

        case let .insert(text, position):
            return { parts, _, _ in
                parts.base = position == .start ? text + parts.base : parts.base + text
            }

        case let .remove(count, position):
            return { parts, _, _ in
                let count = max(0, min(count, parts.base.count))
                parts.base = position == .start ? String(parts.base.dropFirst(count)) : String(parts.base.dropLast(count))
            }

        case let .changeCase(textCase, target):
            return { parts, _, _ in parts.edit(target) { change($0, to: textCase) } }

        case .trimWhitespace:
            return { parts, _, _ in
                parts.base = trimAndCollapseWhitespace(parts.base)
            }

        case let .sequence(start, step, padding, separator, position):
            return { parts, _, index in
                let number = start + index * step
                var digits = String(abs(number))
                if digits.count < padding { digits = String(repeating: "0", count: padding - digits.count) + digits }
                let text = number < 0 ? "-" + digits : digits
                parts.base = position == .start ? text + separator + parts.base : parts.base + separator + text
            }

        case let .date(format, source, separator, position):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return { parts, input, _ in
                let date: Date? = switch source {
                case .created: input.created
                case .modified: input.modified
                case .now: now
                }
                guard let date else { return }
                let text = formatter.string(from: date)
                parts.base = position == .start ? text + separator + parts.base : parts.base + separator + text
            }

        case let .setExtension(newExtension):
            let suffix = newExtension.hasPrefix(".") ? String(newExtension.dropFirst()) : newExtension
            return { parts, _, _ in parts.ext = suffix }
        }
    }

    static func replace(_ find: String, with replacement: String, in text: String, caseSensitive: Bool,
                        occurrence: Occurrence) -> String {
        if find.utf8.allSatisfy({ $0 < 0x80 }), text.utf8.allSatisfy({ $0 < 0x80 }) {
            return replaceASCII(find, with: replacement, in: text, caseSensitive: caseSensitive, occurrence: occurrence)
        }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        switch occurrence {
        case .all:
            return text.replacingOccurrences(of: find, with: replacement, options: options)
        case .first, .last:
            let backwards: String.CompareOptions = occurrence == .last ? [.backwards] : []
            guard let range = text.range(of: find, options: options.union(backwards)) else { return text }
            return text.replacingCharacters(in: range, with: replacement)
        }
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte &+ 32) : byte
    }

    private static func replaceASCII(_ find: String, with replacement: String, in text: String,
                                     caseSensitive: Bool, occurrence: Occurrence) -> String {
        let needle = caseSensitive ? Array(find.utf8) : find.utf8.map(asciiLower)
        let needleCount = needle.count
        let hay = Array(text.utf8)
        let hayCount = hay.count
        guard needleCount > 0, hayCount >= needleCount else { return text }

        func matches(at start: Int) -> Bool {
            if caseSensitive {
                for j in 0..<needleCount where hay[start + j] != needle[j] { return false }
            } else {
                for j in 0..<needleCount where asciiLower(hay[start + j]) != needle[j] { return false }
            }
            return true
        }

        let repl = Array(replacement.utf8)
        switch occurrence {
        case .first:
            for i in 0...(hayCount - needleCount) where matches(at: i) {
                var out: [UInt8] = []
                out.reserveCapacity(hayCount - needleCount + repl.count)
                out.append(contentsOf: hay[0..<i])
                out.append(contentsOf: repl)
                out.append(contentsOf: hay[(i + needleCount)..<hayCount])
                return String(decoding: out, as: UTF8.self)
            }
            return text
        case .last:
            for i in stride(from: hayCount - needleCount, through: 0, by: -1) where matches(at: i) {
                var out: [UInt8] = []
                out.reserveCapacity(hayCount - needleCount + repl.count)
                out.append(contentsOf: hay[0..<i])
                out.append(contentsOf: repl)
                out.append(contentsOf: hay[(i + needleCount)..<hayCount])
                return String(decoding: out, as: UTF8.self)
            }
            return text
        case .all:
            var out: [UInt8] = []
            var cursor = 0
            var matched = false
            while cursor <= hayCount - needleCount {
                if matches(at: cursor) {
                    if !matched {
                        out.reserveCapacity(hayCount)
                        out.append(contentsOf: hay[0..<cursor])
                        matched = true
                    }
                    out.append(contentsOf: repl)
                    cursor += needleCount
                } else {
                    if matched { out.append(hay[cursor]) }
                    cursor += 1
                }
            }
            guard matched else { return text }
            if cursor < hayCount { out.append(contentsOf: hay[cursor..<hayCount]) }
            return String(decoding: out, as: UTF8.self)
        }
    }

    static func change(_ text: String, to textCase: TextCase) -> String {
        switch textCase {
        case .lower: return text.lowercased()
        case .upper: return text.uppercased()
        case .title: return text.capitalized
        case .sentence:
            let lowered = text.lowercased()
            guard let first = lowered.first else { return lowered }
            return first.uppercased() + lowered.dropFirst()
        }
    }

    // MARK: Applying

    /// Renames every changed item (two-phase, so swaps and case-only changes work) and
    /// returns the journal entry. Refuses a plan that still has issues. Stop (`isCancelled`)
    /// puts back every name already changed.
    public static func apply(_ plan: RenamePlan, fileManager: FileManager = .default,
                             isCancelled: () -> Bool = { false }) throws -> JournalEntry {
        guard plan.canApply else { throw RenamePlanNotReady() }
        let changes = plan.changes
        try BatchMove.apply(changes.map { ($0.source, $0.destination) }, fileManager: fileManager, isCancelled: isCancelled)
        let title = changes.count == 1 ? "Rename \(changes[0].source.lastPathComponent)" : "Rename \(changes.count) Items"
        return JournalEntry(title: title, steps: changes.map {
            .renamed(from: $0.source.path(percentEncoded: false), to: $0.destination.path(percentEncoded: false))
        })
    }
}

extension RenameIssue: Error {}

public struct RenamePlanNotReady: Error, CustomStringConvertible {
    public var description: String { "Fix the highlighted names before renaming." }
}
