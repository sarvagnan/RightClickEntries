import Foundation

/// A Sparkle appcast with one item: the release it's attached to. Each GitHub release carries its
/// own appcast.xml, and the app's feed URL (`…/releases/latest/download/appcast.xml`) always
/// names the newest release's, so one item is all Sparkle needs.
public struct AppcastItem: Equatable, Sendable {
    public enum NotesFormat: String, Equatable, Sendable {
        case html, markdown, plainText = "plain-text"

        /// From a notes file's extension: .md/.markdown is Markdown, .html/.htm is HTML,
        /// anything else plain text.
        public init(pathExtension: String) {
            switch pathExtension.lowercased() {
            case "md", "markdown": self = .markdown
            case "html", "htm": self = .html
            default: self = .plainText
            }
        }
    }

    /// The marketing version (`CFBundleShortVersionString`), such as 1.2.0.
    public var shortVersion: String
    /// The build number (`CFBundleVersion`), which Sparkle compares.
    public var version: String
    /// `LSMinimumSystemVersion` of the built app.
    public var minimumSystemVersion: String
    public var enclosureURL: URL
    /// The disk image's size in bytes.
    public var length: Int64
    /// The disk image's EdDSA signature, from Sparkle's `sign_update -p`.
    public var edSignature: String
    public var publishedAt: Date
    public var notes: Notes?
    /// Binary deltas from previous builds (`<sparkle:deltas>`), each dramatically smaller than the full disk image.
    public var deltas: [Delta]

    /// Release notes, which Sparkle shows above the Install button.
    public struct Notes: Equatable, Sendable {
        public var text: String
        public var format: NotesFormat

        public init(text: String, format: NotesFormat) {
            self.text = text
            self.format = format
        }
    }

    /// A Sparkle binary delta update from an earlier build (`CFBundleVersion`).
    public struct Delta: Equatable, Sendable {
        /// The earlier release's build number (`CFBundleVersion`) this delta updates from.
        public var deltaFrom: String
        public var url: URL
        /// The delta archive's size in bytes.
        public var length: Int64
        /// The delta archive's EdDSA signature, from Sparkle's `sign_update -p`.
        public var edSignature: String
        /// Optional expected byte size of the earlier release's `Sparkle` executable.
        public var deltaFromSparkleExecutableSize: Int64?
        /// Optional comma-separated locales expected in the earlier release's `Sparkle.framework`.
        public var deltaFromSparkleLocales: String?

        public init(deltaFrom: String, url: URL, length: Int64, edSignature: String,
                    deltaFromSparkleExecutableSize: Int64? = nil, deltaFromSparkleLocales: String? = nil) {
            self.deltaFrom = deltaFrom
            self.url = url
            self.length = length
            self.edSignature = edSignature
            self.deltaFromSparkleExecutableSize = deltaFromSparkleExecutableSize
            self.deltaFromSparkleLocales = deltaFromSparkleLocales
        }
    }

    public init(shortVersion: String, version: String, minimumSystemVersion: String, enclosureURL: URL,
                length: Int64, edSignature: String, publishedAt: Date, notes: Notes? = nil,
                deltas: [Delta] = []) {
        self.shortVersion = shortVersion
        self.version = version
        self.minimumSystemVersion = minimumSystemVersion
        self.enclosureURL = enclosureURL
        self.length = length
        self.edSignature = edSignature
        self.publishedAt = publishedAt
        self.notes = notes
        self.deltas = deltas
    }

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case empty(String)
        case notANumber(String)
        case badSignature
        case notHTTPS(URL)
        case badLength(Int64)

        public var description: String {
            switch self {
            case .empty(let field): "\(field) is empty"
            case .notANumber(let field): "\(field) must be a dotted number such as 1.2.0 or 27.0"
            case .badSignature: "the EdDSA signature must be the base64 of 64 bytes (sign_update -p prints it)"
            case .notHTTPS(let url): "the disk image's URL must be https: \(url.absoluteString)"
            case .badLength(let length): "the disk image's length must be positive, not \(length)"
            }
        }
    }

    private static func validateDottedNumber(_ value: String, field: String) throws {
        if value.isEmpty { throw ValidationError.empty(field) }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        if parts.contains(where: { $0.isEmpty || !$0.allSatisfy(\.isASCII) || !$0.allSatisfy(\.isNumber) }) {
            throw ValidationError.notANumber(field)
        }
    }

    private static func validateEnclosure(url: URL, length: Int64, edSignature: String,
                                          allowingLoopbackHTTP: Bool) throws {
        let loopback = allowingLoopbackHTTP && url.scheme == "http" && url.host == "127.0.0.1"
        guard url.scheme == "https" || loopback else { throw ValidationError.notHTTPS(url) }
        guard length > 0 else { throw ValidationError.badLength(length) }
        guard Data(base64Encoded: edSignature)?.count == 64 else { throw ValidationError.badSignature }
    }

    /// Checks what Sparkle would otherwise reject silently, or a typo would make unreachable.
    /// `allowingLoopbackHTTP` lets the VM's update test serve the disk image from 127.0.0.1.
    public func validate(allowingLoopbackHTTP: Bool = false) throws {
        for (field, value) in [("shortVersion", shortVersion), ("version", version), ("minimumSystemVersion", minimumSystemVersion)] {
            try Self.validateDottedNumber(value, field: field)
        }
        try Self.validateEnclosure(url: enclosureURL, length: length, edSignature: edSignature,
                                   allowingLoopbackHTTP: allowingLoopbackHTTP)
        for delta in deltas {
            try Self.validateDottedNumber(delta.deltaFrom, field: "deltaFrom")
            try Self.validateEnclosure(url: delta.url, length: delta.length, edSignature: delta.edSignature,
                                       allowingLoopbackHTTP: allowingLoopbackHTTP)
            if let size = delta.deltaFromSparkleExecutableSize, size <= 0 {
                throw ValidationError.badLength(size)
            }
        }
    }
}

public enum Appcast {
    /// The appcast's XML. The item is validated first.
    public static func xml(title: String, link: URL, item: AppcastItem, allowingLoopbackHTTP: Bool = false) throws -> String {
        try item.validate(allowingLoopbackHTTP: allowingLoopbackHTTP)
        var lines = [
            #"<?xml version="1.0" encoding="utf-8"?>"#,
            #"<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">"#,
            "  <channel>",
            "    <title>\(escape(title))</title>",
            "    <link>\(escape(link.absoluteString))</link>",
            "    <language>en</language>",
            "    <item>",
            "      <title>Version \(escape(item.shortVersion))</title>",
            "      <pubDate>\(rfc822(item.publishedAt))</pubDate>",
            "      <sparkle:version>\(escape(item.version))</sparkle:version>",
            "      <sparkle:shortVersionString>\(escape(item.shortVersion))</sparkle:shortVersionString>",
            "      <sparkle:minimumSystemVersion>\(escape(item.minimumSystemVersion))</sparkle:minimumSystemVersion>",
        ]
        if let notes = item.notes, !notes.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(#"      <description sparkle:format="\#(notes.format.rawValue)">\#(cdata(notes.text))</description>"#)
        }
        lines.append(#"      <enclosure url="\#(escape(item.enclosureURL.absoluteString))" length="\#(item.length)" type="application/octet-stream" sparkle:edSignature="\#(escape(item.edSignature))"/>"#)
        if !item.deltas.isEmpty {
            lines.append("      <sparkle:deltas>")
            for delta in item.deltas {
                var attributes = [
                    #"url="\#(escape(delta.url.absoluteString))""#,
                    #"sparkle:deltaFrom="\#(escape(delta.deltaFrom))""#,
                    #"length="\#(delta.length)""#,
                    #"type="application/octet-stream""#,
                    #"sparkle:edSignature="\#(escape(delta.edSignature))""#,
                ]
                if let size = delta.deltaFromSparkleExecutableSize {
                    attributes.append(#"sparkle:deltaFromSparkleExecutableSize="\#(size)""#)
                }
                if let locales = delta.deltaFromSparkleLocales, !locales.isEmpty {
                    attributes.append(#"sparkle:deltaFromSparkleLocales="\#(escape(locales))""#)
                }
                lines.append("        <enclosure \(attributes.joined(separator: " "))/>")
            }
            lines.append("      </sparkle:deltas>")
        }
        lines += [
            "    </item>",
            "  </channel>",
            "</rss>",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    /// Escapes text for an XML element or a double-quoted attribute.
    static func escape(_ text: String) -> String {
        var out = ""
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(character)
            }
        }
        return out
    }

    /// Wraps text in CDATA, splitting any "]]>" inside it across two sections.
    static func cdata(_ text: String) -> String {
        "<![CDATA[" + text.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>") + "]]>"
    }

    /// The date format RSS uses, in English and UTC whatever this Mac's settings are.
    static func rfc822(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }
}
