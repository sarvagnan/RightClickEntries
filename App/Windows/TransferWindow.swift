import Observation
import RightClickEntriesCore
import SwiftUI

/// The conflict list changes only when an attempt leaves a new plan to retry.
@MainActor @Observable
final class TransferConflictModel {
    @MainActor @Observable
    final class Row: Identifiable {
        let id: TransferPlan.Item.ID
        let item: TransferPlan.Item
        fileprivate(set) var choice: ConflictChoice

        init(_ item: TransferPlan.Item) {
            id = item.id
            self.item = item
            choice = item.choice
        }
    }

    private var original: TransferPlan
    private(set) var conflicts: [Row] = []
    private var rowsByID: [Row.ID: Row] = [:]
    private var choiceCounts: [ConflictChoice: Int] = [:]
    private var changedChoices = 0
    private(set) var mergeAvailable = false
    private(set) var planRevision = 0
    var nestedChoice: ConflictChoice
    var verify: Bool

    init(_ plan: TransferPlan) {
        original = plan
        nestedChoice = plan.nestedChoice
        verify = plan.verify
        replace(with: plan)
    }

    var mode: TransferMode { original.mode }
    var folder: URL { original.folder }
    var isRetry: Bool { original.isRetry }
    var itemCount: Int { original.items.count }
    var anyMerge: Bool { choiceCounts[.merge] != nil }
    var allChoice: ConflictChoice? { choiceCounts.count == 1 ? choiceCounts.keys.first : nil }
    var hasChanges: Bool { changedChoices > 0 || nestedChoice != original.nestedChoice || verify != original.verify }

    func replace(with plan: TransferPlan) {
        original = plan
        nestedChoice = plan.nestedChoice
        verify = plan.verify
        var byID: [Row.ID: Row] = [:]
        var counts: [ConflictChoice: Int] = [:]
        var hasMerge = false
        conflicts = plan.conflicts.map { item in
            let row = Row(item)
            byID[row.id] = row
            counts[row.choice, default: 0] += 1
            hasMerge = hasMerge || item.canMerge
            return row
        }
        rowsByID = byID
        choiceCounts = counts
        changedChoices = 0
        mergeAvailable = hasMerge
        planRevision += 1
    }

    func choice(for id: Row.ID) -> ConflictChoice { rowsByID[id]?.choice ?? .keepBoth }

    func setChoice(_ choice: ConflictChoice, for id: Row.ID) {
        guard let row = rowsByID[id], row.choice != choice, choice != .merge || row.item.canMerge else { return }
        let previous = row.choice
        if choiceCounts[previous] == 1 {
            choiceCounts.removeValue(forKey: previous)
        } else {
            choiceCounts[previous, default: 0] -= 1
        }
        choiceCounts[choice, default: 0] += 1
        if previous == row.item.choice { changedChoices += 1 }
        if choice == row.item.choice { changedChoices -= 1 }
        row.choice = choice
    }

    func selectedSummary(_ ids: Set<Row.ID>) -> (choice: ConflictChoice?, canMerge: Bool) {
        var choice: ConflictChoice?
        var mixed = false
        var canMerge = true
        for id in ids {
            guard let row = rowsByID[id] else { continue }
            if let choice, row.choice != choice { mixed = true }
            choice = row.choice
            canMerge = canMerge && row.item.canMerge
        }
        return (mixed ? nil : choice, choice != nil && canMerge)
    }

    func apply(_ choice: ConflictChoice, to ids: Set<Row.ID>) {
        for id in ids { setChoice(choice, for: id) }
    }

    func applyToAll(_ choice: ConflictChoice) {
        for row in conflicts { setChoice(choice, for: row.id) }
    }

    func makePlan() -> TransferPlan {
        var plan = original
        if changedChoices > 0 {
            for index in plan.items.indices {
                if let row = rowsByID[plan.items[index].id], row.choice != row.item.choice {
                    plan.items[index].choice = row.choice
                }
            }
        }
        plan.nestedChoice = nestedChoice
        plan.verify = verify
        return plan
    }
}

struct TransferConflictView: View {
    @State private var model: TransferConflictModel
    /// Kept current, so closing the window after changing a choice asks first.
    let draft: DraftState
    /// The next attempt starts with the outstanding work from the last one.
    let onStart: (TransferPlan) async -> JobCenter.TransferAttempt
    let onCancel: () -> Void
    @State private var running = false
    /// Why the last attempt failed, shown in the window until the next try.
    @State private var failure: String?
    /// The clashes selected in the table, for the For Selected Clashes commands.
    @State private var selection: Set<TransferPlan.Item.ID> = []
    /// Each clash's "Yours is newer · same size", read from the disk once, off the main thread;
    /// rows are redrawn on every click, so they don't read it themselves.
    @State private var comparisons: [TransferPlan.Item.ID: String] = [:]

    init(plan: TransferPlan, draft: DraftState, message: String?,
         onStart: @escaping (TransferPlan) async -> JobCenter.TransferAttempt, onCancel: @escaping () -> Void) {
        _model = State(initialValue: TransferConflictModel(plan))
        _failure = State(initialValue: message)
        self.draft = draft
        self.onStart = onStart
        self.onCancel = onCancel
    }

    private static let choices: [ConflictChoice] = [.keepBoth, .replace, .replaceIfNewer, .skip]
    private var action: String { model.isRetry ? "Retry \(model.mode.verb)" : model.mode.verb }
    private var title: String {
        if model.isRetry {
            return "\(model.itemCount) item\(model.itemCount == 1 ? "" : "s") left to \(model.mode.verb.lowercased())"
        }
        let count = model.conflicts.count
        return "\(count) item\(count == 1 ? " is" : "s are") already in “\(model.folder.lastPathComponent)”"
    }

    var body: some View {
        let selected = model.selectedSummary(selection)
        let revision = model.planRevision
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 16)
                .padding(.bottom, 8)

            if !model.conflicts.isEmpty { conflictTable }

            Form {
                if model.anyMerge {
                    Picker("Inside merged folders, files that clash", selection: $model.nestedChoice) {
                        ForEach([ConflictChoice.replaceIfNewer, .replace, .keepBoth, .skip], id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Toggle(isOn: $model.verify) {
                    Text("Verify copies")
                    Text("Compare SHA-256 checksums of each copy with its original.").foregroundStyle(Color.secondaryText)
                }
            }
            .formStyle(.grouped)
            .frame(height: model.anyMerge ? 150 : 100)
            .disabled(running)

            if let failure {
                ScrollView {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("failure-note")
                }
                .frame(maxHeight: 100)
                .padding(.horizontal, 16)
            }

            WindowFooter(command: model.mode == .copy ? .copyTo : .moveTo) {
                if !model.conflicts.isEmpty {
                    Picker("All:", selection: applyAllBinding) {
                        Text("Mixed").tag(ConflictChoice?.none)
                        ForEach([ConflictChoice.keepBoth, .replace, .replaceIfNewer, .skip], id: \.self) {
                            Text($0.title).tag(ConflictChoice?.some($0))
                        }
                        if model.mergeAvailable { Text("Merge Folders").tag(ConflictChoice?.some(.merge)) }
                    }
                    .fixedSize()
                    .disabled(running)
                    Text("Replaced items go to the Trash.")
                }
            } buttons: {
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                if running { ProgressView().controlSize(.small) }
                Button(action) { start() }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(running)
                    .accessibilityIdentifier("transfer-start")
            }
        }
        .frame(minWidth: 600, minHeight: 380)
        .task(id: revision) {
            guard !Task.isCancelled, model.planRevision == revision else { return }
            let items = model.conflicts.map(\.item)
            let result = await Task.detached(priority: .userInitiated) {
                Dictionary(items.map { ($0.id, Self.comparison($0)) }, uniquingKeysWith: { first, _ in first })
            }.value
            guard !Task.isCancelled, model.planRevision == revision else { return }
            comparisons = result
        }
        .onChange(of: model.hasChanges, initial: true) {
            draft.question = model.hasChanges ? "Discard your choices for the \(model.mode == .copy ? "copy" : "move")?" : nil
        }
        .windowMenu(model.mode == .copy ? "Copy" : "Move", lockedWhile: running, [
            // Merge Folders is always listed, dimmed unless folders clash.
            .menu("For All Clashes", enabled: !model.conflicts.isEmpty, (Self.choices + [.merge]).map { choice in
                .toggle(choice.title, isOn: model.allChoice == choice,
                        enabled: choice != .merge || model.mergeAvailable) {
                    model.applyToAll(choice)
                }
            }),
            .menu("For Selected Clashes", enabled: !selection.isEmpty, (Self.choices + [.merge]).map { choice in
                .toggle(choice.title, isOn: selected.choice == choice,
                        enabled: choice != .merge || selected.canMerge) {
                    model.apply(choice, to: selection)
                }
            }),
            // The "Inside merged folders" picker, while any clash is set to merge.
            .menu("Inside Merged Folders", enabled: model.anyMerge, [ConflictChoice.replaceIfNewer, .replace, .keepBoth, .skip].map { choice in
                .toggle(choice.title, isOn: model.nestedChoice == choice) { model.nestedChoice = choice }
            }),
            .toggle("Verify Copies", isOn: model.verify) { model.verify.toggle() },
            .divider("go"),
            .button(action, key: .return, enabled: !running) { start() },
        ])
    }

    private var conflictTable: some View {
        Table(model.conflicts, selection: $selection) {
            TableColumn("Item") { row in
                HStack(spacing: 6) {
                    FileIcon(url: row.item.source, size: 16)
                    Text(row.item.source.lastPathComponent).font(.content()).lineLimit(1).truncationMode(.middle)
                }
            }
            TableColumn("Comparison") { row in
                Text(comparisons[row.id] ?? "").foregroundStyle(Color.secondaryText).lineLimit(1)
            }
            TableColumn("Action") { row in
                Picker("Action for \(row.item.source.lastPathComponent)", selection: choiceBinding(row.id)) {
                    ForEach(Self.choices + (row.item.canMerge ? [.merge] : []), id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            .width(150)
        }
        .alternatingRowBackgrounds(.disabled)
        .accessibilityLabel("Items already in the folder")
        .contextMenu(forSelectionType: TransferPlan.Item.ID.self) { ids in
            let selected = model.selectedSummary(ids)
            ForEach(Self.choices + (selected.canMerge ? [.merge] : []), id: \.self) { choice in
                Toggle(choice.title, isOn: Binding(get: { model.selectedSummary(ids).choice == choice },
                                                   set: { _ in model.apply(choice, to: ids) }))
            }
        }
        .frame(minHeight: 120)
        // The choices are fixed once the transfer starts.
        .disabled(running)
    }

    /// Keeps the window and its choices until the transfer succeeds.
    private func start() {
        guard !running else { return }
        running = true
        draft.busy = true
        let previousMessage = failure
        failure = nil
        Task {
            let attempt = await onStart(model.makePlan())
            if let retry = attempt.retry {
                model.replace(with: retry)
                comparisons = [:]
                selection.formIntersection(model.conflicts.map(\.id))
            }
            failure = attempt.outcome.interruptionMessage ?? (attempt.outcome == .stopped ? previousMessage : nil)
            running = false
            draft.busy = false
        }
    }

    /// How the incoming item compares with the one in the way: newer or older, and size.
    nonisolated static func comparison(_ item: TransferPlan.Item) -> String {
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

    private func choiceBinding(_ id: TransferPlan.Item.ID) -> Binding<ConflictChoice> {
        Binding(get: { model.choice(for: id) }, set: { model.setChoice($0, for: id) })
    }

    private var applyAllBinding: Binding<ConflictChoice?> {
        Binding(get: { model.allChoice }, set: { if let choice = $0 { model.applyToAll(choice) } })
    }
}
