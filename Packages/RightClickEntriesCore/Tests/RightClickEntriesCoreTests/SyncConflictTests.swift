import Foundation
import Testing
@testable import RightClickEntriesCore

struct SyncConflictTests {
    enum Change: CaseIterable {
        case missingSource, replacedTarget, editedTarget, newTarget, staleRemoval
        case editedDescendant, newDescendant, missingDestinationParent
        case sourceChangesDuringCopy, destinationChangesDuringCopy
    }

    @Test(arguments: Change.allCases, [true, false])
    func conflictPreservesUnreviewedFiles(change: Change, leftToRight: Bool) throws {
        let fixture = try Fixture()
        let left = try fixture.folder("Left")
        let right = try fixture.folder("Right")
        let source = left.appending(path: "z")
        let target = right.appending(path: "z")
        try fixture.file("Left/a", "earlier copy")
        switch change {
        case .staleRemoval:
            try fixture.file("Right/z", "original")
        case .editedDescendant, .newDescendant:
            try fixture.file("Right/z/nested/.DS_Store", "original")
        case .missingDestinationParent:
            try fixture.file("Left/shared/new", "source")
            _ = try fixture.folder("Right/shared")
        case .newTarget, .sourceChangesDuringCopy:
            try fixture.file("Left/z", "source")
        default:
            try fixture.file("Left/z", "source")
            try fixture.file("Right/z", "original")
        }
        let (compareLeft, compareRight) = leftToRight ? (left, right) : (right, left)
        let actions = FolderCompare.plan(try FolderCompare.diff(left: compareLeft, right: compareRight),
                                         direction: leftToRight ? .mirrorLeftToRight : .mirrorRightToLeft)
        let manager = LocalSyncFileManager(trash: try fixture.folder("Trash"))
        var preservedPath = "Right/z"
        var preserved: String? = "unreviewed"
        switch change {
        case .missingSource:
            try manager.removeItem(at: source)
            preserved = "original"
        case .replacedTarget:
            try manager.moveItem(at: target, to: fixture.root.appending(path: "old"))
            try fixture.file("Right/z", "unreviewed")
        case .editedTarget, .newTarget:
            try fixture.file("Right/z", "unreviewed")
        case .staleRemoval:
            try fixture.file("Left/z", "keep both")
            preserved = "original"
        case .editedDescendant, .newDescendant:
            preservedPath = change == .editedDescendant ? "Right/z/nested/.DS_Store" : "Right/z/nested/new"
            try fixture.file(preservedPath, "unreviewed")
        case .missingDestinationParent:
            try manager.removeItem(at: right.appending(path: "shared"))
            preservedPath = "Right/shared"
            preserved = nil
        case .sourceChangesDuringCopy:
            manager.beforeCopy = { url in
                if url.lastPathComponent == "z" { try Data("changed source".utf8).write(to: url) }
            }
            preserved = nil
        case .destinationChangesDuringCopy:
            manager.beforeCopy = { url in
                if url.lastPathComponent == "z" { try Data("unreviewed".utf8).write(to: target) }
            }
        }

        let failure: PartialFailure
        do {
            _ = try FolderCompare.apply(actions, left: compareLeft, right: compareRight, fileManager: manager)
            Issue.record("The stale action ran without reporting a conflict")
            if let preserved { #expect(fixture.read(preservedPath) == preserved) }
            else { #expect(!fixture.exists(preservedPath)) }
            return
        } catch let partial as PartialFailure {
            failure = partial
        }
        let conflict = try #require(failure.underlying as? FolderCompare.Conflict)
        #expect(conflict.path == (change == .missingDestinationParent ? "shared/new" : "z"))
        #expect(failure.message.contains("changed since"))
        if let preserved { #expect(fixture.read(preservedPath) == preserved) }
        else { #expect(!fixture.exists(preservedPath)) }
        #expect(fixture.read("Right/a") == "earlier copy")
        #expect(Undo.undo(failure.entry, fileManager: manager).isEmpty)
        #expect(!fixture.exists("Right/a"))
    }

    @Test func currentMirrorAndUndo() throws {
        let fixture = try Fixture()
        let left = try fixture.folder("Left")
        let right = try fixture.folder("Right")
        try fixture.file("Left/replace", "incoming")
        try fixture.file("Right/replace", "old")
        try fixture.file("Left/add/child", "new")
        try fixture.file("Right/remove/child", "extra")
        let actions = FolderCompare.plan(try FolderCompare.diff(left: left, right: right), direction: .mirrorLeftToRight)
        let manager = LocalSyncFileManager(trash: try fixture.folder("Trash"))
        let entry = try FolderCompare.apply(actions, left: left, right: right, fileManager: manager)
        #expect(fixture.read("Right/replace") == "incoming")
        #expect(fixture.read("Right/add/child") == "new")
        #expect(!fixture.exists("Right/remove"))
        #expect(Undo.undo(entry, fileManager: manager).isEmpty)
        #expect(fixture.read("Right/replace") == "old")
        #expect(fixture.read("Right/remove/child") == "extra")
        #expect(!fixture.exists("Right/add"))
    }
}

private final class LocalSyncFileManager: FileManager, @unchecked Sendable {
    let trash: URL
    var beforeCopy: ((URL) throws -> Void)?

    init(trash: URL) {
        self.trash = trash
        super.init()
    }

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        try beforeCopy?(srcURL)
        try super.copyItem(at: srcURL, to: dstURL)
    }

    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        let item = trash.appending(component: UUID().uuidString)
        try moveItem(at: url, to: item)
        resultingItemURL?.pointee = item as NSURL
    }
}
