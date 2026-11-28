import RightClickEntriesCore
import Observation
import SwiftUI

@MainActor @Observable
final class SyncModel {
    @MainActor @Observable
    final class Row: Identifiable {
        let id: SyncAction.ID
        let kind: DiffKind?
        private let planned: SyncAction
        fileprivate(set) var enabled: Bool

        init(_ planned: SyncAction, kind: DiffKind?, enabled: Bool) {
            id = planned.id
            self.kind = kind
            self.planned = planned
            self.enabled = enabled
        }

        var path: String { planned.path }
        var operation: SyncOperation { planned.operation }
        var action: SyncAction {
            var action = planned
            action.enabled = enabled
            return action
        }
    }

    private(set) var left: URL
    private(set) var right: URL
    var direction = SyncDirection.leftToRight { didSet { replan() } }
    /// The comparison options are kept between windows and launches, so closing never loses them.
    /// Changing them makes the list out of date: Sync waits for Compare Again.
    var excludes = UserDefaults.standard.string(forKey: "syncExcludes") ?? ".DS_Store, .localized" {
        didSet {
            UserDefaults.standard.set(excludes, forKey: "syncExcludes")
            if excludes != oldValue { optionsChanged = true }
        }
    }
    var compareContents = UserDefaults.standard.bool(forKey: "syncCompareContents") {
        didSet {
            UserDefaults.standard.set(compareContents, forKey: "syncCompareContents")
            if compareContents != oldValue { optionsChanged = true }
        }
    }
    /// The options changed since the list was made, so it may not be what Sync would do.
    private(set) var optionsChanged = false
    private(set) var diff: [DiffItem] = []
    private(set) var rows: [Row] = []
    private(set) var enabledCount = 0
    private(set) var sameCount = 0
    private var differentCount = 0
    var filter: DiffKind?
    @ObservationIgnored private var kindByPath: [String: DiffKind] = [:]
    private var rowsByID: [Row.ID: Row] = [:]
    private var rowsByKind: [DiffKind: [Row]] = [:]
    private(set) var scanning = false
    private(set) var problem: Problem?
    /// How many changes the last Sync made, until anything else changes the plan.
    var synced: Int?
    /// A sync is running: the window is locked until it ends.
    var syncing = false
    /// Why the last Sync failed, shown in the footer until the next try.
    var failure: String?

    init(left: URL, right: URL) {
        self.left = left
        self.right = right
    }

    var options: CompareOptions {
        CompareOptions(excludes: excludes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                       compareContents: compareContents)
    }

    var undecidedCount: Int { direction == .twoWay ? differentCount : 0 }
    var shown: [Row] { filter.map { rowsByKind[$0, default: []] } ?? rows }
    func count(_ kind: DiffKind) -> Int { rowsByKind[kind]?.count ?? 0 }

    var hasComparison: Bool { !scanning && problem == nil }

    var canSync: Bool {
        hasComparison && !syncing && !optionsChanged && enabledCount > 0
    }

    func beginSync() -> (actions: [SyncAction], left: URL, right: URL)? {
        guard canSync else { return nil }
        syncing = true
        failure = nil
        return (rows.map(\.action), left, right)
    }

    /// The item at `path` on whichever side has it, left first. Read from the comparison
    /// rather than the disk: rows ask for it while being drawn.
    func existingURL(_ path: String) -> URL {
        switch kindByPath[path] {
        case .rightOnly: return right.appending(path: path)
        case .some: return left.appending(path: path)
        case nil:
            let onLeft = left.appending(path: path)
            return FileManager.default.fileExists(atPath: onLeft.path(percentEncoded: false)) ? onLeft : right.appending(path: path)
        }
    }

    /// Set by Stop (or closing the window) to end a comparison of big folders early.
    @ObservationIgnored private var cancel = CancelFlag()

    func stopScanning() { cancel.cancel() }

    /// Counts comparisons, so only the latest one's result is used (an earlier one stopped by
    /// Swap Sides or Compare Again can still finish after it).
    @ObservationIgnored private var generation = 0

    func scan() async {
        await startScan()?.value
    }

    @discardableResult
    private func startScan() -> Task<Void, Never>? {
        guard !syncing else { return nil }
        // A comparison already running is stopped; this one replaces it.
        cancel.cancel()
        generation += 1
        let mine = generation
        synced = nil
        scanning = true
        problem = nil
        optionsChanged = false
        cancel = CancelFlag()
        let (left, right, options, cancel) = (left, right, options, cancel)
        return Task {
            let result = await Task.detached {
                Result { try FolderCompare.diff(left: left, right: right, options: options, isCancelled: { cancel.isCancelled }) }
            }.value
            guard mine == generation else { return }
            if cancel.isCancelled {
                problem = Problem(CancellationError())
            } else {
                switch result {
                case let .success(diff):
                    replaceComparison(diff)
                    replan()
                case let .failure(error):
                    problem = Problem(error)
                }
            }
            scanning = false
        }
    }

    func swap() {
        guard !syncing else { return }
        (left, right) = (right, left)
        startScan()
    }

    private func replaceComparison(_ diff: [DiffItem]) {
        var kinds: [String: DiffKind] = [:]
        var same = 0
        var different = 0
        for item in diff {
            if kinds[item.path] == nil { kinds[item.path] = item.kind }
            if item.kind == .same { same += 1 }
            if item.kind == .different { different += 1 }
        }
        self.diff = diff
        kindByPath = kinds
        sameCount = same
        differentCount = different
    }

    /// Plans the actions for the current comparison and direction. Rows the person left out
    /// stay left out (by path), through Compare Again, Swap Sides, a direction change or a
    /// failed sync.
    private func replan() {
        synced = nil
        let excluded = Set(rows.lazy.filter { !$0.enabled }.map(\.path))
        var byID: [Row.ID: Row] = [:]
        var byKind: [DiffKind: [Row]] = [:]
        var included = 0
        rows = FolderCompare.plan(diff, direction: direction).map { action in
            let row = Row(action, kind: kindByPath[action.path], enabled: !excluded.contains(action.path))
            if row.enabled { included += 1 }
            if byID[row.id] == nil { byID[row.id] = row }
            if let kind = row.kind { byKind[kind, default: []].append(row) }
            return row
        }
        rowsByID = byID
        rowsByKind = byKind
        enabledCount = included
        if let filter, count(filter) == 0 {
            self.filter = nil
        }
    }

    func row(withID id: Row.ID) -> Row? { rowsByID[id] }

    func setEnabled(_ enabled: Bool, for id: Row.ID) {
        guard let row = row(withID: id), row.enabled != enabled else { return }
        row.enabled = enabled
        enabledCount += enabled ? 1 : -1
    }
}

struct SyncView: View {
    /// Puts the item on the pasteboard, to paste in Finder.
    static func copyFile(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    @State var model: SyncModel
    let onApply: (SyncModel) -> Void
    @State private var selectedRow: SyncAction.ID?

    /// The selected row's item, on whichever side has it.
    private var selectedURL: URL? {
        guard let action = selectedAction,
              model.filter == nil || action.kind == model.filter else { return nil }
        return model.existingURL(action.path)
    }
    @State private var showingOptions = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                folderCard(model.left)
                directionControl
                folderCard(model.right)
            }
            .padding(16)

            // Kept after a sync too, so the table doesn't jump up when nothing is left to do.
            if !model.scanning, model.problem == nil {
                HStack(spacing: 6) {
                    Picker("Show", selection: $model.filter) {
                        Text("All (\(model.rows.count))").tag(DiffKind?.none)
                        ForEach(kinds, id: \.self) { kind in
                            Text("\(kind.segmentTitle) (\(model.count(kind)))").tag(DiffKind?.some(kind))
                        }
                    }
                    .pickerStyle(.segmented).tint(.accentFill)
                    .fixedSize()
                    // With nothing to sync there's nothing to filter: the row stays where it was,
                    // dimmed, rather than leaving an empty band.
                    .disabled(model.rows.isEmpty)
                    if model.optionsChanged {
                        Text("Options changed: Compare Again to update the list.")
                            .font(.callout).foregroundStyle(Color.warningText)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            if model.scanning {
                VStack(spacing: 12) {
                    ProgressView("Comparing…")
                    Button("Stop") { model.stopScanning() }
                }
                .frame(maxHeight: .infinity)
            } else if let problem = model.problem {
                ProblemView(title: problem.recovery == .stopped ? "Comparison Stopped" : "Couldn’t Compare the Folders",
                            problem: problem, retryTitle: "Compare Again") {
                    Task { await model.scan() }
                }
            } else {
                Table(model.shown, selection: $selectedRow) {
                    TableColumn("Included") { action in
                        Toggle("Include \(action.path)", isOn: enabled(action)).labelsHidden().toggleStyle(.checkbox)
                            .frame(maxWidth: .infinity)
                    }
                    .width(56)
                    TableColumn("Item") { action in
                        Text(action.path).font(.content()).lineLimit(1).truncationMode(.middle)
                            // Drag the item out to Finder or another app (the copy that exists).
                            .draggable(model.existingURL(action.path))
                    }
                    TableColumn("Difference") { action in
                        Text(action.kind?.title ?? "").foregroundStyle(Color.secondaryText)
                    }
                    TableColumn("Action") { action in
                        Text(action.operation.title)
                            .foregroundStyle(action.operation == .removeFromLeft || action.operation == .removeFromRight ? Color.dangerText : Color.primary)
                    }
                }
                .accessibilityLabel("Differences")
                .contextMenu(forSelectionType: SyncAction.ID.self) { ids in
                    if let id = ids.first, let action = model.row(withID: id) {
                        let url = model.existingURL(action.path)
                        Toggle("Include in Sync", isOn: enabled(action))
                        Divider()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        // The item itself, as dragging it out does; paste it in Finder.
                        Button("Copy") { Self.copyFile(url) }
                        Button("Copy Path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
                        }
                    }
                }
                .alternatingRowBackgrounds(.disabled)
                // Edit ▸ Copy copies the selected item, as dragging it out does.
                .onCopyCommand { selectedURL.map { [.file($0)] } ?? [] }
                .overlay {
                    if model.rows.isEmpty, let synced = model.synced {
                        EmptyState("Sync Complete", systemImage: "checkmark.circle",
                                   description: Text(synced == 1 ? "1 item was changed. Undo it from the Edit menu."
                                                                 : "\(synced) items were changed. Undo them from the Edit menu."))
                    } else if model.rows.isEmpty && !model.diff.isEmpty {
                        EmptyState("Nothing to Do", systemImage: "checkmark.circle",
                                               description: Text("Nothing needs to change in this direction."))
                    } else if model.diff.isEmpty {
                        EmptyState("The Folders Match", systemImage: "checkmark.circle")
                    }
                }
            }

            WindowFooter(command: .compareFolders) {
                if let failure = model.failure {
                    FailureNote(failure)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        let actions = model.enabledCount
                        let same = "\(model.sameCount) item\(model.sameCount == 1 ? "" : "s") already the same"
                        Text(actions == 0 ? "Nothing left to change; \(same)."
                                          : "\(actions) change\(actions == 1 ? "" : "s") to make, \(same). Replaced items go to the Trash.")
                        if model.undecidedCount > 0 {
                            Text("\(model.undecidedCount) changed on both sides with the same date are left alone.")
                                .foregroundStyle(Color.warningText)
                        }
                    }
                }
            } buttons: {
                // Sync is in the toolbar: this window stays open to compare again, so its
                // bottom edge may be off-screen. The footer only describes the plan.
                EmptyView()
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        // An Undo or Redo may have changed either folder (the sync itself, or anything else):
        // compare again so the list isn't stale.
        .onReceive(NotificationCenter.default.publisher(for: JobCenter.filesRestored)) { _ in
            guard !model.syncing else { return }
            Task { await model.scan() }
        }
        // Nothing changes while the sync runs (it shows in the progress window, with Stop).
        .disabled(model.syncing)
        .onDisappear { model.stopScanning() }
        .windowMenu("Compare", lockedWhile: model.syncing, [
            .menu("Sync Direction", SyncDirection.allCases.map { direction in
                .toggle(direction.title, isOn: model.direction == direction) { model.direction = direction }
            }),
            .button("Show in Finder", key: "r", modifiers: [.command, .shift], enabled: selectedURL != nil) {
                selectedURL.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            },
            .button("Copy Item", enabled: selectedURL != nil) { selectedURL.map(Self.copyFile) },
            .button("Copy Path", key: "c", modifiers: [.command, .option], enabled: selectedURL != nil) {
                guard let url = selectedURL else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
            },
            // The filter above the list, as a menu too.
            .menu("Show", enabled: !model.rows.isEmpty, [.toggle("All", isOn: model.filter == nil) { model.filter = nil }]
                  + kinds.map { kind in .toggle(kind.segmentTitle, isOn: model.filter == kind) { model.filter = kind } }),
            .divider("side"),
            .button("Comparison Options…") { showingOptions = true },
            .button("Swap Sides") { model.swap() },
            .toggle("Compare Contents", isOn: model.compareContents, enabled: !model.scanning) { model.compareContents.toggle() },
            .button("Compare Again", key: "r", enabled: !model.scanning) { Task { await model.scan() } },
            .button("Stop Comparing", key: ".", enabled: model.scanning) { model.stopScanning() },
            .button("Open Privacy Settings", enabled: model.problem?.recovery == .permission) { Problem.openPrivacySettings() },
            .divider("sync"),
            // The selected row's checkbox.
            .toggle("Include in Sync", isOn: selectedAction?.enabled ?? false, enabled: selectedAction != nil) {
                selectedAction.map { enabled($0).wrappedValue.toggle() }
            },
            .button("Sync", key: .return, enabled: model.canSync) { onApply(model) },
        ])
        .toolbar {
            // Two separate controls, each labelled the same way.
            ToolbarItem {
                Button { showingOptions = true } label: { Label("Comparison Options", systemImage: "line.3.horizontal.decrease.circle") }
                    .labelStyle(.iconOnly)
                    .help("Choose names to skip, and whether to compare file contents")
                    .popover(isPresented: $showingOptions, arrowEdge: .bottom) { options }
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button { Task { await model.scan() } } label: { Label("Compare Again", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly)
                    .disabled(model.scanning || model.syncing)
                    .help("Compare the folders again")
            }
            ToolbarSpacer(.fixed)
            ToolbarItem(placement: .primaryAction) {
                Button { onApply(model) } label: { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(!model.canSync)
                    .help("Make the changes listed")
                    .accessibilityIdentifier("sync-apply")
            }
        }
        .task { await model.scan() }
    }

    private var options: some View {
        Form {
            TextField("Skip names matching", text: $model.excludes)
                .disabled(model.scanning)
                .help("Comma-separated shell patterns, such as *.tmp, node_modules")
            Toggle(isOn: $model.compareContents) {
                Text("Compare contents")
                Text("Checksum files of the same size instead of trusting their dates. Slower.").foregroundStyle(Color.secondaryText)
            }
            .disabled(model.scanning)
            if model.optionsChanged {
                Text("The list was made with the previous options. Compare Again to use these; Sync waits until then.")
                    .font(.callout).foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Compare Again") { showingOptions = false; Task { await model.scan() } }
        }
        .padding(14)
        .frame(width: 340)
    }

    /// The arrow between the folders: which way the sync goes, and a menu to change it.
    private var directionControl: some View {
        Menu {
            Picker("Sync", selection: $model.direction) {
                ForEach(SyncDirection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Swap Sides") { model.swap() }
        } label: {
            Label(model.direction.title, systemImage: arrow)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .help("Choose which way to sync, or swap the folders")
        .accessibilityLabel("Sync direction")
        .accessibilityValue(model.direction.title)
        .accessibilityIdentifier("sync-direction")
    }

    private var arrow: String {
        switch model.direction {
        case .leftToRight: "arrow.right"
        case .rightToLeft: "arrow.left"
        case .mirrorLeftToRight: "arrow.right.to.line"
        case .mirrorRightToLeft: "arrow.left.to.line"
        case .twoWay: "arrow.left.arrow.right"
        }
    }

    private var kinds: [DiffKind] { DiffKind.allCases.filter { model.count($0) > 0 } }

    /// The selected row's action, as it is now.
    private var selectedAction: SyncModel.Row? {
        guard model.hasComparison else { return nil }
        return selectedRow.flatMap(model.row(withID:))
    }

    private func enabled(_ action: SyncModel.Row) -> Binding<Bool> {
        Binding(get: { model.row(withID: action.id)?.enabled ?? false },
                set: { model.setEnabled($0, for: action.id) })
    }

    private func folderCard(_ url: URL) -> some View {
        HStack(spacing: 10) {
            FileIcon(url: url, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).font(.headline)
                Text(PathFormat.posixPath(url.deletingLastPathComponent()))
                    .font(.caption).foregroundStyle(Color.secondaryText).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .cardBackground()
    }
}
