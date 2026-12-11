import Foundation
import Testing
@testable import RightClickEntriesCore

struct PathFormatTests {
    static let startup = VolumeInfo(mountPath: "/", name: "Macintosh HD")
    static let external = VolumeInfo(mountPath: "/Volumes/Ext", name: "Ext")
    static let share = VolumeInfo(mountPath: "/Volumes/team", name: "team", remoteURL: URL(string: "smb://nas.local/team"))

    let context = PathContext(homeDirectory: "/Users/me", startupVolume: startup) { path in
        if path.hasPrefix("/Volumes/Ext") { return external }
        if path.hasPrefix("/Volumes/team") { return share }
        if path.hasPrefix("/Users") { return VolumeInfo(mountPath: "/System/Volumes/Data", name: "Macintosh HD - Data") }
        return startup
    }

    func format(_ path: String, _ style: PathStyle, directory: Bool = false) throws -> String {
        try PathFormat.format(URL(filePath: path, directoryHint: directory ? .isDirectory : .notDirectory),
                              as: style, context: context)
    }

    @Test func posixJoinsLinesAndDropsTrailingSlash() {
        let urls = [
            URL(filePath: "/Users/me/Folder", directoryHint: .isDirectory),
            URL(filePath: "/Users/me/file name.txt"),
            URL(filePath: "/", directoryHint: .isDirectory),
            URL(filePath: "/Volumes/Ext/../Ext/café.png"),
        ]
        #expect(PathFormat.posix(urls) == "/Users/me/Folder\n/Users/me/file name.txt\n/\n/Volumes/Ext/café.png")
    }

    @Test func shellEscaped() throws {
        #expect(try format("/Users/me/plain-file_1.txt", .shellEscaped) == "/Users/me/plain-file_1.txt")
        #expect(try format("/Users/me/café 日本.txt", .shellEscaped) == #"/Users/me/café\ 日本.txt"#)
        #expect(try format("/Users/me/a b&(c)'d.txt", .shellEscaped) == #"/Users/me/a\ b\&\(c\)\'d.txt"#)
        #expect(try format("/tmp/new\nline's", .shellEscaped) == #"'/tmp/new"# + "\n" + #"line'\''s'"#)
        let both = try PathFormat.format([URL(filePath: "/a b"), URL(filePath: "/c")], as: .shellEscaped, context: context)
        #expect(both == #"/a\ b /c"#)
    }

    @Test func quoted() throws {
        #expect(try format(#"/tmp/say "hi" $HOME `x` \ ok"#, .quoted) == #""/tmp/say \"hi\" \$HOME \`x\` \\ ok""#)
    }

    @Test func tilde() throws {
        #expect(try format("/Users/me/Documents", .tilde, directory: true) == "~/Documents")
        #expect(try format("/Users/me", .tilde, directory: true) == "~")
        #expect(try format("/Users/meme/x", .tilde) == "/Users/meme/x")
    }

    @Test func fileURL() throws {
        #expect(try format("/Users/me/a b.txt", .fileURL) == "file:///Users/me/a%20b.txt")
        #expect(try format("/Users/me/Folder", .fileURL, directory: true) == "file:///Users/me/Folder/")
    }

    @Test func hfs() throws {
        #expect(try format("/Users/me/a:b.txt", .hfs) == "Macintosh HD:Users:me:a/b.txt")
        #expect(try format("/Users/me/Folder", .hfs, directory: true) == "Macintosh HD:Users:me:Folder:")
        #expect(try format("/Volumes/Ext/x.txt", .hfs) == "Ext:x.txt")
        #expect(try format("/Volumes/Ext", .hfs, directory: true) == "Ext:")
        #expect(try format("/", .hfs, directory: true) == "Macintosh HD:")
    }

    @Test func windows() throws {
        #expect(try format("/Volumes/team/Q3/report.xlsx", .windows) == #"\\nas.local\team\Q3\report.xlsx"#)
        #expect(try format("/Users/me/x.txt", .windows) == #"\Users\me\x.txt"#)
    }

    @Test func name() throws {
        #expect(try format("/Users/me/Folder", .name, directory: true) == "Folder")
        #expect(try format("/", .name, directory: true) == "Macintosh HD")
    }

    @Test func smbURL() throws {
        #expect(try format("/Volumes/team/Q3/my report.xlsx", .smbURL) == "smb://nas.local/team/Q3/my%20report.xlsx")
        #expect(throws: PathFormat.FormatError.notOnNetworkVolume("/Users/me/x")) { try format("/Users/me/x", .smbURL) }
    }

    /// A path through /private is shown the short way, like Finder: /tmp, /var, /etc.
    @Test func posixDropsPrivatePrefixForExistingItems() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        let real = PathFormat.posixPath(file)
        #expect(real.hasPrefix("/var/"))
        #expect(PathFormat.posixPath(URL(filePath: "/private" + real)) == real)
    }

    /// The selection may spell a name decomposed (NFD) while the mount path is composed.
    @Test func windowsMatchesMountsWhateverTheNormalization() throws {
        let cafe = VolumeInfo(mountPath: "/Volumes/Caf\u{E9}", name: "Caf\u{E9}", remoteURL: URL(string: "smb://nas.local/cafe"))
        let context = PathContext(homeDirectory: "/Users/me", startupVolume: Self.startup) { _ in cafe }
        let url = URL(filePath: "/Volumes/Cafe\u{301}/Docs/x.txt")
        #expect(try PathFormat.format(url, as: .windows, context: context) == #"\\nas.local\cafe\Docs\x.txt"#)
        #expect(try PathFormat.format(url, as: .hfs, context: context) == "Caf\u{E9}:Docs:x.txt")
    }

    /// A dangling link is still on a volume.
    @Test func liveContextFindsTheVolumeOfADanglingLink() throws {
        let f = try Fixture()
        let link = f.root.appending(path: "dangling")
        try f.fm.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: "missing")
        #expect(PathContext.live().volume(link.path(percentEncoded: false)) != nil)
    }
}
