// Run with python3 scripts/fixtures/run-rename-stop.py.
import Foundation
import RightClickEntriesCore
import SwiftUI

extension RenameStopFixture {
    static func verifyStepMenu(root: URL, app: AppModel) async throws {
        let window = try await open(root.appending(path: "steps"), with: app)
        let model = window.view.model
        app.keyWindowID = window.id
        defer { app.keyWindowID = nil }

        func registered() -> [WindowMenu.Item] {
            _ = window.render()
            return app.keyWindowMenu!.items
        }

        func verifyFocusSwitch<Value: Equatable>(
            _ kind: EditableRule.Kind, submenu: String, choice: String,
            key: WritableKeyPath<EditableRule, Value>, value: Value
        ) -> (rules: [EditableRule], action: @MainActor () -> Void) {
            let rules = (0..<4).map { _ in EditableRule(kind: kind) }
            model.rules = rules
            // The UUID assignments are the selection events sent by StepRow.
            model.selectedStep = rules[1].id
            let first = registered()
            let firstChoice = item(choice, in: item(submenu, in: first).children!)
            precondition(firstChoice.checked == false)
            precondition(item("Move Step Up", in: first).enabled && item("Move Step Down", in: first).enabled)

            model.selectedStep = rules[2].id
            let retained = registered()
            precondition(first == menu && first == retained, "The two middle steps must have equal menu snapshots")
            let action = item(choice, in: item(submenu, in: retained).children!).action!
            action()
            var expected = rules
            expected[2][keyPath: key] = value
            precondition(model.rules == expected, "\(submenu) should edit only the newly focused step")

            let updated = item(submenu, in: registered())
            precondition(updated.enabled && updated.children!.filter { $0.checked == true }.map(\.title) == [choice])

            model.rules = rules
            model.selectedStep = rules[1].id
            action()
            expected = rules
            expected[1][keyPath: key] = value
            precondition(model.rules == expected, "\(submenu) should follow focus back to the previous step")

            model.rules = rules
            model.selectedStep = rules[2].id
            return (rules, action)
        }

        _ = verifyFocusSwitch(.changeCase, submenu: "Case", choice: "UPPERCASE", key: \.textCase, value: .upper)
        _ = verifyFocusSwitch(.date, submenu: "Date From", choice: "Date Modified", key: \.dateSource, value: .modified)
        let (rules, start) = verifyFocusSwitch(.sequence, submenu: "Position", choice: "Start", key: \.position, value: .start)

        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let items = registered()
        let moveUp = item("Move Step Up", in: items)
        let moveDown = item("Move Step Down", in: items)
        precondition(moveUp.key?.character == KeyEquivalent.upArrow.character && moveUp.modifiers == [.command, .option])
        precondition(moveDown.key?.character == KeyEquivalent.downArrow.character && moveDown.modifiers == [.command, .option])
        precondition(item("Rename", in: items).key?.character == KeyEquivalent.return.character)

        undo.beginUndoGrouping()
        moveDown.action!()
        undo.endUndoGrouping()
        let moved = [rules[0], rules[1], rules[3], rules[2]]
        precondition(model.rules == moved && model.selectedStep == rules[2].id && undo.undoActionName == "Move Step")
        undo.undo()
        precondition(model.rules == rules)
        undo.redo()
        precondition(model.rules == moved)

        try await until { !model.isPreviewPending }
        start()
        var expected = moved
        expected[3].position = .start
        precondition(model.rules == expected && undo.undoActionName == "Move Step")
        precondition(model.isPreviewPending && model.planForRename == nil)
        try await until { model.planForRename != nil }
        let destinations = Set(model.planForRename!.changes.map { $0.destination.lastPathComponent })
        precondition(destinations == ["01 old-1 01 01 01.txt", "02 old-2 02 02 02.txt"])

        undo.beginUndoGrouping()
        item("Remove Step", in: registered()).action!()
        undo.endUndoGrouping()
        precondition(model.rules == Array(moved.dropLast()) && model.selectedStep == nil && undo.undoActionName == "Remove Step")
        undo.undo()
        precondition(model.rules == expected)
        undo.redo()
        precondition(model.rules == Array(moved.dropLast()))
        start()
        var remaining = Array(moved.dropLast())
        remaining[2].position = .start
        precondition(model.rules == remaining, "Removing the focused step should leave the last step as the target")

        model.undoManager = nil
        model.rules = moved
        model.selectedStep = rules[2].id
        model.removeStep(rules[0].id)
        start()
        precondition(model.rules == Array(expected.dropFirst()), "Removing an earlier step should preserve the target UUID")

        model.rules[2].kind = .trim
        let incompatible = model.rules
        start()
        precondition(model.rules == incompatible && !item("Position", in: registered()).enabled)

        model.rules = moved
        model.renameJobID = UUID()
        let locked = registered()
        precondition(!item("Position", in: locked).enabled && item("Stop Renaming", in: locked).enabled)
        start()
        precondition(model.rules == moved, "A retained option should be inert during an active rename")
        model.renameJobID = nil

        model.rules = []
        let empty = item("Position", in: registered())
        precondition(!empty.enabled && empty.children!.allSatisfy { $0.checked == false })
        start()
        precondition(model.rules.isEmpty, "A retained option needs a current applicable step")
        print("Batch Rename step menus passed for equal snapshots, stale actions, move, removal, Undo, and preview")
    }

    private static func item(_ title: String, in items: [WindowMenu.Item]) -> WindowMenu.Item {
        guard let item = items.first(where: { $0.title == title }) else { fatalError("Missing menu item \(title)") }
        return item
    }
}
