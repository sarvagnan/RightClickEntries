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

    /// Replaces an item's ACL: clear it, then add each entry at its position.
    public static func replaceACL(_ entries: [ACLEntry], path: String) -> [Command] {
        [["/bin/chmod", "-N", path]] + entries.enumerated().map { index, entry in
            ["/bin/chmod", "+a#", String(index), aclText(entry), path]
        }
    }

    /// An entry in `chmod +a` syntax, e.g. "group:staff deny delete,file_inherit".
    static func aclText(_ entry: ACLEntry) -> String {
        let principal = (entry.principal.isGroup ? "group:" : "user:") + entry.principal.name
        let permissions = ACLPermission.allCases.filter(entry.permissions.contains).map(\.chmodName)
        let flags = ACLInheritance.allCases.filter(entry.inheritance.contains).map(\.chmodName)
        return "\(principal) \(entry.allow ? "allow" : "deny") \((permissions + flags).joined(separator: ","))"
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

    public static let appStoreRefusal = "This needs an administrator, which the App Store edition of RightClickEntries can’t ask for. Change it in Finder’s Get Info window, or use the edition from GitHub."

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public var description: String
        public var cancelled: Bool
    }

    /// Asks for an administrator's password (or Touch ID) and runs the commands as root.
    /// `reason` appears in the prompt. Throws `Failure` with `cancelled` set if the prompt
    /// is dismissed.
    public static func run(_ commands: [Command], reason: String) throws {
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
            let cancelled = output.contains("(-128)")
            // "osascript: …: execution error: <message> (<number>)"
            let message = output.components(separatedBy: "execution error: ").last?
                .replacingOccurrences(of: #"\s*\(-?\d+\)\s*$"#, with: "", options: .regularExpression) ?? output
            throw Failure(description: cancelled ? "Cancelled." : message.trimmingCharacters(in: .whitespacesAndNewlines),
                          cancelled: cancelled)
        }
    }
}

extension ACLPermission {
    var chmodName: String {
        switch self {
        case .readData: "read"
        case .writeData: "write"
        case .execute: "execute"
        case .appendData: "append"
        case .delete: "delete"
        case .deleteChild: "delete_child"
        case .readAttributes: "readattr"
        case .writeAttributes: "writeattr"
        case .readExtAttributes: "readextattr"
        case .writeExtAttributes: "writeextattr"
        case .readSecurity: "readsecurity"
        case .writeSecurity: "writesecurity"
        case .changeOwner: "chown"
        }
    }
}

extension ACLInheritance {
    var chmodName: String {
        switch self {
        case .fileInherit: "file_inherit"
        case .directoryInherit: "directory_inherit"
        case .limitInherit: "limit_inherit"
        case .onlyInherit: "only_inherit"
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
        let targets = permissionTargets(PermissionChange(mode: change?.mode ?? 0, recursive: recursive), on: urls, fileManager: fileManager)
        for (url, isTopLevel) in targets {
            let before = try read(url, fileManager: fileManager)
            let path = before.url.path(percentEncoded: false)
            if owner != nil || group != nil, owner != before.owner || group != before.group {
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
