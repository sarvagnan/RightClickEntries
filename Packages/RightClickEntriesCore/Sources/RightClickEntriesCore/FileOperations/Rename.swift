import Foundation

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

    /// Reads the dates rules can use.
    public static func read(_ url: URL) -> RenameInput {
        let values = try? URL(filePath: PathFormat.posixPath(url))
            .resourceValues(forKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey])
        return RenameInput(url: url, isDirectory: values?.isDirectory, created: values?.creationDate,
                           modified: values?.contentModificationDate)
    }

    /// Reads each item in order.
    public static func read(_ urls: [URL]) -> [RenameInput] { urls.map { read($0) } }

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
    public var canApply: Bool { !changes.isEmpty && items.allSatisfy { $0.issue == nil } }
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
        let prepared = Result { try rules.map { try prepare($0, now: now) } }
        var items = try inputs.enumerated().map { index, input -> RenamePlan.Item in
            try checkCancellation()
            do {
                let name = newName(for: input, index: index, prepared: try prepared.get())
                return RenamePlan.Item(id: index, source: input.url, newName: name, issue: validate(name))
            } catch let issue as RenameIssue {
                return RenamePlan.Item(id: index, source: input.url, newName: input.name, issue: issue)
            } catch {
                return RenamePlan.Item(id: index, source: input.url, newName: input.name, issue: .badPattern("\(error)"))
            }
        }

        func key(_ url: URL) -> String {
            let path = url.path(percentEncoded: false).precomposedStringWithCanonicalMapping
            return caseSensitive ? path : path.lowercased()
        }
        // Count destinations and collect the places that will free up.
        var counts: [String: Int] = [:]
        var leaving: Set<String> = []
        for item in items {
            try checkCancellation()
            counts[key(item.destination), default: 0] += 1
            if item.isChange { leaving.insert(key(item.source)) }
        }
        for index in items.indices {
            try checkCancellation()
            guard items[index].issue == nil && items[index].isChange else { continue }
            let destination = items[index].destination
            let destinationKey = key(destination)
            if counts[destinationKey, default: 0] > 1 {
                items[index].issue = .duplicate
            } else if destinationKey != key(items[index].source), !leaving.contains(destinationKey), exists(destination) {
                items[index].issue = .exists
            }
        }
        return RenamePlan(items: items)
    }

    static func validate(_ name: String) -> RenameIssue? {
        if name.isEmpty || name == "." || name == ".." { return .empty }
        if name.contains("/") { return .slash }
        if name.utf8.count > 255 { return .tooLong }
        return nil
    }

    public static func newName(for input: RenameInput, index: Int, rules: [RenameRule], now: Date) throws -> String {
        newName(for: input, index: index, prepared: try rules.map { try prepare($0, now: now) })
    }

    private typealias PreparedRule = (inout NameParts, RenameInput, Int) -> Void

    private static func newName(for input: RenameInput, index: Int, prepared: [PreparedRule]) -> String {
        var parts = NameParts(input.name, isDirectory: input.isDirectory)
        for apply in prepared { apply(&parts, input, index) }
        return parts.full
    }

    struct NameParts {
        var base: String
        var ext: String
        let isDirectory: Bool

        init(_ name: String, isDirectory: Bool) {
            self.isDirectory = isDirectory
            let ext = isDirectory ? "" : (name as NSString).pathExtension
            self.ext = ext
            base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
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
            let repeated = try NSRegularExpression(pattern: #"\s{2,}"#)
            return { parts, _, _ in
                let trimmed = parts.base.trimmingCharacters(in: .whitespaces)
                parts.base = repeated.stringByReplacingMatches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed),
                                                               withTemplate: " ")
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
    public static func apply(_ plan: RenamePlan, isCancelled: () -> Bool = { false }) throws -> JournalEntry {
        guard plan.canApply else { throw RenamePlanNotReady() }
        let changes = plan.changes
        try BatchMove.apply(changes.map { ($0.source, $0.destination) }, isCancelled: isCancelled)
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
