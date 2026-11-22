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

    @Test(arguments: [MenuAction.copyPath(.hfs), .toggleFlag(.locked), .openWith(appPath: "/Applications/Ä.app"),
                      .checksums, .makeSymlink, .openInTerminal(appPath: "/x"),
                      .rename, .compress(.tarXz, withPassword: true), .expand, .copyTo(folder: nil), .moveTo(folder: "/V/x"),
                      .undo(id: UUID())])
    func everyActionRoundTrips(_ action: MenuAction) throws {
        let envelope = CommandEnvelope(action: action, menuKind: .toolbar, selection: [], folder: nil)
        #expect(try CommandURL.decode(CommandURL.encode(envelope)) == envelope)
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
        #expect(needs(.rename) && needs(.copyTo(folder: nil)) && !needs(.copyTo(folder: "/x")))
        #expect(needs(.compress(.sevenZip, withPassword: true)) && !needs(.compress(.zip, withPassword: false)))
    }

    @Test func workingFolderPrefersASingleSelectedFolder() {
        #expect(envelope(["/A/Sub/"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/Sub/")
        #expect(envelope(["/A/b.txt"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/")
        #expect(envelope(["/A/Sub/", "/A/c/"], folder: "/A/").workingFolder?.path(percentEncoded: false) == "/A/")
        #expect(envelope(["/A/b.txt"], folder: nil).workingFolder?.path(percentEncoded: false) == "/A/")
    }
}
