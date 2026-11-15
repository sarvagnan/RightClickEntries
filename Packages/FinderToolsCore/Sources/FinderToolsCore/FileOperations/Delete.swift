import Foundation

/// What "Delete Immediately" will remove, so the confirmation can show it.
public struct DeletePlan: Equatable, Sendable {
    public var items: [URL]
    /// Every file and folder that goes, counting the contents of folders.
    public var totalCount: Int
    public var totalBytes: Int64

    public var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        let things = items.count == 1 ? "1 item" : "\(items.count) items"
        if totalCount == items.count { return "\(things) (\(size))" }
        return "\(things) (\(totalCount) files and folders, \(size))"
    }
}

public enum Delete {
    /// Reads sizes only; deletes nothing. Symlinks count as themselves, not their targets.
    public static func plan(_ urls: [URL], fileManager: FileManager = .default) -> DeletePlan {
        var count = 0
        var bytes: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey, .isSymbolicLinkKey]
        for url in urls {
            let item = URL(filePath: PathFormat.posixPath(url))
            count += 1
            let values = try? item.resourceValues(forKeys: Set(keys))
            bytes += Int64(values?.totalFileAllocatedSize ?? 0)
            guard values?.isDirectory == true, values?.isSymbolicLink != true,
                  let enumerator = fileManager.enumerator(at: item, includingPropertiesForKeys: keys) else { continue }
            for case let child as URL in enumerator {
                count += 1
                bytes += Int64((try? child.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
        }
        return DeletePlan(items: urls, totalCount: count, totalBytes: bytes)
    }

    public struct Failure: Error, Sendable {
        public var url: URL
        public var message: String
    }

    /// Deletes each item; keeps going past failures and returns them.
    public static func apply(_ plan: DeletePlan, fileManager: FileManager = .default) -> [Failure] {
        plan.items.compactMap { url in
            do {
                try fileManager.removeItem(at: URL(filePath: PathFormat.posixPath(url)))
                return nil
            } catch {
                return Failure(url: url, message: (error as NSError).localizedDescription)
            }
        }
    }
}
