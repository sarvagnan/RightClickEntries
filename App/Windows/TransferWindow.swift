import RightClickEntriesCore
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
    /// The clashes selected in the table, for the For Selected Clashes commands.
    @State private var selection: Set<TransferPlan.Item.ID> = []

    private var conflicts: [TransferPlan.Item] { plan.conflicts }
    private var anyMerge: Bool { plan.items.contains { $0.hasConflict && $0.choice == .merge } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(conflicts.count) item\(conflicts.count == 1 ? " is" : "s are") already in “\(plan.folder.lastPathComponent)”")
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 16)
                .padding(.bottom, 8)

            Table(conflicts, selection: $selection) {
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
            .accessibilityLabel("Items already in the folder")
            .contextMenu(forSelectionType: TransferPlan.Item.ID.self) { ids in
                ForEach(selectedChoices(ids), id: \.self) { choice in
                    Toggle(choice == .merge ? "Merge Folders" : choice.title,
                           isOn: Binding(get: { shared(ids) == choice }, set: { _ in apply(choice, to: ids) }))
                }
            }
            .frame(minHeight: 120)
            // The choices are fixed once the transfer starts.
            .disabled(running)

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
            .disabled(running)

            WindowFooter(command: plan.mode == .copy ? .copyTo : .moveTo) {
                Picker("All:", selection: applyAllBinding) {
                    Text("Mixed").tag(ConflictChoice?.none)
                    ForEach([ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip], id: \.self) {
                        Text($0.title).tag(ConflictChoice?.some($0))
                    }
                    if conflicts.contains(where: \.canMerge) { Text("Merge Folders").tag(ConflictChoice?.some(.merge)) }
                }
                .fixedSize()
                .disabled(running)
                if let failure { FailureNote(failure) } else { Text("Replaced items go to the Trash.") }
            } buttons: {
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                if running { ProgressView().controlSize(.small) }
                Button(plan.mode.verb) { start() }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(running)
                    .accessibilityIdentifier("transfer-start")
            }
        }
        .frame(minWidth: 600, minHeight: 380)
        .onChange(of: running) { draft.busy = running }
        .onChange(of: plan, initial: true) {
            if original == nil { original = plan }
            draft.question = plan == original ? nil : "Discard your choices for the \(plan.mode == .copy ? "copy" : "move")?"
        }
        .windowMenu(plan.mode == .copy ? "Copy" : "Move", lockedWhile: running, [
            // Merge Folders is always listed, dimmed unless folders clash.
            .menu("For All Clashes", [ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip, .merge].map { choice in
                .toggle(choice == .merge ? "Merge Folders" : choice.title, isOn: applyAllBinding.wrappedValue == choice,
                        enabled: choice != .merge || conflicts.contains(where: \.canMerge)) {
                    applyAllBinding.wrappedValue = choice
                }
            }),
            .menu("For Selected Clashes", enabled: !selection.isEmpty, [ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip, .merge].map { choice in
                .toggle(choice == .merge ? "Merge Folders" : choice.title, isOn: shared(selection) == choice,
                        enabled: selectedChoices(selection).contains(choice)) {
                    apply(choice, to: selection)
                }
            }),
            // The "Inside merged folders" picker, while any clash is set to merge.
            .menu("Inside Merged Folders", enabled: anyMerge, [ConflictChoice.replaceIfNewer, .replace, .keepBoth, .skip].map { choice in
                .toggle(choice.title, isOn: plan.nestedChoice == choice) { plan.nestedChoice = choice }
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

    /// The choices every selected clash allows (Merge only when they're all folders).
    private func selectedChoices(_ ids: Set<TransferPlan.Item.ID>) -> [ConflictChoice] {
        let items = conflicts.filter { ids.contains($0.id) }
        guard !items.isEmpty else { return [.keepBoth, .replace, .replaceIfNewer, .skip] }
        return [.keepBoth, .replace, .replaceIfNewer, .skip] + (items.allSatisfy(\.canMerge) ? [.merge] : [])
    }

    /// The choice the selected clashes share, if they all have the same one.
    private func shared(_ ids: Set<TransferPlan.Item.ID>) -> ConflictChoice? {
        let choices = Set(conflicts.filter { ids.contains($0.id) }.map(\.choice))
        return choices.count == 1 ? choices.first : nil
    }

    private func apply(_ choice: ConflictChoice, to ids: Set<TransferPlan.Item.ID>) {
        for index in plan.items.indices where ids.contains(plan.items[index].id) && plan.items[index].hasConflict {
            if choice != .merge || plan.items[index].canMerge { plan.items[index].choice = choice }
        }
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
