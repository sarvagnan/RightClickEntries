import AppKit
import FinderToolsCore
import SwiftUI

/// The sections of the main Finder Tools window.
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
            List(selection: $app.section) {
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
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 620)
        .onChange(of: app.section) { _, section in
            Measure.recordAfterDisplay("section change to drawn (\(section?.rawValue ?? "none"))", since: switchStarted)
        }
    }

    /// When the sidebar selection changed, for timing section switches.
    private var switchStarted: CFTimeInterval { Measure.now() }

    private func row(_ section: MainSection) -> some View {
        Label {
            HStack {
                Text(section.title)
                Spacer()
                if section == .setup, app.health.hasFailures {
                    Circle().fill(.orange).frame(width: 7, height: 7)
                        .accessibilityLabel("Needs attention")
                }
            }
        } icon: {
            // A plain sidebar symbol, which takes the system accent colour like Finder’s.
            Image(systemName: section.symbol)
        }
        .tag(section)
        .accessibilityIdentifier("section-\(section.rawValue)")
    }

    @ViewBuilder private var detail: some View {
        switch app.section ?? .menu {
        case .menu: MenuEditorView(model: app.menuEditor, showsPreview: app.showsMenuPreview, onReset: app.confirmResetMenu)
        case .scripts: ScriptsPane(app: app)
        case .templates: TemplatesPane(app: app)
        case .shortcuts, .general: MenuEditorView(model: app.menuEditor, onReset: app.confirmResetMenu)
        case .undo: UndoPane(jobs: app.jobs)
        case .setup: SetupView(app: app)
        case .guide: CommandGuideView(app: app)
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
