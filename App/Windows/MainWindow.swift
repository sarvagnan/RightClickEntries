import AppKit
import FinderToolsCore
import SwiftUI

/// The sections of the main Finder Tools window.
enum MainSection: String, CaseIterable, Identifiable {
    case menu, scripts, templates, shortcuts, undo, setup, guide, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .menu: "Finder Menu"
        case .scripts: "Scripts"
        case .templates: "Templates"
        case .shortcuts: "Shortcuts"
        case .undo: "Undo"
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

/// The app's main window: everything you can edit, in one place, with a sidebar.
struct MainWindowView: View {
    @Bindable var app: AppModel
    @State private var menuModel: MenuEditorModel

    init(app: AppModel) {
        self.app = app
        _menuModel = State(initialValue: MenuEditorModel(publisher: app.publisher))
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $app.section) {
                Section("Customize") {
                    row(.menu)
                    row(.scripts)
                    row(.templates)
                    row(.shortcuts)
                }
                Section("Status") {
                    row(.undo)
                    row(.setup)
                }
                Section("Help") {
                    row(.guide)
                }
                Section {
                    row(.general)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 1080, minHeight: 620)
    }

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
            SymbolTile(symbol: section.symbol, color: section.tint)
        }
        .tag(section)
        .accessibilityIdentifier("section-\(section.rawValue)")
    }

    @ViewBuilder private var detail: some View {
        switch app.section ?? .menu {
        case .menu: MenuEditorView(model: menuModel)
        case .scripts: ScriptsPane(app: app)
        case .templates: TemplatesPane(app: app)
        case .shortcuts: ShortcutsPane(app: app)
        case .undo: UndoPane(jobs: app.jobs)
        case .setup: SetupView(app: app)
        case .guide: CommandGuideView(app: app)
        case .general: GeneralSettings(app: app)
        }
    }
}

/// The pane's name at the leading edge of the toolbar.
struct PaneTitle: ToolbarContent {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Text(title).font(.headline).padding(.horizontal, 4)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}
