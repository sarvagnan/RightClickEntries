import AppKit
import XCTest

/// Closing the app's last window closes the app as far as the user can tell: the next app comes
/// forward and the Dock icon goes. On its way out the window must not drop behind other apps'
/// windows, and the menu bar must not slide. Background
/// threads sample the window server's on-screen list while it happens, so a glitch that lasts
/// a few frames still shows up.
@MainActor
final class WindowCloseTests: XCTestCase, FinderDriving {
    let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
    let host = XCUIApplication(bundleIdentifier: FinderMenuTests.hostID)

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        host.terminate()
        finder.activate()
        finder.typeKey("w", modifierFlags: [.command, .option])
    }

    func testW01_closingTheLastWindowLeavesTheDockWithoutDroppingBehind() throws {
        // Another app's window behind the host's.
        openFolder(FinderMenuTests.fixtures)
        host.launchArguments = ["-RightClickEntries.openSection", "scripts"]
        host.launch()
        let window = hostWindow("main")
        host.activate()
        let pid = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: FinderMenuTests.hostID).first?.processIdentifier)
        XCTAssertEqual(WindowOrder.othersAbove(pid: pid), 0, "The host's window isn't in front to start with")

        let sampler = WindowOrder.Sampler(pid: pid)
        sampler.start()
        window.buttons[XCUIIdentifierCloseWindow].click()
        sleep(2)
        let result = sampler.stop()

        XCTAssertFalse(window.exists, "The window didn't close")
        XCTAssertGreaterThan(result.onScreen, 0, "The sampler never saw the window")
        XCTAssertEqual(result.behind, 0,
                       "The window was behind \(result.above) in \(result.behind) of \(result.onScreen) samples before it disappeared")
        // The next app is in front and the Dock icon is gone, without the user doing anything.
        let menuBarOnly = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            MainActor.assumeIsolated { hostActivationPolicy == .accessory }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [menuBarOnly], timeout: 5), .completed, "The app kept its Dock icon after its last window closed")
        XCTAssertNotEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid, "The app stayed in front")
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        XCTAssertFalse(app.isHidden, "The app should be hidden only while it hands the focus on")

        // Opening it again (as from the Dock or Spotlight) shows its window as usual.
        NSWorkspace.shared.openApplication(at: try XCTUnwrap(app.bundleURL), configuration: NSWorkspace.OpenConfiguration())
        XCTAssertTrue(hostWindow("main").waitForExistence(timeout: 10), "Reopening the app didn't show its window")
    }

    func testW02_closingTheLastWindowDoesNotSlideTheMenuBar() throws {
        openFolder(FinderMenuTests.fixtures)
        host.launchArguments = ["-RightClickEntries.openSection", "scripts"]
        host.launch()
        let window = hostWindow("main")
        host.activate()
        let close = window.buttons[XCUIIdentifierCloseWindow]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        let closeAt = close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))

        // The sampler runs while the app hands the menu bar on by itself.
        let sampler = MenuBarSampler()
        sampler.start()
        closeAt.click()
        sleep(3)
        let result = sampler.stop()

        XCTAssertGreaterThan(result.samples, 0)
        XCTAssertEqual(result.missing, 0, "The menu bar went off screen")
        XCTAssertFalse(result.frames.contains("→"), "The menu bar moved while switching to Finder: \(result.frames)")
        XCTAssertEqual(hostActivationPolicy, .accessory, "The app kept its Dock icon after the user left it")
    }
}

/// The window server's menu bar window, sampled every millisecond: each distinct frame it had,
/// and how often it wasn't on screen.
final class MenuBarSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var samples = 0, missing = 0
    private var frames: [String] = []
    private let done = DispatchSemaphore(value: 0)

    func start() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                let bar = list.first { ($0[kCGWindowLayer as String] as? Int) == 24 }
                let frame = (bar?[kCGWindowBounds as String] as? [String: Any]).map { "y\($0["Y"] ?? "?") h\($0["Height"] ?? "?") a\(bar?[kCGWindowAlpha as String] ?? "?")" }
                lock.withLock {
                    samples += 1
                    if let frame { if frames.last != frame { frames.append(frame) } } else { missing += 1 }
                }
                usleep(1000)
            }
            done.signal()
        }
    }

    func stop() -> (samples: Int, missing: Int, frames: String) {
        lock.withLock { running = false }
        done.wait()
        return lock.withLock { (samples, missing, frames.joined(separator: " → ")) }
    }
}

/// The window server's front-to-back order of ordinary (layer 0) windows.
enum WindowOrder {
    /// Other apps' visible windows above the frontmost window of `pid`, or nil when it has none on screen.
    nonisolated static func othersAbove(pid: pid_t) -> Int? { above(pid: pid)?.count }

    nonisolated static func above(pid: pid_t) -> [String]? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let normal = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 && (($0[kCGWindowAlpha as String] as? Double) ?? 1) > 0 }
        guard let index = normal.firstIndex(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }) else { return nil }
        return normal[..<index].map { $0[kCGWindowOwnerName as String] as? String ?? "?" }
    }

    final class Sampler: @unchecked Sendable {
        private let pid: pid_t
        private let lock = NSLock()
        private var running = true
        private var onScreen = 0, behind = 0
        private var above: Set<String> = []
        private let done = DispatchSemaphore(value: 0)

        init(pid: pid_t) { self.pid = pid }

        func start() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    if let others = WindowOrder.above(pid: pid) {
                        lock.withLock {
                            onScreen += 1
                            if !others.isEmpty { behind += 1; above.formUnion(others) }
                        }
                    }
                    usleep(1000)
                }
                done.signal()
            }
        }

        func stop() -> (onScreen: Int, behind: Int, above: String) {
            lock.withLock { running = false }
            done.wait()
            return lock.withLock { (onScreen, behind, above.sorted().joined(separator: ", ")) }
        }
    }
}
