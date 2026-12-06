import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

@MainActor @Observable
final class SizeBrowserModel {
    let root: URL
    private(set) var tree: SizeNode?
    /// The folders opened so far, root first.
    var path: [SizeNode] = [] {
        didSet {
            if oldValue.last !== path.last { indexCurrentChildren() }
        }
    }
    var selection: Set<SizeNode.ID> = []
    private var childrenByID: [SizeNode.ID: [(position: Int, node: SizeNode)]] = [:]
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
    private var cancel = CancelFlag()
    private var dismissed = false

    init(root: URL) { self.root = root }

    var current: SizeNode? { path.last ?? tree }
    var selectedNodes: [SizeNode] { nodes(for: selection) }

    func child(withID id: SizeNode.ID) -> SizeNode? { childrenByID[id]?.first?.node }

    func nodes(for ids: Set<SizeNode.ID>) -> [SizeNode] {
        ids.flatMap { childrenByID[$0, default: []] }.sorted { $0.position < $1.position }.map(\.node)
    }

    private func indexCurrentChildren() {
        // Swift strings can compare equal for distinct on-disk spellings. Keep every match
        // in table order, as the selection did when it filtered the children directly.
        var index: [SizeNode.ID: [(position: Int, node: SizeNode)]] = [:]
        for (position, node) in (current?.children ?? []).enumerated() {
            index[node.id, default: []].append((position, node))
        }
        childrenByID = index
    }

    func scan() async {
        guard !dismissed, !scanning, !trashing else { return }
        scanning = true
        scanned = SizeScanner.Progress(items: 0, bytes: 0)
        problem = nil
        failure = nil
        selection.removeAll()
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
        for node in nodes {
            node.parent?.remove(node)
            childrenByID[node.id]?.removeAll { $0.node === node }
        }
        selection.subtract(nodes.map(\.id))
        revision += 1
    }
}

struct SizeBrowserView: View {
    @State var model: SizeBrowserModel
    let onTrash: ([SizeNode]) -> Void

    @FocusState private var listFocused: Bool

    var body: some View {
        let selectedNodes = model.selectedNodes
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
                    Text("\(ByteCountFormatter.string(fromByteCount: current.size, countStyle: .file)) · \(current.itemCount.formatted()) items")
                        .foregroundStyle(Color.secondaryText)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()

            if model.scanning {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Scanned \(model.scanned.items.formatted()) items, \(ByteCountFormatter.string(fromByteCount: model.scanned.bytes, countStyle: .file))")
                        .foregroundStyle(Color.secondaryText)
                    Button("Stop") { model.stopScanning() }
                        .keyboardShortcut(".", modifiers: .command)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let problem = model.problem {
                ProblemView(title: problem.recovery == .stopped ? "Scan Stopped" : "Couldn’t Measure \(model.root.lastPathComponent)",
                            problem: problem, retryTitle: "Scan Again") { Task { await model.scan() } }
            } else if let current = model.current {
                let _ = model.revision
                // A table: name, a bar for its share, size and percentage, largest first.
                Table(current.children, selection: $model.selection) {
                    TableColumn("Name") { node in
                        HStack(spacing: 8) {
                            FileIcon(url: node.url, size: 16)
                            Text(node.name).font(.content()).lineLimit(1).truncationMode(.middle)
                            if node.isDirectory, !node.children.isEmpty {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                        }
                        // Drag items out to Finder or another app; dragging a selected row
                        // drags the whole selection.
                        .draggable(containerItemID: node.url.absoluteString)
                    }
                    .width(min: 180, ideal: 240)
                    TableColumn("Share") { node in
                        ShareBar(fraction: Double(node.size) / Double(max(current.size, 1)))
                            .accessibilityHidden(true)
                    }
                    .width(min: 60, ideal: 140)
                    TableColumn("Size") { node in
                        Text(ByteCountFormatter.string(fromByteCount: node.size, countStyle: .file))
                            .font(.content()).monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 70, ideal: 84)
                    .alignment(.numeric)
                    TableColumn("Percent") { node in
                        Text(Self.percent(node.size, of: max(current.size, 1)))
                            .font(.content()).monospacedDigit().rowSecondaryText()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 54, ideal: 64)
                    .alignment(.numeric)
                }
                .dragContainer(for: URL.self, itemID: \.absoluteString) { ids in ids.compactMap(URL.init(string:)) }
                .dragContainerSelection(selectedNodes.map(\.url.absoluteString))
                .contextMenu(forSelectionType: SizeNode.ID.self) { ids in
                    let nodes = model.nodes(for: ids)
                    if !nodes.isEmpty { menu(for: nodes) }
                } primaryAction: { ids in
                    if ids.count == 1, let id = ids.first, let node = model.child(withID: id) { model.open(node) }
                }
                .accessibilityLabel("Items in \(current.name), largest first")
                .alternatingRowBackgrounds(.disabled)
                .focused($listFocused)
                // Edit ▸ Copy copies the selected item (and its path as text); Delete moves it to the Trash.
                .onCopyCommand { model.selectedNodes.map { .file($0.url) } }
                .onDeleteCommand {
                    let nodes = model.selectedNodes
                    if !nodes.isEmpty, !model.trashing { onTrash(nodes) }
                }
                .defaultFocus($listFocused, true)
                // The table appears after the scan, once the window has already picked a focus.
                .task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    listFocused = true
                }
                // Return opens the selected folder, like double-click; ⌘↑ goes back up.
                .onKeyPress(.return) {
                    guard let node = selected, node.isDirectory else { return .ignored }
                    model.open(node)
                    return .handled
                }
                .accessibilityIdentifier("size-list")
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
            .button("Open Folder", key: .downArrow, enabled: selectedNodes.count == 1 && selectedNodes[0].isDirectory) {
                selected.map(model.open)
            },
            .divider("open"),
            .button("Show in Finder", key: "r", modifiers: [.command, .shift], enabled: !selectedNodes.isEmpty) {
                showInFinder(model.selectedNodes)
            },
            .button(selectedNodes.count > 1 ? "Copy Paths" : "Copy Path", key: "c", modifiers: [.command, .option],
                    enabled: !selectedNodes.isEmpty) { copyPaths(model.selectedNodes) },
            .button("Move to Trash", key: .delete, enabled: !selectedNodes.isEmpty && !model.scanning && !model.trashing) {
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
                .disabled(selectedNodes.isEmpty)
                .help("Show the selected items in Finder")
                .accessibilityIdentifier("sizes-show")
                Button { onTrash(model.selectedNodes) } label: { Label("Move to Trash", systemImage: "trash") }
                    .disabled(selectedNodes.isEmpty || model.scanning || model.trashing)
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

    @ViewBuilder private func menu(for nodes: [SizeNode]) -> some View {
        if nodes.count == 1, nodes[0].isDirectory, !nodes[0].children.isEmpty { Button("Open") { model.open(nodes[0]) } }
        Button("Show in Finder") { showInFinder(nodes) }
        Button(nodes.count > 1 ? "Copy Paths" : "Copy Path") { copyPaths(nodes) }
        Divider()
        Button("Move to Trash") { onTrash(nodes) }.disabled(model.trashing)
    }
}

/// A node's share of its folder, as a bar.
private struct ShareBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.tint).frame(width: max(3, geometry.size.width * fraction))
            }
        }
        .frame(height: 6)
    }
}

extension SizeBrowserView {
    static func percent(_ size: Int64, of total: Int64) -> String {
        let value = Double(size) / Double(total)
        return value < 0.001 ? "<\((0.001).formatted(.percent.precision(.fractionLength(1))))"
            : value.formatted(.percent.precision(.fractionLength(1)))
    }
}
