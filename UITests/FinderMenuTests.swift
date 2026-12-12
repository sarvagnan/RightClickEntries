import AppKit
import XCTest

/// Drives the real Finder in a throwaway VM (scripts/vm-check.sh). Never run these on your own
/// desktop: they take over the mouse and the clipboard, and they delete fixture files.
///
/// The guest script installs the app, enables the extension, restarts Finder, creates the
/// fixtures below and makes sure the host app is not running before the first test.
@MainActor
final class FinderMenuTests: XCTestCase, FinderDriving {
    static let hostID = "com.sarvagnan.RightClickEntries"
    static let fixtures = "/Users/Shared/RightClickEntriesFixtures"
    static let externalVolume = "/Volumes/FTExternal"
    /// A folder with only a couple of items, so there’s empty space to right-click.
    static let roomy = "/Users/Shared/RightClickEntriesFixtures/Roomy"

    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: hostID)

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
        // A launch from Finder shouldn’t open the Setup window, so the host stays menu-bar-only.
        XCTAssertEqual(hostActivationPolicy, .accessory)
    }

    /// The App Store edition asks for a folder the first time a command works in it, and not
    /// again: the fixtures, the external volume, then the home folder from Setup. The tests
    /// after this one rely on that access, as someone's second use of a command would.
    func test01b_appStoreAsksForEachPlaceOnce() throws {
        try XCTSkipUnless(isAppStore, "The Developer ID edition isn't sandboxed")
        let allow = host.buttons["Allow Access"].firstMatch
        func checksums(of name: String, in folder: String) {
            let window = openFolder(folder)
            let file = item(named: name, in: window)
            file.click()
            file.rightClick()
            choose("Checksums…")
        }
        for (name, folder) in [("abc.txt", Self.fixtures), ("external.txt", Self.externalVolume)] {
            let title = "Checksums: \(name)"
            // Turned down: the command doesn't run.
            checksums(of: name, in: folder)
            XCTAssertTrue(allow.waitForExistence(timeout: 10), "Nothing asked for \(folder)")
            host.buttons["Cancel"].firstMatch.click()
            XCTAssertTrue(allow.waitForNonExistence(timeout: 5), "The access panel stayed open")
            XCTAssertFalse(host.windows[title].exists, "The command ran without access")
            // Allowed: it runs, and the next time nothing asks.
            checksums(of: name, in: folder)
            allowFolderAccessIfAsked(to: URL(filePath: folder).lastPathComponent)
            hostWindow(title).typeKey("w", modifierFlags: .command)
            checksums(of: name, in: folder)
            hostWindow(title).typeKey("w", modifierFlags: .command)
            XCTAssertFalse(allow.exists, "It asked for \(folder) again")
        }

        let main = openMain("setup")
        let granted = main.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'can work in your home folder'")).firstMatch
        XCTAssertFalse(granted.exists, "Nothing has allowed the home folder yet")
        screenshot(main, "Setup without home access")
        let button = main.buttons.matching(NSPredicate(format: "label CONTAINS 'Allow'")).firstMatch
        if !button.waitForExistence(timeout: 5) {
            attach(main.debugDescription, named: "setup tree")
            XCTFail("Setup has no button to allow the home folder")
        }
        // The row is one element for VoiceOver, so its center is the text; the button is in its
        // top-right corner.
        button.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0)).withOffset(CGVector(dx: -50, dy: 13)).click()
        XCTAssertTrue(allow.waitForExistence(timeout: 10), "Setup didn’t ask for the home folder")
        screenshot(host, "Home folder panel")
        allow.click()
        XCTAssertTrue(granted.waitForExistence(timeout: 10), "Setup doesn’t show the home folder as allowed")
        main.typeKey("w", modifierFlags: .command)
    }

    func test02_containerMenuCopiesTheFolder() throws {
        let window = openFolder(Self.roomy)
        clearPasteboard()
        emptySpace(in: window).rightClick()
        choose("Copy Path", "POSIX Path")
        try expectPasteboard(Self.roomy)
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
        try expectPasteboard(#"/Users/Shared/RightClickEntriesFixtures/café\ with\ space.txt"#)

        clearPasteboard()
        file.rightClick()
        choose("Copy Path", "File Name")
        try expectPasteboard("café with space.txt")
    }

    /// Needs the host’s config (templates), so this also proves the extension can read it.
    func test05_newFileFromTemplate() throws {
        let window = openFolder(Self.roomy)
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
            XCTFail("The Checksums window didn’t show the SHA-256")
        }
        host.windows["Checksums: abc.txt"].typeKey("w", modifierFlags: .command)
    }

    func test10_openInTerminal() throws {
        let window = openFolder(Self.roomy)
        emptySpace(in: window).rightClick()
        choose("Open in Terminal")
        let terminal = XCUIApplication(bundleIdentifier: "com.apple.Terminal")
        XCTAssertTrue(terminal.wait(for: .runningForeground, timeout: 15), "Terminal didn’t open")
        terminal.terminate()
    }

    /// Opens System Setup on a clean install with the extension enabled: every check of the
    /// edition should be listed and none should report a problem. It uses the running app;
    /// relaunching it makes Finder reload the extension, which sometimes takes minutes to come back.
    func test11_systemSetupReportsHealthyInstall() throws {
        let window = openMain("setup")
        let shared = ["Finder extension enabled", "App and extension from the same build", "Finder menu saved", "Monitored volumes"]
        // The GitHub edition isn't sandboxed, so it checks which copy pluginkit loads and Full
        // Disk Access; the App Store edition checks the home folder it was allowed instead.
        let developerIDOnly = ["Extension loaded from this copy", "Full Disk Access", "7-Zip"]
        let appStoreOnly = ["Access to your files"]
        func row(_ title: String) -> XCUIElement {
            window.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        }
        for title in shared + (isAppStore ? appStoreOnly : developerIDOnly) {
            XCTAssertTrue(row(title).waitForExistence(timeout: 15), "No \(title) check")
        }
        for title in isAppStore ? developerIDOnly : appStoreOnly {
            XCTAssertFalse(row(title).exists, "The \(isAppStore ? "App Store" : "GitHub") edition shouldn't check \(title)")
        }
        // In the App Store edition, test01b allowed the home folder.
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
        let rename = hostWindow("Batch Rename: 2 Items")
        rename.textFields["rule-find"].click()
        rename.textFields["rule-find"].typeText("ren-")
        rename.textFields["rule-replacement"].click()
        rename.textFields["rule-replacement"].typeText("done-")
        screenshot(rename, "Rename preview")
        rename.buttons["rename-apply"].click()
        XCTAssertTrue(waitForDisappearance(of: "ren-a.txt", in: window))
        XCTAssertTrue(item(named: "done-a.txt", in: window).exists)
        XCTAssertTrue(item(named: "done-b.txt", in: window).exists)

        // Finder's menu offers Undo for the rename, and it puts the names back.
        item(named: "done-b.txt", in: window).rightClick()
        choose("Undo Rename 2 Items")
        XCTAssertTrue(waitForDisappearance(of: "done-a.txt", in: window))
        XCTAssertTrue(item(named: "ren-a.txt", in: window).exists)
        XCTAssertTrue(item(named: "ren-b.txt", in: window).exists)
    }

    func test12b_batchRenameRecoversFromNewDestination() throws {
        let fm = FileManager.default
        // Xcode's sandboxed test runner can read the shared fixtures but cannot write there.
        let folder = fm.temporaryDirectory.appending(path: "Rename-\(UUID())", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }

        let source = folder.appending(path: "before.txt")
        let destination = folder.appending(path: "taken.txt")
        let recovery = folder.appending(path: "recovered.txt")
        let sourceContents = Data("original".utf8)
        let destinationContents = Data("external".utf8)
        try sourceContents.write(to: source)

        let finderWindow = openFolder(folder.path)
        let file = item(named: "before.txt", in: finderWindow)
        file.click()
        file.rightClick()
        choose("Batch Rename…")

        let rename = hostWindow("Batch Rename: before.txt")
        let replacement = rename.textFields["rule-replacement"]
        let apply = rename.buttons["rename-apply"]
        let preview = rename.descendants(matching: .any)["rename-preview"].firstMatch
        func previewElement(containing text: String) -> XCUIElement {
            preview.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
        }
        let collision = previewElement(containing: "An item with this name already exists.")
        rename.textFields["rule-find"].click()
        rename.textFields["rule-find"].typeText("before")
        replacement.click()
        replacement.typeText("taken")
        XCTAssertTrue(previewElement(containing: "taken.txt").waitForExistence(timeout: 5))
        XCTAssertTrue(apply.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertFalse(collision.exists)

        try destinationContents.write(to: destination)
        apply.click()
        XCTAssertTrue(rename.descendants(matching: .any)["failure-note"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(collision.waitForExistence(timeout: 5), "The refreshed preview should flag the new destination")
        XCTAssertFalse(apply.isEnabled)
        XCTAssertEqual(try Data(contentsOf: source), sourceContents)
        XCTAssertEqual(try Data(contentsOf: destination), destinationContents)

        replacement.click()
        replacement.typeKey("a", modifierFlags: .command)
        replacement.typeText("recovered")
        XCTAssertTrue(previewElement(containing: "recovered.txt").waitForExistence(timeout: 5))
        XCTAssertTrue(apply.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertFalse(collision.exists)
        apply.click()
        XCTAssertTrue(rename.waitForNonExistence(timeout: 10))
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: recovery), sourceContents)
        XCTAssertEqual(try Data(contentsOf: destination), destinationContents)
    }

    func test13_changeDates() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "dates.txt", in: window)
        file.click()
        file.rightClick()
        choose("Change Dates…")
        var dates = hostWindow("Change Dates: dates.txt")
        let modified = dates.checkBoxes["Modified"]
        XCTAssertTrue(modified.waitForExistence(timeout: 10))
        modified.click()
        let unix = dates.textFields["unix-modified"]
        unix.doubleClick()
        unix.typeKey("a", modifierFlags: .command)
        unix.typeText("946684800")
        dates.buttons["dates-apply"].click()

        // Read it back through a fresh Dates window. The file is still selected, and
        // clicking it again would start Finder’s inline rename, so only right-click.
        finder.activate()
        file.rightClick()
        choose("Change Dates…")
        dates = hostWindow("Change Dates: dates.txt")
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
        XCTAssertTrue(octal.waitForExistence(timeout: 10))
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
        XCTAssertTrue(reads(symbolic, "Owner can read and write; group has no access; everyone else has no access"), "\(symbolic.debugDescription)")
        perms.typeKey(.escape, modifierFlags: [])
    }

    func test15_compressWithoutExpand() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "zip-me.txt", in: window)
        file.click()
        file.rightClick()
        choose("Compress", "ZIP")
        allowFolderAccessIfAsked()
        let archive = item(named: "zip-me.txt.zip", in: window)
        archive.click()
        archive.rightClick()
        _ = menuItem("Compress")  // the menu is open
        // Finder unpacks archives itself, so the menu doesn't offer Expand. Copy To and Move To
        // were removed: the app doesn't copy or move files.
        for removed in ["Expand", "Copy To", "Move To"] {
            let item = NSPredicate(format: "identifier == 'executePlugInCommand:' AND title == %@", removed)
            XCTAssertFalse(finder.menuItems.matching(item).firstMatch.exists, "Finder’s menu offers \(removed)")
        }
        finder.typeKey(.escape, modifierFlags: [])
    }

    func test17_undoLastFromTheMenuBar() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "dates.txt", in: window)
        file.click()
        file.rightClick()
        choose("Make Symlink")
        XCTAssertTrue(item(named: "dates.txt symlink", in: window).exists)

        let statusItem = host.statusItems.firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5), "No menu bar item")
        statusItem.click()
        // Search only the status item’s menu: the app menu bar has its own Edit ▸ Undo.
        let undo = statusItem.descendants(matching: .menuItem).matching(NSPredicate(format: "title BEGINSWITH 'Undo '")).firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "No Undo item")
        XCTAssertEqual(undo.title, "Undo Make Symlink “dates.txt symlink”")
        undo.click()
        XCTAssertTrue(waitForDisappearance(of: "dates.txt symlink", in: window))
        XCTAssertTrue(item(named: "dates.txt", in: window).exists)
    }

    func test17b_appIconAndMenuBarIcon() throws {
        // The menu bar item is an AppKit status item (StatusBarController) whose button VoiceOver
        // reads as “RightClickEntries”, or “RightClickEntries needs attention” while Setup reports
        // a problem. It's square whatever it shows, so its width proves nothing: the glyph must
        // be drawn, in contrast with the menu bar behind it.
        let statusItem = host.statusItems.firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5), "No menu bar item")
        XCTAssertTrue(statusItem.label.hasPrefix("RightClickEntries"), "The menu bar item is labelled “\(statusItem.label)”")
        screenshot(statusItem, "Menu bar icon")
        XCTAssertGreaterThan(Self.brightnessRange(of: statusItem.screenshot().image), 0.3, "The menu bar item has no icon")

        // The layered app icon, as the system draws it in light and dark.
        let app = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.hostID))
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        let generic = NSWorkspace.shared.icon(for: .application)
        func render(_ image: NSImage, _ appearance: NSAppearance.Name) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                image.draw(in: NSRect(x: 0, y: 0, width: 256, height: 256))
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let rep = render(icon, appearance)
            let shot = XCTAttachment(data: rep.representation(using: .png, properties: [:])!, uniformTypeIdentifier: "public.png")
            shot.name = "App icon (\(appearance.rawValue))"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertNotEqual(render(icon, .aqua).bitmapData.map { Data(bytes: $0, count: 256 * 256 * 4) },
                          render(generic, .aqua).bitmapData.map { Data(bytes: $0, count: 256 * 256 * 4) },
                          "The app shows the generic application icon")
    }

    /// The difference between the brightest and darkest pixels, from 0 to 1.
    private static func brightnessRange(of image: NSImage) -> Double {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 0 }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        var (darkest, brightest) = (1.0, 0.0)
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let brightness = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.brightnessComponent else { continue }
                darkest = min(darkest, brightness)
                brightest = max(brightest, brightness)
            }
        }
        return max(0, brightest - darkest)
    }

    // MARK: Phase 3

    func test18_compareFolders() throws {
        // The pair has a folder of its own, so Select All picks exactly the two of them.
        let window = openFolder("\(Self.fixtures)/SyncPair")
        item(named: "SyncL", in: window).click()
        finder.typeKey("a", modifierFlags: .command)
        item(named: "SyncR", in: window).rightClick()
        choose("Compare Folders…")
        allowFolderAccessIfAsked(to: "SyncL")
        allowFolderAccessIfAsked(to: "SyncR")
        let compare = hostWindow("Compare Folders: SyncL and SyncR")
        let onlyLeft = compare.staticTexts.matching(NSPredicate(format: "value == 'only-left.txt' OR label == 'only-left.txt'")).firstMatch
        XCTAssertTrue(onlyLeft.waitForExistence(timeout: 15), "only-left.txt isn’t listed")
        let kind = compare.staticTexts.matching(NSPredicate(format: "value == 'Only on the left' OR label == 'Only on the left'")).firstMatch
        XCTAssertTrue(kind.exists, "only-left.txt isn’t marked Only on the left")
        // a.txt is the same on both sides, so it's counted rather than listed.
        let footer = compare.staticTexts.matching(NSPredicate(format: "value BEGINSWITH '1 difference, 1 item the same'")).firstMatch
        XCTAssertTrue(footer.exists, "The footer doesn’t count 1 difference and 1 item the same")
        screenshot(compare, "Compare Folders")
        // Comparing only reads: nothing offers to change either folder.
        XCTAssertFalse(compare.buttons["Sync"].exists, "Compare Folders still offers Sync")
        compare.typeKey("w", modifierFlags: .command)
        let right = openFolder("\(Self.fixtures)/SyncPair/SyncR")
        XCTAssertTrue(item(named: "a.txt", in: right).exists)
        XCTAssertFalse(itemQuery(named: "only-left.txt", in: right).exists, "Comparing copied a file")
    }

    func test19_scriptWithOutputWindow() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "abc.txt", in: window)
        file.click()
        file.rightClick()
        choose("Scripts", "Count Lines")
        let output = hostWindow("Count Lines")
        let finished = output.staticTexts["Finished"]
        XCTAssertTrue(finished.waitForExistence(timeout: 15), "The script didn’t finish")
        let text = output.textViews.matching(NSPredicate(format: "value CONTAINS 'abc.txt'")).firstMatch
        XCTAssertTrue(text.exists, "No output mentioning abc.txt")
        screenshot(output, "Script output")
        output.typeKey("w", modifierFlags: .command)
    }

    func test20_showSizes() throws {
        let window = openFolder(Self.roomy)
        emptySpace(in: window).rightClick()
        choose("Show Sizes…")
        let sizes = hostWindow("Show Sizes: Roomy")
        let list = sizes.descendants(matching: .any)["size-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 20), "The scan didn’t finish")
        // Rows combine their children for VoiceOver, so the name can be in the label or the value.
        let row = sizes.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'big.bin' OR value CONTAINS 'big.bin'"))
        XCTAssertTrue(row.firstMatch.waitForExistence(timeout: 5), "No big.bin row")
        sizes.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(sizes.buttons["sizes-show"].isEnabled, "The arrow key should select a row without clicking the list first")
        screenshot(sizes, "Sizes")
        // VoiceOver hears which rows open and which folder is open, not only sees a chevron and bold.
        let folder = list.images.matching(NSPredicate(format: "label == 'Folder'")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5), "Nested isn’t marked as a folder")
        folder.doubleClick()
        XCTAssertTrue(list.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'inner.bin' OR value CONTAINS 'inner.bin'")).firstMatch
            .waitForExistence(timeout: 5), "Nested didn’t open")
        XCTAssertTrue(sizes.buttons["Nested"].isSelected, "The open folder isn’t marked in the path")
        XCTAssertFalse(sizes.buttons["Roomy"].isSelected)
        sizes.typeKey("w", modifierFlags: .command)
    }

    func test21_accessControl() throws {
        let window = openFolder(Self.fixtures)
        let file = item(named: "acl.txt", in: window)
        file.click()
        file.rightClick()
        choose("Access Control…")
        let acl = hostWindow("Access Control: acl.txt")
        let add = acl.buttons["Add entry"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: add)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "Access entries didn’t load")
        add.click()
        acl.buttons["acl-apply"].click()
        let undo = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: acl.buttons["acl-apply"])
        XCTAssertEqual(XCTWaiter.wait(for: [undo], timeout: 10), .completed, "Apply didn’t save")
        acl.radioButtons["Who Can Do What"].firstMatch.click()
        let allowed = acl.images.matching(NSPredicate(format: "label == 'Allowed'")).firstMatch
        XCTAssertTrue(allowed.waitForExistence(timeout: 5))
        screenshot(acl, "Access Control")
        acl.typeKey("w", modifierFlags: .command)
    }

    func test22_compareFilesInFileMerge() throws {
        try XCTSkipIf(isAppStore, "The sandbox can't start compare tools")
        let window = openFolder(Self.fixtures)
        item(named: "alpha.txt", in: window).click()
        XCUIElement.perform(withKeyModifiers: .command) { item(named: "abc.txt", in: window).click() }
        item(named: "abc.txt", in: window).rightClick()
        choose("Compare in FileMerge")
        // XCUITest can’t resolve FileMerge inside the VM’s shared Xcode, so look for the process.
        let deadline = Date().addingTimeInterval(30)
        var running: [NSRunningApplication] = []
        while running.isEmpty, Date() < deadline {
            running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.FileMerge")
            if running.isEmpty { Thread.sleep(forTimeInterval: 0.5) }
        }
        XCTAssertFalse(running.isEmpty, "FileMerge didn’t open")
        for process in running { process.terminate() }
    }

    // MARK: Phase 4

    /// The App Store edition can't ask for an administrator: a root-owned file says so up
    /// front, and Apply stays off.
    func test85b_appStoreSaysItCannotAskForAnAdministrator() throws {
        try XCTSkipUnless(isAppStore, "The Developer ID edition asks for an administrator")
        let window = openFolder(Self.fixtures)
        let file = item(named: "root-owned.txt", in: window)
        file.click()
        file.rightClick()
        choose("Permissions…")
        let perms = hostWindow("Permissions: root-owned.txt")
        let reason = perms.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "can’t ask for", "can’t ask for")).firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 10), "Nothing explains why it can’t be changed")
        XCTAssertFalse(perms.buttons["permissions-apply"].isEnabled)
        screenshot(perms, "Permissions without an administrator")
        perms.typeKey(.escape, modifierFlags: [])
    }

    /// A root-owned file: Apply goes through the administrator prompt (the VM’s admin/admin).
    func test85_permissionsAsAdministrator() throws {
        try XCTSkipIf(isAppStore, "App Store apps can't ask for an administrator")
        try XCTSkipIf(ProcessInfo.processInfo.environment["FT_NO_SYSTEM_PROMPTS"] == "1",
                      "This test answers the system administrator prompt")
        let window = openFolder(Self.fixtures)
        let file = item(named: "root-owned.txt", in: window)
        file.click()
        file.rightClick()
        choose("Permissions…")
        var perms = hostWindow("Permissions: root-owned.txt")
        let octal = perms.textFields["octal"]
        XCTAssertTrue(octal.waitForExistence(timeout: 10))
        octal.doubleClick()
        octal.typeKey("a", modifierFlags: .command)
        octal.typeText("640")
        XCTAssertEqual(perms.buttons["permissions-apply"].label, "Apply as Administrator…")
        perms.buttons["permissions-apply"].click()

        let agent = XCUIApplication(bundleIdentifier: "com.apple.SecurityAgent")
        let password = agent.secureTextFields.firstMatch
        if !password.waitForExistence(timeout: 20) {
            attach(agent.debugDescription, named: "security agent")
            XCTFail("No administrator prompt")
        }
        screenshot(agent.windows.firstMatch, "Administrator prompt")
        password.click()
        password.typeText("admin\r")

        sleep(3)
        finder.activate()
        file.rightClick()
        choose("Permissions…")
        perms = hostWindow("Permissions: root-owned.txt")
        let symbolic = perms.staticTexts["symbolic"]
        XCTAssertTrue(symbolic.waitForExistence(timeout: 5))
        XCTAssertTrue(reads(symbolic, "Owner can read and write; group can read; everyone else has no access"), "\(symbolic.debugDescription)")
        perms.typeKey(.escape, modifierFlags: [])
    }

    /// Calls the Copy POSIX Path service the way the Services menu does.
    func test80_servicesCopyPath() throws {
        if !hostIsRunning {
            host.launchArguments = ["-RightClickEntries.openSection", "none"]
            host.launch()
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RightClickEntriesServiceTest"))
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(filePath: "\(Self.fixtures)/abc.txt") as NSURL])
        clearPasteboard()
        XCTAssertTrue(NSPerformService("RightClickEntries: Copy POSIX Path", pasteboard), "The service isn’t registered")
        try expectPasteboard("\(Self.fixtures)/abc.txt")
    }

    /// Runs last: it edits the menu layout, then resets it.
    func test90_menuEditorRulesChangeFindersMenu() throws {
        let settings = openMain("menu")
        control("add-rule", orLabel: "New Rule", in: settings).click()
        control("add-item", orLabel: "Add", in: settings).click()
        settings.menuItems["Command…"].click()
        // The Add Command picker: every command with what it does.
        let picker = settings.sheets.firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "No Add Command picker")
        XCTAssertTrue(picker.staticTexts["Renames many items at once with steps you build, showing every new name first."].exists,
                      "The picker doesn’t explain Batch Rename")
        control("command-rename", orLabel: "Batch Rename…", in: picker).click()
        screenshot(picker, "Add Command")
        control("add-command", orLabel: "Add", in: picker).click()
        // New rules start off, so this click turns it on: Batch Rename shows only if it did.
        control("rule-enabled-1", orLabel: "Use the rule New Rule in Finder’s menu", in: settings).click()
        // Turn off "Everything", the first rule.
        control("rule-enabled-0", orLabel: "Enabled", in: settings).click()
        screenshot(settings, "Menu editor")

        let window = openFolder(Self.fixtures)
        let text = item(named: "abc.txt", in: window)
        text.click()
        text.rightClick()
        XCTAssertTrue(menuItem("Batch Rename…").exists)
        XCTAssertFalse(hasMenuItem("Copy Path"), "Everything is off, so Copy Path shouldn’t show")
        finder.typeKey(.escape, modifierFlags: [])
        let folder = item(named: "Folder", in: window)
        folder.click()
        folder.rightClick()
        XCTAssertFalse(hasMenuItem("Batch Rename…"), "The .txt rule shouldn’t match a folder")
        finder.typeKey(.escape, modifierFlags: [])

        host.activate()
        control("menu-more", orLabel: "More", in: settings).click()
        settings.menuItems["Reset Finder Menu to Standard"].click()
        settings.typeKey("w", modifierFlags: .command)
    }

    func test93_guideGroupsScrollWithCommands() throws {
        let main = openMain("guide")
        // Quarter tiling brings the Guide to its minimum height and makes the list scroll.
        host.menuBars.firstMatch.menuBarItems["Window"].click()
        let tileMenu = host.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Move & Resize'")).firstMatch
        XCTAssertTrue(tileMenu.waitForExistence(timeout: 5))
        tileMenu.hover()
        tileMenu.menuItems["Top Left"].click()

        let commands = main.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.65))
        commands.hover()
        commands.scroll(byDeltaX: 0, deltaY: 650)
        let firstHeading = main.descendants(matching: .any)["guide-group-Paths and Files"].firstMatch
        let firstCommand = main.descendants(matching: .any)["guide-copyPath"].firstMatch
        XCTAssertTrue(firstHeading.waitForExistence(timeout: 5))
        XCTAssertTrue(firstHeading.isHittable)
        let headingTop = firstHeading.frame.minY
        let commandTop = firstCommand.frame.minY
        commands.scroll(byDeltaX: 0, deltaY: -650)

        let heading = main.descendants(matching: .any)["guide-group-Archives"].firstMatch
        let command = main.descendants(matching: .any)["guide-compress"].firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        screenshot(main, "Guide after scrolling")
        attach(main.debugDescription, named: "Scrolled guide accessibility tree")
        // Headings scroll with their commands rather than staying pinned at the top.
        let scrolled = commandTop - firstCommand.frame.minY
        XCTAssertGreaterThan(scrolled, 0, "The command list doesn’t scroll at the Guide’s minimum size")
        XCTAssertEqual(headingTop - firstHeading.frame.minY, scrolled, accuracy: 1,
                       "Paths and Files stays put while its commands scroll")
        XCTAssertTrue(heading.isHittable, "The Archives heading is offscreen")
        XCTAssertTrue(command.isHittable, "Compress is offscreen")
        XCTAssertLessThan(heading.frame.maxY, command.frame.minY, "Archives should appear above Compress")
        main.typeKey("r", modifierFlags: [.function, .control]) // Return to Previous Size
        main.typeKey("w", modifierFlags: .command)
    }

    func test97_ruleNameFinishesOnReturnAndLinesUpWithItsSwitch() throws {
        let main = openMain("menu")
        control("add-rule", orLabel: "New Rule", in: main).click()
        let name = main.textFields["rule-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Renamed Rule\r")
        // Typing after Return must not change the name: the cursor has left the field.
        sleep(1)
        main.typeKey("z", modifierFlags: [])
        XCTAssertEqual(name.value as? String, "Renamed Rule", "Return left the cursor in the rule name")
        // The rule's switch sits level with its name field.
        let toggle = main.descendants(matching: .any)["rule-editor-enabled"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.frame.midY, name.frame.midY, accuracy: 2, "The rule's switch isn't level with its name field")
        control("menu-more", orLabel: "More", in: main).click()
        main.menuItems["Reset Finder Menu to Standard"].click()
        main.typeKey("w", modifierFlags: .command)
    }

    func test95_guideNamesGeneralSettings() throws {
        let main = openMain("guide")
        let search = main.descendants(matching: .any)["Search Commands"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        for (query, command) in [("terminal app", "openInTerminal"), ("FileMerge", "compareFiles")] {
            search.click()
            search.typeKey("a", modifierFlags: .command)
            search.typeText(query)
            let row = main.descendants(matching: .any)["guide-\(command)"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.click()
            let wording = main.staticTexts.matching(NSPredicate(
                format: "label CONTAINS %@ OR value CONTAINS %@", "Settings ▸ General", "Settings ▸ General"
            )).firstMatch
            XCTAssertTrue(wording.waitForExistence(timeout: 5), "The Guide should give the full settings path for \(command)")
        }
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeKey(.delete, modifierFlags: [])
        main.typeKey("w", modifierFlags: .command)
    }

    /// Settings ▸ General: Other… picks any app for Open in Terminal and for editing scripts, and
    /// the Open in Editor list takes an added app and a switched-off editor, which Finder's menu
    /// follows. Remove and Reset put things back.
    func test98_otherAppsAndOpenInEditorList() throws {
        let other = "/System/Applications/Utilities/Script Editor.app"
        let main = openMain("menu")
        var general = openSettings("General", from: main)
        for picker in ["terminal-app", "editor-app"] {
            pick("Other…", in: picker, of: general)
            chooseInPanel(other, button: "Choose", on: general)
            let chosen = general.descendants(matching: .any)[picker].firstMatch
            XCTAssertTrue(chosen.waitForExistence(timeout: 5))
            XCTAssertEqual(chosen.value as? String, "Script Editor", "\(picker) doesn't show the app chosen with Other…")
        }

        // Open in Editor: add Script Editor and turn TextEdit off. (test99 drags to reorder.)
        general.descendants(matching: .any)["open-in-editor-add"].firstMatch.click()
        chooseInPanel(other, button: "Add", on: general)
        let added = general.descendants(matching: .any)["open-in-editor-row-Script Editor"].firstMatch
        let first = general.descendants(matching: .any)["open-in-editor-row-TextEdit"].firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), "Add App… didn't add Script Editor")
        XCTAssertGreaterThan(added.frame.minY, first.frame.minY, "An added app should go to the end")
        let textEdit = general.switches["open-in-editor-TextEdit"].firstMatch
        textEdit.click()
        XCTAssertEqual(textEdit.value as? Int, 0)
        screenshot(general, "Open in Editor list")
        general.typeKey("w", modifierFlags: .command)

        host.menuBars.menuBarItems["File"].click()
        XCTAssertTrue(host.menuItems["Open in Script Editor"].waitForExistence(timeout: 5), "Scripts don't open in the app chosen with Other…")
        host.typeKey(.escape, modifierFlags: [])

        let scriptEditor = XCUIApplication(bundleIdentifier: "com.apple.ScriptEditor2")
        emptySpace(in: openFolder(Self.roomy)).rightClick()
        choose("Open in Script Editor")  // Open in Terminal takes the chosen app's name
        allowFolderAccessIfAsked()
        XCTAssertTrue(scriptEditor.wait(for: .runningForeground, timeout: 15), "Open in Terminal didn't use the app chosen with Other…")
        scriptEditor.terminate()
        let file = item(named: "abc.txt", in: openFolder(Self.fixtures))
        file.click()
        file.rightClick()
        let submenu = menuItem("Open in Editor")
        submenu.hover()
        let listed = menuItem("Script Editor")
        let editors = finder.menuItems.matching(NSPredicate(format: "identifier == 'executePlugInCommand:' AND title != 'Script Editor'"))
        XCTAssertFalse(editors["TextEdit"].exists, "TextEdit is switched off but still in Open in Editor")
        clickSubmenuItem(listed, openedFrom: submenu)
        allowFolderAccessIfAsked()
        XCTAssertTrue(scriptEditor.wait(for: .runningForeground, timeout: 15), "Open in Editor didn't open the added app")
        scriptEditor.terminate()

        // Remove, then Reset back to the editors found on this Mac.
        general = openSettings("General", from: main)
        general.descendants(matching: .any)["open-in-editor-remove-Script Editor"].firstMatch.click()
        XCTAssertTrue(added.waitForNonExistence(timeout: 5), "Remove left Script Editor in the list")
        general.descendants(matching: .any)["open-in-editor-reset"].firstMatch.click()
        let confirm = general.sheets.firstMatch.buttons["Reset"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Reset didn't ask first")
        confirm.click()
        XCTAssertTrue(general.switches["open-in-editor-TextEdit"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(general.switches["open-in-editor-TextEdit"].firstMatch.value as? Int, 1, "Reset didn't turn TextEdit back on")
        pick("Terminal", in: "terminal-app", of: general)
        pick("TextEdit", in: "editor-app", of: general)
        general.typeKey("w", modifierFlags: .command)
        main.typeKey("w", modifierFlags: .command)
    }

    private func pick(_ title: String, in picker: String, of window: XCUIElement) {
        let popUp = window.descendants(matching: .any)[picker].firstMatch
        XCTAssertTrue(popUp.waitForExistence(timeout: 10), "No \(picker) picker")
        popUp.click()
        let item = popUp.menuItems[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(picker) doesn't offer \(title)")
        item.click()
    }

    /// Picks `path` with Go to Folder in the open panel that's a sheet on `window`.
    private func chooseInPanel(_ path: String, button: String, on window: XCUIElement) {
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "No app picker")
        sheet.typeKey("g", modifierFlags: [.command, .shift])
        let field = host.textFields.matching(NSPredicate(format: "value BEGINSWITH '/' OR placeholderValue != nil")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeKey("a", modifierFlags: .command)
        field.typeText("\(path)\r")
        sleep(1)
        sheet.buttons[button].firstMatch.click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "The app picker didn't close")
    }

    /// Dragging a row reorders the Finder Menu item list, with one undo step, and Settings ▸
    /// General's Open in Editor list.
    func test99_dragToReorder() throws {
        let main = openMain("menu")
        let items = removeButtons(in: main)
        let order = items.map(\.label)
        XCTAssertGreaterThan(order.count, 3, "The first rule should list its items")
        dragRow(of: items[0], below: items[2])
        let moved = removeButtons(in: main).map(\.label)
        XCTAssertEqual(Array(moved.prefix(3)), [order[1], order[2], order[0]], "Dragging the first item below the third didn't move it")
        screenshot(main, "Reordered items")
        main.typeKey("z", modifierFlags: .command)
        sleep(1)
        XCTAssertEqual(removeButtons(in: main).map(\.label), order, "One Undo didn't put the item back")

        let general = openSettings("General", from: main)
        general.descendants(matching: .any)["open-in-editor-add"].firstMatch.click()
        chooseInPanel("/System/Applications/Utilities/Script Editor.app", button: "Add", on: general)
        let added = general.buttons["open-in-editor-remove-Script Editor"].firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), "Add App… didn't add Script Editor")
        let apps = removeButtons(in: general)
        let appOrder = apps.map(\.label)
        dragRow(of: apps[0], below: apps[apps.count - 1])
        XCTAssertEqual(removeButtons(in: general).map(\.label), Array(appOrder.dropFirst()) + [appOrder[0]],
                       "Dragging the first app to the end didn't move it")
        screenshot(general, "Reordered editors")
        general.descendants(matching: .any)["open-in-editor-reset"].firstMatch.click()
        general.sheets.firstMatch.buttons["Reset"].click()
        general.typeKey("w", modifierFlags: .command)
        main.typeKey("w", modifierFlags: .command)
    }

    /// Each list row's Remove button, top to bottom: the rows' order.
    private func removeButtons(in window: XCUIElement) -> [XCUIElement] {
        window.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).allElementsBoundByIndex
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    /// Drags a row by the empty space left of its Remove button to just under another row.
    private func dragRow(of button: XCUIElement, below target: XCUIElement) {
        let start = button.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: -120, dy: 0))
        let distance = target.frame.midY - button.frame.midY + target.frame.height * 0.4
        start.click(forDuration: 0.6, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                    withVelocity: .slow, thenHoldForDuration: 1)
        sleep(1)
    }

    func test96_setupTreatsFullDiskAccessAsOptional() throws {
        if !isAppStore {
            host.launchArguments = ["-RightClickEntries.openSection", "setup"]
            host.launchEnvironment["RIGHTCLICKENTRIES_TEST_NO_FULL_DISK_ACCESS"] = "1"
            host.launch()
        }
        let main = isAppStore ? openMain("setup") : hostWindow("main")
        let fullDiskAccess = main.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Full Disk Access")
        ).firstMatch
        if isAppStore {
            let fileAccess = main.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "Access to your files")
            ).firstMatch
            XCTAssertTrue(fileAccess.waitForExistence(timeout: 15))
            XCTAssertFalse(fullDiskAccess.exists)
        } else {
            XCTAssertTrue(fullDiskAccess.waitForExistence(timeout: 15))
            XCTAssertTrue(fullDiskAccess.label.hasPrefix("Info"), fullDiskAccess.label)
            XCTAssertTrue(main.staticTexts["RightClickEntries is set up"].exists)
        }
        main.typeKey("w", modifierFlags: .command)
        if !isAppStore { host.terminate() }
    }

    /// The app’s own commands are in its menu bar while the main window is open.
    func test92_menuBarCommands() throws {
        let main = openMain("setup")
        let bar = host.menuBars.firstMatch
        for title in ["File", "Edit", "View", "Rule", "Window", "Help"] {
            XCTAssertTrue(bar.menuBarItems[title].exists, "No \(title) menu")
        }
        // It reads Finder's selection with Apple Events, which the sandbox doesn't allow.
        XCTAssertEqual(bar.menuBarItems["Finder Selection"].exists, !isAppStore)
        bar.menuBarItems["File"].click()
        host.menuItems["New Rule"].click()
        XCTAssertTrue(main.staticTexts["New Rule"].waitForExistence(timeout: 5), "File ▸ New Rule didn’t add a rule")
        main.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(main.staticTexts["Count Lines"].waitForExistence(timeout: 5), "⌘2 didn’t show Scripts")
        bar.menuBarItems["Help"].click()
        host.menuItems["RightClickEntries Help"].click()
        XCTAssertTrue(main.descendants(matching: .any)["guide-copyPath"].waitForExistence(timeout: 5), "Help didn’t open the Command Guide")
        // The Rule menu acts on the editor: add an item to the new rule, then undo it.
        main.typeKey("1", modifierFlags: .command)
        bar.menuBarItems["Rule"].click()
        host.menuItems["Add Separator"].click()
        XCTAssertTrue(main.staticTexts["Separator"].waitForExistence(timeout: 5), "Rule ▸ Add Separator didn’t add one")
        main.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(main.staticTexts["Separator"].waitForNonExistence(timeout: 5), "Edit ▸ Undo didn’t remove it")
        bar.menuBarItems["Rule"].click()
        // Reset doesn't ask: Edit ▸ Undo brings the rules back.
        host.menuItems["Reset Finder Menu to Standard"].click()
        XCTAssertTrue(main.staticTexts["New Rule"].waitForNonExistence(timeout: 5), "Reset didn’t remove the new rule")
        // Settings is its own window, with General and Shortcuts tabs.
        let settings = openSettings("General", from: main)
        XCTAssertTrue(settings.staticTexts["Open at login"].waitForExistence(timeout: 5), "Settings didn’t open at General")
        settings.toolbars.buttons["Shortcuts"].click()
        XCTAssertTrue(host.windows["Shortcuts"].waitForExistence(timeout: 5), "No Shortcuts tab")
        host.windows["Shortcuts"].typeKey("w", modifierFlags: .command)
        main.typeKey("w", modifierFlags: .command)
    }

    /// The main window: every section opens, a script set up there appears in Finder’s
    /// menu for the right files, and opening the app again brings the window back.
    func test91_mainWindowSetsUpAScript() throws {
        let main = openMain("scripts")
        XCTAssertTrue(main.staticTexts["Count Lines"].waitForExistence(timeout: 5), "The example script isn’t listed")
        control("new-script", orLabel: "New Script", in: main).click()
        main.menuItems["Shell Script"].click()
        let title = main.textFields["script-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "No editor for the new script")
        title.click()
        // The field shows the current title (the file name); replace it.
        title.typeKey("a", modifierFlags: .command)
        title.typeText("Hello From Test\r")
        sleep(1)
        main.typeKey("z", modifierFlags: [])
        XCTAssertEqual(title.value as? String, "Hello From Test", "Return left the cursor in the script title")
        let extensions = main.textFields["script-extensions"]
        extensions.click()
        extensions.typeText("txt")
        screenshot(main, "Scripts")
        for section in ["templates", "undo", "setup", "guide", "menu"] {
            selectSection(section, in: main)
            sleep(1)
            screenshot(main, section)
            switch section {
            case "templates":
                XCTAssertTrue(main.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Text File'")).firstMatch.exists,
                              "The Text File template isn’t listed")
            case "undo":
                // Undo history lasts only as long as the app, so it may be empty here.
                XCTAssertTrue(main.buttons["undo-last"].exists || main.descendants(matching: .any)["Nothing to Undo"].exists, "The Undo section is blank")
            case "guide":
                control("guide-compress", orLabel: "Compress", in: main).click()
                let how = main.staticTexts.matching(NSPredicate(format: "value CONTAINS 'ZIP uses ditto' OR label CONTAINS 'ZIP uses ditto'")).firstMatch
                XCTAssertTrue(how.waitForExistence(timeout: 5), "The Guide doesn’t say how Compress works")
                screenshot(main, "guide-compress")
                control("guide-showSizes", orLabel: "Show Sizes", in: main).click()
                let sizes = main.staticTexts.matching(NSPredicate(format: "value CONTAINS 'hard links once' OR label CONTAINS 'hard links once'")).firstMatch
                XCTAssertTrue(sizes.waitForExistence(timeout: 5), "The Guide doesn’t say how Show Sizes works")
                XCTAssertFalse(how.exists, "Show Sizes shows Compress’s description")
            default:
                break
            }
        }
        main.typeKey("w", modifierFlags: .command)

        let window = openFolder(Self.fixtures)
        let text = item(named: "abc.txt", in: window)
        text.click()
        text.rightClick()
        XCTAssertTrue(menuItem("Hello From Test").exists)
        finder.typeKey(.escape, modifierFlags: [])
        let folder = item(named: "Folder", in: window)
        folder.click()
        folder.rightClick()
        XCTAssertFalse(hasMenuItem("Hello From Test"), "The script is for .txt files only")
        finder.typeKey(.escape, modifierFlags: [])

        // Opening the app again, the way Finder or Spotlight does, shows the window.
        NSWorkspace.shared.openApplication(at: URL(filePath: "/Applications/RightClickEntries.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
        let reopened = hostWindow("main")
        selectSection("scripts", in: reopened)
        reopened.staticTexts["Hello From Test"].click()
        control("trash-script", orLabel: "Move to Trash", in: reopened).click()
        XCTAssertTrue(reopened.staticTexts["Hello From Test"].waitForNonExistence(timeout: 5), "The script wasn’t removed")
        reopened.typeKey("w", modifierFlags: .command)
    }
}
