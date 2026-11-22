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
        # Example RightClickEntries script. Selected paths arrive as arguments.
        # Also set: FT_SELECTION (one path per line), FT_TARGET_DIR, FT_MENU_KIND.
        wc -l "$@"

        """.utf8).write(to: example)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: example.path(percentEncoded: false))
        try Data(#"{ "showOutput": true, "requires": "filesOnly" }"#.utf8).write(to: folder.appending(path: "Count Lines.sh.json"))
        try Data("""
        RightClickEntries scripts

        Every script in this folder appears under Scripts in Finder’s right-click menu.

        Supported: executables, .sh/.bash/.zsh, .py, .applescript/.scpt, .jxa (JavaScript for
        Automation) and Automator .workflow files.

        Scripts get the selected paths as arguments. In the Developer ID download they also get
        these environment variables (the App Store edition can't pass them):
          FT_SELECTION   selected paths, one per line
          FT_TARGET_DIR  the folder you right-clicked in
          FT_MENU_KIND   items, container, sidebar or toolbar

        AppleScript and JavaScript get the paths as the run handler’s argument list.
        Automator workflows get them as input.

        Optional settings go in "<script file name>.json" next to the script, for example
        "Count Lines.sh.json":
          { "title": "Count Lines", "symbol": "number", "showOutput": true,
            "requires": "filesOnly", "extensions": ["txt", "md"],
            "menus": ["items", "toolbar"] }
        requires: none, selection, filesOnly or archives. menus: items, container, sidebar, toolbar.

        """.utf8).write(to: folder.appending(path: "README.txt"))
    }

    /// The command for running `script` on a selection.
    public static func command(for script: Script, envelope: CommandEnvelope) -> ArchiveCommand {
        let paths = envelope.items.map { PathFormat.posixPath($0) }
        let path = PathFormat.posixPath(script.url)
        let (executable, arguments): (String, [String]) = switch script.kind {
        case .executable: (path, paths)
        case .shell: ("/bin/bash", [path] + paths)
        case .python: ("/usr/bin/env", ["python3", path] + paths)
        case .appleScript: ("/usr/bin/osascript", [path] + paths)
        case .javaScript: ("/usr/bin/osascript", ["-l", "JavaScript", path] + paths)
        case .workflow: ("/usr/bin/automator", ["-i", paths.joined(separator: "\n"), path])
        }
        var environment = [
            "FT_SELECTION": paths.joined(separator: "\n"),
            "FT_MENU_KIND": String(describing: envelope.menuKind),
        ]
        if let folder = envelope.folder ?? envelope.workingFolder.map(PathFormat.posixPath) {
            environment["FT_TARGET_DIR"] = PathFormat.posixPath(URL(filePath: folder))
        }
        let directory = envelope.workingFolder ?? script.url.deletingLastPathComponent()
        return ArchiveCommand(executable: executable, arguments: arguments, directory: directory, environment: environment)
    }
}

/// Runs a command and streams its combined output.
public enum ScriptRunner {
    /// Returns the exit status. `output` gets chunks of stdout and stderr as they arrive.
    public static func run(_ command: ArchiveCommand, output: @escaping @Sendable (String) -> Void,
                           isCancelled: @Sendable () -> Bool = { false }) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: command.executable)
        process.arguments = command.arguments
        if let directory = command.directory { process.currentDirectoryURL = directory }
        process.environment = ProcessInfo.processInfo.environment.merging(command.environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { output(String(decoding: data, as: UTF8.self)) }
        }
        try process.run()
        while process.isRunning {
            if isCancelled() {
                process.terminate()
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = pipe.fileHandleForReading.readDataToEndOfFile()
        if !rest.isEmpty { output(String(decoding: rest, as: UTF8.self)) }
        if isCancelled() { throw CancellationError() }
        return process.terminationStatus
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
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { output(String(decoding: data, as: UTF8.self)) }
            }
            let failure: Error? = await withCheckedContinuation { continuation in
                task.execute(withArguments: paths) { continuation.resume(returning: $0) }
            }
            try? pipe.fileHandleForWriting.close()
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            if !rest.isEmpty { output(String(decoding: rest, as: UTF8.self)) }
            guard let failure else { return 0 }
            output(describe(failure, script: script))
            return 1

        case .appleScript, .javaScript:
            let task = try NSUserAppleScriptTask(url: script.url)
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
            let input = paths.map { URL(filePath: $0) } as NSArray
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

    static func fourCharCode(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
