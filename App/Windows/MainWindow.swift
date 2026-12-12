import AppKit
import RightClickEntriesCore
import SwiftUI

/// The sections of the main RightClickEntries window.
enum MainSection: String, CaseIterable, Identifiable {
    case menu, scripts, templates, shortcuts, undo, setup, guide, general

    /// The sections in the main window’s sidebar, in order. General and Shortcuts are tabs of
    /// the Settings window.
    static let sidebar: [MainSection] = [.menu, .scripts, .templates, .undo, .setup, .guide]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .menu: "Finder Menu"
        case .scripts: "Scripts"
        case .templates: "Templates"
        case .shortcuts: "Shortcuts"
        case .undo: "Undo History"
        case .setup: "Setup"
        case .guide: "Command Guide"
        case .general: "General"
        }
    }

    var symbol: String {
        switch self {
        case .menu: "filemenu.and.selection"
        case .scripts: "chevron.left.forwardslash.chevron.right"
        case .templates: "doc.badge.plus"
        case .shortcuts: "command"
        case .undo: "arrow.uturn.backward"
        case .setup: "checkmark.shield"
        case .guide: "book"
        case .general: "gearshape"
        }
    }

    var tint: Color {
        switch self {
        case .menu: .blue
        case .scripts: .green
        case .templates: .orange
        case .shortcuts: .gray
        case .undo: .purple
        case .setup: .teal
        case .guide: .indigo
        case .general: .gray
        }
    }
}

/// The app’s main window: everything you can edit, in one place, with a sidebar.
struct MainWindowView: View {
    @Bindable var app: AppModel

    var body: some View {
        NavigationSplitView(columnVisibility: $app.sidebarVisibility) {
            // The highlight follows a click at once; the pane follows a frame later.
            List(selection: Binding(get: { app.sidebarSelection }, set: app.selectFromSidebar)) {
                // Three groups, without headings: with six sections the grouping reads on its
                // own, and the system’s sidebar heading colour is below 4.5:1.
                Section {
                    row(.menu)
                    row(.scripts)
                    row(.templates)
                }
                Section {
                    row(.undo)
                    row(.setup)
                }
                Section {
                    row(.guide)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            // Each section's pane is built once and kept; see PaneContainer.swift.
            PaneHost(app: app, section: app.section ?? .menu)
                // Panes run under the toolbar, as a SwiftUI pane did.
                .ignoresSafeArea()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { MainToolbar(app: app) }
        }
        .frame(minWidth: 900, minHeight: 620)
    }

    private func row(_ section: MainSection) -> some View {
        Label {
            HStack {
                Text(section.title)
                Spacer()
                if section == .setup {
                    SetupBadge(health: app.health)
                }
            }
        } icon: {
            // A plain sidebar symbol, which takes the system accent colour like Finder’s.
            Image(systemName: section.symbol)
        }
        .tag(section)
        .accessibilityIdentifier("section-\(section.rawValue)")
    }
}

/// Isolates health-monitor observation so background checks don't invalidate the sidebar or detail host.
private struct SetupBadge: View {
    let health: HealthMonitor

    var body: some View {
        if health.hasFailures {
            Circle().rowStatusColor(.warningSymbol).frame(width: 7, height: 7)
                .accessibilityLabel("Needs attention")
        }
    }
}

/// The pane’s name at the leading edge of the toolbar.
struct PaneTitle: ToolbarContent {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Text(title).font(.headline).padding(.horizontal, 4)
        }
        .sharedBackgroundVisibility(.hidden)
        // Push the pane's actions to the trailing edge, where macOS puts persistent actions.
        ToolbarSpacer(.flexible)
    }
}
