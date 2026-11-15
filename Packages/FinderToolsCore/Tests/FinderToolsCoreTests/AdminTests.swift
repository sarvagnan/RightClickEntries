import Foundation
import Testing
@testable import FinderToolsCore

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
        #expect(Admin.remove(["/a", "/b"]) == ["/bin/rm", "-rf", "--", "/a", "/b"])
    }

    @Test func aclReplacementSyntaxWorksWithChmod() throws {
        let f = try Fixture()
        let folder = try f.folder("F")
        let me = try #require(ACL.user(named: NSUserName()))
        let staff = try #require(ACL.group(named: "staff"))
        let entries = [
            ACLEntry(allow: false, principal: staff, permissions: [.delete, .deleteChild], inheritance: [.fileInherit]),
            ACLEntry(allow: true, principal: me, permissions: ACLPermission.readWrite, inheritance: [.directoryInherit]),
        ]
        #expect(Admin.aclText(entries[0]) == "group:staff deny delete,delete_child,file_inherit")
        #expect(try runUnprivileged(Admin.replaceACL(entries, path: folder.path(percentEncoded: false))) == 0)
        let read = try ACL.read(folder)
        #expect(read.map(\.principal) == [staff, me])
        #expect(read.map(\.allow) == [false, true])
        #expect(read[0].permissions == [.delete, .deleteChild] && read[0].inheritance == [.fileInherit])
        #expect(read[1].permissions == ACLPermission.readWrite && read[1].inheritance == [.directoryInherit])
        #expect(try runUnprivileged(Admin.replaceACL([], path: folder.path(percentEncoded: false))) == 0)
        #expect(try ACL.read(folder).isEmpty)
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

    @Test func journalKeepsAdminUndo() throws {
        let f = try Fixture()
        let journal = Journal(url: f.root.appending(path: "Journal.json"))
        try journal.append(JournalEntry(title: "Admin", steps: [], adminUndo: [Admin.chmod(0o644, path: "/a")]))
        #expect(journal.entries().first?.adminUndo == [Admin.chmod(0o644, path: "/a")])
    }
}
