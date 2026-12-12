import AppKit
import XCTest

/// Every script type and option, run from Finder's right-click menu in the VM
/// (scripts/vm-check.sh, in either edition), except `"menus": ["toolbar"]`: Finder shows the
/// extension's toolbar button only once someone adds it with Customize Toolbar. The scripts are
/// in scripts/vm-fixtures/Scripts; each puts "<tag>|<arguments joined by |>" on the clipboard.
/// The guest script copies them into the edition's Scripts folder, publishes the menu, and
/// creates the ScriptsLab folder.
@MainActor
final class ScriptTests: XCTestCase, FinderDriving {
    static let lab = "/Users/Shared/RightClickEntriesScriptsLab"

    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)

    /// The edition under test (TEST_RUNNER_FT_EDITION from the guest script).
    var isAppStore: Bool { ProcessInfo.processInfo.environment["FT_EDITION"] == "appstore" }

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
        finder.typeKey("w", modifierFlags: [.command, .option])
    }

    // MARK: Script types

    func testS01_shellScriptGetsThePathAndShowsNoWindow() throws {
        try run("Shell Args", on: ["one two.txt"], expect: "shell|\(Self.lab)/one two.txt")
        sleep(2)
        XCTAssertFalse(host.windows["Shell Args"].exists, "A script without showOutput shouldn't open a window")
    }

    func testS02_shellScriptGetsEverySelectedPath() throws {
        let window = openFolder(Self.lab)
        rightClick(["one two.txt", "three.txt"], in: window)
        clearPasteboard()
        choose("Scripts", "Shell Args")
        let parts = try waitForPasteboard(prefix: "shell|").split(separator: "|").dropFirst().map(String.init)
        XCTAssertEqual(Set(parts), ["\(Self.lab)/one two.txt", "\(Self.lab)/three.txt"])
    }

    func testS03_backgroundRunGetsTheFolder() throws {
        let window = openFolder(Self.lab)
        emptySpace(in: window).rightClick()
        clearPasteboard()
        choose("Scripts", "Shell Args")
        try expectPasteboard("shell|\(Self.lab)")
    }

    func testS04_zsh() throws {
        try run("Zsh Args", on: ["one two.txt"], expect: "zsh|\(Self.lab)/one two.txt")
    }

    /// Python's first start in a fresh VM is slow (Xcode's python3 comes over a shared folder).
    func testS05_python() throws {
        try run("Python Args", on: ["one two.txt"], expect: "python|\(Self.lab)/one two.txt", timeout: 60)
    }

    func testS06_executableWithoutExtension() throws {
        try run("Executable Args", on: ["one two.txt"], expect: "executable|\(Self.lab)/one two.txt")
    }

    func testS07_appleScriptSource() throws {
        try run("AppleScript Args", on: ["one two.txt"], expect: "applescript|\(Self.lab)/one two.txt")
    }

    func testS08_compiledAppleScript() throws {
        try run("Compiled Args", on: ["one two.txt"], expect: "scpt|\(Self.lab)/one two.txt")
    }

    /// JavaScript saved as text: the App Store edition can't run it (macOS opens only compiled
    /// scripts for it) and says what to do instead.
    func testS09_javaScriptAsText() throws {
        guard isAppStore else {
            return try run("JavaScript Args", on: ["one two.txt"], expect: "jxa|\(Self.lab)/one two.txt")
        }
        let window = openFolder(Self.lab)
        rightClick(["one two.txt"], in: window)
        choose("Scripts", "JavaScript Args")
        let output = hostWindow("JavaScript Args")
        let text = output.textViews.matching(NSPredicate(format: "value CONTAINS 'save it as a script'")).firstMatch
        if !text.waitForExistence(timeout: 15) {
            attach(output.debugDescription, named: "output window")
            XCTFail("The window doesn't say how to make the JavaScript runnable")
        }
        screenshot(output, "JavaScript as text")
        output.typeKey("w", modifierFlags: .command)
    }

    func testS09b_compiledJavaScript() throws {
        try run("Compiled JavaScript", on: ["one two.txt"], expect: "jsscpt|\(Self.lab)/one two.txt")
    }

    func testS10_automatorWorkflow() throws {
        try run("Workflow Args", on: ["one two.txt"], expect: "workflow|\(Self.lab)/one two.txt")
    }

    // MARK: Options

    /// The manifest's title replaces the file name, and the paths are a script's only input:
    /// neither edition sets the FT_ environment variables the 1.0.0 download did.
    func testS11_manifestTitleAndNoEnvironment() throws {
        let window = openFolder(Self.lab)
        rightClick(["one two.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Show Environment"), "The file name shows instead of the manifest's title")
        clearPasteboard()
        choose("Scripts", "Environment")
        try expectPasteboard("env|unset|unset|unset")
    }

    func testS12_showOutputOpensAWindow() throws {
        let window = openFolder(Self.lab)
        rightClick(["one two.txt"], in: window)
        choose("Scripts", "Output Shown")
        let output = hostWindow("Output Shown")
        XCTAssertTrue(output.staticTexts["Finished"].waitForExistence(timeout: 15), "The script didn’t finish")
        for line in ["hello from the output window", "got \(Self.lab)/one two.txt"] {
            let text = output.textViews.matching(NSPredicate(format: "value CONTAINS %@", line)).firstMatch
            XCTAssertTrue(text.exists, "The output doesn’t have “\(line)”")
        }
        screenshot(output, "Script output")
        output.typeKey("w", modifierFlags: .command)
    }

    func testS13_failureOpensTheWindowAnyway() throws {
        let window = openFolder(Self.lab)
        rightClick(["one two.txt"], in: window)
        choose("Scripts", "Fails Quietly")
        let output = hostWindow("Fails Quietly")
        let text = output.textViews.matching(NSPredicate(format: "value CONTAINS 'failed on purpose'")).firstMatch
        if !text.waitForExistence(timeout: 15) {
            attach(output.debugDescription, named: "output window")
            XCTFail("The failed script's window doesn't show what it printed")
        }
        screenshot(output, "Failed script")
        output.typeKey("w", modifierFlags: .command)
    }

    func testS14_containerOnly() throws {
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Background Only"), "A container-only script showed on an item")
        finder.typeKey(.escape, modifierFlags: [])
        emptySpace(in: window).rightClick()
        clearPasteboard()
        choose("Scripts", "Background Only")
        try expectPasteboard("background|\(Self.lab)")
    }

    func testS15_requiresSelection() throws {
        let window = openFolder(Self.lab)
        emptySpace(in: window).rightClick()
        XCTAssertFalse(hasMenuItem("Needs Selection"), "Showed with nothing selected")
        finder.typeKey(.escape, modifierFlags: [])
        try run("Needs Selection", on: ["three.txt"], expect: "selection|\(Self.lab)/three.txt", in: window)
    }

    func testS16_requiresFilesOnly() throws {
        let window = openFolder(Self.lab)
        rightClick(["FolderA"], in: window)
        XCTAssertFalse(hasMenuItem("Files Only"), "Showed for a folder")
        finder.typeKey(.escape, modifierFlags: [])
        try run("Files Only", on: ["three.txt"], expect: "files|\(Self.lab)/three.txt", in: window)
    }

    func testS17_requiresArchives() throws {
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Archives Only"), "Showed for a text file")
        finder.typeKey(.escape, modifierFlags: [])
        try run("Archives Only", on: ["bundle.zip"], expect: "archives|\(Self.lab)/bundle.zip", in: window)
    }

    func testS18_requiresExactlyTwoFiles() throws {
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Two Files"), "Showed for one file")
        finder.typeKey(.escape, modifierFlags: [])
        rightClick(["one two.txt", "three.txt"], in: window)
        clearPasteboard()
        choose("Scripts", "Two Files")
        let parts = try waitForPasteboard(prefix: "twofiles|").split(separator: "|").dropFirst().map(String.init)
        XCTAssertEqual(Set(parts), ["\(Self.lab)/one two.txt", "\(Self.lab)/three.txt"])
    }

    func testS19_requiresExactlyTwoFolders() throws {
        let window = openFolder(Self.lab)
        rightClick(["FolderA"], in: window)
        XCTAssertFalse(hasMenuItem("Two Folders"), "Showed for one folder")
        finder.typeKey(.escape, modifierFlags: [])
        rightClick(["FolderA", "FolderB"], in: window)
        clearPasteboard()
        choose("Scripts", "Two Folders")
        let parts = try waitForPasteboard(prefix: "twofolders|").split(separator: "|").dropFirst().map(String.init)
        XCTAssertEqual(Set(parts), ["\(Self.lab)/FolderA", "\(Self.lab)/FolderB"])
    }

    /// The manifest says "MD"; the match ignores case.
    func testS20_extensions() throws {
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Markdown Only"), "Showed for a .txt file")
        finder.typeKey(.escape, modifierFlags: [])
        try run("Markdown Only", on: ["notes.md"], expect: "markdown|\(Self.lab)/notes.md", in: window)
    }

    func testS21_sidebarOnly() throws {
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertFalse(hasMenuItem("Sidebar Only"), "A sidebar-only script showed on an item")
        finder.typeKey(.escape, modifierFlags: [])
        let predicate = NSPredicate(format: "label == 'Applications' OR value == 'Applications' OR title == 'Applications'")
        let applications = window.outlines.matching(NSPredicate(format: "identifier != 'ListView'"))
            .descendants(matching: .any).matching(predicate).firstMatch
        if !applications.waitForExistence(timeout: 5) {
            attach(window.debugDescription, named: "window tree")
            XCTFail("No Applications item in the sidebar")
        }
        applications.rightClick()
        clearPasteboard()
        choose("Scripts", "Sidebar Only")
        try expectPasteboard("sidebar|/Applications")
    }

    // MARK: Changing scripts

    /// The App Store edition reads its Scripts folder freely but needs the home folder allowed
    /// to change it: it asks before the first change, not again once allowed, and never sends
    /// anyone to Full Disk Access. Needs a run where nothing has allowed the home folder yet.
    func testS22_appStoreAsksBeforeChangingScripts() throws {
        try XCTSkipUnless(isAppStore, "The Developer ID edition isn't sandboxed")
        let main = openMain("scripts")
        let allow = host.buttons["Allow Access"].firstMatch
        func text(_ words: String) -> XCUIElement {
            main.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", words, words)).firstMatch
        }
        func newScript() {
            control("new-script", orLabel: "New Script", in: main).click()
            main.menuItems["Shell Script"].click()
        }
        func cancelPanel() {
            XCTAssertTrue(allow.waitForExistence(timeout: 8), "Nothing asked for access")
            host.buttons["Cancel"].firstMatch.click()
            XCTAssertTrue(allow.waitForNonExistence(timeout: 5), "The access panel stayed open")
        }

        // Turned down: nothing is created, and nothing is reported as a failure.
        newScript()
        cancelPanel()
        XCTAssertFalse(text("New Script.sh").exists, "A script was created without access")
        XCTAssertFalse(text("Couldn’t").exists, "Cancelling was shown as an error")

        // An option can't be saved without access; it says so, and where to allow it.
        text("Files Only").click()
        main.radioButtons["Always"].firstMatch.click()
        cancelPanel()
        XCTAssertTrue(text("Couldn’t save").waitForExistence(timeout: 5), "The failed save wasn’t shown")
        XCTAssertFalse(text("Full Disk Access").exists, "The sandbox ignores Full Disk Access")
        screenshot(main, "Script options without access")
        main.buttons["Try Saving Again"].click()
        XCTAssertTrue(allow.waitForExistence(timeout: 8), "Trying again didn’t ask for access")
        screenshot(host, "Access panel")
        allow.click()
        XCTAssertTrue(text("Couldn’t save").waitForNonExistence(timeout: 10), "Allowing access didn’t save the option")

        // Allowed: no more questions, and the new script reaches Finder's menu.
        newScript()
        XCTAssertTrue(text("New Script.sh").waitForExistence(timeout: 10), "The script wasn’t created")
        XCTAssertFalse(allow.exists, "It asked again")
        screenshot(main, "New script with access")
        let window = openFolder(Self.lab)
        rightClick(["three.txt"], in: window)
        XCTAssertTrue(hasMenuItem("New Script"), "The new script isn’t in Finder’s menu")
        finder.typeKey(.escape, modifierFlags: [])

        host.activate()
        text("New Script.sh").click()
        control("trash-script", orLabel: "Move to Trash", in: main).click()
        XCTAssertTrue(text("New Script.sh").waitForNonExistence(timeout: 10), "The script wasn’t moved to the Trash")
        main.typeKey("w", modifierFlags: .command)
    }

    // MARK: Helpers

    /// Selects `names` (⌘-clicking after the first) and right-clicks the last.
    private func rightClick(_ names: [String], in window: XCUIElement) {
        let items = names.map { item(named: $0, in: window) }
        items[0].click()
        for extra in items.dropFirst() {
            XCUIElement.perform(withKeyModifiers: .command) { extra.click() }
        }
        items[items.count - 1].rightClick()
    }

    private func run(_ title: String, on names: [String], expect expected: String, in window: XCUIElement? = nil,
                     timeout: TimeInterval = 15) throws {
        let window = window ?? openFolder(Self.lab)
        rightClick(names, in: window)
        clearPasteboard()
        choose("Scripts", title)
        try expectPasteboard(expected, timeout: timeout)
    }

    private func waitForPasteboard(prefix: String, timeout: TimeInterval = 15) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let text = NSPasteboard.general.string(forType: .string), text.hasPrefix(prefix) { return text }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        XCTFail("The clipboard never started with \(prefix)")
        return ""
    }
}
