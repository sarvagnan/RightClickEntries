import Foundation
import Testing
@testable import RightClickEntriesCore

extension Fixture {
    func read(_ name: String) -> String? {
        try? String(contentsOf: root.appending(path: name), encoding: .utf8)
    }

    func names(in folder: String = "") -> [String] {
        let url = folder.isEmpty ? root : root.appending(path: folder)
        return ((try? fm.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Case-sensitive existence check (attributesOfItem ignores case on APFS).
    func hasExactName(_ name: String, in folder: String = "") -> Bool {
        names(in: folder).contains(name)
    }
}

// MARK: Journal and undo

struct JournalTests {
    @Test func appendsKeepsTheNewestAndRemoves() {
        var journal = Journal()
        #expect(journal.entries.isEmpty)
        for index in 0..<(Journal.limit + 3) {
            journal.append(JournalEntry(title: "op \(index)", steps: [.created(path: "/tmp/\(index)")]))
        }
        journal.append(JournalEntry(title: "empty", steps: []))  // ignored
        journal.append(JournalEntry(title: "Admin", steps: [], adminUndo: [Admin.chmod(0o644, path: "/a")]))  // kept
        #expect(journal.entries.count == Journal.limit)
        #expect(journal.entries.last?.title == "Admin")
        journal.remove(journal.entries.last!.id)
        #expect(journal.entries.last?.title == "op \(Journal.limit + 2)")
        journal.removeAll()
        #expect(journal.entries.isEmpty)
    }

    @Test func undoReversesEveryKindOfStep() throws {
        let f = try Fixture()
        let created = try f.file("created.txt")
        let moved = try f.file("Dest/moved.txt")
        let original = try f.file("replaced.txt", "old")
        var trashedAt: NSURL?
        try f.fm.trashItem(at: original, resultingItemURL: &trashedAt)
        try f.file("replaced.txt", "new")
        let dated = try f.file("dated.txt")
        let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
        let entry = JournalEntry(title: "test", steps: [
            .created(path: created.path(percentEncoded: false)),
            .moved(from: f.root.appending(path: "moved.txt").path(percentEncoded: false), to: moved.path(percentEncoded: false)),
            .trashed(original: original.path(percentEncoded: false), trashedAt: (trashedAt! as URL).path(percentEncoded: false)),
            .attributes(path: dated.path(percentEncoded: false), saved: SavedAttributes(modified: oldDate, permissions: 0o600)),
            .removedEmptyFolder(path: f.root.appending(path: "Gone").path(percentEncoded: false)),
        ])
        #expect(Undo.undo(entry).isEmpty)
        #expect(!f.exists("created.txt"))
        #expect(f.exists("moved.txt") && !f.exists("Dest/moved.txt"))
        #expect(f.read("replaced.txt") == "old")
        let info = try FileAttributes.read(dated)
        #expect(info.modified == oldDate && info.permissions == 0o600)
        #expect(f.exists("Gone"))
    }

    @Test func redoReappliesEveryKindOfStep() throws {
        let f = try Fixture()
        let created = try f.file("created.txt", "made")
        let moved = try f.file("Dest/moved.txt", "moved")
        let original = try f.file("replaced.txt", "old")
        var trashedAt: NSURL?
        try f.fm.trashItem(at: original, resultingItemURL: &trashedAt)
        try f.file("replaced.txt", "new")
        let dated = try f.file("dated.txt")
        let newDate = Date(timeIntervalSince1970: 1_500_000_000)
        try FileAttributes.restore(SavedAttributes(modified: newDate, permissions: 0o640), on: dated)
        let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
        let entry = JournalEntry(title: "test", steps: [
            .created(path: created.path(percentEncoded: false)),
            .moved(from: f.root.appending(path: "moved.txt").path(percentEncoded: false), to: moved.path(percentEncoded: false)),
            .trashed(original: original.path(percentEncoded: false), trashedAt: (trashedAt! as URL).path(percentEncoded: false)),
            .attributes(path: dated.path(percentEncoded: false), saved: SavedAttributes(modified: oldDate, permissions: 0o600)),
        ])
        let (redo, failures) = Undo.reverse(entry)
        #expect(failures.isEmpty)
        #expect(!f.exists("created.txt") && f.exists("moved.txt") && f.read("replaced.txt") == "old")
        let redone = try #require(redo)
        #expect(redone.title == "test")

        // Redo: the reversal of the reversal puts everything back as the operation left it.
        let (again, redoFailures) = Undo.reverse(redone)
        #expect(redoFailures.isEmpty)
        #expect(f.read("created.txt") == "made")
        #expect(f.read("Dest/moved.txt") == "moved" && !f.exists("moved.txt"))
        #expect(f.read("replaced.txt") == "new")
        let info = try FileAttributes.read(dated)
        #expect(info.modified == newDate && info.permissions == 0o640)
        // And it can be undone once more.
        #expect(Undo.reverse(try #require(again)).failures.isEmpty)
        #expect(!f.exists("created.txt") && f.read("replaced.txt") == "old")
    }

    @Test func redoOfABatchRenameSwapsBack() throws {
        let f = try Fixture()
        let a = try f.file("a.txt", "A")
        let b = try f.file("b.txt", "B")
        let rules: [RenameRule] = [
            .regex(pattern: "^a$", template: "TMP", caseSensitive: true, target: .name),
            .regex(pattern: "^b$", template: "a", caseSensitive: true, target: .name),
            .regex(pattern: "^TMP$", template: "b", caseSensitive: true, target: .name),
        ]
        let plan = Renamer.plan([a, b].map { RenameInput.read($0) }, rules: rules) { f.fm.fileExists(atPath: $0.path) }
        let entry = try Renamer.apply(plan)
        let redo = try #require(Undo.reverse(entry).redo)
        #expect(f.read("a.txt") == "A" && f.read("b.txt") == "B")
        #expect(Undo.reverse(redo).failures.isEmpty)
        #expect(f.read("a.txt") == "B" && f.read("b.txt") == "A")
    }

    @Test func undoReportsWhatItCouldNotReverse() throws {
        let f = try Fixture()
        try f.file("back.txt")  // occupies the place the move would return to
        try f.file("there.txt")
        let entry = JournalEntry(title: "test", steps: [
            .moved(from: f.root.appending(path: "back.txt").path(percentEncoded: false),
                   to: f.root.appending(path: "there.txt").path(percentEncoded: false)),
        ])
        #expect(Undo.undo(entry).count == 1)
        #expect(f.exists("there.txt"))
    }
}

// MARK: Rename

struct RenameRuleTests {
    func name(_ file: String, _ rules: [RenameRule], index: Int = 0, directory: Bool = false,
              created: Date? = nil) throws -> String {
        try Renamer.newName(for: RenameInput(url: URL(filePath: "/x/\(file)"), isDirectory: directory, created: created),
                            index: index, rules: rules, now: Date(timeIntervalSince1970: 0))
    }

    @Test func replace() throws {
        #expect(try name("a-b-a.txt", [.replace(find: "A", with: "x", caseSensitive: false, occurrence: .all, target: .name)]) == "x-b-x.txt")
        #expect(try name("a-b-a.txt", [.replace(find: "A", with: "x", caseSensitive: true, occurrence: .all, target: .name)]) == "a-b-a.txt")
        #expect(try name("a-b-a.txt", [.replace(find: "a", with: "x", caseSensitive: true, occurrence: .first, target: .name)]) == "x-b-a.txt")
        #expect(try name("a-b-a.txt", [.replace(find: "a", with: "x", caseSensitive: true, occurrence: .last, target: .name)]) == "a-b-x.txt")
        #expect(try name("a.txt", [.replace(find: "txt", with: "md", caseSensitive: true, occurrence: .all, target: .fileExtension)]) == "a.md")
        #expect(try name("a.b.txt", [.replace(find: ".", with: "_", caseSensitive: true, occurrence: .all, target: .both)]) == "a_b_txt")
    }

    @Test func regexWithCaptureGroups() throws {
        let rule = RenameRule.regex(pattern: #"(\d+)-(\w+)"#, template: "$2_$1", caseSensitive: true, target: .name)
        #expect(try name("2024-report.pdf", [rule]) == "report_2024.pdf")
        #expect(throws: RenameIssue.self) {
            try name("a.txt", [.regex(pattern: "(", template: "", caseSensitive: true, target: .name)])
        }
    }

    @Test func insertRemoveTrim() throws {
        #expect(try name("photo.jpg", [.insert(text: "old-", at: .start), .insert(text: "-v2", at: .end)]) == "old-photo-v2.jpg")
        #expect(try name("IMG_1234.jpg", [.remove(count: 4, from: .start)]) == "1234.jpg")
        #expect(try name("abc.jpg", [.remove(count: 10, from: .end)]) == ".jpg")
        #expect(try name("  a   b  .txt", [.trimWhitespace]) == "a b.txt")
    }

    @Test func caseChanges() throws {
        #expect(try name("hello WORLD.TXT", [.changeCase(.lower, target: .both)]) == "hello world.txt")
        #expect(try name("hello world.txt", [.changeCase(.title, target: .name)]) == "Hello World.txt")
        #expect(try name("HELLO WORLD.txt", [.changeCase(.sentence, target: .name)]) == "Hello world.txt")
        #expect(try name("a.jpg", [.changeCase(.upper, target: .fileExtension)]) == "a.JPG")
    }

    @Test func sequenceAndDate() throws {
        let sequence = RenameRule.sequence(start: 1, step: 2, padding: 3, separator: " ", at: .start)
        #expect(try name("a.txt", [sequence], index: 0) == "001 a.txt")
        #expect(try name("a.txt", [sequence], index: 4) == "009 a.txt")
        let created = Date(timeIntervalSince1970: 86_400 * 365)  // 1971-01-01
        let date = RenameRule.date(format: "yyyy-MM-dd", source: .created, separator: "_", at: .end)
        #expect(try name("scan.pdf", [date], created: created) == "scan_1971-01-01.pdf")
        #expect(try name("scan.pdf", [date]) == "scan.pdf")  // no date: unchanged
    }

    @Test func extensions() throws {
        #expect(try name("a.jpeg", [.setExtension("jpg")]) == "a.jpg")
        #expect(try name("a.jpeg", [.setExtension(".png")]) == "a.png")
        #expect(try name("a.jpeg", [.setExtension("")]) == "a")
        #expect(try name("README", [.replace(find: "README", with: "README.md", caseSensitive: true, occurrence: .all, target: .both),
                                    .changeCase(.upper, target: .fileExtension)]) == "README.MD")
        #expect(try name("Folder.v2", [.insert(text: "x", at: .end)], directory: true) == "Folder.v2x")
    }
}

struct RenamePlanTests {
    func inputs(_ names: [String]) -> [RenameInput] {
        names.map { RenameInput(url: URL(filePath: "/d/\($0)"), isDirectory: false) }
    }

    @Test func flagsDuplicatesExistingAndInvalidNames() {
        let plan = Renamer.plan(inputs(["a.txt", "b.txt", "c.txt"]),
                                rules: [.replace(find: "b", with: "a", caseSensitive: true, occurrence: .all, target: .name)],
                                exists: { _ in false })
        // a.txt keeps its name; b.txt would land on it.
        #expect(plan.items.map(\.issue) == [nil, .duplicate, nil])
        #expect(!plan.canApply)

        let taken = Renamer.plan(inputs(["a.txt"]), rules: [.insert(text: "x", at: .start)],
                                 exists: { $0.lastPathComponent == "xa.txt" })
        #expect(taken.items[0].issue == .exists)

        let slash = Renamer.plan(inputs(["a.txt"]), rules: [.insert(text: "x/", at: .start)], exists: { _ in false })
        #expect(slash.items[0].issue == .slash)
        let empty = Renamer.plan(inputs(["a"]), rules: [.remove(count: 5, from: .start)], exists: { _ in false })
        #expect(empty.items[0].issue == .empty)
    }

    @Test func cancellationStopsCheckingDestinations() {
        var checked: [String] = []
        #expect(throws: CancellationError.self) {
            try Renamer.plan(inputs(["a.txt", "b.txt", "c.txt"]), rules: [.insert(text: "new-", at: .start)],
                             checkCancellation: {
                if !checked.isEmpty { throw CancellationError() }
            }, exists: {
                checked.append($0.lastPathComponent)
                return false
            })
        }
        #expect(checked == ["new-a.txt"])
    }

    @Test func swapsAndCaseOnlyChangesAreAllowed() {
        let swap = Renamer.plan(inputs(["a.txt", "b.txt"]),
                                rules: [.regex(pattern: "^a$|^b$", template: "", caseSensitive: true, target: .name)],
                                exists: { _ in true })
        // Both become ".txt": a real duplicate.
        #expect(swap.items.allSatisfy { $0.issue == .duplicate })

        let caseOnly = Renamer.plan(inputs(["readme.md"]), rules: [.changeCase(.upper, target: .name)], exists: { _ in true })
        #expect(caseOnly.items[0].issue == nil && caseOnly.canApply)

        let caseCollision = Renamer.plan(inputs(["A.txt", "a.txt"]), rules: [.changeCase(.lower, target: .name)],
                                         exists: { _ in true })
        #expect(caseCollision.items.contains { $0.issue == .duplicate })
        let caseSensitiveVolume = Renamer.plan(inputs(["A.txt", "b.txt"]), rules: [.changeCase(.lower, target: .name)],
                                               caseSensitive: true, exists: { _ in false })
        #expect(caseSensitiveVolume.canApply)
    }

    @Test func renamesOnDiskWithSwapsCaseChangesAndUndo() throws {
        let f = try Fixture()
        let a = try f.file("a.txt", "A")
        let b = try f.file("b.txt", "B")
        let readme = try f.file("readme.md", "R")
        // Swap a and b through a regex, and uppercase readme’s name.
        let rules: [RenameRule] = [
            .regex(pattern: "^a$", template: "TMP", caseSensitive: true, target: .name),
            .regex(pattern: "^b$", template: "a", caseSensitive: true, target: .name),
            .regex(pattern: "^TMP$", template: "b", caseSensitive: true, target: .name),
            .regex(pattern: "^readme$", template: "README", caseSensitive: true, target: .name),
        ]
        let plan = Renamer.plan([a, b, readme].map { RenameInput.read($0) }, rules: rules) { f.fm.fileExists(atPath: $0.path) }
        #expect(plan.canApply)
        let entry = try Renamer.apply(plan)
        #expect(f.read("a.txt") == "B" && f.read("b.txt") == "A")
        #expect(f.hasExactName("README.md"))

        #expect(Undo.undo(entry).isEmpty)
        #expect(f.read("a.txt") == "A" && f.read("b.txt") == "B")
        #expect(f.hasExactName("readme.md"))
    }

    @Test func refusesPlansWithIssues() throws {
        let plan = Renamer.plan(inputs(["a.txt", "b.txt"]), rules: [.setExtension("")], exists: { _ in false })
        #expect(throws: RenamePlanNotReady.self) { try Renamer.apply(Renamer.plan(inputs(["a", "a 2"]),
            rules: [.remove(count: 2, from: .end)], exists: { _ in false })) }
        #expect(plan.canApply)
    }
}

// MARK: Dates and permissions

struct AttributeTests {
    @Test func permissionAccessChecksChangedItemsAndCurrentFlags() throws {
        let f = try Fixture()
        let editable = try f.file("editable.txt")
        let locked = try f.file("locked.txt")
        try f.fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: editable.path)
        try f.fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(locked.path, 0) }

        #expect(FileAttributes.securityAccess(on: editable) == .ordinary)
        let mode = FileAttributes.PermissionChange(mode: 0o600)
        #expect(throws: CancellationError.self) {
            try FileAttributes.permissionAccess(mode, owner: nil, group: nil, on: [editable, locked], isCancelled: { true })
        }
        #expect(try FileAttributes.permissionAccess(mode, owner: nil, group: nil, on: [editable, locked]) == .ordinary)
        let different = FileAttributes.PermissionChange(mode: 0o640)
        let access = try FileAttributes.permissionAccess(different, owner: nil, group: nil, on: [editable, locked])
        #expect(access.blockingReason?.contains("locked.txt") == true)

        try #require(chflags(locked.path, 0) == 0)
        #expect(try FileAttributes.permissionAccess(different, owner: nil, group: nil, on: [editable, locked]) == .ordinary)
    }

    @Test func setsDatesIncludingDateAddedAndUndoes() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        let before = try FileAttributes.read(file)
        let target = Date(timeIntervalSince1970: 946_684_800)  // 2000-01-01
        let entry = try FileAttributes.setDates(.init(created: target, modified: target, added: target), on: [file])
        let after = try FileAttributes.read(file)
        #expect(after.created == target && after.modified == target && after.added == target)
        #expect(Undo.undo(entry).isEmpty)
        let restored = try FileAttributes.read(file)
        #expect(restored.modified == before.modified && restored.created == before.created && restored.added == before.added)
    }

    @Test func touchSetsModifiedToNow() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        try FileAttributes.setDates(.init(modified: Date(timeIntervalSince1970: 0)), on: [file])
        let now = Date()
        try FileAttributes.setDates(.touch(now), on: [file])
        let modified = try #require(try FileAttributes.read(file).modified)
        #expect(abs(modified.timeIntervalSince(now)) < 1)
    }

    @Test func datesRejectAnItemRemovedBeforeApplyWithoutChangingTheRest() throws {
        let f = try Fixture()
        let first = try f.file("first.txt")
        let removed = try f.file("removed.txt")
        let before = try FileAttributes.read(first).modified
        try f.fm.removeItem(at: removed)

        #expect(throws: (any Error).self) {
            try FileAttributes.setDates(.touch(Date(timeIntervalSince1970: 946_684_800)), on: [first, removed])
        }
        #expect(try FileAttributes.read(first).modified == before)
    }

    @Test func permissionsRecursiveKeepsDocumentsNonExecutable() throws {
        let f = try Fixture()
        let folder = try f.folder("Folder")
        let doc = try f.file("Folder/doc.txt")
        let script = try f.file("Folder/run.sh")
        try f.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: doc.path(percentEncoded: false))
        try f.fm.setAttributes([.posixPermissions: 0o744], ofItemAtPath: script.path(percentEncoded: false))
        let entry = try FileAttributes.setPermissions(.init(mode: 0o750, recursive: true), on: [folder])
        #expect(try FileAttributes.read(folder).permissions == 0o750)
        #expect(try FileAttributes.read(doc).permissions == 0o640)
        #expect(try FileAttributes.read(script).permissions == 0o750)
        #expect(Undo.undo(entry).isEmpty)
        #expect(try FileAttributes.read(doc).permissions == 0o644)
        #expect(try FileAttributes.read(script).permissions == 0o744)
    }

    @Test func symbolicAndOctal() {
        #expect(FileAttributes.symbolic(0o755) == "rwxr-xr-x")
        #expect(FileAttributes.symbolic(0o4755) == "rwsr-xr-x")
        #expect(FileAttributes.symbolic(0o2644) == "rw-r-Sr--")
        #expect(FileAttributes.symbolic(0o1777) == "rwxrwxrwt")
        #expect(FileAttributes.parseOctal("0755") == 0o755)
        #expect(FileAttributes.parseOctal("4755") == 0o4755)
        #expect(FileAttributes.parseOctal("9") == nil)
        #expect(FileAttributes.parseOctal("17777") == nil)
    }
}

// MARK: Archives

struct ArchiveTests {
    @Test(arguments: [true, false])
    func preservesLateArchiveDestination(sourceExists: Bool) throws {
        let f = try Fixture()
        let source = sourceExists ? try f.file("source.txt", "source content") : f.root.appending(path: "source.txt")
        let output = Archiver.outputURL(for: [source], format: .tar)
        let competitor = Data("another operation’s archive".utf8)
        let fm = LateArchiveDestination(output: output, contents: competitor)

        if sourceExists {
            #expect(throws: POSIXError(.EEXIST)) { try Archiver.compress([source], format: .tar, fileManager: fm) }
        } else {
            #expect(throws: ArchiveError.self) { try Archiver.compress([source], format: .tar, fileManager: fm) }
        }
        #expect(try Data(contentsOf: output) == competitor)
        let names = try f.fm.contentsOfDirectory(atPath: f.root.path(percentEncoded: false)).sorted()
        #expect(names == (sourceExists ? ["source.txt", "source.txt.tar"] : ["source.txt.tar"]))
    }

    @Test func namesAndExtensions() throws {
        #expect(Archiver.baseName(of: URL(filePath: "/a/photos.tar.gz")) == "photos")
        #expect(Archiver.baseName(of: URL(filePath: "/a/x.zip")) == "x")
        #expect(Archiver.isArchive(URL(filePath: "/a/b.TGZ")))
        #expect(!Archiver.isArchive(URL(filePath: "/a/b.txt")))
        #expect(!Archiver.isArchive(URL(filePath: "/a/.zip")))
        let f = try Fixture()
        let a = try f.file("a.txt")
        try f.file("a.txt.zip")
        #expect(Archiver.outputURL(for: [a], format: .zip).lastPathComponent == "a.txt 2.zip")
        #expect(Archiver.outputURL(for: [a, a], format: .tarGz).lastPathComponent == "Archive.tar.gz")
    }

    @Test(arguments: [ArchiveFormat.zip, .tarGz, .tarBz2, .tarXz, .tar, .sevenZip])
    func compressesAndExpandsRoundTrip(_ format: ArchiveFormat) throws {
        if format.needsSevenZip, Archiver.sevenZipPath() == nil { return }  // 7-Zip not installed
        let f = try Fixture()
        let a = try f.file("Src/café one.txt", "hello")
        let folder = try f.folder("Src/Inner")
        try f.file("Src/Inner/deep.txt", "deep")
        let (archive, entry) = try Archiver.compress([a, folder], format: format)
        #expect(archive.lastPathComponent == "Archive.\(format.fileExtension)")
        #expect(entry.steps == [.created(path: archive.path(percentEncoded: false))])
        #expect(!f.names(in: "Src").contains { $0.hasPrefix(".ft-") })  // staging cleaned up

        // Several top-level items expand into a folder named after the archive.
        let (expanded, _) = try Archiver.expand(archive)
        #expect(expanded.lastPathComponent == "Archive")
        #expect(f.read("Src/Archive/café one.txt") == "hello")
        #expect(f.read("Src/Archive/Inner/deep.txt") == "deep")
        #expect(!f.names(in: "Src/Archive").contains("__MACOSX"))
    }

    @Test func singleItemExpandsAsItselfWithAFreeName() throws {
        let f = try Fixture()
        let folder = try f.folder("Project")
        try f.file("Project/a.txt", "a")
        let (archive, _) = try Archiver.compress([folder], format: .zip)
        #expect(archive.lastPathComponent == "Project.zip")
        let (expanded, entry) = try Archiver.expand(archive)
        #expect(expanded.lastPathComponent == "Project 2")
        #expect(f.read("Project 2/a.txt") == "a")
        #expect(Undo.undo(entry).isEmpty)
        #expect(!f.exists("Project 2"))
    }

    @Test func singleFileZipExpandsNextToTheOriginal() throws {
        let f = try Fixture()
        let file = try f.file("zip-me.txt", "z")
        let (archive, _) = try Archiver.compress([file], format: .zip)
        #expect(archive.lastPathComponent == "zip-me.txt.zip")
        let (expanded, _) = try Archiver.expand(archive)
        #expect(expanded.lastPathComponent == "zip-me 2.txt")
        #expect(f.read("zip-me 2.txt") == "z")
    }

    @Test func passwordProtected7z() throws {
        guard Archiver.sevenZipPath() != nil else { return }
        let f = try Fixture()
        let a = try f.file("secret.txt", "s")
        let (archive, _) = try Archiver.compress([a], format: .sevenZip, password: "pw")
        #expect(throws: ArchiveError.self) { try Archiver.expand(archive) }
        #expect(f.names().filter { $0.hasPrefix(".ft-expand") }.isEmpty)
        let (expanded, _) = try Archiver.expand(archive, password: "pw")
        #expect(expanded.lastPathComponent == "secret 2.txt")
    }

    @Test func failuresLeaveNothingBehind() throws {
        let f = try Fixture()
        let bogus = try f.file("broken.zip", "not a zip")
        #expect(throws: ArchiveError.self) { try Archiver.expand(bogus) }
        #expect(f.names() == ["broken.zip"])
    }

    @Test func tarItemsFromDifferentFoldersKeepOnlyTheirNames() throws {
        let command = try Archiver.compressCommand([URL(filePath: "/a/x.txt"), URL(filePath: "/b/c/y.txt")],
                                                   format: .tarGz, output: URL(filePath: "/out.tar.gz"))
        #expect(command.arguments == ["-c", "-z", "--no-mac-metadata", "-f", "/out.tar.gz", "-C", "/a", "x.txt", "-C", "/b/c", "y.txt"])
    }
}

// MARK: Copy and move

struct TransferTests {
    @Test func duplicateTransferNamesPreserveFirstCopy() throws {
        let f = try Fixture()
        let first = try f.file("One/a.txt", "first")
        let second = try f.file("Two/a.txt", "second")
        let dest = try f.folder("Dest")
        let plan = try Transfer.plan([first, second], into: dest, mode: .copy)
        #expect(plan.conflicts.isEmpty)

        do {
            _ = try Transfer.apply(plan)
            Issue.record("Expected the second copy to collide")
        } catch let error as PartialFailure {
            #expect(error.underlying as? POSIXError == POSIXError(.EEXIST))
            #expect(error.entry.steps.count == 1)
        }
        #expect(f.read("Dest/a.txt") == "first")
        #expect(try f.fm.contentsOfDirectory(atPath: dest.path(percentEncoded: false)) == ["a.txt"])
    }

    @Test func removesPrivateTransferOutputOnFailure() throws {
        let f = try Fixture()
        let dest = try f.folder("Dest")
        let plan = try Transfer.plan([f.root.appending(path: "missing.txt")], into: dest, mode: .copy)
        #expect(throws: PartialFailure.self) { try Transfer.apply(plan) }
        #expect(try f.fm.contentsOfDirectory(atPath: dest.path(percentEncoded: false)).isEmpty)
    }

    @Test func copiesWithoutConflictsAndUndoTrashesCopies() throws {
        let f = try Fixture()
        let a = try f.file("Src/a.txt", "a")
        let folder = try f.folder("Src/Sub")
        try f.file("Src/Sub/b.txt", "b")
        let dest = try f.folder("Dest")
        let plan = try Transfer.plan([a, folder], into: dest, mode: .copy)
        #expect(plan.conflicts.isEmpty)
        let result = try Transfer.apply(plan)
        #expect(f.read("Dest/a.txt") == "a" && f.read("Dest/Sub/b.txt") == "b")
        #expect(f.exists("Src/a.txt"))
        #expect(Undo.undo(result.entry).isEmpty)
        #expect(f.names(in: "Dest").isEmpty && f.exists("Src/a.txt"))
    }

    @Test func conflictChoices() throws {
        let f = try Fixture()
        let keep = try f.file("Src/keep.txt", "new")
        let replace = try f.file("Src/replace.txt", "new")
        let skip = try f.file("Src/skip.txt", "new")
        let older = try f.file("Src/older.txt", "new")
        for name in ["keep", "replace", "skip"] { try f.file("Dest/\(name).txt", "old") }
        try f.file("Dest/older.txt", "old")
        try FileAttributes.setDates(.init(modified: Date(timeIntervalSince1970: 0)), on: [older])
        var plan = try Transfer.plan([keep, replace, skip, older], into: f.root.appending(path: "Dest"), mode: .copy)
        #expect(plan.conflicts.count == 4 && plan.items.allSatisfy { $0.choice == .keepBoth })
        plan.items[1].choice = .replace
        plan.items[2].choice = .skip
        plan.items[3].choice = .replaceIfNewer
        let result = try Transfer.apply(plan)
        #expect(result.skipped == 2)
        #expect(f.read("Dest/keep.txt") == "old" && f.read("Dest/keep 2.txt") == "new")
        #expect(f.read("Dest/replace.txt") == "new")
        #expect(f.read("Dest/skip.txt") == "old")
        #expect(f.read("Dest/older.txt") == "old")
        // Undo puts the replaced file back from the Trash.
        #expect(Undo.undo(result.entry).isEmpty)
        #expect(f.read("Dest/replace.txt") == "old" && !f.exists("Dest/keep 2.txt"))
    }

    @Test func mergeFoldersWithNestedPolicyThenUndoMove() throws {
        let f = try Fixture()
        let src = try f.folder("Src/Photos")
        try f.file("Src/Photos/new.jpg", "n")
        try f.file("Src/Photos/both.jpg", "src")
        try f.file("Src/Photos/Trip/day1.jpg", "d1")
        try f.file("Dest/Photos/both.jpg", "dest")
        try f.file("Dest/Photos/Trip/day0.jpg", "d0")
        var plan = try Transfer.plan([src], into: f.root.appending(path: "Dest"), mode: .move)
        #expect(plan.items[0].canMerge)
        plan.items[0].choice = .merge
        plan.nestedChoice = .skip
        let result = try Transfer.apply(plan)
        #expect(f.names(in: "Dest/Photos") == ["Trip", "both.jpg", "new.jpg"])
        #expect(f.read("Dest/Photos/both.jpg") == "dest")
        #expect(f.names(in: "Dest/Photos/Trip") == ["day0.jpg", "day1.jpg"])
        #expect(f.exists("Src/Photos/both.jpg"))  // skipped, so the source folder stays
        #expect(Undo.undo(result.entry).isEmpty)
        #expect(f.names(in: "Src/Photos") == ["Trip", "both.jpg", "new.jpg"])
        #expect(f.names(in: "Dest/Photos/Trip") == ["day0.jpg"])
    }

    @Test func moveIntoItselfIsRefusedAndMoveOntoItselfIsSkipped() throws {
        let f = try Fixture()
        let folder = try f.folder("A")
        let inner = try f.folder("A/B")
        #expect(throws: TransferError.self) { try Transfer.plan([folder], into: inner, mode: .move) }
        let file = try f.file("same.txt")
        let plan = try Transfer.plan([file], into: f.root, mode: .move)
        #expect(plan.items[0].choice == .skip)
        let copyHere = try Transfer.apply(try Transfer.plan([file], into: f.root, mode: .copy))
        #expect(f.exists("same 2.txt") && copyHere.skipped == 0)
    }

    @Test func verifiesCopiesAndReportsProgress() throws {
        let f = try Fixture()
        let big = f.root.appending(path: "Src/big.bin")
        try f.fm.createDirectory(at: big.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<3_000_000).map { UInt8($0 % 251) }).write(to: big)
        var plan = try Transfer.plan([big], into: try f.folder("Dest"), mode: .copy)
        plan.verify = true
        let seen = Seen()
        _ = try Transfer.apply(plan, progress: { seen.last = $0 })
        #expect(seen.last == 3_000_000)
        #expect(try Data(contentsOf: f.root.appending(path: "Dest/big.bin")) == Data(contentsOf: big))
    }

    @Test func cancellingStopsAndRecordsWhatWasDone() throws {
        let f = try Fixture()
        let a = try f.file("Src/a.txt")
        let b = try f.file("Src/b.txt")
        let firstDone = Seen()
        let plan = try Transfer.plan([a, b], into: try f.folder("Dest"), mode: .copy)
        do {
            // Cancel as soon as the first file reports it’s finished.
            _ = try Transfer.apply(plan, progress: { _ in firstDone.last = 1 }, isCancelled: { firstDone.last == 1 })
            Issue.record("Expected cancellation")
        } catch let failure as PartialFailure {
            #expect(failure.underlying is CancellationError)
            #expect(failure.entry.steps.count == 1)
        }
    }
}

final class Seen: @unchecked Sendable {
    var last: Int64 = 0
}

/// Installs the competing file as the name probe reports its earlier, empty state.
private final class LateArchiveDestination: FileManager, @unchecked Sendable {
    private let output: URL
    private let contents: Data

    init(output: URL, contents: Data) {
        self.output = output
        self.contents = contents
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        do {
            return try super.attributesOfItem(atPath: path)
        } catch where path == output.path(percentEncoded: false) {
            try contents.write(to: output, options: .withoutOverwriting)
            throw error
        }
    }
}
