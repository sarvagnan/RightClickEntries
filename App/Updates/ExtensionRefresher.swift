import Darwin
import Foundation
import RightClickEntriesCore

/// The first launch of a new build re-registers the Finder extension and retires the old one's
/// process (Developer ID edition, installed in an Applications folder).
///
/// Sparkle installs an update by replacing the app bundle at the same path, then relaunches it.
/// Two things can still point at the previous version afterwards:
/// - pluginkit's registration, which is keyed by path and version and is refreshed only when
///   something registers the bundle again. `pluginkit -a` registers this copy's extension, as
///   Setup's Register button and scripts/install.sh do. It doesn't change whether the extension
///   is turned on (`pluginkit -e`), which stays the user's choice.
/// - the extension process Finder started before the update. It keeps running the old code (and
///   reading the new app's menu file with it) until it exits. Stopping it is enough: Finder starts
///   the extension again, from the new bundle, the next time it needs the menu. Only processes
///   that started before this app did are stopped, so one Finder already started from the new
///   bundle is left alone.
///
/// Finder itself isn't restarted: that closes its windows, and needs the user's say-so.
/// The App Store edition can't do either from its sandbox, and the App Store relaunches nothing,
/// so it's left to macOS there.
enum ExtensionRefresher {
    /// Runs once per build; call at launch. Returns whether it refreshed anything.
    @discardableResult
    static func refreshIfNewBuild() async -> Bool {
        guard !Edition.isAppStore, isInstalled(Bundle.main.bundleURL) else { return false }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let defaults = UserDefaults.standard
        guard ExtensionRefresh.isNeeded(lastBuild: defaults.string(forKey: ExtensionRefresh.lastBuildKey), currentBuild: build) else {
            return false
        }
        let appex = Bundle.main.builtInPlugInsURL!.appending(path: "RightClickEntriesExtension.appex", directoryHint: .isDirectory)
        await Task.detached(priority: .utility) {
            HealthMonitor.pluginkit(["-a", appex.path(percentEncoded: false)])
            let name = Bundle(url: appex)?.executableURL?.lastPathComponent ?? "RightClickEntriesExtension"
            stopStaleExtensionProcesses(named: name)
        }.value
        defaults.set(build, forKey: ExtensionRefresh.lastBuildKey)
        return true
    }

    /// Only a copy in an Applications folder is registered; a build folder's copy would take the
    /// registration away from the installed one (see the Setup check "Extension loaded from this
    /// copy").
    private static func isInstalled(_ app: URL) -> Bool {
        let path = app.standardizedFileURL.path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path(percentEncoded: false)
        return path.hasPrefix("/Applications/") || path.hasPrefix(home.hasSuffix("/") ? home : home + "/")
    }

    private nonisolated static func stopStaleExtensionProcesses(named name: String) {
        guard let appStarted = startTime(of: getpid()) else { return }
        let uid = getuid()
        let stale = ExtensionRefresh.staleExtensionProcesses(runningProcesses(forUser: uid), executableName: name,
                                                             userID: uid, appStarted: appStarted)
        for pid in stale { kill(pid, SIGTERM) }
    }

    private nonisolated static func runningProcesses(forUser userID: uid_t) -> [ExtensionRefresh.RunningProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled)).compactMap { pid in
            guard pid > 0, let info = bsdInfo(pid), info.pbi_uid == userID else { return nil }
            var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return nil }
            let started = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            return ExtensionRefresh.RunningProcess(pid: pid, name: String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), userID: info.pbi_uid, started: started)
        }
    }

    private nonisolated static func startTime(of pid: pid_t) -> Date? {
        bsdInfo(pid).map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1_000_000) }
    }

    private nonisolated static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}
