import AppKit
import RightClickEntriesCore
import XCTest

/// How long the app's main thread is busy while someone types or clicks in its bigger windows.
/// Each scenario is bracketed with Measure's begin and end notifications; the app logs its busy
/// time (diagnostics/measure.txt, "measure scenario …"). Runs only on request:
/// `RIGHTCLICKENTRIES_PERF=1 scripts/vm-check.sh <dir>` (Developer ID edition: the App Store
/// edition would ask for folder access first). The guest script makes the big fixtures.
@MainActor
final class PerformanceTests: XCTestCase, FinderDriving {
    static let perf = "/Users/Shared/RightClickEntriesPerf"
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FT_PERF"] == "1", "Busy-time scenarios run only on request")
        continueAfterFailure = false
        if !hostIsRunning {
            host.launchArguments = ["-RightClickEntries.openSection", "none"]
            host.launch()
        }
    }

    override func tearDown() async throws {
        host.typeKey(.escape, modifierFlags: [])
        // Close whatever the scenario opened, without saving anything.
        for _ in 0..<3 where host.windows.count > 0 {
            host.windows.firstMatch.typeKey("w", modifierFlags: .command)
            let discard = host.buttons.matching(NSPredicate(format: "title BEGINSWITH 'Discard' OR title BEGINSWITH 'Close'")).firstMatch
            if discard.waitForExistence(timeout: 1) { discard.click() }
        }
    }

    // MARK: Scenarios

    /// Typing a rule's name in the Finder Menu editor.
    func testP01_menuEditorTyping() throws {
        let main = openMain("menu")
        let name = main.descendants(matching: .any)["rule-name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.click()
        name.typeKey(.rightArrow, modifierFlags: .command)
        measure("menu editor: type 20 characters in a rule name") { name.typeText("abcdefghijklmnopqrst") }
        // Put the name back.
        for _ in 0..<20 { name.typeKey(.delete, modifierFlags: []) }
    }

    /// Ticking rows in Compare Folders with 2,000 differences.
    func testP02_compareFoldersClicks() throws {
        open(.compareFolders, ["\(Self.perf)/SyncL", "\(Self.perf)/SyncR"])
        let sync = host.windows.firstMatch
        let apply = sync.buttons["sync-apply"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: apply)], timeout: 60), .completed)
        let boxes = sync.tables.firstMatch.checkBoxes
        XCTAssertTrue(boxes.firstMatch.waitForExistence(timeout: 10))
        measure("compare folders (2,000 differences): untick and tick 5 rows") {
            for i in 0..<5 { boxes.element(boundBy: i).click() }
            for i in 0..<5 { boxes.element(boundBy: i).click() }
        }
        measure("compare folders (2,000 differences): select 10 rows with the arrow keys") {
            sync.tables.firstMatch.tableRows.element(boundBy: 0).click()
            for _ in 0..<9 { sync.typeKey(.downArrow, modifierFlags: []) }
        }
    }

    /// Clicking rows and changing a choice in Copy To with 300 conflicts.
    func testP03_copyConflicts() throws {
        open(.copyTo(folder: "\(Self.perf)/Dest"), (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" })
        let window = host.windows.firstMatch
        let table = window.tables.firstMatch
        XCTAssertTrue(table.tableRows.firstMatch.waitForExistence(timeout: 30))
        measure("copy to (300 conflicts): select 10 rows with the arrow keys") {
            table.tableRows.element(boundBy: 0).click()
            for _ in 0..<9 { window.typeKey(.downArrow, modifierFlags: []) }
        }
        measure("copy to (300 conflicts): change one row's action") {
            let picker = table.popUpButtons.element(boundBy: 0)
            picker.click()
            host.menuItems["Skip"].firstMatch.click()
        }
    }

    /// Ticking boxes and typing in Permissions for 300 files.
    func testP04_permissions() throws {
        open(.editPermissions, (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" })
        let window = host.windows.firstMatch
        let octal = window.textFields["octal"]
        XCTAssertTrue(octal.waitForExistence(timeout: 30))
        let boxes = window.checkBoxes
        measure("permissions (300 files): tick and untick 3 boxes") {
            for i in 0..<3 { boxes.element(boundBy: i).click() }
            for i in 0..<3 { boxes.element(boundBy: i).click() }
        }
        octal.click()
        octal.typeKey("a", modifierFlags: .command)
        measure("permissions (300 files): type an octal mode") { octal.typeText("755") }
    }

    /// Moving through Show Sizes for a folder of 2,030 items.
    func testP05_showSizes() throws {
        open(.showSizes, ["\(Self.perf)/Sizes"])
        let window = host.windows.firstMatch
        let list = window.descendants(matching: .any)["size-list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 60))
        sleep(2)
        measure("show sizes (2,030 items): select 10 rows with the arrow keys") {
            list.click()
            for _ in 0..<10 { window.typeKey(.downArrow, modifierFlags: []) }
        }
        measure("show sizes (2,030 items): extend the selection by 10 rows") {
            for _ in 0..<10 { window.typeKey(.downArrow, modifierFlags: .shift) }
        }
    }

    /// Typing a find rule in Batch Rename for 300 files.
    func testP06_batchRenameTyping() throws {
        open(.rename, (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" })
        let window = host.windows.firstMatch
        let find = window.descendants(matching: .any)["rule-find"].firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 30))
        find.click()
        measure("batch rename (300 files): type 10 characters in Find") { find.typeText("file-12345") }
    }

    /// Toggling a setting in General.
    func testP07_generalSettings() throws {
        host.activate()
        host.typeKey(",", modifierFlags: .command)
        let window = host.windows.firstMatch
        let verify = window.checkBoxes["Verify copies"].firstMatch
        XCTAssertTrue(verify.waitForExistence(timeout: 10))
        measure("general settings: toggle a setting 6 times") { for _ in 0..<6 { verify.click() } }
    }

    /// Opening the menu bar's Finder Selection menu (its items are made from the menu config).
    func testP08_finderSelectionMenu() throws {
        let main = openMain("menu")
        _ = main
        let menu = host.menuBars.menuBarItems["Finder Selection"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        measure("menu bar: open and close Finder Selection 3 times") {
            for _ in 0..<3 {
                menu.click()
                host.typeKey(.escape, modifierFlags: [])
            }
        }
    }

    // MARK: Helpers

    /// Opens a window the way the Finder extension does, with a command URL.
    private func open(_ action: MenuAction, _ selection: [String]) {
        let url = try! CommandURL.encode(CommandEnvelope(action: action, menuKind: .items, selection: selection, folder: nil))
        NSWorkspace.shared.open(url)
        XCTAssertTrue(host.windows.firstMatch.waitForExistence(timeout: 30), "No window for \(action)")
        sleep(1)
    }

    /// Runs `steps` as a named scenario; the app logs its main thread's busy time meanwhile.
    private func measure(_ name: String, _ steps: () -> Void) {
        let center = DistributedNotificationCenter.default()
        center.postNotificationName(Notification.Name("com.sarvagnan.RightClickEntries.measure.begin"), object: name, userInfo: nil, deliverImmediately: true)
        usleep(300_000)
        steps()
        // Let the last event's work and drawing finish.
        sleep(1)
        center.postNotificationName(Notification.Name("com.sarvagnan.RightClickEntries.measure.end"), object: name, userInfo: nil, deliverImmediately: true)
        usleep(300_000)
    }
}
