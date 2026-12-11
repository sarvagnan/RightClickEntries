import Darwin
import Foundation
import os

/// A folder tree with sizes, for the size browser.
public final class SizeNode: Identifiable, @unchecked Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    private let identity: Identity?
    /// Allocated bytes on disk, including everything inside.
    public internal(set) var size: Int64
    /// Files and folders inside (not counting itself).
    public internal(set) var itemCount: Int
    /// Largest first.
    public internal(set) var children: [SizeNode]
    public weak var parent: SizeNode?

    public var id: String { path }
    public var url: URL { URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory) }

    init(name: String, path: String, isDirectory: Bool, size: Int64 = 0, metadata: stat? = nil) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        identity = metadata.map(Identity.init)
        itemCount = 0
        children = []
    }

    fileprivate init(name: String, path: String, isDirectory: Bool, size: Int64 = 0, identity: Identity?) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.identity = identity
        itemCount = 0
        children = []
    }

    /// Checks the directory entry itself, including for symlinks and broken symlinks.
    private func validateForTrash() throws {
        var metadata = stat()
        guard let identity, lstat(path, &metadata) == 0, identity == Identity(metadata) else {
            throw StaleItem(name: name)
        }
    }

    public struct TrashResult: Sendable {
        public let moved: [SizeNode]
        public let entry: JournalEntry
        public let failure: String?
    }

    /// Moves selected rows in order, stopping at the first failure. The caller can remove
    /// exactly the rows that moved and offer Undo for the moves with a known Trash location.
    public static func moveToTrash(_ nodes: [SizeNode], title: String, fileManager: FileManager = .default) -> TrashResult {
        var moved: [SizeNode] = []
        var steps: [UndoStep] = []
        var failure: String?
        for node in nodes {
            do {
                var trashed: NSURL?
                // These are separate filesystem calls. A concurrent rename can still race the move.
                try node.validateForTrash()
                try fileManager.trashItem(at: node.url, resultingItemURL: &trashed)
                moved.append(node)
                guard let trashURL = trashed as URL? else {
                    failure = "macOS did not return a Trash location for “\(node.name)”. Undo is unavailable for that item."
                    break
                }
                steps.append(.trashed(original: node.path, trashedAt: PathFormat.posixPath(trashURL), requireVacant: true))
            } catch {
                failure = error.localizedDescription
                break
            }
        }
        return TrashResult(moved: moved, entry: JournalEntry(title: title, steps: steps), failure: failure)
    }

    private struct StaleItem: LocalizedError {
        let name: String

        var errorDescription: String? {
            "“\(name)” changed or is no longer accessible. Scan again before moving it to the Trash."
        }
    }

    fileprivate struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let kind: mode_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ metadata: stat) {
            device = metadata.st_dev
            inode = metadata.st_ino
            kind = metadata.st_mode & S_IFMT
            birthSeconds = metadata.st_birthtimespec.tv_sec
            birthNanoseconds = metadata.st_birthtimespec.tv_nsec
        }

        init(device: dev_t, inode: ino_t, kind: mode_t, birthSeconds: Int, birthNanoseconds: Int) {
            self.device = device
            self.inode = inode
            self.kind = kind
            self.birthSeconds = birthSeconds
            self.birthNanoseconds = birthNanoseconds
        }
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

    private static let bulkBufferSize = 256 * 1_024

    /// Scans with parallel getattrlistbulk: allocated sizes, hard links counted once, other volumes skipped.
    /// Unreadable folders are counted as empty. Calls `progress` periodically during the scan.
    public static func scan(_ root: URL, progress: (Progress) -> Void = { _ in },
                            isCancelled: () -> Bool = { false }) throws -> SizeNode {
        if isCancelled() { throw CancellationError() }
        let rootPath = PathFormat.posixPath(root)
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        let rootName = rootPath == "/" ? "/" : (rootPath as NSString).lastPathComponent
        let rootKind = rootStat.st_mode & S_IFMT
        if rootKind != S_IFDIR {
            let allocated = Int64(rootStat.st_blocks) * 512
            let node = SizeNode(name: rootName, path: rootPath, isDirectory: false, size: allocated, metadata: rootStat)
            if isCancelled() { throw CancellationError() }
            progress(Progress(items: 1, bytes: allocated))
            return node
        }

        let rootFd = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        var openedStat = stat()
        if fstat(rootFd, &openedStat) == 0 {
            rootStat = openedStat
        }
        let rootDev = rootStat.st_dev
        let rootNode = SizeNode(name: rootName, path: rootPath, isDirectory: true,
                                size: Int64(rootStat.st_blocks) * 512, metadata: rootStat)

        let hardLinks = HardLinks()
        let finalProgress: Progress = try withoutActuallyEscaping(progress) { escapingProgress in
            try withoutActuallyEscaping(isCancelled) { escapingIsCancelled in
                let context = ScanContext(rootDev: rootDev, hardLinks: hardLinks, progress: escapingProgress,
                                          isCancelled: escapingIsCancelled)
                // Scan the root directory first so flat folders skip thread dispatch.
                let rootSubdirs: [SizeNode]
                do {
                    let rootBuffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
                    defer { rootBuffer.deallocate() }
                    rootSubdirs = scanOpenDirectory(dirfd: rootFd, dirNode: rootNode, dirPath: rootPath,
                                                    buffer: rootBuffer, context: context)
                }
                if context.isStopped { throw CancellationError() }

                if !rootSubdirs.isEmpty {
                    context.enqueueInitial(rootSubdirs)
                    let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
                    if workerCount == 1 {
                        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
                        defer { buffer.deallocate() }
                        drainWorker(buffer: buffer, context: context)
                    } else {
                        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
                            defer { buffer.deallocate() }
                            drainWorker(buffer: buffer, context: context)
                        }
                    }
                }
                if context.isStopped { throw CancellationError() }
                return context.currentProgress()
            }
        }

        if isCancelled() { throw CancellationError() }
        attributeHardLinks(rootNode, hardLinks)
        aggregateTree(rootNode)
        progress(finalProgress)
        return rootNode
    }

    private static func drainWorker(buffer: UnsafeMutableRawPointer, context: ScanContext) {
        while let dirNode = context.popDirectory() {
            if context.checkCancelled() {
                context.finishDirectory(added: [])
                return
            }
            let dirfd = open(dirNode.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirfd < 0 {
                // Unreadable or vanished: keep it in the tree as an empty directory node.
                context.finishDirectory(added: [])
                continue
            }
            var dirStat = stat()
            if fstat(dirfd, &dirStat) != 0 || dirStat.st_dev != context.rootDev {
                // Other volume (FTS_XDEV): keep mount point as an empty directory node without descending.
                close(dirfd)
                context.finishDirectory(added: [])
                continue
            }
            dirNode.size = Int64(dirStat.st_blocks) * 512
            let subdirs = scanOpenDirectory(dirfd: dirfd, dirNode: dirNode, dirPath: dirNode.path,
                                            buffer: buffer, context: context)
            context.finishDirectory(added: subdirs)
        }
    }

    /// Reads all entries from `dirfd` (always closing `dirfd` before returning), populates
    /// `dirNode.children`, and returns child directories to scan further.
    private static func scanOpenDirectory(dirfd: Int32, dirNode: SizeNode, dirPath: String,
                                          buffer: UnsafeMutableRawPointer, context: ScanContext) -> [SizeNode] {
        var fd = dirfd
        defer { if fd >= 0 { close(fd) } }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(
            UInt32(ATTR_CMN_RETURNED_ATTRS) |
            UInt32(ATTR_CMN_NAME) |
            UInt32(ATTR_CMN_DEVID) |
            UInt32(ATTR_CMN_OBJTYPE) |
            UInt32(ATTR_CMN_CRTIME) |
            UInt32(ATTR_CMN_FILEID)
        )
        attrList.fileattr = attrgroup_t(
            UInt32(ATTR_FILE_LINKCOUNT) |
            UInt32(ATTR_FILE_ALLOCSIZE)
        )

        let prefix = dirPath == "/" ? "/" : dirPath + "/"
        var subdirs: [SizeNode] = []
        var localItems = 0
        var localBytes: Int64 = 0
        var needFallback = false
        // Flat NUL-delimited buffer of raw entry name bytes; avoids per-entry allocation on the
        // fast path and preserves exact non-UTF-8 bytes if a mid-directory fallback triggers.
        var seenRawNames: [UInt8] = []

        while true {
            if context.checkCancelled() { return [] }
            let count = getattrlistbulk(fd, &attrList, buffer, bulkBufferSize, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count == 0 { break }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EOPNOTSUPP || code == EINVAL {
                    needFallback = true
                }
                break
            }

            var entryPtr = buffer
            for _ in 0..<count {
                let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                let nextEntry = entryPtr.advanced(by: entryLength)
                defer { entryPtr = nextEntry }

                var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)
                let common = returned.commonattr
                let fileAttr = returned.fileattr

                guard (common & UInt32(ATTR_CMN_NAME)) != 0 else { continue }
                let nameRef = cursor.loadUnaligned(as: attrreference_t.self)
                let namePtr = cursor.advanced(by: Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)

                if isDotOrDotDot(namePtr) { continue }
                let rawNameLen = strlen(namePtr)
                let rawNamePtr = UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self)
                seenRawNames.append(contentsOf: UnsafeBufferPointer(start: rawNamePtr, count: rawNameLen))
                seenRawNames.append(0)

                var dev: dev_t = 0
                let hasDev = (common & UInt32(ATTR_CMN_DEVID)) != 0
                if hasDev {
                    dev = cursor.loadUnaligned(as: dev_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objType: fsobj_type_t = 0
                let hasObjType = (common & UInt32(ATTR_CMN_OBJTYPE)) != 0
                if hasObjType {
                    objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var crtime = timespec()
                let hasCrtime = (common & UInt32(ATTR_CMN_CRTIME)) != 0
                if hasCrtime {
                    crtime = cursor.loadUnaligned(as: timespec.self)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                var fileID: UInt64 = 0
                let hasFileID = (common & UInt32(ATTR_CMN_FILEID)) != 0
                if hasFileID {
                    fileID = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                var linkCount: UInt32 = 1
                let hasLinkCount = (fileAttr & UInt32(ATTR_FILE_LINKCOUNT)) != 0
                if hasLinkCount {
                    linkCount = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var allocSize: Int64 = 0
                let hasAllocSize = (fileAttr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0
                if hasAllocSize {
                    allocSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                let name = String(cString: namePtr)
                let path = prefix + name

                let kind: mode_t
                let identity: SizeNode.Identity?
                let isDir: Bool
                var size: Int64

                if hasDev, hasObjType, hasCrtime, hasFileID, objType != 1 || (hasAllocSize && hasLinkCount) {
                    kind = modeType(for: objType)
                    isDir = kind == S_IFDIR
                    identity = SizeNode.Identity(device: dev, inode: ino_t(fileID), kind: kind,
                                                 birthSeconds: crtime.tv_sec, birthNanoseconds: crtime.tv_nsec)
                    size = hasAllocSize ? allocSize : 0
                } else {
                    var info = stat()
                    if fstatat(fd, namePtr, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                        kind = info.st_mode & S_IFMT
                        isDir = kind == S_IFDIR
                        dev = info.st_dev
                        fileID = UInt64(info.st_ino)
                        linkCount = UInt32(info.st_nlink)
                        identity = SizeNode.Identity(info)
                        size = Int64(info.st_blocks) * 512
                    } else {
                        kind = modeType(for: objType)
                        isDir = kind == S_IFDIR
                        identity = nil
                        size = 0
                    }
                }

                if isDir {
                    let child = SizeNode(name: name, path: path, isDirectory: true, size: 0, identity: identity)
                    child.parent = dirNode
                    dirNode.children.append(child)
                    if dev == context.rootDev {
                        subdirs.append(child)
                    }
                } else {
                    let child = SizeNode(name: name, path: path, isDirectory: false, size: size, identity: identity)
                    child.parent = dirNode
                    dirNode.children.append(child)
                    if kind == S_IFREG, linkCount > 1 {
                        size = context.hardLinks.add(child, DevIno(dev: dev, ino: ino_t(fileID)))
                    }
                    localItems += 1
                    localBytes += size
                    if localItems >= 256 {
                        context.recordProgress(items: localItems, bytes: localBytes)
                        localItems = 0
                        localBytes = 0
                    }
                }
            }
        }

        if localItems > 0 || localBytes > 0 {
            context.recordProgress(items: localItems, bytes: localBytes)
        }

        if needFallback {
            // Never mix getattrlistbulk and readdir on the same descriptor.
            // Preserve already-processed children, hard-link claims, and progress counts so a
            // mid-directory fallback neither undercounts hard links nor double-counts progress.
            close(fd)
            fd = -1
            var seenNames: Set<[UInt8]> = []
            seenNames.reserveCapacity(dirNode.children.count)
            var start = 0
            for idx in seenRawNames.indices where seenRawNames[idx] == 0 {
                if idx > start {
                    seenNames.insert(Array(seenRawNames[start..<idx]))
                }
                start = idx + 1
            }
            let fallbackSubdirs = scanDirectoryFallback(dirNode: dirNode, dirPath: dirPath,
                                                        context: context, skipNames: seenNames)
            subdirs.append(contentsOf: fallbackSubdirs)
            return subdirs
        }
        return subdirs
    }

    private static func scanDirectoryFallback(dirNode: SizeNode, dirPath: String, context: ScanContext,
                                              skipNames: Set<[UInt8]> = []) -> [SizeNode] {
        guard let dir = opendir(dirPath) else { return [] }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        let prefix = dirPath == "/" ? "/" : dirPath + "/"
        var subdirs: [SizeNode] = []
        var localItems = 0
        var localBytes: Int64 = 0
        var batchCounter = 0

        while let entry = readdir(dir) {
            batchCounter += 1
            if batchCounter & 63 == 0, context.checkCancelled() { return [] }
            let nameAndStat: (String, stat, Bool)? = withUnsafePointer(to: entry.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { namePtr in
                    if isDotOrDotDot(namePtr) { return nil }
                    if !skipNames.isEmpty {
                        let rawLen = Int(entry.pointee.d_namlen)
                        let rawPtr = UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self)
                        if skipNames.contains(Array(UnsafeBufferPointer(start: rawPtr, count: rawLen))) {
                            return nil
                        }
                    }
                    let name = String(cString: namePtr)
                    var info = stat()
                    let ok = fstatat(fd, namePtr, &info, AT_SYMLINK_NOFOLLOW) == 0
                    return (name, info, ok)
                }
            }
            guard let (name, info, ok) = nameAndStat else { continue }
            let path = prefix + name
            let kind = ok ? (info.st_mode & S_IFMT) : 0
            let isDir = kind == S_IFDIR
            let identity = ok ? SizeNode.Identity(info) : nil
            if isDir {
                let child = SizeNode(name: name, path: path, isDirectory: true, size: 0, identity: identity)
                child.parent = dirNode
                dirNode.children.append(child)
                if info.st_dev == context.rootDev {
                    subdirs.append(child)
                }
            } else {
                var size = ok ? Int64(info.st_blocks) * 512 : 0
                let child = SizeNode(name: name, path: path, isDirectory: false, size: size, identity: identity)
                child.parent = dirNode
                dirNode.children.append(child)
                if ok, kind == S_IFREG, info.st_nlink > 1 {
                    size = context.hardLinks.add(child, DevIno(dev: info.st_dev, ino: info.st_ino))
                }
                localItems += 1
                localBytes += size
                if localItems >= 256 {
                    context.recordProgress(items: localItems, bytes: localBytes)
                    localItems = 0
                    localBytes = 0
                }
            }
        }
        if localItems > 0 || localBytes > 0 {
            context.recordProgress(items: localItems, bytes: localBytes)
        }
        return subdirs
    }

    /// Counts each hard-linked file's bytes once, at its first path in folder order, depth
    /// first (the order fts walked), so every scan of a tree gives the same folder sizes.
    private static func attributeHardLinks(_ root: SizeNode, _ links: HardLinks) {
        let keys = links.keysByNode()
        guard !keys.isEmpty else { return }
        var seen = Set<DevIno>()
        var stack = [root]
        while let node = stack.popLast() {
            if let key = keys[ObjectIdentifier(node)], !seen.insert(key).inserted { node.size = 0 }
            stack.append(contentsOf: node.children.reversed())
        }
    }

    /// Bottom-up aggregation: sorts children largest-first and rolls up sizes and descendant counts.
    private static func aggregateTree(_ root: SizeNode) {
        var order: [SizeNode] = []
        var stack: [SizeNode] = [root]
        while let node = stack.popLast() {
            order.append(node)
            for child in node.children where child.isDirectory {
                stack.append(child)
            }
        }
        for node in order.reversed() {
            node.children.sort { $0.size > $1.size }
            var totalSize: Int64 = 0
            var totalItems = 0
            for child in node.children {
                totalSize += child.size
                totalItems += child.itemCount + 1
            }
            node.size += totalSize
            node.itemCount = totalItems
        }
    }

    private static func isDotOrDotDot(_ ptr: UnsafePointer<CChar>) -> Bool {
        if ptr[0] != 0x2E { return false }
        if ptr[1] == 0 { return true }
        return ptr[1] == 0x2E && ptr[2] == 0
    }

    private static func modeType(for objType: fsobj_type_t) -> mode_t {
        switch objType {
        case 1: S_IFREG
        case 2: S_IFDIR
        case 3: S_IFBLK
        case 4: S_IFCHR
        case 5: S_IFLNK
        case 6: S_IFSOCK
        case 7: S_IFIFO
        default: 0
        }
    }
}

private struct DevIno: Hashable, Sendable {
    let dev: dev_t
    let ino: ino_t
}

/// Hard-linked files seen while scanning. Which path gets the bytes is decided afterwards.
private final class HardLinks: Sendable {
    private struct State {
        var claimed = Set<DevIno>()
        var keys: [ObjectIdentifier: DevIno] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Records the file and returns its bytes for progress: its size the first time the
    /// scan meets it, 0 after that.
    func add(_ node: SizeNode, _ key: DevIno) -> Int64 {
        state.withLock { state in
            state.keys[ObjectIdentifier(node)] = key
            return state.claimed.insert(key).inserted ? node.size : 0
        }
    }

    func keysByNode() -> [ObjectIdentifier: DevIno] { state.withLock { $0.keys } }
}

private final class ScanContext: @unchecked Sendable {
    let rootDev: dev_t
    let hardLinks: HardLinks
    private let progressHandler: (SizeScanner.Progress) -> Void
    private let cancelledHandler: () -> Bool

    private let condition = NSCondition()
    private var queue: [SizeNode] = []
    private var inFlight = 0
    private var cancelled = false

    private let callbackLock = OSAllocatedUnfairLock()
    private let progressLock = OSAllocatedUnfairLock(initialState: ProgressState())

    private struct ProgressState {
        var items = 0
        var bytes: Int64 = 0
        var lastReportedItems = 0
        var lastReportTime: UInt64 = 0
    }

    init(rootDev: dev_t, hardLinks: HardLinks, progress: @escaping (SizeScanner.Progress) -> Void,
         isCancelled: @escaping () -> Bool) {
        self.rootDev = rootDev
        self.hardLinks = hardLinks
        progressHandler = progress
        cancelledHandler = isCancelled
    }

    var isStopped: Bool {
        condition.lock()
        let value = cancelled
        condition.unlock()
        return value
    }

    func enqueueInitial(_ subdirs: [SizeNode]) {
        condition.lock()
        queue.append(contentsOf: subdirs)
        condition.unlock()
    }

    func popDirectory() -> SizeNode? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty && inFlight > 0 && !cancelled {
            condition.wait()
        }
        if cancelled || queue.isEmpty {
            condition.broadcast()
            return nil
        }
        inFlight += 1
        return queue.removeLast()
    }

    func finishDirectory(added: [SizeNode]) {
        condition.lock()
        inFlight -= 1
        if !cancelled && !added.isEmpty {
            queue.append(contentsOf: added)
            if added.count == 1 {
                condition.signal()
            } else {
                condition.broadcast()
            }
        } else if cancelled || (queue.isEmpty && inFlight == 0) {
            condition.broadcast()
        }
        condition.unlock()
    }

    func checkCancelled() -> Bool {
        if isStopped { return true }
        let stopped = callbackLock.withLock { cancelledHandler() }
        if stopped {
            condition.lock()
            cancelled = true
            condition.broadcast()
            condition.unlock()
        }
        return stopped
    }

    func recordProgress(items: Int, bytes: Int64) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let snapshot: SizeScanner.Progress? = progressLock.withLock { state in
            state.items += items
            state.bytes += bytes
            if state.items - state.lastReportedItems >= 256 || now &- state.lastReportTime >= 50_000_000 {
                state.lastReportedItems = state.items
                state.lastReportTime = now
                return SizeScanner.Progress(items: state.items, bytes: state.bytes)
            }
            return nil
        }
        if let snapshot {
            callbackLock.withLock { progressHandler(snapshot) }
        }
    }

    func currentProgress() -> SizeScanner.Progress {
        progressLock.withLock { SizeScanner.Progress(items: $0.items, bytes: $0.bytes) }
    }
}
