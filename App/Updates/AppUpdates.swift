import AppKit
import Observation
import RightClickEntriesCore

/// Software updates: RightClickEntries ▸ Check for Updates…, the same item in the menu bar
/// item's menu, and Settings ▸ General ▸ Check for updates automatically.
///
/// Only the Developer ID edition has an updater (Sparkle, in `SparkleUpdater`, compiled under
/// `RCE_SPARKLE`). The App Store edition contains none of it: the App Store updates it, and App
/// Review rejects apps that replace themselves. The Developer ID edition also keeps the updater
/// off until the release key is filled in (see `UpdateAvailability`). Wherever it's off, the
/// update commands and setting aren't shown at all, rather than shown and failing.
@MainActor @Observable
final class AppUpdates {
    /// Decided once, at launch, from the edition and Info.plist.
    let availability: UpdateAvailability
    /// False while Sparkle is already checking or showing an update; the menu items dim.
    private(set) var canCheck = false
    /// Sparkle's own setting (`automaticallyChecksForUpdates`, kept in the app's defaults), which
    /// its permission question on the second launch also sets.
    var automaticallyChecks = false {
        didSet {
            guard automaticallyChecks != oldValue else { return }
            #if RCE_SPARKLE
                updater?.automaticallyChecks = automaticallyChecks
            #endif
        }
    }

    #if RCE_SPARKLE
        @ObservationIgnored private var updater: SparkleUpdater?
    #endif

    init() {
        #if RCE_SPARKLE
            availability = UpdateAvailability.evaluate(isAppStore: Edition.isAppStore, infoDictionary: Bundle.main.infoDictionary)
        #else
            availability = .appStore
        #endif
    }

    var isAvailable: Bool { availability.isAvailable }

    /// Starts the updater, at launch. It schedules its own checks (once a day, if allowed).
    func start(windows: WindowManager) {
        #if RCE_SPARKLE
            guard isAvailable, updater == nil else { return }
            updater = SparkleUpdater(windows: windows) { [weak self] canCheck, automaticallyChecks in
                guard let self else { return }
                if self.canCheck != canCheck { self.canCheck = canCheck }
                if self.automaticallyChecks != automaticallyChecks { self.automaticallyChecks = automaticallyChecks }
            }
        #endif
    }

    /// Check for Updates…: Sparkle's window says what it found.
    func checkForUpdates() {
        #if RCE_SPARKLE
            updater?.checkForUpdates()
        #endif
    }
}
