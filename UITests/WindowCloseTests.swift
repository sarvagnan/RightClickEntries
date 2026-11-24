import AppKit
import XCTest

/// Closing the app's last window must not drop it behind other apps' windows on its way out:
/// the app stays active, like any Mac app whose last window is closed, and goes
/// menu-bar-only once the user moves to another app. A background thread samples the window
/// server's on-screen list while the close button is clicked, so a glitch that lasts a few
/// frames still shows up.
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

    func testW01_closingTheLastWindowKeepsItInFrontUntilYouLeave() throws {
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
        // Still the active app, with its Dock icon, until the user moves on.
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid)
        XCTAssertEqual(hostActivationPolicy, .regular)

        finder.activate()
        let menuBarOnly = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            MainActor.assumeIsolated { hostActivationPolicy == .accessory }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [menuBarOnly], timeout: 5), .completed, "The app kept its Dock icon after the user left it")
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
