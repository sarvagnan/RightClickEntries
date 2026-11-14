import Foundation
import Testing
@testable import FinderToolsCore

struct CommandURLTests {
    @Test func roundTripsAwkwardPaths() throws {
        let envelope = CommandEnvelope(
            command: .copyPOSIXPath,
            menuKind: .items,
            paths: ["/tmp/with space", "/tmp/new\nline", "/tmp/café", "/tmp/%20literal", "/tmp/a+b=c&d?"]
        )
        let url = try CommandURL.encode(envelope)
        #expect(url.scheme == "findertools")
        #expect(try CommandURL.decode(url) == envelope)
    }

    @Test func rejectsOtherVersions() throws {
        let stale = CommandEnvelope(command: .copyPOSIXPath, menuKind: .toolbar, paths: ["/"], protocolVersion: 0)
        let url = try CommandURL.encode(stale)
        #expect(throws: CommandURL.DecodeError.versionMismatch(received: 0, expected: CommandEnvelope.currentProtocolVersion)) {
            try CommandURL.decode(url)
        }
    }

    @Test func versionErrorWinsOverUnknownCommand() throws {
        let json = #"{"protocolVersion":99,"command":"fromTheFuture","menuKind":0,"paths":[]}"#
        let url = URL(string: "findertools://run?p=\(Data(json.utf8).base64URLEncodedString())")!
        #expect(throws: CommandURL.DecodeError.versionMismatch(received: 99, expected: CommandEnvelope.currentProtocolVersion)) {
            try CommandURL.decode(url)
        }
    }

    @Test(arguments: [
        "https://run?p=e30",
        "findertools://other?p=e30",
        "findertools://run",
        "findertools://run?p=!!!",
        "findertools://run?p=e30",  // "{}"
    ])
    func rejectsMalformedURLs(_ string: String) {
        #expect(throws: CommandURL.DecodeError.self) { try CommandURL.decode(URL(string: string)!) }
    }

    @Test func commandIndexRoundTrips() {
        for command in CommandID.allCases {
            #expect(CommandID(index: command.index) == command)
        }
        #expect(CommandID(index: -1) == nil)
        #expect(CommandID(index: CommandID.allCases.count) == nil)
    }
}

struct PathFormatTests {
    @Test func posixJoinsLinesAndDropsTrailingSlash() {
        let urls = [
            URL(filePath: "/Users/me/Folder", directoryHint: .isDirectory),
            URL(filePath: "/Users/me/file name.txt"),
            URL(filePath: "/", directoryHint: .isDirectory),
            URL(filePath: "/Volumes/Ext/../Ext/café.png"),
        ]
        #expect(PathFormat.posix(urls) == "/Users/me/Folder\n/Users/me/file name.txt\n/\n/Volumes/Ext/café.png")
    }
}
