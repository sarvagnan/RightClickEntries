import Observation
import RightClickEntriesCore
import SwiftUI

/// Compare Folders lists what differs between two folders. It only reads: nothing is copied,
/// replaced or removed.
@MainActor @Observable
final class CompareModel {
    private(set) var left: URL
    private(set) var right: URL
    /// The comparison options are kept between windows and launches, so closing never loses them.
    /// Changing them makes the list out of date until Compare Again.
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
    /// The options changed since the list was made.
    private(set) var optionsChanged = false
    /// The items that differ; items that are the same are only counted.
    private(set) var rows: [DiffItem] = []
    private(set) var sameCount = 0
    var filter: DiffKind?
    private var rowsByID: [DiffItem.ID: DiffItem] = [:]
    private var rowsByKind: [DiffKind: [DiffItem]] = [:]
    private(set) var scanning = false
    private(set) var problem: Problem?

    init(left: URL, right: URL) {
        self.left = left
        self.right = right
    }

    var options: CompareOptions {
        CompareOptions(excludes: excludes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                       compareContents: compareContents)
    }

    var shown: [DiffItem] { filter.map { rowsByKind[$0, default: []] } ?? rows }
    func count(_ kind: DiffKind) -> Int { rowsByKind[kind]?.count ?? 0 }
    func row(withID id: DiffItem.ID) -> DiffItem? { rowsByID[id] }

    var hasComparison: Bool { !scanning && problem == nil }

    /// The item on whichever side has it, left first.
    func existingURL(_ item: DiffItem) -> URL {
        item.kind == .rightOnly ? right.appending(path: item.path) : left.appending(path: item.path)
    }

    /// Set by Stop (or closing the window) to end a comparison of big folders early.
    @ObservationIgnored private var cancel = CancelFlag()

    func stopScanning() { cancel.cancel() }

    /// Counts comparisons, so only the latest one's result is used (an earlier one stopped by
    /// Swap Sides or Compare Again can still finish after it).
    @ObservationIgnored private var generation = 0

    func scan() async {
        await startScan().value
    }

    @discardableResult
    private func startScan() -> Task<Void, Never> {
        // A comparison already running is stopped; this one replaces it.
        cancel.cancel()
        generation += 1
        let mine = generation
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
                case let .success(diff): show(diff)
                case let .failure(error): problem = Problem(error)
                }
            }
            scanning = false
        }
    }

    func swap() {
        (left, right) = (right, left)
        startScan()
    }

    private func show(_ diff: [DiffItem]) {
        rows = diff.filter { $0.kind != .same }
        sameCount = diff.count - rows.count
        rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        rowsByKind = Dictionary(grouping: rows, by: \.kind)
        if let filter, count(filter) == 0 {
            self.filter = nil
        }
    }
}

struct CompareFoldersView: View {
    /// Puts the item on the pasteboard, to paste in Finder.
    static func copyFile(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    static func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
    }

    @State var model: CompareModel
    @State private var selectedRow: DiffItem.ID?
    @State private var showingOptions = false

    /// The selected row's item, on whichever side has it.
    private var selectedURL: URL? {
        guard model.hasComparison, let item = selectedRow.flatMap(model.row(withID:)),
              model.filter == nil || item.kind == model.filter else { return nil }
        return model.existingURL(item)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                folderCard(model.left)
                Button { model.swap() } label: { Label("Swap Sides", systemImage: "arrow.left.arrow.right") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .help("Swap the folders")
                    .accessibilityIdentifier("compare-swap")
                folderCard(model.right)
            }
            .padding(16)

            if model.hasComparison {
                HStack(spacing: 6) {
                    Picker("Show", selection: $model.filter) {
                        Text("All (\(model.rows.count))").tag(DiffKind?.none)
                        ForEach(kinds, id: \.self) { kind in
                            Text("\(kind.segmentTitle) (\(model.count(kind)))").tag(DiffKind?.some(kind))
                        }
                    }
                    .pickerStyle(.segmented).tint(.accentFill)
                    .fixedSize()
                    // With nothing different there's nothing to filter: the row stays where it
                    // was, dimmed, rather than leaving an empty band.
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
                    TableColumn("Item") { item in
                        Text(item.path).font(.content()).lineLimit(1).truncationMode(.middle)
                            // Drag the item out to Finder or another app (the copy that exists).
                            .draggable(model.existingURL(item))
                    }
                    TableColumn("Difference") { item in
                        Text(item.kind.title).foregroundStyle(Color.secondaryText)
                    }
                }
                .accessibilityLabel("Differences")
                .contextMenu(forSelectionType: DiffItem.ID.self) { ids in
                    if let id = ids.first, let item = model.row(withID: id) {
                        let url = model.existingURL(item)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        // The item itself, as dragging it out does; paste it in Finder.
                        Button("Copy") { Self.copyFile(url) }
                        Button("Copy Path") { Self.copyPath(url) }
                    }
                }
                .alternatingRowBackgrounds(.disabled)
                // Edit ▸ Copy copies the selected item, as dragging it out does.
                .onCopyCommand { selectedURL.map { [.file($0)] } ?? [] }
                .overlay {
                    if model.rows.isEmpty {
                        EmptyState("The Folders Match", systemImage: "checkmark.circle")
                    }
                }
            }

            WindowFooter(command: .compareFolders) {
                let differences = model.rows.count
                Text("\(differences) difference\(differences == 1 ? "" : "s"), "
                    + "\(model.sameCount) item\(model.sameCount == 1 ? "" : "s") the same.")
            } buttons: {
                EmptyView()
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        // An Undo or Redo may have changed either folder: compare again so the list isn't stale.
        .onReceive(NotificationCenter.default.publisher(for: JobCenter.filesRestored)) { _ in
            Task { await model.scan() }
        }
        .onDisappear { model.stopScanning() }
        .windowMenu("Compare", [
            .button("Show in Finder", key: "r", modifiers: [.command, .shift], enabled: selectedURL != nil) {
                selectedURL.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            },
            .button("Copy Item", enabled: selectedURL != nil) { selectedURL.map(Self.copyFile) },
            .button("Copy Path", key: "c", modifiers: [.command, .option], enabled: selectedURL != nil) {
                selectedURL.map(Self.copyPath)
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
                    .disabled(model.scanning)
                    .help("Compare the folders again")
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
                Text("The list was made with the previous options. Compare Again to use these.")
                    .font(.callout).foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Compare Again") { showingOptions = false; Task { await model.scan() } }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var kinds: [DiffKind] { DiffKind.allCases.filter { model.count($0) > 0 } }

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
