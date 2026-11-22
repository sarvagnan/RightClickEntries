import AppKit
import FinderSync
import RightClickEntriesCore
import Observation

/// The checks on the System Setup page.
@MainActor @Observable
final class HealthMonitor {
    enum Status: Comparable { case ok, info, warning, failure }

    enum Fix {
        case manageExtension, openFullDiskAccess, republishConfig, registerExtension, revealApp, copySevenZipInstall, grantHome
    }

    struct Check: Identifiable {
        let id: String
        let title: String
        let status: Status
        let detail: String
        var fix: Fix?
    }

    nonisolated static let extensionID = "com.sarvagnan.RightClickEntries.Extension"

    private(set) var checks: [Check] = []
    private(set) var lastRefresh: Date?
    private var protocolMismatch: String?
    @ObservationIgnored private let publisher: ConfigPublisher
    @ObservationIgnored private let fileAccess: FileAccess

    init(publisher: ConfigPublisher, fileAccess: FileAccess) {
        self.publisher = publisher
        self.fileAccess = fileAccess
    }

    var hasFailures: Bool { checks.contains { $0.status == .failure } }

    func recordProtocolMismatch(_ message: String) {
        protocolMismatch = message
        Task { await refresh() }
    }

    func refresh() async {
        // The App Store edition's sandbox can't run pluginkit, use Full Disk Access usefully,
        // or run 7-Zip; it checks its file access instead.
        if Edition.isAppStore {
            checks = [extensionEnabled(), homeAccess(), versions(), menuConfig(), volumes()]
            lastRefresh = Date()
            return
        }
        let registrations = await Task.detached { Self.pluginkitRegistrations() }.value
        checks = [
            extensionEnabled(),
            registeredCopy(registrations),
            versions(),
            menuConfig(),
            fullDiskAccess(),
            sevenZip(),
            volumes(),
        ]
        lastRefresh = Date()
    }

    func perform(_ fix: Fix) {
        switch fix {
        case .manageExtension:
            FIFinderSyncController.showExtensionManagementInterface()
        case .openFullDiskAccess:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        case .republishConfig:
            publisher.publish()
        case .registerExtension:
            let path = embeddedExtension.path(percentEncoded: false)
            Task.detached {
                Self.pluginkit(["-a", path])
                Self.pluginkit(["-e", "use", "-i", Self.extensionID])
            }
        case .revealApp:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .copySevenZipInstall:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.sevenZipInstall, forType: .string)
        case .grantHome:
            fileAccess.requestHome()
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await refresh()
        }
    }

    // MARK: Checks

    private func extensionEnabled() -> Check {
        FIFinderSyncController.isExtensionEnabled
            ? Check(id: "enabled", title: "Finder extension enabled", status: .ok, detail: "Finder shows the RightClickEntries menu items.")
            : Check(id: "enabled", title: "Finder extension enabled", status: .failure,
                    detail: "Turn on RightClickEntries in System Settings → General → Login Items & Extensions.", fix: .manageExtension)
    }

    private func homeAccess() -> Check {
        let title = "Access to your files"
        return fileAccess.homeGranted
            ? Check(id: "access", title: title, status: .ok,
                    detail: "RightClickEntries can work in your home folder. Other disks are asked for the first time you use them.")
            : Check(id: "access", title: title, status: .failure,
                    detail: "Allow access to your home folder, so commands can work on the files you right-click.", fix: .grantHome)
    }

    private var embeddedExtension: URL {
        Bundle.main.builtInPlugInsURL!.appending(path: "RightClickEntriesExtension.appex", directoryHint: .isDirectory)
    }

    private func registeredCopy(_ registrations: [String]) -> Check {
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

    private func versions() -> Check {
        let title = "App and extension from the same build"
        if let protocolMismatch {
            return Check(id: "versions", title: title, status: .failure, detail: protocolMismatch)
        }
        let app = Self.version(Bundle.main.infoDictionary)
        let ext = Self.version(Bundle(url: embeddedExtension)?.infoDictionary)
        return app == ext
            ? Check(id: "versions", title: title, status: .ok, detail: "Version \(app), protocol \(CommandEnvelope.currentProtocolVersion).")
            : Check(id: "versions", title: title, status: .failure, detail: "The app is \(app) but its extension is \(ext). Reinstall.")
    }

    private func menuConfig() -> Check {
        let title = "Finder menu saved"
        if let error = publisher.lastError {
            return Check(id: "config", title: title, status: .failure, detail: "Couldn’t write it: \(error)", fix: .republishConfig)
        }
        guard let saved = try? MenuConfigStore.load() else {
            return Check(id: "config", title: title, status: .failure,
                         detail: "\(MenuConfigStore.configURL.path(percentEncoded: false)) is missing or unreadable.", fix: .republishConfig)
        }
        let templates = Templates.list(in: MenuConfigStore.templatesURL).count
        return Check(id: "config", title: title, status: .ok,
                     detail: "\(saved.entries.count) menu items, \(templates) templates.")
    }

    private func fullDiskAccess() -> Check {
        let granted = FileManager.default.isReadableFile(atPath: "/Library/Application Support/com.apple.TCC/TCC.db")
        return granted
            ? Check(id: "fda", title: "Full Disk Access", status: .ok, detail: "Granted, so macOS doesn’t ask before RightClickEntries works in protected folders.")
            : Check(id: "fda", title: "Full Disk Access", status: .warning,
                    detail: "Optional. Without it, macOS asks the first time a command touches Desktop, Documents, Downloads, iCloud Drive or each external or network drive, and other apps’ private data (Mail, Messages, Safari) stays unreadable, so Show Sizes undercounts there. With ad-hoc signing, grants reset on every rebuild.",
                    fix: .openFullDiskAccess)
    }

    /// The Terminal command that installs 7-Zip, which Compress uses for 7z archives.
    static let sevenZipInstall = "brew install sevenzip"

    private func sevenZip() -> Check {
        if let path = Archiver.sevenZipPath() {
            return Check(id: "7zip", title: "7-Zip", status: .ok, detail: "Installed at \(path): Compress offers 7z and password-protected archives.")
        }
        return Check(id: "7zip", title: "7-Zip", status: .info,
                     detail: "Optional. Install it with Homebrew (\(Self.sevenZipInstall)) to compress 7z and password-protected archives.",
                     fix: .copySevenZipInstall)
    }

    private func volumes() -> Check {
        let names = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey],
                                                           options: [.skipHiddenVolumes]) ?? [])
            .compactMap { try? $0.resourceValues(forKeys: [.volumeNameKey]).volumeName }
        return Check(id: "volumes", title: "Monitored volumes", status: .info,
                     detail: names.isEmpty ? "None" : names.joined(separator: ", "))
    }

    // MARK: Helpers

    private static func version(_ info: [String: Any]?) -> String {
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
        process.standardError = Pipe()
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
