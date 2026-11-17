import Foundation

public enum NewFile {
    /// Copies `template` into `folder` under a free name and returns the new file.
    @discardableResult
    public static func create(from template: URL, in folder: URL, fileManager: FileManager = .default) throws -> URL {
        let name = UniqueName.make(template.lastPathComponent, in: folder, fileManager: fileManager)
        let destination = folder.appending(path: name, directoryHint: .notDirectory)
        try fileManager.copyItem(at: template, to: destination)
        return destination
    }
}

public enum Symlink {
    /// Makes "<name> symlink" next to each item, pointing at it by relative name, so the
    /// link survives the folder being moved or renamed.
    @discardableResult
    public static func create(for items: [URL], fileManager: FileManager = .default) throws -> [URL] {
        try items.map { item in
            let path = PathFormat.posixPath(item)
            let folder = URL(filePath: (path as NSString).deletingLastPathComponent, directoryHint: .isDirectory)
            let target = (path as NSString).lastPathComponent
            let name = UniqueName.make("\(target) symlink", in: folder, keepExtension: false, fileManager: fileManager)
            let link = folder.appending(path: name, directoryHint: .notDirectory)
            try fileManager.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: target)
            return link
        }
    }
}

public enum Templates {
    /// The templates a fresh install starts with: (file name, contents, executable).
    public static let defaults: [(name: String, contents: String, executable: Bool)] = [
        ("Text File.txt", "", false),
        ("Markdown File.md", "# \n", false),
        ("Shell Script.sh", "#!/bin/bash\nset -euo pipefail\n\n", true),
        ("Python Script.py", "#!/usr/bin/env python3\n\n", true),
    ]

    /// Creates the templates folder with the defaults if it doesn’t exist yet.
    public static func seedIfNeeded(at folder: URL, fileManager: FileManager = .default) throws {
        guard !fileManager.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        for template in defaults {
            let url = folder.appending(path: template.name)
            try Data(template.contents.utf8).write(to: url)
            if template.executable {
                try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
            }
        }
    }

    /// Visible files in the templates folder, sorted the way Finder sorts names.
    public static func list(in folder: URL, fileManager: FileManager = .default) -> [String] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
