import Foundation
import Testing
@testable import RightClickEntriesCore

struct UndoAnnouncementTests {
    @Test func roundTripsTitlesWithTabsAndAccents() {
        let state = UndoAnnouncement.State(id: UUID(), title: "Rename\t“café” and 2 items")
        #expect(UndoAnnouncement.decode(UndoAnnouncement.encode(state)) == state)
    }

    @Test func nothingToUndoIsEmpty() {
        #expect(UndoAnnouncement.encode(nil) == "")
        #expect(UndoAnnouncement.decode("") == nil)
        #expect(UndoAnnouncement.decode(nil) == nil)
        #expect(UndoAnnouncement.decode("not-a-uuid\tRename") == nil)
        #expect(UndoAnnouncement.decode("\(UUID().uuidString)\t") == nil)
    }

    @Test func adminEntriesRedoBySwappingCommands() throws {
        let entry = JournalEntry(title: "Change ACL of x", steps: [], adminUndo: [["/bin/chmod", "-N", "/x"]],
                                 adminRedo: [["/bin/chmod", "+a#", "0", "user:a allow read", "/x"]])
        let redo = try #require(entry.adminReversal)
        #expect(redo.adminUndo == entry.adminRedo && redo.adminRedo == entry.adminUndo && redo.title == entry.title)
        #expect(redo.adminReversal?.adminUndo == entry.adminUndo)
        #expect(JournalEntry(title: "Old", steps: [], adminUndo: [["/bin/true"]]).adminReversal == nil)
    }
}
