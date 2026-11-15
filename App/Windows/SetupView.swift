import SwiftUI

/// System Setup: every check, with a button for the ones that have a fix.
struct SetupView: View {
    let app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(app.health.checks) { check in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StatusIcon(status: check.status)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(check.title).font(.headline)
                        Text(check.detail)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let fix = check.fix {
                        Button(fix.title) { app.health.perform(fix) }
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .overlay {
                if app.health.checks.isEmpty { ProgressView("Checking…") }
            }
            Divider()
            HStack {
                if let date = app.health.lastRefresh {
                    Text("Checked \(date.formatted(date: .omitted, time: .standard))")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Templates Folder") { app.openTemplatesFolder() }
                Button("Check Again") { Task { await app.health.refresh() } }
                    .keyboardShortcut("r")
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 380)
    }
}

struct StatusIcon: View {
    let status: HealthMonitor.Status

    var body: some View {
        switch status {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("OK")
        case .info: Image(systemName: "info.circle.fill").foregroundStyle(.blue).accessibilityLabel("Info")
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Warning")
        case .failure: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("Problem")
        }
    }
}

extension HealthMonitor.Fix {
    var title: String {
        switch self {
        case .manageExtension: "Manage Extensions…"
        case .openFullDiskAccess: "Open Privacy Settings…"
        case .republishConfig: "Rewrite Config"
        }
    }
}
