import Darwin
import Foundation

/// Optional settings for a script, from a `<script name>.json` file beside it.
public struct ScriptManifest: Codable, Equatable, Sendable {
    public var title: String?
    public var symbol: String?
    /// Menus to appear in; default is every menu.
    public var menus: [MenuKind]?
    public var requires: Requirement?
    /// Show only when every selected item has one of these extensions (case-insensitive).
    public var extensions: [String]?
    /// Open a window with the script’s output; it always opens when the script fails.
    public var showOutput: Bool?

    public init(title: String? = nil, symbol: String? = nil, menus: [MenuKind]? = nil, requires: Requirement? = nil,
                extensions: [String]? = nil, showOutput: Bool? = nil) {
        self.title = title
        self.symbol = symbol
        self.menus = menus
        self.requires = requires
        self.extensions = extensions
        self.showOutput = showOutput
    }

    private enum CodingKeys: String, CodingKey { case title, symbol, menus, requires, extensions, showOutput }

    // Menus are written by name ("items", "container", "sidebar", "toolbar"), as the README
    // shows. Numbers, which earlier versions of the Scripts pane wrote, still read.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
        requires = try container.decodeIfPresent(Requirement.self, forKey: .requires)
        extensions = try container.decodeIfPresent([String].self, forKey: .extensions)
        showOutput = try container.decodeIfPresent(Bool.self, forKey: .showOutput)
        if let names = try? container.decodeIfPresent([String].self, forKey: .menus) {
            menus = try names.map { name in
                guard let kind = MenuKind.named(name) else {
                    throw DecodingError.dataCorruptedError(forKey: .menus, in: container,
                                                           debugDescription: "Unknown menu “\(name)”: use items, container, sidebar or toolbar.")
                }
                return kind
            }
        } else {
            menus = try container.decodeIfPresent([MenuKind].self, forKey: .menus)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(symbol, forKey: .symbol)
        try container.encodeIfPresent(menus?.map(\.name), forKey: .menus)
        try container.encodeIfPresent(requires, forKey: .requires)
        try container.encodeIfPresent(extensions, forKey: .extensions)
        try container.encodeIfPresent(showOutput, forKey: .showOutput)
    }
}

extension MenuKind {
    /// The name a script's manifest uses.
    public var name: String {
        switch self {
        case .items: "items"
        case .container: "container"
        case .sidebar: "sidebar"
        case .toolbar: "toolbar"
        }
    }

    public static func named(_ name: String) -> MenuKind? {
        allCases.first { $0.name == name.lowercased() }
    }
}

public struct Script: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case executable, shell, python, appleScript, javaScript, workflow
    }

    public var url: URL
    public var kind: Kind
    public var manifest: ScriptManifest

    public var title: String { manifest.title ?? url.deletingPathExtension().lastPathComponent }
    public var showsOutput: Bool { manifest.showOutput ?? false }
}

public enum ScriptCatalog {
    /// The App Store edition can run scripts only from its Application Scripts folder, which
    /// macOS runs outside the sandbox (`~/Library/Application Scripts/<bundle ID>`).
    public static var folder: URL {
        if Edition.isAppStore {
            return MenuConfigStore.realHomeDirectory
                .appending(path: "Library/Application Scripts/\(Edition.hostBundleID)", directoryHint: .isDirectory)
        }
        return MenuConfigStore.directory.appending(path: "Scripts", directoryHint: .isDirectory)
    }

    static func kind(of url: URL, fileManager: FileManager) -> Script.Kind? {
        switch url.pathExtension.lowercased() {
        case "sh", "bash", "zsh": return .shell
        case "py": return .python
        case "scpt", "applescript", "scptd": return .appleScript
        case "jxa": return .javaScript
        case "workflow": return .workflow
        case "json", "md", "txt", "rtf": return nil
        default:
            var isDirectory: ObjCBool = false
            let path = url.path(percentEncoded: false)
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: path) else { return nil }
            return .executable
        }
    }

    /// Every runnable script in the folder, sorted by title.
    public static func load(from folder: URL = folder, fileManager: FileManager = .default) -> [Script] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") }.compactMap { name -> Script? in
            let url = folder.appending(path: name)
            guard let kind = kind(of: url, fileManager: fileManager) else { return nil }
            let manifestURL = folder.appending(path: name + ".json")
            let manifest = (try? Data(contentsOf: manifestURL)).flatMap { try? JSONDecoder().decode(ScriptManifest.self, from: $0) }
            return Script(url: url, kind: kind, manifest: manifest ?? ScriptManifest())
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// A first-run example and a README explaining the conventions.
    public static func seedIfNeeded(at folder: URL = folder, fileManager: FileManager = .default) throws {
        guard !fileManager.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let example = folder.appending(path: "Count Lines.sh")
        try Data("""
        #!/bin/bash
        # Example RightClickEntries script. The selected paths arrive as arguments.
        wc -l "$@"

        """.utf8).write(to: example)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: example.path(percentEncoded: false))
        try Data(#"{ "showOutput": true, "requires": "filesOnly" }"#.utf8).write(to: folder.appending(path: "Count Lines.sh.json"))
        try Data("""
        RightClickEntries scripts

        Every script in this folder appears under Scripts in Finder’s right-click menu.

        Supported: executables, .sh/.bash/.zsh, .py, .applescript/.scpt, .jxa (JavaScript for
        Automation) and Automator .workflow files.

        Scripts get the selected paths as arguments, and nothing else. Right-click empty space
        in a window and the path is that window's folder; right-click a sidebar item and it's
        that item.

        AppleScript and JavaScript get the paths as the run handler’s argument list. The
        App Store edition runs JavaScript only when it's saved from Script Editor as a script
        (.scpt), not as text (.jxa).
        Automator workflows get them as input.

        Optional settings go in "<script file name>.json" next to the script, for example
        "Count Lines.sh.json":
          { "title": "Count Lines", "symbol": "number", "showOutput": true,
            "requires": "filesOnly", "extensions": ["txt", "md"],
            "menus": ["items", "toolbar"] }
        requires: none, selection, filesOnly, archives, exactlyTwoFiles or exactlyTwoFolders.
        menus: items, container, sidebar, toolbar (default: all of them).

        """.utf8).write(to: folder.appending(path: "README.txt"))
    }

    /// Whether the file is executable and starts with #!.
    static func hasShebang(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.isExecutableFile(atPath: path), let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 2)) == Data("#!".utf8)
    }

    /// The command for running `script` on a selection.
    public static func command(for script: Script, envelope: CommandEnvelope) -> ArchiveCommand {
        let paths = envelope.items.map { PathFormat.posixPath($0) }
        let path = PathFormat.posixPath(script.url)
        let (executable, arguments): (String, [String]) = switch script.kind {
        case .executable: (path, paths)
        // A script with a #! line and execute permission names its own interpreter, which is
        // how the App Store edition runs every shell and Python script.
        case .shell where hasShebang(script.url), .python where hasShebang(script.url): (path, paths)
        case .shell where script.url.pathExtension.lowercased() == "zsh": ("/bin/zsh", [path] + paths)
        case .shell: ("/bin/bash", [path] + paths)
        case .python: ("/usr/bin/env", ["python3", path] + paths)
        case .appleScript: ("/usr/bin/osascript", [path] + paths)
        case .javaScript: ("/usr/bin/osascript", ["-l", "JavaScript", path] + paths)
        case .workflow: ("/usr/bin/automator", ["-i", paths.joined(separator: "\n"), path])
        }
        // The paths are all a script gets, in either edition: the App Store edition can't pass
        // environment variables or a working folder, so neither does this one.
        return ArchiveCommand(executable: executable, arguments: arguments)
    }
}

/// Decodes a byte stream while retaining a partial UTF-8 scalar between reads.
struct ScriptUTF8Decoder {
    private var pending = Data()

    mutating func decode(_ data: Data, endOfStream: Bool = false) -> String {
        pending.append(data)
        var end = pending.endIndex
        if !endOfStream, let last = pending.indices.last {
            var lead = last
            while lead > pending.startIndex, last - lead < 3, pending[lead] & 0xC0 == 0x80 {
                lead -= 1
            }
            let length = switch pending[lead] {
            case 0xC2...0xDF: 2
            case 0xE0...0xEF: 3
            case 0xF0...0xF4: 4
            default: 0
            }
            if end - lead < length { end = lead }
        }
        let text = String(decoding: pending[..<end], as: UTF8.self)
        pending.removeSubrange(..<end)
        return text
    }
}

/// A single reader owns the pipe and delivers decoded output in read order.
final class ScriptPipeReader: @unchecked Sendable {
    // Darwin FIONREAD is _IOR('f', 127, int), a macro Swift cannot import.
    private static let bytesAvailableRequest: UInt = 0x4004_667f

    private let queue = DispatchQueue(label: "RightClickEntries.ScriptPipeReader")
    private let source: DispatchSourceRead
    private let handle: FileHandle
    private let output: @Sendable (String) -> Void
    private var decoder = ScriptUTF8Decoder()

    init(_ handle: FileHandle, output: @escaping @Sendable (String) -> Void) throws {
        self.handle = handle
        self.output = output
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if readBytes(limit: 16_384) == 0 { source.cancel() }
        }
        source.setCancelHandler { try? handle.close() }
        source.activate()
    }

    /// Joins the reader and drains the bytes already in the pipe at completion. A descendant
    /// may keep the write descriptor open or continue writing after its parent has exited.
    func finish() {
        queue.sync {
            if !source.isCancelled {
                var remaining: Int32 = 0
                if ioctl(handle.fileDescriptor, Self.bytesAvailableRequest, &remaining) == 0 {
                    while remaining > 0 {
                        let count = readBytes(limit: min(Int(remaining), 16_384))
                        guard count > 0 else { break }
                        remaining -= Int32(count)
                    }
                }
                source.cancel()
            }
            let tail = decoder.decode(Data(), endOfStream: true)
            if !tail.isEmpty { output(tail) }
        }
    }

    private func readBytes(limit: Int) -> Int {
        var data = Data(count: limit)
        let count = data.withUnsafeMutableBytes { bytes in
            var count: Int
            repeat {
                count = Darwin.read(handle.fileDescriptor, bytes.baseAddress, bytes.count)
            } while count < 0 && errno == EINTR
            return count
        }
        if count > 0 {
            data.count = count
            let text = decoder.decode(data)
            if !text.isEmpty { output(text) }
        }
        return count
    }
}

/// Runs a command and streams its combined output.
public enum ScriptRunner {
    /// Returns the exit status. `output` receives stdout and stderr in pipe order.
    public static func run(_ command: ArchiveCommand, output: @escaping @Sendable (String) -> Void,
                           isCancelled: @Sendable () -> Bool = { false }) throws -> Int32 {
        if isCancelled() { throw CancellationError() }
        let process = Process()
        process.executableURL = URL(filePath: command.executable)
        process.arguments = command.arguments
        if let directory = command.directory { process.currentDirectoryURL = directory }
        process.environment = ProcessInfo.processInfo.environment.merging(command.environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let reader = try ScriptPipeReader(pipe.fileHandleForReading, output: output)
        defer { reader.finish() }

        try process.run()
        try? pipe.fileHandleForWriting.close()
        var stopRequested: TimeInterval?
        while process.isRunning {
            if let stopRequested {
                if ProcessInfo.processInfo.systemUptime - stopRequested >= 1 {
                    kill(process.processIdentifier, SIGKILL)
                    break
                }
            } else if isCancelled() {
                process.terminate()
                stopRequested = ProcessInfo.processInfo.systemUptime
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        if stopRequested != nil { throw CancellationError() }
        return process.terminationStatus
    }

    public static func runAsync(_ command: ArchiveCommand, output: @escaping @Sendable (String) -> Void,
                                isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try run(command, output: output, isCancelled: isCancelled) })
            }
        }
    }
}

/// Runs scripts in the App Store edition, where a sandboxed app can't start them itself:
/// macOS runs scripts from the Application Scripts folder outside the sandbox through the
/// `NSUserScriptTask` classes. Scripts get the selected paths, but no environment variables
/// or working folder, and can't be stopped once started.
public enum UserScriptRunner {
    public static func run(_ script: Script, paths: [String], output: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        switch script.kind {
        case .executable, .shell, .python:
            let task = try NSUserUnixTask(url: script.url)
            let pipe = Pipe()
            task.standardOutput = pipe.fileHandleForWriting
            task.standardError = pipe.fileHandleForWriting
            let reader = try ScriptPipeReader(pipe.fileHandleForReading, output: output)
            let failure: Error? = await withCheckedContinuation { continuation in
                task.execute(withArguments: paths) { continuation.resume(returning: $0) }
            }
            try? pipe.fileHandleForWriting.close()
            reader.finish()
            guard let failure else { return 0 }
            output(describe(failure, script: script))
            return 1

        case .appleScript, .javaScript:
            let task: NSUserAppleScriptTask
            do {
                task = try NSUserAppleScriptTask(url: script.url)
            } catch where script.kind == .javaScript {
                // macOS runs only compiled scripts this way; JavaScript saved as text won't open.
                throw ScriptError(description: javaScriptAsText)
            }
            // The run handler gets the paths as its argument list, as with osascript.
            let event = NSAppleEventDescriptor(eventClass: fourCharCode("aevt"), eventID: fourCharCode("oapp"),
                                               targetDescriptor: nil, returnID: -1, // kAutoGenerateReturnID
                                               transactionID: 0) // kAnyTransactionID
            let list = NSAppleEventDescriptor.list()
            for (index, path) in paths.enumerated() { list.insert(NSAppleEventDescriptor(string: path), at: index + 1) }
            event.setParam(list, forKeyword: fourCharCode("----"))
            let (result, failure): (String?, Error?) = await withCheckedContinuation { continuation in
                task.execute(withAppleEvent: event) { descriptor, error in
                    continuation.resume(returning: (descriptor?.stringValue, error))
                }
            }
            if let result, !result.isEmpty { output(result + "\n") }
            guard let failure else { return 0 }
            output(describe(failure, script: script))
            return 1

        case .workflow:
            let task = try NSUserAutomatorTask(url: script.url)
            // Paths, as the Developer ID download passes them: URLs would reach a Run Shell
            // Script action as file:// strings.
            let input = paths as NSArray
            let (result, failure): (String?, Error?) = await withCheckedContinuation { continuation in
                task.execute(withInput: input) { value, error in
                    continuation.resume(returning: (value.map { String(describing: $0) }, error))
                }
            }
            if let result, !result.isEmpty { output(result + "\n") }
            guard let failure else { return 0 }
            output(describe(failure, script: script))
            return 1
        }
    }

    /// The error, plus what usually causes it for a shell or Python script: macOS runs the file
    /// itself, so it needs a #! line and execute permission.
    static func describe(_ error: Error, script: Script) -> String {
        var text = error.localizedDescription
        if [.shell, .python].contains(script.kind),
           !FileManager.default.isExecutableFile(atPath: script.url.path(percentEncoded: false)) {
            text += "\nThe App Store edition runs the script file directly, so it needs a #! line (like #!/bin/bash) and execute permission. In Terminal: chmod +x \(PathFormat.shellEscaped(script.url.path(percentEncoded: false)))"
        }
        return text + "\n"
    }

    struct ScriptError: LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    static let javaScriptAsText = "The App Store edition can’t run JavaScript saved as text. Open it in Script Editor and save it as a script (.scpt), or make it an executable file that starts with #!/usr/bin/osascript -l JavaScript."

    static func fourCharCode(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
