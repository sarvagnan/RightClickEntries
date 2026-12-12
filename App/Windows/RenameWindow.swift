import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

/// A rule as the editor sees it: every field present, so controls can bind to them.
struct EditableRule: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case replace, regex, insert, remove, changeCase, trim, sequence, date, setExtension
        var id: String { rawValue }

        var title: String {
            switch self {
            case .replace: "Replace Text"
            case .regex: "Regular Expression"
            case .insert: "Insert Text"
            case .remove: "Remove Characters"
            case .changeCase: "Change Case"
            case .trim: "Trim Spaces"
            case .sequence: "Number Sequence"
            case .date: "Add Date"
            case .setExtension: "Set Extension"
            }
        }
    }

    let id = UUID()
    var kind: Kind
    var find = ""
    var replacement = ""
    var caseSensitive = false
    var occurrence = Occurrence.all
    var target = RenameTarget.name
    var text = ""
    var position = RenamePosition.end
    var count = 1
    var textCase = TextCase.lower
    var start = 1
    var step = 1
    var padding = 2
    var separator = " "
    var dateFormat = "yyyy-MM-dd"
    var dateSource = DateSource.created
    var newExtension = ""

    init(kind: Kind) { self.kind = kind }

    init(_ rule: RenameRule) {
        switch rule {
        case let .replace(find, with, caseSensitive, occurrence, target):
            self.init(kind: .replace)
            (self.find, replacement, self.caseSensitive, self.occurrence, self.target) = (find, with, caseSensitive, occurrence, target)
        case let .regex(pattern, template, caseSensitive, target):
            self.init(kind: .regex)
            (find, replacement, self.caseSensitive, self.target) = (pattern, template, caseSensitive, target)
        case let .insert(text, at):
            self.init(kind: .insert)
            (self.text, position) = (text, at)
        case let .remove(count, from):
            self.init(kind: .remove)
            (self.count, position) = (count, from)
        case let .changeCase(textCase, target):
            self.init(kind: .changeCase)
            (self.textCase, self.target) = (textCase, target)
        case .trimWhitespace:
            self.init(kind: .trim)
        case let .sequence(start, step, padding, separator, at):
            self.init(kind: .sequence)
            (self.start, self.step, self.padding, self.separator, position) = (start, step, padding, separator, at)
        case let .date(format, source, separator, at):
            self.init(kind: .date)
            (dateFormat, dateSource, self.separator, position) = (format, source, separator, at)
        case let .setExtension(ext):
            self.init(kind: .setExtension)
            newExtension = ext
        }
    }

    var rule: RenameRule {
        switch kind {
        case .replace: .replace(find: find, with: replacement, caseSensitive: caseSensitive, occurrence: occurrence, target: target)
        case .regex: .regex(pattern: find, template: replacement, caseSensitive: caseSensitive, target: target)
        case .insert: .insert(text: text, at: position)
        case .remove: .remove(count: count, from: position)
        case .changeCase: .changeCase(textCase, target: target)
        case .trim: .trimWhitespace
        case .sequence: .sequence(start: start, step: step, padding: padding, separator: separator, at: position)
        case .date: .date(format: dateFormat, source: dateSource, separator: separator, at: position)
        case .setExtension: .setExtension(newExtension)
        }
    }
}

@MainActor @Observable
final class RenameModel {
    static let presetsKey = "renamePresets"
    private static let defaultRule = EditableRule(kind: .replace).rule

    private let planner: RenamePreviewPlanner
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var spinnerTask: Task<Void, Never>?
    @ObservationIgnored private var folderNamesRevision = 0
    @ObservationIgnored private var latestPlanGeneration = 0
    @ObservationIgnored private var completedPlanGeneration = 0
    @ObservationIgnored private var pendingTextFlushers: [ObjectIdentifier: @MainActor () -> Bool] = [:]
    @ObservationIgnored private var immediatePlanUpdate = false
    private var preview: RenamePreview?
    private(set) var previewGeneration = 0
    private(set) var showPendingSpinner = false

    var isPreviewPending: Bool { completedPlanGeneration != latestPlanGeneration }

    var rules: [EditableRule] = [EditableRule(kind: .replace)] {
        didSet {
            let sameShape = Self.sameShape(oldValue, rules)
            updatePlan(after: immediatePlanUpdate ? .zero : .milliseconds(380))
            // Adding, removing, moving or changing a step's kind is undoable; typing in a
            // step's fields has the fields' own Undo. Undoing registers the Redo the same way.
            guard !sameShape, let undoManager else { return }
            let previous = oldValue
            undoManager.registerUndo(withTarget: UndoBox.shared) { [weak self] _ in
                MainActor.assumeIsolated { self?.rules = previous }
            }
            undoManager.setActionName(Self.stepsChange(from: previous, to: rules))
        }
    }

    private static func sameShape(_ lhs: [EditableRule], _ rhs: [EditableRule]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices where lhs[index].id != rhs[index].id || lhs[index].kind != rhs[index].kind {
            return false
        }
        return true
    }
    /// What a change to the steps did, for Edit ▸ Undo's name.
    static func stepsChange(from old: [EditableRule], to new: [EditableRule]) -> String {
        if Set(old.map(\.id)) != Set(new.map(\.id)) {
            if old.count + 1 == new.count, Set(old.map(\.id)).isSubset(of: Set(new.map(\.id))) { return "Add Step" }
            if old.count == new.count + 1, Set(new.map(\.id)).isSubset(of: Set(old.map(\.id))) { return "Remove Step" }
            return "Change Steps"
        }
        return old.map(\.id) == new.map(\.id) ? "Change Step" : "Move Step"
    }

    /// The step last clicked or typed in, for the Rename menu's step commands; the last step
    /// when none has been.
    var selectedStep: UUID?

    var currentStepIndex: Int? {
        rules.firstIndex { $0.id == selectedStep } ?? (rules.isEmpty ? nil : rules.count - 1)
    }

    func addStep(_ kind: EditableRule.Kind) {
        flushPendingTextEdits()
        rules.append(EditableRule(kind: kind))
    }

    func moveStep(_ id: UUID, by offset: Int) {
        flushPendingTextEdits()
        guard let index = rules.firstIndex(where: { $0.id == id }),
              rules.indices.contains(index + offset) else { return }
        rules.swapAt(index, index + offset)
    }

    func moveCurrentStep(by offset: Int) {
        flushPendingTextEdits()
        guard let index = currentStepIndex, rules.indices.contains(index + offset) else { return }
        rules.swapAt(index, index + offset)
    }

    func removeCurrentStep() {
        guard let index = currentStepIndex else { return }
        removeStep(rules[index].id)
    }

    /// Edit ▸ Undo for removing a step (typing in a step's fields has the fields' own Undo).
    @ObservationIgnored weak var undoManager: UndoManager?

    /// Removes a step; Edit ▸ Undo puts it back where it was (see `rules`).
    func removeStep(_ id: UUID) {
        flushPendingTextEdits()
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules.remove(at: index)
        if selectedStep == id { selectedStep = nil }
    }

    func registerTextFlusher(id: ObjectIdentifier, flush: @escaping @MainActor () -> Bool) {
        pendingTextFlushers[id] = flush
    }

    func unregisterTextFlusher(id: ObjectIdentifier) {
        pendingTextFlushers.removeValue(forKey: id)
    }

    @discardableResult
    func flushPendingTextEdits() -> Bool {
        var flushed = false
        for flush in Array(pendingTextFlushers.values) where flush() {
            flushed = true
        }
        return flushed
    }

    func commitTextEdit(for id: UUID, keyPath: WritableKeyPath<EditableRule, String>, value: String) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules[index][keyPath: keyPath] != value else { return }
        immediatePlanUpdate = true
        rules[index][keyPath: keyPath] = value
        immediatePlanUpdate = false
    }

    /// The plan for the steps as typed, once its preview is ready. An edit made while waiting
    /// replaces the preview being made, so this waits for the newest one.
    func planAfterFlushingEdits() async -> RenamePlan? {
        _ = flushPendingTextEdits()
        while isPreviewPending, let task = previewTask {
            await task.value
            // The same task, finished without a preview (it failed): nothing more to wait for.
            guard !Task.isCancelled, previewTask != task else { break }
        }
        return Task.isCancelled ? nil : planForRename
    }
    /// Every Batch Rename window shares one list, so saving in one never drops another's preset.
    var presets: [RenamePreset] {
        get { RenamePresetStore.shared.presets }
        set { RenamePresetStore.shared.presets = newValue }
    }
    /// The job ID for this attempt, cleared when the rename finishes.
    var renameJobID: UUID?
    var isRenaming: Bool { renameJobID != nil }
    /// This window's key for its unfinished Save Steps as Preset name.
    var presetDraftKey: String { "preset-\(ObjectIdentifier(self).hashValue)" }
    /// Rename ▸ Step Options… asks this step's row to open its options popover.
    var optionsRequest: UUID?

    /// Steps whose extra options (case, occurrence, separator …) live in a popover.
    static func hasOptions(_ kind: EditableRule.Kind) -> Bool {
        [.replace, .regex, .changeCase, .sequence, .date].contains(kind)
    }
    /// Why the last Rename failed, shown in the window until the next try.
    var failure: String?

    init(files: [URL]) {
        planner = RenamePreviewPlanner(files: files)
        updatePlan()
    }

    deinit {
        previewTask?.cancel()
        spinnerTask?.cancel()
    }

    func refreshPlanAfterRename() {
        // A rule edit can supersede this replan, so later requests also carry the new revision.
        folderNamesRevision += 1
        updatePlan()
    }

    private func updatePlan(after delay: Duration = .zero) {
        previewTask?.cancel()
        spinnerTask?.cancel()
        spinnerTask = nil
        if showPendingSpinner { showPendingSpinner = false }
        latestPlanGeneration += 1
        let generation = latestPlanGeneration
        let rules = rules.map(\.rule)
        previewTask = Task { [weak self, planner, folderNamesRevision] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            let spinner = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.latestPlanGeneration == generation,
                      self.completedPlanGeneration != generation else { return }
                self.showPendingSpinner = true
            }
            self.spinnerTask = spinner
            let start = Measure.now()
            // A task canceled by a newer edit can never publish its result.
            let result = try? await planner.makePreview(rules: rules, folderNamesRevision: folderNamesRevision)
            spinner.cancel()
            guard let result, !Task.isCancelled else { return }
            self.spinnerTask = nil
            self.completedPlanGeneration = generation
            self.preview = result
            self.previewGeneration += 1
            if self.showPendingSpinner { self.showPendingSpinner = false }
            Measure.recordAfterDisplay("rename preview update (\(result.rows.count) items)", since: start)
        }
    }

    var previewRows: [RenamePreviewRow] { preview?.rows ?? [] }
    var previewChangeCount: Int {
        _ = previewGeneration
        return isPreviewPending ? 0 : preview?.changeCount ?? 0
    }

    var hasValidPreview: Bool {
        _ = previewGeneration
        guard let preview else { return false }
        return preview.changeCount > 0 && preview.problemCount == 0
    }

    var planForRename: RenamePlan? {
        _ = previewGeneration
        guard !isPreviewPending, !isRenaming, let preview,
              preview.changeCount > 0, preview.problemCount == 0 else { return nil }
        return preview.plan
    }

    func apply(preset: RenamePreset) {
        flushPendingTextEdits()
        rules = preset.rules.map(EditableRule.init)
    }

    /// The steps differ from the window's starting single empty Replace, whether or not
    /// they rename anything yet.
    var stepsEdited: Bool {
        guard rules.count == 1 else { return true }
        return rules[0].rule != Self.defaultRule
    }

    func savePreset(named name: String) {
        flushPendingTextEdits()
        presets.removeAll { $0.name == name }
        presets.append(RenamePreset(name: name, rules: rules.map(\.rule)))
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var summary: String {
        let problems = preview?.problemCount ?? 0
        if problems > 0 { return "\(problems) name\(problems == 1 ? " has a" : "s have") problem\(problems == 1 ? "" : "s")" }
        return "\(preview?.changeCount ?? 0) of \(preview?.rows.count ?? 0) will be renamed"
    }
}

/// Serializes disk reads and planning for one window off the main actor.
private actor RenamePreviewPlanner {
    private let files: [URL]
    // Read the selection once, even if an edit arrives while the initial read is in flight.
    private lazy var inputs = RenameInput.read(files)
    private lazy var caseSensitive = files.first.flatMap {
        try? $0.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
    }?.volumeSupportsCaseSensitiveNames ?? false
    private var folderNames: [String: Set<String>] = [:]
    private var folderNamesRevision = 0

    init(files: [URL]) { self.files = files }

    func makePreview(rules: [RenameRule], folderNamesRevision: Int) throws -> RenamePreview {
        try Task.checkCancellation()
        if folderNamesRevision > self.folderNamesRevision {
            folderNames.removeAll()
            self.folderNamesRevision = folderNamesRevision
        }
        let plan = try Renamer.plan(inputs, rules: rules, caseSensitive: caseSensitive,
                                    checkCancellation: Task.checkCancellation) { destination in
            let folder = destination.deletingLastPathComponent().path(percentEncoded: false)
            return names(in: folder).contains(nameKey(destination.lastPathComponent))
        }
        return try RenamePreview(plan: plan)
    }

    /// List each destination folder on its first collision check and reuse the names on edits.
    private func names(in folder: String) -> Set<String> {
        if let names = folderNames[folder] { return names }
        let listed = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let names = Set(listed.map(nameKey))
        folderNames[folder] = names
        return names
    }

    private func nameKey(_ name: String) -> String {
        let normalized = name.decomposedStringWithCanonicalMapping
        return caseSensitive ? normalized : normalized.lowercased()
    }
}

private struct RenamePreview: Sendable {
    let plan: RenamePlan
    let rows: [RenamePreviewRow]
    let changeCount: Int
    let problemCount: Int

    init(plan: RenamePlan) throws {
        self.plan = plan
        var rows: [RenamePreviewRow] = []
        rows.reserveCapacity(plan.items.count)
        var changes = 0
        var problems = 0
        for item in plan.items {
            try Task.checkCancellation()
            rows.append(RenamePreviewRow(item))
            if item.isChange { changes += 1 }
            if item.issue != nil { problems += 1 }
        }
        self.rows = rows
        changeCount = changes
        problemCount = problems
    }
}

/// The saved rename presets, one list for every Batch Rename window, kept in user defaults.
@MainActor @Observable
final class RenamePresetStore {
    static let shared = RenamePresetStore()

    var presets: [RenamePreset] {
        didSet { if let data = try? JSONEncoder().encode(presets) { UserDefaults.standard.set(data, forKey: RenameModel.presetsKey) } }
    }

    private init() {
        presets = UserDefaults.standard.data(forKey: RenameModel.presetsKey)
            .flatMap { try? JSONDecoder().decode([RenamePreset].self, from: $0) } ?? []
    }
}

struct RenameView: View {
    @State var model: RenameModel
    let onRename: (RenamePlan) -> Void
    let onStop: (UUID) -> Void
    let onCancel: () -> Void
    @State private var showingSavePreset = false
    /// Rename waiting for the preview of text just typed; Cancel and closing call it off.
    @State private var pendingRename: Task<Void, Never>?
    @Environment(\.undoManager) private var undoManager

    /// Deletes a saved preset; Edit ▸ Undo puts it back where it was.
    private func deletePreset(_ preset: RenamePreset) {
        guard let index = model.presets.firstIndex(where: { $0.id == preset.id }) else { return }
        model.presets.remove(at: index)
        registerRestore(preset, at: index)
    }

    /// Undo takes a newly saved preset away again; Redo saves it back, and so on.
    private func registerSaved(_ preset: RenamePreset) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: UndoBox.shared) { [model] _ in
            MainActor.assumeIsolated {
                model.presets.removeAll { $0.id == preset.id }
                undoManager.registerUndo(withTarget: UndoBox.shared) { [model] _ in
                    MainActor.assumeIsolated {
                        model.presets.append(preset)
                        model.presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                        registerSaved(preset)
                    }
                }
                undoManager.setActionName("Save Preset")
            }
        }
        undoManager.setActionName("Save Preset")
    }

    /// Undo puts the replaced preset's steps back; Redo the new ones, and so on.
    private func registerSwap(_ name: String, back: RenamePreset, forward: RenamePreset) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: UndoBox.shared) { [model] _ in
            MainActor.assumeIsolated {
                if let index = model.presets.firstIndex(where: { $0.name == name }) { model.presets[index] = back }
                registerSwap(name, back: forward, forward: back)
            }
        }
        undoManager.setActionName("Replace Preset")
    }

    /// Undo puts a deleted preset back; Redo deletes it again, and so on.
    private func registerRestore(_ preset: RenamePreset, at index: Int) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: UndoBox.shared) { [model] _ in
            MainActor.assumeIsolated {
                model.presets.insert(preset, at: min(index, model.presets.count))
                undoManager.registerUndo(withTarget: UndoBox.shared) { [model] _ in
                    MainActor.assumeIsolated {
                        model.presets.removeAll { $0.id == preset.id }
                        registerRestore(preset, at: index)
                    }
                }
                undoManager.setActionName("Delete Preset")
            }
        }
        undoManager.setActionName("Delete Preset")
    }

    var body: some View {
        let jobID = model.renameJobID
        let stopRenaming: @MainActor () -> Void = {
            if let jobID { onStop(jobID) }
        }
        VStack(spacing: 0) {
            RenameStepsSection(model: model, move: model.moveStep, onSubmit: rename)

            Divider()
            RenamePreviewSection(model: model)

            WindowFooter(command: .rename) {
                if model.isRenaming {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Renaming…")
                        Button("Stop", action: stopRenaming)
                    }
                } else {
                    if let failure = model.failure {
                        FailureNote(failure)
                    }
                    if model.showPendingSpinner {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Updating preview…")
                        }
                    } else if model.failure == nil {
                        // Red only for a real problem: before any step is filled in, "0 of 2" is just
                        // the starting state.
                        Text(model.summary).foregroundStyle(model.hasValidPreview || !model.stepsEdited ? Color.secondaryText : Color.dangerText)
                    }
                }
            } buttons: {
                Button("Cancel", role: .cancel) {
                    cancelPendingRename()
                    onCancel()
                }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isRenaming)
                Button("Rename", action: rename)
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .accessibilityIdentifier("rename-apply")
                    .disabled(model.planForRename == nil)
            }
        }
        .frame(minWidth: 680, minHeight: 520)
        .onAppear { model.undoManager = undoManager }
        // The window's gone (after asking), so its unfinished preset name goes too.
        .onDisappear {
            cancelPendingRename()
            NamePopover.clearDraft(model.presetDraftKey)
        }
        // Stop Renaming is always there, dimmed unless a rename runs; the rest dims while one does.
        .windowMenu("Rename", (model.isRenaming ? WindowMenu.dimmed(renameMenu) : renameMenu) + [
            .divider("stop"),
            // A retry must replace the previous menu action even if the enabled state never redraws.
            WindowMenu.Item(id: "stop-\(jobID?.uuidString ?? "idle")", title: "Stop Renaming",
                            key: ".", enabled: jobID != nil, action: stopRenaming),
        ])
        .toolbar {
            ToolbarItemGroup {
                presetsMenu
                addStepMenu
            }
        }
    }

    /// One of the current step's pickers as a submenu of checked choices.
    private func stepOption<Value: Hashable>(_ name: String, kinds: [EditableRule.Kind], _ values: [Value],
                                             _ key: WritableKeyPath<EditableRule, Value>, title: KeyPath<Value, String>) -> WindowMenu.Item {
        func applicableStepIndex() -> Int? {
            model.currentStepIndex.flatMap { kinds.contains(model.rules[$0].kind) ? $0 : nil }
        }

        let index = applicableStepIndex()
        return .menu(name, enabled: index != nil, values.map { value in
            WindowMenu.Item(id: "\(name)-\(value)", title: value[keyPath: title],
                            checked: index.map { model.rules[$0][keyPath: key] == value } ?? false,
                            action: {
                                // The registrar can retain this action when a focus change leaves the menu equal.
                                guard !model.isRenaming, let index = applicableStepIndex() else { return }
                                model.rules[index][keyPath: key] = value
                            })
        })
    }

    private func rename() {
        guard !model.isRenaming, pendingRename == nil else { return }
        if !model.flushPendingTextEdits(), let plan = model.planForRename {
            onRename(plan)
            return
        }
        pendingRename = Task {
            // A cancelled wait was already cleared, and a newer one may be waiting now.
            defer { if !Task.isCancelled { pendingRename = nil } }
            guard let plan = await model.planAfterFlushingEdits(), !Task.isCancelled else { return }
            onRename(plan)
        }
    }

    private func cancelPendingRename() {
        pendingRename?.cancel()
        pendingRename = nil
    }

    private var renameMenu: [WindowMenu.Item] {
        [
            .menu("Add Step", EditableRule.Kind.allCases.map { kind in
                .button(kind.title) { model.addStep(kind) }
            }),
            // The current step's kind picker.
            .menu("Change Step To", enabled: model.currentStepIndex != nil, EditableRule.Kind.allCases.map { kind in
                .toggle(kind.title, isOn: model.currentStepIndex.map { model.rules[$0].kind == kind } ?? false) {
                    if let index = model.currentStepIndex {
                        model.flushPendingTextEdits()
                        model.rules[index].kind = kind
                    }
                }
            }),
            // The current step's own pickers (Position, Case, Date), dimmed for steps without them.
            stepOption("Position", kinds: [.insert, .remove, .sequence], RenamePosition.allCases, \.position, title: \.title),
            stepOption("Case", kinds: [.changeCase], TextCase.allCases, \.textCase, title: \.title),
            stepOption("Date From", kinds: [.date], DateSource.allCases, \.dateSource, title: \.title),
            .button("Move Step Up", key: .upArrow, modifiers: [.command, .option],
                    enabled: (model.currentStepIndex ?? 0) > 0) { model.moveCurrentStep(by: -1) },
            .button("Move Step Down", key: .downArrow, modifiers: [.command, .option],
                    enabled: model.currentStepIndex.map { $0 < model.rules.count - 1 } ?? false) { model.moveCurrentStep(by: 1) },
            .button("Remove Step", enabled: !model.rules.isEmpty) { model.removeCurrentStep() },
            .button("Step Options…", enabled: model.currentStepIndex.map { RenameModel.hasOptions(model.rules[$0].kind) } ?? false) {
                if let index = model.currentStepIndex { model.optionsRequest = model.rules[index].id }
            },
            .divider("steps"),
            // One submenu level each, rather than Delete Preset inside Presets.
            .menu("Use Preset", enabled: !model.presets.isEmpty,
                  model.presets.map { preset in .button(preset.name) { model.apply(preset: preset) } }),
            .button("Save Steps as Preset…", enabled: !model.rules.isEmpty) {
                model.flushPendingTextEdits()
                showingSavePreset = true
            },
            .menu("Delete Preset", enabled: !model.presets.isEmpty, model.presets.map { preset in
                .button(preset.name) { deletePreset(preset) }
            }),
            .divider("go"),
            .button("Rename", key: .return, enabled: model.planForRename != nil) { rename() },
        ]
    }

    private var presetsMenu: some View {
        // The same three parts with or without saved presets, dimmed when they don't apply.
        Menu("Presets") {
            if model.presets.isEmpty {
                Button("No Saved Presets") {}.disabled(true)
            } else {
                ForEach(model.presets) { preset in
                    Button(preset.name) { model.apply(preset: preset) }
                }
            }
            Divider()
            Button("Save Steps as Preset…") {
                model.flushPendingTextEdits()
                showingSavePreset = true
            }
                .disabled(model.rules.isEmpty)
            Menu("Delete Preset") {
                ForEach(model.presets) { preset in
                    Button(preset.name) { deletePreset(preset) }
                }
            }
            .disabled(model.presets.isEmpty)
        }
        // Naming a preset is ordinary input, so it's a popover by the Presets button, not an alert.
        .popover(isPresented: $showingSavePreset, arrowEdge: .bottom) {
            NamePopover(title: "Save Steps as Preset", label: "Preset name:", example: "e.g. Photos by date",
                        note: "Use Preset in the Rename menu brings these steps back.",
                        existing: model.presets.map(\.name), existingNote: { "Replaces the preset called “\($0)”." },
                        draftKey: model.presetDraftKey) { name in
                // Replacing a preset can be undone (the old steps come back) and redone.
                let replaced = model.presets.first(where: { $0.name == name })
                model.savePreset(named: name)
                if let replaced, let saved = model.presets.first(where: { $0.name == name }) {
                    registerSwap(name, back: replaced, forward: saved)
                } else if let saved = model.presets.first(where: { $0.name == name }) {
                    registerSaved(saved)
                }
                showingSavePreset = false
            } cancel: {
                showingSavePreset = false
            }
        }
        .disabled(model.isRenaming)
    }

    private var addStepMenu: some View {
        Menu {
            ForEach(EditableRule.Kind.allCases) { kind in
                Button(kind.title) { model.addStep(kind) }
            }
        } label: {
            Label("Add Step", systemImage: "plus")
        }
        .labelStyle(.titleAndIcon)
        .disabled(model.isRenaming)
    }
}

/// Observes only `model.rules`, `model.isRenaming`, and `model.optionsRequest` so preview
/// completions never re-evaluate the step editors.
private struct RenameStepsSection: View {
    @Bindable var model: RenameModel
    let move: @MainActor (UUID, Int) -> Void
    let onSubmit: @MainActor () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach($model.rules) { $rule in
                    stepRow(for: $rule)
                }
                if model.rules.isEmpty {
                    Text("Add a step to start.").foregroundStyle(Color.secondaryText).padding()
                }
            }
            .padding(14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rename steps")
        // The steps can't change while the rename they describe is running.
        .disabled(model.isRenaming)
        // Hug the steps and scroll past four.
        .frame(height: min(CGFloat(max(model.rules.count, 1)) * 74 + 20, 316))
    }

    private func stepRow(for rule: Binding<EditableRule>) -> some View {
        let id = rule.wrappedValue.id
        let index = model.rules.firstIndex(where: { $0.id == id }) ?? 0
        return StepRow(number: index + 1, rule: rule, model: model, focusOnAppear: index == 0,
                       select: { if model.selectedStep != id { model.selectedStep = id } },
                       canMoveUp: index > 0,
                       canMoveDown: index < model.rules.count - 1,
                       move: { offset in move(id, offset) },
                       remove: { model.removeStep(id) },
                       onSubmit: onSubmit,
                       optionsRequested: model.optionsRequest == id,
                       optionsShown: { model.optionsRequest = nil })
    }
}

/// Observes only `model.previewGeneration` and `model.previewRows` (never `model.rules`), so
/// typing in a step never touches the preview table until a new preview finishes.
private struct RenamePreviewSection: View {
    let model: RenameModel

    var body: some View {
        RenamePreviewTable(rows: model.previewRows,
                           generation: model.previewGeneration,
                           textScale: AppModel.current?.textScale ?? 1)
            .frame(minHeight: 160)
    }
}

/// Fast AppKit outline view for the rename preview: reuses cells and computes attributed diffs
/// lazily only for visible rows.
private struct RenamePreviewTable: NSViewRepresentable {
    let rows: [RenamePreviewRow]
    let generation: Int
    let textScale: CGFloat

    private static let originalID = NSUserInterfaceItemIdentifier("original")
    private static let newNameID = NSUserInterfaceItemIdentifier("newName")

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor

        let outline = NSOutlineView()
        outline.headerView = NSTableHeaderView()
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsEmptySelection = true
        outline.allowsMultipleSelection = false
        outline.selectionHighlightStyle = .none
        outline.indentationPerLevel = 0
        outline.intercellSpacing = NSSize(width: 8, height: 2)
        outline.setAccessibilityIdentifier("rename-preview")
        outline.setAccessibilityLabel("Preview of the new names")

        let originalColumn = NSTableColumn(identifier: Self.originalID)
        originalColumn.title = "Original"
        originalColumn.minWidth = 140
        originalColumn.width = 320
        originalColumn.resizingMask = [.autoresizingMask, .userResizingMask]

        let newNameColumn = NSTableColumn(identifier: Self.newNameID)
        newNameColumn.title = "New Name"
        newNameColumn.minWidth = 140
        newNameColumn.width = 320
        newNameColumn.resizingMask = [.autoresizingMask, .userResizingMask]

        outline.addTableColumn(originalColumn)
        outline.addTableColumn(newNameColumn)
        outline.outlineTableColumn = nil

        let coordinator = context.coordinator
        coordinator.updateScale(textScale, on: outline)
        coordinator.rows = rows
        coordinator.generation = generation
        outline.dataSource = coordinator
        outline.delegate = coordinator
        scrollView.documentView = outline
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let outline = scrollView.documentView as? NSOutlineView else { return }
        let coordinator = context.coordinator
        guard coordinator.generation != generation || coordinator.textScale != textScale else { return }
        if coordinator.textScale != textScale {
            coordinator.updateScale(textScale, on: outline)
        }
        coordinator.rows = rows
        coordinator.generation = generation
        outline.reloadData()
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var rows: [RenamePreviewRow] = []
        var generation = -1
        var textScale: CGFloat = 0
        var font: NSFont = NSFont.preferredFont(forTextStyle: .body)
        var boldFont: NSFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)

        func updateScale(_ scale: CGFloat, on outline: NSOutlineView) {
            textScale = scale
            let size = NSFont.preferredFont(forTextStyle: .body).pointSize * scale
            font = NSFont.systemFont(ofSize: size, weight: .regular)
            boldFont = NSFont.systemFont(ofSize: size, weight: .semibold)
            outline.rowHeight = max(22, ceil(size * 1.45) + 4)
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            item == nil ? rows.count : 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            rows[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            false
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            false
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let row = item as? RenamePreviewRow, let identifier = tableColumn?.identifier else { return nil }
            let names = row.attributedNames(scale: textScale, font: font, boldFont: boldFont)
            if identifier == RenamePreviewTable.originalID {
                let cell = (outlineView.makeView(withIdentifier: identifier, owner: nil) as? RenameTextCellView)
                    ?? RenameTextCellView(identifier: identifier)
                cell.label.attributedStringValue = names.old
                return cell
            }
            let cell = (outlineView.makeView(withIdentifier: identifier, owner: nil) as? RenameNewNameCellView)
                ?? RenameNewNameCellView(identifier: identifier)
            cell.configure(newName: names.new, issue: row.item.issue)
            return cell
        }
    }
}

private final class RenameTextCellView: NSTableCellView {
    let label: NSTextField

    init(identifier: NSUserInterfaceItemIdentifier) {
        label = NSTextField(labelWithString: "")
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class RenameNewNameCellView: NSTableCellView {
    private let warningIcon: NSImageView
    private let label: NSTextField

    init(identifier: NSUserInterfaceItemIdentifier) {
        warningIcon = NSImageView()
        label = NSTextField(labelWithString: "")
        super.init(frame: .zero)
        self.identifier = identifier

        warningIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        warningIcon.contentTintColor = RenamePreviewRow.dangerColor
        warningIcon.setAccessibilityRole(.image)
        warningIcon.setContentHuggingPriority(.required, for: .horizontal)
        warningIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [warningIcon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        textField = label
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(newName: NSAttributedString, issue: RenameIssue?) {
        label.attributedStringValue = newName
        if let issue {
            let description = issue.description
            warningIcon.isHidden = false
            warningIcon.setAccessibilityElement(true)
            warningIcon.setAccessibilityLabel(description)
            warningIcon.toolTip = description
            toolTip = description
        } else {
            warningIcon.isHidden = true
            warningIcon.setAccessibilityElement(false)
            warningIcon.setAccessibilityLabel(nil)
            warningIcon.toolTip = nil
            toolTip = nil
        }
    }
}

/// Both table columns share the same lazily formatted names for each preview row.
@MainActor
final class RenamePreviewRow: Identifiable {
    fileprivate static let dangerColor = NSColor(Color.dangerText)
    private static let successColor = NSColor(Color.successText)

    let item: RenamePlan.Item
    nonisolated var id: Int { item.id }
    private var cachedScale: CGFloat?
    private var cachedAttributed: (old: NSAttributedString, new: NSAttributedString)?

    nonisolated init(_ item: RenamePlan.Item) { self.item = item }

    func attributedNames(scale: CGFloat, font: NSFont, boldFont: NSFont) -> (old: NSAttributedString, new: NSAttributedString) {
        if cachedScale == scale, let cachedAttributed { return cachedAttributed }
        let result = Self.diff(item, font: font, boldFont: boldFont)
        cachedScale = scale
        cachedAttributed = result
        return result
    }

    /// The old and new names with the part that changes marked: struck through in red in the
    /// old name, green in the new one. Only the middle differs; the shared start and end don’t.
    private static func diff(_ item: RenamePlan.Item, font: NSFont, boldFont: NSFont) -> (old: NSAttributedString, new: NSAttributedString) {
        let old = item.source.lastPathComponent
        let new = item.newName
        let baseAttributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        guard old != new, item.issue == nil else {
            let newColor: NSColor = item.issue != nil ? dangerColor : (item.isChange ? .labelColor : .readableSecondary)
            return (NSAttributedString(string: old, attributes: baseAttributes),
                    NSAttributedString(string: new, attributes: [.font: font, .foregroundColor: newColor]))
        }
        let oldChars = Array(old), newChars = Array(new)
        var prefix = 0
        while prefix < min(oldChars.count, newChars.count), oldChars[prefix] == newChars[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(oldChars.count, newChars.count) - prefix,
              oldChars[oldChars.count - 1 - suffix] == newChars[newChars.count - 1 - suffix] { suffix += 1 }
        func mark(_ chars: [Character], removed: Bool) -> NSAttributedString {
            let result = NSMutableAttributedString(string: String(chars[..<prefix]), attributes: baseAttributes)
            let middleAttributes: [NSAttributedString.Key: Any] = removed
                ? [.font: font, .foregroundColor: dangerColor, .strikethroughStyle: NSUnderlineStyle.single.rawValue]
                : [.font: boldFont, .foregroundColor: successColor]
            result.append(NSAttributedString(string: String(chars[prefix..<(chars.count - suffix)]), attributes: middleAttributes))
            result.append(NSAttributedString(string: String(chars[(chars.count - suffix)...]), attributes: baseAttributes))
            return result
        }
        return (mark(oldChars, removed: true), mark(newChars, removed: false))
    }
}

/// Native AppKit text field that keeps drafts off SwiftUI state while typing and commits
/// once typing pauses (380 ms) or immediately on end-editing, Return, or model flush.
private struct DebouncedTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let identifier: String
    let label: String
    var help: String?
    var focusOnAppear = false
    let model: RenameModel
    let onFocus: () -> Void
    let onCommit: (String) -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> DebouncedNSTextField {
        let field = DebouncedNSTextField()
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.delegate = context.coordinator
        field.stringValue = text
        field.isEnabled = context.environment.isEnabled
        field.focusOnWindow = focusOnAppear
        let coordinator = context.coordinator
        field.onFocus = { [weak coordinator] in coordinator?.parent.onFocus() }
        coordinator.register(with: model)
        applyConfiguration(to: field, coordinator: coordinator)
        return field
    }

    func updateNSView(_ field: DebouncedNSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.register(with: model)
        applyConfiguration(to: field, coordinator: coordinator)
        let isEnabled = context.environment.isEnabled
        if field.isEnabled != isEnabled {
            field.isEnabled = isEnabled
        }
        if text != coordinator.lastCommittedText {
            coordinator.cancelPending()
            coordinator.lastCommittedText = text
            if field.stringValue != text {
                field.stringValue = text
            }
        }
    }

    static func dismantleNSView(_ nsView: DebouncedNSTextField, coordinator: Coordinator) {
        coordinator.unregister()
    }

    private func applyConfiguration(to field: DebouncedNSTextField, coordinator: Coordinator) {
        if coordinator.lastPlaceholder != placeholder {
            coordinator.lastPlaceholder = placeholder
            field.placeholderString = placeholder
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                .foregroundColor: NSColor.readableSecondary,
                .font: field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            ])
        }
        if coordinator.lastIdentifier != identifier {
            coordinator.lastIdentifier = identifier
            field.setAccessibilityIdentifier(identifier)
        }
        if coordinator.lastLabel != label {
            coordinator.lastLabel = label
            field.setAccessibilityLabel(label)
        }
        if coordinator.lastHelp != help {
            coordinator.lastHelp = help
            field.toolTip = help
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DebouncedTextField
        var lastCommittedText: String
        var lastPlaceholder = ""
        var lastIdentifier = ""
        var lastLabel = ""
        var lastHelp: String?
        private weak var registeredModel: RenameModel?
        private var debounceTask: Task<Void, Never>?
        private var pendingText: String?

        init(parent: DebouncedTextField) {
            self.parent = parent
            lastCommittedText = parent.text
        }

        func register(with model: RenameModel) {
            guard registeredModel !== model else { return }
            unregister()
            registeredModel = model
            model.registerTextFlusher(id: ObjectIdentifier(self)) { [weak self] in
                self?.flush() ?? false
            }
        }

        func unregister() {
            cancelPending()
            registeredModel?.unregisterTextFlusher(id: ObjectIdentifier(self))
            registeredModel = nil
        }

        func cancelPending() {
            debounceTask?.cancel()
            debounceTask = nil
            pendingText = nil
        }

        @discardableResult
        func flush() -> Bool {
            debounceTask?.cancel()
            debounceTask = nil
            guard let text = pendingText else { return false }
            pendingText = nil
            guard text != lastCommittedText else { return false }
            lastCommittedText = text
            parent.onCommit(text)
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            pendingText = field.stringValue
            debounceTask?.cancel()
            debounceTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(380)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            _ = flush()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                _ = flush()
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

private final class DebouncedNSTextField: NSTextField {
    var onFocus: (@MainActor () -> Void)?
    var focusOnWindow = false
    private var didFocusOnWindow = false

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }

    override func invalidateIntrinsicContentSize() {
        // Single-line field scrolls horizontally; typing never changes its layout size.
        guard currentEditor() == nil else { return }
        super.invalidateIntrinsicContentSize()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusOnWindow, !didFocusOnWindow, let window else { return }
        didFocusOnWindow = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            if let editor = self.currentEditor(), window.firstResponder === editor { return }
            window.makeFirstResponder(self)
        }
    }
}

/// One step, read as a sentence: "Replace text [ren-] with [done-]", with its less common
/// options summarised underneath and set in a popover.
private struct StepRow: View {
    let number: Int
    @Binding var rule: EditableRule
    let model: RenameModel
    /// The first step’s text field takes focus when the window opens, ready to type.
    let focusOnAppear: Bool
    /// Makes this the step the Rename menu acts on.
    let select: () -> Void
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let remove: () -> Void
    let onSubmit: @MainActor () -> Void
    /// Rename ▸ Step Options… chose this step.
    let optionsRequested: Bool
    let optionsShown: () -> Void
    @State private var showingOptions = false
    /// The Start field's text, so something that isn't a number can be pointed out, not dropped.
    @State private var startText: String?
    /// Cached regex pattern validity, updated only when `rule.find` or `rule.kind` changes.
    @State private var invalidRegexPattern = false
    private var startInvalid: Bool { startText.map { (Int($0.trimmingCharacters(in: .whitespaces)) ?? -1) < 0 } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number)").font(.callout.monospacedDigit()).foregroundStyle(Color.secondaryText).frame(width: 16)
                Picker("Step", selection: Binding(get: { rule.kind }, set: { newKind in
                    guard rule.kind != newKind else { return }
                    model.flushPendingTextEdits()
                    rule.kind = newKind
                })) {
                    ForEach(EditableRule.Kind.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .accessibilityLabel("Step \(number)")
                .fixedSize()
                fields
                Spacer(minLength: 0)
                Menu {
                    Button("Move Up") { move(-1) }.disabled(!canMoveUp)
                    Button("Move Down") { move(1) }.disabled(!canMoveDown)
                    Divider()
                    Button("Remove Step", action: remove)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("Move or remove this step")
                .fixedSize()
                .accessibilityLabel("Move or remove step \(number)")
                Button(action: remove) { Image(systemName: "minus.circle").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.secondaryText)
                    .help("Remove this step")
                    .accessibilityLabel("Remove step \(number)")
            }
            if rule.kind == .sequence, startInvalid {
                Label("Start must be a whole number, such as 1 or 100.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Color.dangerText)
                    .padding(.leading, 24)
            }
            // A pattern that can't be used says so here, beside its field.
            if invalidRegexPattern {
                Label("This isn’t a valid pattern. Check for an unmatched bracket or parenthesis, or a stray backslash.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Color.dangerText)
                    .padding(.leading, 24)
            }
            if let summary = optionsSummary {
                HStack(spacing: 6) {
                    Text(summary).font(.callout).foregroundStyle(Color.secondaryText)
                    Button("Options") { showingOptions = true }
                        .accessibilityLabel("Options for step \(number)")
                        .buttonStyle(.link)
                        .font(.callout)
                        .popover(isPresented: $showingOptions, arrowEdge: .bottom) { options.padding(14) }
                }
                .padding(.leading, 24)
            }
        }
        .padding(10)
        .cardBackground()
        .onChange(of: rule.find, initial: true) { updateRegexValidity() }
        .onChange(of: rule.kind) { updateRegexValidity() }
        .onChange(of: optionsRequested, initial: true) {
            guard optionsRequested else { return }
            showingOptions = true
            optionsShown()
        }
    }

    private func updateRegexValidity() {
        invalidRegexPattern = rule.kind == .regex && !rule.find.isEmpty && (try? NSRegularExpression(pattern: rule.find)) == nil
    }

    @ViewBuilder private var fields: some View {
        switch rule.kind {
        case .replace, .regex:
            Text(rule.kind == .regex ? "Pattern" : "Find").foregroundStyle(Color.secondaryText)
            DebouncedTextField(
                text: rule.find,
                placeholder: rule.kind == .regex ? "Pattern" : "Find",
                identifier: "rule-find",
                label: rule.kind == .regex ? "Pattern for step \(number)" : "Find for step \(number)",
                focusOnAppear: focusOnAppear,
                model: model,
                onFocus: select,
                onCommit: { [model, id = rule.id] text in
                    model.commitTextEdit(for: id, keyPath: \.find, value: text)
                },
                onSubmit: onSubmit
            )
            .frame(minWidth: 90)
            Text("with").foregroundStyle(Color.secondaryText)
            // Left empty, the match is removed: the prompt reads "with Nothing".
            DebouncedTextField(
                text: rule.replacement,
                placeholder: "Nothing",
                identifier: "rule-replacement",
                label: "Replace with, step \(number); empty removes the match",
                help: rule.kind == .regex ? "Leave empty to remove the match; $1, $2 … put back the pattern’s groups"
                                          : "Leave empty to remove what Find matches",
                model: model,
                onFocus: select,
                onCommit: { [model, id = rule.id] text in
                    model.commitTextEdit(for: id, keyPath: \.replacement, value: text)
                },
                onSubmit: onSubmit
            )
            .frame(minWidth: 90)
        case .insert:
            Text("Insert").foregroundStyle(Color.secondaryText)
            TextField("Text", text: $rule.text, prompt: .hint("Text")).frame(minWidth: 120).accessibilityLabel("Text to insert, step \(number)")
            Text("at the").foregroundStyle(Color.secondaryText)
            positionPicker
        case .remove:
            Stepper("\(rule.count) character\(rule.count == 1 ? "" : "s")", value: $rule.count, in: 1...255).fixedSize()
                .accessibilityLabel("Characters to remove, step \(number)")
                .accessibilityValue("\(rule.count)")
            Text("from the").foregroundStyle(Color.secondaryText)
            positionPicker
        case .changeCase:
            Text("to").foregroundStyle(Color.secondaryText)
            Picker("Case", selection: $rule.textCase) {
                ForEach(TextCase.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
            .accessibilityLabel("Case, step \(number)")
        case .trim:
            Text("Removes spaces at the ends and collapses repeated spaces.").foregroundStyle(Color.secondaryText)
        case .sequence:
            Text("Start").foregroundStyle(Color.secondaryText)
            TextField("Start", text: Binding(get: { startText ?? String(rule.start) }, set: { text in
                startText = text
                if let value = Int(text.trimmingCharacters(in: .whitespaces)), value >= 0 { rule.start = value }
            }), prompt: .hint("1")).frame(width: 52).accessibilityLabel("Start number, step \(number)")
            Text("Digits").foregroundStyle(Color.secondaryText)
            Stepper("\(rule.padding)", value: $rule.padding, in: 1...8).fixedSize()
                .accessibilityLabel("Digits, step \(number)")
                .accessibilityValue("\(rule.padding)")
            Text("at the").foregroundStyle(Color.secondaryText)
            positionPicker
        case .date:
            Picker("Date", selection: $rule.dateSource) {
                ForEach(DateSource.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
            .accessibilityLabel("Date, step \(number)")
            Text("in the format").foregroundStyle(Color.secondaryText)
            TextField("Format", text: $rule.dateFormat, prompt: .hint("Format")).frame(width: 110).accessibilityLabel("Date format, step \(number)")
                .help("A date pattern such as yyyy-MM-dd or yyyyMMdd_HHmm")
            Text("at the").foregroundStyle(Color.secondaryText)
            positionPicker
        case .setExtension:
            Text("New extension").foregroundStyle(Color.secondaryText)
            TextField("Extension", text: $rule.newExtension, prompt: .hint("Extension")).frame(minWidth: 120).accessibilityLabel("New extension, step \(number)")
            Text("Leave empty to remove it.").font(.caption).foregroundStyle(Color.secondaryText)
        }
    }

    /// The options that don’t fit the sentence, as one line; nil when a step has none.
    private var optionsSummary: String? {
        let target = switch rule.target {
        case .name: "in the name"
        case .fileExtension: "in the extension"
        case .both: "in the name and extension"
        }
        let matching = rule.caseSensitive ? "matching case" : "ignoring case"
        switch rule.kind {
        case .replace:
            let occurrence = switch rule.occurrence {
            case .all: "All occurrences"
            case .first: "First occurrence"
            case .last: "Last occurrence"
            }
            return [occurrence, target, matching].joined(separator: " · ")
        case .regex: return [target.prefix(1).uppercased() + target.dropFirst(), matching].joined(separator: " · ")
        case .changeCase: return target.prefix(1).uppercased() + target.dropFirst()
        case .sequence: return "Counting by \(rule.step) · separated by “\(rule.separator)”"
        case .date: return "Separated by “\(rule.separator)”"
        default: return nil
        }
    }

    @ViewBuilder private var options: some View {
        Form {
            switch rule.kind {
            case .replace, .regex, .changeCase:
                if rule.kind == .replace {
                    Picker("Replace", selection: $rule.occurrence) {
                        ForEach(Occurrence.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Picker("Apply to", selection: $rule.target) {
                    ForEach(RenameTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if rule.kind != .changeCase {
                    Toggle("Match case", isOn: $rule.caseSensitive)
                }
            case .sequence:
                Stepper("Count by \(rule.step)", value: $rule.step, in: 1...1000)
                TextField("Separator", text: $rule.separator, prompt: .hint("Separator"))
            case .date:
                TextField("Separator", text: $rule.separator, prompt: .hint("Separator"))
            default:
                EmptyView()
            }
        }
        .frame(width: 260)
    }

    private var positionPicker: some View {
        Picker("Position", selection: $rule.position) {
            ForEach(RenamePosition.allCases, id: \.self) { Text($0.title.lowercased()).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).tint(.accentFill).fixedSize()
        .accessibilityLabel("Position, step \(number)")
    }
}

