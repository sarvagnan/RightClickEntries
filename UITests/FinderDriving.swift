import AppKit
import XCTest

/// Driving Finder and the host app, shared by the Finder checks and the grading captures.
@MainActor
protocol FinderDriving: XCTestCase {
    var finder: XCUIApplication { get }
    var host: XCUIApplication { get }
}

extension FinderDriving {

    /// Opens the main window on a section: by launching the app, or from the menu bar item.
    @discardableResult
    func openMain(_ section: String) -> XCUIElement {
        if !hostIsRunning {
            host.launchArguments = ["-RightClickEntries.openSection", section]
            host.launch()
        } else {
            let statusItem = host.statusItems.firstMatch
            XCTAssertTrue(statusItem.waitForExistence(timeout: 10))
            statusItem.click()
            statusItem.descendants(matching: .menuItem).matching(NSPredicate(format: "title BEGINSWITH 'Open RightClickEntries'")).firstMatch.click()
        }
        let window = hostWindow("main")
        selectSection(section, in: window)
        return window
    }

    /// A control found by its identifier, or by its label where SwiftUI didn’t pass the
    /// identifier on (toolbar items).
    func control(_ identifier: String, orLabel label: String, in root: XCUIElement) -> XCUIElement {
        let byID = root.descendants(matching: .any)[identifier].firstMatch
        if byID.waitForExistence(timeout: 3) { return byID }
        let byLabel = root.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", label, label)).firstMatch
        if !byLabel.waitForExistence(timeout: 3) {
            attach(root.debugDescription, named: "tree for \(identifier)")
            XCTFail("No \(identifier) control")
        }
        return byLabel
    }

    func selectSection(_ section: String, in window: XCUIElement) {
        let row = window.descendants(matching: .any)["section-\(section)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "No \(section) section in the sidebar")
        row.click()
    }

    func hasMenuItem(_ title: String) -> Bool {
        sleep(1)
        let predicate = NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == %@", title)
        return finder.menuItems.matching(predicate).firstMatch.exists
    }

    /// Opens Settings from `window` on `tab`. Settings reopens on the tab last used, so it
    /// switches when needed.
    func openSettings(_ tab: String, from window: XCUIElement) -> XCUIElement {
        host.activate()
        window.typeKey(",", modifierFlags: .command)
        let settings = host.windows["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings didn't open")
        if settings.title != tab { settings.toolbars.buttons[tab].click() }
        return hostWindow(tab)
    }

    /// The App Store edition asks for a folder the first time a command works in it; allow it.
    /// (In the throwaway VM only.)
    func allowFolderAccessIfAsked() {
        guard ProcessInfo.processInfo.environment["FT_EDITION"] == "appstore" else { return }
        let allow = host.buttons["Allow Access"].firstMatch
        if allow.waitForExistence(timeout: 8) { allow.click() }
    }

    /// The App Store edition asks for each folder outside the home folder in turn. Answers the
    /// panel that names `folder` and waits for it to close, so the next panel isn't mistaken
    /// for this one.
    func allowFolderAccessIfAsked(to folder: String) {
        guard ProcessInfo.processInfo.environment["FT_EDITION"] == "appstore" else { return }
        let message = host.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "access to “\(folder)”")).firstMatch
        guard message.waitForExistence(timeout: 8) else { return }
        let allow = host.buttons["Allow Access"].firstMatch
        for _ in 0..<3 where message.exists {
            allow.click()
            _ = message.waitForNonExistence(timeout: 3)
        }
        XCTAssertFalse(message.exists, "The panel asking for \(folder) stayed open")
    }

    /// Clicks Setup's button that asks for the home folder (App Store edition).
    func clickAllowAccess(in main: XCUIElement) {
        let row = main.buttons.matching(NSPredicate(format: "label CONTAINS 'Allow'")).firstMatch
        if !row.waitForExistence(timeout: 5) {
            attach(main.debugDescription, named: "setup tree")
            XCTFail("Setup has no button to allow the home folder")
        }
        // The row is one element for VoiceOver, so its center is the text; the button is in its
        // top-right corner.
        row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0)).withOffset(CGVector(dx: -50, dy: 13)).click()
    }

    func hostWindow(_ title: String) -> XCUIElement {
        let window = host.windows[title]
        if !window.waitForExistence(timeout: 15) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("No window titled \(title)")
        }
        return window
    }

    /// Whether VoiceOver would read `words` for this text. macOS puts a text's spoken wording in
    /// either its label or its value.
    func reads(_ element: XCUIElement, _ words: String) -> Bool {
        element.label == words || element.value as? String == words
    }

    func screenshot(_ element: XCUIElement, _ name: String) {
        let shot = XCTAttachment(screenshot: element.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    var hostIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID).isEmpty
    }

    var hostActivationPolicy: NSApplication.ActivationPolicy? {
        NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID).first?.activationPolicy
    }

    /// Opens a folder with Go to Folder and switches to list view.
    @discardableResult
    func openFolder(_ path: String) -> XCUIElement {
        finder.activate()
        finder.typeKey("n", modifierFlags: .command)
        finder.typeKey("g", modifierFlags: [.command, .shift])
        let field = finder.sheets.firstMatch.textFields.firstMatch.exists
            ? finder.sheets.firstMatch.textFields.firstMatch
            : finder.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Go to Folder didn’t open")
        field.typeKey("a", modifierFlags: .command)
        field.typeText(path)
        field.typeKey(.return, modifierFlags: [])
        finder.typeKey("2", modifierFlags: .command)
        let window = finder.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        return window
    }

    func itemQuery(named name: String, in window: XCUIElement) -> XCUIElement {
        let predicate = NSPredicate(format: "value == %@ OR label == %@", name, name)
        return window.outlines["ListView"].descendants(matching: .textField).matching(predicate).firstMatch
    }

    func item(named name: String, in window: XCUIElement) -> XCUIElement {
        let match = itemQuery(named: name, in: window)
        if !match.waitForExistence(timeout: 10) {
            attach(window.debugDescription, named: "window tree")
            XCTFail("No item named \(name)")
        }
        return match
    }

    func waitForDisappearance(of name: String, in window: XCUIElement) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                             object: itemQuery(named: name, in: window))
        return XCTWaiter.wait(for: [gone], timeout: 15) == .completed
    }

    /// A point below the last row, so the click lands on the folder rather than an item.
    func emptySpace(in window: XCUIElement) -> XCUICoordinate {
        window.outlines["ListView"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
    }

    /// An item our extension added. Finder gives every extension item the identifier
    /// `executePlugInCommand:`, which tells them apart from Finder’s own items and from the
    /// menu bar (File ▸ Compress, Window ▸ <window title>…) with the same titles.
    func menuItem(_ title: String) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == %@", title)
        let item = finder.menuItems.matching(predicate).firstMatch
        if !item.waitForExistence(timeout: 5) {
            attach(finder.debugDescription, named: "context menu")
            XCTFail("\(title) isn’t in the context menu")
        }
        return item
    }

    /// Clicks a context menu item, opening submenus along the way.
    func choose(_ titles: String...) { choose(path: titles) }

    func choose(path titles: [String]) {
        var parent: XCUIElement?
        for title in titles {
            let item = menuItem(title)
            if let parent, !waitForMenuItemFrame(item) {
                parent.hover()
                if !waitForMenuItemFrame(item) {
                    attach(finder.menus.firstMatch.debugDescription, named: "context menu")
                    XCTFail("The submenu with \(title) didn’t open")
                    return
                }
            }
            if title == titles.last {
                if let parent {
                    clickSubmenuItem(item, openedFrom: parent)
                } else {
                    item.click()
                }
            } else {
                item.hover()
                parent = item
            }
        }
    }

    func clickSubmenuItem(_ item: XCUIElement, openedFrom parent: XCUIElement) {
        // Enter at the parent's height. A diagonal move can cross another item
        // in the parent menu and close the submenu before the click.
        let target = item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for attempt in 1...4 {
            target.withOffset(CGVector(dx: 0, dy: parent.frame.midY - item.frame.midY)).hover()
            target.hover()
            // On a busy Mac the submenu can close as the pointer enters it, and the click would
            // land on whatever is behind. macOS still reports a closed submenu's frame, so check
            // that the item is highlighted, and open the submenu again if it isn't.
            let highlighted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: item)
            if XCTWaiter.wait(for: [highlighted], timeout: 2) == .completed {
                if attempt > 1 { NSLog("Submenu item highlighted on attempt %d", attempt) }
                target.click()
                return
            }
            parent.hover()
            Thread.sleep(forTimeInterval: 1)
        }
        XCTFail("The submenu closed each time the pointer moved to \(item)")
    }

    private func waitForMenuItemFrame(_ item: XCUIElement) -> Bool {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { item.exists && !item.frame.isEmpty }
        }, object: nil)
        return XCTWaiter.wait(for: [visible], timeout: 6) == .completed
    }

    func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
        return XCTWaiter.wait(for: [hittable], timeout: timeout) == .completed
    }

    func clearPasteboard() {
        NSPasteboard.general.clearContents()
    }

    func expectPasteboard(_ expected: String, timeout: TimeInterval = 15) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var actual: String?
        repeat {
            actual = NSPasteboard.general.string(forType: .string)
            if actual == expected { return }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        XCTFail("Clipboard was \(actual.map { "\"\($0)\"" } ?? "empty"), expected \"\(expected)\"")
    }

    func attach(_ text: String, named name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
