import Foundation
import Testing
@testable import RightClickEntriesCore

struct CommandURLTests {
    @Test func roundTripsAwkwardPathsAndActions() throws {
        let envelope = CommandEnvelope(
            action: .newFile(template: "Shell Script.sh"),
            menuKind: .items,
            selection: ["/tmp/with space", "/tmp/new\nline", "/tmp/café", "/tmp/%20literal", "/tmp/a+b=c&d?"],
            folder: "/tmp/"
        )
        let url = try CommandURL.encode(envelope)
        #expect(url.scheme == "rightclickentries")
        #expect(try CommandURL.decode(url) == envelope)
    }

    @Test func rejectsOtherVersions() throws {
        let stale = CommandEnvelope(action: .copyPath(.posix), menuKind: .toolbar, selection: ["/"], folder: nil,
                                    protocolVersion: 1)
        #expect(throws: CommandURL.DecodeError.versionMismatch(received: 1, expected: CommandEnvelope.currentProtocolVersion)) {
            try CommandURL.decode(CommandURL.encode(stale))
        }
    }

    @Test func versionErrorWinsOverUnknownFields() throws {
        let json = #"{"protocolVersion":99,"action":{"fromTheFuture":{}},"menuKind":0}"#
        let url = URL(string: "rightclickentries://run?p=\(Data(json.utf8).base64URLEncodedString())")!
        #expect(throws: CommandURL.DecodeError.versionMismatch(received: 99, expected: CommandEnvelope.currentProtocolVersion)) {
            try CommandURL.decode(url)
        }
    }

    @Test(arguments: [
        "https://run?p=e30",
        "rightclickentries://other?p=e30",
        "rightclickentries://run",
        "rightclickentries://run?p=!!!",
        "rightclickentries://run?p=e30",  // "{}"
    ])
    func rejectsMalformedURLs(_ string: String) {
        #expect(throws: CommandURL.DecodeError.self) { try CommandURL.decode(URL(string: string)!) }
    }

    @Test func legacyUncompressedEncodingUsesPayloadQueryParam() throws {
        let envelope = CommandEnvelope(
            action: .copyPath(.posix),
            menuKind: .items,
            selection: (0..<10).map { "/Users/Shared/VeryLongFolderName/file-\($0).txt" },
            folder: "/Users/Shared/VeryLongFolderName"
        )
        let compressedURL = try CommandURL.encode(envelope, compressed: true)
        let legacyURL = try CommandURL.encode(envelope, compressed: false)
        #expect(compressedURL.query()?.hasPrefix("z=") == true)
        #expect(legacyURL.query()?.hasPrefix("p=") == true)
        #expect(try CommandURL.decode(compressedURL) == envelope)
        #expect(try CommandURL.decode(legacyURL) == envelope)
    }

    @Test func rejectsOversizedExpandedSelectionInCompressedPayload() throws {
        // Construct a small valid compressed JSON whose prefix * suffixes would expand past 64 MiB.
        let prefix = "/" + String(repeating: "a", count: 4000) + "/"
        let suffixes = Array(repeating: "x", count: 20_000) // ~80 MiB expanded, tiny when deflated
        let json = try JSONSerialization.data(withJSONObject: [
            "v": CommandEnvelope.currentProtocolVersion,
            "a": ["copyPath": ["_0": "posix"]],
            "k": 0,
            "d": prefix,
            "s": suffixes,
        ])
        let deflated = try #require(CommandURL.deflate(json))
        let url = URL(string: "rightclickentries://run?z=\(deflated.base64URLEncodedString())")!
        #expect(throws: CommandURL.DecodeError.badPayload) {
            try CommandURL.decode(url)
        }
    }

    @Test func rejectsOversizedSelectionCountBeforeAllocating() throws {
        // 250_001 tiny elements exceeds maxSelectionCount (250_000) while compressing to a few KB.
        let suffixes = Array(repeating: "a", count: 250_001)
        let json = try JSONSerialization.data(withJSONObject: [
            "v": CommandEnvelope.currentProtocolVersion,
            "a": ["copyPath": ["_0": "posix"]],
            "k": 0,
            "d": "/x/",
            "s": suffixes,
        ])
        let deflated = try #require(CommandURL.deflate(json))
        let url = URL(string: "rightclickentries://run?z=\(deflated.base64URLEncodedString())")!
        #expect(throws: CommandURL.DecodeError.badPayload) {
            try CommandURL.decode(url)
        }
    }

    @Test func hostCapabilityDetectsDowngradeWithUnchangedConfig() throws {
        let fixture = try Fixture()
        let appURL = try fixture.folder("RightClickEntries.app")
        let contents = try fixture.folder("RightClickEntries.app/Contents")
        let plistURL = contents.appending(path: "Info.plist")

        let modernPlist: [String: Any] = [
            "CFBundleIdentifier": "com.sarvagnan.RightClickEntries",
            CommandURL.hostCapabilityPlistKey: CommandEnvelope.currentProtocolVersion,
        ]
        try PropertyListSerialization.data(fromPropertyList: modernPlist, format: .xml, options: 0).write(to: plistURL)
        #expect(CommandURL.hostSupportsCompressedCommands(at: appURL))

        // Simulate downgrading the app bundle at the same path while MenuConfig.json stays untouched.
        let legacyPlist: [String: Any] = [
            "CFBundleIdentifier": "com.sarvagnan.RightClickEntries",
        ]
        try PropertyListSerialization.data(fromPropertyList: legacyPlist, format: .xml, options: 0).write(to: plistURL)
        #expect(!CommandURL.hostSupportsCompressedCommands(at: appURL))
        #expect(!CommandURL.hostSupportsCompressedCommands(at: nil))
    }

    @Test func rejectsExcessiveQueryFieldCount() throws {
        let envelope = CommandEnvelope(action: .copyPath(.posix), menuKind: .items, selection: ["/a/b.txt"], folder: "/a")
        let validURL = try CommandURL.encode(envelope, compressed: false)
        let payloadParam = try #require(validURL.query(percentEncoded: true))

        // 63 extra fields + 1 valid payload field = 64 total fields -> accepted.
        let allowedQuery = (Array(repeating: "x=1", count: 63) + [payloadParam]).joined(separator: "&")
        let allowedURL = URL(string: "rightclickentries://run?\(allowedQuery)")!
        #expect(try CommandURL.decode(allowedURL) == envelope)

        // 64 extra fields + 1 valid payload field = 65 total fields -> rejected before decoding.
        let rejectedQuery = (Array(repeating: "x=1", count: 64) + [payloadParam]).joined(separator: "&")
        let rejectedURL = URL(string: "rightclickentries://run?\(rejectedQuery)")!
        #expect(throws: CommandURL.DecodeError.badPayload) {
            try CommandURL.decode(rejectedURL)
        }
    }
}

struct EnvelopeTargetTests {
    func envelope(_ selection: [String], folder: String?) -> CommandEnvelope {
        CommandEnvelope(action: .makeSymlink, menuKind: .items, selection: selection, folder: folder)
    }

    @Test func itemsFallBackToTheFolder() {
        #expect(envelope([], folder: "/A/").items == [URL(filePath: "/A/", directoryHint: .isDirectory)])
        #expect(envelope(["/A/b.txt"], folder: "/A/").items.map(\.path) == ["/A/b.txt"])
        #expect(envelope([], folder: nil).items.isEmpty)
    }

    @Test func onlyWindowedCommandsTakeFocus() {
        func needs(_ action: MenuAction) -> Bool {
            CommandEnvelope(action: action, menuKind: .items, selection: ["/a"], folder: nil).needsActivation
        }
        #expect(needs(.checksums))
        #expect(!needs(.copyPath(.posix)) && !needs(.makeSymlink) && !needs(.openInTerminal(appPath: "/x")))
        #expect(needs(.rename))
        #expect(needs(.compress(.sevenZip, withPassword: true)) && !needs(.compress(.zip, withPassword: false)))
    }

    @Test func workingFolderPrefersASingleSelectedFolder() {
        #expect(envelope(["/A/Sub/"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/Sub/")
        #expect(envelope(["/A/b.txt"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/")
        #expect(envelope(["/A/Sub/", "/A/c/"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/")
        #expect(envelope(["/A/b.txt"], folder: nil).workingFolder?.path(percentEncoded: false) == "/A/")
    }
}
