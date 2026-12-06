import AppKit
import ObjectiveC
import RightClickEntriesCore
import XCTest
import os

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
    private var perfEnabled: Bool { ProcessInfo.processInfo.environment["FT_PERF"] == "1" }

    override func setUp() async throws {
        try XCTSkipUnless(perfEnabled, "Busy-time scenarios run only on request")
        continueAfterFailure = false
        if !hostIsRunning {
            host.launchArguments = ["-RightClickEntries.openSection", "none", "-RightClickEntries.measure", "YES"]
            host.launch()
        }
        closeHostWindows()
    }

    override func tearDown() async throws {
        guard perfEnabled, hostIsRunning else { return }
        host.typeKey(.escape, modifierFlags: [])
        closeHostWindows()
    }

    /// Closes the host's windows without keeping anything, so each scenario starts alone.
    private func closeHostWindows() {
        for _ in 0..<5 {
            guard host.windows.firstMatch.exists else { return }
            host.activate()
            host.typeKey("w", modifierFlags: .command)
            let discard = host.buttons.matching(NSPredicate(format: "title BEGINSWITH 'Discard' OR title BEGINSWITH 'Close'")).firstMatch
            if discard.waitForExistence(timeout: 1) { discard.click() }
            sleep(1)
        }
    }

    // MARK: Scenarios

    /// Typing a rule's name in the Finder Menu editor.
    func testP01_menuEditorTyping() throws {
        let main = openMain("menu")
        // Let the main window finish building its other panes before measuring typing.
        sleep(8)
        let name = main.descendants(matching: .any)["rule-name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.click()
        name.typeKey(.rightArrow, modifierFlags: .command)
        let originalName = try XCTUnwrap(name.value as? String)
        let suffix = "abcdefghijklmnopqrst"
        try measure("menu editor: type 20 characters in a rule name", input: typing(suffix))
        XCTAssertEqual(name.value as? String, originalName + suffix)
        // Put the name back.
        for _ in suffix { name.typeKey(.delete, modifierFlags: []) }
    }

    /// Ticking rows in Compare Folders with 2,000 differences.
    func testP02_compareFoldersClicks() throws {
        let sync = open(.compareFolders, ["\(Self.perf)/SyncL", "\(Self.perf)/SyncR"], title: "Compare Folders: SyncL and SyncR")
        let apply = sync.buttons["sync-apply"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: apply)], timeout: 60), .completed)
        let table = sync.outlines["Differences"].firstMatch
        let rows = try visibleRows(in: table, count: 5)
        let windowFrame = sync.frame
        let boxes = try rows.map { row in
            let cell = try XCTUnwrap(row.children.first)
            let box = try XCTUnwrap(descendant(of: cell, type: .checkBox), "No checkbox in \(cell.frame)")
            return try click(at: box.frame, in: windowFrame)
        }
        let firstItem = try click(at: XCTUnwrap(rows[0].children.dropFirst().first).frame, in: windowFrame)
        try measure("compare folders (2,000 differences): untick and tick 5 rows", input: boxes + boxes)
        try measure("compare folders (2,000 differences): select 10 rows with the arrow keys", input: [firstItem] + down(9))
        try expectSelectedRows(in: table, count: 1, firstIndex: 9)
    }

    /// Clicking rows and changing a choice in Copy To with 300 conflicts.
    func testP03_copyConflicts() throws {
        let window = open(.copyTo(folder: "\(Self.perf)/Dest"), (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" }, title: "Copy To: Dest")
        let table = window.outlines["Items already in the folder"].firstMatch
        let rows = try visibleRows(in: table, count: 1)
        let firstItem = try click(at: XCTUnwrap(rows[0].children.first).frame, in: window.frame)
        try measure("copy to (300 conflicts): select 10 rows with the arrow keys", input: [firstItem] + down(9))
        try expectSelectedRows(in: table, count: 1, firstIndex: 9)
        // Keyboard scrolling can leave the selected row partly clipped. Use a fully visible row
        // for this separate interaction so the click reaches its picker.
        let snapshot = try table.snapshot()
        let allRows = snapshot.children.filter { $0.elementType == .outlineRow }
        let viewport = snapshot.frame.insetBy(dx: 0, dy: 32)
        let visibleIndex = try XCTUnwrap(allRows.firstIndex { viewport.contains($0.frame) })
        let picker = table.outlineRows.element(boundBy: visibleIndex).popUpButtons.firstMatch
        XCTAssertTrue(waitUntilHittable(picker), "No visible row action picker")
        picker.click()
        let skipItems = host.menuItems.matching(identifier: "Skip")
        let skip = try XCTUnwrap(skipItems.allElementsBoundByIndex.first { !$0.frame.isEmpty && $0.isHittable },
                                    "The action picker did not show a Skip item")
        // Opening and finding the picker are setup. Time choosing the visible action.
        try measureNativeClick("copy to (300 conflicts): change one row's action") { skip.click() }
        XCTAssertEqual(picker.value as? String, "Skip")
    }

    /// Ticking boxes and typing in Permissions for 300 files.
    func testP04_permissions() throws {
        let window = open(.editPermissions, (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" }, title: "Permissions: 300 Items")
        let octal = window.textFields["octal"]
        XCTAssertTrue(octal.waitForExistence(timeout: 30))
        let windowFrame = window.frame
        let boxes = try ["Owner read", "Owner write", "Owner run"].map { label in
            let box = window.checkBoxes[label]
            XCTAssertTrue(box.waitForExistence(timeout: 10), "No \(label) checkbox")
            return try click(at: box.frame, in: windowFrame)
        }
        try measure("permissions (300 files): tick and untick 3 boxes", input: boxes + boxes)
        octal.click()
        octal.typeKey("a", modifierFlags: .command)
        try measure("permissions (300 files): type an octal mode", input: typing("755"))
        XCTAssertEqual(octal.value as? String, "755")
    }

    /// Moving through Show Sizes for a folder of 2,030 items.
    func testP05_showSizes() throws {
        // Finder's directory URL preserves the trailing slash in the command envelope.
        let window = open(.showSizes, ["\(Self.perf)/Sizes/"], title: "Show Sizes: Sizes")
        let list = window.outlines["size-list"].firstMatch
        let rows = try visibleRows(in: list, count: 1)
        let firstItem = try click(at: XCTUnwrap(rows[0].children.first).frame, in: window.frame)
        try measure("show sizes (2,030 items): select 10 rows with the arrow keys", input: [firstItem] + down(9))
        // A snapshot here can leave AX work queued on the app's main thread for the next scenario.
        try measure("show sizes (2,030 items): extend the selection by 10 rows", input: down(10, modifiers: .shift))
        try expectSelectedRows(in: list, count: 11, firstIndex: 9)
    }

    /// Typing a find rule in Batch Rename for 300 files.
    func testP06_batchRenameTyping() throws {
        let window = open(.rename, (0..<300).map { "\(Self.perf)/Many/file-\($0).txt" }, title: "Batch Rename: 300 Items")
        let find = window.descendants(matching: .any)["rule-find"].firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 30))
        find.click()
        try measure("batch rename (300 files): type 10 characters in Find", input: typing("file-12345"))
        XCTAssertEqual(find.value as? String, "file-12345")
    }

    /// Toggling a setting in General.
    func testP07_generalSettings() throws {
        host.activate()
        host.typeKey(",", modifierFlags: .command)
        let window = host.windows["General"]
        XCTAssertTrue(window.waitForExistence(timeout: 10), "Settings didn't open on General")
        let label = window.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", "Verify copies", "Verify copies")).firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 10))
        // SwiftUI exposes the text and the switch as siblings. Match their vertical positions.
        let labelFrame = label.frame
        let verify = try XCTUnwrap(window.switches.allElementsBoundByIndex.first { abs($0.frame.midY - labelFrame.midY) < 10 })
        let toggle = try click(at: verify.frame, in: window.frame)
        try measure("general settings: toggle a setting 6 times", input: Array(repeating: toggle, count: 6))
    }

    /// Opening Finder Selection through the app's menu bar item.
    func testP08_finderSelectionMenu() throws {
        openMain("menu")
        host.activate()
        sleep(8)
        // The VM reports zero-size frames for the app menus. The status item exposes the same
        // FinderSelectionMenu view in its Finder Selection submenu, with working AX frames.
        let status = host.statusItems.firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        let menu = status.descendants(matching: .menuItem)["Finder Selection"].firstMatch
        let copyPath = menu.descendants(matching: .menuItem)["Copy Path: POSIX Path"].firstMatch
        status.click()
        XCTAssertTrue(waitUntilHittable(menu), "Finder Selection submenu is unavailable")
        menu.hover()
        let openSubmenu: () -> Void
        if waitUntilHittable(copyPath) {
            openSubmenu = { menu.hover() }
        } else {
            menu.click()
            XCTAssertTrue(waitUntilHittable(copyPath), "Finder Selection did not open")
            openSubmenu = { menu.click() }
        }
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Finder Selection opened"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        host.typeKey(.escape, modifierFlags: [])
        host.typeKey(.escape, modifierFlags: [])

        measure("menu bar: open and close Finder Selection 3 times") {
            for _ in 0..<3 {
                status.click()
                openSubmenu()
                usleep(400_000)
                host.typeKey(.escape, modifierFlags: [])
                host.typeKey(.escape, modifierFlags: [])
            }
        }
    }

    // MARK: Helpers

    /// Opens a window the way the Finder extension does, with a command URL.
    @discardableResult
    private func open(_ action: MenuAction, _ selection: [String], title: String) -> XCUIElement {
        let url = try! CommandURL.encode(CommandEnvelope(action: action, menuKind: .items, selection: selection, folder: nil))
        NSWorkspace.shared.open(url)
        let window = host.windows[title]
        if !window.waitForExistence(timeout: 30) {
            attach(host.debugDescription, named: "host tree")
            XCTFail("No window titled \(title)")
        }
        sleep(1)
        return window
    }

    private func visibleRows(in table: XCUIElement, count: Int) throws -> [any XCUIElementSnapshot] {
        XCTAssertTrue(table.waitForExistence(timeout: 60), "The table did not load")
        let snapshot = try table.snapshot()
        let rows = snapshot.children.filter { $0.elementType == .outlineRow && snapshot.frame.contains($0.frame) }
        XCTAssertGreaterThanOrEqual(rows.count, count, "The table does not have \(count) fully visible rows")
        return Array(rows.prefix(count))
    }

    private func expectSelectedRows(in table: XCUIElement, count: Int, firstIndex: Int? = nil) throws {
        let rows = try table.snapshot().children.filter { $0.elementType == .outlineRow }
        let indices = rows.indices.filter { rows[$0].isSelected }
        XCTAssertEqual(indices.count, count, "Unexpected selection in the table")
        if let firstIndex { XCTAssertEqual(indices.first, firstIndex, "Arrow keys did not reach the expected row") }
    }

    private func descendant(of snapshot: any XCUIElementSnapshot, type: XCUIElement.ElementType) -> (any XCUIElementSnapshot)? {
        if snapshot.elementType == type { return snapshot }
        return snapshot.children.lazy.compactMap { self.descendant(of: $0, type: type) }.first
    }

    private func center(of frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    private func click(at frame: CGRect, in window: CGRect) throws -> PerformanceInput.Step {
        let point = center(of: frame)
        return try XCTUnwrap(!frame.isEmpty && window.contains(point) ? .click(point) : nil,
                             "No visible target at \(frame) in \(window)")
    }

    private func down(_ count: Int, modifiers: XCUIElement.KeyModifierFlags = []) -> [PerformanceInput.Step] {
        Array(repeating: .key(.downArrow, modifiers), count: count)
    }

    private func typing(_ text: String) -> [PerformanceInput.Step] {
        text.map { .key(.init(rawValue: String($0))) }
    }

    private func prepareInput(_ name: String, _ input: [PerformanceInput.Step]) throws -> PerformanceInput {
        let app = try XCTUnwrap(NSWorkspace.shared.frontmostApplication)
        XCTAssertEqual(app.bundleIdentifier, FinderMenuTests.hostID)
        return try PerformanceInput(name: name, steps: input, target: app.processIdentifier)
    }

    private func measure(_ name: String, input: [PerformanceInput.Step]) throws {
        let prepared = try prepareInput(name, input)
        measure(name) { prepared.play() }
    }

    /// Marks the steps in the test result and brackets app work in diagnostics/measure.txt.
    private func measure(_ name: String, _ steps: () -> Void) {
        XCTContext.runActivity(named: name) { _ in
            defer { Self.postMeasurement("end", name: name) }
            Self.postMeasurement("begin", name: name)
            usleep(300_000)
            steps()
            // Let the last event's work and drawing finish.
            sleep(1)
        }
        // Let the meter receive the end notification before making another AX request.
        sleep(2)
    }

    private func measureNativeClick(_ name: String, _ click: () -> Void) throws {
        try PerformanceInput.bracketNativeClick(before: {
            Self.postMeasurement("begin", name: name)
            usleep(300_000)
        }, after: {
            sleep(1)
            Self.postMeasurement("end", name: name)
            sleep(2)
        }, click: {
            XCTContext.runActivity(named: name) { _ in click() }
        })
    }

    private nonisolated static func postMeasurement(_ boundary: String, name: String) {
        let notification = Notification.Name("com.sarvagnan.RightClickEntries.measure.\(boundary)")
        // The restarted UI runner and the app can belong to different login sessions.
        DistributedNotificationCenter.default().postNotificationName(notification, object: name, userInfo: nil,
                                                                      options: [.deliverImmediately, .postToAllSessions])
    }
}

/// Uses the XCTest runner's input synthesizer with a prepared event sequence. The public
/// coordinate clicks still request an accessibility snapshot before each event, which can
/// stall the app for tens of seconds in a large table. Keep the Xcode-specific calls here.
@MainActor
private struct PerformanceInput {
    enum Step {
        case click(CGPoint)
        case key(XCUIKeyboardKey, XCUIElement.KeyModifierFlags = [])

        var isClick: Bool {
            if case .click = self { return true }
            return false
        }

        var waitsForResponse: Bool {
            switch self {
            case .click: true
            case let .key(key, _): key == .downArrow
            }
        }
    }

    private typealias MouseMove = @convention(c) (NSObject, Selector, CGPoint, TimeInterval, TimeInterval) -> Void
    private typealias MouseButton = @convention(c) (NSObject, Selector, UInt, TimeInterval, UInt) -> Void
    private typealias KeyPress = @convention(c) (NSObject, Selector, NSString, UInt, TimeInterval) -> Void
    private typealias Completion = @convention(block) @Sendable (Bool, NSError?) -> Void
    private typealias Synthesize = @convention(c) (NSObject, Selector, NSObject, Completion) -> Unmanaged<AnyObject>?

    private let events: [NSObject]
    private let synthesizer: NSObject
    private let synthesize: (Selector, Synthesize)

    init(name: String, steps: [Step], target: pid_t) throws {
        synthesizer = try Self.eventSynthesizer()
        synthesize = try Self.method("synthesizeEvent:completion:", on: synthesizer)

        // The macOS runner only plays the first path in a record. Let the app respond to
        // each click or row selection before sending the next, while keeping typing together.
        var batches: [[Step]] = []
        for step in steps {
            if !step.waitsForResponse, batches.last?.last?.waitsForResponse == false {
                batches[batches.count - 1].append(step)
            } else {
                batches.append([step])
            }
        }
        events = try batches.map { try Self.makeEvent(name: name, steps: $0, target: target) }
    }

    private static func makeEvent(name: String, steps: [Step], target: pid_t) throws -> NSObject {
        let record = try allocate("XCSynthesizedEventRecord")
        let event = try XCTUnwrap(record.perform(NSSelectorFromString("initWithName:"), with: name)?.takeUnretainedValue() as? NSObject)
        let recordTarget: (Selector, @convention(c) (NSObject, Selector, Int64) -> Void) = try Self.method("setTargetProcessID:", on: event)
        recordTarget.1(event, recordTarget.0, Int64(target))

        let addPath: (Selector, @convention(c) (NSObject, Selector, NSObject) -> Void) = try Self.method("addPointerEventPath:", on: event)
        let mouse = try Self.mousePath()
        let keyboard = try Self.allocate("XCPointerEventPath")
        let keys = try XCTUnwrap(keyboard.perform(NSSelectorFromString("initForTextInput"))?.takeUnretainedValue() as? NSObject)
        let move: (Selector, MouseMove) = try Self.method("moveMouseToPoint:atOffset:duration:", on: mouse)
        let press: (Selector, MouseButton) = try Self.method("pressButton:atOffset:clickCount:", on: mouse)
        let release: (Selector, MouseButton) = try Self.method("releaseButton:atOffset:clickCount:", on: mouse)
        let key: (Selector, KeyPress) = try Self.method("typeKey:modifiers:atOffset:", on: keys)

        for (index, step) in steps.enumerated() {
            let time = 0.15 + Double(index) * 0.3
            switch step {
            case let .click(point):
                move.1(mouse, move.0, point, time, 0.1)
                press.1(mouse, press.0, 1, time + 0.1, 1)
                release.1(mouse, release.0, 1, time + 0.14, 1)
            case let .key(code, modifiers):
                key.1(keys, key.0, code.rawValue as NSString, modifiers.rawValue, time)
            }
        }
        addPath.1(event, addPath.0, steps.first?.isClick == true ? mouse : keys)
        return event
    }

    func play() {
        for event in events {
            let finished = XCTestExpectation(description: "XCTest sent the prepared input")
            let completion: Completion = { success, error in
                XCTAssertTrue(success, error?.localizedDescription ?? "XCTest could not send input")
                finished.fulfill()
            }
            let request = synthesize.1(synthesizer, synthesize.0, event, completion)?.takeUnretainedValue()
            withExtendedLifetime(request) {
                XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 60), .completed)
            }
        }
    }

    /// Native menu items need XCTest's own click. Intercept its send so the probe starts
    /// after XCTest's hit testing and ends before the runner resumes its accessibility work.
    static func bracketNativeClick(before: @escaping @Sendable () -> Void,
                                   after: @escaping @Sendable () -> Void,
                                   click: () -> Void) throws {
        let synthesizer = try eventSynthesizer()
        let selector = NSSelectorFromString("synthesizeEvent:completion:")
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: synthesizer), selector))
        let implementation = method_getImplementation(method)
        let send = unsafeBitCast(implementation, to: Synthesize.self)
        let sent = OSAllocatedUnfairLock(initialState: false)
        let bracket: @convention(block) @Sendable (NSObject, NSObject, @escaping Completion) -> AnyObject? = { receiver, event, completion in
            let isClick = event.value(forKey: "name") as? String == "click"
            let shouldMeasure = isClick && sent.withLock { alreadySent in
                guard !alreadySent else { return false }
                alreadySent = true
                return true
            }
            guard shouldMeasure else { return send(receiver, selector, event, completion)?.takeUnretainedValue() }
            before()
            let finished: Completion = { success, error in
                after()
                completion(success, error)
            }
            return send(receiver, selector, event, finished)?.takeUnretainedValue()
        }
        let replacement = imp_implementationWithBlock(bracket)
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, implementation)
            imp_removeBlock(replacement)
        }
        click()
        XCTAssertTrue(sent.withLock { $0 }, "XCTest did not synthesize the native menu click")
    }

    private static func eventSynthesizer() throws -> NSObject {
        let device = XCUIDevice.shared
        let getter = NSSelectorFromString("eventSynthesizer")
        XCTAssertTrue(device.responds(to: getter), "This Xcode does not expose its test event synthesizer")
        return try XCTUnwrap(device.perform(getter)?.takeUnretainedValue() as? NSObject)
    }

    private static func mousePath() throws -> NSObject {
        let path = try allocate("XCPointerEventPath")
        let initializer: (Selector, @convention(c) (NSObject, Selector, CGPoint) -> Unmanaged<NSObject>?) =
            try method("initForMouseEventsAtLocation:", on: path)
        let position = CGEvent(source: nil)?.location ?? .zero
        return try XCTUnwrap(initializer.1(path, initializer.0, position)?.takeUnretainedValue())
    }

    private static func allocate(_ name: String) throws -> NSObject {
        let type: AnyClass = try XCTUnwrap(NSClassFromString(name), "This Xcode does not expose \(name)")
        return try XCTUnwrap(class_createInstance(type, 0) as? NSObject)
    }

    private static func method<T>(_ name: String, on object: NSObject) throws -> (Selector, T) {
        let selector = NSSelectorFromString(name)
        XCTAssertTrue(object.responds(to: selector), "This Xcode does not expose \(name)")
        let implementation = try XCTUnwrap(object.method(for: selector))
        return (selector, unsafeBitCast(implementation, to: T.self))
    }
}
