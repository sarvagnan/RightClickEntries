import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

/// The only selection facts `SizeBrowserView`'s toolbar and window menu observe, so moving
/// through rows or extending a multi-selection avoids invalidating SwiftUI on every arrow key.
struct SizeSelectionSummary: Equatable {
    var hasSelection = false
    var isMultiple = false
    var canOpenFolder = false
}

@MainActor
private enum SizeFormatters {
    static let byteCount: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static let percent: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .percent
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    static let minimumPercent: String = "<\(percent.string(from: 0.001) ?? "0.1%")"
}

@MainActor @Observable
final class SizeBrowserModel {
    let root: URL
    private(set) var tree: SizeNode?
    /// The folders opened so far, root first.
    var path: [SizeNode] = [] {
        didSet {
            if oldValue.last !== path.last {
                childrenByID = nil
                updateSelection(indexes: IndexSet())
            }
        }
    }
    /// Selected row indices in `current?.children`, kept outside SwiftUI observation.
    @ObservationIgnored private(set) var selectedRowIndexes = IndexSet()
    /// Observed summary for toolbar buttons and window menu items.
    private(set) var selectionSummary = SizeSelectionSummary()
    @ObservationIgnored private var childrenByID: [SizeNode.ID: [(position: Int, node: SizeNode)]]?
    private(set) var scanning = false
    private(set) var scanned = SizeScanner.Progress(items: 0, bytes: 0)
    private(set) var problem: Problem?
    /// Why the last Move to Trash failed, shown in the footer until the next try.
    var failure: String?
    /// A Move to Trash is running: trashing and scanning wait until it's done.
    var trashing = false
    /// Bumped after a removal so the list redraws (nodes are reference types).
    private(set) var revision = 0
    /// Replaced by each scan, so Scan Again works after Stop.
    @ObservationIgnored private var cancel = CancelFlag()
    @ObservationIgnored private var dismissed = false

    init(root: URL) { self.root = root }

    var current: SizeNode? { path.last ?? tree }

    var selection: Set<SizeNode.ID> {
        get {
            guard let children = current?.children else { return [] }
            var result: Set<SizeNode.ID> = []
            result.reserveCapacity(selectedRowIndexes.count)
            for index in selectedRowIndexes where index < children.count {
                result.insert(children[index].id)
            }
            return result
        }
        set {
            let index = currentChildrenIndex()
            var rows = IndexSet()
            for id in newValue {
                for match in index[id, default: []] {
                    rows.insert(match.position)
                }
            }
            updateSelection(indexes: rows)
        }
    }

    var selectedNodes: [SizeNode] {
        guard let children = current?.children, !selectedRowIndexes.isEmpty else { return [] }
        var nodes: [SizeNode] = []
        nodes.reserveCapacity(selectedRowIndexes.count)
        for index in selectedRowIndexes where index < children.count {
            nodes.append(children[index])
        }
        return nodes
    }

    func updateSelection(indexes: IndexSet) {
        let children = current?.children ?? []
        let valid = indexes.filteredIndexSet { $0 >= 0 && $0 < children.count }
        selectedRowIndexes = valid
        let first = valid.first
        let summary = SizeSelectionSummary(
            hasSelection: !valid.isEmpty,
            isMultiple: valid.count > 1,
            canOpenFolder: valid.count == 1 && first.map { children[$0].isDirectory } == true
        )
        if selectionSummary != summary {
            selectionSummary = summary
        }
    }

    func child(withID id: SizeNode.ID) -> SizeNode? { currentChildrenIndex()[id]?.first?.node }

    func nodes(for ids: Set<SizeNode.ID>) -> [SizeNode] {
        let index = currentChildrenIndex()
        return ids.flatMap { index[$0, default: []] }.sorted { $0.position < $1.position }.map(\.node)
    }

    private func currentChildrenIndex() -> [SizeNode.ID: [(position: Int, node: SizeNode)]] {
        if let childrenByID { return childrenByID }
        // Swift strings can compare equal for distinct on-disk spellings. Keep every match
        // in table order, as the selection did when it filtered the children directly.
        var index: [SizeNode.ID: [(position: Int, node: SizeNode)]] = [:]
        for (position, node) in (current?.children ?? []).enumerated() {
            index[node.id, default: []].append((position, node))
        }
        childrenByID = index
        return index
    }

    func scan() async {
        guard !dismissed, !scanning, !trashing else { return }
        scanning = true
        scanned = SizeScanner.Progress(items: 0, bytes: 0)
        problem = nil
        failure = nil
        updateSelection(indexes: IndexSet())
        defer { scanning = false }
        let root = root
        cancel = CancelFlag()
        let cancel = cancel
        let progress: @Sendable (SizeScanner.Progress) -> Void = { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, self.scanning, self.cancel === cancel, !cancel.isCancelled else { return }
                self.scanned = value
            }
        }
        do {
            let tree = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try SizeScanner.scan(root, progress: progress, isCancelled: { cancel.isCancelled })
                }.value
            } onCancel: {
                cancel.cancel()
            }
            if cancel.isCancelled { throw CancellationError() }
            self.tree = tree
            path = [tree]
        } catch {
            if !dismissed { problem = Problem(error) }
        }
    }

    func stopScanning() { cancel.cancel() }

    func dismiss() {
        dismissed = true
        stopScanning()
    }

    func open(_ node: SizeNode) {
        guard node.isDirectory, !node.children.isEmpty else { return }
        path.append(node)
    }

    func removed(_ nodes: [SizeNode]) {
        guard !nodes.isEmpty else { return }
        let removedIDs = Set(nodes.map(\.id))
        let survivingSelectedIDs = Set(selectedNodes.map(\.id)).subtracting(removedIDs)
        for node in nodes {
            node.parent?.remove(node)
        }
        childrenByID = nil
        var nextIndexes = IndexSet()
        if !survivingSelectedIDs.isEmpty, let children = current?.children {
            for (index, child) in children.enumerated() where survivingSelectedIDs.contains(child.id) {
                nextIndexes.insert(index)
            }
        }
        updateSelection(indexes: nextIndexes)
        revision += 1
    }
}

struct SizeBrowserView: View {
    @State var model: SizeBrowserModel
    let onTrash: ([SizeNode]) -> Void

    var body: some View {
        let summary = model.selectionSummary
        let textScale = AppModel.current?.textScale ?? 1
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(model.path.enumerated()), id: \.element.id) { index, node in
                            if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true) }
                            Button(node.name) { model.path = Array(model.path.prefix(index + 1)) }
                                .buttonStyle(.borderless)
                                .fontWeight(index == model.path.count - 1 ? .semibold : .regular)
                                .foregroundStyle(index == model.path.count - 1 ? Color.primary : Color.secondaryText)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Path")
                Spacer()
                if let current = model.current {
                    let _ = model.revision
                    Text("\(SizeFormatters.byteCount.string(fromByteCount: current.size)) · \(current.itemCount.formatted()) items")
                        .foregroundStyle(Color.secondaryText)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()

            if model.scanning {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Scanned \(model.scanned.items.formatted()) items, \(SizeFormatters.byteCount.string(fromByteCount: model.scanned.bytes))")
                        .foregroundStyle(Color.secondaryText)
                    Button("Stop") { model.stopScanning() }
                        .keyboardShortcut(".", modifiers: .command)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let problem = model.problem {
                ProblemView(title: problem.recovery == .stopped ? "Scan Stopped" : "Couldn’t Measure \(model.root.lastPathComponent)",
                            problem: problem, retryTitle: "Scan Again") { Task { await model.scan() } }
            } else if let current = model.current {
                SizeOutlineView(model: model, current: current, revision: model.revision, textScale: textScale,
                                onTrash: onTrash, showInFinder: showInFinder, copyPaths: copyPaths)
            }
            WindowFooter(command: .showSizes) {
                if let failure = model.failure {
                    FailureNote(failure)
                } else {
                    Text("Double-click a folder to look inside. Right-click for more.")
                }
            } buttons: {
                // Status only: the window stays open, so its actions are in the toolbar.
                EmptyView()
            }
        }
        .frame(minWidth: 600, minHeight: 440)
        .windowMenu("Sizes", [
            .button("Enclosing Folder", key: .upArrow, enabled: model.path.count > 1) { model.path.removeLast() },
            // The path bar's jumps: any enclosing folder, nearest first.
            .menu("Go To", enabled: model.path.count > 1, model.path.dropLast().indices.reversed().map { index in
                WindowMenu.Item(id: "goto-\(index)", title: model.path[index].name,
                                action: { model.path = Array(model.path.prefix(index + 1)) })
            }),
            .button("Open Folder", key: .downArrow, enabled: summary.canOpenFolder) {
                selected.map(model.open)
            },
            .divider("open"),
            .button("Show in Finder", key: "r", modifiers: [.command, .shift], enabled: summary.hasSelection) {
                showInFinder(model.selectedNodes)
            },
            .button(summary.isMultiple ? "Copy Paths" : "Copy Path", key: "c", modifiers: [.command, .option],
                    enabled: summary.hasSelection) { copyPaths(model.selectedNodes) },
            .button("Move to Trash", key: .delete, enabled: summary.hasSelection && !model.scanning && !model.trashing) {
                onTrash(model.selectedNodes)
            },
            .divider("scan"),
            .button("Scan Again", key: "r", enabled: !model.scanning && !model.trashing) { Task { await model.scan() } },
            .button("Stop Scanning", key: ".", enabled: model.scanning) { model.stopScanning() },
            .button("Open Privacy Settings", enabled: model.problem?.recovery == .permission) { Problem.openPrivacySettings() },
        ])
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { if model.path.count > 1 { model.path.removeLast() } } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(model.path.count <= 1)
                    .help("Go back to the enclosing folder")
            }
            ToolbarItem {
                Button { Task { await model.scan() } } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                    .disabled(model.scanning || model.trashing)
                    .help("Measure the folder again")
                    .accessibilityLabel("Scan again")
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup(placement: .primaryAction) {
                Button { showInFinder(model.selectedNodes) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .disabled(!summary.hasSelection)
                .help("Show the selected items in Finder")
                .accessibilityIdentifier("sizes-show")
                Button { onTrash(model.selectedNodes) } label: { Label("Move to Trash", systemImage: "trash") }
                    .disabled(!summary.hasSelection || model.scanning || model.trashing)
                    .help("Move the selected items to the Trash")
                    .accessibilityIdentifier("sizes-trash")
            }
        }
        .task { if model.tree == nil { await model.scan() } }
    }

    /// The one selected item, for commands that act on a single folder.
    private var selected: SizeNode? {
        let nodes = model.selectedNodes
        return nodes.count == 1 ? nodes[0] : nil
    }

    private func showInFinder(_ nodes: [SizeNode]) {
        NSWorkspace.shared.activateFileViewerSelecting(nodes.map(\.url))
    }

    private func copyPaths(_ nodes: [SizeNode]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(nodes.map(\.path).joined(separator: "\n"), forType: .string)
    }
}

extension SizeBrowserView {
    @MainActor static func percent(_ size: Int64, of total: Int64) -> String {
        let value = Double(size) / Double(total)
        if value < 0.001 { return SizeFormatters.minimumPercent }
        return SizeFormatters.percent.string(from: NSNumber(value: value))
            ?? value.formatted(.percent.precision(.fractionLength(1)))
    }
}

// MARK: Native outline view

/// Reference wrapper for `NSOutlineView` rows with lazily cached formatted size and percent strings.
@MainActor
private final class SizeRowItem: NSObject {
    let node: SizeNode
    private var cachedSizeText: String?
    private var cachedPercentText: String?
    private var cachedPercentTotal: Int64 = -1

    init(_ node: SizeNode) { self.node = node }

    func sizeText() -> String {
        if let cachedSizeText { return cachedSizeText }
        let formatted = SizeFormatters.byteCount.string(fromByteCount: node.size)
        cachedSizeText = formatted
        return formatted
    }

    func percentText(of total: Int64) -> String {
        if let cachedPercentText, cachedPercentTotal == total { return cachedPercentText }
        let formatted = SizeBrowserView.percent(node.size, of: total)
        cachedPercentText = formatted
        cachedPercentTotal = total
        return formatted
    }
}

private final class SizeTableOutlineView: NSOutlineView {
    var onCopy: (() -> Void)?
    var onDelete: (() -> Void)?
    var onReturn: (() -> Bool)?
    var onMovedToWindow: ((NSOutlineView) -> Void)?

    /// Flat list: reserve no disclosure gutter while keeping `outlineTableColumn` valid.
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onMovedToWindow?(self) }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) || item.action == #selector(deleteBackward(_:)) || item.action == #selector(deleteForward(_:)) {
            return !selectedRowIndexes.isEmpty
        }
        return super.validateUserInterfaceItem(item)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }
    override func deleteBackward(_ sender: Any?) { onDelete?() }
    override func deleteForward(_ sender: Any?) { onDelete?() }

    override func keyDown(with event: NSEvent) {
        let unmodified = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if unmodified, event.keyCode == 36 || event.keyCode == 76 {
            if onReturn?() == true { return }
        }
        if unmodified, event.keyCode == 51 || event.keyCode == 117, !selectedRowIndexes.isEmpty {
            onDelete?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Name cell: Finder icon (synchronously cached or loaded lazily), name, and optional folder chevron.
private final class SizeNameCellView: NSTableCellView {
    private static let placeholderDoc = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
    private static let placeholderFolder = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
    private static let chevronImage = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))

    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var representedPath = ""
    private var iconTask: Task<Void, Never>?
    private var usingPlaceholder = false

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)

        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.maximumNumberOfLines = 1
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameField.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.image = Self.chevronImage
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.setAccessibilityElement(false)
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(nameField)
        addSubview(chevronView)
        imageView = iconView
        textField = nameField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            nameField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),

            chevronView.leadingAnchor.constraint(equalTo: nameField.trailingAnchor, constant: 6),
            chevronView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 10),
        ])
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        iconTask?.cancel()
        iconTask = nil
        representedPath = ""
    }

    func configure(node: SizeNode, font: NSFont) {
        if nameField.stringValue != node.name { nameField.stringValue = node.name }
        if nameField.font != font { nameField.font = font }
        let showChevron = node.isDirectory && !node.children.isEmpty
        if chevronView.isHidden != !showChevron { chevronView.isHidden = !showChevron }

        if representedPath != node.path {
            iconTask?.cancel()
            iconTask = nil
            representedPath = node.path
            if let cached = FileIconLoader.shared.cachedIcon(forPath: node.path) {
                iconView.image = cached
                usingPlaceholder = false
            } else {
                iconView.image = node.isDirectory ? Self.placeholderFolder : Self.placeholderDoc
                usingPlaceholder = true
                let targetPath = node.path
                iconTask = Task { [weak self] in
                    guard let icon = await FileIconLoader.shared.icon(forPath: targetPath),
                          !Task.isCancelled,
                          let self,
                          self.representedPath == targetPath else { return }
                    self.iconView.image = icon
                    self.usingPlaceholder = false
                    self.iconView.contentTintColor = nil
                }
            }
        }
        applyColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let emphasized = backgroundStyle == .emphasized
        nameField.textColor = emphasized ? .white : .labelColor
        chevronView.contentTintColor = emphasized ? NSColor.white.withAlphaComponent(0.75) : .tertiaryLabelColor
        iconView.contentTintColor = usingPlaceholder ? (emphasized ? .white : .secondaryLabelColor) : nil
    }
}

/// Lightweight rounded capsule bar drawing a node's share of its folder directly in `draw(_:)`.
private final class ShareBarNSView: NSView {
    var fraction: Double = 0 {
        didSet {
            let clamped = min(max(fraction, 0), 1)
            if abs(clamped - displayedFraction) > 0.0005 {
                displayedFraction = clamped
                needsDisplay = true
            }
        }
    }
    var isEmphasized = false {
        didSet {
            if isEmphasized != oldValue { needsDisplay = true }
        }
    }
    private var displayedFraction: Double = 0

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width
        guard width > 0 else { return }
        let height: CGFloat = 6
        let y = floor((bounds.height - height) / 2)
        let radius = height / 2

        let trackRect = NSRect(x: 0, y: y, width: width, height: height)
        (isEmphasized ? NSColor.white.withAlphaComponent(0.28) : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius).fill()

        let fillWidth = min(width, max(3, width * displayedFraction))
        let fillRect = NSRect(x: 0, y: y, width: fillWidth, height: height)
        (isEmphasized ? NSColor.white : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
    }
}

private final class ShareBarCellView: NSTableCellView {
    private let barView = ShareBarNSView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        barView.translatesAutoresizingMaskIntoConstraints = false
        barView.setAccessibilityElement(false)
        addSubview(barView)
        NSLayoutConstraint.activate([
            barView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            barView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            barView.centerYAnchor.constraint(equalTo: centerYAnchor),
            barView.heightAnchor.constraint(equalToConstant: 6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(fraction: Double) {
        barView.fraction = fraction
        barView.isEmphasized = backgroundStyle == .emphasized
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { barView.isEmphasized = backgroundStyle == .emphasized }
    }
}

private final class SizeNumericCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let isSecondary: Bool

    init(identifier: NSUserInterfaceItemIdentifier, isSecondary: Bool) {
        self.isSecondary = isSecondary
        super.init(frame: .zero)
        self.identifier = identifier
        label.translatesAutoresizingMaskIntoConstraints = false
        label.alignment = .right
        label.lineBreakMode = .byTruncatingTail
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

private struct SizeOutlineView: NSViewRepresentable {
    let model: SizeBrowserModel
    let current: SizeNode
    let revision: Int
    let textScale: CGFloat
    let onTrash: ([SizeNode]) -> Void
    let showInFinder: ([SizeNode]) -> Void
    let copyPaths: ([SizeNode]) -> Void

    private static let nameColumnID = NSUserInterfaceItemIdentifier("name")
    private static let shareColumnID = NSUserInterfaceItemIdentifier("share")
    private static let sizeColumnID = NSUserInterfaceItemIdentifier("size")
    private static let percentColumnID = NSUserInterfaceItemIdentifier("percent")

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onTrash: onTrash, showInFinder: showInFinder, copyPaths: copyPaths)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = SizeTableOutlineView()

        let nameColumn = NSTableColumn(identifier: Self.nameColumnID)
        nameColumn.title = "Name"
        nameColumn.minWidth = 180
        nameColumn.width = 240
        nameColumn.resizingMask = [.autoresizingMask, .userResizingMask]

        let shareColumn = NSTableColumn(identifier: Self.shareColumnID)
        shareColumn.title = "Share"
        shareColumn.minWidth = 60
        shareColumn.width = 140
        shareColumn.resizingMask = [.autoresizingMask, .userResizingMask]

        let sizeColumn = NSTableColumn(identifier: Self.sizeColumnID)
        sizeColumn.title = "Size"
        sizeColumn.minWidth = 70
        sizeColumn.width = 84
        sizeColumn.resizingMask = [.userResizingMask]
        sizeColumn.headerCell.alignment = .right

        let percentColumn = NSTableColumn(identifier: Self.percentColumnID)
        percentColumn.title = "Percent"
        percentColumn.minWidth = 54
        percentColumn.width = 64
        percentColumn.resizingMask = [.userResizingMask]
        percentColumn.headerCell.alignment = .right

        outline.addTableColumn(nameColumn)
        outline.addTableColumn(shareColumn)
        outline.addTableColumn(sizeColumn)
        outline.addTableColumn(percentColumn)
        outline.outlineTableColumn = nameColumn
        outline.indentationPerLevel = 0
        outline.indentationMarkerFollowsCell = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsColumnReordering = false
        outline.usesAutomaticRowHeights = false
        outline.style = .inset
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityIdentifier("size-list")
        outline.setAccessibilityLabel("Items in \(current.name), largest first")

        let coordinator = context.coordinator
        coordinator.outlineView = outline
        outline.dataSource = coordinator
        outline.delegate = coordinator
        outline.target = coordinator
        outline.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outline.onCopy = { [weak coordinator] in coordinator?.copySelectedItems() }
        outline.onDelete = { [weak coordinator] in coordinator?.trashSelectedItems() }
        outline.onReturn = { [weak coordinator] in coordinator?.openSelectedFolder() ?? false }
        outline.onMovedToWindow = { [weak coordinator] view in coordinator?.requestInitialFocus(on: view) }

        let contextMenu = NSMenu()
        contextMenu.delegate = coordinator
        outline.menu = contextMenu

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        coordinator.reloadIfNeeded(outlineView: outline, current: current, revision: revision, textScale: textScale)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        coordinator.onTrash = onTrash
        coordinator.showInFinder = showInFinder
        coordinator.copyPaths = copyPaths
        guard let outline = coordinator.outlineView else { return }
        coordinator.reloadIfNeeded(outlineView: outline, current: current, revision: revision, textScale: textScale)
        if outline.window != nil {
            coordinator.requestInitialFocus(on: outline)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var model: SizeBrowserModel
        var onTrash: ([SizeNode]) -> Void
        var showInFinder: ([SizeNode]) -> Void
        var copyPaths: ([SizeNode]) -> Void
        weak var outlineView: NSOutlineView?

        private var rowObjects: [SizeRowItem] = []
        private var totalSize: Int64 = 1
        private var lastNodeID: ObjectIdentifier?
        private var lastRevision = -1
        private var lastTextScale: CGFloat = 0
        private var nameFont = NSFont.content()
        private var numericFont = NSFont.content(monospacedDigits: true)
        private var isSyncingSelection = false
        private var needsInitialFocus = true
        private var menuTargetNodes: [SizeNode] = []

        init(model: SizeBrowserModel, onTrash: @escaping ([SizeNode]) -> Void,
             showInFinder: @escaping ([SizeNode]) -> Void, copyPaths: @escaping ([SizeNode]) -> Void) {
            self.model = model
            self.onTrash = onTrash
            self.showInFinder = showInFinder
            self.copyPaths = copyPaths
        }

        private static func rowHeight(for font: NSFont) -> CGFloat {
            max(24, ceil(font.ascender - font.descender + font.leading) + 8)
        }

        func requestInitialFocus(on outlineView: NSOutlineView) {
            guard needsInitialFocus, let window = outlineView.window else { return }
            needsInitialFocus = false
            window.makeFirstResponder(outlineView)
            // The table appears after the scan, once the window may have picked another focus.
            DispatchQueue.main.async { [weak outlineView] in
                guard let outlineView, let window = outlineView.window else { return }
                if window.firstResponder !== outlineView {
                    window.makeFirstResponder(outlineView)
                }
            }
        }

        func reloadIfNeeded(outlineView: NSOutlineView, current: SizeNode, revision: Int, textScale: CGFloat) {
            let nodeID = ObjectIdentifier(current)
            let nodeChanged = nodeID != lastNodeID
            let revisionChanged = revision != lastRevision
            let scaleChanged = textScale != lastTextScale
            guard nodeChanged || revisionChanged || scaleChanged else { return }

            if scaleChanged {
                nameFont = NSFont.content(scale: textScale)
                numericFont = NSFont.content(monospacedDigits: true, scale: textScale)
                outlineView.rowHeight = Self.rowHeight(for: nameFont)
                lastTextScale = textScale
            }
            if nodeChanged || revisionChanged {
                outlineView.setAccessibilityLabel("Items in \(current.name), largest first")
                rowObjects = current.children.map(SizeRowItem.init)
                totalSize = max(current.size, 1)
                lastNodeID = nodeID
                lastRevision = revision
            }

            isSyncingSelection = true
            outlineView.reloadData()
            outlineView.selectRowIndexes(model.selectedRowIndexes, byExtendingSelection: false)
            isSyncingSelection = false

            if nodeChanged, !rowObjects.isEmpty {
                outlineView.scrollRowToVisible(0)
            }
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
            guard let rowItem = item as? SizeRowItem else { return nil }
            return rowItem.node.url as NSURL
        }

        // MARK: NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let rowItem = item as? SizeRowItem, let columnID = tableColumn?.identifier else { return nil }
            switch columnID {
            case SizeOutlineView.nameColumnID:
                let cell = (outlineView.makeView(withIdentifier: columnID, owner: self) as? SizeNameCellView)
                    ?? SizeNameCellView(identifier: columnID)
                cell.configure(node: rowItem.node, font: nameFont)
                return cell

            case SizeOutlineView.shareColumnID:
                let cell = (outlineView.makeView(withIdentifier: columnID, owner: self) as? ShareBarCellView)
                    ?? ShareBarCellView(identifier: columnID)
                cell.configure(fraction: Double(rowItem.node.size) / Double(totalSize))
                return cell

            case SizeOutlineView.sizeColumnID:
                let cell = (outlineView.makeView(withIdentifier: columnID, owner: self) as? SizeNumericCellView)
                    ?? SizeNumericCellView(identifier: columnID, isSecondary: false)
                cell.configure(text: rowItem.sizeText(), font: numericFont)
                return cell

            case SizeOutlineView.percentColumnID:
                let cell = (outlineView.makeView(withIdentifier: columnID, owner: self) as? SizeNumericCellView)
                    ?? SizeNumericCellView(identifier: columnID, isSecondary: true)
                cell.configure(text: rowItem.percentText(of: totalSize), font: numericFont)
                return cell

            default:
                return nil
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            model.updateSelection(indexes: outlineView.selectedRowIndexes)
        }

        // MARK: Keyboard, Double-Click & Context Menu

        func copySelectedItems() {
            let nodes = model.selectedNodes
            guard !nodes.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let items = nodes.map { node -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setString(node.url.absoluteString, forType: .fileURL)
                item.setString(node.path, forType: .string)
                return item
            }
            pasteboard.writeObjects(items)
        }

        func trashSelectedItems() {
            let nodes = model.selectedNodes
            if !nodes.isEmpty, !model.trashing { onTrash(nodes) }
        }

        func openSelectedFolder() -> Bool {
            let nodes = model.selectedNodes
            guard nodes.count == 1, nodes[0].isDirectory else { return false }
            model.open(nodes[0])
            return true
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, row < rowObjects.count else { return }
            model.open(rowObjects[row].node)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            menuTargetNodes = []
            guard let outlineView else { return }
            let clicked = outlineView.clickedRow
            guard clicked >= 0, clicked < rowObjects.count else { return }

            let nodes: [SizeNode]
            if outlineView.selectedRowIndexes.contains(clicked) {
                nodes = model.selectedNodes
            } else {
                nodes = [rowObjects[clicked].node]
            }
            guard !nodes.isEmpty else { return }
            menuTargetNodes = nodes

            if nodes.count == 1, nodes[0].isDirectory, !nodes[0].children.isEmpty {
                let openItem = NSMenuItem(title: "Open", action: #selector(contextOpen(_:)), keyEquivalent: "")
                openItem.target = self
                menu.addItem(openItem)
            }
            let showItem = NSMenuItem(title: "Show in Finder", action: #selector(contextShowInFinder(_:)), keyEquivalent: "")
            showItem.target = self
            menu.addItem(showItem)

            let copyItem = NSMenuItem(title: nodes.count > 1 ? "Copy Paths" : "Copy Path",
                                      action: #selector(contextCopyPaths(_:)), keyEquivalent: "")
            copyItem.target = self
            menu.addItem(copyItem)

            menu.addItem(.separator())

            let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(contextTrash(_:)), keyEquivalent: "")
            trashItem.target = self
            trashItem.isEnabled = !model.trashing
            menu.addItem(trashItem)
        }

        @objc private func contextOpen(_ sender: Any?) {
            if let first = menuTargetNodes.first { model.open(first) }
        }

        @objc private func contextShowInFinder(_ sender: Any?) {
            if !menuTargetNodes.isEmpty { showInFinder(menuTargetNodes) }
        }

        @objc private func contextCopyPaths(_ sender: Any?) {
            if !menuTargetNodes.isEmpty { copyPaths(menuTargetNodes) }
        }

        @objc private func contextTrash(_ sender: Any?) {
            if !menuTargetNodes.isEmpty, !model.trashing { onTrash(menuTargetNodes) }
        }
    }
}
