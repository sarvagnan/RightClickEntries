import Darwin
import Foundation
import Synchronization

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
        chmod(mode, paths: [path])
    }

    /// Batched `chmod` across multiple absolute paths in one invocation.
    public static func chmod(_ mode: Int, paths: [String]) -> Command {
        var command: Command = []
        command.reserveCapacity(paths.count + 2)
        command.append("/bin/chmod")
        command.append(String(format: "%04o", mode & 0o7777))
        command.append(contentsOf: paths)
        return command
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
        guard argument.utf8.contains(0x27) else { return "'" + argument + "'" }
        return "'" + argument.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private static func pathStartIndex(in command: Command) -> Int? {
        guard let executable = command.first else { return nil }
        if executable == "/bin/chmod", command.count >= 6 {
            return 2
        }
        if executable == "/usr/sbin/chown", let separator = command.firstIndex(of: "--"),
           separator + 2 < command.count, command.count - (separator + 2) >= 4 {
            return separator + 2
        }
        return nil
    }

    private static func parentDirectoryUTF8(of bytes: [UInt8]) -> ArraySlice<UInt8> {
        guard let slash = bytes.lastIndex(of: 0x2F), slash > 0 else { return [] }
        return bytes[..<slash]
    }

    /// Computes the longest shared directory prefix byte-for-byte at `/` (`0x2F`) boundaries so
    /// canonically equivalent but byte-distinct Unicode spellings are never conflated.
    private static func commonDirectoryPrefixUTF8(of paths: ArraySlice<String>) -> [UInt8]? {
        guard let first = paths.first else { return nil }
        let firstBytes = Array(first.utf8)
        guard firstBytes.first == 0x2F else { return nil }
        var common = Array(parentDirectoryUTF8(of: firstBytes))
        if common.count < 12 { return nil }
        for path in paths.dropFirst() {
            let bytes = Array(path.utf8)
            guard bytes.first == 0x2F else { return nil }
            let limit = min(common.count, bytes.count)
            var matched = 0
            while matched < limit, common[matched] == bytes[matched] { matched += 1 }
            // Keep prefix only up to a `/` boundary strictly before the end of `bytes`.
            if matched == common.count, bytes.count > common.count, bytes[common.count] == 0x2F {
                continue
            }
            var cut = matched
            while cut > 0, common[cut - 1] != 0x2F { cut -= 1 }
            if cut > 0 { cut -= 1 } // drop trailing `/`
            if cut < 12 { return nil }
            common.removeSubrange(cut...)
        }
        return common.count >= 12 ? common : nil
    }

    /// The shell script for `commands`: stops at the first failure.
    public static func script(_ commands: [Command]) -> String {
        var lines: [String] = []
        lines.reserveCapacity(commands.count + 2)
        lines.append("set -e")
        var activeDirBytes: [UInt8]?
        for command in commands {
            if let pathStart = pathStartIndex(in: command),
               let commonDirBytes = commonDirectoryPrefixUTF8(of: command[pathStart...]) {
                if activeDirBytes != commonDirBytes {
                    let commonDir = String(decoding: commonDirBytes, as: UTF8.self)
                    lines.append("d=" + quote(commonDir))
                    activeDirBytes = commonDirBytes
                }
                var line = ""
                let estimated = (command.count - pathStart) * 24 + 64
                line.reserveCapacity(estimated)
                for index in 0..<pathStart {
                    if index > 0 { line.append(" ") }
                    line.append(quote(command[index]))
                }
                let prefixByteCount = commonDirBytes.count
                for index in pathStart..<command.count {
                    line.append(#" "$d""#)
                    let pathBytes = Array(command[index].utf8)
                    let suffix = String(decoding: pathBytes[prefixByteCount...], as: UTF8.self)
                    line.append(quote(suffix))
                }
                lines.append(line)
            } else {
                lines.append(command.map(quote).joined(separator: " "))
            }
        }
        return lines.joined(separator: "\n") + "\n"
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
    private struct OwnerGroup: Hashable, Sendable {
        let owner: String
        let group: String
    }

    private struct AdminTargetState: Sendable {
        let path: String
        let isTopLevel: Bool
        let isDirectory: Bool
        let permissions: Int
        let owner: String
        let group: String
    }

    private static func chunkPaths(_ paths: [String], maxPaths: Int = 1_000, maxBytes: Int = 128_000) -> [[String]] {
        guard !paths.isEmpty else { return [] }
        var chunks: [[String]] = []
        var current: [String] = []
        current.reserveCapacity(min(paths.count, maxPaths))
        var currentBytes = 0
        for path in paths {
            let pathBytes = path.utf8.count + 1
            if !current.isEmpty, current.count >= maxPaths || currentBytes + pathBytes > maxBytes {
                chunks.append(current)
                current = []
                current.reserveCapacity(min(paths.count, maxPaths))
                currentBytes = 0
            }
            current.append(path)
            currentBytes += pathBytes
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func readAdminState(path: String, isTopLevel: Bool, needsOwnerOrGroup: Bool) throws -> AdminTargetState {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let owner = needsOwnerOrGroup ? (POSIXIdentityCache.userName(for: st.st_uid) ?? String(st.st_uid)) : ""
        let group = needsOwnerOrGroup ? (POSIXIdentityCache.groupName(for: st.st_gid) ?? "?") : ""
        return AdminTargetState(path: path, isTopLevel: isTopLevel,
                                isDirectory: (st.st_mode & S_IFMT) == S_IFDIR,
                                permissions: Int(st.st_mode & 0o7777),
                                owner: owner, group: group)
    }

    /// Admin commands for a permissions (and optionally owner/group) change, plus the
    /// commands that undo it. Reads the current state; changes nothing.
    public static func adminPermissionCommands(_ change: PermissionChange?, owner: String?, group: String?,
                                               on urls: [URL], fileManager: FileManager = .default) throws
        -> (apply: [Admin.Command], undo: [Admin.Command]) {
        let recursive = change?.recursive ?? false
        let needsOwnerOrGroup = owner != nil || group != nil
        let states: [AdminTargetState]

        if fileManager === FileManager.default {
            let targets = try permissionTargetPaths(recursive: recursive, on: urls)
            if targets.count > 16 {
                let workers = ParallelWork.workerCount(for: targets.count)
                let slices = Mutex<[[AdminTargetState]]>(Array(repeating: [], count: workers))
                let failure = Mutex<(index: Int, error: any Error)?>(nil)

                ParallelWork.runChunks(count: targets.count) { worker, range in
                    var local: [AdminTargetState] = []
                    local.reserveCapacity(range.count)
                    for index in range {
                        let shouldStop = failure.withLock { existing in
                            if let existing, index >= existing.index { return true }
                            return false
                        }
                        if shouldStop { return }
                        let target = targets[index]
                        do {
                            local.append(try readAdminState(path: target.path, isTopLevel: target.isTopLevel,
                                                            needsOwnerOrGroup: needsOwnerOrGroup))
                        } catch {
                            failure.withLock { existing in
                                if existing == nil || index < existing!.index {
                                    existing = (index, error)
                                }
                            }
                            return
                        }
                    }
                    slices.withLock { $0[worker] = local }
                }
                if let firstError = failure.withLock({ $0 }) { throw firstError.error }
                var combined: [AdminTargetState] = []
                combined.reserveCapacity(targets.count)
                slices.withLock { all in
                    for slice in all { combined.append(contentsOf: slice) }
                }
                states = combined
            } else {
                states = try targets.map {
                    try readAdminState(path: $0.path, isTopLevel: $0.isTopLevel, needsOwnerOrGroup: needsOwnerOrGroup)
                }
            }
        } else {
            let targets = try permissionTargets(PermissionChange(mode: change?.mode ?? 0, recursive: recursive),
                                                on: urls, fileManager: fileManager)
            states = try targets.map { url, isTopLevel in
                let before = try read(url, fileManager: fileManager)
                return AdminTargetState(path: before.url.path(percentEncoded: false), isTopLevel: isTopLevel,
                                        isDirectory: before.isDirectory, permissions: before.permissions,
                                        owner: before.owner, group: before.group)
            }
        }

        var applyChownPaths: [String] = []
        var undoChownOrder: [OwnerGroup] = []
        var undoChownByPair: [OwnerGroup: [String]] = [:]

        var applyChmodOrder: [Int] = []
        var applyChmodByMode: [Int: [String]] = [:]
        var undoChmodOrder: [Int] = []
        var undoChmodByMode: [Int: [String]] = [:]

        for state in states {
            if needsOwnerOrGroup,
               owner.map({ $0 != state.owner }) == true || group.map({ $0 != state.group }) == true {
                applyChownPaths.append(state.path)
                let pair = OwnerGroup(owner: state.owner, group: state.group)
                if undoChownByPair[pair] == nil { undoChownOrder.append(pair) }
                undoChownByPair[pair, default: []].append(state.path)
            }
            if let change {
                let mode = change.mode(isDirectory: state.isDirectory, currentPermissions: state.permissions,
                                       isTopLevel: state.isTopLevel)
                if mode != state.permissions {
                    if applyChmodByMode[mode] == nil { applyChmodOrder.append(mode) }
                    applyChmodByMode[mode, default: []].append(state.path)
                    if undoChmodByMode[state.permissions] == nil { undoChmodOrder.append(state.permissions) }
                    undoChmodByMode[state.permissions, default: []].append(state.path)
                }
            }
        }

        var apply: [Admin.Command] = []
        var undo: [Admin.Command] = []

        for chunk in chunkPaths(applyChownPaths) {
            if let command = Admin.chown(owner: owner, group: group, recursive: false, paths: chunk) {
                apply.append(command)
            }
        }
        for mode in applyChmodOrder {
            for chunk in chunkPaths(applyChmodByMode[mode] ?? []) {
                apply.append(Admin.chmod(mode, paths: chunk))
            }
        }
        for pair in undoChownOrder {
            for chunk in chunkPaths(undoChownByPair[pair] ?? []) {
                if let command = Admin.chown(owner: pair.owner, group: pair.group, recursive: false, paths: chunk) {
                    undo.append(command)
                }
            }
        }
        for mode in undoChmodOrder {
            for chunk in chunkPaths(undoChmodByMode[mode] ?? []) {
                undo.append(Admin.chmod(mode, paths: chunk))
            }
        }
        return (apply, undo)
    }
}
