import FinderToolsCore
import Observation
import SwiftUI

@MainActor @Observable
final class SyncModel {
    var left: URL
    var right: URL
    var direction = SyncDirection.leftToRight { didSet { replan() } }
    var excludes = ".DS_Store, .localized"
    var compareContents = false
    private(set) var diff: [DiffItem] = []
    var actions: [SyncAction] = []
    private(set) var scanning = false
    private(set) var error: String?

    init(left: URL, right: URL) {
        self.left = left
        self.right = right
    }

    var options: CompareOptions {
        CompareOptions(excludes: excludes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                       compareContents: compareContents)
    }

    var sameCount: Int { diff.filter { $0.kind == .same }.count }
    var undecided: [DiffItem] { direction == .twoWay ? diff.filter { $0.kind == .different } : [] }

    func scan() async {
        scanning = true
        error = nil
        defer { scanning = false }
        let (left, right, options) = (left, right, options)
        do {
            diff = try await Task.detached { try FolderCompare.diff(left: left, right: right, options: options) }.value
            replan()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func swap() {
        (left, right) = (right, left)
        Task { await scan() }
    }

    private func replan() { actions = FolderCompare.plan(diff, direction: direction) }

    func kind(of path: String) -> DiffKind? { diff.first { $0.path == path }?.kind }
}

struct SyncView: View {
    @State var model: SyncModel
    let onApply: (SyncModel) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                folderLabel(model.left, side: "Left")
                Button { model.swap() } label: { Image(systemName: "arrow.left.arrow.right") }
                    .help("Swap sides").accessibilityLabel("Swap sides")
                folderLabel(model.right, side: "Right")
            }
            .padding(12)
            Form {
                Picker("Sync", selection: $model.direction) {
                    ForEach(SyncDirection.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("sync-direction")
                HStack {
                    TextField("Skip names matching", text: $model.excludes)
                        .help("Comma-separated shell patterns, such as *.tmp, node_modules")
                    Toggle("Compare contents", isOn: $model.compareContents)
                        .help("Hash files of the same size instead of trusting dates")
                    Button("Compare Again") { Task { await model.scan() } }
                        .disabled(model.scanning)
                }
            }
            .formStyle(.grouped)
            .frame(height: 120)

            if model.scanning {
                ProgressView("Comparing…").frame(maxHeight: .infinity)
            } else if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).frame(maxHeight: .infinity)
            } else {
                Table($model.actions) {
                    TableColumn("") { $action in
                        Toggle("Include \(action.path)", isOn: $action.enabled).labelsHidden().toggleStyle(.checkbox)
                    }
                    .width(24)
                    TableColumn("Item") { $action in Text(action.path).lineLimit(1).truncationMode(.middle) }
                    TableColumn("Difference") { $action in
                        Text(model.kind(of: action.path)?.title ?? "").foregroundStyle(.secondary)
                    }
                    TableColumn("Action") { $action in
                        Text(action.operation.title)
                            .foregroundStyle(action.operation == .removeFromLeft || action.operation == .removeFromRight ? .red : .primary)
                    }
                }
                .overlay {
                    if model.actions.isEmpty && !model.diff.isEmpty {
                        Text("Nothing to do in this direction.").foregroundStyle(.secondary)
                    } else if model.diff.isEmpty {
                        Text("The folders match.").foregroundStyle(.secondary)
                    }
                }
            }

            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    let actions = model.actions.filter(\.enabled).count
                    Text("\(actions) action\(actions == 1 ? "" : "s"), \(model.sameCount) item\(model.sameCount == 1 ? "" : "s") already the same")
                    if !model.undecided.isEmpty {
                        Text("\(model.undecided.count) changed on both sides with the same date are left alone.")
                            .foregroundStyle(.orange)
                    }
                }
                .foregroundStyle(.secondary)
                Spacer()
                Button("Close", role: .cancel) { onClose() }.keyboardShortcut(.cancelAction)
                Button("Sync") { onApply(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.scanning || !model.actions.contains(where: \.enabled))
                    .accessibilityIdentifier("sync-apply")
            }
            .padding(12)
        }
        .frame(minWidth: 720, minHeight: 480)
        .task { await model.scan() }
    }

    private func folderLabel(_ url: URL, side: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(side).font(.caption).foregroundStyle(.secondary)
            Label(url.lastPathComponent, systemImage: "folder").font(.headline)
            Text(PathFormat.posixPath(url)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
