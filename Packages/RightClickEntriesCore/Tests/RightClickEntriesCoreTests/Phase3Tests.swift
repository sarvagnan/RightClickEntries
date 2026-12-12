import Foundation
import Testing
@testable import RightClickEntriesCore

// MARK: Folder compare and sync

struct FolderSyncTests {
    /// Left and Right with one of each kind of difference.
    func makeTrees(_ f: Fixture) throws -> (URL, URL) {
        let left = try f.folder("Left")
        let right = try f.folder("Right")
        try f.file("Left/same.txt", "same")
        try f.file("Right/same.txt", "same")
        try f.file("Left/left-only.txt", "L")
        try f.file("Left/LeftDir/inner.txt", "i")
        try f.file("Right/right-only.txt", "R")
        try f.file("Left/changed.txt", "new left")
        try f.file("Right/changed.txt", "old")
        try f.file("Left/older.txt", "old")
        try f.file("Right/older.txt", "newer right")
        try f.file("Left/.DS_Store", "x")
        try f.file("Left/Sub/deep.txt", "d")
        try f.file("Right/Sub/deep.txt", "d")
        let past = Date(timeIntervalSinceNow: -3600)
        let now = Date()
        for (path, date) in [("Left/same.txt", past), ("Right/same.txt", past), ("Left/changed.txt", now),
                             ("Right/changed.txt", past), ("Left/older.txt", past), ("Right/older.txt", now),
                             ("Left/Sub/deep.txt", past), ("Right/Sub/deep.txt", past)] {
            try FileAttributes.setDates(.init(modified: date), on: [f.root.appending(path: path)])
        }
        return (left, right)
    }

    @Test func diffReportsEachKindOnce() throws {
        let f = try Fixture()
        let (left, right) = try makeTrees(f)
        let diff = try FolderCompare.diff(left: left, right: right)
        let kinds = Dictionary(uniqueKeysWithValues: diff.map { ($0.path, $0.kind) })
        #expect(kinds["same.txt"] == .same)
        #expect(kinds["left-only.txt"] == .leftOnly)
        #expect(kinds["LeftDir"] == .leftOnly)
        #expect(kinds["LeftDir/inner.txt"] == nil)  // reported through its folder
        #expect(kinds["right-only.txt"] == .rightOnly)
        #expect(kinds["changed.txt"] == .leftNewer)
        #expect(kinds["older.txt"] == .rightNewer)
        #expect(kinds["Sub/deep.txt"] == .same)
        #expect(kinds[".DS_Store"] == nil)  // excluded by default
    }

    @Test func compareContentsCatchesSameSizeEdits() throws {
        let f = try Fixture()
        try f.file("L/a.txt", "abc")
        try f.file("R/a.txt", "xyz")
        let date = Date(timeIntervalSinceNow: -60)
        try FileAttributes.setDates(.init(modified: date), on: [f.root.appending(path: "L/a.txt"), f.root.appending(path: "R/a.txt")])
        let byDate = try FolderCompare.diff(left: f.root.appending(path: "L"), right: f.root.appending(path: "R"))
        #expect(byDate.first?.kind == .same)
        let byContent = try FolderCompare.diff(left: f.root.appending(path: "L"), right: f.root.appending(path: "R"),
                                               options: .init(compareContents: true))
        #expect(byContent.first?.kind == .different)
    }

    /// The patterns typed into "Skip names matching" (the syncExcludes setting): shell
    /// patterns and plain names, matched against names at any depth.
    @Test func excludesMatchShellPatternsAtAnyDepth() throws {
        let f = try Fixture()
        for side in ["L", "R"] {
            try f.file("\(side)/notes.txt", "n")
            try f.file("\(side)/Sub/notes.txt", "n")
        }
        try f.file("L/build.tmp", "t")
        try f.file("L/Sub/Deeper/cache.tmp", "t")
        try f.file("L/node_modules/x.js", "x")
        try f.file("R/Sub/node_modules/y.js", "y")
        let options = CompareOptions(excludes: ["*.tmp", "node_modules"])
        let left = try FolderCompare.scan(f.root.appending(path: "L"), options: options)
        #expect(Set(left.keys) == ["notes.txt", "Sub", "Sub/notes.txt", "Sub/Deeper"])
        let diff = try FolderCompare.diff(left: f.root.appending(path: "L"), right: f.root.appending(path: "R"), options: options)
        #expect(diff.map(\.path) == ["notes.txt", "Sub/Deeper", "Sub/notes.txt"])
        #expect(diff.map(\.kind) == [.same, .leftOnly, .same])
    }

    /// Sizes are lstat's, folders and links included.
    @Test func entrySizesMatchLstat() throws {
        let f = try Fixture()
        let root = try f.folder("T")
        try f.file("T/Folder/a.txt", "abc")
        try f.file("T/Folder/b.txt", "abcdef")
        try f.fm.createSymbolicLink(atPath: root.appending(path: "link").path, withDestinationPath: "Folder/a.txt")
        let entries = try FolderCompare.scan(root)
        for (path, entry) in entries {
            var info = stat()
            #expect(lstat(root.appending(path: path).path, &info) == 0)
            #expect(entry.size == info.st_size, "\(path)")
        }
        #expect(entries.count == 4)
    }
}

// MARK: Scripts

struct ScriptTests {
    @Test func seedsLoadsAndReadsManifests() throws {
        let f = try Fixture()
        let folder = f.root.appending(path: "Scripts", directoryHint: .isDirectory)
        try ScriptCatalog.seedIfNeeded(at: folder)
        try Data("on run argv\nend run\n".utf8).write(to: folder.appending(path: "Tell.applescript"))
        try Data("print('hi')\n".utf8).write(to: folder.appending(path: "hello.py"))
        try Data("not a script".utf8).write(to: folder.appending(path: "notes.txt"))
        try Data("x".utf8).write(to: folder.appending(path: "data.bin"))  // not executable
        let scripts = ScriptCatalog.load(from: folder)
        #expect(scripts.map(\.title) == ["Count Lines", "hello", "Tell"])
        #expect(scripts.map(\.kind) == [.shell, .python, .appleScript])
        #expect(scripts[0].showsOutput && scripts[0].manifest.requires == .filesOnly)
    }

    /// The paths are the only input: no FT_ variables, as in the App Store edition.
    @Test func runsWithArgumentsOnly() throws {
        let f = try Fixture()
        let script = try f.file("Scripts/echo.sh", #"echo "args=$#|$1|$2|${FT_MENU_KIND-unset}|${FT_TARGET_DIR-unset}|${FT_SELECTION-unset}""#)
        let envelope = CommandEnvelope(action: .runScript(path: script.path, showsOutput: true), menuKind: .items,
                                       selection: ["/tmp/a b.txt", "/tmp/c.txt"], folder: "/tmp/")
        let command = ScriptCatalog.command(for: Script(url: script, kind: .shell, manifest: .init()), envelope: envelope)
        let collected = Collected()
        let status = try ScriptRunner.run(command, output: { collected.append($0) })
        #expect(status == 0)
        #expect(collected.text.contains("args=2|/tmp/a b.txt|/tmp/c.txt|unset|unset|unset"))
    }

    @Test func appleScriptGetsPathsAsArgv() throws {
        let f = try Fixture()
        let script = try f.file("Scripts/count.applescript", "on run argv\nreturn (count of argv) as text\nend run\n")
        let envelope = CommandEnvelope(action: .runScript(path: script.path, showsOutput: true), menuKind: .items,
                                       selection: ["/a", "/b", "/c"], folder: nil)
        let command = ScriptCatalog.command(for: Script(url: script, kind: .appleScript, manifest: .init()), envelope: envelope)
        let collected = Collected()
        #expect(try ScriptRunner.run(command, output: { collected.append($0) }) == 0)
        #expect(collected.text.trimmingCharacters(in: .whitespacesAndNewlines) == "3")
    }

    @Test func failingScriptReportsItsStatus() throws {
        let f = try Fixture()
        let script = try f.file("Scripts/fail.sh", "echo oops >&2; exit 3")
        let envelope = CommandEnvelope(action: .runScript(path: script.path, showsOutput: false), menuKind: .items, selection: ["/a"], folder: nil)
        let collected = Collected()
        let status = try ScriptRunner.run(ScriptCatalog.command(for: Script(url: script, kind: .shell, manifest: .init()), envelope: envelope),
                                          output: { collected.append($0) })
        #expect(status == 3 && collected.text.contains("oops"))
    }

    @Test func decoderPreservesSplitScalarsAndFlushesIncompleteTail() {
        var decoder = ScriptUTF8Decoder()
        #expect(decoder.decode(Data([0x41, 0xF0])) == "A")
        #expect(decoder.decode(Data([0x9F, 0x98])) == "")
        #expect(decoder.decode(Data([0x80, 0x42, 0xE2])) == "😀B")
        #expect(decoder.decode(Data(), endOfStream: true) == "�")
    }

    @Test(arguments: [false, true])
    func unixRunnersDrainInOrderWithInheritedDescriptors(useUserTask: Bool) async throws {
        let f = try Fixture()
        let url = try f.file("stream.sh", #"""
        #!/bin/sh
        printf 'A\360\237'
        sleep .15
        printf '\230\200B' >&2
        (sleep 3; printf 'late') &
        printf 'TAIL'
        """#)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let collected = Collected()
        let output: @Sendable (String) -> Void = { collected.append($0) }
        let start = ContinuousClock.now
        let status: Int32
        if useUserTask {
            status = try await UserScriptRunner.run(Script(url: url, kind: .shell, manifest: .init()), paths: [], output: output)
        } else {
            status = try await ScriptRunner.runAsync(ArchiveCommand(executable: url.path, arguments: []), output: output)
        }
        #expect(status == 0)
        #expect(collected.text == "A😀BTAIL")
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test func stoppingScriptDeliversTerminationOutputBeforeThrowing() async throws {
        let command = ArchiveCommand(executable: "/bin/sh", arguments: ["-c", """
            trap 'printf tail >&2; exit 0' TERM
            printf ready
            (sleep 3) &
            wait
            """])
        let collected = Collected()
        await #expect(throws: CancellationError.self) {
            try await ScriptRunner.runAsync(command, output: { collected.append($0) },
                                            isCancelled: { collected.text.hasPrefix("ready") })
        }
        #expect(collected.text == "readytail")
    }

    @Test func scriptEntriesUseManifestRules() {
        let script = Script(url: URL(filePath: "/s/Resize.sh"), kind: .shell,
                            manifest: .init(title: "Resize Images", extensions: ["JPG", "png"], showOutput: false))
        let config = MenuConfig.makeDefault(scripts: [script])
        func hasScript(_ selection: [String]) -> Bool {
            config.visibleTree(for: .items, selection: selection.map { URL(filePath: $0) }).contains {
                if case let .submenu("Scripts", _, children) = $0 { return !children.isEmpty }
                return false
            }
        }
        #expect(hasScript(["/a.jpg", "/b.PNG"]))
        #expect(!hasScript(["/a.jpg", "/b.txt"]))
    }
}

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []
    func append(_ text: String) { lock.withLock { parts.append(text) } }
    var text: String { lock.withLock { parts.joined() } }
}

// MARK: Sizes

struct SizeScanTests {
    @Test func sumsAllocatedSizesAndCountsHardLinksOnce() throws {
        let f = try Fixture()
        let big = f.root.appending(path: "Tree/big.bin")
        try f.fm.createDirectory(at: big.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 1_000_000).write(to: big)
        try f.file("Tree/Sub/small.txt", "s")
        try f.fm.linkItem(at: big, to: f.root.appending(path: "Tree/Sub/hardlink.bin"))
        let root = try SizeScanner.scan(f.root.appending(path: "Tree"))
        #expect(root.name == "Tree" && root.isDirectory)
        #expect(root.children.first?.name == "big.bin")  // largest first
        let sub = try #require(root.children.first { $0.name == "Sub" })
        #expect(sub.itemCount == 2)
        #expect(root.itemCount == 4)  // big, Sub, small, hardlink
        // The hard link adds nothing: total is about one copy of big.bin.
        #expect(root.size >= 1_000_000 && root.size < 1_400_000)

        let small = try #require(sub.children.first { $0.name == "small.txt" })
        let before = root.size
        sub.remove(small)
        #expect(root.size == before - small.size && root.itemCount == 3)
    }

    @Test func cancels() throws {
        let f = try Fixture()
        try f.file("T/a.txt")
        #expect(throws: CancellationError.self) { try SizeScanner.scan(f.root.appending(path: "T"), isCancelled: { true }) }
    }

    /// Stop partway through a scan that's spread over several workers.
    @Test func cancelsWhileScanningInParallel() throws {
        let f = try Fixture()
        for folder in 0..<40 {
            for file in 0..<5 { try f.file("T/\(folder)/\(file)/x.txt") }
        }
        var checks = 0
        #expect(throws: CancellationError.self) {
            try SizeScanner.scan(f.root.appending(path: "T"), isCancelled: {
                checks += 1
                return checks > 20
            })
        }
    }

    /// Every scan of the same tree gives the hard-linked bytes to the same folder.
    @Test func hardLinkedBytesGoToTheSameFolderEveryScan() throws {
        let f = try Fixture()
        let original = f.root.appending(path: "T/A/original.bin")
        try f.fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 200_000).write(to: original)
        for folder in 0..<16 {
            try f.fm.createDirectory(at: f.root.appending(path: "T/F\(folder)/Inner"), withIntermediateDirectories: true)
            try f.fm.linkItem(at: original, to: f.root.appending(path: "T/F\(folder)/Inner/link.bin"))
        }
        func sizes() throws -> [String: Int64] {
            let root = try SizeScanner.scan(f.root.appending(path: "T"))
            var sizes: [String: Int64] = [:]
            var stack = [root]
            while let node = stack.popLast() {
                sizes[node.path] = node.size
                stack += node.children
            }
            return sizes
        }
        let first = try sizes()
        let linked = first.filter { $0.key.hasSuffix(".bin") }
        #expect(linked.count == 17)
        #expect(linked.values.filter { $0 > 0 }.count == 1)
        for _ in 0..<10 { #expect(try sizes() == first) }
    }

    @Test(arguments: [false, true], [false, true])
    func preservesSameNameReplacement(scannedDirectory: Bool, replacementDirectory: Bool) throws {
        let f = try Fixture()
        let original = scannedDirectory ? try f.folder("item") : try f.file("item", "original")
        if scannedDirectory { try f.file("item/contents", "original") }
        let tree = try SizeScanner.scan(f.root)
        let row = try #require(tree.children.first { $0.name == "item" })
        #expect(row.isDirectory == scannedDirectory)
        try f.fm.moveItem(at: original, to: f.root.appending(path: "original"))
        let replacement = replacementDirectory ? "item/contents" : "item"
        try f.file(replacement, "replacement")

        let result = SizeNode.moveToTrash([row], title: "Move item to the Trash")

        #expect(result.moved.isEmpty)
        #expect(result.entry.steps.isEmpty)
        #expect(result.failure?.contains("“item” changed") == true)
        #expect(result.failure?.contains("Scan again") == true)
        #expect(f.read(replacement) == "replacement")
        #expect(f.read(scannedDirectory ? "original/contents" : "original") == "original")
    }

    @Test func preservesReplacementSymlinkToTheSameTarget() throws {
        let f = try Fixture()
        let link = f.root.appending(path: "link", directoryHint: .notDirectory)
        let target = try f.folder("target")
        try f.file("target/contents", "target")
        try f.fm.createSymbolicLink(at: link, withDestinationURL: target)
        let tree = try SizeScanner.scan(f.root)
        let row = try #require(tree.children.first { $0.name == "link" })
        #expect(!row.isDirectory)
        let original = f.root.appending(path: "original-link")
        try f.fm.moveItem(at: link, to: original)
        try f.fm.createSymbolicLink(at: link, withDestinationURL: target)

        let result = SizeNode.moveToTrash([row], title: "Move link to the Trash")

        #expect(result.moved.isEmpty)
        #expect(result.entry.steps.isEmpty)
        #expect(result.failure?.contains("Scan again") == true)
        #expect(try f.fm.destinationOfSymbolicLink(atPath: link.path) == f.fm.destinationOfSymbolicLink(atPath: original.path))
        #expect(f.read("target/contents") == "target")
    }

    @Test func partialTrashJournalsExactlyTheRowsItMoved() throws {
        let f = try Fixture()
        let unchanged = try f.file("unchanged", "keep through Undo")
        let stale = try f.file("stale", "scanned original")
        try f.file("later", "unattempted")
        let tree = try SizeScanner.scan(f.root)
        let movedRow = try #require(tree.children.first { $0.name == "unchanged" })
        let staleRow = try #require(tree.children.first { $0.name == "stale" })
        let laterRow = try #require(tree.children.first { $0.name == "later" })
        try f.fm.moveItem(at: stale, to: f.root.appending(path: "original"))
        try f.file("stale", "replacement")
        // A missing row later in the selection is still unattempted.
        try f.fm.moveItem(at: laterRow.url, to: f.root.appending(path: "later-away"))
        let count = tree.itemCount
        let size = tree.size

        let result = SizeNode.moveToTrash([movedRow, staleRow, laterRow], title: "Move 3 items to the Trash")
        defer { _ = Undo.undo(result.entry) }

        #expect(result.moved.map(\.id) == [movedRow.id])
        #expect(result.failure?.contains("“stale” changed") == true)
        #expect(result.entry.steps.count == 1)
        guard case let .trashed(original, trashPath, requireVacant)? = result.entry.steps.first else {
            Issue.record("Expected a Trash undo step")
            return
        }
        #expect(original == PathFormat.posixPath(unchanged))
        #expect(requireVacant == true)
        #expect(!f.exists("unchanged"))
        #expect(try String(contentsOfFile: trashPath, encoding: .utf8) == "keep through Undo")
        #expect(f.read("stale") == "replacement")
        #expect(f.read("original") == "scanned original")
        #expect(f.read("later-away") == "unattempted")

        for row in result.moved { row.parent?.remove(row) }
        #expect(Set(tree.children.map(\.name)) == ["stale", "later"])
        #expect(tree.itemCount == count - 1)
        #expect(tree.size == size - movedRow.size)

        try f.file("unchanged", "new occupant")
        let blockedUndo = Undo.reverse(result.entry)
        #expect(blockedUndo.failures.count == 1)
        #expect(f.read("unchanged") == "new occupant")
        try f.fm.moveItem(at: unchanged, to: f.root.appending(path: "new-occupant"))
        #expect(Undo.reverse(result.entry).failures.isEmpty)
        #expect(f.read("unchanged") == "keep through Undo")
        #expect(f.read("stale") == "replacement")
    }

    @Test func trashesAndRestoresFolderAndSymlinkWithMissingTarget() throws {
        let f = try Fixture()
        try f.file("folder/contents", "folder contents")
        let target = try f.file("target", "link target")
        let link = f.root.appending(path: "link", directoryHint: .notDirectory)
        try f.fm.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let tree = try SizeScanner.scan(f.root)
        let folderRow = try #require(tree.children.first { $0.name == "folder" })
        let linkRow = try #require(tree.children.first { $0.name == "link" })
        try f.fm.moveItem(at: target, to: f.root.appending(path: "target-away"))

        let result = SizeNode.moveToTrash([folderRow, linkRow], title: "Move 2 items to the Trash")
        defer { _ = Undo.undo(result.entry) }

        #expect(result.failure == nil)
        #expect(result.moved.map(\.id) == [folderRow.id, linkRow.id])
        #expect(result.entry.steps.count == 2)
        #expect(!f.exists("folder"))
        #expect(!f.exists("link"))
        guard case let .trashed(_, linkTrashPath, _)? = result.entry.steps.last else {
            Issue.record("Expected a Trash undo step for the link")
            return
        }
        #expect(try f.fm.destinationOfSymbolicLink(atPath: linkTrashPath) == "target")
        #expect(f.read("target-away") == "link target")
        #expect(Undo.reverse(result.entry).failures.isEmpty)
        #expect(f.read("folder/contents") == "folder contents")
        #expect(try f.fm.destinationOfSymbolicLink(atPath: link.path) == "target")
        #expect(f.read("target-away") == "link target")
    }
}

// MARK: ACLs

struct ACLTests {
    var me: ACLPrincipal { get throws { try #require(ACL.user(named: NSUserName())) } }

    @Test func writeSecurityPreflightUsesTheLinkAndKernelAccess() throws {
        let f = try Fixture()
        let file = try f.file("item")
        let link = f.root.appending(path: "link")
        try f.fm.createSymbolicLink(at: link, withDestinationURL: file)
        let deny = ACLEntry(allow: false, principal: try me, permissions: [.writeSecurity])
        try ACL.write([deny], to: file)
        #expect(FileAttributes.securityAccess(on: file) == .ordinary)
        try ACL.write([], to: file)

        try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(file.path, 0) }
        #expect(FileAttributes.securityAccess(on: link) == .ordinary)
        #expect(FileAttributes.securityAccess(on: link, followSymbolicLink: true).blockingReason != nil)
    }

    @Test func writesReadsAndUndoes() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        #expect(try ACL.read(file).isEmpty)
        let everyone = try #require(ACL.group(named: "everyone"))
        let entries = [
            ACLEntry(allow: false, principal: everyone, permissions: [.delete]),
            ACLEntry(allow: true, principal: try me, permissions: ACLPermission.readOnly),
        ]
        let journal = try ACL.write(entries, to: file)
        let read = try ACL.read(file)
        #expect(read.map(\.allow) == [false, true])
        #expect(try read.map(\.principal) == [everyone, me])
        #expect(read[0].permissions == [.delete] && read[1].permissions == ACLPermission.readOnly)

        #expect(Undo.undo(journal).isEmpty)
        #expect(try ACL.read(file).isEmpty)
    }

    @Test func inheritanceFlagsRoundTripOnFolders() throws {
        let f = try Fixture()
        let folder = try f.folder("F")
        let entry = ACLEntry(allow: true, principal: try me, permissions: [.readData, .execute],
                             inheritance: [.fileInherit, .directoryInherit])
        try ACL.write([entry], to: folder)
        #expect(try ACL.read(folder).first?.inheritance == [.fileInherit, .directoryInherit])
        try ACL.write([], to: folder)
        #expect(try ACL.read(folder).isEmpty)
    }

    @Test func effectiveAccessFollowsDenyThenPOSIX() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        try f.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path(percentEncoded: false))
        let access = Dictionary(uniqueKeysWithValues: try ACL.effectiveAccess(for: me, on: file).map { ($0.permission, $0) })
        #expect(access[.readData]?.allowed == true && access[.writeData]?.allowed == true)
        #expect(access[.execute]?.allowed == false)
        #expect(access[.delete]?.allowed == true)

        try ACL.write([ACLEntry(allow: false, principal: me, permissions: [.writeData])], to: file)
        let denied = try ACL.effectiveAccess(for: me, on: file).first { $0.permission == .writeData }
        #expect(denied?.allowed == false)
        #expect(denied?.reason.contains("deny") == true)
        try ACL.write([], to: file)
    }

    @Test func listsPrincipalsWithoutSystemAccounts() throws {
        let principals = ACL.principals()
        #expect(try principals.contains(me))
        #expect(principals.contains { $0.isGroup && $0.name == "staff" })
        #expect(!principals.contains { $0.name.hasPrefix("_") })
    }
}

struct ScriptManifestTests {
    private func decode(_ json: String) throws -> ScriptManifest {
        try JSONDecoder().decode(ScriptManifest.self, from: Data(json.utf8))
    }

    @Test func menusReadByNameOrNumber() throws {
        #expect(try decode(#"{ "menus": ["container", "Sidebar"] }"#).menus == [.container, .sidebar])
        #expect(try decode(#"{ "menus": [0, 3] }"#).menus == [.items, .toolbar])
        #expect(throws: DecodingError.self) { try decode(#"{ "menus": ["desktop"] }"#) }
    }

    @Test func menusWrittenByName() throws {
        let data = try JSONEncoder().encode(ScriptManifest(menus: [.items, .toolbar]))
        #expect(String(decoding: data, as: UTF8.self).contains(#"["items","toolbar"]"#))
        #expect(try JSONDecoder().decode(ScriptManifest.self, from: data).menus == [.items, .toolbar])
    }

    @Test func zshRunsWithZshAndShebangScriptsRunDirectly() throws {
        let f = try Fixture()
        let envelope = CommandEnvelope(action: .copyPath(.posix), menuKind: .items, selection: ["/tmp/a"], folder: "/tmp")
        let zsh = try f.file("Scripts/join.zsh", "print ok")
        #expect(ScriptCatalog.command(for: Script(url: zsh, kind: .shell, manifest: .init()), envelope: envelope).executable == "/bin/zsh")
        let shebang = try f.file("Scripts/run.sh", "#!/bin/zsh\nprint ok\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shebang.path(percentEncoded: false))
        let command = ScriptCatalog.command(for: Script(url: shebang, kind: .shell, manifest: .init()), envelope: envelope)
        #expect(command.executable == PathFormat.posixPath(shebang) && command.arguments == ["/tmp/a"])
    }
}
