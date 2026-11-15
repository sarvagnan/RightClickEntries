import Foundation

/// A folder tree with sizes, for the size browser.
public final class SizeNode: Identifiable, @unchecked Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    /// Allocated bytes on disk, including everything inside.
    public internal(set) var size: Int64
    /// Files and folders inside (not counting itself).
    public internal(set) var itemCount: Int
    /// Largest first.
    public internal(set) var children: [SizeNode]
    public weak var parent: SizeNode?

    public var id: String { path }
    public var url: URL { URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory) }

    init(name: String, path: String, isDirectory: Bool, size: Int64 = 0) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        itemCount = 0
        children = []
    }

    /// Removes a child (after it was moved to the Trash) and updates the totals above it.
    public func remove(_ child: SizeNode) {
        guard let index = children.firstIndex(where: { $0 === child }) else { return }
        children.remove(at: index)
        var node: SizeNode? = self
        while let current = node {
            current.size -= child.size
            current.itemCount -= child.itemCount + 1
            node = current.parent
        }
    }
}

public enum SizeScanner {
    public struct Progress: Sendable {
        public var items: Int
        public var bytes: Int64

        public init(items: Int, bytes: Int64) {
            self.items = items
            self.bytes = bytes
        }
    }

    /// Scans with fts: allocated sizes, hard links counted once, other volumes skipped.
    /// Unreadable folders are counted as empty. Calls `progress` every few thousand items.
    public static func scan(_ root: URL, progress: (Progress) -> Void = { _ in },
                            isCancelled: () -> Bool = { false }) throws -> SizeNode {
        let rootPath = PathFormat.posixPath(root)
        var seenLinks = Set<String>()
        var stack: [SizeNode] = []
        var result: SizeNode?
        var items = 0
        var bytes: Int64 = 0

        let paths = [strdup(rootPath), nil]
        defer { free(paths[0]) }
        guard let fts = fts_open(paths.map { $0.map { UnsafeMutablePointer($0) } }, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { fts_close(fts) }

        while let entry = fts_read(fts) {
            if isCancelled() { throw CancellationError() }
            let info = Int32(entry.pointee.fts_info)
            let path = String(cString: entry.pointee.fts_path)
            let name = (path as NSString).lastPathComponent
            switch info {
            case FTS_D:
                let node = SizeNode(name: name, path: path, isDirectory: true, size: allocated(entry))
                node.parent = stack.last
                stack.append(node)
            case FTS_DP:
                guard let node = stack.popLast() else { continue }
                node.children.sort { $0.size > $1.size }
                if let parent = stack.last {
                    parent.children.append(node)
                    parent.size += node.size
                    parent.itemCount += node.itemCount + 1
                } else {
                    result = node
                }
            case FTS_DNR, FTS_ERR:
                // Unreadable: keep it in the tree with no contents.
                if info == FTS_DNR, let parent = stack.last {
                    let node = SizeNode(name: name, path: path, isDirectory: true)
                    node.parent = parent
                    parent.children.append(node)
                    parent.itemCount += 1
                }
            default:
                var size = allocated(entry)
                if let stat = entry.pointee.fts_statp, stat.pointee.st_nlink > 1, (stat.pointee.st_mode & S_IFMT) == S_IFREG {
                    let key = "\(stat.pointee.st_dev):\(stat.pointee.st_ino)"
                    if !seenLinks.insert(key).inserted { size = 0 }
                }
                let node = SizeNode(name: name, path: path, isDirectory: false, size: size)
                if let parent = stack.last {
                    node.parent = parent
                    parent.children.append(node)
                    parent.size += size
                    parent.itemCount += 1
                } else {
                    result = node
                }
                items += 1
                bytes += size
                if items % 5000 == 0 { progress(Progress(items: items, bytes: bytes)) }
            }
        }
        progress(Progress(items: items, bytes: bytes))
        guard let result else { throw POSIXError(.ENOENT) }
        return result
    }

    private static func allocated(_ entry: UnsafeMutablePointer<FTSENT>) -> Int64 {
        guard let stat = entry.pointee.fts_statp else { return 0 }
        return Int64(stat.pointee.st_blocks) * 512
    }
}
