import AppKit
import ApplicationServices
import XCTest

/// Evidence for a UI grading round (the UI guidelines full audit): screenshots of every screen
/// at its typical and minimum sizes, the menus, keyboard walks, and flow runs that record where
/// each core element sits at every step of the main tasks. Runs only in the VM, and only when
/// asked: `RIGHTCLICKENTRIES_GRADING=1 scripts/vm-check.sh <dir>`.
///
/// Every attachment is named `<appearance>-<name>`; flow measurements are JSON attachments named
/// `<appearance>-flow-<task>.json`.
@MainActor
final class GradingTests: XCTestCase, FinderDriving {
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)
    static let fixtures = FinderMenuTests.fixtures

    var appearance: String {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        return style == "Dark" ? "dark" : "light"
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FT_GRADING"] == "1", "Grading captures run only on request")
        continueAfterFailure = true
        finder.activate()
    }

    override func tearDown() async throws {
        finder.typeKey(.escape, modifierFlags: [])
        finder.activate()
        finder.typeKey("w", modifierFlags: [.command, .option])
    }

    // MARK: Appearance

    /// A dark run switches the whole system to Dark Mode first, the way a person does: in
    /// System Settings ▸ Appearance. (Setting the preference from a script doesn’t switch the
    /// running system.)
    func testG00_appearance() throws {
        guard ProcessInfo.processInfo.environment["FT_APPEARANCE"] == "dark" else { return }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Appearance-Settings.extension")!)
        let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 30), "System Settings didn’t open")
        let dark = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Dark' OR title == 'Dark'")).firstMatch
        XCTAssertTrue(dark.waitForExistence(timeout: 30), "No Dark choice in Appearance")
        dark.click()
        sleep(3)
        capture(XCUIScreen.main, "appearance-switched")
        settings.terminate()
        XCTAssertEqual(appearance, "dark", "The system didn’t switch to Dark Mode")
    }

    // MARK: Main window

    /// Every section at the default size, at the minimum size, and tiled to the left half.
    func testG01_mainWindowSections() throws {
        let main = openMain("menu")
        sleep(2)
        let typical = main.frame
        note("main window opens at \(describe(typical))")
        let sections = ["menu", "scripts", "templates", "undo", "setup", "guide"]
        for section in sections {
            selectSection(section, in: main)
            sleep(1)
            capture(main, "main-\(section)-typical")
        }
        capture(XCUIScreen.main, "main-window-on-screen")

        // Content scrolled under the toolbar, where the bar’s legibility shows (APPEAR-08).
        for section in ["menu", "guide"] {
            selectSection(section, in: main)
            sleep(1)
            // Scroll the pane's content (right of the sidebar) by pointing at it: the editor's
            // rule, or the guide's command list (its detail card is too short to scroll).
            let content = main.coordinate(withNormalizedOffset: CGVector(dx: section == "guide" ? 0.28 : 0.55, dy: 0.6))
            content.hover()
            content.scroll(byDeltaX: 0, deltaY: -400)
            sleep(1)
            capture(main, "main-\(section)-scrolled")
        }

        // A quarter of this 1920 × 1200 pt screen is smaller than the window’s minimum, so the
        // Top Left tile leaves it at its minimum size.
        tile(main, "Top Left")
        note("main window after Top Left tile (its minimum): \(describe(main.frame))")
        for section in sections {
            selectSection(section, in: main)
            sleep(1)
            capture(main, "main-\(section)-minimum")
        }
        tile(main, "Left")
        note("main window after Left tile: \(describe(main.frame))")
        selectSection("menu", in: main)
        sleep(1)
        capture(XCUIScreen.main, "main-tiled-left-screen")
        capture(main, "main-menu-tiled-left")
        main.typeKey("w", modifierFlags: .command)
    }

    /// The Settings window’s two tabs.
    func testG08_settingsWindow() throws {
        let main = openMain("menu")
        sleep(1)
        main.typeKey(",", modifierFlags: .command)
        let general = hostWindow("General")
        sleep(1)
        note("settings General: \(describe(general.frame))")
        capture(general, "settings-general")
        general.toolbars.buttons["Shortcuts"].click()
        let shortcuts = hostWindow("Shortcuts")
        sleep(1)
        note("settings Shortcuts: \(describe(shortcuts.frame))")
        capture(shortcuts, "settings-shortcuts")
        shortcuts.typeKey("w", modifierFlags: .command)
        main.typeKey("w", modifierFlags: .command)
    }

    /// The menu preview with View ▸ Make Text Bigger, and lists with a selected row in the
    /// focused window, where secondary text sits on the accent colour.
    func testG15_biggerTextAndSelectedRows() throws {
        let main = openMain("menu")
        func textSize(_ command: String) {
            host.menuBars.menuBarItems["View"].click()
            host.menuBars.menuItems[command].click()
        }
        let preview = main.descendants(matching: .any)["menu-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "No menu preview")
        let line = preview.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Copy Path' OR value BEGINSWITH 'Copy Path'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5), "No Copy Path in the preview")
        let normal = line.frame.height
        capture(main, "main-menu-text-normal")
        for _ in 0..<3 { textSize("Make Text Bigger") }
        sleep(1)
        capture(main, "main-menu-text-bigger")
        let bigger = line.frame.height
        for _ in 0..<3 { textSize("Make Text Smaller") }
        XCTAssertGreaterThan(bigger, normal, "The menu preview didn’t grow with the text size")

        selectSection("scripts", in: main)
        let script = main.staticTexts.matching(NSPredicate(format: "label == 'Count Lines' OR value == 'Count Lines'")).firstMatch
        XCTAssertTrue(script.waitForExistence(timeout: 5), "No Count Lines script")
        script.click()
        sleep(1)
        capture(main, "main-scripts-selected-row")
        main.typeKey("w", modifierFlags: .command)

        let roomy = openFolder(FinderMenuTests.roomy)
        rightClick(emptySpace(in: roomy), until: "Show Sizes…")
        choose("Show Sizes…")
        let sizes = hostWindow("Show Sizes: Roomy")
        _ = sizes.descendants(matching: .any)["size-list"].waitForExistence(timeout: 20)
        sizes.typeKey(.downArrow, modifierFlags: [])
        sleep(1)
        capture(sizes, "sizes-selected-row")
        sizes.typeKey("w", modifierFlags: .command)
    }

    /// The Finder Menu editor’s states: a selected rule, the Add menu, the command picker, a
    /// submenu row, the More menu, and an item’s ⓘ popover.
    func testG02_menuEditorStates() throws {
        let main = openMain("menu")
        sleep(1)
        control("add-item", orLabel: "Add", in: main).click()
        sleep(1)
        capture(XCUIScreen.main, "editor-add-menu")
        main.menuItems["Command…"].click()
        let picker = main.sheets.firstMatch
        if picker.waitForExistence(timeout: 5) {
            capture(picker, "editor-command-picker")
            picker.typeKey(.escape, modifierFlags: [])
        }
        control("menu-more", orLabel: "More", in: main).click()
        sleep(1)
        capture(XCUIScreen.main, "editor-more-menu")
        host.typeKey(.escape, modifierFlags: [])
        let info = main.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'about' OR label CONTAINS[c] 'info' OR label == 'More Info'")).firstMatch
        if info.waitForExistence(timeout: 2) {
            info.click()
            sleep(1)
            capture(XCUIScreen.main, "editor-info-popover")
            host.typeKey(.escape, modifierFlags: [])
        }
        attach(main.debugDescription, named: "\(appearance)-tree-main-menu-editor.txt")
        main.typeKey("w", modifierFlags: .command)
    }

    /// The app’s menu bar, each menu open, and the menu bar extra.
    func testG03_menus() throws {
        let main = openMain("setup")
        sleep(1)
        attach(host.menuBars.firstMatch.debugDescription, named: "\(appearance)-tree-menu-bar.txt")
        let items = host.menuBars.firstMatch.menuBarItems.allElementsBoundByIndex.map(\.title)
        note("menu bar: \(items.joined(separator: " | "))")
        for title in items where !title.isEmpty && title != "Apple" {
            if openMenuBarItem(title) {
                sleep(1)
                capture(XCUIScreen.main, "menu-\(title)")
                // The open menu's items as text (the bar's tree above is taken with every menu closed).
                attach(host.menuBars.firstMatch.menuBarItems[title].debugDescription, named: "\(appearance)-tree-menu-\(title).txt")
                host.typeKey(.escape, modifierFlags: [])
            }
        }
        // The menus keep their items in every section and dim what doesn't apply (above, with
        // Setup in front). Here the same menus where their section's items apply: Rule in the
        // Finder Menu section, File with a script selected in Scripts.
        for (section, title, name) in [("menu", "Rule", "Rule"), ("scripts", "File", "File-scripts")] {
            selectSection(section, in: main)
            sleep(1)
            if openMenuBarItem(title) {
                sleep(1)
                capture(XCUIScreen.main, "menu-\(name)")
                attach(host.menuBars.firstMatch.menuBarItems[title].debugDescription, named: "\(appearance)-tree-menu-\(name).txt")
                host.typeKey(.escape, modifierFlags: [])
            }
        }
        main.typeKey("w", modifierFlags: .command)
        sleep(1)
        let status = host.statusItems.firstMatch
        if status.waitForExistence(timeout: 5) {
            status.click()
            sleep(1)
            capture(XCUIScreen.main, "menu-bar-extra")
            attach(status.debugDescription, named: "\(appearance)-tree-menu-bar-extra.txt")
            host.typeKey(.escape, modifierFlags: [])
        }
    }

    /// Finder’s context menu for a file, a folder and empty space, and two submenus.
    func testG04_finderContextMenus() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "alpha.txt", in: window)
        file.click()
        rightClick(file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Copy Path")
        sleep(1)
        capture(XCUIScreen.main, "finder-menu-file")
        menuItem("Copy Path").hover()
        sleep(1)
        capture(XCUIScreen.main, "finder-menu-copy-path")
        finder.typeKey(.escape, modifierFlags: [])
        finder.typeKey(.escape, modifierFlags: [])
        let folder = item(named: "Folder", in: window)
        folder.click()
        rightClick(folder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Copy Path")
        sleep(1)
        capture(XCUIScreen.main, "finder-menu-folder")
        finder.typeKey(.escape, modifierFlags: [])
        let roomy = openFolder(FinderMenuTests.roomy)
        rightClick(emptySpace(in: roomy), until: "New File")
        sleep(1)
        capture(XCUIScreen.main, "finder-menu-empty-space")
        menuItem("New File").hover()
        sleep(1)
        capture(XCUIScreen.main, "finder-menu-new-file")
        finder.typeKey(.escape, modifierFlags: [])
        finder.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Command windows

    private func openCommand(_ names: [String], _ command: String..., title: String) -> XCUIElement {
        let window = openFolder(Self.fixtures)
        let first = item(named: names[0], in: window)
        first.click()
        for name in names.dropFirst() {
            XCUIElement.perform(withKeyModifiers: .command) { item(named: name, in: window).click() }
        }
        rightClick(item(named: names.last!, in: window).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: command[0])
        choose(path: command)
        return hostWindow(title)
    }

    /// Opens a command window at its default size and captures it. Minimum sizes are captured
    /// separately, by testG50 and testG51.
    private func both(_ kind: String, _ name: String, open: () -> XCUIElement) -> XCUIElement {
        let window = open()
        sleep(2)
        note("\(name) opens at \(describe(window.frame))")
        capture(window, "\(name)-typical")
        return window
    }

    func testG05_attributeWindows() throws {
        let dates = both("dates", "dates") { openCommand(["dates.txt"], "Change Dates…", title: "Change Dates: dates.txt") }
        dates.checkBoxes["Modified"].click()
        capture(dates, "dates-editing")
        dates.typeKey(.escape, modifierFlags: [])

        let perms = both("permissions", "permissions") { openCommand(["perms.txt"], "Permissions…", title: "Permissions: perms.txt") }
        perms.typeKey(.escape, modifierFlags: [])

        let acl = both("acl", "access-control") { openCommand(["acl.txt"], "Access Control…", title: "Access Control: acl.txt") }
        acl.buttons["Add entry"].click()
        sleep(1)
        capture(acl, "access-control-entry")
        acl.radioButtons["Who Can Do What"].firstMatch.click()
        sleep(1)
        capture(acl, "access-control-who")
        // Closing with an unapplied entry asks first (Keep Editing is the default).
        acl.typeKey("w", modifierFlags: .command)
        if host.buttons["Keep Editing"].waitForExistence(timeout: 3) {
            capture(acl, "access-control-close-question")
            // Esc keeps editing, like Cancel in other alerts.
            host.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(host.buttons["Keep Editing"].waitForNonExistence(timeout: 3), "Esc didn't dismiss the close question")
            XCTAssertTrue(acl.exists, "Esc closed the window instead of keeping it")
            acl.typeKey("w", modifierFlags: .command)
        }
        dismissSaveQuestion()

        let inherited = both("acl", "access-control-inherited") {
            let folder = openFolder("\(Self.fixtures)/Inherited")
            rightClick(item(named: "inherited.txt", in: folder).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Access Control…")
            choose("Access Control…")
            return hostWindow("Access Control: inherited.txt")
        }
        inherited.typeKey("w", modifierFlags: .command)
    }

    func testG06_inspectWindows() throws {
        let sums = both("checksums", "checksums") { openCommand(["abc.txt", "alpha.txt"], "Checksums…", title: "Checksums: 2 Items") }
        sums.typeKey("w", modifierFlags: .command)

        let script = both("script", "script-output") {
            let window = openCommand(["abc.txt"], "Scripts", "Count Lines", title: "Count Lines")
            _ = window.staticTexts["Finished"].waitForExistence(timeout: 15)
            return window
        }
        script.typeKey("w", modifierFlags: .command)

        let sizes = both("sizes", "sizes") {
            let roomy = openFolder(FinderMenuTests.roomy)
            rightClick(emptySpace(in: roomy), until: "Show Sizes…")
            choose("Show Sizes…")
            let window = hostWindow("Show Sizes: Roomy")
            _ = window.descendants(matching: .any)["size-list"].waitForExistence(timeout: 20)
            return window
        }
        sizes.typeKey("w", modifierFlags: .command)
    }

    func testG07_compareAndUndoWindows() throws {
        let compare = both("compare", "compare-folders") {
            let pair = openFolder("\(Self.fixtures)/SyncPair")
            item(named: "SyncL", in: pair).click()
            finder.typeKey("a", modifierFlags: .command)
            rightClick(item(named: "SyncR", in: pair).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Compare Folders…")
            choose("Compare Folders…")
            return hostWindow("Compare Folders: SyncL and SyncR")
        }
        compare.typeKey("w", modifierFlags: .command)

        // The Undo section with something in it.
        let main = openMain("undo")
        sleep(1)
        capture(main, "main-undo-with-items")
        main.typeKey("w", modifierFlags: .command)
    }

    // MARK: Flows

    /// Batch Rename: open → type the find text one key at a time → type the replacement →
    /// Rename → the window closes → Undo from Finder's menu.
    func testG10_flowBatchRename() throws {
        let flow = FlowRecorder(task: "batch-rename", appearance: appearance)
        let window = openFolder(Self.fixtures)
        item(named: "ren-a.txt", in: window).click()
        XCUIElement.perform(withKeyModifiers: .command) { item(named: "ren-b.txt", in: window).click() }
        item(named: "ren-b.txt", in: window).rightClick()
        let started = Date()
        choose("Batch Rename…")
        let rename = hostWindow("Batch Rename: 2 Items")
        flow.timing("open window", ms: Date().timeIntervalSince(started) * 1000)
        let core: [String: XCUIElement] = [
            "window": rename,
            "find": rename.textFields["rule-find"],
            "replacement": rename.textFields["rule-replacement"],
            "preview": rename.descendants(matching: .any)["rename-preview"].firstMatch,
            "rename": rename.buttons["rename-apply"],
        ]
        sleep(1)
        flow.step("open", caused: true, core, focus: focused(in: host), value: nil)
        capture(rename, "flow-rename-01-open")
        rename.textFields["rule-find"].click()
        flow.step("click find", caused: true, core, focus: focused(in: host), value: rename.textFields["rule-find"].stringValue)
        for (index, key) in "ren-".enumerated() {
            let typed = Date()
            rename.textFields["rule-find"].typeText(String(key))
            flow.step("type find \(index + 1)", caused: true, core, focus: focused(in: host), value: rename.textFields["rule-find"].stringValue)
            flow.timing("keystroke to field", ms: Date().timeIntervalSince(typed) * 1000)
        }
        sleep(1)
        flow.step("preview settled", caused: false, core, focus: focused(in: host), value: rename.textFields["rule-find"].stringValue)
        capture(rename, "flow-rename-02-find")
        rename.textFields["rule-replacement"].click()
        rename.textFields["rule-replacement"].typeText("done-")
        sleep(1)
        flow.step("typed replacement", caused: true, core, focus: focused(in: host), value: rename.textFields["rule-replacement"].stringValue)
        capture(rename, "flow-rename-03-ready")
        let applied = Date()
        rename.buttons["rename-apply"].click()
        let closed = rename.waitForNonExistence(timeout: 10)
        flow.timing("rename until window closes", ms: Date().timeIntervalSince(applied) * 1000)
        flow.event("window closed after Rename: \(closed)")
        capture(XCUIScreen.main, "flow-rename-04-done")
        let renamed = item(named: "done-a.txt", in: window).exists
        flow.event("Finder shows done-a.txt: \(renamed)")

        // Undo from where the change was made: Finder's menu offers it while it can be undone.
        let renamedItem = item(named: "done-b.txt", in: window)
        renamedItem.click()
        rightClick(renamedItem.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Undo Rename 2 Items")
        sleep(1)
        capture(XCUIScreen.main, "flow-rename-05-finder-undo")
        let undo = finder.menuItems.matching(NSPredicate(format: "identifier == 'executePlugInCommand:' AND title BEGINSWITH 'Undo '")).firstMatch
        flow.event("Finder's menu offers: \(undo.exists ? undo.title : "no Undo item")")
        if undo.exists { undo.click() } else { finder.typeKey(.escape, modifierFlags: []) }
        let back = openFolder(Self.fixtures)
        flow.event("after Undo, ren-a.txt is back: \(itemQuery(named: "ren-a.txt", in: back).waitForExistence(timeout: 10))")
        flow.save(into: self)
    }

    /// Checksums of a large file: the digests arrive late. While they’re pending, type into
    /// the paste field, then check the field kept what was typed and didn’t move (FLOW-01, -03).
    func testG11_flowChecksumsLateResult() throws {
        let flow = FlowRecorder(task: "checksums", appearance: appearance)
        let window = openFolder("\(Self.fixtures)/Big")
        let file = item(named: "big.iso", in: window)
        file.click()
        file.rightClick()
        let started = Date()
        choose("Checksums…")
        let sums = hostWindow("Checksums: big.iso")
        flow.timing("open window", ms: Date().timeIntervalSince(started) * 1000)
        let paste = sums.descendants(matching: .any)["checksum-paste"].firstMatch
        let core: [String: XCUIElement] = ["window": sums, "paste": paste]
        flow.step("open, hashing", caused: true, core, focus: focused(in: host), value: paste.stringValue)
        capture(sums, "flow-checksums-01-hashing")
        paste.click()
        paste.typeText("d41d8")
        flow.step("typed while hashing", caused: true, core, focus: focused(in: host), value: paste.stringValue)
        let copy = sums.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Copy '")).firstMatch
        let done = copy.waitForExistence(timeout: 60)
        flow.timing("digests arrive after open", ms: Date().timeIntervalSince(started) * 1000)
        flow.step("digests arrived", caused: false, core, focus: focused(in: host), value: paste.stringValue)
        flow.event("digests shown: \(done); paste field kept \"\(paste.stringValue ?? "")\"")
        capture(sums, "flow-checksums-02-done")
        paste.typeText("x")
        flow.step("typed after", caused: true, core, focus: focused(in: host), value: paste.stringValue)
        // Not a checksum (an x), told apart from a real mismatch.
        capture(sums, "flow-checksums-03-not-a-checksum")
        // A well-formed MD5 that matches nothing, pasted over it.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("0123456789abcdef0123456789abcdef", forType: .string)
        paste.typeKey("a", modifierFlags: .command)
        paste.typeKey("v", modifierFlags: .command)
        flow.step("pasted a digest", caused: true, core, focus: focused(in: host), value: paste.stringValue)
        capture(sums, "flow-checksums-04-mismatch")
        sums.typeKey("w", modifierFlags: .command)
        // Closing with a pasted checksum asks first.
        dismissSaveQuestion()
        flow.save(into: self)
    }

    /// Compare Folders: the comparison arrives after the window opens.
    func testG12_flowCompareFolders() throws {
        let flow = FlowRecorder(task: "compare-folders", appearance: appearance)
        let pair = openFolder("\(Self.fixtures)/SyncPair")
        item(named: "SyncL", in: pair).click()
        finder.typeKey("a", modifierFlags: .command)
        item(named: "SyncR", in: pair).rightClick()
        let started = Date()
        choose("Compare Folders…")
        let compare = hostWindow("Compare Folders: SyncL and SyncR")
        flow.timing("open window", ms: Date().timeIntervalSince(started) * 1000)
        let list = compare.descendants(matching: .any)["Differences"].firstMatch
        let core: [String: XCUIElement] = ["window": compare, "list": list]
        flow.step("open", caused: true, core, focus: focused(in: host), value: nil)
        let row = compare.staticTexts.matching(NSPredicate(format: "value == 'only-left.txt' OR label == 'only-left.txt'")).firstMatch
        let arrived = row.waitForExistence(timeout: 20)
        flow.timing("comparison ready after open", ms: Date().timeIntervalSince(started) * 1000)
        flow.step("comparison arrived", caused: false, core, focus: focused(in: host), value: nil)
        flow.event("differences listed: \(arrived)")
        capture(compare, "flow-compare-01-ready")
        compare.typeKey("w", modifierFlags: .command)
        flow.save(into: self)
    }

    /// Show Sizes: rows arrive while the scan runs; drill into a folder and back.
    func testG13_flowShowSizes() throws {
        let flow = FlowRecorder(task: "show-sizes", appearance: appearance)
        let window = openFolder(Self.fixtures)
        let folder = item(named: "SyncPair", in: window)
        folder.click()
        rightClick(folder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Show Sizes…")
        let started = Date()
        choose("Show Sizes…")
        let sizes = hostWindow("Show Sizes: SyncPair")
        flow.timing("open window", ms: Date().timeIntervalSince(started) * 1000)
        let list = sizes.descendants(matching: .any)["size-list"].firstMatch
        let core: [String: XCUIElement] = ["window": sizes, "list": list]
        flow.step("open, scanning", caused: true, core, focus: focused(in: host), value: nil)
        capture(sizes, "flow-sizes-01-scanning")
        let done = list.waitForExistence(timeout: 30)
        flow.timing("scan done after open", ms: Date().timeIntervalSince(started) * 1000)
        sleep(1)
        flow.step("scan done", caused: false, core, focus: focused(in: host), value: nil)
        flow.event("list shown: \(done)")
        capture(sizes, "flow-sizes-02-done")
        let big = sizes.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'SyncL' OR value CONTAINS 'SyncL'")).firstMatch
        if big.waitForExistence(timeout: 3) {
            big.doubleClick()
            sleep(1)
            flow.step("drilled into SyncL", caused: true, core, focus: focused(in: host), value: nil)
            capture(sizes, "flow-sizes-03-drilled")
        }
        sizes.typeKey("w", modifierFlags: .command)
        flow.save(into: self)
    }

    /// The Finder Menu editor: add a command and enable the rule to show it in the preview.
    func testG14_flowMenuEditor() throws {
        let flow = FlowRecorder(task: "menu-editor", appearance: appearance)
        let main = openMain("menu")
        sleep(1)
        let core: [String: XCUIElement] = [
            "window": main,
            "new-rule": main.descendants(matching: .any)["add-rule"].firstMatch,
            "add-item": main.descendants(matching: .any)["add-item"].firstMatch,
            "preview": main.descendants(matching: .any)["menu-preview"].firstMatch,
            "rule-name": main.descendants(matching: .any)["rule-name"].firstMatch,
        ]
        flow.step("open", caused: true, core, focus: focused(in: host), value: nil)
        capture(main, "flow-editor-01-open")
        control("add-rule", orLabel: "New Rule", in: main).click()
        sleep(1)
        flow.step("new rule", caused: true, core, focus: focused(in: host), value: nil)
        capture(main, "flow-editor-02-new-rule")
        control("add-item", orLabel: "Add", in: main).click()
        main.menuItems["Command…"].click()
        let picker = main.sheets.firstMatch
        if picker.waitForExistence(timeout: 5) {
            picker.typeText("Checksums")
            sleep(1)
            control("command-checksums", orLabel: "Checksums…", in: picker).doubleClick()
            if picker.exists { control("add-command", orLabel: "Add", in: picker).click() }
        }
        control("rule-enabled-1", orLabel: "Use the rule New Rule in Finder’s menu", in: main).click()
        sleep(1)
        flow.step("added Checksums", caused: true, core, focus: focused(in: host), value: nil)
        capture(main, "flow-editor-03-added")
        // Leave the menu as it was.
        let reset = host.menuItems["Reset Finder Menu to Standard"]
        for _ in 1...3 where !reset.exists {
            control("menu-more", orLabel: "More", in: main).click()
            _ = reset.waitForExistence(timeout: 3)
        }
        // No question: Edit ▸ Undo brings the rules back.
        if reset.exists { reset.click() }
        sleep(1)
        flow.step("reset", caused: true, core, focus: focused(in: host), value: nil)
        capture(main, "flow-editor-04-reset")
        main.typeKey("w", modifierFlags: .command)
        flow.save(into: self)
    }

    // MARK: Timing and keyboard

    /// Tab through the main window, recording what has focus after each press.
    func testG30_keyboardWalkMain() throws {
        let main = openMain("menu")
        sleep(1)
        var walk = ["opened: \(focused(in: main) ?? "nothing")"]
        for press in 1...12 {
            main.typeKey(.tab, modifierFlags: [])
            walk.append("\(press): \(focused(in: main) ?? "nothing")")
        }
        attach(walk.joined(separator: "\n"), named: "\(appearance)-keyboard-main-menu-editor.txt")
        capture(main, "keyboard-main-after-tabs")
        attach(main.debugDescription, named: "\(appearance)-tree-main-window.txt")
        main.typeKey("w", modifierFlags: .command)
    }

    /// The same in the Rename window, starting from where it puts focus when it opens.
    func testG31_keyboardWalkRename() throws {
        let rename = openCommand(["alpha.txt"], "Batch Rename…", title: "Batch Rename: alpha.txt")
        sleep(1)
        var walk = ["opened: \(focused(in: rename) ?? "nothing")"]
        for press in 1...10 {
            rename.typeKey(.tab, modifierFlags: [])
            walk.append("\(press): \(focused(in: rename) ?? "nothing")")
        }
        attach(walk.joined(separator: "\n"), named: "\(appearance)-keyboard-rename.txt")
        capture(rename, "keyboard-rename-after-tabs")
        attach(rename.debugDescription, named: "\(appearance)-tree-rename-window.txt")
        rename.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Accessibility display settings

    /// Light runs end with Increase Contrast on, then Reduce Transparency as well (APPEAR-03).
    func testG60_contrastAndTransparency() throws {
        guard ProcessInfo.processInfo.environment["FT_APPEARANCE"] != "dark" else { return }
        let main = openMain("menu")
        sleep(1)
        for (setting, name) in [("Increase contrast", "increase-contrast"), ("Reduce transparency", "both-settings")] {
            guard toggleDisplaySetting(setting) else { continue }
            host.activate()
            for section in ["menu", "scripts", "setup"] {
                selectSection(section, in: main)
                sleep(1)
                capture(main, "\(name)-main-\(section)")
            }
            let status = host.statusItems.firstMatch
            if status.waitForExistence(timeout: 5) {
                status.click()
                sleep(1)
                capture(XCUIScreen.main, "\(name)-menu-bar-extra")
                host.typeKey(.escape, modifierFlags: [])
            }
        }
        main.typeKey("w", modifierFlags: .command)
    }

    /// Turns on a switch in System Settings ▸ Accessibility ▸ Display.
    private func toggleDisplaySetting(_ label: String) -> Bool {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Display")!)
        let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")
        guard settings.wait(for: .runningForeground, timeout: 30) else { note("System Settings didn’t open"); return false }
        // The switches don’t carry their row’s text as a label, so find the text, then the
        // switch level with it.
        let text = settings.staticTexts[label]
        if !text.waitForExistence(timeout: 20) {
            // The first open can land before the Display page is ready; ask again.
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Display")!)
        }
        guard text.waitForExistence(timeout: 20) else {
            capture(XCUIScreen.main, "debug-no-\(label)")
            note("no \(label) row in Accessibility ▸ Display")
            return false
        }
        let candidates = settings.switches.allElementsBoundByIndex + settings.checkBoxes.allElementsBoundByIndex
            + settings.toggles.allElementsBoundByIndex
        guard let toggle = candidates.min(by: { abs($0.frame.midY - text.frame.midY) < abs($1.frame.midY - text.frame.midY) }),
              abs(toggle.frame.midY - text.frame.midY) < 12 else {
            capture(XCUIScreen.main, "debug-no-\(label)")
            note("no switch beside \(label)")
            return false
        }
        if (toggle.value as? Int ?? 0) == 0 && (toggle.value as? String ?? "0") == "0" { toggle.click() }
        sleep(3)
        capture(XCUIScreen.main, "settings-\(label.replacingOccurrences(of: " ", with: "-"))")
        return true
    }

    // MARK: Minimum sizes

    /// Relaunches the app with a tiny saved frame for every kind of command window, passed as
    /// launch arguments (the sandboxed test runner can’t write the app’s preferences). Each
    /// window the app opens is then enlarged to its own minimum (App/WindowManager.swift).
    private func relaunchWithTinyFrames() {
        host.terminate()
        let kinds = ["dates", "permissions", "acl", "checksums", "script", "sizes", "compare", "rename"]
        host.launchArguments = ["-RightClickEntries.openSection", "none"]
            + kinds.flatMap { ["-NSWindow Frame RightClickEntries \($0)", "400 400 120 120 0 0 1920 1200 "] }
        host.launch()
        sleep(3)
        // Finder’s first context menu after the relaunch can come up before the extension
        // answers; open and dismiss one so the captures don’t start on it.
        if !extensionAnswers() {
            // Relaunching re-registers the app's Finder Sync extension, and Finder sometimes
            // stays detached from the new extension process. Quitting Finder (launchd starts it
            // again) makes it attach.
            finder.terminate()
            sleep(3)
            finder.activate()
            sleep(5)
            _ = extensionAnswers()
        }
    }

    /// Opens a context menu in the fixtures folder and says whether the extension's items are in it.
    private func extensionAnswers() -> Bool {
        let window = openFolder(Self.fixtures)
        rightClick(item(named: "alpha.txt", in: window).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Copy Path")
        let answered = finder.menuItems.matching(NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == 'Copy Path'")).firstMatch.exists
        finder.typeKey(.escape, modifierFlags: [])
        return answered
    }

    private func minimum(_ name: String, _ window: XCUIElement) {
        sleep(2)
        note("\(name) at its minimum: \(describe(window.frame))")
        capture(window, "\(name)-minimum")
        window.typeKey("w", modifierFlags: .command)
        dismissSaveQuestion()
    }

    func testG50_minimumSizesAttributes() throws {
        relaunchWithTinyFrames()
        minimum("dates", openCommand(["dates.txt"], "Change Dates…", title: "Change Dates: dates.txt"))
        minimum("permissions", openCommand(["perms.txt"], "Permissions…", title: "Permissions: perms.txt"))
        minimum("access-control", openCommand(["acl.txt"], "Access Control…", title: "Access Control: acl.txt"))
        minimum("checksums", openCommand(["abc.txt", "alpha.txt"], "Checksums…", title: "Checksums: 2 Items"))
        minimum("rename", openCommand(["ren-a.txt", "ren-b.txt"], "Batch Rename…", title: "Batch Rename: 2 Items"))
    }

    func testG51_minimumSizesFolders() throws {
        relaunchWithTinyFrames()
        let script = openCommand(["abc.txt"], "Scripts", "Count Lines", title: "Count Lines")
        _ = script.staticTexts["Finished"].waitForExistence(timeout: 15)
        minimum("script-output", script)
        let roomy = openFolder(FinderMenuTests.roomy)
        rightClick(emptySpace(in: roomy), until: "Show Sizes…")
        choose("Show Sizes…")
        let sizes = hostWindow("Show Sizes: Roomy")
        _ = sizes.descendants(matching: .any)["size-list"].waitForExistence(timeout: 20)
        minimum("sizes", sizes)
        let pair = openFolder("\(Self.fixtures)/SyncPair")
        item(named: "SyncL", in: pair).click()
        finder.typeKey("a", modifierFlags: .command)
        rightClick(item(named: "SyncR", in: pair).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), until: "Compare Folders…")
        choose("Compare Folders…")
        minimum("compare-folders", hostWindow("Compare Folders: SyncL and SyncR"))
    }

    // MARK: Helpers

    private func capture(_ element: XCUIScreenshotProviding, _ name: String) {
        let shot = XCTAttachment(screenshot: element.screenshot())
        shot.name = "\(appearance)-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func note(_ text: String) {
        attach(text, named: "\(appearance)-note-\(name)-\(UUID().uuidString.prefix(4)).txt")
    }

    private func describe(_ rect: CGRect) -> String {
        "x \(Int(rect.minX)) y \(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height)) pt"
    }

    private func describe(_ size: CGSize) -> String { "\(Int(size.width))×\(Int(size.height))" }

    /// Asks the window, through the Accessibility API (as window managers do), to take `size`;
    /// AppKit keeps it within the window’s own minimum size. Dragging an edge with XCUITest
    /// doesn’t resize windows in the VM.
    private func resize(_ window: XCUIElement, to size: CGSize) {
        let before = window.frame
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID).first?.processIdentifier
        else { return }
        let app = AXUIElementCreateApplication(pid)
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        for candidate in (windows as? [AXUIElement]) ?? [] {
            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(candidate, kAXTitleAttribute as CFString, &title)
            guard (title as? String) == window.title else { continue }
            var wanted = size
            if let value = AXValueCreate(.cgSize, &wanted) {
                AXUIElementSetAttributeValue(candidate, kAXSizeAttribute as CFString, value)
            }
        }
        sleep(1)
        if window.frame.size == before.size, before.size != size {
            note("resize of \(window.title) towards \(describe(size)) didn’t change its \(describe(before.size)) frame")
        }
    }

    /// Window ▸ Move & Resize ▸ <arrangement>, with the window frontmost.
    private func tile(_ window: XCUIElement, _ arrangement: String) {
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01)).click()
        guard openMenuBarItem("Window") else { return note("no Window menu") }
        let submenu = host.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Move & Resize'")).firstMatch
        guard submenu.waitForExistence(timeout: 3) else {
            host.typeKey(.escape, modifierFlags: [])
            return note("no Move & Resize in the Window menu")
        }
        submenu.hover()
        let item = submenu.menuItems[arrangement]
        if waitUntilHittable(item) { item.click() } else {
            host.typeKey(.escape, modifierFlags: [])
            note("no \(arrangement) under Move & Resize")
        }
        sleep(2)
    }

    @discardableResult
    private func openMenuBarItem(_ title: String) -> Bool {
        let item = host.menuBars.firstMatch.menuBarItems[title]
        guard item.exists else { return false }
        item.click()
        return true
    }

    /// Right-clicks, and once more if Finder’s menu came up without our items (it sometimes
    /// builds the menu before the extension answers).
    private func rightClick(_ point: XCUICoordinate, until title: String) {
        for attempt in 1...3 {
            point.rightClick()
            let predicate = NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == %@", title)
            if finder.menuItems.matching(predicate).firstMatch.waitForExistence(timeout: 4) { return }
            capture(XCUIScreen.main, "debug-menu-without-\(title)-\(attempt)")
            finder.typeKey(.escape, modifierFlags: [])
            sleep(2)
        }
    }

    private func dismissSaveQuestion() {
        let discard = host.buttons.matching(NSPredicate(format: "title == \"Don’t Apply\" OR title == 'Discard' OR title == 'Discard Changes' OR title == \"Don’t Save\"")).firstMatch
        if discard.waitForExistence(timeout: 2) { discard.click() }
    }

    /// The element with keyboard focus in the app, described by identifier, type and label.
    func focused(in root: XCUIElement) -> String? {
        let element = root.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        guard element.exists else { return nil }
        let id = element.identifier.isEmpty ? "" : "#\(element.identifier) "
        return "\(id)\(element.elementType.rawValue) \(element.label.isEmpty ? element.title : element.label)"
    }
}

extension XCUIElement {
    var stringValue: String? { value as? String }
}

/// One flow’s measurements: each core element’s frame at every step, with its change from the
/// previous step, whether the person caused the step, what had focus and the typed value.
@MainActor
final class FlowRecorder {
    struct Row: Codable {
        var task, appearance, step, element: String
        var x, y, width, height: Double?
        var dx, dy: Double?
        var exists: Bool
        var causedByPerson: Bool
        var focus: String?
        var value: String?
    }

    let task, appearance: String
    private var rows: [Row] = []
    private var timings: [[String: String]] = []
    private var events: [String] = []
    private var last: [String: CGRect] = [:]

    init(task: String, appearance: String) {
        self.task = task
        self.appearance = appearance
    }

    func step(_ step: String, caused: Bool, _ elements: [String: XCUIElement], focus: String?, value: String?) {
        for (name, element) in elements.sorted(by: { $0.key < $1.key }) {
            let exists = element.exists
            let frame = exists ? element.frame : nil
            var row = Row(task: task, appearance: appearance, step: step, element: name, exists: exists,
                          causedByPerson: caused, focus: focus, value: value)
            if let frame {
                row.x = frame.minX; row.y = frame.minY; row.width = frame.width; row.height = frame.height
                if let previous = last[name] {
                    row.dx = frame.minX - previous.minX
                    row.dy = frame.minY - previous.minY
                }
                last[name] = frame
            }
            rows.append(row)
        }
    }

    func timing(_ label: String, ms: Double) { timings.append(["step": label, "ms": String(Int(ms.rounded()))]) }
    func event(_ text: String) { events.append(text) }

    func save(into test: XCTestCase) {
        struct Output: Codable { var rows: [Row]; var timings: [[String: String]]; var events: [String] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = (try? encoder.encode(Output(rows: rows, timings: timings, events: events))) ?? Data()
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "\(appearance)-flow-\(task).json"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}
