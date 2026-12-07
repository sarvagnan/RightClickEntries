import Foundation
import Testing
@testable import Appcast

struct AppcastTests {
    static let signature = Data(repeating: 7, count: 64).base64EncodedString()
    static let dmg = URL(string: "https://github.com/sarvagnan/RightClickEntries/releases/download/v1.2.0/RightClickEntries-1.2.0.dmg")!

    func item(notes: AppcastItem.Notes? = nil) -> AppcastItem {
        AppcastItem(shortVersion: "1.2.0", version: "7", minimumSystemVersion: "27.0", enclosureURL: Self.dmg,
                    length: 12_345_678, edSignature: Self.signature,
                    publishedAt: Date(timeIntervalSince1970: 1_796_000_000), notes: notes)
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

    @Test func notesFormatFollowsTheFileExtension() {
        #expect(AppcastItem.NotesFormat(pathExtension: "md") == .markdown)
        #expect(AppcastItem.NotesFormat(pathExtension: "HTML") == .html)
        #expect(AppcastItem.NotesFormat(pathExtension: "txt") == .plainText)
        #expect(AppcastItem.NotesFormat(pathExtension: "") == .plainText)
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
}
