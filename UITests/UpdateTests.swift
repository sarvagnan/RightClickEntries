import AppKit
import XCTest

/// Sparkle updates: Check for Updates… and Settings ▸ General ▸ Check for updates automatically.
///
/// scripts/vm-check.sh builds the Developer ID edition with a throwaway EdDSA public key and a feed
/// on the VM's loopback address (FT_UPDATES_KEY=1), so it has an updater and never asks GitHub.
/// The App Store edition must have none of it. With RIGHTCLICKENTRIES_UPDATE_TEST=1, vm-check also
/// builds a newer copy signed with the throwaway key and serves it (FT_UPDATE_BUILD names its build
/// number), and testU02 installs it.
@MainActor
final class UpdateTests: XCTestCase, FinderDriving {
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)

    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var isAppStore: Bool { environment["FT_EDITION"] == "appstore" }
    /// The Developer ID edition built with a key, which starts its updater.
    private var hasUpdater: Bool { !isAppStore && environment["FT_UPDATES_KEY"] == "1" }

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Updates"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// The menu items and the switch exist exactly when there's an updater: in the Developer ID
    /// edition with a key, and never in the App Store edition.
    func testU01_updateCommandsOnlyWithAnUpdater() throws {
        let main = openMain("setup")

        // RightClickEntries ▸ Check for Updates…, right after About.
        let appMenu = host.menuBars.firstMatch.menuBarItems["RightClickEntries"]
        XCTAssertTrue(appMenu.waitForExistence(timeout: 5))
        appMenu.click()
        let titles = appMenu.descendants(matching: .menuItem).allElementsBoundByIndex.map(\.title).filter { !$0.isEmpty }
        attach(titles.joined(separator: "\n"), named: "RightClickEntries menu")
        if hasUpdater {
            let about = try XCTUnwrap(titles.firstIndex { $0.hasPrefix("About") }, "No About item")
            XCTAssertEqual(titles.firstIndex(of: "Check for Updates…"), about + 1, "Check for Updates… should follow About")
        } else {
            XCTAssertFalse(titles.contains("Check for Updates…"), "No updater, but the menu offers Check for Updates…")
        }
        main.typeKey(.escape, modifierFlags: [])

        // The menu bar item's menu.
        let status = host.statusItems.firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        status.click()
        let open = status.descendants(matching: .menuItem).matching(NSPredicate(format: "title BEGINSWITH 'Open RightClickEntries'")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertEqual(status.descendants(matching: .menuItem)["Check for Updates…"].exists, hasUpdater,
                       "The menu bar item's Check for Updates… should appear only with an updater")
        main.typeKey(.escape, modifierFlags: [])

        // Settings ▸ General.
        main.typeKey(",", modifierFlags: .command)
        let settings = hostWindow("General")
        XCTAssertTrue(settings.staticTexts["Open at login"].waitForExistence(timeout: 5))
        let toggle = settings.descendants(matching: .any)["automatic-update-checks"].firstMatch
        if hasUpdater {
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "No Check for updates automatically switch")
            XCTAssertTrue(settings.staticTexts["Check for updates automatically"].exists)
            // The guest script answered Sparkle's question with "no", so the switch is off; it
            // turns on and back off. (The feed is on loopback, so a check that starts goes nowhere.)
            XCTAssertEqual(toggle.value as? Int, 0)
            toggle.click()
            XCTAssertEqual(toggle.value as? Int, 1)
            toggle.click()
            XCTAssertEqual(toggle.value as? Int, 0)
        } else {
            XCTAssertFalse(toggle.waitForExistence(timeout: 2), "No updater, but Settings has its switch")
            XCTAssertFalse(settings.staticTexts["Check for updates automatically"].exists)
        }
        settings.typeKey("w", modifierFlags: .command)
        main.typeKey("w", modifierFlags: .command)
    }

    /// Check for Updates… finds the newer build the guest serves, Sparkle's window comes forward
    /// with the app regular while it's up, the update installs and relaunches, and the new build's
    /// extension is the registered one.
    func testU02_installsAnUpdateAndKeepsTheExtension() throws {
        try XCTSkipUnless(hasUpdater && environment["FT_UPDATE_TEST"] == "1",
                          "Needs RIGHTCLICKENTRIES_UPDATE_TEST=1 scripts/vm-check.sh (Developer ID edition)")
        let newBuild = try XCTUnwrap(environment["FT_UPDATE_BUILD"])

        // Started without a window, as from Finder: menu-bar-only.
        if hostIsRunning { host.terminate() }
        host.launchArguments = ["-RightClickEntries.openSection", "none"]
        host.launch()
        let status = host.statusItems.firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 15))
        XCTAssertEqual(hostActivationPolicy, .accessory)
        status.click()
        let check = status.descendants(matching: .menuItem)["Check for Updates…"]
        XCTAssertTrue(waitUntilHittable(check, timeout: 5), "No Check for Updates… in the menu bar item's menu")
        check.click()

        // Sparkle's update alert, in front, with the app a regular app while it's up.
        let install = host.buttons["Install Update"]
        if !install.waitForExistence(timeout: 30) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("Sparkle didn't offer the update")
        }
        XCTAssertEqual(hostActivationPolicy, .regular, "Sparkle's window is up but the app is still menu-bar-only")
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, FinderMenuTests.hostID,
                       "Sparkle's window didn't come forward")
        screenshot(host.windows.firstMatch, "Sparkle update alert")
        install.click()

        // Downloaded and verified with the throwaway key, then Install and Relaunch.
        let relaunch = host.buttons["SUStatusInstallAndRelaunch"].exists
            ? host.buttons["SUStatusInstallAndRelaunch"] : host.buttons["Install and Relaunch"]
        XCTAssertTrue(relaunch.waitForExistence(timeout: 60), "The update didn't download and verify")
        let oldPID = NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID).first?.processIdentifier
        relaunch.click()

        // The new build relaunches.
        let relaunched = expectation(for: NSPredicate { _, _ in
            MainActor.assumeIsolated {
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID)
                return running.contains { $0.processIdentifier != oldPID }
            }
        }, evaluatedWith: nil)
        wait(for: [relaunched], timeout: 90)
        let installed = Bundle(url: URL(filePath: "/Applications/RightClickEntries.app"))
        XCTAssertEqual(installed?.infoDictionary?["CFBundleVersion"] as? String, newBuild, "/Applications doesn't hold the new build")

        // Setup: the extension is this copy's, from the same build as the app.
        let main = openMain("setup")
        let versions = main.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "App and extension from the same build")).firstMatch
        XCTAssertTrue(versions.waitForExistence(timeout: 30))
        XCTAssertTrue(versions.label.hasPrefix("OK"), versions.label)
        XCTAssertTrue(main.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                                                            "(\(newBuild))", "(\(newBuild))")).firstMatch.exists,
                      "Setup doesn't show build \(newBuild)")
        let copy = main.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Extension loaded from this copy")).firstMatch
        XCTAssertTrue(copy.exists)
        XCTAssertTrue(copy.label.hasPrefix("OK"), copy.label)
        main.typeKey("w", modifierFlags: .command)

        // Finder still shows the menu: it started the new extension after the old one was stopped.
        let window = openFolder(FinderMenuTests.fixtures)
        let file = item(named: "alpha.txt", in: window)
        file.click()
        clearPasteboard()
        file.rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard("\(FinderMenuTests.fixtures)/alpha.txt")
    }
}
