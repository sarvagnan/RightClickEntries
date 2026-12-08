import Foundation
import RightClickEntriesCore
import Testing

struct EditorListTests {
    private let known = ["/A/TextEdit.app", "/A/Code.app"]
    private let other = "/A/Script Editor.app"

    private func exists(_ path: String) -> Bool { path.hasPrefix("/A/") }
    private func menu(_ list: EditorList) -> [String] { list.menuPaths(known: known, exists: exists) }

    @Test func startsAsTheKnownEditorsAllOn() {
        #expect(menu(EditorList()) == known)
        let allOn = EditorList().shown(known: known, exists: exists).allSatisfy(\.isOn)
        #expect(allOn)
    }

    @Test func offHidesFromTheMenuButKeepsTheRow() {
        var list = EditorList()
        list.setOn(false, for: known[0], known: known, exists: exists)
        #expect(menu(list) == [known[1]])
        #expect(list.shown(known: known, exists: exists).map(\.path) == known)
    }

    @Test func addedAppsGoLastAndOn() {
        var list = EditorList()
        list.add(other, known: known, exists: exists)
        #expect(menu(list) == known + [other])
    }

    @Test func addingAListedAppTurnsItOn() {
        var list = EditorList()
        list.setOn(false, for: known[1], known: known, exists: exists)
        list.add(known[1], known: known, exists: exists)
        #expect(menu(list) == known)
        #expect(list.shown(known: known, exists: exists).count == 2)
    }

    @Test func movesBeforeATargetOrToTheEnd() {
        var list = EditorList()
        list.add(other, known: known, exists: exists)
        list.move(other, before: known[0], known: known, exists: exists)
        #expect(menu(list) == [other] + known)
        list.move(other, before: nil, known: known, exists: exists)
        #expect(menu(list) == known + [other])
        list.move(known[0], before: known[0], known: known, exists: exists)
        #expect(menu(list) == known + [other])
    }

    @Test func removedKnownEditorsStayRemovedUntilAdded() {
        var list = EditorList()
        list.remove(known[0], known: known, exists: exists)
        #expect(menu(list) == [known[1]])
        list.add(known[0], known: known, exists: exists)
        #expect(menu(list) == [known[1], known[0]])
    }

    @Test func aKnownEditorInstalledLaterJoinsTheEnd() {
        var list = EditorList()
        list.add(other, known: [known[0]], exists: exists)
        #expect(list.menuPaths(known: known, exists: exists) == [known[0], other, known[1]])
    }

    @Test func anAppThatsGoneKeepsItsPlaceForWhenItsBack() {
        var installed: Set = [known[0], known[1], other]
        var list = EditorList()
        list.add(other, known: known, exists: { installed.contains($0) })
        list.move(other, before: known[0], known: known, exists: { installed.contains($0) })
        installed.remove(other)
        #expect(list.menuPaths(known: known, exists: { installed.contains($0) }) == known)
        list.setOn(false, for: known[1], known: known, exists: { installed.contains($0) })
        installed.insert(other)
        #expect(list.menuPaths(known: known, exists: { installed.contains($0) }) == [other, known[0]])
    }

    @Test func survivesEncoding() throws {
        var list = EditorList()
        list.add(other, known: known, exists: exists)
        list.remove(known[1], known: known, exists: exists)
        let data = try JSONEncoder().encode(list)
        let decoded = try JSONDecoder().decode(EditorList.self, from: data)
        #expect(decoded == list)
    }
}
