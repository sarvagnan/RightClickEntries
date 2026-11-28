import Foundation
import Testing
@testable import RightClickEntriesCore

struct TransferRecoveryTests {
    @Test func retriesOnlyTheCopyThatFailedAfterKeepBoth() throws {
        let f = try Fixture()
        let first = try f.file("Src/a.txt", "first")
        let second = try f.file("Src/b.txt", "second")
        try f.file("Dest/a.txt", "unrelated")
        let saved = f.root.appending(path: "saved")
        let plan = try Transfer.plan([first, second], into: f.root.appending(path: "Dest"), mode: .copy)
        try f.fm.moveItem(at: second, to: saved)
        let failure = try interrupted { try Transfer.apply(plan) }
        #expect(failure.entry.steps.count == 1)
        #expect(f.read("Dest/a 2.txt") == "first")
        let pending = try #require(failure.transferRetry)
        #expect(pending.items.map(\.source) == [second])

        try f.fm.moveItem(at: saved, to: second)
        let retry = try Transfer.apply(pending)
        #expect(retry.entry.steps.count == 1)
        #expect(f.names(in: "Dest") == ["a 2.txt", "a.txt", "b.txt"])
        #expect(f.read("Dest/a.txt") == "unrelated")
        #expect(f.read("Dest/b.txt") == "second")
    }

    @Test func retriesOnlySourceRemovalForAPublishedCrossVolumeMove() throws {
        let f = try Fixture()
        let source = try f.file("Src/a.txt", "incoming")
        try f.file("Dest/a.txt", "unrelated")
        let dest = f.root.appending(path: "Dest")
        let output = dest.appending(path: "a 2.txt")
        let files = TransferFaults(source: source, output: output)
        let plan = try Transfer.plan([source], into: dest, mode: .move)
        let failure = try interrupted { try applyAcrossVolumes(plan, with: files) }
        #expect(files.sawPublishedCopy)
        #expect(failure.entry.steps.count == 1)
        #expect(f.read("Dest/a 2.txt") == "incoming" && f.read("Src/a.txt") == "incoming")

        let repeated = try interrupted { try applyAcrossVolumes(try #require(failure.transferRetry), with: files) }
        #expect(repeated.entry.steps.isEmpty)
        #expect(f.names(in: "Dest") == ["a 2.txt", "a.txt"])
        files.denyRemoval = false
        let retry = try applyAcrossVolumes(try #require(repeated.transferRetry), with: files)
        #expect(retry.entry.steps.count == 1)
        #expect(f.names(in: "Dest") == ["a 2.txt", "a.txt"])
        #expect(f.read("Dest/a.txt") == "unrelated" && !f.exists("Src/a.txt"))

        var journal = Journal()
        journal.append(failure.entry)
        journal.append(retry.entry)
        #expect(journal.entries.count == 1)
        #expect(Undo.undo(retry.entry, fileManager: files).isEmpty)
        #expect(f.read("Src/a.txt") == "incoming")
        #expect(f.names(in: "Dest") == ["a.txt"])
    }

    @Test(arguments: ["Src", "Dest"])
    func preservesReplacementAndRecoveryCopyOnRetryAndUndo(replaced: String) throws {
        let f = try Fixture()
        let source = try f.file("Src/a.txt", "incoming")
        let dest = try f.folder("Dest")
        let output = dest.appending(path: "a.txt")
        let files = TransferFaults(source: source, output: output)
        let plan = try Transfer.plan([source], into: dest, mode: .move)
        let failure = try interrupted { try applyAcrossVolumes(plan, with: files) }

        let original = f.root.appending(path: "\(replaced)/a.txt")
        try f.fm.moveItem(at: original, to: f.root.appending(path: "saved"))
        try f.file("\(replaced)/a.txt", "replacement")
        files.denyRemoval = false
        let blocked = try interrupted { try applyAcrossVolumes(try #require(failure.transferRetry), with: files) }
        #expect(blocked.entry.steps.isEmpty)
        #expect(files.removals == 1)
        #expect(!Undo.undo(failure.entry, fileManager: files).isEmpty)
        #expect(f.read("\(replaced)/a.txt") == "replacement")
        #expect(f.read("saved") == "incoming")
        #expect(f.names(in: "Dest") == ["a.txt"])
    }

    @Test func undoCanRemoveThePublishedCopyWhenTheSourceIsIntact() throws {
        let f = try Fixture()
        let source = try f.file("Src/a.txt", "incoming")
        let dest = try f.folder("Dest")
        let files = TransferFaults(source: source, output: dest.appending(path: "a.txt"))
        let plan = try Transfer.plan([source], into: dest, mode: .move)
        let failure = try interrupted { try applyAcrossVolumes(plan, with: files) }

        let reversal = Undo.reverse(failure.entry, fileManager: files)
        #expect(reversal.failures.isEmpty)
        #expect(f.read("Src/a.txt") == "incoming" && f.names(in: "Dest").isEmpty)
        let redo = try #require(reversal.redo)
        #expect(Undo.reverse(redo, fileManager: files).failures.isEmpty)
        #expect(f.read("Dest/a.txt") == "incoming")
    }

    @Test func aPartlyRemovedSourceKeepsItsCompleteRecoveryCopy() throws {
        let f = try Fixture()
        let source = try f.folder("Src/Folder")
        try f.file("Src/Folder/a.txt", "removed")
        try f.file("Src/Folder/b.txt", "survives")
        let dest = try f.folder("Dest")
        let output = dest.appending(path: "Folder")
        let files = TransferFaults(source: source, output: output)
        files.removeFirst = source.appending(path: "a.txt")
        let plan = try Transfer.plan([source], into: dest, mode: .move)
        let failure = try interrupted { try applyAcrossVolumes(plan, with: files) }
        #expect(failure.entry.steps.count == 1)
        #expect(f.names(in: "Src/Folder") == ["b.txt"])
        #expect(f.names(in: "Dest/Folder") == ["a.txt", "b.txt"])

        #expect(!Undo.undo(failure.entry, fileManager: files).isEmpty)
        #expect(f.read("Dest/Folder/a.txt") == "removed")
        files.denyRemoval = false
        let retry = try applyAcrossVolumes(try #require(failure.transferRetry), with: files)
        #expect(f.names(in: "Dest") == ["Folder"] && !f.exists("Src/Folder"))
        #expect(Undo.undo(retry.entry, fileManager: files).isEmpty)
        #expect(f.read("Src/Folder/a.txt") == "removed" && f.read("Src/Folder/b.txt") == "survives")
    }

    @Test func cancellingAfterPublicationPreservesThePendingMove() throws {
        let f = try Fixture()
        let source = try f.file("Src/a.txt", "incoming")
        let dest = try f.folder("Dest")
        let output = dest.appending(path: "a.txt")
        let files = TransferFaults(source: source, output: output)
        let plan = try Transfer.plan([source], into: dest, mode: .move)
        let failure = try interrupted {
            try Transfer.apply(plan, fileManager: files, isCancelled: {
                FileManager.default.fileExists(atPath: PathFormat.posixPath(output))
            }, sameVolume: { _, _ in false })
        }
        #expect(failure.underlying is CancellationError)
        #expect(failure.entry.steps.count == 1)
        #expect(files.removals == 0)
        #expect(f.read("Dest/a.txt") == "incoming" && f.read("Src/a.txt") == "incoming")
        let pending = try #require(failure.transferRetry)
        #expect(Transfer.totalBytes(pending) == 0)
        files.denyRemoval = false
        _ = try applyAcrossVolumes(pending, with: files)
        #expect(f.names(in: "Dest") == ["a.txt"] && !f.exists("Src/a.txt"))
    }

    @Test func retryOfAMergedCopyDoesNotRepeatCompletedChildren() throws {
        let f = try Fixture()
        let source = try f.folder("Src/Folder")
        try f.file("Src/Folder/a.txt", "first")
        try f.file("Src/Folder/b.txt", "second")
        try f.file("Dest/Folder/a.txt", "unrelated")
        let dest = f.root.appending(path: "Dest")
        let firstOutput = dest.appending(path: "Folder/a 2.txt")
        var plan = try Transfer.plan([source], into: dest, mode: .copy)
        plan.items[0].choice = .merge
        plan.nestedChoice = .keepBoth
        let failure = try interrupted {
            try Transfer.apply(plan, isCancelled: {
                FileManager.default.fileExists(atPath: PathFormat.posixPath(firstOutput))
            })
        }
        #expect(failure.underlying is CancellationError && failure.entry.steps.count == 1)
        #expect(f.names(in: "Dest/Folder") == ["a 2.txt", "a.txt"])
        _ = try Transfer.apply(try #require(failure.transferRetry))
        #expect(f.names(in: "Dest/Folder") == ["a 2.txt", "a.txt", "b.txt"])
        #expect(f.read("Dest/Folder/a.txt") == "unrelated")
        #expect(f.read("Dest/Folder/b.txt") == "second")
    }

    @Test func retryRechecksAnUnresolvedReplaceChoice() throws {
        let f = try Fixture()
        let first = try f.file("Src/a.txt", "first")
        let second = try f.file("Src/b.txt", "second")
        let old = try f.file("Dest/b.txt", "approved for replacement")
        let dest = f.root.appending(path: "Dest")
        let saved = f.root.appending(path: "saved")
        var plan = try Transfer.plan([first, second], into: dest, mode: .copy)
        plan.items[1].choice = .replace
        try f.fm.moveItem(at: second, to: saved)
        let failure = try interrupted { try Transfer.apply(plan) }
        #expect(failure.entry.steps.count == 1)

        try f.fm.moveItem(at: saved, to: second)
        try f.fm.moveItem(at: old, to: saved)
        try f.file("Dest/b.txt", "replacement")
        let blocked = try interrupted { try Transfer.apply(try #require(failure.transferRetry)) }
        #expect(blocked.underlying is TransferError && blocked.entry.steps.isEmpty)
        #expect(f.read("Dest/b.txt") == "replacement")
        #expect(f.names(in: "Dest") == ["a.txt", "b.txt"])
    }

    @Test func retryAndUndoLeaveALateReplacementAloneAfterTrash() throws {
        let f = try Fixture()
        let source = try f.file("Src/a.txt", "incoming")
        let output = try f.file("Dest/a.txt", "approved for replacement")
        let saved = f.root.appending(path: "saved")
        let files = TransferFaults(source: source, output: output)
        files.lateReplacement = Data("late replacement".utf8)
        var plan = try Transfer.plan([source], into: output.deletingLastPathComponent(), mode: .copy)
        plan.items[0].choice = .replace
        let failure = try interrupted { try Transfer.apply(plan, fileManager: files) }
        #expect(failure.entry.steps.count == 1)
        #expect(f.read("Dest/a.txt") == "late replacement")

        let pending = try #require(failure.transferRetry)
        let blocked = try interrupted { try Transfer.apply(pending, fileManager: files) }
        #expect(blocked.entry.steps.isEmpty)
        var journal = Journal()
        journal.append(failure.entry)
        let undo = Undo.reverse(failure.entry, fileManager: files)
        let unresolved = undo.failures.compactMap(\.recoveryStep)
        #expect(unresolved == failure.entry.steps)
        journal.retainSteps(Set(unresolved), in: failure.entry.id)
        #expect(journal.entries.first?.steps == failure.entry.steps)
        #expect(f.read("Dest/a.txt") == "late replacement")
        #expect(f.names(in: "Dest") == ["a.txt"])

        try f.fm.moveItem(at: output, to: saved)
        let retry = try Transfer.apply(try #require(blocked.transferRetry), fileManager: files)
        #expect(f.read("Dest/a.txt") == "incoming")
        #expect(f.read("saved") == "late replacement")
        #expect(Undo.undo(retry.entry, fileManager: files).isEmpty)
        #expect(Undo.undo(failure.entry, fileManager: files).isEmpty)
        #expect(f.read("Dest/a.txt") == "approved for replacement")
    }

    private func applyAcrossVolumes(_ plan: TransferPlan, with files: TransferFaults) throws -> Transfer.Result {
        try Transfer.apply(plan, fileManager: files, sameVolume: { _, _ in false })
    }

    private func interrupted(_ apply: () throws -> Transfer.Result) throws -> PartialFailure {
        do {
            _ = try apply()
            Issue.record("Expected the transfer to be interrupted")
            throw POSIXError(.EIO)
        } catch let failure as PartialFailure {
            return failure
        }
    }
}

/// Source deletion is the only injected failure. Trash is redirected to the disposable tree.
private final class TransferFaults: FileManager, @unchecked Sendable {
    let source: URL
    let output: URL
    var denyRemoval = true
    var removeFirst: URL?
    var lateReplacement: Data?
    var sawPublishedCopy = false
    var removals = 0

    init(source: URL, output: URL) {
        self.source = source
        self.output = output
    }

    override func removeItem(at url: URL) throws {
        if PathFormat.posixPath(url) == PathFormat.posixPath(source) {
            removals += 1
            sawPublishedCopy = fileExists(atPath: PathFormat.posixPath(output))
            if denyRemoval {
                if let removeFirst { try super.removeItem(at: removeFirst) }
                throw POSIXError(.EACCES)
            }
        }
        try super.removeItem(at: url)
    }

    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        let trash = url.deletingLastPathComponent().appending(path: ".test-trash-\(UUID().uuidString)")
        try moveItem(at: url, to: trash)
        resultingItemURL?.pointee = trash as NSURL
        if PathFormat.posixPath(url) == PathFormat.posixPath(output), let lateReplacement {
            self.lateReplacement = nil
            try lateReplacement.write(to: url, options: .withoutOverwriting)
        }
    }
}
