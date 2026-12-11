import Foundation

/// Operations that need root: run one at a time behind macOS's administrator prompt.
///
/// Commands are argument arrays, so nothing is ever parsed from user text. They're written,
/// single-quoted, to a private temporary script that one `do shell script … with
/// administrator privileges` runs. No root process stays behind.
public enum Admin {
    public typealias Command = [String]

    // MARK: Builders

    public static func chown(owner: String?, group: String?, recursive: Bool, paths: [String]) -> Command? {
        guard owner != nil || group != nil, !paths.isEmpty else { return nil }
        let spec = (owner ?? "") + (group.map { ":\($0)" } ?? "")
        return ["/usr/sbin/chown"] + (recursive ? ["-R"] : []) + ["--", spec] + paths
    }

    /// No "--": BSD chmod would take it, after the mode, as a file name. Paths are absolute,
    /// so they can't be mistaken for options.
    public static func chmod(_ mode: Int, path: String) -> Command {
        ["/bin/chmod", String(format: "%04o", mode & 0o7777), path]
    }

    // MARK: ACL

    private static let aclCommand = "--rightclickentries-replace-acl"

    public struct ACLRecovery: Error, Sendable {
        public let entry: JournalEntry
        public let underlying: any Error
    }

    /// Authorizes a single native ACL replacement. Undo and Redo check their starting ACL too.
    public static func applyACL(_ entries: [ACLEntry], to url: URL, expecting expected: ACL.Snapshot) async throws -> JournalEntry {
        try await SubprocessWork.run {
            try applyACL(entries, to: url, expecting: expected, run: runAuthorized)
        }
    }

    static func applyACL(_ entries: [ACLEntry], to url: URL, expecting expected: ACL.Snapshot,
                         run: ([Command], String) throws -> Void) throws -> JournalEntry {
        let replacement = try ACL.replacementText(entries)
        let before = try ACL.snapshot(url)
        guard before == expected else { throw ACLError.conflict }
        let title = "Change ACL of \(url.lastPathComponent)"
        guard before.text != replacement else { return JournalEntry(title: title, steps: []) }
        guard let executable = Bundle.main.executableURL else { throw ACLError("Couldn’t find the ACL helper.") }
        let path = PathFormat.posixPath(url)
        let after = ACL.Snapshot(device: before.device, inode: before.inode, text: replacement)
        let prefix = [PathFormat.posixPath(executable), aclCommand, path, String(before.device), String(before.inode)]
        let apply = [prefix + [before.text ?? "", after.text ?? ""]]
        let undo = [prefix + [after.text ?? "", before.text ?? ""]]
        let recovery = JournalEntry(title: title, steps: [], adminUndo: undo)
        do {
            try run(apply, "RightClickEntries needs to change the access control list of \(url.lastPathComponent).")
        } catch {
            let failure = error as? Failure
            // The prompt was dismissed, or the helper explicitly rejected the stale ACL.
            if failure?.cancelled == true || failure?.description == ACLError.conflict.description
                || (error as? ACLError)?.description == ACLError.conflict.description {
                throw error
            }
            // The helper can finish its one write before its caller receives the result.
            // A guarded recovery is safe even if the resulting ACL can no longer be read here.
            if let current = try? ACL.snapshot(url), current != after { throw error }
            throw ACLRecovery(entry: recovery, underlying: error)
        }
        var journal = recovery
        journal.adminRedo = apply
        return journal
    }

    /// Handles the app's headless ACL invocation before SwiftUI starts.
    public static func handleACLCommand(_ arguments: [String]) -> Int32? {
        guard arguments.first == aclCommand else { return nil }
        do {
            try performACLCommand(arguments)
            return 0
        } catch {
            let message = (error as? ACLError)?.description ?? error.localizedDescription
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return 1
        }
    }

    static func performACLCommand(_ arguments: [String]) throws {
        guard arguments.count == 6, arguments[0] == aclCommand, arguments[1].hasPrefix("/"),
              let device = dev_t(arguments[2]), let inode = ino_t(arguments[3]) else {
            throw ACLError("Invalid ACL helper arguments.")
        }
        let expected = ACL.Snapshot(device: device, inode: inode, text: arguments[4].isEmpty ? nil : arguments[4])
        try ACL.replace(on: URL(filePath: arguments[1]), expecting: expected,
                        with: arguments[5].isEmpty ? nil : arguments[5])
    }

    // MARK: Script

    /// `'…'` with embedded single quotes closed, escaped and reopened.
    static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The shell script for `commands`: stops at the first failure.
    public static func script(_ commands: [Command]) -> String {
        "set -e\n" + commands.map { $0.map(quote).joined(separator: " ") }.joined(separator: "\n") + "\n"
    }

    public static let appStoreRefusal = "This change needs administrator access, which the App Store edition can’t request."

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public var description: String
        public var cancelled: Bool
    }

    /// Asks for an administrator's password (or Touch ID) and runs the commands as root.
    /// `reason` appears in the prompt. Throws `Failure` with `cancelled` set if the prompt
    /// is dismissed. After launch, waits for the authorization result even if the task is cancelled.
    public static func run(_ commands: [Command], reason: String) async throws {
        try await SubprocessWork.run { try runAuthorized(commands, reason: reason) }
    }

    private static func runAuthorized(_ commands: [Command], reason: String) throws {
        guard !commands.isEmpty else { return }
        // App Store apps may not ask for root (App Review Guideline 2.4.5(v)).
        if Edition.isAppStore { throw Failure(description: appStoreRefusal, cancelled: false) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "ft-admin-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let scriptURL = folder.appending(path: "run.sh")
        try Data(script(commands).utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scriptURL.path(percentEncoded: false))

        func appleScriptString(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let source = "do shell script \(appleScriptString("/bin/sh " + quote(scriptURL.path(percentEncoded: false)))) "
            + "with prompt \(appleScriptString(reason)) with administrator privileges"
        // osascript, not NSAppleScript, so this can run off the main thread like other jobs.
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let cancelled = output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("(-128)")
            // "osascript: …: execution error: <message> (<number>)"
            let message = output.components(separatedBy: "execution error: ").last?
                .replacingOccurrences(of: #"\s*\(-?\d+\)\s*$"#, with: "", options: .regularExpression) ?? output
            throw Failure(description: cancelled ? "Cancelled." : message.trimmingCharacters(in: .whitespacesAndNewlines),
                          cancelled: cancelled)
        }
    }
}

extension FileAttributes {
    /// Admin commands for a permissions (and optionally owner/group) change, plus the
    /// commands that undo it. Reads the current state; changes nothing.
    public static func adminPermissionCommands(_ change: PermissionChange?, owner: String?, group: String?,
                                               on urls: [URL], fileManager: FileManager = .default) throws
        -> (apply: [Admin.Command], undo: [Admin.Command]) {
        var apply: [Admin.Command] = []
        var undo: [Admin.Command] = []
        let recursive = change?.recursive ?? false
        let targets = try permissionTargets(PermissionChange(mode: change?.mode ?? 0, recursive: recursive), on: urls, fileManager: fileManager)
        for (url, isTopLevel) in targets {
            // What /bin/chmod and chown change: a link's target.
            let before = try readPermissions(url, fileManager: fileManager)
            let path = before.url.path(percentEncoded: false)
            if owner.map({ $0 != before.owner }) == true || group.map({ $0 != before.group }) == true {
                if let command = Admin.chown(owner: owner, group: group, recursive: false, paths: [path]) { apply.append(command) }
                if let command = Admin.chown(owner: before.owner, group: before.group, recursive: false, paths: [path]) { undo.append(command) }
            }
            if let change {
                let mode = change.mode(for: before, isTopLevel: isTopLevel)
                if mode != before.permissions {
                    apply.append(Admin.chmod(mode, path: path))
                    undo.append(Admin.chmod(before.permissions, path: path))
                }
            }
        }
        return (apply, undo.reversed())
    }
}
