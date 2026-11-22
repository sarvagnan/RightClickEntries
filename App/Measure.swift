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
}
