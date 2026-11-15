import AppKit
import XCTest

/// Drives the real Finder in a throwaway VM (scripts/vm-check.sh). Never run these on your own
/// desktop: they take over the mouse and the clipboard, and they delete fixture files.
///
/// The guest script installs the app, enables the extension, restarts Finder, creates the
/// fixtures below and makes sure the host app is not running before the first test.
@MainActor
final class FinderMenuTests: XCTestCase {
    static let hostID = "local.findertools.FinderTools"
    static let fixtures = "/Users/Shared/FinderToolsFixtures"
    static let externalVolume = "/Volumes/FTExternal"

    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: hostID)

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
        finder.activate()
        finder.typeKey("w", modifierFlags: [.command, .option])  // close all Finder windows
    }

    // Tests run in name order; the first one also proves the host launches on demand,
    // and later ones rely on the menu config it publishes when it starts.

    func test01_copyPathLaunchesHostAndCopiesMultipleSelection() throws {
        // Checked through NSRunningApplication: LaunchServices starts the host, not the test.
        XCTAssertFalse(hostIsRunning, "The guest script should have quit the host app")
        let window = openFolder(Self.fixtures)
        let first = item(named: "alpha.txt", in: window)
        let second = item(named: "café with space.txt", in: window)
        first.click()
        XCUIElement.perform(withKeyModifiers: .command) { second.click() }

        clearPasteboard()
        second.rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard("\(Self.fixtures)/alpha.txt\n\(Self.fixtures)/café with space.txt")
        XCTAssertTrue(hostIsRunning, "The click should have launched the host app")
        // A launch from Finder shouldn't open the Setup window, so the host stays menu-bar-only.
        XCTAssertEqual(hostActivationPolicy, .accessory)
    }

    func test02_containerMenuCopiesTheFolder() throws {
        let window = openFolder(Self.fixtures)
        clearPasteboard()
        emptySpace(in: window).rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard(Self.fixtures)
    }

    func test03_worksOnAnotherVolume() throws {
        let window = openFolder(Self.externalVolume)
        let file = item(named: "external.txt", in: window)
        file.click()
        clearPasteboard()
        file.rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard("\(Self.externalVolume)/external.txt")
    }

    func test04_otherPathStyles() throws {
        let window = openFolder(Self.fixtures)
        let folder = item(named: "Folder", in: window)
        folder.click()
        clearPasteboard()
        folder.rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard("\(Self.fixtures)/Folder")

        let file = item(named: "café with space.txt", in: window)
        file.click()
        clearPasteboard()
        file.rightClick()
        choose("Copy Path", "Shell-Escaped Path")
        try expectPasteboard(#"/Users/Shared/FinderToolsFixtures/café\ with\ space.txt"#)

        clearPasteboard()
        file.rightClick()
        choose("Copy Path", "File Name")
        try expectPasteboard("café with space.txt")
    }

    /// Needs the host's config (templates), so this also proves the extension can read it.
    func test05_newFileFromTemplate() throws {
        let window = openFolder(Self.fixtures)
        emptySpace(in: window).rightClick()
        choose("New File", "Text File")
        XCTAssertTrue(item(named: "Text File.txt", in: window).exists)
    }

    func test06_makeSymlink() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "alpha.txt", in: window)
        file.click()
        file.rightClick()
        choose("Make Symlink")
        XCTAssertTrue(item(named: "alpha.txt symlink", in: window).exists)
    }

    func test07_deletePermanentlyAsksFirst() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "delete-me.txt", in: window)
        file.click()
        file.rightClick()
        choose("Delete Permanently…")
        let delete = host.dialogs.buttons["Delete"].firstMatch
        if !delete.waitForExistence(timeout: 10) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("No confirmation from the host app")
        }
        delete.click()
        finder.activate()
        XCTAssertTrue(waitForDisappearance(of: "delete-me.txt", in: window))
        XCTAssertEqual(hostActivationPolicy, .accessory, "The host should hide its Dock icon once the alert closes")
    }

    func test08_deletePermanentlyWithOptionSkipsTheConfirmation() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "delete-me-too.txt", in: window)
        file.click()
        file.rightClick()
        let entry = menuItem("Delete Permanently…")
        XCUIElement.perform(withKeyModifiers: .option) { entry.click() }
        XCTAssertTrue(waitForDisappearance(of: "delete-me-too.txt", in: window))
        XCTAssertFalse(host.dialogs.firstMatch.exists, "Option should skip the confirmation")
    }

    func test09_checksumsWindowShowsDigests() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "abc.txt", in: window)
        file.click()
        file.rightClick()
        choose("Checksums…")
        let sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let digest = host.windows["Checksums: abc.txt"].staticTexts[sha256]
        if !digest.waitForExistence(timeout: 15) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("The Checksums window didn't show the SHA-256")
        }
        host.windows["Checksums: abc.txt"].typeKey("w", modifierFlags: .command)
    }

    func test10_openInTerminal() throws {
        let window = openFolder(Self.fixtures)
        emptySpace(in: window).rightClick()
        choose("Open in Terminal")
        let terminal = XCUIApplication(bundleIdentifier: "com.apple.Terminal")
        XCTAssertTrue(terminal.wait(for: .runningForeground, timeout: 15), "Terminal didn't open")
        terminal.terminate()
    }

    /// Relaunches the host with the Setup window open, on a clean install with the extension
    /// enabled: every check should be listed and none should report a problem.
    func test11_systemSetupReportsHealthyInstall() throws {
        host.terminate()
        host.launchArguments = ["-FinderTools.showSetup", "YES"]
        host.launch()
        let window = host.windows["Finder Tools Setup"]
        XCTAssertTrue(window.waitForExistence(timeout: 15), "The Setup window didn't open")
        let titles = ["Finder extension enabled", "Extension loaded from this copy", "App and extension from the same build",
                      "Menu config", "Full Disk Access", "Monitored volumes"]
        for title in titles {
            let row = window.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "No \(title) check")
        }
        let problems = window.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Problem'"))
        if problems.count > 0 { attach(window.debugDescription, named: "setup tree") }
        XCTAssertEqual(problems.count, 0, "A Setup check failed on a clean install")
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "System Setup"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        window.typeKey("w", modifierFlags: .command)
    }

    // MARK: Phase 2

    func test12_batchRename() throws {
        let window = openFolder(Self.fixtures)
        item(named: "ren-a.txt", in: window).click()
        XCUIElement.perform(withKeyModifiers: .command) { item(named: "ren-b.txt", in: window).click() }
        item(named: "ren-b.txt", in: window).rightClick()
        choose("Batch Rename…")
        let rename = hostWindow("Rename 2 Items")
        rename.textFields["rule-find"].click()
        rename.textFields["rule-find"].typeText("ren-")
        rename.textFields["rule-replacement"].click()
        rename.textFields["rule-replacement"].typeText("done-")
        screenshot(rename, "Rename preview")
        rename.buttons["rename-apply"].click()
        XCTAssertTrue(waitForDisappearance(of: "ren-a.txt", in: window))
        XCTAssertTrue(item(named: "done-a.txt", in: window).exists)
        XCTAssertTrue(item(named: "done-b.txt", in: window).exists)
    }

    func test13_changeDates() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "dates.txt", in: window)
        file.click()
        file.rightClick()
        choose("Change Dates…")
        var dates = hostWindow("Dates: dates.txt")
        dates.checkBoxes["Modified"].click()
        let unix = dates.textFields["unix-modified"]
        unix.doubleClick()
        unix.typeKey("a", modifierFlags: .command)
        unix.typeText("946684800")
        dates.buttons["dates-apply"].click()

        // Read it back through a fresh Dates window. The file is still selected, and
        // clicking it again would start Finder's inline rename, so only right-click.
        finder.activate()
        file.rightClick()
        choose("Change Dates…")
        dates = hostWindow("Dates: dates.txt")
        let current = dates.staticTexts["current-modified"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue((current.value as? String ?? current.label).contains("2000"), "Modified is \(current.label)")
        dates.typeKey(.escape, modifierFlags: [])
    }

    func test14_permissions() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "perms.txt", in: window)
        file.click()
        file.rightClick()
        choose("Permissions…")
        var perms = hostWindow("Permissions: perms.txt")
        let octal = perms.textFields["octal"]
        octal.doubleClick()
        octal.typeKey("a", modifierFlags: .command)
        octal.typeText("600")
        perms.buttons["permissions-apply"].click()

        finder.activate()
        file.rightClick()
        choose("Permissions…")
        perms = hostWindow("Permissions: perms.txt")
        let symbolic = perms.staticTexts["symbolic"]
        XCTAssertTrue(symbolic.waitForExistence(timeout: 5))
        XCTAssertEqual(symbolic.value as? String ?? symbolic.label, "rw-------")
        perms.typeKey(.escape, modifierFlags: [])
    }

    func test15_compressAndExpand() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "zip-me.txt", in: window)
        file.click()
        file.rightClick()
        choose("Compress", "ZIP")
        let archive = item(named: "zip-me.txt.zip", in: window)
        archive.click()
        archive.rightClick()
        choose("Expand")
        XCTAssertTrue(item(named: "zip-me 2.txt", in: window).exists)
    }

    func test16_copyToChosenFolderThenRecentWithConflict() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "copy-me.txt", in: window)
        file.click()
        file.rightClick()
        choose("Copy To", "Choose Folder…")
        let panel = host.sheets.firstMatch.exists ? host.sheets.firstMatch : host.windows.firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "No folder picker")
        panel.typeKey("g", modifierFlags: [.command, .shift])
        let path = host.textFields.matching(NSPredicate(format: "value BEGINSWITH '/' OR placeholderValue != nil")).firstMatch
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        path.typeKey("a", modifierFlags: .command)
        path.typeText("\(Self.fixtures)/Dest\r")
        sleep(1)
        host.buttons["Copy"].firstMatch.click()

        let dest = openFolder("\(Self.fixtures)/Dest")
        XCTAssertTrue(item(named: "copy-me.txt", in: dest).exists)

        // Again, through the recent-folder entry: a conflict, resolved with Keep Both.
        let source = openFolder(Self.fixtures)
        let again = item(named: "copy-me.txt", in: source)
        again.click()
        again.rightClick()
        choose("Copy To", "Dest")
        let conflict = hostWindow("Copy to Dest")
        screenshot(conflict, "Conflict sheet")
        conflict.buttons["transfer-start"].click()
        let destAgain = openFolder("\(Self.fixtures)/Dest")
        XCTAssertTrue(item(named: "copy-me 2.txt", in: destAgain).exists)
    }

    func test17_undoLastFromTheMenuBar() throws {
        let statusItem = host.statusItems.firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5), "No menu bar item")
        statusItem.click()
        let undo = host.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Undo '")).firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "No Undo item")
        XCTAssertEqual(undo.title, "Undo Copy copy-me.txt")
        undo.click()
        let dest = openFolder("\(Self.fixtures)/Dest")
        XCTAssertTrue(waitForDisappearance(of: "copy-me 2.txt", in: dest))
        XCTAssertTrue(item(named: "copy-me.txt", in: dest).exists)
    }

    // MARK: Helpers

    private func hostWindow(_ title: String) -> XCUIElement {
        let window = host.windows[title]
        if !window.waitForExistence(timeout: 15) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("No window titled \(title)")
        }
        return window
    }

    private func screenshot(_ element: XCUIElement, _ name: String) {
        let shot = XCTAttachment(screenshot: element.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private var hostIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostID).isEmpty
    }

    private var hostActivationPolicy: NSApplication.ActivationPolicy? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostID).first?.activationPolicy
    }

    /// Opens a folder with Go to Folder and switches to list view.
    @discardableResult
    private func openFolder(_ path: String) -> XCUIElement {
        finder.activate()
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

    private func itemQuery(named name: String, in window: XCUIElement) -> XCUIElement {
        let predicate = NSPredicate(format: "value == %@ OR label == %@", name, name)
        return window.outlines["ListView"].descendants(matching: .textField).matching(predicate).firstMatch
    }

    private func item(named name: String, in window: XCUIElement) -> XCUIElement {
        let match = itemQuery(named: name, in: window)
        if !match.waitForExistence(timeout: 10) {
            attach(window.debugDescription, named: "window tree")
            XCTFail("No item named \(name)")
        }
        return match
    }

    private func waitForDisappearance(of name: String, in window: XCUIElement) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                             object: itemQuery(named: name, in: window))
        return XCTWaiter.wait(for: [gone], timeout: 15) == .completed
    }

    /// A point below the last row, so the click lands on the folder rather than an item.
    private func emptySpace(in window: XCUIElement) -> XCUICoordinate {
        window.outlines["ListView"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
    }

    /// An item our extension added. Finder gives every extension item the identifier
    /// `executePlugInCommand:`, which tells them apart from Finder's own items and from the
    /// menu bar (File ▸ Compress, Window ▸ <window title>…) with the same titles.
    private func menuItem(_ title: String) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == %@", title)
        let item = finder.menuItems.matching(predicate).firstMatch
        if !item.waitForExistence(timeout: 5) {
            attach(finder.debugDescription, named: "context menu")
            XCTFail("\(title) isn't in the context menu")
        }
        return item
    }

    /// Clicks a context menu item, opening submenus along the way. Submenu items exist in
    /// the accessibility tree before the submenu opens, so wait until they're hittable.
    private func choose(_ titles: String...) {
        var parent: XCUIElement?
        for title in titles {
            let item = menuItem(title)
            if let parent, !waitUntilHittable(item) {
                parent.click()
                if !waitUntilHittable(item) {
                    attach(finder.menus.firstMatch.debugDescription, named: "context menu")
                    XCTFail("The submenu with \(title) didn't open")
                }
            }
            if title == titles.last {
                item.click()
            } else {
                item.hover()
                parent = item
            }
        }
    }

    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
        return XCTWaiter.wait(for: [hittable], timeout: timeout) == .completed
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
