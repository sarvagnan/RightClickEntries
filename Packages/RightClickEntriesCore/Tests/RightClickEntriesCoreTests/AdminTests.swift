import Foundation
import Testing
@testable import RightClickEntriesCore

/// The admin scripts are checked by running them with /bin/sh on the test's own files,
/// which needs no password and exercises the same quoting and syntax.
struct AdminTests {
    func runUnprivileged(_ commands: [Admin.Command]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", Admin.script(commands)]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test func quotingSurvivesAwkwardNames() throws {
        let f = try Fixture()
        let nasty = try f.file(#"it's "quoted" $HOME `x` \ ; rm -rf ~.txt"#)
        let path = nasty.path(percentEncoded: false)
        #expect(try runUnprivileged([Admin.chmod(0o600, path: path)]) == 0)
        #expect(try FileAttributes.read(nasty).permissions == 0o600)
        #expect(Admin.quote("a'b") == #"'a'\''b'"#)
    }

    @Test func scriptStopsAtTheFirstFailure() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        let status = try runUnprivileged([["/bin/chmod", "0600", "/nonexistent/x"], Admin.chmod(0o640, path: file.path(percentEncoded: false))])
        #expect(status != 0)
        #expect(try FileAttributes.read(file).permissions != 0o640)
    }

    @Test func builders() {
        #expect(Admin.chown(owner: "root", group: "wheel", recursive: true, paths: ["/a"]) == ["/usr/sbin/chown", "-R", "--", "root:wheel", "/a"])
        #expect(Admin.chown(owner: nil, group: "staff", recursive: false, paths: ["/a"]) == ["/usr/sbin/chown", "--", ":staff", "/a"])
        #expect(Admin.chown(owner: nil, group: nil, recursive: false, paths: ["/a"]) == nil)
        #expect(Admin.chmod(0o4755, path: "/a") == ["/bin/chmod", "4755", "/a"])
    }

    func executeACLCommand(_ commands: [Admin.Command], _: String) throws {
        let command = try #require(commands.first)
        #expect(commands.count == 1)
        try Admin.performACLCommand(Array(command.dropFirst()))
    }

    @Test func administratorACLRestoresTheActualPreApplyACL() throws {
        let f = try Fixture()
        let folder = try f.folder("F's folder")
        let me = try #require(ACL.user(named: NSUserName()))
        let staff = try #require(ACL.group(named: "staff"))
        try ACL.write([ACLEntry(allow: true, principal: staff, permissions: [.readData], inheritance: [.fileInherit])], to: folder)
        let file = try f.file("F's folder/child")
        let (window, original) = try ACL.inspect(file)
        #expect(window.map(\.inherited) == [true])
        let external = ACLEntry(allow: false, principal: staff, permissions: [.execute])
        try ACL.write([external] + window, to: file)
        let (current, before) = try ACL.inspect(file)
        let mode = try FileAttributes.read(file).permissions
        let edit = ACLEntry(allow: true, principal: me, permissions: [.writeAttributes])

        #expect(throws: ACLError.self) { try ACL.write([edit] + window, to: file, expecting: original) }
        #expect(throws: ACLError.self) {
            try Admin.applyACL([edit] + window, to: file, expecting: original) { _, _ in
                Issue.record("A conflict before authorization must not call the executor")
            }
        }
        #expect(try ACL.inspect(file).snapshot == before)

        let entry = try Admin.applyACL([edit] + current, to: file, expecting: before, run: executeACLCommand)
        let (applied, after) = try ACL.inspect(file)
        #expect(applied.map(\.inherited) == [false, false, true])
        #expect(applied.map(\.permissions) == [[.writeAttributes], [.execute], [.readData]])
        #expect(try FileAttributes.read(file).permissions == mode)
        try executeACLCommand(try #require(entry.adminUndo), "")
        #expect(try ACL.inspect(file).snapshot == before)
        try executeACLCommand(try #require(entry.adminReversal?.adminUndo), "")
        #expect(try ACL.inspect(file).snapshot == after)
        try ACL.write([external], to: file)
        #expect(throws: ACLError.self) { try executeACLCommand(try #require(entry.adminUndo), "") }
        #expect(try ACL.read(file).map(\.permissions) == [[.execute]])
    }

    @Test func administratorACLChecksForChangesDuringAuthorization() throws {
        let f = try Fixture()
        let file = try f.file("item")
        let me = try #require(ACL.user(named: NSUserName()))
        let before = try ACL.inspect(file).snapshot
        let edit = ACLEntry(allow: true, principal: me, permissions: [.readData])
        #expect(throws: ACLError.self) {
            try Admin.applyACL([edit], to: file, expecting: before) { commands, reason in
                try ACL.write([edit], to: file)  // An external writer can even make the same edit.
                try executeACLCommand(commands, reason)
            }
        }
        #expect(try ACL.read(file).map(\.permissions) == [[.readData]])
    }

    @Test func administratorACLValidatesTheEntireReplacementBeforeWriting() throws {
        let f = try Fixture()
        let file = try f.file("item")
        let me = try #require(ACL.user(named: NSUserName()))
        let original = ACLEntry(allow: true, principal: me, permissions: [.readData], inherited: true)
        try ACL.write([original], to: file)
        let before = try ACL.inspect(file).snapshot
        let first = ACLEntry(allow: true, principal: me, permissions: [.writeData])

        #expect(throws: ACLError.self) {
            try Admin.applyACL([first, original], to: file, expecting: before) { commands, reason in
                var command = try #require(commands.first)
                command[command.count - 1] += "invalid second entry\n"
                try executeACLCommand([command], reason)
            }
        }
        #expect(try ACL.inspect(file).snapshot == before)
    }

    @Test func administratorACLDistinguishesCancellationFromUnconfirmedCompletion() throws {
        let f = try Fixture()
        let file = try f.file("item")
        let me = try #require(ACL.user(named: NSUserName()))
        let original = ACLEntry(allow: true, principal: me, permissions: [.readData], inherited: true)
        try ACL.write([original], to: file)
        let before = try ACL.inspect(file).snapshot
        let cancelled = Admin.Failure(description: "Cancelled.", cancelled: true)
        #expect(throws: Admin.Failure.self) {
            try Admin.applyACL([], to: file, expecting: before) { _, _ in throw cancelled }
        }
        #expect(try ACL.inspect(file).snapshot == before)

        do {
            _ = try Admin.applyACL([], to: file, expecting: before) { commands, reason in
                try executeACLCommand(commands, reason)
                throw Admin.Failure(description: "Executor response lost.", cancelled: false)
            }
            Issue.record("Expected an unconfirmed result with a recovery entry")
        } catch let recovery as Admin.ACLRecovery {
            #expect(try ACL.read(file).isEmpty)
            #expect(recovery.entry.adminReversal == nil)
            try executeACLCommand(try #require(recovery.entry.adminUndo), "")
            #expect(try ACL.inspect(file).snapshot == before)
        }
    }

    @Test func permissionCommandsComeWithTheirUndo() throws {
        let f = try Fixture()
        let file = try f.file("a.txt")
        try f.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path(percentEncoded: false))
        let (apply, undo) = try FileAttributes.adminPermissionCommands(.init(mode: 0o600), owner: nil, group: nil, on: [file])
        #expect(apply == [Admin.chmod(0o600, path: file.path(percentEncoded: false))])
        #expect(try runUnprivileged(apply) == 0)
        #expect(try FileAttributes.read(file).permissions == 0o600)
        #expect(try runUnprivileged(undo) == 0)
        #expect(try FileAttributes.read(file).permissions == 0o644)

        let me = try FileAttributes.read(file)
        let (same, _) = try FileAttributes.adminPermissionCommands(nil, owner: me.owner, group: me.group, on: [file])
        #expect(same.isEmpty)  // nothing changes, nothing to run
    }

    @Test func scriptPrefixFactoringUsesExactUTF8Bytes() {
        let nfcDir = "/tmp/shared-dir-caf\u{00E9}"
        let nfdDir = "/tmp/shared-dir-cafe\u{0301}"
        #expect(nfcDir == nfdDir) // Swift canonical String equality equates them
        #expect(Array(nfcDir.utf8) != Array(nfdDir.utf8))

        let cmd1 = Admin.chmod(0o644, paths: (1...4).map { "\(nfcDir)/file\($0).txt" })
        let cmd2 = Admin.chmod(0o644, paths: (1...4).map { "\(nfdDir)/file\($0).txt" })
        let script = Admin.script([cmd1, cmd2])
        // Both distinct byte spellings must be assigned separately to `d=`, never conflated.
        let dLines = script.split(separator: "\n").filter { $0.hasPrefix("d=") }.map(String.init)
        #expect(dLines.count == 2)
        #expect(Array(dLines[0].utf8) != Array(dLines[1].utf8))

        // Mixing NFC and NFD in a single command must NOT substitute NFC bytes into NFD paths.
        let mixed = Admin.chmod(0o644, paths: ["\(nfcDir)/a.txt", "\(nfcDir)/b.txt", "\(nfdDir)/c.txt", "\(nfdDir)/d.txt"])
        let mixedScript = Admin.script([mixed])
        #expect(Array(mixedScript.utf8).containsSlice(Array(nfcDir.utf8)))
        #expect(Array(mixedScript.utf8).containsSlice(Array(nfdDir.utf8)))
    }
}

extension Array where Element == UInt8 {
    fileprivate func containsSlice(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        for start in 0...(count - needle.count) where self[start..<(start + needle.count)].elementsEqual(needle) {
            return true
        }
        return false
    }
}
