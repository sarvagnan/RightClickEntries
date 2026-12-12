import AppKit
import XCTest

/// Takes the App Store listing's screenshots, at 2880 × 1800. Runs only in the VM, and only when
/// asked: `RIGHTCLICKENTRIES_LISTING=1 RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir>`.
/// `scripts/vm-guest.sh` makes the sample trip folder and scripts, and tidies the desktop.
@MainActor
final class ListingTests: XCTestCase, FinderDriving {
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)
    static let trip = "/Users/Shared/Travel/Lisbon Trip"

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FT_LISTING"] == "1", "Listing screenshots are taken only on request")
        continueAfterFailure = false
        finder.activate()
        finder.typeKey("w", modifierFlags: [.command, .option])  // Finder can open with a window of its own
        sleep(1)
    }

    override func tearDown() async throws {
        finder.typeKey(.escape, modifierFlags: [])
        finder.activate()
        finder.typeKey("w", modifierFlags: [.command, .option])
    }

    /// Allows the home folder first, so Setup has nothing to point out in the pictures.
    func testL0_allowHomeFolder() throws {
        let main = openMain("setup")
        clickAllowAccess(in: main)
        let allow = host.buttons["Allow Access"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 10), "Setup didn't ask for the home folder")
        allow.click()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 10), "The access panel stayed open")
        main.typeKey("w", modifierFlags: .command)
    }

    func testL1_finderMenu() throws {
        let window = openFolder("\(Self.trip)/Photos")
        item(named: "IMG_4021.jpg", in: window).click()
        let last = item(named: "IMG_4024.jpg", in: window)
        XCUIElement.perform(withKeyModifiers: .shift) { last.click() }
        // Right of the names, so the menu doesn't cover them.
        last.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 260, dy: 0)).rightClick()
        menuItem("Copy Path").hover()
        XCTAssertTrue(waitUntilHittable(menuItem("POSIX Path"), timeout: 8), "The submenu didn't open")
        capture("1 Finder menu")
    }

    func testL2_batchRename() throws {
        let window = openFolder("\(Self.trip)/Photos")
        let first = item(named: "IMG_4021.jpg", in: window)
        first.click()
        window.typeKey("a", modifierFlags: .command)
        first.rightClick()
        choose("Batch Rename…")
        allowFolderAccessIfAsked()
        let rename = host.windows.matching(NSPredicate(format: "title BEGINSWITH 'Batch Rename'")).firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 15), "Batch Rename didn't open")
        rename.textFields["rule-find"].click()
        rename.textFields["rule-find"].typeText("IMG_")
        rename.textFields["rule-replacement"].click()
        rename.textFields["rule-replacement"].typeText("Lisbon ")
        capture("2 Batch Rename")
        rename.buttons["Cancel"].firstMatch.click()
    }

    func testL0b_showSizes() throws {
        // From the folder above, and before the other tests open Photos: Finder leaves a .DS_Store
        // in the trip folder once its folders have been opened.
        let folder = item(named: "Lisbon Trip", in: openFolder("/Users/Shared/Travel"))
        folder.click()
        folder.rightClick()
        choose("Show Sizes…")
        allowFolderAccessIfAsked()
        let sizes = hostWindow("Show Sizes: Lisbon Trip")
        XCTAssertTrue(sizes.descendants(matching: .any)["size-list"].waitForExistence(timeout: 20), "The scan didn't finish")
        sizes.typeKey(.downArrow, modifierFlags: [])
        capture("3 Show Sizes")
        sizes.typeKey("w", modifierFlags: .command)
    }

    func testL4_mainWindow() throws {
        let main = openMain("menu")
        capture("4 Finder Menu editor")
        selectSection("scripts", in: main)
        let script = main.staticTexts.matching(NSPredicate(format: "label == 'Resize for Web' OR value == 'Resize for Web'")).firstMatch
        XCTAssertTrue(script.waitForExistence(timeout: 10), "The sample script isn't listed")
        script.click()
        capture("5 Scripts")
        selectSection("guide", in: main)
        let row = main.descendants(matching: .any)["guide-checksums"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Checksums isn't in the guide")
        row.click()
        capture("6 Command Guide")
        main.typeKey("w", modifierFlags: .command)
    }

    /// The whole screen, once windows have stopped moving.
    private func capture(_ name: String) {
        sleep(2)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
