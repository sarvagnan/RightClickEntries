import AppKit
import FinderToolsCore
import Observation
import SwiftUI

@MainActor @Observable
final class SizeBrowserModel {
    let root: URL
    private(set) var tree: SizeNode?
    /// The folders opened so far, root first.
    var path: [SizeNode] = []
    private(set) var scanning = false
    private(set) var scanned = SizeScanner.Progress(items: 0, bytes: 0)
    private(set) var error: String?
    /// Bumped after a removal so the list redraws (nodes are reference types).
    private(set) var revision = 0
    let cancel = CancelFlag()

    init(root: URL) { self.root = root }

    var current: SizeNode? { path.last ?? tree }

    func scan() async {
        scanning = true
        error = nil
        defer { scanning = false }
        let root = root
        let cancel = cancel
        let progress: @Sendable (SizeScanner.Progress) -> Void = { [weak self] value in
            Task { @MainActor in self?.scanned = value }
        }
        do {
            let tree = try await Task.detached(priority: .userInitiated) {
                try SizeScanner.scan(root, progress: progress, isCancelled: { cancel.isCancelled })
            }.value
            self.tree = tree
            path = [tree]
        } catch is CancellationError {
            error = "Scan stopped."
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(_ node: SizeNode) {
        guard node.isDirectory, !node.children.isEmpty else { return }
        path.append(node)
    }

    func removed(_ node: SizeNode) {
        node.parent?.remove(node)
        revision += 1
    }
}

struct SizeBrowserView: View {
    @State var model: SizeBrowserModel
    let onTrash: (SizeNode) -> Void
    @State private var selection: SizeNode.ID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { if model.path.count > 1 { model.path.removeLast() } } label: { Image(systemName: "chevron.left") }
                    .disabled(model.path.count <= 1)
                    .help("Back").accessibilityLabel("Back")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(model.path.enumerated()), id: \.element.id) { index, node in
                            if index > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                            Button(node.name) { model.path = Array(model.path.prefix(index + 1)) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                Spacer()
                if let current = model.current {
                    Text("\(ByteCountFormatter.string(fromByteCount: current.size, countStyle: .file)), \(current.itemCount.formatted()) items")
                        .foregroundStyle(.secondary)
                }
                Button { Task { await model.scan() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.scanning).help("Scan Again").accessibilityLabel("Scan again")
            }
            .padding(10)
            Divider()

            if model.scanning {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Scanned \(model.scanned.items.formatted()) items, \(ByteCountFormatter.string(fromByteCount: model.scanned.bytes, countStyle: .file))")
                        .foregroundStyle(.secondary)
                    Button("Stop") { model.cancel.cancel() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let current = model.current {
                let _ = model.revision
                List(current.children, selection: $selection) { node in
                    SizeRow(node: node, total: max(current.size, 1))
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { model.open(node) }
                        .contextMenu { menu(for: node) }
                }
                .accessibilityIdentifier("size-list")
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .task { if model.tree == nil { await model.scan() } }
    }

    @ViewBuilder private func menu(for node: SizeNode) -> some View {
        if node.isDirectory, !node.children.isEmpty { Button("Open") { model.open(node) } }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.path, forType: .string)
        }
        Divider()
        Button("Move to Trash") { onTrash(node) }
    }
}

private struct SizeRow: View {
    let node: SizeNode
    let total: Int64

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: node.isDirectory ? "folder.fill" : "doc").foregroundStyle(node.isDirectory ? .blue : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(node.name).lineLimit(1).truncationMode(.middle)
                GeometryReader { geometry in
                    Capsule().fill(.tint.opacity(0.7))
                        .frame(width: max(2, geometry.size.width * CGFloat(node.size) / CGFloat(total)))
                }
                .frame(height: 4)
            }
            Text(ByteCountFormatter.string(fromByteCount: node.size, countStyle: .file))
                .monospacedDigit()
                .frame(width: 80, alignment: .trailing)
            Text(percent).monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var percent: String {
        let value = Double(node.size) / Double(total) * 100
        return value < 0.1 ? "<0.1%" : String(format: "%.1f%%", value)
    }
}
