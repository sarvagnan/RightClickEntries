import AppKit
import FinderSync
import Observation
import RightClickEntriesCore

/// The checks on the System Setup page.
@MainActor @Observable
final class HealthMonitor {
    enum Status: Comparable, Sendable { case ok, info, warning, failure }

    enum Fix: Equatable, Sendable {
        case manageExtension, openFullDiskAccess, republishConfig, registerExtension, revealApp, copySevenZipInstall, grantHome
    }

    struct Check: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let status: Status
        let detail: String
        var fix: Fix?
    }

    private struct ProbeResults: Sendable {
        let enabled: Check
        let versions: Check
        let configURL: URL
        let savedEntries: Int?
        let volumes: Check
        let developerID: (copy: Check, fullDiskAccess: Check, sevenZip: Check)?
    }

    // A slow mount can hold one check even after a newer refresh starts.
    private nonisolated static let probeQueue = DispatchQueue(
        label: "com.sarvagnan.RightClickEntries.health-probes", qos: .utility, attributes: .concurrent
    )

    nonisolated static let extensionID = "com.sarvagnan.RightClickEntries.Extension"

    private(set) var checks: [Check] = []
    private(set) var hasFailures = false
    private(set) var lastRefresh: Date?
    private var protocolMismatch: String?
    @ObservationIgnored private var cachedCopyCheck: Check?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var activeRefresh: Task<Void, Never>?
    @ObservationIgnored private let publisher: ConfigPublisher
    @ObservationIgnored private let fileAccess: FileAccess

    init(publisher: ConfigPublisher, fileAccess: FileAccess) {
        self.publisher = publisher
        self.fileAccess = fileAccess
    }

    func recordProtocolMismatch(_ message: String) {
        protocolMismatch = message
        Task { await refresh() }
    }

    func refresh(includePluginKit: Bool = true) async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let publishedEntryCount = publisher.lastPublished?.entryCount
        let publishedStat = publisher.lastPublishedStat
        let reuseCopyCheck = includePluginKit ? nil : cachedCopyCheck
        activeRefresh = Task {
            let isAppStore = Edition.isAppStore
            async let probeTask = Self.probe(isAppStore: isAppStore,
                                             knownConfigEntries: publishedEntryCount,
                                             knownConfigStat: publishedStat,
                                             reusedCopyCheck: reuseCopyCheck)
            // The App Store edition's sandbox can't run pluginkit, use Full Disk Access usefully,
            // or run 7-Zip; it checks its file access instead.
            async let homeTask = isAppStore ? fileAccess.homeGranted : false
            let (probes, homeGranted) = await (probeTask, homeTask)
            guard generation == refreshGeneration else { return }

            var versions = probes.versions
            if let protocolMismatch {
                versions = Check(id: versions.id, title: versions.title, status: .failure, detail: protocolMismatch)
            }
            let config = menuConfig(savedEntries: probes.savedEntries, at: probes.configURL)
            let updated: [Check]
            if let developerID = probes.developerID {
                cachedCopyCheck = developerID.copy
                updated = [
                    probes.enabled, developerID.copy, versions, config,
                    developerID.fullDiskAccess, developerID.sevenZip, probes.volumes,
                ]
            } else {
                updated = [probes.enabled, homeAccess(granted: homeGranted), versions, config, probes.volumes]
            }
            if checks != updated { checks = updated }
            let failures = updated.contains { $0.status == .failure }
            if hasFailures != failures { hasFailures = failures }
            lastRefresh = Date()
            activeRefresh = nil
        }
        // Startup reads these checks after awaiting refresh, even if another request superseded it.
        while let activeRefresh {
            await activeRefresh.value
        }
    }

    func perform(_ fix: Fix) {
        switch fix {
        case .manageExtension:
            FIFinderSyncController.showExtensionManagementInterface()
        case .openFullDiskAccess:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        case .republishConfig:
            let publication = publisher.publish(repairing: true)
            Task {
                await publication.value
                await refresh()
            }
            return
        case .registerExtension:
            let path = Self.embeddedExtension.path(percentEncoded: false)
            let registration = Task.detached {
                Self.pluginkit(["-a", path])
                Self.pluginkit(["-e", "use", "-i", Self.extensionID])
            }
            Task {
                await registration.value
                await refresh()
            }
            return
        case .revealApp:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .copySevenZipInstall:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.sevenZipInstall, forType: .string)
        case .grantHome:
            Task {
                await fileAccess.requestHome()
                await refresh()
            }
            return
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await refresh()
        }
    }

    // MARK: Checks

    private nonisolated static func probe(isAppStore: Bool, knownConfigEntries: Int?,
                                          knownConfigStat: ConfigPublisher.FileStat?,
                                          reusedCopyCheck: Check?) async -> ProbeResults {
        async let volumesCheck = onProbeQueue { volumes() }
        async let enabledCheck = onProbeQueue { extensionEnabled() }
        async let versionsCheck = onProbeQueue { versions() }
        async let configResult: (URL, Int?) = onProbeQueue {
            let configURL = MenuConfigStore.configURL
            if let knownConfigEntries, let knownConfigStat,
               ConfigPublisher.statFile(at: configURL) == knownConfigStat {
                return (configURL, knownConfigEntries)
            }
            let savedEntries = (try? MenuConfigStore.load(from: configURL))?.entryCount
            return (configURL, savedEntries)
        }
        async let developerIDResult: (copy: Check, fullDiskAccess: Check, sevenZip: Check)? = {
            guard !isAppStore else { return nil }
            async let copyCheck: Check = if let reusedCopyCheck {
                reusedCopyCheck
            } else {
                await onProbeQueue { registeredCopy(pluginkitRegistrations()) }
            }
            async let fdaCheck = onProbeQueue { fullDiskAccess() }
            async let sevenZipCheck = onProbeQueue { sevenZip() }
            return await (copyCheck, fdaCheck, sevenZipCheck)
        }()
        let (enabled, versions, config, volumes, developerID) =
            await (enabledCheck, versionsCheck, configResult, volumesCheck, developerIDResult)
        return ProbeResults(enabled: enabled, versions: versions, configURL: config.0,
                            savedEntries: config.1, volumes: volumes, developerID: developerID)
    }

    private nonisolated static func onProbeQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            probeQueue.async { continuation.resume(returning: work()) }
        }
    }

    private nonisolated static func extensionEnabled() -> Check {
        FIFinderSyncController.isExtensionEnabled
            ? Check(id: "enabled", title: "Finder extension enabled", status: .ok, detail: "Finder shows the RightClickEntries menu items.")
            : Check(id: "enabled", title: "Finder extension enabled", status: .failure,
                    detail: "Turn on RightClickEntries in System Settings → General → Login Items & Extensions.", fix: .manageExtension)
    }

    private func homeAccess(granted: Bool) -> Check {
        let title = "Access to your files"
        return granted
            ? Check(id: "access", title: title, status: .ok,
                    detail: "RightClickEntries can work in your home folder. Other disks are asked for the first time you use them.")
            : Check(id: "access", title: title, status: .failure,
                    detail: "Allow access to your home folder, so commands can work on the files you right-click.", fix: .grantHome)
    }

    private nonisolated static var embeddedExtension: URL {
        Bundle.main.builtInPlugInsURL!.appending(path: "RightClickEntriesExtension.appex", directoryHint: .isDirectory)
    }

    private nonisolated static func registeredCopy(_ registrations: [String]) -> Check {
        let title = "Extension loaded from this copy"
        let expected = embeddedExtension.standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: ["/"])
        let normalized = registrations.map { $0.trimmingCharacters(in: ["/"]) }
        let appPath = PathFormat.posixPath(Bundle.main.bundleURL)
        if normalized.isEmpty {
            return Check(id: "copy", title: title, status: .failure,
                         detail: "macOS hasn’t registered the Finder extension in this copy of RightClickEntries. Register it, then turn it on if Finder still doesn’t show the menu.",
                         fix: .registerExtension)
        }
        if !normalized.contains(expected) {
            return Check(id: "copy", title: title, status: .failure,
                         detail: "macOS is using the extension in another copy: \(registrations.joined(separator: ", ")). Register this copy instead, and delete the other one.",
                         fix: .registerExtension)
        }
        if normalized.count > 1 {
            return Check(id: "copy", title: title, status: .warning,
                         detail: "Other copies are also registered: \(registrations.filter { $0.trimmingCharacters(in: ["/"]) != expected }.joined(separator: ", ")).")
        }
        if !appPath.hasPrefix("/Applications/") {
            return Check(id: "copy", title: title, status: .warning,
                         detail: "Running from \(appPath). Move RightClickEntries to the Applications folder and open it from there, so macOS keeps loading the same copy.",
                         fix: .revealApp)
        }
        return Check(id: "copy", title: title, status: .ok, detail: appPath)
    }

    private nonisolated static func versions() -> Check {
        let title = "App and extension from the same build"
        let app = Self.version(Bundle.main.infoDictionary)
        let ext = Self.version(Bundle(url: embeddedExtension)?.infoDictionary)
        return app == ext
            ? Check(id: "versions", title: title, status: .ok, detail: "Version \(app), protocol \(CommandEnvelope.currentProtocolVersion).")
            : Check(id: "versions", title: title, status: .failure, detail: "The app is \(app) but its extension is \(ext). Reinstall.")
    }

    private func menuConfig(savedEntries: Int?, at url: URL) -> Check {
        let title = "Finder menu saved"
        if let error = publisher.lastError {
            return Check(id: "config", title: title, status: .failure, detail: "Couldn’t write it: \(error)", fix: .republishConfig)
        }
        guard let savedEntries else {
            return Check(id: "config", title: title, status: .failure,
                         detail: "\(url.path(percentEncoded: false)) is missing or unreadable.", fix: .republishConfig)
        }
        let templates = publisher.currentContext().templates.count
        return Check(id: "config", title: title, status: .ok,
                     detail: "\(savedEntries) menu items, \(templates) templates.")
    }

    private nonisolated static func fullDiskAccess() -> Check {
        return Permissions.hasFullDiskAccess
            ? Check(id: "fda", title: "Full Disk Access", status: .ok, detail: "Granted, so macOS doesn’t ask before RightClickEntries works in protected folders.")
            : Check(id: "fda", title: "Full Disk Access", status: .info,
                    detail: "Optional. Without it, macOS asks the first time a command touches Desktop, Documents, Downloads, iCloud Drive or each external or network drive, and other apps’ private data (Mail, Messages, Safari) stays unreadable, so Show Sizes undercounts there.",
                    fix: .openFullDiskAccess)
    }

    /// The Terminal command that installs 7-Zip, which Compress uses for 7z archives.
    nonisolated static let sevenZipInstall = "brew install sevenzip"

    private nonisolated static func sevenZip() -> Check {
        if let path = Archiver.sevenZipPath() {
            return Check(id: "7zip", title: "7-Zip", status: .ok, detail: "Installed at \(path): Compress offers 7z and password-protected archives.")
        }
        return Check(id: "7zip", title: "7-Zip", status: .info,
                     detail: "Optional. Install it with Homebrew (\(Self.sevenZipInstall)) to compress 7z and password-protected archives.",
                     fix: .copySevenZipInstall)
    }

    private nonisolated static func volumes() -> Check {
        let names = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey],
                                                           options: [.skipHiddenVolumes]) ?? [])
            .compactMap { try? $0.resourceValues(forKeys: [.volumeNameKey]).volumeName }
        return Check(id: "volumes", title: "Monitored volumes", status: .info,
                     detail: names.isEmpty ? "None" : names.joined(separator: ", "))
    }

    // MARK: Helpers

    private nonisolated static func version(_ info: [String: Any]?) -> String {
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// Runs pluginkit, for registering and enabling this copy’s extension.
    nonisolated static func pluginkit(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pluginkit")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// Paths of every registered copy of the extension, from `pluginkit -mAvvv`.
    nonisolated static func pluginkitRegistrations() -> [String] {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pluginkit")
        process.arguments = ["-mAvvv", "-i", extensionID]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("Path = ") else { return nil }
            return String(trimmed.dropFirst("Path = ".count))
        }
    }
}
