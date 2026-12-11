import SwiftUI

/// System Setup: a summary, then every check, with a button for the ones that have a fix.
struct SetupView: View {
    let app: AppModel
    @State private var sortCache = ChecksSortCache()

    var body: some View {
        let sortedChecks = sortCache.sorted(app.health.checks, refreshedAt: app.health.lastRefresh)
        Form {
            Section {
                summary
            }
            Section {
                ForEach(sortedChecks) { check in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        StatusIcon(status: check.status)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(check.title)
                            Text(check.detail)
                                .font(.content(.callout))
                                .foregroundStyle(Color.secondaryText)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let fix = check.fix {
                            Button(fix.title) { app.health.perform(fix) }
                        }
                    }
                    .padding(.vertical, 3)
                    .accessibilityElement(children: .combine)
                    // Combining drops the selectable detail text, and macOS reports no value for the
                    // combined row, so the label carries all three; the fix button stays an action.
                    .accessibilityLabel("\(StatusIcon.name(check.status)), \(check.title), \(check.detail)")
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth(680)
        .overlay { if app.health.checks.isEmpty { ProgressView("Checking…") } }
        .frame(minWidth: 520, minHeight: 380)
    }

    private var summary: some View {
        let problems = app.health.checks.filter { $0.status == .failure || $0.status == .warning }
        let checked = app.health.lastRefresh.map { "Checked at \($0.formatted(date: .omitted, time: .shortened))." } ?? ""
        return HStack(spacing: 14) {
            Image(systemName: problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 34))
                .foregroundStyle(problems.isEmpty ? .green : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(problems.isEmpty ? "RightClickEntries is set up"
                     : problems.count == 1 ? "One thing needs your attention" : "\(problems.count) things need your attention")
                    .font(.title3.weight(.semibold))
                Text(problems.isEmpty ? "Everything is working. \(checked)" : "Everything else is working. \(checked)")
                    .foregroundStyle(Color.secondaryText)
            }
        }
        .padding(.vertical, 4)
    }
}

private final class ChecksSortCache {
    private var lastRefresh: Date?
    private var lastSignature: [(id: String, status: HealthMonitor.Status, detail: String)] = []
    private var cached: [HealthMonitor.Check] = []

    /// Problems first, so the one thing to fix is at the top.
    func sorted(_ checks: [HealthMonitor.Check], refreshedAt: Date?) -> [HealthMonitor.Check] {
        if refreshedAt == lastRefresh, checks.count == lastSignature.count,
           zip(checks, lastSignature).allSatisfy({ $0.id == $1.id && $0.status == $1.status && $0.detail == $1.detail }) {
            return cached
        }
        let result = checks.enumerated().sorted { a, b in
            let (ra, rb) = (Self.rank(a.element.status), Self.rank(b.element.status))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        lastRefresh = refreshedAt
        lastSignature = checks.map { ($0.id, $0.status, $0.detail) }
        cached = result
        return result
    }

    private static func rank(_ status: HealthMonitor.Status) -> Int {
        switch status {
        case .failure: 0
        case .warning: 1
        case .ok: 2
        case .info: 3
        }
    }
}

struct StatusIcon: View {
    let status: HealthMonitor.Status

    var body: some View {
        switch status {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.successText).accessibilityLabel(Self.name(status))
        case .info: Image(systemName: "info.circle.fill").foregroundStyle(.blue).accessibilityLabel(Self.name(status))
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel(Self.name(status))
        case .failure: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.dangerText).accessibilityLabel(Self.name(status))
        }
    }

    /// What VoiceOver says for the status.
    static func name(_ status: HealthMonitor.Status) -> String {
        switch status {
        case .ok: "OK"
        case .info: "Info"
        case .warning: "Warning"
        case .failure: "Problem"
        }
    }
}

extension HealthMonitor.Fix {
    var title: String {
        switch self {
        case .manageExtension: "Manage Extensions…"
        case .openFullDiskAccess: "Open Privacy Settings…"
        case .republishConfig: "Rewrite Menu"
        case .registerExtension: "Register Extension"
        case .revealApp: "Show in Finder"
        case .copySevenZipInstall: "Copy Install Command"
        case .grantHome: "Allow Access…"
        }
    }
}

/// Setup's toolbar (see `MainToolbar`).
struct SetupToolbar: ToolbarContent {
    let app: AppModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { app.showWelcome() } label: {
                Label("Permissions", systemImage: "hand.raised")
            }
            .labelStyle(.titleAndIcon)
            .help("What RightClickEntries needs from macOS, and why")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { Task { await app.health.refresh() } } label: {
                Label("Check Again", systemImage: "arrow.clockwise")
            }
            .labelStyle(.titleAndIcon)
            .keyboardShortcut("r")
        }
    }
}
