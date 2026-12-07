#if RCE_SPARKLE
    import AppKit
    import Sparkle

    /// Sparkle's standard updater and update windows, for the Developer ID edition.
    ///
    /// RightClickEntries is menu-bar-only while none of its windows are open, and hides itself
    /// when the last one closes (`WindowManager`). Sparkle's windows aren't the app's own, so the
    /// delegates below tell `WindowManager` when they're up: the app stays a regular app (Dock
    /// icon, ⌘-Tab, not hidden) from the moment Sparkle starts showing something until its
    /// session ends, then goes back to the menu bar as it does after its last window closes.
    ///
    /// Sparkle's anonymous system profile is never sent (`SUEnableSystemProfiling` is false in
    /// Info.plist, and the permission question doesn't offer it), so a check is just the request
    /// for the feed.
    @MainActor
    final class SparkleUpdater: NSObject {
        private var controller: SPUStandardUpdaterController?
        private let windows: WindowManager
        private let onChange: @MainActor (_ canCheck: Bool, _ automaticallyChecks: Bool) -> Void
        private var observations: [NSKeyValueObservation] = []
        /// Sparkle's own modal alerts (up to date, errors, updated) that are up.
        private var modalAlerts = 0

        /// `WindowManager.keepRegular` reasons.
        private static let session = "sparkle-session"
        private static let alert = "sparkle-alert"

        init(windows: WindowManager, onChange: @escaping @MainActor (_ canCheck: Bool, _ automaticallyChecks: Bool) -> Void) {
            self.windows = windows
            self.onChange = onChange
            super.init()
            let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
            self.controller = controller
            let updater = controller.updater
            // Sparkle changes these on the main thread.
            observations = [
                updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.report() }
                },
                updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.report() }
                },
            ]
            controller.startUpdater()
            report()
        }

        var automaticallyChecks: Bool {
            get { controller?.updater.automaticallyChecksForUpdates ?? false }
            set {
                guard let updater = controller?.updater, updater.automaticallyChecksForUpdates != newValue else { return }
                updater.automaticallyChecksForUpdates = newValue
            }
        }

        func checkForUpdates() {
            guard let controller, controller.updater.canCheckForUpdates else { return }
            // Regular from here on, so closing another of the app's windows can't send it back to
            // the menu bar and hide Sparkle's window with it. Sparkle activates only apps it sees
            // as menu-bar-only, so the app comes forward here, as for its own windows.
            windows.keepRegular(for: Self.session, true)
            NSApp.activate()
            controller.checkForUpdates(nil)
        }

        private func report() {
            guard let updater = controller?.updater else { return }
            onChange(updater.canCheckForUpdates, updater.automaticallyChecksForUpdates)
        }

        private func endSession() {
            windows.keepRegular(for: Self.session, false)
        }
    }

    extension SparkleUpdater: SPUUpdaterDelegate {
        /// Sparkle's own rule, kept as is: ask on the second launch. Implemented only to know
        /// that its permission window is about to show, which no user driver callback says.
        func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
            let secondLaunch = UserDefaults.standard.bool(forKey: "SUHasLaunchedBefore")
            if secondLaunch {
                windows.keepRegular(for: Self.session, true)
                // What Sparkle does for a menu-bar-only app, which it no longer sees this as.
                NSApp.activate()
            }
            return secondLaunch
        }

        // After the permission question is answered, and after every update cycle, Sparkle
        // schedules (or doesn't schedule) the next check.
        func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) { endSession() }
        func updaterWillNotScheduleUpdateCheck(_ updater: SPUUpdater) { endSession() }
        func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) { endSession() }
    }

    extension SparkleUpdater: @preconcurrency SPUStandardUserDriverDelegate {
        /// A check that runs while the user works elsewhere shows its window without taking
        /// focus; the Dock icon bounces once instead (below).
        var supportsGentleScheduledUpdateReminders: Bool { true }

        func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
            true
        }

        func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            guard handleShowingUpdate else { return }
            windows.keepRegular(for: Self.session, true)
            if !state.userInitiated { _ = NSApp.requestUserAttention(.informationalRequest) }
        }

        func standardUserDriverWillShowModalAlert() {
            modalAlerts += 1
            windows.keepRegular(for: Self.alert, true)
            NSApp.activate()
        }

        func standardUserDriverDidShowModalAlert() {
            modalAlerts = max(0, modalAlerts - 1)
            if modalAlerts == 0 { windows.keepRegular(for: Self.alert, false) }
        }

        func standardUserDriverWillFinishUpdateSession() { endSession() }
    }
#endif
