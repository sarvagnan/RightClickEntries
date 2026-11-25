import Foundation
import QuartzCore
import os

/// Response-time measurements for UI grading runs in the test VM. Off unless the app is
/// started with the `RightClickEntries.measure` default set, so normal use records nothing.
@MainActor
enum Measure {
    static let enabled = UserDefaults.standard.bool(forKey: "RightClickEntries.measure")
    private static let log = Logger(subsystem: "com.sarvagnan.RightClickEntries", category: "measure")

    /// When the last Finder command arrived, for timing its window.
    static var commandArrived: CFTimeInterval?

    static func now() -> CFTimeInterval { CACurrentMediaTime() }

    static func record(_ step: String, since start: CFTimeInterval?) {
        guard enabled, let start else { return }
        let ms = (CACurrentMediaTime() - start) * 1000
        log.notice("measure \(step, privacy: .public): \(ms, format: .fixed(precision: 1), privacy: .public) ms")
    }

    /// Records once the window has drawn its first frame after `start`.
    static func recordAfterDisplay(_ step: String, since start: CFTimeInterval?) {
        guard enabled, let start else { return }
        DispatchQueue.main.async { record(step, since: start) }
    }

    // MARK: Main-thread busy time

    /// A UI test brackets a scenario (typing in a field, clicking rows) with these distributed
    /// notifications, the scenario's name as the object. Meanwhile every pass of the main run
    /// loop is timed, from waking for an event until going back to sleep, drawing included;
    /// at the end the total, the longest pass and the passes over a frame (16 ms) are logged.
    static let scenarioBegins = Notification.Name("com.sarvagnan.RightClickEntries.measure.begin")
    static let scenarioEnds = Notification.Name("com.sarvagnan.RightClickEntries.measure.end")

    private struct Scenario {
        var name: String
        var passes = 0, slow = 0
        var busy: CFTimeInterval = 0, longest: CFTimeInterval = 0
    }
    private static var scenario: Scenario?
    private static var passStarted: CFTimeInterval?

    /// Called at launch; does nothing unless measuring.
    static func startBusyMeter() {
        guard enabled else { return }
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: scenarioBegins, object: nil, queue: .main) { note in
            let name = note.object as? String ?? "unnamed"
            MainActor.assumeIsolated { scenario = Scenario(name: name) }
        }
        center.addObserver(forName: scenarioEnds, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let done = scenario else { return }
                scenario = nil
                log.notice("measure scenario \(done.name, privacy: .public): busy \(done.busy * 1000, format: .fixed(precision: 1), privacy: .public) ms in \(done.passes, privacy: .public) passes, longest \(done.longest * 1000, format: .fixed(precision: 1), privacy: .public) ms, \(done.slow, privacy: .public) over 16 ms")
            }
        }
        // First to run on waking, last before sleeping, so the pass includes Core Animation's
        // commit (where SwiftUI's updates are drawn).
        let woke = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { _, _ in
            MainActor.assumeIsolated { passStarted = CACurrentMediaTime() }
        }
        let sleeping = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            MainActor.assumeIsolated {
                guard let start = passStarted else { return }
                passStarted = nil
                guard scenario != nil else { return }
                let pass = CACurrentMediaTime() - start
                scenario!.passes += 1
                scenario!.busy += pass
                scenario!.longest = max(scenario!.longest, pass)
                if pass > 0.016 { scenario!.slow += 1 }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), woke, .commonModes)
        CFRunLoopAddObserver(CFRunLoopGetMain(), sleeping, .commonModes)
    }
}
