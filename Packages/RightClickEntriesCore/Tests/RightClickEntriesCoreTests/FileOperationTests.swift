import Foundation
import Testing
@testable import RightClickEntriesCore

/// A fresh temporary folder per test, removed afterwards.
final class Fixture {
    let root: URL
    let fm = FileManager.default

    init() throws {
        root = fm.temporaryDirectory.appending(path: "ft-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        // Unlock anything a test locked so cleanup can remove it.
        if let all = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case var url as URL in all {
                var values = URLResourceValues()
                values.isUserImmutable = false
                try? url.setResourceValues(values)
            }
        }
        try? fm.removeItem(at: root)
    }

    @discardableResult
    func file(_ name: String, _ contents: String = "x") throws -> URL {
        let url = root.appending(path: name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func folder(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func exists(_ name: String) -> Bool {
        (try? fm.attributesOfItem(atPath: root.appending(path: name).path(percentEncoded: false))) != nil
    }
}

struct UniqueNameTests {
    @Test func numbersBeforeTheExtension() {
        let taken: Set = ["a.txt", "a 2.txt", "b"]
        #expect(UniqueName.make("c.txt") { taken.contains($0) } == "c.txt")
        #expect(UniqueName.make("a.txt") { taken.contains($0) } == "a 3.txt")
        #expect(UniqueName.make("b") { taken.contains($0) } == "b 2")
        #expect(UniqueName.make(".gitignore") { $0 == ".gitignore" } == ".gitignore 2")
    }

    @Test func numbersAtTheEndWhenAsked() {
        #expect(UniqueName.make("a.txt symlink", keepExtension: false) { $0 == "a.txt symlink" } == "a.txt symlink 2")
    }
}

struct NewItemTests {
    @Test func newFileCopiesTemplateUnderAFreeName() throws {
        let f = try Fixture()
        let templates = try f.folder("Templates")
        try Templates.seedIfNeeded(at: templates)  // already exists: must not overwrite
        #expect(Templates.list(in: templates).isEmpty)

        let fresh = f.root.appending(path: "Fresh", directoryHint: .isDirectory)
        try Templates.seedIfNeeded(at: fresh)
        #expect(Templates.list(in: fresh) == ["Markdown File.md", "Python Script.py", "Shell Script.sh", "Text File.txt"])

        let target = try f.folder("Target")
        let first = try NewFile.create(from: fresh.appending(path: "Shell Script.sh"), in: target)
        let second = try NewFile.create(from: fresh.appending(path: "Shell Script.sh"), in: target)
        #expect(first.lastPathComponent == "Shell Script.sh")
        #expect(second.lastPathComponent == "Shell Script 2.sh")
        let permissions = try f.fm.attributesOfItem(atPath: second.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(permissions == 0o755)
    }

    /// The Command Guide says a folder can be a template and hidden files aren't.
    @Test func folderTemplatesCopyWithTheirContents() throws {
        let f = try Fixture()
        _ = try f.file("Templates/Project/README.md", "# Project")
        _ = try f.file("Templates/Project/src/main.py", "print(1)")
        _ = try f.file("Templates/.DS_Store", "")
        let templates = f.root.appending(path: "Templates", directoryHint: .isDirectory)
        #expect(Templates.list(in: templates) == ["Project"])

        let target = try f.folder("Target")
        let copy = try NewFile.create(from: templates.appending(path: "Project"), in: target)
        #expect(copy.lastPathComponent == "Project")
        #expect(f.fm.fileExists(atPath: copy.appending(path: "src/main.py").path(percentEncoded: false)))
        #expect(try NewFile.create(from: templates.appending(path: "Project"), in: target).lastPathComponent == "Project 2")
    }

    @Test func symlinksAreRelativeAndUnique() throws {
        let f = try Fixture()
        let file = try f.file("Docs/report final.txt", "hello")
        let folder = try f.folder("Docs/Sub")
        let links = try Symlink.create(for: [file, folder, file])
        #expect(links.map(\.lastPathComponent) == ["report final.txt symlink", "Sub symlink", "report final.txt symlink 2"])
        #expect(try f.fm.destinationOfSymbolicLink(atPath: links[0].path(percentEncoded: false)) == "report final.txt")
        #expect(try f.fm.destinationOfSymbolicLink(atPath: links[1].path(percentEncoded: false)) == "Sub")
        #expect(try String(contentsOf: links[0], encoding: .utf8) == "hello")
    }
}

struct FlagTests {
    @Test(arguments: FileFlag.allCases)
    func toggleSetsTheOppositeOfTheFirstItem(_ flag: FileFlag) throws {
        let f = try Fixture()
        let a = try f.file("a.txt")
        let b = try f.file("b.txt")
        try Flags.set(flag, to: true, on: b)  // mixed selection
        #expect(try Flags.toggle(flag, on: [a, b]) == true)
        #expect(try Flags.value(flag, of: a) && Flags.value(flag, of: b))
        #expect(try Flags.toggle(flag, on: [a, b]) == false)
        #expect(try !Flags.value(flag, of: a) && !Flags.value(flag, of: b))
    }

    @Test func worksOnFolders() throws {
        let f = try Fixture()
        let folder = try f.folder("Folder")
        try Flags.toggle(.hidden, on: [folder])
        #expect(try Flags.value(.hidden, of: folder))
    }
}

struct ChecksumTests {
    @Test func knownDigestsOfABC() throws {
        let f = try Fixture()
        let file = try f.file("abc.txt", "abc")
        let digests = try Checksum.compute(file, algorithms: ChecksumAlgorithm.allCases)
        #expect(digests[.md5] == "900150983cd24fb0d6963f7d28e17f72")
        #expect(digests[.sha1] == "a9993e364706816aba3e25717850c26c9cd0d89d")
        #expect(digests[.sha224] == "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7")
        #expect(digests[.sha256] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(digests[.sha384]?.hasPrefix("cb00753f45a35e8bb5a03d699ac65007") == true)
        #expect(digests[.sha512]?.hasPrefix("ddaf35a193617abacc417349ae204131") == true)
        for algorithm in ChecksumAlgorithm.allCases { #expect(digests[algorithm]?.count == algorithm.hexLength) }
    }

    @Test func streamsLargeFilesInChunks() throws {
        let f = try Fixture()
        let size = Checksum.chunkSize * 2 + 123
        let file = f.root.appending(path: "big.bin")
        try Data(repeating: 7, count: size).write(to: file)
        var reported: [Int64] = []
        let digests = try Checksum.compute(file, algorithms: [.sha256]) { reported.append($0) }
        #expect(reported == [Int64(Checksum.chunkSize), Int64(Checksum.chunkSize * 2), Int64(size)])
        #expect(digests[.sha256]?.count == 64)
    }

    @Test func cancels() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        #expect(throws: Checksum.Cancelled.self) { try Checksum.compute(file, algorithms: [.md5], isCancelled: { true }) }
    }

    @Test func matchesPastedValuesLoosely() {
        let digests: [ChecksumAlgorithm: String] = [.md5: "900150983cd24fb0d6963f7d28e17f72"]
        #expect(Checksum.matches(" 9001 5098:3CD2-4FB0D6963F7D28E17F72\n", in: digests) == [.md5])
        #expect(Checksum.matches("deadbeef", in: digests).isEmpty)
        #expect(Checksum.matches("", in: digests).isEmpty)
    }
}

@Suite struct PastedChecksumTests {
    private let md5 = "d41d8cd98f00b204e9800998ecf8427e"

    @Test func readsDigestsAndSeparators() {
        #expect(Checksum.parse(md5.uppercased()) == .digest(md5))
        #expect(Checksum.parse("d4:1d:8c:d9:8f:00:b2:04:e9:80:09:98:ec:f8:42:7e") == .digest(md5))
        #expect(Checksum.parse("\(md5)  empty.txt") == .digest(md5))
        #expect(Checksum.parse("MD5 (empty.txt) = \(md5)") == .digest(md5))
    }

    @Test func tellsMalformedFromPartial() {
        #expect(Checksum.parse("") == .empty)
        #expect(Checksum.parse("  ") == .empty)
        #expect(Checksum.parse("d41d8") == .wrongLength(5))
        #expect(Checksum.parse("d41d8x") == .notHex)
        #expect(Checksum.matches("d41d8x", in: [.md5: md5]).isEmpty)
        #expect(Checksum.matches(md5, in: [.md5: md5]) == [.md5])
    }
}

@Suite struct BatchMoveStopTests {
    @Test func stopPutsEveryNameBack() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt"), b = try fixture.file("b.txt")
        var checks = 0
        #expect(throws: CancellationError.self) {
            try BatchMove.apply([(a, fixture.root.appending(path: "x.txt")), (b, fixture.root.appending(path: "y.txt"))],
                                isCancelled: { checks += 1; return checks > 3 })
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path(percentEncoded: false)).sorted()
        #expect(names == ["a.txt", "b.txt"])
    }
}

@Suite struct FlagUndoTests {
    @Test func toggledFlagUndoesAndRedoes() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt"), b = try fixture.file("b.txt")
        let (value, entry) = try Flags.toggleRecording(.hidden, on: [a, b])
        #expect(value == true)
        #expect(entry.title == "Hide 2 Items")
        #expect(try Flags.value(.hidden, of: a) && Flags.value(.hidden, of: b))
        let (redo, failures) = Undo.reverse(entry)
        #expect(failures.isEmpty)
        #expect(try !Flags.value(.hidden, of: a) && !Flags.value(.hidden, of: b))
        _ = try #require(redo).steps.isEmpty == false
        _ = Undo.reverse(try #require(redo))
        #expect(try Flags.value(.hidden, of: a))
    }
}

struct CommandGuideTopicTests {
    /// Scripts and New File explain each kind of thing and setting; search finds their text.
    @Test func scriptsAndTemplatesHaveReferenceTopics() {
        let scripts = BuiltIn.scripts.info
        #expect(scripts.topics.map(\.title) == ["Example", "What a script gets", "Kinds of script", "Settings"])
        #expect(scripts.searchableText.contains("$3"))
        #expect(BuiltIn.newFile.guideTitle == "New File and Templates")
        #expect(scripts.searchableText.contains("sys.argv[1:]"))
        #expect(!scripts.searchableText.contains("FT_"))
        #expect(BuiltIn.newFile.info.topics.map(\.title)
                == ["What counts as a template", "What New File makes", "Templates you start with", "Changing templates"])
        #expect(BuiltIn.allCases.filter { ![.scripts, .newFile].contains($0) }.allSatisfy { $0.info.topics.isEmpty })
    }
}
