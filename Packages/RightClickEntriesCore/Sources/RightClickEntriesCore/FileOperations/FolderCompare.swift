import CoreFoundation
import Darwin
import Dispatch
import Foundation
import os

/// One item in a folder tree, keyed by its path relative to the root.
public struct FolderEntry: Equatable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date
    fileprivate var type: mode_t
}

public enum DiffKind: String, Sendable, CaseIterable {
    case leftOnly, rightOnly, leftNewer, rightNewer, different, same

    public var title: String {
        switch self {
        case .leftOnly: "Only on the left"
        case .rightOnly: "Only on the right"
        case .leftNewer: "Newer on the left"
        case .rightNewer: "Newer on the right"
        case .different: "Different, same date"
        case .same: "Same"
        }
    }

    /// The title in title case, for a segment of the filter control.
    public var segmentTitle: String {
        switch self {
        case .leftOnly: "Only on Left"
        case .rightOnly: "Only on Right"
        case .leftNewer: "Newer on Left"
        case .rightNewer: "Newer on Right"
        case .different: "Different"
        case .same: "Same"
        }
    }
}

// lstat preserves the identity of symbolic links and dangling links.
struct FileSnapshot: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let type: mode_t
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    static func read(_ url: URL) throws -> Self? {
        var info = stat()
        if lstat(url.path(percentEncoded: false), &info) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
        }
        return Self(device: info.st_dev, inode: info.st_ino, type: info.st_mode & S_IFMT, size: info.st_size,
                    modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                    changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }
}

public struct DiffItem: Equatable, Identifiable, Sendable {
    public var path: String
    public var kind: DiffKind
    public var left: FolderEntry?
    public var right: FolderEntry?
    public var id: String { path }
}

public struct CompareOptions: Equatable, Sendable {
    /// Names to skip, as shell patterns (`*.tmp`, `node_modules`, `.DS_Store`).
    public var excludes: [String]
    /// Hash same-size files instead of trusting modification dates.
    public var compareContents: Bool
    public var includeHidden: Bool
    /// Dates this close count as equal (FAT and network volumes round to 2 seconds).
    public var dateTolerance: TimeInterval

    public init(excludes: [String] = [".DS_Store", ".localized", "Icon\r"], compareContents: Bool = false,
                includeHidden: Bool = true, dateTolerance: TimeInterval = 2) {
        self.excludes = excludes
        self.compareContents = compareContents
        self.includeHidden = includeHidden
        self.dateTolerance = dateTolerance
    }
}

public enum FolderCompare {
    private static let bulkBufferSize = 64 * 1_024

    public static func scan(_ root: URL, options: CompareOptions = .init(),
                            isCancelled: () -> Bool = { false }) throws -> [String: FolderEntry] {
        try scanResolved(comparedDirectory(root), options: options, isCancelled: isCancelled)
    }

    private static func scanResolved(_ root: URL, options: CompareOptions,
                                     isCancelled: () -> Bool) throws -> [String: FolderEntry] {
        if isCancelled() { throw CancellationError() }
        let rootPath = PathFormat.posixPath(root)
        let excludes = ExcludeMatcher(options.excludes)

        return try withoutActuallyEscaping(isCancelled) { escapingIsCancelled in
            let coordinator = WorkCoordinator<ScanDir>(isCancelled: escapingIsCancelled)
            let rootBuffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
            defer { rootBuffer.deallocate() }

            let rootEntries = try readDirectoryEntries(at: rootPath, relPrefix: "", includeHidden: options.includeHidden,
                                                       excludes: excludes, buffer: rootBuffer,
                                                       checkCancelled: { coordinator.checkCancelled() })
            var result: [String: FolderEntry] = [:]
            result.reserveCapacity(rootEntries.count)
            var initialDirs: [ScanDir] = []
            let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
            for item in rootEntries {
                result[item.entry.path] = item.entry
                if item.entry.isDirectory {
                    initialDirs.append(ScanDir(relPrefix: item.entry.path + "/", fullPath: rootPrefix + item.name))
                }
            }
            if initialDirs.isEmpty {
                if coordinator.checkCancelled() { throw CancellationError() }
                return result
            }

            coordinator.enqueueInitial(initialDirs)
            let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
            let workerResults = LockedBuckets<[ScannedEntry]>(count: workerCount)

            if workerCount == 1 {
                var local: [ScannedEntry] = []
                while let dir = coordinator.pop() {
                    do {
                        let entries = try readDirectoryEntries(at: dir.fullPath, relPrefix: dir.relPrefix,
                                                               includeHidden: options.includeHidden, excludes: excludes,
                                                               buffer: rootBuffer,
                                                               checkCancelled: { coordinator.checkCancelled() })
                        var nextDirs: [ScanDir] = []
                        let dirPrefix = dir.fullPath == "/" ? "/" : dir.fullPath + "/"
                        for item in entries {
                            local.append(item)
                            if item.entry.isDirectory {
                                nextDirs.append(ScanDir(relPrefix: item.entry.path + "/", fullPath: dirPrefix + item.name))
                            }
                        }
                        coordinator.finish(added: nextDirs)
                    } catch {
                        coordinator.fail(error)
                        coordinator.finish(added: [])
                        break
                    }
                }
                workerResults.set(local, at: 0)
            } else {
                DispatchQueue.concurrentPerform(iterations: workerCount) { workerIndex in
                    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
                    defer { buffer.deallocate() }
                    var local: [ScannedEntry] = []
                    while let dir = coordinator.pop() {
                        do {
                            let entries = try readDirectoryEntries(at: dir.fullPath, relPrefix: dir.relPrefix,
                                                                   includeHidden: options.includeHidden, excludes: excludes,
                                                                   buffer: buffer,
                                                                   checkCancelled: { coordinator.checkCancelled() })
                            var nextDirs: [ScanDir] = []
                            let dirPrefix = dir.fullPath == "/" ? "/" : dir.fullPath + "/"
                            for item in entries {
                                local.append(item)
                                if item.entry.isDirectory {
                                    nextDirs.append(ScanDir(relPrefix: item.entry.path + "/", fullPath: dirPrefix + item.name))
                                }
                            }
                            coordinator.finish(added: nextDirs)
                        } catch {
                            coordinator.fail(error)
                            coordinator.finish(added: [])
                            break
                        }
                    }
                    workerResults.set(local, at: workerIndex)
                }
            }

            if let error = coordinator.firstError { throw error }
            if coordinator.checkCancelled() { throw CancellationError() }

            let buckets = workerResults.all()
            var total = result.count
            for bucket in buckets { total += bucket.count }
            result.reserveCapacity(total)
            for bucket in buckets {
                for item in bucket {
                    result[item.entry.path] = item.entry
                }
            }
            return result
        }
    }

    // Match FileManager's physical spelling (for example, /private/tmp).
    // Foundation's URL standardization can shorten that prefix only for reachable entries.
    static func resolvedDirectory(_ root: URL) throws -> URL {
        let path = root.path(percentEncoded: false)
        guard let resolved = realpath(path, nil) else {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
        }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    /// The folder at `root`, resolved; an error if it's gone or isn't a folder.
    private static func comparedDirectory(_ root: URL) throws -> URL {
        let url = try resolvedDirectory(root)
        guard try FileSnapshot.read(url)?.type == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        return url
    }

    static func relativePrefix(under root: URL) -> String {
        let path = root.path(percentEncoded: false)
        return path.hasSuffix("/") ? path : path + "/"
    }

    static func relativePath(of url: URL, prefix: String) -> String? {
        let path = url.path(percentEncoded: false).utf8
        guard path.starts(with: prefix.utf8) else { return nil }
        let relative = path.dropFirst(prefix.utf8.count)
        let name = relative.last == UInt8(ascii: "/") ? relative.dropLast() : relative
        guard !name.isEmpty else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    static func isExcluded(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, 0) == 0 }
    }

    /// Compares two trees top-down in lockstep. An item only on one side (or mismatched between
    /// folder and non-folder) is reported once without descending into its contents.
    public static func diff(left: URL, right: URL, options: CompareOptions = .init(),
                            isCancelled: () -> Bool = { false }) throws -> [DiffItem] {
        if isCancelled() { throw CancellationError() }
        let leftRoot = try comparedDirectory(left)
        let rightRoot = try comparedDirectory(right)
        let leftRootPath = PathFormat.posixPath(leftRoot)
        let rightRootPath = PathFormat.posixPath(rightRoot)
        let excludes = ExcludeMatcher(options.excludes)
        let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))

        return try withoutActuallyEscaping(isCancelled) { escapingIsCancelled in
            let coordinator = WorkCoordinator<DirPair>(isCancelled: escapingIsCancelled)

            // Read the two root directories concurrently so even flat trees get 2x parallelism.
            let (rootLeftEntries, rootRightEntries) = try readDirectoryPair(
                leftPath: leftRootPath, rightPath: rightRootPath, relPrefix: "",
                includeHidden: options.includeHidden, excludes: excludes,
                concurrent: workerCount > 1, checkCancelled: { coordinator.checkCancelled() }
            )

            var allItems: [DiffItem] = []
            var allContentJobs: [ContentJob] = []
            var initialPairs: [DirPair] = []
            try matchEntries(
                leftEntries: rootLeftEntries, rightEntries: rootRightEntries,
                leftDirPath: leftRootPath, rightDirPath: rightRootPath,
                options: options, items: &allItems, contentJobs: &allContentJobs, childPairs: &initialPairs
            )

            if !initialPairs.isEmpty {
                coordinator.enqueueInitial(initialPairs)
                let itemBuckets = LockedBuckets<[DiffItem]>(count: workerCount)
                let jobBuckets = LockedBuckets<[ContentJob]>(count: workerCount)

                DispatchQueue.concurrentPerform(iterations: workerCount) { workerIndex in
                    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
                    defer { buffer.deallocate() }
                    var localItems: [DiffItem] = []
                    var localJobs: [ContentJob] = []
                    while let pair = coordinator.pop() {
                        do {
                            let leftEntries = try readDirectoryEntries(
                                at: pair.leftPath, relPrefix: pair.relPrefix,
                                includeHidden: options.includeHidden, excludes: excludes,
                                buffer: buffer, checkCancelled: { coordinator.checkCancelled() }
                            )
                            let rightEntries = try readDirectoryEntries(
                                at: pair.rightPath, relPrefix: pair.relPrefix,
                                includeHidden: options.includeHidden, excludes: excludes,
                                buffer: buffer, checkCancelled: { coordinator.checkCancelled() }
                            )
                            var childPairs: [DirPair] = []
                            try matchEntries(
                                leftEntries: leftEntries, rightEntries: rightEntries,
                                leftDirPath: pair.leftPath, rightDirPath: pair.rightPath,
                                options: options, items: &localItems, contentJobs: &localJobs, childPairs: &childPairs
                            )
                            coordinator.finish(added: childPairs)
                        } catch {
                            coordinator.fail(error)
                            coordinator.finish(added: [])
                            break
                        }
                    }
                    itemBuckets.set(localItems, at: workerIndex)
                    jobBuckets.set(localJobs, at: workerIndex)
                }

                if let error = coordinator.firstError { throw error }
                if coordinator.checkCancelled() { throw CancellationError() }

                for bucket in itemBuckets.all() { allItems.append(contentsOf: bucket) }
                for bucket in jobBuckets.all() { allContentJobs.append(contentsOf: bucket) }
            } else if coordinator.checkCancelled() {
                throw CancellationError()
            }

            if !allContentJobs.isEmpty {
                let compared = try runContentComparisons(
                    allContentJobs, workerCount: workerCount,
                    checkCancelled: { coordinator.checkCancelled() }
                )
                allItems.append(contentsOf: compared)
            }

            if coordinator.checkCancelled() { throw CancellationError() }
            return sortDiffItems(allItems, workerCount: workerCount)
        }
    }

    static func compare(_ l: FolderEntry, _ r: FolderEntry, left: URL, right: URL, options: CompareOptions,
                        isCancelled: () -> Bool) throws -> DiffKind {
        let sameDate = abs(l.modified.timeIntervalSince(r.modified)) <= options.dateTolerance
        if l.type == S_IFLNK {
            let a = try readSymbolicLink(at: left.appending(path: l.path).path(percentEncoded: false))
            let b = try readSymbolicLink(at: right.appending(path: r.path).path(percentEncoded: false))
            if a == b { return .same }
        } else if l.size == r.size {
            if sameDate, !options.compareContents { return .same }
            // Only read regular files. Reading a FIFO could block indefinitely.
            if options.compareContents, l.type == S_IFREG {
                if l.size == 0 { return .same }
                let leftBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
                let rightBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
                defer {
                    leftBuffer.deallocate()
                    rightBuffer.deallocate()
                }
                let same = try filesHaveSameContents(
                    leftPath: left.appending(path: l.path).path(percentEncoded: false),
                    rightPath: right.appending(path: r.path).path(percentEncoded: false),
                    expectedSize: l.size,
                    leftBuffer: leftBuffer, rightBuffer: rightBuffer, checkCancelled: isCancelled
                )
                if same { return .same }
            }
        }
        if sameDate { return .different }
        return l.modified > r.modified ? .leftNewer : .rightNewer
    }

    // MARK: Lockstep matching and content comparison

    private static func readDirectoryPair(
        leftPath: String, rightPath: String, relPrefix: String, includeHidden: Bool,
        excludes: ExcludeMatcher, concurrent: Bool, checkCancelled: @escaping @Sendable () -> Bool
    ) throws -> ([ScannedEntry], [ScannedEntry]) {
        if !concurrent {
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
            defer { buffer.deallocate() }
            let left = try readDirectoryEntries(at: leftPath, relPrefix: relPrefix, includeHidden: includeHidden,
                                                excludes: excludes, buffer: buffer, checkCancelled: checkCancelled)
            let right = try readDirectoryEntries(at: rightPath, relPrefix: relPrefix, includeHidden: includeHidden,
                                                 excludes: excludes, buffer: buffer, checkCancelled: checkCancelled)
            return (left, right)
        }

        let leftResultLock = OSAllocatedUnfairLock<Result<[ScannedEntry], Error>?>(initialState: nil)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
            defer {
                buffer.deallocate()
                group.leave()
            }
            let result = Result {
                try readDirectoryEntries(at: leftPath, relPrefix: relPrefix, includeHidden: includeHidden,
                                         excludes: excludes, buffer: buffer, checkCancelled: checkCancelled)
            }
            leftResultLock.withLock { $0 = result }
        }

        let rightBuffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
        let rightResult: Result<[ScannedEntry], Error>
        do {
            rightResult = .success(try readDirectoryEntries(at: rightPath, relPrefix: relPrefix,
                                                            includeHidden: includeHidden, excludes: excludes,
                                                            buffer: rightBuffer, checkCancelled: checkCancelled))
        } catch {
            rightResult = .failure(error)
        }
        rightBuffer.deallocate()
        group.wait()

        let leftEntries = try leftResultLock.withLock { $0 }!.get()
        let rightEntries = try rightResult.get()
        return (leftEntries, rightEntries)
    }

    private static func matchEntries(
        leftEntries: [ScannedEntry], rightEntries: [ScannedEntry],
        leftDirPath: String, rightDirPath: String, options: CompareOptions,
        items: inout [DiffItem], contentJobs: inout [ContentJob], childPairs: inout [DirPair]
    ) throws {
        var rightByName: [String: ScannedEntry] = [:]
        rightByName.reserveCapacity(rightEntries.count)
        for entry in rightEntries {
            rightByName[entry.name] = entry
        }

        let leftPrefix = leftDirPath == "/" ? "/" : leftDirPath + "/"
        let rightPrefix = rightDirPath == "/" ? "/" : rightDirPath + "/"

        for leftItem in leftEntries {
            guard let rightItem = rightByName.removeValue(forKey: leftItem.name) else {
                items.append(DiffItem(path: leftItem.entry.path, kind: .leftOnly, left: leftItem.entry))
                continue
            }
            let l = leftItem.entry
            let r = rightItem.entry
            if l.isDirectory, r.isDirectory {
                childPairs.append(DirPair(
                    relPrefix: l.path + "/",
                    leftPath: leftPrefix + leftItem.name,
                    rightPath: rightPrefix + rightItem.name
                ))
                continue
            }
            if l.type != r.type {
                items.append(DiffItem(path: l.path, kind: .different, left: l, right: r))
                continue
            }

            let sameDate = abs(l.modified.timeIntervalSince(r.modified)) <= options.dateTolerance
            if l.type == S_IFLNK {
                let leftTarget = try readSymbolicLink(at: leftPrefix + leftItem.name)
                let rightTarget = try readSymbolicLink(at: rightPrefix + rightItem.name)
                let kind: DiffKind = leftTarget == rightTarget
                    ? .same : (sameDate ? .different : (l.modified > r.modified ? .leftNewer : .rightNewer))
                items.append(DiffItem(path: l.path, kind: kind, left: l, right: r))
            } else if l.size == r.size {
                if sameDate, !options.compareContents {
                    items.append(DiffItem(path: l.path, kind: .same, left: l, right: r))
                } else if options.compareContents, l.type == S_IFREG {
                    if (leftItem.device == rightItem.device && leftItem.inode == rightItem.inode) || l.size == 0 {
                        items.append(DiffItem(path: l.path, kind: .same, left: l, right: r))
                    } else {
                        contentJobs.append(ContentJob(
                            leftPath: leftPrefix + leftItem.name,
                            rightPath: rightPrefix + rightItem.name,
                            left: l, right: r, sameDate: sameDate
                        ))
                    }
                } else {
                    let kind: DiffKind = sameDate ? .different : (l.modified > r.modified ? .leftNewer : .rightNewer)
                    items.append(DiffItem(path: l.path, kind: kind, left: l, right: r))
                }
            } else {
                let kind: DiffKind = sameDate ? .different : (l.modified > r.modified ? .leftNewer : .rightNewer)
                items.append(DiffItem(path: l.path, kind: kind, left: l, right: r))
            }
        }

        for (_, rightItem) in rightByName {
            items.append(DiffItem(path: rightItem.entry.path, kind: .rightOnly, right: rightItem.entry))
        }
    }

    private static func runContentComparisons(
        _ jobs: [ContentJob], workerCount: Int, checkCancelled: @escaping @Sendable () -> Bool
    ) throws -> [DiffItem] {
        let workers = max(1, min(workerCount, jobs.count))
        if workers == 1 {
            let leftBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
            let rightBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
            defer {
                leftBuffer.deallocate()
                rightBuffer.deallocate()
            }
            var results: [DiffItem] = []
            results.reserveCapacity(jobs.count)
            for job in jobs {
                let same = try filesHaveSameContents(
                    leftPath: job.leftPath, rightPath: job.rightPath, expectedSize: job.left.size,
                    leftBuffer: leftBuffer, rightBuffer: rightBuffer, checkCancelled: checkCancelled
                )
                let kind: DiffKind = same
                    ? .same : (job.sameDate ? .different : (job.left.modified > job.right.modified ? .leftNewer : .rightNewer))
                results.append(DiffItem(path: job.left.path, kind: kind, left: job.left, right: job.right))
            }
            return results
        }

        let stateLock = OSAllocatedUnfairLock(initialState: ContentPoolState())
        let buckets = LockedBuckets<[DiffItem]>(count: workers)

        DispatchQueue.concurrentPerform(iterations: workers) { workerIndex in
            let leftBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
            let rightBuffer = UnsafeMutableRawPointer.allocate(byteCount: Checksum.chunkSize, alignment: 4_096)
            defer {
                leftBuffer.deallocate()
                rightBuffer.deallocate()
            }
            var local: [DiffItem] = []
            while true {
                let nextIndex: Int? = stateLock.withLock { state in
                    if state.error != nil || state.nextIndex >= jobs.count { return nil }
                    let current = state.nextIndex
                    state.nextIndex += 1
                    return current
                }
                guard let index = nextIndex else { break }
                let job = jobs[index]
                do {
                    let same = try filesHaveSameContents(
                        leftPath: job.leftPath, rightPath: job.rightPath, expectedSize: job.left.size,
                        leftBuffer: leftBuffer, rightBuffer: rightBuffer,
                        checkCancelled: {
                            if stateLock.withLock({ $0.error != nil }) { return true }
                            return checkCancelled()
                        }
                    )
                    let kind: DiffKind = same
                        ? .same : (job.sameDate ? .different : (job.left.modified > job.right.modified ? .leftNewer : .rightNewer))
                    local.append(DiffItem(path: job.left.path, kind: kind, left: job.left, right: job.right))
                } catch {
                    stateLock.withLock { state in
                        if state.error == nil { state.error = error }
                    }
                    break
                }
            }
            buckets.set(local, at: workerIndex)
        }

        if let error = stateLock.withLock({ $0.error }) { throw error }
        var combined: [DiffItem] = []
        combined.reserveCapacity(jobs.count)
        for bucket in buckets.all() { combined.append(contentsOf: bucket) }
        return combined
    }

    private static func filesHaveSameContents(
        leftPath: String, rightPath: String, expectedSize: Int64,
        leftBuffer: UnsafeMutableRawPointer, rightBuffer: UnsafeMutableRawPointer,
        checkCancelled: () -> Bool
    ) throws -> Bool {
        let leftFd = open(leftPath, O_RDONLY | O_CLOEXEC)
        guard leftFd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: leftPath])
        }
        defer { close(leftFd) }

        let rightFd = open(rightPath, O_RDONLY | O_CLOEXEC)
        guard rightFd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: rightPath])
        }
        defer { close(rightFd) }

        if expectedSize > 65_536 {
            _ = fcntl(leftFd, F_RDAHEAD, 1)
            _ = fcntl(rightFd, F_RDAHEAD, 1)
        }

        let chunkSize = Checksum.chunkSize
        var remaining = expectedSize
        while true {
            if checkCancelled() { throw CancellationError() }
            let singleShot = remaining > 0 && remaining < Int64(chunkSize)
            let request = singleShot ? Int(remaining) + 1 : chunkSize
            let stopAt = singleShot ? Int(remaining) : request
            let leftRead = try readChunk(fd: leftFd, buffer: leftBuffer, count: request, stopAt: stopAt, path: leftPath)
            let rightRead = try readChunk(fd: rightFd, buffer: rightBuffer, count: request, stopAt: stopAt, path: rightPath)
            if leftRead != rightRead { return false }
            if leftRead == 0 { return true }
            if memcmp(leftBuffer, rightBuffer, leftRead) != 0 { return false }
            if singleShot, leftRead == Int(remaining) { return true }
            remaining = max(0, remaining - Int64(leftRead))
        }
    }

    private static func readChunk(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int,
                                  stopAt: Int, path: String) throws -> Int {
        var total = 0
        while total < stopAt {
            let bytesRead = Darwin.read(fd, buffer.advanced(by: total), count - total)
            if bytesRead > 0 {
                total += bytesRead
            } else if bytesRead == 0 {
                break
            } else {
                let code = errno
                if code == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
            }
        }
        return total
    }

    private static let localizedStandardOptions: CFStringCompareFlags = [
        .compareCaseInsensitive,
        .compareNumerically,
        .compareWidthInsensitive,
        .compareForcedOrdering,
        .compareLocalized,
    ]

    private static func compareCF(_ a: CFString, _ b: CFString, locale: CFLocale?) -> CFComparisonResult {
        CFStringCompareWithOptionsAndLocale(
            a, b, CFRange(location: 0, length: CFStringGetLength(a)), localizedStandardOptions, locale
        )
    }

    /// Sorts DiffItems in exact `localizedStandardCompare` order, pre-bridging each path once
    /// and sorting chunks in parallel for large result sets.
    private static func sortDiffItems(_ items: [DiffItem], workerCount: Int) -> [DiffItem] {
        if items.count <= 1 { return items }
        var entries = items.map { SortEntry(key: $0.path as CFString, item: $0) }
        let chunkCount = items.count >= 256 && workerCount > 1 ? min(workerCount, 4) : 1
        if chunkCount == 1 {
            let locale = CFLocaleCopyCurrent()
            entries.sort { compareCF($0.key, $1.key, locale: locale) == .compareLessThan }
            return entries.map(\.item)
        }

        let chunkSize = (entries.count + chunkCount - 1) / chunkCount
        let parts = LockedBuckets<[SortEntry]>(count: chunkCount)
        let snapshot = entries
        DispatchQueue.concurrentPerform(iterations: chunkCount) { index in
            let start = index * chunkSize
            let end = min(snapshot.count, start + chunkSize)
            guard start < end else {
                parts.set([], at: index)
                return
            }
            let locale = CFLocaleCopyCurrent()
            var slice = Array(snapshot[start..<end])
            slice.sort { compareCF($0.key, $1.key, locale: locale) == .compareLessThan }
            parts.set(slice, at: index)
        }

        var sortedRuns = parts.all().filter { !$0.isEmpty }
        while sortedRuns.count > 1 {
            let pairCount = (sortedRuns.count + 1) / 2
            let merged = LockedBuckets<[SortEntry]>(count: pairCount)
            let currentRuns = sortedRuns
            if pairCount == 1 {
                let locale = CFLocaleCopyCurrent()
                merged.set(mergeSortedRuns(currentRuns[0], currentRuns[1], locale: locale), at: 0)
            } else {
                DispatchQueue.concurrentPerform(iterations: pairCount) { pairIndex in
                    let leftIndex = pairIndex * 2
                    let rightIndex = leftIndex + 1
                    if rightIndex < currentRuns.count {
                        let locale = CFLocaleCopyCurrent()
                        merged.set(mergeSortedRuns(currentRuns[leftIndex], currentRuns[rightIndex], locale: locale), at: pairIndex)
                    } else {
                        merged.set(currentRuns[leftIndex], at: pairIndex)
                    }
                }
            }
            sortedRuns = merged.all()
        }
        return (sortedRuns.first ?? []).map(\.item)
    }

    private static func mergeSortedRuns(_ a: [SortEntry], _ b: [SortEntry], locale: CFLocale?) -> [SortEntry] {
        var out: [SortEntry] = []
        out.reserveCapacity(a.count + b.count)
        var i = 0
        var j = 0
        while i < a.count && j < b.count {
            if compareCF(a[i].key, b[j].key, locale: locale) != .compareGreaterThan {
                out.append(a[i])
                i += 1
            } else {
                out.append(b[j])
                j += 1
            }
        }
        if i < a.count { out.append(contentsOf: a[i...]) }
        if j < b.count { out.append(contentsOf: b[j...]) }
        return out
    }

    private static func readSymbolicLink(at path: String) throws -> String {
        var capacity = Int(PATH_MAX)
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let length = Darwin.readlink(path, &buffer, capacity)
            if length < 0 {
                let code = errno
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
            }
            if length < capacity {
                return buffer.withUnsafeBufferPointer { ptr in
                    String(decoding: UnsafeRawBufferPointer(start: ptr.baseAddress, count: length), as: UTF8.self)
                }
            }
            capacity *= 2
        }
    }

    // MARK: Fast directory reading

    private static func readDirectoryEntries(
        at dirPath: String, relPrefix: String, includeHidden: Bool, excludes: ExcludeMatcher,
        buffer: UnsafeMutableRawPointer, checkCancelled: () -> Bool
    ) throws -> [ScannedEntry] {
        var fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: dirPath])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: dirPath])
        }
        defer { if fd >= 0 { close(fd) } }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(
            UInt32(ATTR_CMN_RETURNED_ATTRS) |
            UInt32(ATTR_CMN_NAME) |
            UInt32(ATTR_CMN_DEVID) |
            UInt32(ATTR_CMN_OBJTYPE) |
            UInt32(ATTR_CMN_MODTIME) |
            UInt32(ATTR_CMN_FLAGS) |
            UInt32(ATTR_CMN_FILEID)
        )
        attrList.fileattr = attrgroup_t(UInt32(ATTR_FILE_DATALENGTH))

        var entries: [ScannedEntry] = []
        var needFallback = false

        while true {
            if checkCancelled() { throw CancellationError() }
            let count = getattrlistbulk(fd, &attrList, buffer, bulkBufferSize, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count == 0 { break }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EINVAL {
                    needFallback = true
                    break
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: dirPath])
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
                if !includeHidden, namePtr[0] == 0x2E { continue }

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

                var modTime = timespec()
                let hasModTime = (common & UInt32(ATTR_CMN_MODTIME)) != 0
                if hasModTime {
                    modTime = cursor.loadUnaligned(as: timespec.self)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                var flags: UInt32 = 0
                let hasFlags = (common & UInt32(ATTR_CMN_FLAGS)) != 0
                if hasFlags {
                    flags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                if !includeHidden, hasFlags, (flags & UInt32(UF_HIDDEN)) != 0 { continue }
                if !excludes.isEmpty, excludes.matches(namePtr) { continue }

                var fileID: UInt64 = 0
                let hasFileID = (common & UInt32(ATTR_CMN_FILEID)) != 0
                if hasFileID {
                    fileID = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                var dataLength: Int64 = 0
                let hasDataLength = (fileAttr & UInt32(ATTR_FILE_DATALENGTH)) != 0
                if hasDataLength {
                    dataLength = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                let kind: mode_t
                let size: Int64
                let modified: Date
                let inode: ino_t

                let hasHidden = includeHidden || hasFlags
                let hasSize = objType != 1 || hasDataLength
                if hasDev, hasObjType, hasModTime, hasFileID, hasHidden, hasSize {
                    kind = modeType(for: objType)
                    size = hasDataLength ? dataLength : 0
                    modified = Date(timeIntervalSince1970: Double(modTime.tv_sec) + Double(modTime.tv_nsec) / 1e9)
                    inode = ino_t(fileID)
                } else {
                    var info = stat()
                    guard fstatat(fd, namePtr, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        let code = errno
                        let name = String(cString: namePtr)
                        let fullPath = (dirPath == "/" ? "/" : dirPath + "/") + name
                        if code == ENOENT {
                            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: fullPath])
                        }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: fullPath])
                    }
                    if !includeHidden, (info.st_flags & UInt32(UF_HIDDEN)) != 0 { continue }
                    kind = info.st_mode & S_IFMT
                    dev = info.st_dev
                    inode = info.st_ino
                    size = info.st_size
                    modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
                }

                let name = String(cString: namePtr)
                let relPath = relPrefix.isEmpty ? name : relPrefix + name
                let folderEntry = FolderEntry(path: relPath, isDirectory: kind == S_IFDIR,
                                              size: size, modified: modified, type: kind)
                entries.append(ScannedEntry(name: name, entry: folderEntry, device: dev, inode: inode))
            }
        }

        if needFallback {
            close(fd)
            fd = -1
            return try readDirectoryEntriesFallback(at: dirPath, relPrefix: relPrefix,
                                                    includeHidden: includeHidden, excludes: excludes,
                                                    checkCancelled: checkCancelled)
        }
        return entries
    }

    private static func readDirectoryEntriesFallback(
        at dirPath: String, relPrefix: String, includeHidden: Bool, excludes: ExcludeMatcher,
        checkCancelled: () -> Bool
    ) throws -> [ScannedEntry] {
        guard let dir = opendir(dirPath) else {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: dirPath])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: dirPath])
        }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        var entries: [ScannedEntry] = []
        var counter = 0

        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                let code = errno
                if code == EINTR { continue }
                if code != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: dirPath])
                }
                break
            }
            counter += 1
            if counter & 63 == 0, checkCancelled() { throw CancellationError() }
            let scanned: ScannedEntry? = try withUnsafePointer(to: entry.pointee.d_name) { tuplePtr in
                try tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { namePtr in
                    if isDotOrDotDot(namePtr) { return nil }
                    if !includeHidden, namePtr[0] == 0x2E { return nil }
                    if !excludes.isEmpty, excludes.matches(namePtr) { return nil }
                    var info = stat()
                    guard fstatat(fd, namePtr, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        let code = errno
                        let name = String(cString: namePtr)
                        let fullPath = (dirPath == "/" ? "/" : dirPath + "/") + name
                        if code == ENOENT {
                            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: fullPath])
                        }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: fullPath])
                    }
                    if !includeHidden, (info.st_flags & UInt32(UF_HIDDEN)) != 0 { return nil }
                    let kind = info.st_mode & S_IFMT
                    let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
                    let name = String(cString: namePtr)
                    let relPath = relPrefix.isEmpty ? name : relPrefix + name
                    let folderEntry = FolderEntry(path: relPath, isDirectory: kind == S_IFDIR,
                                                  size: info.st_size, modified: modified, type: kind)
                    return ScannedEntry(name: name, entry: folderEntry, device: info.st_dev, inode: info.st_ino)
                }
            }
            if let scanned { entries.append(scanned) }
        }
        return entries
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

private struct ScannedEntry: Sendable {
    let name: String
    let entry: FolderEntry
    let device: dev_t
    let inode: ino_t
}

private struct ScanDir: Sendable {
    let relPrefix: String
    let fullPath: String
}

private struct DirPair: Sendable {
    let relPrefix: String
    let leftPath: String
    let rightPath: String
}

private struct ContentJob: Sendable {
    let leftPath: String
    let rightPath: String
    let left: FolderEntry
    let right: FolderEntry
    let sameDate: Bool
}

private struct ContentPoolState: Sendable {
    var nextIndex = 0
    var error: Error?
}

private struct SortEntry: @unchecked Sendable {
    let key: CFString
    let item: DiffItem
}

private struct ExcludeMatcher: Sendable {
    private let patterns: [[CChar]]
    private let isLiteral: [Bool]

    init(_ excludes: [String]) {
        patterns = excludes.map { Array($0.utf8CString) }
        isLiteral = excludes.map { !$0.contains { $0 == "*" || $0 == "?" || $0 == "[" || $0 == "\\" } }
    }

    var isEmpty: Bool { patterns.isEmpty }

    func matches(_ namePtr: UnsafePointer<CChar>) -> Bool {
        for index in patterns.indices {
            let matched: Bool = patterns[index].withUnsafeBufferPointer { buf in
                guard let patternPtr = buf.baseAddress else { return false }
                if isLiteral[index] {
                    return strcmp(patternPtr, namePtr) == 0
                }
                return fnmatch(patternPtr, namePtr, 0) == 0
            }
            if matched { return true }
        }
        return false
    }
}

private final class LockedBuckets<T: Sendable>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<[T?]>

    init(count: Int) {
        lock = OSAllocatedUnfairLock(initialState: Array(repeating: nil, count: count))
    }

    func set(_ value: T, at index: Int) {
        lock.withLock { $0[index] = value }
    }

    func all() -> [T] {
        lock.withLock { $0.compactMap { $0 } }
    }
}

private final class WorkCoordinator<Work>: @unchecked Sendable {
    private let cancelledHandler: () -> Bool
    private let callbackLock = OSAllocatedUnfairLock()
    private let condition = NSCondition()
    private var queue: [Work] = []
    private var inFlight = 0
    private var stopped = false
    private var storedError: Error?

    init(isCancelled: @escaping () -> Bool) {
        cancelledHandler = isCancelled
    }

    var firstError: Error? {
        condition.lock()
        let error = storedError
        condition.unlock()
        return error
    }

    func enqueueInitial(_ items: [Work]) {
        condition.lock()
        queue.append(contentsOf: items)
        condition.unlock()
    }

    func pop() -> Work? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty && inFlight > 0 && !stopped {
            condition.wait()
        }
        if stopped || queue.isEmpty {
            condition.broadcast()
            return nil
        }
        inFlight += 1
        return queue.removeLast()
    }

    func finish(added: [Work]) {
        condition.lock()
        inFlight -= 1
        if !stopped && !added.isEmpty {
            queue.append(contentsOf: added)
            if added.count == 1 {
                condition.signal()
            } else {
                condition.broadcast()
            }
        } else if stopped || (queue.isEmpty && inFlight == 0) {
            condition.broadcast()
        }
        condition.unlock()
    }

    func fail(_ error: Error) {
        condition.lock()
        if storedError == nil || error is CancellationError {
            storedError = error
        }
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    func checkCancelled() -> Bool {
        condition.lock()
        let alreadyStopped = stopped
        condition.unlock()
        if alreadyStopped { return true }

        let cancelled = callbackLock.withLock { cancelledHandler() }
        if cancelled {
            condition.lock()
            stopped = true
            if storedError == nil { storedError = CancellationError() }
            condition.broadcast()
            condition.unlock()
        }
        return cancelled
    }
}

/// External file-compare tools, found by where they’re installed.
public enum CompareTool: String, CaseIterable, Codable, Sendable {
    case fileMerge, kaleidoscope, bbedit, vscode, beyondCompare

    public var title: String {
        switch self {
        case .fileMerge: "FileMerge"
        case .kaleidoscope: "Kaleidoscope"
        case .bbedit: "BBEdit"
        case .vscode: "Visual Studio Code"
        case .beyondCompare: "Beyond Compare"
        }
    }

    var candidates: [String] {
        switch self {
        case .fileMerge: ["/usr/bin/opendiff"]
        case .kaleidoscope: ["/usr/local/bin/ksdiff", "/opt/homebrew/bin/ksdiff",
                             "/Applications/Kaleidoscope.app/Contents/MacOS/ksdiff"]
        case .bbedit: ["/usr/local/bin/bbdiff", "/opt/homebrew/bin/bbdiff"]
        case .vscode: ["/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
                       "/usr/local/bin/code", "/opt/homebrew/bin/code"]
        case .beyondCompare: ["/usr/local/bin/bcomp", "/Applications/Beyond Compare.app/Contents/MacOS/bcomp"]
        }
    }

    private struct ExecutableCache {
        var timestamp: UInt64 = 0
        var executables: [CompareTool: String] = [:]
        var loaded = false
    }

    private static let executableCache = OSAllocatedUnfairLock(initialState: ExecutableCache())
    private static let cacheTTL: UInt64 = 5_000_000_000

    private static func resolvedExecutables() -> [CompareTool: String] {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let cached: [CompareTool: String] = executableCache.withLock({ state in
            state.loaded && (now &- state.timestamp) < cacheTTL ? state.executables : nil
        }) {
            return cached
        }
        var found: [CompareTool: String] = [:]
        for tool in allCases {
            if let path = tool.probeExecutable() {
                found[tool] = path
            }
        }
        let snapshot = found
        executableCache.withLock { state in
            state.timestamp = now
            state.executables = snapshot
            state.loaded = true
        }
        return snapshot
    }

    private static func hasXcodeInstalled() -> Bool {
        if access("/Applications/Xcode.app", F_OK) == 0 { return true }
        guard let dir = opendir("/Applications") else { return false }
        defer { closedir(dir) }
        while let entry = readdir(dir) {
            let matched = withUnsafePointer(to: entry.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { ptr in
                    strncmp(ptr, "Xcode", 5) == 0
                }
            }
            if matched { return true }
        }
        return false
    }

    private func probeExecutable() -> String? {
        if self == .fileMerge, !Self.hasXcodeInstalled() { return nil }
        return candidates.first { access($0, X_OK) == 0 }
    }

    /// FileMerge’s `opendiff` is a stub until Xcode is installed, so check for Xcode too.
    public var executable: String? {
        Self.resolvedExecutables()[self]
    }

    /// None in the App Store edition: its sandbox can't start command-line compare tools.
    public static var installed: [CompareTool] {
        if Edition.isAppStore { return [] }
        let executables = resolvedExecutables()
        return allCases.filter { executables[$0] != nil }
    }

    public func command(_ a: URL, _ b: URL) -> ArchiveCommand? {
        guard let executable else { return nil }
        let paths = [PathFormat.posixPath(a), PathFormat.posixPath(b)]
        let arguments = self == .vscode ? ["--diff"] + paths : paths
        return ArchiveCommand(executable: executable, arguments: arguments)
    }
}
