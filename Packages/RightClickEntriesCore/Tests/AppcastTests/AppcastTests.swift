import Foundation
import Testing
@testable import Appcast

struct AppcastTests {
    static let signature = Data(repeating: 7, count: 64).base64EncodedString()
    static let dmg = URL(string: "https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries-1.2.0.dmg")!

    func item(notes: AppcastItem.Notes? = nil, deltas: [AppcastItem.Delta] = []) -> AppcastItem {
        AppcastItem(shortVersion: "1.2.0", version: "7", minimumSystemVersion: "27.0", enclosureURL: Self.dmg,
                    length: 12_345_678, edSignature: Self.signature,
                    publishedAt: Date(timeIntervalSince1970: 1_796_000_000), notes: notes, deltas: deltas)
    }

    func xml(_ item: AppcastItem) throws -> String {
        try Appcast.xml(title: "RightClickEntries", link: URL(string: "https://github.com/sarvagnan/RightClickEntries/releases")!, item: item)
    }

    /// What Sparkle reads: the build in sparkle:version, the marketing version beside it, the
    /// minimum macOS, and the enclosure with its length and EdDSA signature.
    @Test func itemHasWhatSparkleReads() throws {
        let text = try xml(item())
        #expect(text.contains("<sparkle:version>7</sparkle:version>"))
        #expect(text.contains("<sparkle:shortVersionString>1.2.0</sparkle:shortVersionString>"))
        #expect(text.contains("<sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion>"))
        #expect(text.contains(#"<enclosure url="\#(Self.dmg.absoluteString)" length="12345678" type="application/octet-stream" sparkle:edSignature="\#(Self.signature)"/>"#))
        #expect(text.contains("<title>Version 1.2.0</title>"))
        #expect(text.contains("<pubDate>Mon, 30 Nov 2026 00:53:20 +0000</pubDate>"))
        #expect(!text.contains("<description"))
        #expect(!text.contains("<sparkle:deltas"))
        #expect(!text.contains("xmlns:dc="))
    }

    /// The feed parses as XML, with one item in the Sparkle namespace.
    @Test func feedIsWellFormed() throws {
        let text = try xml(item(notes: .init(text: "# Fixes\n- Copy <Path> & \"more\" ]]> done", format: .markdown)))
        let document = try XMLDocument(data: Data(text.utf8))
        let items = try document.nodes(forXPath: "/rss/channel/item")
        #expect(items.count == 1)
        let enclosure = try #require(try document.nodes(forXPath: "/rss/channel/item/enclosure").first as? XMLElement)
        #expect(enclosure.attribute(forName: "sparkle:edSignature")?.stringValue == Self.signature)
        #expect(enclosure.attribute(forName: "length")?.stringValue == "12345678")
        let description = try #require(try document.nodes(forXPath: "/rss/channel/item/description").first as? XMLElement)
        #expect(description.attribute(forName: "sparkle:format")?.stringValue == "markdown")
        // CDATA keeps the notes exactly, even a "]]>" inside them.
        #expect(description.stringValue == "# Fixes\n- Copy <Path> & \"more\" ]]> done")
    }

    @Test func blankNotesAreLeftOut() throws {
        #expect(!(try xml(item(notes: .init(text: " \n", format: .markdown)))).contains("<description"))
    }

    @Test func escapesTextAndAttributes() {
        #expect(Appcast.escape(#"a<b>&"c"'d"#) == "a&lt;b&gt;&amp;&quot;c&quot;&apos;d")
    }

    @Test func rejectsWhatSparkleCouldNotUse() {
        var bad = item()
        bad.edSignature = "not base64"
        #expect(throws: AppcastItem.ValidationError.badSignature) { try bad.validate() }
        bad = item()
        bad.version = "1.0b2"
        #expect(throws: AppcastItem.ValidationError.notANumber("version")) { try bad.validate() }
        bad = item()
        bad.shortVersion = ""
        #expect(throws: AppcastItem.ValidationError.empty("shortVersion")) { try bad.validate() }
        bad = item()
        bad.length = 0
        #expect(throws: AppcastItem.ValidationError.badLength(0)) { try bad.validate() }
        bad = item()
        bad.enclosureURL = URL(string: "http://github.com/x.dmg")!
        #expect(throws: AppcastItem.ValidationError.notHTTPS(bad.enclosureURL)) { try bad.validate() }
    }

    /// Only the VM's update test may serve the disk image over http, and only from 127.0.0.1.
    @Test func loopbackHTTPOnlyWhenAllowed() throws {
        var test = item()
        test.enclosureURL = URL(string: "http://127.0.0.1:8787/RightClickEntries-1.2.0.dmg")!
        #expect(throws: AppcastItem.ValidationError.self) { try test.validate() }
        try test.validate(allowingLoopbackHTTP: true)
        test.enclosureURL = URL(string: "http://example.com/RightClickEntries-1.2.0.dmg")!
        #expect(throws: AppcastItem.ValidationError.self) { try test.validate(allowingLoopbackHTTP: true) }
    }

    @Test func rendersWellFormedSparkleDeltas() throws {
        let deltaURL6 = URL(string: "https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries7-6.delta")!
        let deltaURL5 = URL(string: "https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries7-5.delta?a=1&b=2")!
        let sig6 = Data(repeating: 6, count: 64).base64EncodedString()
        let sig5 = Data(repeating: 5, count: 64).base64EncodedString()
        let deltas = [
            AppcastItem.Delta(deltaFrom: "6", url: deltaURL6, length: 98_765, edSignature: sig6),
            AppcastItem.Delta(
                deltaFrom: "5",
                url: deltaURL5,
                length: 142_000,
                edSignature: sig5,
                deltaFromSparkleExecutableSize: 488_120,
                deltaFromSparkleLocales: "en,de&fr"
            ),
        ]
        let text = try xml(item(deltas: deltas))
        #expect(text.contains("<sparkle:deltas>"))
        #expect(text.contains("</sparkle:deltas>"))
        #expect(text.contains(#"url="https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries7-5.delta?a=1&amp;b=2""#))
        #expect(text.contains(#"sparkle:deltaFromSparkleLocales="en,de&amp;fr""#))

        let document = try XMLDocument(data: Data(text.utf8))
        let enclosures = try document.nodes(forXPath: "/rss/channel/item/*[local-name()='deltas']/enclosure")
            .compactMap { $0 as? XMLElement }
        #expect(enclosures.count == 2)
        #expect(enclosures[0].attribute(forName: "sparkle:deltaFrom")?.stringValue == "6")
        #expect(enclosures[0].attribute(forName: "url")?.stringValue == deltaURL6.absoluteString)
        #expect(enclosures[0].attribute(forName: "length")?.stringValue == "98765")
        #expect(enclosures[0].attribute(forName: "sparkle:edSignature")?.stringValue == sig6)
        #expect(enclosures[0].attribute(forName: "sparkle:deltaFromSparkleExecutableSize") == nil)
        #expect(enclosures[0].attribute(forName: "sparkle:deltaFromSparkleLocales") == nil)

        #expect(enclosures[1].attribute(forName: "sparkle:deltaFrom")?.stringValue == "5")
        #expect(enclosures[1].attribute(forName: "url")?.stringValue == deltaURL5.absoluteString)
        #expect(enclosures[1].attribute(forName: "length")?.stringValue == "142000")
        #expect(enclosures[1].attribute(forName: "sparkle:edSignature")?.stringValue == sig5)
        #expect(enclosures[1].attribute(forName: "sparkle:deltaFromSparkleExecutableSize")?.stringValue == "488120")
        #expect(enclosures[1].attribute(forName: "sparkle:deltaFromSparkleLocales")?.stringValue == "en,de&fr")
    }

    @Test func validatesDeltasWithMainEnclosureRules() throws {
        let validURL = URL(string: "https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries7-6.delta")!
        let validDelta = AppcastItem.Delta(deltaFrom: "6", url: validURL, length: 90_000, edSignature: Self.signature)

        var bad = validDelta
        bad.deltaFrom = ""
        #expect(throws: AppcastItem.ValidationError.empty("deltaFrom")) { try item(deltas: [bad]).validate() }

        bad = validDelta
        bad.deltaFrom = "6beta"
        #expect(throws: AppcastItem.ValidationError.notANumber("deltaFrom")) { try item(deltas: [bad]).validate() }

        bad = validDelta
        bad.url = URL(string: "http://github.com/delta")!
        #expect(throws: AppcastItem.ValidationError.notHTTPS(bad.url)) { try item(deltas: [bad]).validate() }

        bad = validDelta
        bad.length = 0
        #expect(throws: AppcastItem.ValidationError.badLength(0)) { try item(deltas: [bad]).validate() }

        bad = validDelta
        bad.edSignature = "invalid"
        #expect(throws: AppcastItem.ValidationError.badSignature) { try item(deltas: [bad]).validate() }

        bad = validDelta
        bad.deltaFromSparkleExecutableSize = 0
        #expect(throws: AppcastItem.ValidationError.badLength(0)) { try item(deltas: [bad]).validate() }

        var loopbackDelta = validDelta
        loopbackDelta.url = URL(string: "http://127.0.0.1:8787/RightClickEntries7-6.delta")!
        #expect(throws: AppcastItem.ValidationError.notHTTPS(loopbackDelta.url)) { try item(deltas: [loopbackDelta]).validate() }
        try item(deltas: [loopbackDelta]).validate(allowingLoopbackHTTP: true)
    }
}
