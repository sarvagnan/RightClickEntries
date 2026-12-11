import AppKit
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
    var filter: DiffKind? {
        didSet { syncHasSelection() }
    }
    /// Bumped each time a comparison completes so the outline reloads its rows.
    private(set) var revision = 0
    /// Selection lives outside SwiftUI observation so arrowing across rows triggers zero body passes.
    @ObservationIgnored private(set) var selectedRowID: DiffItem.ID?
    /// Whether a visible row is selected; only this boolean invalidates the window menu.
    private(set) var hasSelection = false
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

    /// The selected row's item, on whichever side has it.
    var selectedURL: URL? {
        guard hasComparison, let item = selectedRowID.flatMap(row(withID:)),
              filter == nil || item.kind == filter else { return nil }
        return existingURL(item)
    }

    func setSelection(_ id: DiffItem.ID?) {
        selectedRowID = id
        syncHasSelection()
    }

    private func syncHasSelection() {
        let value = selectedURL != nil
        if hasSelection != value { hasSelection = value }
    }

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
        syncHasSelection()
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
            syncHasSelection()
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
        revision += 1
    }
}

struct CompareFoldersView: View {
    /// Puts the item on the pasteboard, to paste in Finder.
    static func copyFile(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    /// Edit ▸ Copy copies both the file (for Finder) and its path (for Terminal and editors).
    static func copyItem(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path(percentEncoded: false), forType: .string)
        pasteboard.writeObjects([item])
    }

    static func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
    }

    @State var model: CompareModel
    @State private var showingOptions = false

    var body: some View {
        let textScale = AppModel.current?.textScale ?? 1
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
                CompareOutlineView(model: model, filter: model.filter, revision: model.revision, textScale: textScale)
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
            .button("Show in Finder", key: "r", modifiers: [.command, .shift], enabled: model.hasSelection) {
                model.selectedURL.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            },
            .button("Copy Item", enabled: model.hasSelection) { model.selectedURL.map(Self.copyFile) },
            .button("Copy Path", key: "c", modifiers: [.command, .option], enabled: model.hasSelection) {
                model.selectedURL.map(Self.copyPath)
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

// MARK: Native outline view

/// Reference wrapper for `NSOutlineView` items so `child(_:ofItem:)` returns stable pointers in O(1).
private final class DiffRowItem: NSObject {
    let item: DiffItem
    init(_ item: DiffItem) { self.item = item }
}

private final class CompareTableOutlineView: NSOutlineView {
    var onCopy: (() -> Void)?
    var onActivate: (() -> Void)?

    /// Flat list: reserve no disclosure gutter while keeping `outlineTableColumn` valid.
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
        return super.validateUserInterfaceItem(item)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func keyDown(with event: NSEvent) {
        let unmodified = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if unmodified, event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0 {
            onActivate?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class CompareTextCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let isSecondary: Bool

    init(identifier: NSUserInterfaceItemIdentifier, isSecondary: Bool, lineBreakMode: NSLineBreakMode) {
        self.isSecondary = isSecondary
        super.init(frame: .zero)
        self.identifier = identifier
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = lineBreakMode
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTextColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, font: NSFont) {
        if label.stringValue != text { label.stringValue = text }
        if label.font != font { label.font = font }
        applyTextColor()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyTextColor() }
    }

    private func applyTextColor() {
        if backgroundStyle == .emphasized {
            label.textColor = isSecondary ? NSColor.white.withAlphaComponent(0.92) : .white
        } else {
            label.textColor = isSecondary ? .readableSecondary : .labelColor
        }
    }
}

private struct CompareOutlineView: NSViewRepresentable {
    let model: CompareModel
    let filter: DiffKind?
    let revision: Int
    let textScale: CGFloat

    private static let itemColumnID = NSUserInterfaceItemIdentifier("item")
    private static let differenceColumnID = NSUserInterfaceItemIdentifier("difference")

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = CompareTableOutlineView()
        let itemColumn = NSTableColumn(identifier: Self.itemColumnID)
        itemColumn.title = "Item"
        itemColumn.width = 520
        itemColumn.minWidth = 200
        itemColumn.resizingMask = [.autoresizingMask, .userResizingMask]

        let differenceColumn = NSTableColumn(identifier: Self.differenceColumnID)
        differenceColumn.title = "Difference"
        differenceColumn.width = 200
        differenceColumn.minWidth = 120
        differenceColumn.resizingMask = [.userResizingMask]

        outline.addTableColumn(itemColumn)
        outline.addTableColumn(differenceColumn)
        outline.outlineTableColumn = itemColumn
        outline.indentationPerLevel = 0
        outline.indentationMarkerFollowsCell = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = false
        outline.allowsEmptySelection = true
        outline.allowsColumnReordering = false
        outline.usesAutomaticRowHeights = false
        outline.style = .inset
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel("Differences")
        outline.setAccessibilityIdentifier("Differences")

        let coordinator = context.coordinator
        coordinator.outlineView = outline
        outline.dataSource = coordinator
        outline.delegate = coordinator
        outline.target = coordinator
        outline.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outline.onCopy = { [weak coordinator] in coordinator?.copySelected() }
        outline.onActivate = { [weak coordinator] in coordinator?.revealSelected() }

        let contextMenu = NSMenu()
        contextMenu.delegate = coordinator
        outline.menu = contextMenu

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        coordinator.reloadIfNeeded(outlineView: outline, filter: filter, revision: revision, textScale: textScale)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let outline = context.coordinator.outlineView else { return }
        context.coordinator.model = model
        context.coordinator.reloadIfNeeded(outlineView: outline, filter: filter, revision: revision, textScale: textScale)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var model: CompareModel
        weak var outlineView: NSOutlineView?
        private var rowObjects: [DiffRowItem] = []
        private var lastFilter: DiffKind?
        private var lastRevision = -1
        private var lastTextScale: CGFloat = 0
        private var itemFont = NSFont.content()
        private let differenceFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        private var isSyncingSelection = false
        private var menuTargetURL: URL?

        init(model: CompareModel) { self.model = model }

        private static func rowHeight(for font: NSFont) -> CGFloat {
            max(24, ceil(font.ascender - font.descender + font.leading) + 8)
        }

        func reloadIfNeeded(outlineView: NSOutlineView, filter: DiffKind?, revision: Int, textScale: CGFloat) {
            let dataChanged = revision != lastRevision || filter != lastFilter
            let scaleChanged = textScale != lastTextScale
            guard dataChanged || scaleChanged else { return }

            if scaleChanged {
                itemFont = NSFont.content(scale: textScale)
                outlineView.rowHeight = Self.rowHeight(for: itemFont)
                lastTextScale = textScale
            }
            if dataChanged {
                rowObjects = model.shown.map(DiffRowItem.init)
                lastRevision = revision
                lastFilter = filter
            }

            let selectedID = model.selectedRowID
            isSyncingSelection = true
            outlineView.reloadData()
            if let selectedID, let index = rowObjects.firstIndex(where: { $0.item.id == selectedID }) {
                outlineView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else {
                outlineView.deselectAll(nil)
                if selectedID != nil { model.setSelection(nil) }
            }
            isSyncingSelection = false
        }

        // MARK: NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            item == nil ? rowObjects.count : 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            rowObjects[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            guard let rowItem = item as? DiffRowItem else { return nil }
            return model.existingURL(rowItem.item) as NSURL
        }

        // MARK: NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let rowItem = item as? DiffRowItem, let columnID = tableColumn?.identifier else { return nil }
            let isDifference = columnID == CompareOutlineView.differenceColumnID
            let cell: CompareTextCellView
            if let reused = outlineView.makeView(withIdentifier: columnID, owner: self) as? CompareTextCellView {
                cell = reused
            } else {
                cell = CompareTextCellView(identifier: columnID, isSecondary: isDifference,
                                           lineBreakMode: isDifference ? .byTruncatingTail : .byTruncatingMiddle)
            }
            if isDifference {
                cell.configure(text: rowItem.item.kind.title, font: differenceFont)
            } else {
                cell.configure(text: rowItem.item.path, font: itemFont)
            }
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let row = outlineView.selectedRow
            let id = (row >= 0 && row < rowObjects.count) ? rowObjects[row].item.id : nil
            model.setSelection(id)
        }

        // MARK: Actions & Context Menu

        func copySelected() {
            if let url = model.selectedURL { CompareFoldersView.copyItem(url) }
        }

        func revealSelected() {
            if let url = model.selectedURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, row < rowObjects.count else { return }
            NSWorkspace.shared.activateFileViewerSelecting([model.existingURL(rowObjects[row].item)])
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            menuTargetURL = nil
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, row < rowObjects.count else { return }
            menuTargetURL = model.existingURL(rowObjects[row].item)

            let show = NSMenuItem(title: "Show in Finder", action: #selector(contextShowInFinder(_:)), keyEquivalent: "")
            show.target = self
            let copy = NSMenuItem(title: "Copy", action: #selector(contextCopyFile(_:)), keyEquivalent: "")
            copy.target = self
            let copyPath = NSMenuItem(title: "Copy Path", action: #selector(contextCopyPath(_:)), keyEquivalent: "")
            copyPath.target = self
            menu.addItem(show)
            menu.addItem(copy)
            menu.addItem(copyPath)
        }

        @objc private func contextShowInFinder(_ sender: Any?) {
            if let url = menuTargetURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }

        @objc private func contextCopyFile(_ sender: Any?) {
            if let url = menuTargetURL { CompareFoldersView.copyFile(url) }
        }

        @objc private func contextCopyPath(_ sender: Any?) {
            if let url = menuTargetURL { CompareFoldersView.copyPath(url) }
        }
    }
}
