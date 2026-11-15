import FinderToolsCore
import SwiftUI

struct TransferConflictView: View {
    @State var plan: TransferPlan
    let onStart: (TransferPlan) -> Void
    let onCancel: () -> Void

    private var conflicts: [TransferPlan.Item] { plan.conflicts }
    private var anyMerge: Bool { plan.items.contains { $0.hasConflict && $0.choice == .merge } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(conflicts.count) item\(conflicts.count == 1 ? " is" : "s are") already in \(plan.folder.lastPathComponent)")
                    .font(.headline)
                Text("Choose what to do with each. Replaced items go to the Trash, and Undo puts them back.")
                    .foregroundStyle(.secondary)
            }
            .padding(12)

            List {
                ForEach(conflicts) { item in
                    HStack {
                        Image(systemName: item.sourceIsDirectory ? "folder" : "doc")
                            .foregroundStyle(.secondary)
                        Text(item.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Picker("Action for \(item.source.lastPathComponent)", selection: choiceBinding(item.id)) {
                            ForEach(choices(for: item), id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            .frame(minHeight: 140)

            Form {
                Picker("Apply to all", selection: applyAllBinding) {
                    Text("—").tag(ConflictChoice?.none)
                    ForEach([ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip], id: \.self) {
                        Text($0.title).tag(ConflictChoice?.some($0))
                    }
                    if conflicts.contains(where: \.canMerge) { Text("Merge Folders").tag(ConflictChoice?.some(.merge)) }
                }
                if anyMerge {
                    Picker("Files already inside merged folders", selection: $plan.nestedChoice) {
                        ForEach([ConflictChoice.replaceIfNewer, .replace, .keepBoth, .skip], id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Toggle("Verify copies (compare SHA-256)", isOn: $plan.verify)
            }
            .formStyle(.grouped)
            .frame(height: anyMerge ? 170 : 130)

            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(plan.mode.verb) { onStart(plan) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("transfer-start")
            }
            .padding(12)
        }
        .frame(minWidth: 540, minHeight: 380)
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

    /// Shows a choice when every conflict has it; setting it applies it everywhere it's allowed.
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
