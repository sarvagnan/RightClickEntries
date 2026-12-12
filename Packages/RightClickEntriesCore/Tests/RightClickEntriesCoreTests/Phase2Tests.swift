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
    @Test func appendsKeepsTheNewestAndRemoves() throws {
        var journal = Journal()
        #expect(journal.entries.isEmpty)
        for index in 0..<(Journal.limit + 3) {
            journal.append(JournalEntry(title: "op \(index)", steps: [.created(path: "/tmp/\(index)")]))
        }
        journal.append(JournalEntry(title: "empty", steps: []))  // ignored
        journal.append(JournalEntry(title: "Admin", steps: [], adminUndo: [Admin.chmod(0o644, path: "/a")]))  // kept
        #expect(journal.entries.count == Journal.limit)
        #expect(journal.entries.last?.title == "Admin")
        journal.remove(try #require(journal.entries.last).id)
        #expect(journal.entries.last?.title == "op \(Journal.limit + 2)")
        journal.removeAll()
        #expect(journal.entries.isEmpty)
    }

    @Test func undoReversesEveryKindOfStep() throws {
        let f = try Fixture()
        let created = try f.file("created.txt")
        let original = try f.file("replaced.txt", "old")
        var trashedAt: NSURL?
        try f.fm.trashItem(at: original, resultingItemURL: &trashedAt)
        try f.file("replaced.txt", "new")
        let dated = try f.file("dated.txt")
        let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
        let entry = JournalEntry(title: "test", steps: [
            .created(path: created.path(percentEncoded: false)),
            .trashed(original: original.path(percentEncoded: false), trashedAt: try #require(trashedAt as URL?).path(percentEncoded: false)),
            .attributes(path: dated.path(percentEncoded: false), saved: SavedAttributes(modified: oldDate, permissions: 0o600)),
        ])
        #expect(Undo.undo(entry).isEmpty)
        #expect(!f.exists("created.txt"))
        #expect(f.read("replaced.txt") == "old")
        let info = try FileAttributes.read(dated)
        #expect(info.modified == oldDate && info.permissions == 0o600)
    }

    @Test func redoReappliesEveryKindOfStep() throws {
        let f = try Fixture()
        let created = try f.file("created.txt", "made")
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
            .trashed(original: original.path(percentEncoded: false), trashedAt: try #require(trashedAt as URL?).path(percentEncoded: false)),
            .attributes(path: dated.path(percentEncoded: false), saved: SavedAttributes(modified: oldDate, permissions: 0o600)),
        ])
        let (redo, failures) = Undo.reverse(entry)
        #expect(failures.isEmpty)
        #expect(!f.exists("created.txt") && f.read("replaced.txt") == "old")
        let redone = try #require(redo)
        #expect(redone.title == "test")

        // Redo: the reversal of the reversal puts everything back as the operation left it.
        let (again, redoFailures) = Undo.reverse(redone)
        #expect(redoFailures.isEmpty)
        #expect(f.read("created.txt") == "made")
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
        let original = try f.file("back.txt", "old")
        var trashedAt: NSURL?
        try f.fm.trashItem(at: original, resultingItemURL: &trashedAt)
        try f.file("back.txt", "new")  // occupies the place the trashed item would return to
        let entry = JournalEntry(title: "test", steps: [
            .trashed(original: original.path(percentEncoded: false), trashedAt: try #require(trashedAt as URL?).path(percentEncoded: false),
                     requireVacant: true),
        ])
        #expect(Undo.undo(entry).count == 1)
        #expect(f.read("back.txt") == "new")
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

    /// The extension is what Finder (`NSString.pathExtension`) calls one.
    @Test(arguments: ["Meeting v2.5 draft", "report.x y", "..profile", ".bashrc", "x.", "a.tar.gz", "photo.JPEG"])
    func extensionsMatchFinder(_ file: String) throws {
        let ext = (file as NSString).pathExtension
        #expect(try name(file, [.setExtension("new")]) == (ext.isEmpty ? file : String(file.dropLast(ext.count + 1))) + ".new")
    }

    /// A link is read as itself: a link to a folder isn't a folder, and its dates are its own.
    @Test func readsLinksThemselves() throws {
        let f = try Fixture()
        let folder = try f.folder("Folder")
        let link = f.root.appending(path: "link")
        try f.fm.createSymbolicLink(at: link, withDestinationURL: folder)
        try FileAttributes.setDates(.init(modified: Date(timeIntervalSince1970: 1_000_000_000)), on: [link])
        let input = RenameInput.read(link)
        #expect(!input.isDirectory)
        #expect(input.modified == Date(timeIntervalSince1970: 1_000_000_000))
        #expect(RenameInput.read(folder).isDirectory)
        #expect(RenameInput.read([link, folder]).map(\.isDirectory) == [false, true])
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
        #expect(throws: RenamePlanNotReady.self) { try Renamer.apply(plan) }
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

    @Test func datesOnSymlinkDoNotMutateTargetAndUndoRestoresLink() throws {
        let f = try Fixture()
        let target = try f.file("target.txt", "target")
        let link = f.root.appending(path: "link.txt", directoryHint: .notDirectory)
        try f.fm.createSymbolicLink(at: link, withDestinationURL: target)

        let targetDate = Date(timeIntervalSince1970: 1_500_000_000)
        let linkOriginalDate = Date(timeIntervalSince1970: 1_600_000_000)
        let linkNewDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileAttributes.setDates(.init(modified: targetDate, accessed: targetDate), on: [target])
        try FileAttributes.setDates(.init(modified: linkOriginalDate, accessed: linkOriginalDate), on: [link])
        #expect(try FileAttributes.read(target).modified == targetDate)
        #expect(try FileAttributes.read(link).modified == linkOriginalDate)

        let entry = try FileAttributes.setDates(.init(modified: linkNewDate, accessed: linkNewDate), on: [link])
        #expect(try FileAttributes.read(link).modified == linkNewDate)
        #expect(try FileAttributes.read(target).modified == targetDate)

        #expect(Undo.undo(entry).isEmpty)
        #expect(try FileAttributes.read(link).modified == linkOriginalDate)
        #expect(try FileAttributes.read(target).modified == targetDate)
    }

    @Test func permissionsOnSymlinkApplyUndoRedoUseTargetMode() throws {
        let f = try Fixture()
        let target = try f.file("target.txt", "target")
        let link = f.root.appending(path: "link.txt", directoryHint: .notDirectory)
        try f.fm.createSymbolicLink(at: link, withDestinationURL: target)
        try f.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path(percentEncoded: false))
        _ = lchmod(link.path(percentEncoded: false), 0o755)

        let editorInfos = try FileAttributes.readPermissionsSelection([link])
        #expect(editorInfos.first?.permissions == 0o644)
        let customManagerInfos = try FileAttributes.readPermissionsSelection([link], fileManager: FileManager())
        #expect(customManagerInfos.first?.permissions == 0o644)
        #expect(try FileAttributes.readPermissionMode(link, fileManager: FileManager()) == 0o644)

        let entry = try FileAttributes.setPermissions(.init(mode: 0o600), on: [link])
        #expect(try FileAttributes.readPermissionMode(target) == 0o600)

        let (redoEntry, undoFailures) = Undo.reverse(entry)
        #expect(undoFailures.isEmpty)
        #expect(try FileAttributes.readPermissionMode(target) == 0o644)

        let redo = try #require(redoEntry)
        let (_, redoFailures) = Undo.reverse(redo)
        #expect(redoFailures.isEmpty)
        #expect(try FileAttributes.readPermissionMode(target) == 0o600)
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

    /// A link to a folder isn't offered as a folder, and a recursive change leaves what's
    /// inside alone, so what the window shows and what's applied agree.
    @Test func permissionsOnALinkToAFolderDoNotDescend() throws {
        let f = try Fixture()
        let folder = try f.folder("Folder")
        let doc = try f.file("Folder/doc.txt")
        try f.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path(percentEncoded: false))
        try f.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: doc.path(percentEncoded: false))
        let link = f.root.appending(path: "link")
        try f.fm.createSymbolicLink(at: link, withDestinationURL: folder)

        let info = try #require(try FileAttributes.readPermissionsSelection([link]).first)
        #expect(!info.isDirectory && info.permissions == 0o755)
        let change = FileAttributes.PermissionChange(mode: 0o700, recursive: true)
        #expect(try FileAttributes.permissionTargets(change, on: [link]).count == 1)
        let entry = try FileAttributes.setPermissions(change, on: [link])
        #expect(try FileAttributes.readPermissionMode(folder) == 0o700)
        #expect(try FileAttributes.readPermissionMode(doc) == 0o644)
        #expect(Undo.undo(entry).isEmpty)
        #expect(try FileAttributes.readPermissionMode(folder) == 0o755)
    }

    @Test(arguments: [
        (0o640, "Owner can read and write; group can read; everyone else has no access"),
        (0o755, "Owner can read, write and run; group can read and run; everyone else can read and run"),
        (0o4700, "Owner can read, write and run; group has no access; everyone else has no access; set user ID"),
        (0o3000, "Owner has no access; group has no access; everyone else has no access; set group ID; sticky"),
    ])
    func spokenPermissions(mode: Int, words: String) {
        #expect(FileAttributes.spoken(mode) == words)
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
        #expect(Archiver.isArchive(URL(filePath: "/a/b.TGZ")))
        #expect(!Archiver.isArchive(URL(filePath: "/a/b.txt")))
        #expect(!Archiver.isArchive(URL(filePath: "/a/.zip")))
        let f = try Fixture()
        let a = try f.file("a.txt")
        try f.file("a.txt.zip")
        #expect(Archiver.outputURL(for: [a], format: .zip).lastPathComponent == "a.txt 2.zip")
        #expect(Archiver.outputURL(for: [a, a], format: .tarGz).lastPathComponent == "Archive.tar.gz")
    }

    @Test(arguments: [ArchiveFormat.zip, .tarGz, .tarBz2, .tarXz, .tar])
    func compressesRoundTrip(_ format: ArchiveFormat) throws {
        try checkRoundTrip(format)
    }

    @Test(.enabled(if: Archiver.sevenZipPath() != nil, "7-Zip isn’t installed"))
    func compresses7zRoundTrip() throws {
        try checkRoundTrip(.sevenZip)
    }

    private func checkRoundTrip(_ format: ArchiveFormat) throws {
        let f = try Fixture()
        let a = try f.file("Src/café one.txt", "hello")
        let folder = try f.folder("Src/Inner")
        try f.file("Src/Inner/deep.txt", "deep")
        let (archive, entry) = try Archiver.compress([a, folder], format: format)
        #expect(archive.lastPathComponent == "Archive.\(format.fileExtension)")
        #expect(entry.steps == [.created(path: archive.path(percentEncoded: false))])
        #expect(!f.names(in: "Src").contains { $0.hasPrefix(".ft-") })  // staging cleaned up

        _ = try Unpack.archive(archive, into: "Unpacked")
        #expect(f.read("Src/Unpacked/café one.txt") == "hello")
        #expect(f.read("Src/Unpacked/Inner/deep.txt") == "deep")
    }

    @Test(.enabled(if: Archiver.sevenZipPath() != nil, "7-Zip isn’t installed"))
    func passwordProtected7z() throws {
        let f = try Fixture()
        let a = try f.file("secret.txt", "s")
        let (archive, _) = try Archiver.compress([a], format: .sevenZip, password: "pw")
        #expect(throws: ArchiveError.self) { try Unpack.archive(archive, into: "No Password") }
        _ = try Unpack.archive(archive, into: "Unpacked", password: "pw")
        #expect(f.read("Unpacked/secret.txt") == "s")
    }

    @Test func tarItemsFromDifferentFoldersKeepOnlyTheirNames() throws {
        let command = try Archiver.compressCommand([URL(filePath: "/a/x.txt"), URL(filePath: "/b/c/y.txt")],
                                                   format: .tarGz, output: URL(filePath: "/out.tar.gz"))
        #expect(command.arguments == ["-c", "-z", "--no-mac-metadata", "-f", "/out.tar.gz", "-C", "/a", "x.txt", "-C", "/b/c", "y.txt"])
    }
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
