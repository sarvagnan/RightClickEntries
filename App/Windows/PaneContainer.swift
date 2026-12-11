import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Whether this pane is the main window's current section. Panes stay alive while another
    /// section shows, so work that belongs to opening or leaving a section keys off this
    /// rather than `onAppear` and `onDisappear`, and menu-bar requests go only to this pane.
    @Entry var isActivePane = true
}

/// The main window's detail: each section's pane, built once and kept, so returning to a
/// section shows it as it was instead of building it again (a few hundred milliseconds for
/// Finder Menu). Sections not yet opened are built in quiet moments after the window opens.
///
/// Panes are hidden rather than removed, so their SwiftUI updates keep running; a hidden
/// view takes no part in the key-view loop or in accessibility. Only the shown pane follows
/// the window's size, so a resize doesn't lay out every pane.
struct PaneHost: NSViewControllerRepresentable {
    let app: AppModel
    let section: MainSection

    func makeNSViewController(context: Context) -> PaneContainerController {
        PaneContainerController(app: app)
    }

    func updateNSViewController(_ controller: PaneContainerController, context: Context) {
        controller.show(section)
    }
}

final class PaneContainerController: NSViewController {
    private let app: AppModel
    private var panes: [MainSection: NSHostingController<PaneRoot>] = [:]
    private var laidOutSizes: [MainSection: CGSize] = [:]
    private var shown: MainSection?
    private var buildScheduled = false

    init(app: AppModel) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        view = PaneContainerView()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        scheduleBuild()
    }

    func show(_ section: MainSection) {
        guard section != shown else { return }
        if let shown, let old = panes[shown] {
            // Keyboard focus doesn't stay in a pane that's going away.
            if let window = view.window, let focused = window.firstResponder as? NSView, focused.isDescendant(of: old.view) {
                window.makeFirstResponder(nil)
            }
            if old.rootView.isActive {
                old.rootView = PaneRoot(app: app, section: shown, isActive: false)
            }
            old.view.isHidden = true
        }
        let pane = panes[section] ?? build(section, isActive: true)
        if !pane.rootView.isActive {
            pane.rootView = PaneRoot(app: app, section: section, isActive: true)
        }
        // Lays the pane out again only if the window changed size while it was hidden.
        if pane.view.frame != view.bounds {
            pane.view.frame = view.bounds
            laidOutSizes[section] = view.bounds.size
        }
        pane.view.isHidden = false
        shown = section
    }

    private func build(_ section: MainSection, isActive: Bool) -> NSHostingController<PaneRoot> {
        let host = NSHostingController(rootView: PaneRoot(app: app, section: section, isActive: isActive))
        // The container sets the frame; the pane doesn't size the window.
        host.sizingOptions = []
        addChild(host)
        host.view.frame = view.bounds
        host.view.isHidden = true
        view.addSubview(host.view)
        panes[section] = host
        return host
    }

    /// Builds the next unopened section a second from now, if nothing is going on then.
    private func scheduleBuild() {
        guard !buildScheduled, MainSection.sidebar.contains(where: { panes[$0] == nil }) else { return }
        buildScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            buildScheduled = false
            guard view.window?.isVisible == true,
                  let next = MainSection.sidebar.first(where: { panes[$0] == nil }) else { return }
            // Building takes the main thread for a moment, so wait while someone is clicking,
            // typing or dragging.
            let busy = NSEvent.pressedMouseButtons != 0
                || NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: false) != nil
                || NSApp.currentEvent.map { ProcessInfo.processInfo.systemUptime - $0.timestamp < 1 } == true
            if !busy {
                let start = Measure.now()
                let host = build(next, isActive: false)
                if !view.bounds.isEmpty, laidOutSizes[next] != view.bounds.size {
                    host.view.layoutSubtreeIfNeeded()
                    laidOutSizes[next] = view.bounds.size
                }
                Measure.record("build \(next.rawValue) pane ahead", since: start)
            }
            scheduleBuild()
        }
    }
}

/// Lays out only the shown pane.
private final class PaneContainerView: NSView {
    override func layout() {
        super.layout()
        for pane in subviews where !pane.isHidden && pane.frame != bounds { pane.frame = bounds }
    }
}

/// One section's pane, told whether it's the current one.
struct PaneRoot: View {
    let app: AppModel
    let section: MainSection
    let isActive: Bool

    var body: some View {
        pane
            .environment(\.isActivePane, isActive)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var pane: some View {
        switch section {
        case .menu, .shortcuts, .general: MenuEditorView(model: app.menuEditor, showsPreview: app.showsMenuPreview)
        case .scripts: ScriptsPane(app: app)
        case .templates: TemplatesPane(app: app)
        case .undo: UndoPane(jobs: app.jobs)
        case .setup: SetupView(app: app)
        case .guide: CommandGuideView(app: app)
        }
    }
}

/// The main window's toolbar. It's declared once, at the window, because each pane has its
/// own SwiftUI host, whose toolbar wouldn't reach the window. The title is one item for every
/// section; only the actions change. (Keeping every section's actions and hiding the others
/// was slower: the toolbar then lays out all of them on each switch.)
struct MainToolbar: ToolbarContent {
    let app: AppModel
    private var section: MainSection {
        switch app.section ?? .menu {
        case .shortcuts, .general: .menu
        case let section: section
        }
    }

    var body: some ToolbarContent {
        PaneTitle(section.title)
        if section == .menu {
            FinderMenuToolbar(app: app)
        } else if section == .scripts {
            ScriptsToolbar(app: app)
        } else if section == .templates {
            TemplatesToolbar(app: app)
        } else if section == .undo {
            UndoToolbar(jobs: app.jobs)
        } else if section == .setup {
            SetupToolbar(app: app)
        }
    }
}
