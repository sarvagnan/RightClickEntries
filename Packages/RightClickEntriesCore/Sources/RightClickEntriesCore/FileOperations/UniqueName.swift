import Darwin
import Foundation

public enum UniqueName {
    /// `name` if it’s free, otherwise the first free "base 2.ext", "base 3.ext", …
    /// With `keepExtension: false` the number goes at the very end ("a.txt symlink 2").
    public static func make(_ name: String, keepExtension: Bool = true, exists: (String) -> Bool) -> String {
        if !exists(name) { return name }
        let ext = keepExtension ? (name as NSString).pathExtension : ""
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            if !exists(candidate) { return candidate }
            number += 1
        }
    }

    /// A free name for a new item in `folder`.
    public static func make(_ name: String, in folder: URL, keepExtension: Bool = true,
                            fileManager: FileManager = .default) -> String {
        if fileManager === FileManager.default {
            let folderPath = folder.path(percentEncoded: false)
            let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
            return make(name, keepExtension: keepExtension) { candidate in
                var info = stat()
                return lstat(prefix + candidate, &info) == 0
            }
        }
        return make(name, keepExtension: keepExtension) { candidate in
            // fileExists follows symlinks; a dangling link still occupies the name.
            let path = folder.appending(path: candidate).path(percentEncoded: false)
            return fileManager.fileExists(atPath: path)
                || (try? fileManager.attributesOfItem(atPath: path)) != nil
        }
    }
}
