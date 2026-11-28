import Foundation
import Testing
@testable import RightClickEntriesCore

struct TransferPlanningTests {
    @Test func planningChecksForStopBetweenSources() throws {
        let f = try Fixture()
        let file = try f.file("first")
        let parent = try f.folder("Parent")
        let destination = try f.folder("Parent/Child")
        var checks = 0
        #expect(throws: CancellationError.self) {
            try Transfer.plan([file, parent], into: destination, mode: .copy, isCancelled: {
                checks += 1
                return checks >= 3
            })
        }
    }

    @Test func estimateVisitsOnlyTheBranchesAMergeWillCopy() throws {
        let f = try Fixture()
        let skipped = try f.folder("Src/Skipped")
        let older = try f.folder("Src/Older")
        let merging = try f.folder("Src/Merging")
        let nestedMerge = try f.folder("Src/Merging/Both")
        _ = try f.folder("Src/Merging/Both/Skipped")
        let copied = try f.folder("Src/Merging/Both/Incoming")
        try f.file("Src/Merging/Both/Incoming/nested/file", "copied")
        try f.file("Dest/Skipped")
        try f.file("Dest/Older")
        try f.file("Dest/Merging/Both/Skipped")
        try FileAttributes.setDates(.init(modified: Date(timeIntervalSince1970: 60)), on: [older])

        let destination = f.root.appending(path: "Dest")
        var plan = try Transfer.plan([skipped, older, merging], into: destination, mode: .copy)
        plan.items[0].choice = .skip
        plan.items[1].choice = .replaceIfNewer
        plan.items[2].choice = .merge
        plan.nestedChoice = .skip

        let files = TransferEstimationFiles()
        var checks = 0
        let measure = {
            try Transfer.estimateCopyBytes(plan, fileManager: files) {
                checks += 1
                return false
            }
        }
        #expect(try measure() == Transfer.totalBytes([copied]))
        #expect(files.listed == [merging, nestedMerge].map(PathFormat.posixPath))
        let checksWithoutDescendants = checks
        for index in 0..<12 {
            try f.file("Src/Skipped/nested/file-\(index)")
            try f.file("Src/Older/nested/file-\(index)")
            try f.file("Src/Merging/Both/Skipped/nested/file-\(index)")
        }
        try FileAttributes.setDates(.init(modified: Date(timeIntervalSince1970: 60)), on: [older])
        checks = 0
        files.listed.removeAll()
        #expect(try measure() == Transfer.totalBytes([copied]))
        #expect(files.listed == [merging, nestedMerge].map(PathFormat.posixPath))
        #expect(checks == checksWithoutDescendants)
        let result = try Transfer.apply(plan)
        #expect(result.skipped == 3)
        #expect(f.read("Dest/Merging/Both/Incoming/nested/file") == "copied")
    }

    @Test func sameVolumeMoveDoesNotEnumerateTheSource() throws {
        let f = try Fixture()
        let source = try f.folder("Src/Move")
        try f.file("Src/Move/nested/deeper/file")
        let destination = try f.folder("Dest")
        let plan = try Transfer.plan([source], into: destination, mode: .move)

        var checks = 0
        let measure = {
            try Transfer.estimateCopyBytes(plan) {
                checks += 1
                return false
            }
        }
        #expect(try measure() == 0)
        let checksBeforeMoreDescendants = checks
        for index in 0..<12 { try f.file("Src/Move/nested/deeper/file-\(index)") }
        checks = 0
        #expect(try measure() == 0)
        #expect(checks == checksBeforeMoreDescendants)
        let result = try Transfer.apply(plan)
        #expect(result.entry.steps.count == 1)
        #expect(f.exists("Dest/Move/nested/deeper/file") && !f.exists("Src/Move"))
    }

    @Test func estimateChecksForStopInsideTheCurrentDirectory() throws {
        let f = try Fixture()
        let first = try f.folder("Src/First")
        let second = try f.folder("Src/Second")
        for index in 0..<12 { try f.file("Src/First/nested/file-\(index)") }
        try f.file("Src/Second/nested/file")
        _ = try f.folder("Dest/Second")
        var plan = try Transfer.plan([first, second], into: f.root.appending(path: "Dest"), mode: .copy)
        plan.items[1].choice = .merge
        let files = TransferEstimationFiles()
        var checks = 0
        #expect(throws: CancellationError.self) {
            try Transfer.estimateCopyBytes(plan, fileManager: files) {
                checks += 1
                return checks >= 8
            }
        }
        #expect(files.listed.isEmpty)
        #expect(f.names(in: "Dest") == ["Second"])
    }

    @Test func failedEstimateLeavesApplyToReportAnOrderedPartialFailure() throws {
        let f = try Fixture()
        let first = try f.file("Src/first")
        let merging = try f.folder("Src/Merging")
        try f.file("Src/Merging/file")
        _ = try f.folder("Dest/Merging")
        var plan = try Transfer.plan([first, merging], into: f.root.appending(path: "Dest"), mode: .copy)
        plan.items[1].choice = .merge
        let files = TransferEstimationFiles()
        files.denyListing = PathFormat.posixPath(merging)
        #expect(try Transfer.estimateCopyBytes(plan, fileManager: files) == nil)
        #expect(!f.exists("Dest/first"))
        do {
            _ = try Transfer.apply(plan, fileManager: files)
            Issue.record("Expected the merge to fail")
        } catch let failure as PartialFailure {
            #expect(failure.underlying as? POSIXError == POSIXError(.EACCES))
            #expect(failure.entry.steps.count == 1)
            #expect(failure.transferRetry?.items.map { PathFormat.posixPath($0.source) } == [PathFormat.posixPath(merging)])
        }
        #expect(f.read("Dest/first") == "x")
    }
}

private final class TransferEstimationFiles: FileManager, @unchecked Sendable {
    var listed: [String] = []
    var denyListing: String?

    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                      options mask: DirectoryEnumerationOptions) throws -> [URL] {
        let path = PathFormat.posixPath(url)
        listed.append(path)
        if path == denyListing { throw POSIXError(.EACCES) }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}
