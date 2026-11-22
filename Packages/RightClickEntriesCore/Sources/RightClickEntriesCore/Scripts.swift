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
    public static var folder: URL { MenuConfigStore.directory.appending(path: "Scripts", directoryHint: .isDirectory) }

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

        Scripts get the selected paths as arguments, and these environment variables:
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
