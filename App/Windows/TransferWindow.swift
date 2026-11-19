import FinderToolsCore
import SwiftUI

struct TransferConflictView: View {
    @State var plan: TransferPlan
    /// Kept current, so closing the window after changing a choice asks first.
    let draft: DraftState
    @State private var original: TransferPlan?
    /// Runs the transfer; true when it succeeded (the window then closes).
    let onStart: (TransferPlan) async -> JobCenter.Outcome
    let onCancel: () -> Void
    @State private var running = false
    /// Why the last attempt failed, shown in the window until the next try.
    @State private var failure: String?

    private var conflicts: [TransferPlan.Item] { plan.conflicts }
    private var anyMerge: Bool { plan.items.contains { $0.hasConflict && $0.choice == .merge } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(conflicts.count) item\(conflicts.count == 1 ? " is" : "s are") already in “\(plan.folder.lastPathComponent)”")
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 16)
                .padding(.bottom, 8)

            Table(conflicts) {
                TableColumn("Item") { item in
                    HStack(spacing: 6) {
                        FileIcon(url: item.source, size: 16)
                        Text(item.source.lastPathComponent).font(.content()).lineLimit(1).truncationMode(.middle)
                    }
                }
                TableColumn("Comparison") { item in
                    Text(Self.comparison(item)).foregroundStyle(Color.secondaryText).lineLimit(1)
                }
                TableColumn("Action") { item in
                    Picker("Action for \(item.source.lastPathComponent)", selection: choiceBinding(item.id)) {
                        ForEach(choices(for: item), id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .width(150)
            }
            .alternatingRowBackgrounds(.disabled)
            .frame(minHeight: 120)

            Form {
                if anyMerge {
                    Picker("Inside merged folders, files that clash", selection: $plan.nestedChoice) {
                        ForEach([ConflictChoice.replaceIfNewer, .replace, .keepBoth, .skip], id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Toggle(isOn: $plan.verify) {
                    Text("Verify copies")
                    Text("Compare SHA-256 checksums of each copy with its original.").foregroundStyle(Color.secondaryText)
                }
            }
            .formStyle(.grouped)
            .frame(height: anyMerge ? 150 : 100)

            WindowFooter(command: plan.mode == .copy ? .copyTo : .moveTo) {
                Picker("All:", selection: applyAllBinding) {
                    Text("Mixed").tag(ConflictChoice?.none)
                    ForEach([ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip], id: \.self) {
                        Text($0.title).tag(ConflictChoice?.some($0))
                    }
                    if conflicts.contains(where: \.canMerge) { Text("Merge Folders").tag(ConflictChoice?.some(.merge)) }
                }
                .fixedSize()
                if let failure { FailureNote(failure) } else { Text("Replaced items go to the Trash.") }
            } buttons: {
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                if running { ProgressView().controlSize(.small) }
                Button(plan.mode.verb) { start() }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(running)
                    .accessibilityIdentifier("transfer-start")
            }
        }
        .frame(minWidth: 600, minHeight: 380)
        .onChange(of: plan, initial: true) {
            if original == nil { original = plan }
            draft.question = plan == original ? nil : "Discard your choices for the \(plan.mode == .copy ? "copy" : "move")?"
        }
        .windowMenu(plan.mode == .copy ? "Copy" : "Move", [
            .menu("For All Clashes", ([ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip]
                                     + (conflicts.contains(where: \.canMerge) ? [.merge] : [])).map { choice in
                .toggle(choice == .merge ? "Merge Folders" : choice.title, isOn: applyAllBinding.wrappedValue == choice) {
                    applyAllBinding.wrappedValue = choice
                }
            }),
            .toggle("Verify Copies", isOn: plan.verify) { plan.verify.toggle() },
            .divider("go"),
            .button(plan.mode.verb, key: .return, enabled: !running) { start() },
        ])
    }

    /// Keeps the window and its choices until the transfer succeeds.
    private func start() {
        guard !running else { return }
        running = true
        failure = nil
        Task {
            failure = await onStart(plan).failure
            running = false
        }
    }

    /// How the incoming item compares with the one in the way: newer or older, and size.
    static func comparison(_ item: TransferPlan.Item) -> String {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileSizeKey]
        let mine = try? item.source.resourceValues(forKeys: keys)
        let theirs = try? item.destination.resourceValues(forKeys: keys)
        if item.sourceIsDirectory, item.existingIsDirectory == true { return "Both are folders; they can be merged" }
        if item.sourceIsDirectory != (item.existingIsDirectory == true) { return "One is a folder, the other a file" }
        var parts: [String] = []
        if let a = mine?.contentModificationDate, let b = theirs?.contentModificationDate {
            parts.append(a > b ? "Yours is newer" : a < b ? "Yours is older" : "Same date")
        }
        if let a = mine?.totalFileSize, let b = theirs?.totalFileSize {
            parts.append(a == b ? "same size" : "\(ByteCountFormatter.string(fromByteCount: Int64(a), countStyle: .file)) vs \(ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file))")
        }
        return parts.joined(separator: " · ")
    }

    private func choices(for item: TransferPlan.Item) -> [ConflictChoice] {
        var all: [ConflictChoice] = [.keepBoth, .replace, .replaceIfNewer, .skip]
        if item.canMerge { all.append(.merge) }
        return all
    }

    private func choiceBinding(_ id: Int) -> Binding<ConflictChoice> {
        Binding(get: { plan.items.first { $0.id == id }?.choice ?? .keepBoth },
                set: { value in
                    if let index = plan.items.firstIndex(where: { $0.id == id }) { plan.items[index].choice = value }
                })
    }

    /// Shows a choice when every conflict has it; setting it applies it everywhere it’s allowed.
    private var applyAllBinding: Binding<ConflictChoice?> {
        Binding(get: {
            let choices = Set(conflicts.map(\.choice))
            return choices.count == 1 ? choices.first : nil
        }, set: { value in
            guard let value else { return }
            for index in plan.items.indices where plan.items[index].hasConflict {
                if value != .merge || plan.items[index].canMerge { plan.items[index].choice = value }
            }
        })
    }
}
