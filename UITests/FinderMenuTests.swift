import AppKit
import XCTest

/// Drives the real Finder in a throwaway VM (scripts/vm-check.sh). Never run these on your own
/// desktop: they restart nothing, but they take over the mouse and the clipboard.
///
/// The guest script installs the app, enables the extension, restarts Finder, creates the
/// fixtures below and makes sure the host app is not running before the first test.
@MainActor
final class FinderMenuTests: XCTestCase {
    static let hostID = "local.findertools.FinderTools"
    static let fixtures = "/Users/Shared/FinderToolsFixtures"
    static let externalVolume = "/Volumes/FTExternal"
    static let menuTitle = "Copy POSIX Path"

    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")

    override func setUp() async throws {
        continueAfterFailure = false
        finder.activate()
    }

    override func tearDown() async throws {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "\(name) screen"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        finder.typeKey(.escape, modifierFlags: [])
    }

    // Tests run in name order; the first one also proves the host launches on demand.

    func test1_itemsMenuLaunchesHostAndCopiesMultipleSelection() throws {
        // XCUIApplication.state reports background-only (LSUIElement) apps as not running.
        XCTAssertFalse(hostIsRunning, "The guest script should have quit the host app")

        let window = openFolder(Self.fixtures)
        let first = item(named: "alpha.txt", in: window)
        let second = item(named: "café with space.txt", in: window)
        first.click()
        XCUIElement.perform(withKeyModifiers: .command) { second.click() }

        clearPasteboard()
        second.rightClick()
        clickMenuItem()

        try expectPasteboard("\(Self.fixtures)/alpha.txt\n\(Self.fixtures)/café with space.txt")
        XCTAssertTrue(hostIsRunning, "The click should have launched the host app")
    }

    func test2_containerMenuCopiesTheFolder() throws {
        let window = openFolder(Self.fixtures)
        clearPasteboard()
        emptySpace(in: window).rightClick()
        clickMenuItem()
        try expectPasteboard(Self.fixtures)
    }

    func test3_itemsMenuWorksOnAnotherVolume() throws {
        let window = openFolder(Self.externalVolume)
        let file = item(named: "external.txt", in: window)
        file.click()
        clearPasteboard()
        file.rightClick()
        clickMenuItem()
        try expectPasteboard("\(Self.externalVolume)/external.txt")
    }

    func test4_folderItemCopiesWithoutTrailingSlash() throws {
        let window = openFolder(Self.fixtures)
        let folder = item(named: "Folder", in: window)
        folder.click()
        clearPasteboard()
        folder.rightClick()
        clickMenuItem()
        try expectPasteboard("\(Self.fixtures)/Folder")
    }

    // MARK: Helpers

    private var hostIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostID).isEmpty
    }

    /// Opens a folder with Go to Folder and switches to list view.
    @discardableResult
    private func openFolder(_ path: String) -> XCUIElement {
        finder.typeKey("n", modifierFlags: .command)
        finder.typeKey("g", modifierFlags: [.command, .shift])
        let field = finder.sheets.firstMatch.textFields.firstMatch.exists
            ? finder.sheets.firstMatch.textFields.firstMatch
            : finder.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Go to Folder didn't open")
        field.typeKey("a", modifierFlags: .command)
        field.typeText(path)
        field.typeKey(.return, modifierFlags: [])
        finder.typeKey("2", modifierFlags: .command)
        let window = finder.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        return window
    }

    private func item(named name: String, in window: XCUIElement) -> XCUIElement {
        let predicate = NSPredicate(format: "value == %@ OR label == %@", name, name)
        let match = window.outlines["ListView"].descendants(matching: .textField).matching(predicate).firstMatch
        if !match.waitForExistence(timeout: 10) {
            attach(window.debugDescription, named: "window tree")
            XCTFail("No item named \(name)")
        }
        return match
    }

    /// A point below the last row, so the click lands on the folder rather than an item.
    private func emptySpace(in window: XCUIElement) -> XCUICoordinate {
        window.outlines["ListView"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
    }

    private func clickMenuItem() {
        let item = finder.menuItems[Self.menuTitle]
        if !item.waitForExistence(timeout: 5) {
            attach(finder.menus.firstMatch.debugDescription, named: "context menu")
            XCTFail("\(Self.menuTitle) isn't in the menu")
        }
        item.click()
    }

    private func clearPasteboard() {
        NSPasteboard.general.clearContents()
    }

    private func expectPasteboard(_ expected: String, timeout: TimeInterval = 15) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var actual: String?
        repeat {
            actual = NSPasteboard.general.string(forType: .string)
            if actual == expected { return }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        XCTFail("Clipboard was \(actual.map { "\"\($0)\"" } ?? "empty"), expected \"\(expected)\"")
    }

    private func attach(_ text: String, named name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
