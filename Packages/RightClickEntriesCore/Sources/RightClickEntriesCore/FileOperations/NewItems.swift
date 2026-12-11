import Darwin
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
        if items.count > 16, fileManager === FileManager.default {
            return try createBatchPOSIX(for: items)
        }
        return try items.map { item in
            let path = PathFormat.posixPath(item)
            let folder = URL(filePath: (path as NSString).deletingLastPathComponent, directoryHint: .isDirectory)
            let target = (path as NSString).lastPathComponent
            let name = UniqueName.make("\(target) symlink", in: folder, keepExtension: false, fileManager: fileManager)
            let link = folder.appending(path: name, directoryHint: .notDirectory)
            try fileManager.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: target)
            return link
        }
    }

    private struct FolderIndex {
        var names: Set<String>
        let caseSensitive: Bool

        func contains(_ candidate: String) -> Bool {
            names.contains(caseSensitive ? candidate : candidate.lowercased())
        }

        mutating func insert(_ candidate: String) {
            names.insert(caseSensitive ? candidate : candidate.lowercased())
        }
    }

    private static func createBatchPOSIX(for items: [URL]) throws -> [URL] {
        var folderCache: [String: FolderIndex] = [:]
        var results: [URL] = []
        results.reserveCapacity(items.count)

        for item in items {
            let path = PathFormat.posixPath(item)
            let (folderPath, target) = splitParentAndName(path)
            if folderCache[folderPath] == nil, let loaded = readDirectoryNames(at: folderPath) {
                folderCache[folderPath] = loaded
            }
            guard var index = folderCache.removeValue(forKey: folderPath) else {
                let folder = URL(filePath: folderPath, directoryHint: .isDirectory)
                let name = UniqueName.make("\(target) symlink", in: folder, keepExtension: false, fileManager: .default)
                let link = folder.appending(path: name, directoryHint: .notDirectory)
                try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: target)
                results.append(link)
                continue
            }

            let prefix = folderPath == "/" ? "/" : folderPath + "/"
            let base = "\(target) symlink"
            while true {
                let candidate = UniqueName.make(base, keepExtension: false) { index.contains($0) }
                let linkPath = prefix + candidate
                if Darwin.symlink(target, linkPath) == 0 {
                    index.insert(candidate)
                    folderCache[folderPath] = index
                    results.append(URL(filePath: linkPath, directoryHint: .notDirectory))
                    break
                }
                let code = errno
                if code == EEXIST {
                    index.insert(candidate)
                    continue
                }
                folderCache[folderPath] = index
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: linkPath])
            }
        }
        return results
    }

    private static func splitParentAndName(_ path: String) -> (String, String) {
        let utf8 = path.utf8
        guard let slash = utf8.lastIndex(of: 0x2F) else { return (".", path) }
        let afterSlash = utf8.index(after: slash)
        let name = String(decoding: utf8[afterSlash...], as: UTF8.self)
        let parent = slash == utf8.startIndex ? "/" : String(decoding: utf8[..<slash], as: UTF8.self)
        return (parent, name)
    }

    private static func readDirectoryNames(at folderPath: String) -> FolderIndex? {
        guard let dir = opendir(folderPath) else { return nil }
        defer { closedir(dir) }
        let caseSensitive = pathconf(folderPath, _PC_CASE_SENSITIVE) == 1
        var names: Set<String> = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { ptr in
                    String(cString: ptr)
                }
            }
            if name == "." || name == ".." { continue }
            names.insert(caseSensitive ? name : name.lowercased())
        }
        return FolderIndex(names: names, caseSensitive: caseSensitive)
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
