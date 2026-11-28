import AppKit
import XCTest

@MainActor
final class WorkerSmokeTests: XCTestCase, FinderDriving {
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(ProcessInfo.processInfo.environment["FT_EDITION"] == "appstore",
                      "Finder Selection and its global shortcuts are Developer ID features")
        try XCTSkipIf(ProcessInfo.processInfo.environment["FT_NO_SYSTEM_PROMPTS"] == "1",
                      "This test answers the system Finder Automation prompt")
    }

    override func tearDown() async throws {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Finder Selection and shortcut"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testFinderSelectionAndGlobalShortcut() throws {
        let main = openMain("menu")
        let bar = host.menuBars.firstMatch
        for title in ["File", "Edit", "View", "Finder Selection", "Rule", "Window", "Help"] {
            XCTAssertTrue(bar.menuBarItems[title].exists, "No \(title) menu")
        }

        main.typeKey(",", modifierFlags: .command)
        let settingsWindow = hostWindow("settings")
        if !host.windows["Shortcuts"].exists {
            settingsWindow.toolbars.buttons["Shortcuts"].click()
        }
        let settings = hostWindow("Shortcuts")
        let recorder = settings.buttons["Shortcut for Copy POSIX Path"]
        XCTAssertTrue(recorder.waitForExistence(timeout: 5))
        recorder.click()
        let modifiers: XCUIElement.KeyModifierFlags = [.command, .control, .shift]
        settings.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(settings.buttons["Remove the shortcut for Copy POSIX Path"].isEnabled)
        settings.typeKey("w", modifierFlags: .command)

        let window = openFolder(FinderMenuTests.fixtures)
        item(named: "alpha.txt", in: window).click()
        clearPasteboard()
        let status = host.statusItems.firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        status.click()
        let selection = status.descendants(matching: .menuItem)["Finder Selection"].firstMatch
        XCTAssertTrue(waitUntilHittable(selection), "Finder Selection submenu is unavailable")
        let copy = selection.descendants(matching: .menuItem)["Copy Path: POSIX Path"].firstMatch
        selection.hover()
        if !waitUntilHittable(copy) {
            selection.click()
            XCTAssertTrue(waitUntilHittable(copy), "Finder Selection did not open")
        }
        clickSubmenuItem(copy, openedFrom: selection)
        // The guest process can see the system dialog while the XCTest runner cannot.
        let automation = ProcessInfo.processInfo.environment["FT_FINDER_AUTOMATION_PASTEBOARD"].map {
            NSPasteboard(name: NSPasteboard.Name($0))
        }
        if let automation {
            automation.clearContents()
            XCTAssertTrue(automation.setString("requested", forType: .string))
        }
        try expectPasteboard("\(FinderMenuTests.fixtures)/alpha.txt")
        if let message = automation?.string(forType: .string), message != "requested" {
            attach(message, named: "Finder Automation prompt text")
        }

        finder.activate()
        item(named: "abc.txt", in: window).click()
        clearPasteboard()
        finder.typeKey("j", modifierFlags: modifiers)
        try expectPasteboard("\(FinderMenuTests.fixtures)/abc.txt")
    }
}
