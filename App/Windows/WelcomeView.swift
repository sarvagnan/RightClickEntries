import AppKit
import SwiftUI

/// Shown at the first launch: what RightClickEntries needs from macOS and why, with a button
/// for each permission that hasn't been given. Its states follow System Settings live, so
/// turning something on there ticks it here.
struct WelcomeView: View {
    let app: AppModel
    @State private var appIsActive = NSApp.isActive
    private var permissions: Permissions { app.permissions }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section {
                    ForEach(permissions.items) { item in
                        PermissionRow(item: item) { permissions.perform($0) }
                    }
                }
            }
            .formStyle(.grouped)
            .overlay { if permissions.items.isEmpty { ProgressView() } }
            footer
        }
        .frame(minWidth: 600, idealWidth: 640, minHeight: 560, idealHeight: 640)
        // Follow System Settings while the app is inactive and check again on return.
        .task(id: appIsActive) {
            await permissions.refresh(afterCurrent: appIsActive)
            while !Task.isCancelled && !permissions.allGranted {
                do { try await Task.sleep(for: .seconds(1.5)) }
                catch { return }
                await permissions.refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appIsActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            appIsActive = false
        }
        .onDisappear {
            UserDefaults.standard.set(true, forKey: Permissions.welcomeDoneKey)
            Task { await app.health.refresh() }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to RightClickEntries")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("RightClickEntries adds commands to Finder’s right-click menu. Before it can, macOS needs you to allow a few things. Here’s what each one is for.")
                    .foregroundStyle(Color.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .padding(.bottom, 4)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Text(permissions.requiredAllowed
                     ? "You can come back to this from Setup in the main window."
                     : "Finder shows RightClickEntries’ commands once everything marked Required is allowed.")
                    .font(.callout)
                    .foregroundStyle(Color.secondaryText)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if permissions.requiredAllowed {
                    Button("Get Started") { finish(openMain: true) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Set Up Later") { finish(openMain: false) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    private func finish(openMain: Bool) {
        app.windows.close("welcome")
        if openMain { app.showMain() }
    }
}

private struct PermissionRow: View {
    let item: Permissions.Item
    let perform: (Permissions.Action) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SymbolTile(symbol: item.symbol, color: Color(nsColor: item.color), size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.title).font(.headline).accessibilityAddTraits(.isHeader)
                    NeedTag(need: item.need)
                }
                Text(item.detail)
                    .font(.callout)
                    .foregroundStyle(Color.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            trailing
                .frame(minHeight: 30)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var trailing: some View {
        switch item.state {
        case .allowed:
            Label("Allowed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Color.successText)
                .fixedSize()
        case .informational:
            EmptyView()
        case .notAllowed, .denied:
            if let action = item.action {
                Button(action.title) { perform(action) }
                    .fixedSize()
                    .accessibilityLabel("\(action.title) \(item.title)")
            }
        }
    }
}

private struct NeedTag: View {
    let need: Permissions.Need

    var body: some View {
        Text(need.label)
            .font(.caption.weight(.medium))
            .foregroundStyle(need == .required ? Color.accentColor : Color.secondaryText)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
                Capsule().strokeBorder(need == .required ? Color.accentColor : Color.secondary.opacity(0.5))
            )
    }
}

extension Permissions.Action {
    var title: String {
        switch self {
        case .turnOnExtension: "Turn On…"
        case .allowHome: "Allow Access…"
        case .allowNotifications: "Allow"
        case .openNotificationSettings, .openAutomationSettings, .openFullDiskAccess: "Open Settings…"
        case .allowFinderAutomation: "Allow…"
        }
    }
}
