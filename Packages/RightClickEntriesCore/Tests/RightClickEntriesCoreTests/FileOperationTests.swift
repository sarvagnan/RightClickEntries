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
}

@Suite struct PastedChecksumTests {
    private let md5 = "d41d8cd98f00b204e9800998ecf8427e"

    @Test func readsDigestsAndSeparators() {
        #expect(Checksum.parse(md5.uppercased()) == .digest(md5))
        #expect(Checksum.parse("d4:1d:8c:d9:8f:00:b2:04:e9:80:09:98:ec:f8:42:7e") == .digest(md5))
        #expect(Checksum.parse(" d41d 8cd9-8f00b204e9800998ecf8427e\n") == .digest(md5))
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

    @Test func rollbackPreservesNewFileAtOriginalPath() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt", "original-a")
        let b = try fixture.file("b.txt", "original-b")
        var checks = 0
        do {
            try BatchMove.apply([(a, fixture.root.appending(path: "x.txt")), (b, fixture.root.appending(path: "y.txt"))],
                                isCancelled: {
                                    checks += 1
                                    // After `a` has been staged to temp, another process creates a new `a.txt`.
                                    if checks == 2 {
                                        try? Data("newcomer".utf8).write(to: a)
                                    }
                                    return checks > 2
                                })
            Issue.record("Expected rollback error")
        } catch let error as BatchMove.RollbackPreservedError {
            #expect(error.underlying is CancellationError)
            #expect(error.preserved.count == 1)
            #expect(error.preserved[0].original == PathFormat.posixPath(a))
            #expect(try Data(contentsOf: a) == Data("newcomer".utf8))
            #expect(try Data(contentsOf: URL(filePath: error.preserved[0].staged)) == Data("original-a".utf8))
            #expect(try Data(contentsOf: b) == Data("original-b".utf8))
        }
    }

    @Test func rollbackDoesNotMoveUnrelatedOccupantAtTempPath() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt", "original-a")
        let b = try fixture.file("b.txt", "original-b")
        let x = fixture.root.appending(path: "x.txt")
        let y = fixture.root.appending(path: "y.txt")
        var checks = 0
        var occupiedTemp: URL?
        do {
            try BatchMove.apply([(a, x), (b, y)], isCancelled: {
                checks += 1
                // checks 1, 2: staging a->temp0, b->temp1
                // check 3: moving temp0->x
                // check 4: before moving temp1->y, temp0 is vacant and temp1 is still present.
                if checks == 4 {
                    let entries = (try? FileManager.default.contentsOfDirectory(
                        atPath: fixture.root.path(percentEncoded: false)
                    )) ?? []
                    if let temp1 = entries.first(where: { $0.hasPrefix(".ft-move-") && $0.hasSuffix("-1") }) {
                        let temp0Name = String(temp1.dropLast(1)) + "0"
                        let temp0URL = fixture.root.appending(path: temp0Name)
                        occupiedTemp = temp0URL
                        try? Data("unrelated-occupant".utf8).write(to: temp0URL)
                    }
                    return true
                }
                return false
            })
            Issue.record("Expected rollback error")
        } catch let error as BatchMove.RollbackPreservedError {
            #expect(error.underlying is CancellationError)
            let occupant = try #require(occupiedTemp)
            #expect(try Data(contentsOf: occupant) == Data("unrelated-occupant".utf8))
            #expect(!FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
            #expect(try Data(contentsOf: x) == Data("original-a".utf8))
            #expect(try Data(contentsOf: b) == Data("original-b".utf8))
            #expect(error.preserved.count == 1)
            #expect(error.preserved[0].staged == PathFormat.posixPath(x))
            #expect(error.preserved[0].original == PathFormat.posixPath(a))
        }
    }

    @Test func customFileManagerRollbackSkipsOccupiedTempPath() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt", "original-a")
        let b = try fixture.file("b.txt", "original-b")
        let x = fixture.root.appending(path: "x.txt")
        let y = fixture.root.appending(path: "y.txt")
        var checks = 0
        var occupiedTemp: URL?
        do {
            try BatchMove.apply([(a, x), (b, y)], fileManager: FileManager(), isCancelled: {
                checks += 1
                if checks == 4 {
                    let entries = (try? FileManager.default.contentsOfDirectory(
                        atPath: fixture.root.path(percentEncoded: false)
                    )) ?? []
                    if let temp1 = entries.first(where: { $0.hasPrefix(".ft-move-") && $0.hasSuffix("-1") }) {
                        let temp0URL = fixture.root.appending(path: String(temp1.dropLast(1)) + "0")
                        occupiedTemp = temp0URL
                        try? Data("unrelated-occupant".utf8).write(to: temp0URL)
                    }
                    return true
                }
                return false
            })
            Issue.record("Expected rollback error")
        } catch let error as BatchMove.RollbackPreservedError {
            let occupant = try #require(occupiedTemp)
            #expect(try Data(contentsOf: occupant) == Data("unrelated-occupant".utf8))
            #expect(!FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
            #expect(try Data(contentsOf: x) == Data("original-a".utf8))
            #expect(try Data(contentsOf: b) == Data("original-b".utf8))
            #expect(error.preserved.count == 1)
            #expect(error.preserved[0].staged == PathFormat.posixPath(x))
            #expect(error.preserved[0].original == PathFormat.posixPath(a))
        }
    }

    @Test func rollbackDoesNotRelocateReplacedDestination() throws {
        let fixture = try Fixture()
        let a = try fixture.file("a.txt", "original-a")
        let b = try fixture.file("b.txt", "original-b")
        let x = fixture.root.appending(path: "x.txt")
        let y = fixture.root.appending(path: "y.txt")
        var checks = 0
        do {
            try BatchMove.apply([(a, x), (b, y)], isCancelled: {
                checks += 1
                // After `a` moved to `x`, another process replaces `x` with an unrelated file.
                if checks == 4 {
                    try? FileManager.default.removeItem(at: x)
                    try? Data("concurrent-replacement".utf8).write(to: x)
                    return true
                }
                return false
            })
            Issue.record("Expected rollback error")
        } catch let error as BatchMove.RollbackPreservedError {
            #expect(try Data(contentsOf: x) == Data("concurrent-replacement".utf8))
            #expect(!FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
            #expect(try Data(contentsOf: b) == Data("original-b".utf8))
            #expect(error.preserved.count == 1)
            #expect(error.preserved[0].staged == PathFormat.posixPath(x))
            #expect(error.preserved[0].original == PathFormat.posixPath(a))
        }
    }

    @Test func batchSymlinksHandleLeadingCombiningMark() throws {
        let fixture = try Fixture()
        let combining = try fixture.file("\u{0301}note.txt", "combining")
        var items = [combining]
        for index in 1...16 {
            items.append(try fixture.file("item-\(index).txt", "\(index)"))
        }
        let links = try Symlink.create(for: items)
        #expect(links.count == 17)
        #expect(links[0].deletingLastPathComponent().standardizedFileURL == fixture.root.standardizedFileURL)
        let dest = try FileManager.default.destinationOfSymbolicLink(atPath: links[0].path(percentEncoded: false))
        #expect(dest == "\u{0301}note.txt")
        #expect(try Data(contentsOf: links[0]) == Data("combining".utf8))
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
        let redoEntry = try #require(redo)
        #expect(!redoEntry.steps.isEmpty)
        _ = Undo.reverse(redoEntry)
        #expect(try Flags.value(.hidden, of: a))
    }
}
