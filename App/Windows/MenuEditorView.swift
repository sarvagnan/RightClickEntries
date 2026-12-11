import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI
import UniformTypeIdentifiers
import os

@MainActor @Observable
final class MenuEditorModel {
    /// Whether the editor is wide enough to show the menu preview beside the rule.
    var previewFits = true
    /// What the preview shows: Finder's menu for these items, in this kind of menu. Set from
    /// the preview's controls and from View ▸ Preview Selection / Preview Menu.
    /// Both are kept between launches, like the editor's other state.
    var previewSamples: [URL] = (UserDefaults.standard.stringArray(forKey: "previewSamples") ?? ["/Users/Shared/photo.jpg"])
        .map { URL(filePath: $0, directoryHint: $0.hasSuffix("/") ? .isDirectory : .notDirectory) } {
        didSet { UserDefaults.standard.set(previewSamples.map { $0.path(percentEncoded: false) }, forKey: "previewSamples") }
    }
    var previewKind = (UserDefaults.standard.object(forKey: "previewKind") as? Int).flatMap(MenuKind.init(rawValue:)) ?? .items {
        didSet { UserDefaults.standard.set(previewKind.rawValue, forKey: "previewKind") }
    }

    static let builtInSamples = ["/Users/Shared/photo.jpg", "/Users/Shared/notes.txt", "/Users/Shared/report.pdf",
                                 "/Users/Shared/archive.zip", "/Users/Shared/Folder/", "/Applications/Safari.app/"]

    func previewSample(_ path: String) {
        previewSamples = [URL(filePath: path, directoryHint: path.hasSuffix("/") ? .isDirectory : .notDirectory)]
    }

    func setPreviewSamples(_ urls: [URL]) {
        previewSamples = urls.map { url in
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return URL(filePath: url.path(percentEncoded: false), directoryHint: isFolder ? .isDirectory : .notDirectory)
        }
    }

    func choosePreviewFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Preview"
        panel.message = "Choose files or folders to see the menu Finder would show for them."
        guard panel.runModal() == .OK else { return }
        setPreviewSamples(panel.urls)
    }

    var layout: MenuLayout {
        didSet {
            guard layout != oldValue else { return }
            registerUndo(of: oldValue)
            if editingText {
                scheduleSave()
            } else {
                save()
            }
        }
    }
    /// The last layout sent to the preview, including edits that couldn't be saved.
    @ObservationIgnored private var previewLayout: MenuLayout
    /// Bumped only when `previewLayout` changes, so preview invalidation stays narrow.
    private var previewVersion = 0
    @ObservationIgnored private var editingText = false
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    /// Latest uncommitted rule-name text while typing, kept off `@Observable` so keystrokes
    /// never invalidate the editor, sidebar, preview, or menu bar.
    @ObservationIgnored private var pendingNameDraft: (id: MenuRule.ID, name: String)?
    @ObservationIgnored private var cachedPreview: (key: PreviewCacheKey, snapshot: PreviewSnapshot)?
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.MenuLayoutSave", qos: .utility)
    @ObservationIgnored private let saveState = OSAllocatedUnfairLock(initialState: SaveState())
    @ObservationIgnored private var saveGeneration = 0

    struct PreviewSnapshot: Equatable {
        enum Line: Equatable { case item(String, String?, submenu: Bool), separator }

        let lines: [Line]
        let matching: [String]
    }

    private struct PreviewCacheKey: Equatable {
        let layoutVersion: Int
        let contextRevision: Int
        let kind: MenuKind
        let samples: [URL]
    }

    private struct SaveState: Sendable {
        var pending: (layout: MenuLayout, generation: Int)?
        var lastError: String?
    }

    /// The selected rule, restored at the next launch.
    var selection: MenuRule.ID? {
        didSet {
            if selection != oldValue {
                flushPendingNameDraft()
                selectedItem = nil
            }
            UserDefaults.standard.set(selection?.uuidString, forKey: "selectedRule")
        }
    }
    /// The item selected in the rule’s item list, for the Rule menu’s item commands.
    var selectedItem: LayoutEntry.ID? {
        didSet { UserDefaults.standard.set(selectedItem?.uuidString, forKey: "selectedItem") }
    }

    /// How far each rule's editor was scrolled, kept between launches so it comes back
    /// where it was.
    let scrollOffsets: ScrollOffsets
    private(set) var error: String?
    @ObservationIgnored private let publisher: ConfigPublisher

    /// The main window’s undo manager, so Edit ▸ Undo reverses editor changes.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var actionName: String?

    /// A sheet or prompt the Rule menu asked the editor to show.
    enum Request: Equatable {
        case addCommand, addApp, addSubmenu, editSubmenu
    }

    var request: Request?

    /// The Edit Submenu sheet's list while it's open; the Rule menu's item commands act on it then.
    var submenuSheet: SubmenuSheet?

    /// Set by New Rule so the new rule's name field takes focus, ready to type.
    var pendingNameFocus = false

    init(publisher: ConfigPublisher, savedLayout: MenuLayout, scrollOffsets: ScrollOffsets) {
        self.publisher = publisher
        self.scrollOffsets = scrollOffsets
        layout = savedLayout
        previewLayout = savedLayout
        let saved = UserDefaults.standard.string(forKey: "selectedRule").flatMap(UUID.init(uuidString:))
        selection = layout.rules.contains { $0.id == saved } ? saved : layout.rules.first?.id
        let item = UserDefaults.standard.string(forKey: "selectedItem").flatMap(UUID.init(uuidString:))
        if layout.rules.contains(where: { $0.entries.contains { $0.id == item } }) { selectedItem = item }
    }

    var selectedIndex: Int? { layout.rules.firstIndex { $0.id == selection } }

    var selectedRule: MenuRule? { selectedIndex.map { layout.rules[$0] } }

    var selectedEntryIndex: Int? {
        guard let rule = selectedIndex, let item = selectedItem else { return nil }
        return layout.rules[rule].entries.firstIndex { $0.id == item }
    }

    var selectedEntry: LayoutEntry? {
        guard let rule = selectedIndex, let index = selectedEntryIndex else { return nil }
        return layout.rules[rule].entries[index]
    }

    /// Makes a change that Edit ▸ Undo names `name`.
    func perform(_ name: String, _ change: () -> Void) {
        actionName = name
        change()
        actionName = nil
    }

    private func registerUndo(of old: MenuLayout) {
        guard let undoManager else { return }
        let selection = selection
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.layout = old
                if model.layout.rules.contains(where: { $0.id == selection }) { model.selection = selection }
            }
        }
        if !undoManager.isUndoing, !undoManager.isRedoing {
            undoManager.setActionName(actionName ?? "Change to Finder Menu")
        }
    }

    // MARK: Items in the selected rule

    func addItem(_ item: LayoutItem) {
        guard let rule = selectedIndex else { return }
        let entry = LayoutEntry(item)
        perform("Add \(title(of: item))") { layout.rules[rule].entries.append(entry) }
        selectedItem = entry.id
    }

    func editSubmenu(_ id: LayoutEntry.ID, in ruleID: MenuRule.ID, title: String, items: [LayoutItem]) {
        guard let rule = layout.rules.firstIndex(where: { $0.id == ruleID }),
              let index = layout.rules[rule].entries.firstIndex(where: { $0.id == id }),
              case .submenu = layout.rules[rule].entries[index].item else { return }
        perform("Edit Submenu") { layout.rules[rule].entries[index].item = .submenu(title: title, items: items) }
    }

    func canMoveSelectedItem(by offset: Int) -> Bool {
        guard let rule = selectedIndex, let index = selectedEntryIndex else { return false }
        return layout.rules[rule].entries.indices.contains(index + offset)
    }

    func moveSelectedItem(by offset: Int) {
        guard canMoveSelectedItem(by: offset), let rule = selectedIndex, let index = selectedEntryIndex else { return }
        perform(offset < 0 ? "Move Item Up" : "Move Item Down") {
            layout.rules[rule].entries.swapAt(index, index + offset)
        }
    }

    func removeSelectedItem() {
        guard let rule = selectedIndex, let index = selectedEntryIndex else { return }
        let entries = layout.rules[rule].entries
        perform("Remove \(title(of: entries[index].item))") { layout.rules[rule].entries.remove(at: index) }
        let rest = layout.rules[rule].entries
        selectedItem = rest.indices.contains(index) ? rest[index].id : rest.last?.id
    }

    func toggleSelectedIcon() {
        guard let rule = selectedIndex, let index = selectedEntryIndex else { return }
        let hidden = layout.rules[rule].entries[index].hideIcon
        perform(hidden ? "Show Icon" : "Hide Icon") { layout.rules[rule].entries[index].hideIcon.toggle() }
    }

    func addCondition(_ field: ConditionField) {
        guard let rule = selectedIndex else { return }
        perform("Add Condition") { layout.rules[rule].visibility.conditions.append(field.defaultCondition) }
    }

    func canMoveSelectedRule(by offset: Int) -> Bool {
        guard let index = selectedIndex else { return false }
        return layout.rules.indices.contains(index + offset)
    }

    /// Earlier rules' items come first in Finder's menu.
    func moveSelectedRule(by offset: Int) {
        selection.map { moveRule($0, by: offset) }
    }

    /// Moves the rule with `id`, without changing the selection (a right-clicked rule).
    func moveRule(_ id: MenuRule.ID, by offset: Int) {
        flushPendingNameDraft()
        guard let index = layout.rules.firstIndex(where: { $0.id == id }),
              layout.rules.indices.contains(index + offset) else { return }
        perform(offset < 0 ? "Move Rule Up" : "Move Rule Down") { layout.rules.swapAt(index, index + offset) }
    }

    /// Rule ▸ Change Condition: what a condition tests (its row's first picker).
    func changeCondition(at index: Int, to field: ConditionField) {
        guard let rule = selectedIndex, layout.rules[rule].visibility.conditions.indices.contains(index),
              ConditionField(layout.rules[rule].visibility.conditions[index]) != field else { return }
        perform("Change Condition") { layout.rules[rule].visibility.conditions[index] = field.defaultCondition }
    }

    func removeCondition(at index: Int) {
        guard let rule = selectedIndex, layout.rules[rule].visibility.conditions.indices.contains(index) else { return }
        perform("Remove Condition") { layout.rules[rule].visibility.conditions.remove(at: index) }
    }

    /// Rule ▸ Match Conditions: whether all or any of the rule's conditions must hold.
    func setSelectedMatch(_ match: VisibilityRule.Match) {
        guard let rule = selectedIndex, layout.rules[rule].visibility.match != match else { return }
        perform("Match \(match == .all ? "All" : "Any") Conditions") { layout.rules[rule].visibility.match = match }
    }

    func toggleSelectedRule() {
        flushPendingNameDraft()
        guard let rule = selectedIndex else { return }
        let on = layout.rules[rule].enabled
        perform(on ? "Turn Rule Off" : "Turn Rule On") { layout.rules[rule].enabled.toggle() }
    }

    func saveAgain() { save() }

    /// Records the in-progress rule name without triggering `@Observable` updates.
    func stageRuleName(_ name: String, for id: MenuRule.ID) {
        pendingNameDraft = (id, name)
    }

    func clearPendingRuleName(for id: MenuRule.ID) {
        if pendingNameDraft?.id == id { pendingNameDraft = nil }
    }

    /// Commits a staged rule name once typing pauses, finishes, or loses focus.
    func commitPendingRuleName(for id: MenuRule.ID) {
        guard let draft = pendingNameDraft, draft.id == id else { return }
        pendingNameDraft = nil
        commitRuleName(draft.name, for: id)
    }

    /// Flushes any staged rule-name edit before structural changes, rule switches, or closing.
    func flushPendingNameDraft() {
        guard let draft = pendingNameDraft else { return }
        pendingNameDraft = nil
        commitRuleName(draft.name, for: draft.id)
    }

    private func commitRuleName(_ name: String, for id: MenuRule.ID) {
        guard let index = layout.rules.firstIndex(where: { $0.id == id }),
              layout.rules[index].name != name else { return }
        perform("Rename Rule") { layout.rules[index].name = name }
    }

    /// Keep text bindings and Undo current while saving and updating the preview after a pause.
    func editText(_ change: () -> Void) {
        editingText = true
        defer { editingText = false }
        change()
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func flushPendingSave() {
        flushPendingNameDraft()
        if pendingSave != nil {
            pendingSave?.cancel()
            pendingSave = nil
            if previewLayout != layout {
                previewLayout = layout
                previewVersion += 1
            }
            let current = layout
            publisher.publish(current)
            saveGeneration += 1
            let generation = saveGeneration
            saveState.withLock { $0.pending = (current, generation) }
        }
        let state = saveState
        saveQueue.sync { _ = Self.drainSave(state) }
        let lastError = saveState.withLock { $0.lastError }
        if error != lastError { error = lastError }
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        if previewLayout != layout {
            previewLayout = layout
            previewVersion += 1
        }
        let current = layout
        publisher.publish(current)
        saveGeneration += 1
        let generation = saveGeneration
        saveState.withLock { $0.pending = (current, generation) }
        let state = saveState
        saveQueue.async { [weak self] in
            guard let result = Self.drainSave(state) else { return }
            Task { @MainActor in
                guard let self, self.saveGeneration == result.generation else { return }
                if self.error != result.error { self.error = result.error }
            }
        }
    }

    private nonisolated static func drainSave(_ state: OSAllocatedUnfairLock<SaveState>) -> (generation: Int, error: String?)? {
        guard let next = state.withLock({ state -> (layout: MenuLayout, generation: Int)? in
            let item = state.pending
            state.pending = nil
            return item
        }) else { return nil }
        let saveError: String?
        do {
            try next.layout.save()
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
        state.withLock { $0.lastError = saveError }
        return (next.generation, saveError)
    }

    func addRule() {
        flushPendingNameDraft()
        var rule = MenuRule(name: "New Rule", visibility: .init(conditions: [.fileExtension(["txt"])]), entries: [])
        rule.enabled = false
        perform("New Rule") { layout.rules.append(rule) }
        selection = rule.id
        pendingNameFocus = true
    }

    func duplicate(_ id: MenuRule.ID) {
        flushPendingNameDraft()
        guard let index = layout.rules.firstIndex(where: { $0.id == id }) else { return }
        var copy = layout.rules[index]
        copy.id = UUID()
        copy.name += " Copy"
        copy.entries = copy.entries.map { LayoutEntry($0.item, hideIcon: $0.hideIcon) }
        perform("Duplicate Rule") { layout.rules.insert(copy, at: index + 1) }
        selection = copy.id
    }

    func remove(_ id: MenuRule.ID) {
        flushPendingNameDraft()
        perform("Delete Rule") { layout.rules.removeAll { $0.id == id } }
        if selection == id { selection = layout.rules.first?.id }
    }

    func reset() {
        flushPendingNameDraft()
        perform("Reset Finder Menu") { layout = .standard }
        selection = layout.rules.first?.id
    }

    /// Cached per publish (the menu bar reads it on every rebuild; making it reads folders and
    /// asks Launch Services for installed apps). Publishing follows Scripts and Templates changes.
    var context: MenuContext {
        _ = publisher.contextRevision
        return publisher.currentContext()
    }

    var previewConfig: MenuConfig {
        _ = previewVersion
        _ = publisher.contextRevision
        return publisher.compiledConfig(for: previewLayout)
    }

    /// Cached preview lines and matching rule names, invalidated only when the previewed layout,
    /// context, sample files, or menu kind changes.
    func previewSnapshot() -> PreviewSnapshot {
        let key = PreviewCacheKey(layoutVersion: previewVersion, contextRevision: publisher.contextRevision,
                                  kind: previewKind, samples: previewSamples)
        if let cachedPreview, cachedPreview.key == key { return cachedPreview.snapshot }
        let config = publisher.compiledConfig(for: previewLayout)
        let matching = config.matchingGroups(for: previewKind, selection: previewSamples)
        let selection = previewKind == .items || previewKind == .toolbar ? previewSamples : []
        let lines: [PreviewSnapshot.Line] = config.visibleTree(for: previewKind, selection: selection).map { node in
            switch node {
            case let .entry(_, entry): .item(entry.title, entry.symbolName, submenu: false)
            case let .submenu(title, symbol, _): .item(title, symbol, submenu: true)
            case .separator: .separator
            }
        }
        let snapshot = PreviewSnapshot(lines: lines, matching: matching)
        cachedPreview = (key, snapshot)
        return snapshot
    }
}

/// Finder Menu: rules on the left, the selected rule in the middle, and a preview of the
/// menu Finder would show on the right.
struct MenuEditorView: View {
    @Bindable var model: MenuEditorModel
    /// View ▸ Show/Hide Menu Preview.
    var showsPreview = true
    @Environment(\.undoManager) private var undoManager
    /// A clicked rule, highlighted before its editor is built.
    @State private var pendingRule: PendingSelection<MenuRule.ID?>?

    var body: some View {
        HStack(spacing: 0) {
            rulesList.frame(width: 210)
            Divider()
            Group {
                if let index = model.selectedIndex {
                    RuleEditor(rule: $model.layout.rules[index], scripts: model.context.scripts, model: model)
                } else {
                    EmptyState("No Rule Selected", systemImage: "filemenu.and.selection",
                                           description: Text("Rules choose which RightClickEntries items show in Finder’s menu, and for which files."))
                }
            }
            .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            // The preview needs room beside the editor; in a narrow window it steps aside.
            if showsPreview, model.previewFits {
                Divider()
                MenuPreview(model: model)
                    .frame(width: 260)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 880 } action: { model.previewFits = $0 }
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { model.undoManager = undoManager }
    }

    private var rulesList: some View {
        ScrollViewReader { proxy in
        List(selection: $model.selection.highlightingFirst($pendingRule)) {
            ForEach(Array($model.layout.rules.enumerated()), id: \.element.id) { index, $rule in
                HStack(spacing: 10) {
                    Toggle("Enabled", isOn: $rule.enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .accessibilityLabel("Use the rule \(rule.name) in Finder’s menu")
                        .accessibilityIdentifier("rule-enabled-\(index)")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rule.name).font(.content()).foregroundStyle(rule.enabled ? Color.primary : Color.secondaryText)
                        Text(Self.summary(rule)).font(.caption).rowSecondaryText().lineLimit(2)
                    }
                }
                .padding(.vertical, 3)
                .tag(rule.id)
                .contextMenu {
                    // On the right-clicked rule, leaving the selection where it was.
                    Button("Move Up") { model.moveRule(rule.id, by: -1) }
                    .disabled(index == 0)
                    Button("Move Down") { model.moveRule(rule.id, by: 1) }
                    .disabled(index == model.layout.rules.count - 1)
                    Divider()
                    Button("Duplicate") { model.duplicate(rule.id) }
                    Button("Delete") { model.remove(rule.id) }
                }
            }
            .onMove { model.layout.rules.move(fromOffsets: $0, toOffset: $1) }
        }
        .onDeleteCommand { model.selection.map(model.remove) }
        // The restored rule is in view when the window opens.
        // Back where it was left, or else with the restored rule in view.
        .restoringScroll(using: model.scrollOffsets, for: .rules) {
            if let selection = model.selection { proxy.scrollTo(selection, anchor: .center) }
        }
        .accessibilityLabel("Rules")
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                if let error = model.error {
                    Text("Couldn’t save the menu: \(error) Your changes are still here.").foregroundStyle(Color.dangerText)
                    Button("Try Saving Again") { model.saveAgain() }
                }
                Text("Earlier rules come first in Finder’s menu. Drag to reorder, or use Rule ▸ Move Rule Up.").foregroundStyle(Color.secondaryText)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    static func summary(_ rule: MenuRule) -> String {
        let when = rule.visibility.conditions.isEmpty ? "Always"
            : rule.visibility.conditions.map(\.title).joined(separator: rule.visibility.match == .all ? " and " : " or ")
        let count = rule.entries.filter { $0.item != .separator }.count
        return "\(when) · \(count) item\(count == 1 ? "" : "s")"
    }
}

// MARK: Rule editor

private struct RuleEditor: View {
    @Binding var rule: MenuRule
    let scripts: [Script]
    @Bindable var model: MenuEditorModel

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Rule name").font(.caption).foregroundStyle(Color.secondaryText)
                    // The switch lines up with the field, not with the caption and field together.
                    HStack(spacing: 12) {
                        RuleNameField(ruleID: rule.id, committedName: rule.name, model: model)
                        Toggle("Rule is on", isOn: $rule.enabled).toggleStyle(.switch).labelsHidden()
                            .accessibilityLabel("Use this rule in Finder’s menu")
                            .accessibilityIdentifier("rule-editor-enabled")
                            .help(rule.enabled ? "This rule is on" : "This rule is off")
                    }
                }
            }
            Section {
                if rule.visibility.conditions.count > 1 {
                    HStack(spacing: 6) {
                        Picker("Match", selection: $rule.visibility.match) {
                            Text("all").tag(VisibilityRule.Match.all)
                            Text("any").tag(VisibilityRule.Match.any)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Text("of these are true:")
                    }
                }
                ForEach(rule.visibility.conditions.indices, id: \.self) { index in
                    ConditionRow(condition: $rule.visibility.conditions[index], number: index + 1, editText: model.editText) {
                        rule.visibility.conditions.remove(at: index)
                    }
                }
                Menu {
                    ForEach(ConditionField.allCases, id: \.self) { field in
                        Button(field.rawValue) { model.addCondition(field) }
                    }
                } label: {
                    Label("Add Condition", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } header: {
                Text("Show these items when")
            } footer: {
                if rule.visibility.conditions.isEmpty {
                    Text("No conditions: these items always show.").foregroundStyle(Color.secondaryText)
                }
            }
            Section {
                // One form row holding the whole list: the grouped form pads each of its own
                // rows to about 49 pt, so items stacked inside one row keep a list's rhythm.
                VStack(spacing: 0) {
                    RuleItemsList(entries: rule.entries, scripts: scripts, ruleID: rule.id, model: model)
                        .equatable()
                }
            } header: {
                HStack {
                    Text("Items")
                    Spacer()
                    AddItemMenu(scripts: scripts, request: $model.request) { model.addItem($0) }
                }
            }
        }
        .formStyle(.grouped)
        // Back where it was: the saved scroll position, or else the selected item in view.
        .restoringScroll(using: model.scrollOffsets, for: .rule(rule.id)) {
            if let item = model.selectedItem { proxy.scrollTo(item, anchor: .center) }
        }
        }
    }
}

/// Edits a rule's name in a native `NSTextField` and commits back to `MenuEditorModel` after a
/// short pause, on Return, on focus loss, or before structural actions — keeping typing free of
/// SwiftUI state updates and `Form` layout passes.
private struct RuleNameField: View {
    let ruleID: MenuRule.ID
    let committedName: String
    @Bindable var model: MenuEditorModel

    var body: some View {
        RuleNameTextField(
            ruleID: ruleID,
            committedName: committedName,
            scale: AppModel.current?.textScale ?? 1,
            pendingNameFocus: model.pendingNameFocus,
            model: model
        )
    }
}

private final class RuleNameNSTextField: NSTextField {
    private var cachedHeight: CGFloat?

    override var font: NSFont? {
        didSet {
            guard font != oldValue else { return }
            cachedHeight = nil
            super.invalidateIntrinsicContentSize()
        }
    }

    var singleLineHeight: CGFloat {
        if let cachedHeight { return cachedHeight }
        let height = super.intrinsicContentSize.height
        cachedHeight = height
        return height
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: singleLineHeight)
    }

    override func invalidateIntrinsicContentSize() {
        // Single-line field fills available width and only changes height when its font changes.
        // Skipping intrinsic-size invalidation on keystrokes avoids SwiftUI Form relayouts.
    }
}

private struct RuleNameTextField: NSViewRepresentable {
    let ruleID: MenuRule.ID
    let committedName: String
    let scale: CGFloat
    let pendingNameFocus: Bool
    let model: MenuEditorModel

    func makeCoordinator() -> Coordinator {
        Coordinator(ruleID: ruleID, committedName: committedName, scale: scale, model: model)
    }

    func makeNSView(context: Context) -> RuleNameNSTextField {
        let field = RuleNameNSTextField()
        field.placeholderString = "Rule name"
        field.bezelStyle = .roundedBezel
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        field.font = NSFont.content(scale: scale)
        field.stringValue = committedName
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier("rule-name")
        field.setAccessibilityLabel("Rule name")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        context.coordinator.textField = field
        if pendingNameFocus {
            context.coordinator.scheduleFocus(on: field)
        }
        return field
    }

    func updateNSView(_ field: RuleNameNSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        coordinator.textField = field

        if coordinator.lastTextScale != scale {
            coordinator.lastTextScale = scale
            field.font = NSFont.content(scale: scale)
        }

        if ruleID != coordinator.ruleID {
            coordinator.isUpdating = true
            defer { coordinator.isUpdating = false }
            coordinator.cancelDebounce()
            coordinator.cancelFocus()
            model.flushPendingNameDraft()
            if field.currentEditor() != nil {
                field.abortEditing()
            }
            coordinator.ruleID = ruleID
            coordinator.lastCommittedName = committedName
            field.stringValue = committedName
        } else if committedName != coordinator.lastCommittedName {
            if field.currentEditor() == nil {
                coordinator.isUpdating = true
                defer { coordinator.isUpdating = false }
                coordinator.cancelDebounce()
                model.clearPendingRuleName(for: ruleID)
                coordinator.lastCommittedName = committedName
                field.stringValue = committedName
            } else if field.stringValue == committedName {
                coordinator.cancelDebounce()
                coordinator.lastCommittedName = committedName
            }
        }

        if pendingNameFocus {
            coordinator.scheduleFocus(on: field)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RuleNameNSTextField, context: Context) -> CGSize? {
        let height = nsView.singleLineHeight
        guard let width = proposal.width else {
            return CGSize(width: 200, height: height)
        }
        guard width.isFinite else { return nil }
        return CGSize(width: max(width, 60), height: height)
    }

    static func dismantleNSView(_ nsView: RuleNameNSTextField, coordinator: Coordinator) {
        coordinator.cancelDebounce()
        coordinator.cancelFocus()
        coordinator.model.flushPendingNameDraft()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var ruleID: MenuRule.ID
        var lastCommittedName: String
        var lastTextScale: CGFloat
        var model: MenuEditorModel
        weak var textField: NSTextField?
        var isUpdating = false
        private var commitTask: Task<Void, Never>?
        private var focusTask: Task<Void, Never>?

        init(ruleID: MenuRule.ID, committedName: String, scale: CGFloat, model: MenuEditorModel) {
            self.ruleID = ruleID
            lastCommittedName = committedName
            lastTextScale = scale
            self.model = model
        }

        func cancelDebounce() {
            commitTask?.cancel()
            commitTask = nil
        }

        func cancelFocus() {
            focusTask?.cancel()
            focusTask = nil
        }

        func scheduleFocus(on field: NSTextField) {
            guard focusTask == nil else { return }
            let targetRuleID = ruleID
            focusTask = Task { @MainActor [weak self, weak field] in
                defer { self?.focusTask = nil }
                guard let self, let field else { return }
                if field.window == nil {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !Task.isCancelled, self.ruleID == targetRuleID, self.model.pendingNameFocus else { return }
                self.model.pendingNameFocus = false
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.selectText(nil)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !isUpdating, let field = notification.object as? NSTextField else { return }
            let text = field.stringValue
            if text == lastCommittedName {
                cancelDebounce()
                model.clearPendingRuleName(for: ruleID)
                return
            }
            model.stageRuleName(text, for: ruleID)
            let targetRuleID = ruleID
            commitTask?.cancel()
            commitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self else { return }
                self.commitPending(for: targetRuleID)
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard !isUpdating, let field = notification.object as? NSTextField else { return }
            commitNow(field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                commitNow(field: field)
                field.window?.makeFirstResponder(nil)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                isUpdating = true
                defer { isUpdating = false }
                cancelDebounce()
                model.clearPendingRuleName(for: ruleID)
                field.abortEditing()
                field.stringValue = lastCommittedName
                field.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }

        private func commitNow(field: NSTextField) {
            cancelDebounce()
            let text = field.stringValue
            lastCommittedName = text
            model.stageRuleName(text, for: ruleID)
            model.commitPendingRuleName(for: ruleID)
        }

        private func commitPending(for targetRuleID: MenuRule.ID) {
            commitTask = nil
            if let field = textField, targetRuleID == ruleID {
                let text = field.stringValue
                lastCommittedName = text
                model.stageRuleName(text, for: targetRuleID)
            }
            model.commitPendingRuleName(for: targetRuleID)
        }
    }
}

/// Equatable wrapper so `RuleEditor` redraws caused only by `rule.name` or conditions skip
/// re-evaluating `ItemList` and all of its `ItemRow`s.
private struct RuleItemsList: View, Equatable {
    let entries: [LayoutEntry]
    let scripts: [Script]
    let ruleID: MenuRule.ID
    @Bindable var model: MenuEditorModel

    nonisolated static func == (lhs: RuleItemsList, rhs: RuleItemsList) -> Bool {
        lhs.entries == rhs.entries && lhs.scripts == rhs.scripts && lhs.ruleID == rhs.ruleID
    }

    var body: some View {
        ItemList(entries: entries, scripts: scripts, selection: $model.selectedItem, model: model, ruleID: ruleID) { mutation in
            guard let index = model.layout.rules.firstIndex(where: { $0.id == ruleID }) else { return [] }
            mutation(&model.layout.rules[index].entries)
            return model.layout.rules[index].entries
        }
    }
}

// MARK: Conditions

/// What a condition tests, for the first pop-up in its sentence.
enum ConditionField: String, CaseIterable {
    case fileExtension = "Extension"
    case fileType = "File Type"
    case kind = "Kind"
    case name = "Name"
    case count = "Number Selected"
    case menu = "Menu"

    init(_ condition: Condition) {
        switch condition {
        case .kind: self = .kind
        case .fileExtension: self = .fileExtension
        case .conformsTo: self = .fileType
        case .nameContains, .nameBeginsWith, .nameEndsWith, .nameMatches: self = .name
        case .count: self = .count
        case .menu: self = .menu
        }
    }

    var defaultCondition: Condition {
        switch self {
        case .kind: .kind(.file)
        case .fileExtension: .fileExtension(["jpg"])
        case .fileType: .conformsTo(UTType.image.identifier)
        case .name: .nameContains("")
        case .count: .count(min: 1, max: nil)
        case .menu: .menu([.items])
        }
    }
}

/// How a name condition compares.
private enum NameTest: String, CaseIterable {
    case contains = "contains", begins = "begins with", ends = "ends with", regex = "matches regex"

    func make(_ text: String) -> Condition {
        switch self {
        case .contains: .nameContains(text)
        case .begins: .nameBeginsWith(text)
        case .ends: .nameEndsWith(text)
        case .regex: .nameMatches(regex: text)
        }
    }

    static func split(_ condition: Condition) -> (NameTest, String)? {
        switch condition {
        case let .nameContains(text): (.contains, text)
        case let .nameBeginsWith(text): (.begins, text)
        case let .nameEndsWith(text): (.ends, text)
        case let .nameMatches(regex): (.regex, regex)
        default: nil
        }
    }
}

/// One condition as a sentence: [Extension] is any of [jpg, png].
private struct ConditionRow: View {
    @Binding var condition: Condition
    /// Its place in the rule, so each row's controls are told apart ("condition 2").
    var number = 1
    let editText: (() -> Void) -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row
            // A condition that can't match what was meant says so under it, rather than silently
            // matching nothing (or only items without an extension).
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Color.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var problem: String? {
        switch condition {
        case let .nameMatches(pattern) where !pattern.isEmpty && (try? NSRegularExpression(pattern: pattern)) == nil:
            "This isn’t a valid pattern, so the rule would never match. Check for an unmatched bracket or parenthesis, or a stray backslash."
        case let .fileExtension(list) where list.allSatisfy(\.isEmpty):
            "No extensions yet, so this matches only items without one. Type extensions such as jpg, png."
        case let .menu(kinds) where kinds.isEmpty:
            "No menu chosen, so the rule would never match. Choose at least one."
        default:
            nil
        }
    }

    private var row: some View {
        HStack(spacing: 6) {
            Picker("Test", selection: Binding(get: { ConditionField(condition) },
                                              set: { if $0 != ConditionField(condition) { condition = $0.defaultCondition } })) {
                ForEach(ConditionField.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().accessibilityLabel("Test, condition \(number)")
            .fixedSize()
            value
            Spacer(minLength: 4)
            Button(action: remove) { Image(systemName: "minus.circle").frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.secondaryText)
                .help("Remove this condition")
                .accessibilityLabel("Remove condition \(number)")
        }
    }

    @ViewBuilder private var value: some View {
        switch condition {
        case let .kind(kind):
            Text("is")
            Picker("Kind", selection: Binding(get: { kind }, set: { condition = .kind($0) })) {
                ForEach(ItemKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().accessibilityLabel("Kind, condition \(number)").fixedSize()
        case let .fileExtension(list):
            let extensionText = Binding(get: { list.joined(separator: ", ") }, set: { text in
                let extensions = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                editText { condition = .fileExtension(extensions) }
            })
            Text("is any of")
            TextField("Extensions", text: extensionText, prompt: .hint("jpg, png"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Extensions, condition \(number)")
                .returnFinishesEditing()
        case let .conformsTo(identifier):
            Text("is")
            Picker("Type", selection: Binding(get: { identifier }, set: { condition = .conformsTo($0) })) {
                ForEach(Self.commonTypes, id: \.identifier) { Text($0.localizedDescription ?? $0.identifier).tag($0.identifier) }
                if !Self.commonTypes.contains(where: { $0.identifier == identifier }) { Text(identifier).tag(identifier) }
            }
            .labelsHidden().accessibilityLabel("Type, condition \(number)").fixedSize()
        case .nameContains, .nameBeginsWith, .nameEndsWith, .nameMatches:
            if let (test, text) = NameTest.split(condition) {
                Picker("Comparison", selection: Binding(get: { test }, set: { condition = $0.make(text) })) {
                    ForEach(NameTest.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().accessibilityLabel("Comparison, condition \(number)").fixedSize()
                TextField("Text", text: Binding(get: { text }, set: { value in
                    editText { condition = test.make(value) }
                }), prompt: .hint("Text"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Name text, condition \(number)")
                    .returnFinishesEditing()
            }
        case let .count(min, max):
            Text("is at least")
            Stepper("\(min)", value: Binding(get: { min }, set: { condition = .count(min: $0, max: max) }), in: 0...999).fixedSize()
                .accessibilityLabel("Item count is at least")
                .accessibilityValue("\(min)")
            Toggle("and at most", isOn: Binding(get: { max != nil }, set: { condition = .count(min: min, max: $0 ? Swift.max(min, 1) : nil) }))
                .toggleStyle(.checkbox).fixedSize()
            if let max {
                Stepper("\(max)", value: Binding(get: { max }, set: { condition = .count(min: min, max: $0) }), in: min...999).fixedSize()
                    .accessibilityLabel("Item count is at most")
                    .accessibilityValue("\(max)")
            }
        case let .menu(kinds):
            Text("is")
            ForEach(MenuKind.allCases, id: \.self) { kind in
                Chip(title: kind.title, isOn: Binding(get: { kinds.contains(kind) },
                                                      set: { on in condition = .menu(on ? kinds.union([kind]) : kinds.subtracting([kind])) }))
                    .accessibilityLabel("Menu is \(kind.title)")
            }
        }
    }

    static let commonTypes: [UTType] = [.image, .movie, .audio, .pdf, .text, .sourceCode, .archive, .spreadsheet,
                                         .presentation, .folder, .application, .data]
}

// MARK: Items

/// Adds a command, app, script, submenu or separator to a list of items.
private struct AddItemMenu: View {
    let scripts: [Script]
    /// Set by the Rule menu to open the command picker, app chooser or submenu prompt.
    @Binding var request: MenuEditorModel.Request?
    /// Submenus go one level deep, as in Finder’s own menus.
    var allowsSubmenus = true
    let add: (LayoutItem) -> Void
    @State private var pickingCommand = false
    @State private var askingSubmenuTitle = false

    var body: some View {
        Menu {
            Button("Command…") { pickingCommand = true }
            Button("App…") { chooseApp() }
            Menu("Script") {
                if scripts.isEmpty { Text("No scripts in the Scripts folder") }
                ForEach(scripts, id: \.url) { script in
                    Button(script.title) { add(.script(path: script.url.path(percentEncoded: false))) }
                }
            }
            if allowsSubmenus {
                Button("Submenu…") { askingSubmenuTitle = true }
            }
            Button("Separator") { add(.separator) }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("add-item")
        .onChange(of: request) {
            switch request {
            case .addCommand: pickingCommand = true
            case .addApp: chooseApp()
            case .addSubmenu: askingSubmenuTitle = true
            case .editSubmenu, nil: return
            }
            request = nil
        }
        // Inside the Edit Submenu sheet the picker is a popover, so sheets never stack; and
        // commands that are submenus themselves aren't offered there, so menus stay one level deep.
        .sheet(isPresented: Binding(get: { pickingCommand && allowsSubmenus }, set: { pickingCommand = $0 })) {
            CommandPicker { add(.builtIn($0)) }
        }
        .popover(isPresented: Binding(get: { pickingCommand && !allowsSubmenus }, set: { pickingCommand = $0 }), arrowEdge: .bottom) {
            CommandPicker(excludesSubmenus: true) { add(.builtIn($0)) }
        }
        // Naming the submenu is ordinary input, so it's a popover by the Add button, not an alert.
        .popover(isPresented: $askingSubmenuTitle, arrowEdge: .bottom) {
            NamePopover(title: "Add Submenu", label: "Submenu title:", example: "e.g. More Tools",
                        note: "Add commands to it with Edit Submenu… in the Rule menu.", actionTitle: "Add") { title in
                add(.submenu(title: title, items: []))
                askingSubmenuTitle = false
            } cancel: {
                askingSubmenuTitle = false
            }
        }
    }

    private func chooseApp() {
        Task { if let app = await ConfigPublisher.chooseApp(prompt: "Add") { add(.app(app)) } }
    }
}

/// Every built-in command with what it does, searchable. Double-click or Add to add one.
private struct CommandPicker: View {
    /// Leaves out commands that are submenus themselves (for use inside a submenu).
    var excludesSubmenus = false
    let onAdd: (BuiltIn) -> Void
    @Environment(\.dismiss) private var dismiss
    /// Kept where Edit ▸ Find ▸ Clear Search can clear it; emptied each time the picker opens.
    @AppStorage("commandPickerSearch") private var search = ""
    @State private var selection: BuiltIn?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add Command").font(.headline)
                Spacer()
                // A visible label, since the prompt disappears once something is typed.
                Text("Search").foregroundStyle(Color.secondaryText)
                TextField("Search", text: $search, prompt: .hint("Command name or what it does")).textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Search commands")
            }
            .padding(14)
            List(selection: $selection) {
                ForEach(matching, id: \.self) { command in
                    HStack(spacing: 10) {
                        SymbolTile(symbol: command.symbol, color: command.tint, size: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(command.title)
                            Text(command.info.summary).font(.caption).foregroundStyle(Color.secondaryText)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(command)
                    .accessibilityIdentifier("command-\(command.rawValue)")
                }
            }
            .accessibilityLabel("Commands")
            .contextMenu(forSelectionType: BuiltIn.self) { _ in } primaryAction: { picked in
                if let command = picked.first { add(command) }
            }
            .overlay {
                if matching.isEmpty {
                    EmptyState("No Matches", systemImage: "magnifyingglass",
                               description: Text("No command mentions “\(search)”. Try another word, or clear the search.")) {
                        Button("Clear Search") { search = "" }
                    }
                }
            }
            Divider()
            HStack {
                Text(matching.isEmpty ? "No commands to add" : "Double-click to add").font(.callout).foregroundStyle(Color.secondaryText)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { selection.map(add) }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(selection == nil)
                    .accessibilityIdentifier("add-command")
            }
            .padding(14)
        }
        .frame(width: 520, height: 520)
        .onAppear { search = "" }
    }

    private var matching: [BuiltIn] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let offered = BuiltIn.allCases.filter { !excludesSubmenus || !$0.title.hasSuffix("▸") }
        guard !query.isEmpty else { return offered }
        return offered.filter { $0.plainTitle.localizedCaseInsensitiveContains(query) || $0.info.summary.localizedCaseInsensitiveContains(query) }
    }

    private func add(_ command: BuiltIn) {
        onAdd(command)
        dismiss()
    }
}

private struct ItemList: View {
    let entries: [LayoutEntry]
    let scripts: [Script]
    /// The selected item; arrows move it, Delete removes it, and the Rule menu acts on it.
    @Binding var selection: LayoutEntry.ID?
    /// The editor model, for named undo; nil inside the submenu sheet.
    let model: MenuEditorModel?
    var ruleID: MenuRule.ID? = nil
    let mutate: ((inout [LayoutEntry]) -> Void) -> [LayoutEntry]
    @State private var editingSubmenu: LayoutEntry.ID?
    @FocusState private var focused: LayoutEntry.ID?
    @State private var typeSelect = TypeSelect()
    /// The item being dragged, and the row it's over, for the insertion line.
    @State private var dragging: LayoutEntry.ID?
    @State private var dropTarget: LayoutEntry.ID?

    var body: some View {
        if entries.isEmpty {
            Text("No items yet. Use Add to put commands, apps or scripts here.").foregroundStyle(Color.secondaryText)
        }
        ForEach(entries) { entry in
            ItemRow(entry: entry,
                    isSelected: selection == entry.id,
                    // The accent only while the list has keyboard focus, like a system list.
                    emphasized: focused != nil,
                    editSubmenu: { editingSubmenu = entry.id },
                    move: { move(entry.id, by: $0) },
                    // Items in a submenu keep no icon setting, so the sheet doesn't offer it.
                    toggleIcon: model == nil ? nil : { toggleIcon(entry.id) },
                    remove: { remove(entry.id) })
                .equatable()
                // About 30 pt a row, a list's rhythm, with a hairline between rows.
                .padding(.vertical, 1)
                .overlay(alignment: .bottom) {
                    if entry.id != entries.last?.id { Divider().padding(.leading, 34) }
                }
                .focusable()
                .focused($focused, equals: entry.id)
                .onTapGesture { select(entry.id) }
                .onMoveCommand { direction in
                    guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
                    let next = direction == .up ? index - 1 : direction == .down ? index + 1 : index
                    if entries.indices.contains(next) { select(entries[next].id) }
                }
                .onDeleteCommand { remove(entry.id) }
                .onKeyPress(characters: .alphanumerics) { press in
                    guard let index = typeSelect.match(press.characters, in: entries.map { title(of: $0.item) }) else { return .ignored }
                    select(entries[index].id)
                    return .handled
                }
                .onKeyPress(.return) {
                    guard case .submenu = entry.item else { return .ignored }
                    editingSubmenu = entry.id
                    return .handled
                }
                .draggable(entry.id.uuidString) {
                    Label(title(of: entry.item), systemImage: "line.3.horizontal")
                        .padding(6)
                        .onAppear { dragging = entry.id }
                }
                .dropDestination(for: String.self) { ids, _ in
                    defer { dragging = nil; dropTarget = nil }
                    guard let id = ids.first.flatMap(UUID.init(uuidString:)) else { return false }
                    guard let placed = drop(id, onto: entry.id) else { return false }
                    select(placed)  // the moved item is the selection, as after Move Item Up/Down
                    return true
                } isTargeted: { over in
                    if over { dropTarget = entry.id } else if dropTarget == entry.id { dropTarget = nil }
                }
                // Where the item will land: above the row, or below it when moving an item down.
                .overlay(alignment: insertionEdge(at: entry.id)) {
                    if dropTarget == entry.id, dragging != entry.id {
                        Capsule().fill(Color.accentColor).frame(height: 3).padding(.horizontal, 4)
                            .offset(y: insertionEdge(at: entry.id) == .top ? -2 : 2)
                            .accessibilityHidden(true)
                    }
                }
        }
        .onChange(of: focused) { if let focused { selection = focused } }
        // Rule ▸ Edit Submenu… opens the selected submenu's sheet.
        .onChange(of: model?.request) {
            guard model?.request == .editSubmenu, let selection else { return }
            model?.request = nil
            if case .submenu = entries.first(where: { $0.id == selection })?.item { editingSubmenu = selection }
        }
        .sheet(item: Binding(get: { editingSubmenu.map(SubmenuID.init) }, set: { editingSubmenu = $0?.id })) { submenu in
            if case let .submenu(title, items) = entries.first(where: { $0.id == submenu.id })?.item {
                SubmenuEditor(title: title, items: items, editor: model, scripts: scripts, cancel: { editingSubmenu = nil }) { newTitle, newItems in
                    defer { editingSubmenu = nil }
                    if let model, let ruleID {
                        model.editSubmenu(submenu.id, in: ruleID, title: newTitle, items: newItems)
                    } else {
                        _ = mutate { list in
                            guard let index = list.firstIndex(where: { $0.id == submenu.id }),
                                  case .submenu = list[index].item else { return }
                            list[index].item = .submenu(title: newTitle, items: newItems)
                        }
                    }
                }
            }
        }
    }

    private struct SubmenuID: Identifiable { let id: LayoutEntry.ID }

    /// A moved item lands after a row below it and before a row above it.
    private func insertionEdge(at target: LayoutEntry.ID) -> Alignment {
        guard let dragging,
              let from = entries.firstIndex(where: { $0.id == dragging }),
              let to = entries.firstIndex(where: { $0.id == target }), from < to else { return .top }
        return .bottom
    }

    private func select(_ id: LayoutEntry.ID) {
        selection = id
        focused = id
    }

    /// Named for Edit ▸ Undo when this is the rule’s own list.
    private func change(_ name: String, _ body: () -> Void) {
        if let model { model.perform(name, body) } else { body() }
    }

    private func move(_ id: LayoutEntry.ID, by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries.indices.contains(index + offset) else { return }
        change(offset < 0 ? "Move Item Up" : "Move Item Down") {
            _ = mutate { list in
                guard let current = list.firstIndex(where: { $0.id == id }),
                      list.indices.contains(current + offset) else { return }
                list.swapAt(current, current + offset)
            }
        }
    }

    private func toggleIcon(_ id: LayoutEntry.ID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        change(entries[index].hideIcon ? "Show Icon" : "Hide Icon") {
            _ = mutate { list in
                guard let current = list.firstIndex(where: { $0.id == id }) else { return }
                list[current].hideIcon.toggle()
            }
        }
    }

    private func remove(_ id: LayoutEntry.ID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var updated: [LayoutEntry] = []
        change("Remove \(title(of: entries[index].item))") {
            updated = mutate { list in
                guard let current = list.firstIndex(where: { $0.id == id }) else { return }
                list.remove(at: current)
            }
        }
        if selection == id { selection = updated.indices.contains(index) ? updated[index].id : updated.last?.id }
    }

    /// Moves the dragged item to where `target` is. Returns the moved item.
    private func drop(_ id: LayoutEntry.ID, onto target: LayoutEntry.ID) -> LayoutEntry.ID? {
        guard id != target, entries.contains(where: { $0.id == id }),
              entries.contains(where: { $0.id == target }) else { return nil }
        change("Move Item") {
            _ = mutate { list in
                guard let from = list.firstIndex(where: { $0.id == id }),
                      let to = list.firstIndex(where: { $0.id == target }) else { return }
                let entry = list.remove(at: from)
                list.insert(entry, at: to)
            }
        }
        return id
    }
}

private struct ItemRow: View, Equatable {
    let entry: LayoutEntry
    let isSelected: Bool
    let emphasized: Bool
    let editSubmenu: () -> Void
    let move: (Int) -> Void
    let toggleIcon: (() -> Void)?
    let remove: () -> Void
    @State private var explaining = false

    nonisolated static func == (lhs: ItemRow, rhs: ItemRow) -> Bool {
        lhs.entry == rhs.entry
            && lhs.isSelected == rhs.isSelected
            && lhs.emphasized == rhs.emphasized
    }

    var body: some View {
        HStack(spacing: 8) {
            // The drag handle in the secondary colour: a cue people act on, so it keeps 3:1.
            Image(systemName: "line.3.horizontal").foregroundStyle(Color.secondaryText).accessibilityHidden(true)
            if entry.item == .separator {
                VStack { Divider() }
                Text("Separator").font(.caption).foregroundStyle(Color.secondaryText)
            } else {
                Image(systemName: symbol)
                    .frame(width: 18)
                    .foregroundStyle(entry.hideIcon ? .tertiary : .secondary)
                    .accessibilityHidden(true)
                Text(title(of: entry.item)).font(.content())
                if entry.hideIcon {
                    Image(systemName: "eye.slash")
                        .foregroundStyle(Color.secondaryText)
                        .help("The icon is hidden in Finder’s menu")
                        .accessibilityLabel("Icon hidden")
                }
                if case .submenu = entry.item {
                    Button("Edit…", action: editSubmenu).buttonStyle(.borderless)
                }
                Spacer()
                // Most items are commands; only the other kinds are labelled.
                if case .builtIn = entry.item {} else {
                    Text(kind).font(.caption).foregroundStyle(Color.secondaryText)
                }
                if case let .builtIn(command) = entry.item {
                    Button { explaining = true } label: { Image(systemName: "info.circle").frame(width: 24, height: 24).contentShape(Rectangle()) }
                        .buttonStyle(.borderless)
                        .help("What \(command.plainTitle) does, and how")
                        .accessibilityLabel("About \(command.plainTitle)")
                        .popover(isPresented: $explaining, arrowEdge: .trailing) { CommandInfoPopover(command: command) }
                }
            }
            Button(action: remove) { Image(systemName: "minus.circle").frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.secondaryText)
                .help("Remove from the menu")
                .accessibilityLabel("Remove \(title(of: entry.item))")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .selectionBackground(isSelected, emphasized: emphasized)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.item == .separator ? "Separator" : "\(title(of: entry.item)), \(kind)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Move Up") { move(-1) }
            Button("Move Down") { move(1) }
            if entry.item != .separator, let toggleIcon {
                Button(entry.hideIcon ? "Show Icon in Finder’s Menu" : "Hide Icon in Finder’s Menu", action: toggleIcon)
            }
            Divider()
            Button("Remove", action: remove)
        }
    }

    private var symbol: String {
        switch entry.item {
        case let .builtIn(command): command.symbol
        case .app: "arrow.up.forward.app"
        case .script: "chevron.left.forwardslash.chevron.right"
        case .submenu: "folder"
        case .separator: "minus"
        }
    }

    private var kind: String {
        switch entry.item {
        case .builtIn: "Command"
        case .app: "App"
        case .script: "Script"
        case let .submenu(_, items): "Submenu · \(items.count)"
        case .separator: ""
        }
    }
}

/// A command’s one-line description, with a way into the full Guide page.
struct CommandInfoPopover: View {
    let command: BuiltIn

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(command.plainTitle).font(.headline)
            Text(command.info.summary)
            Text("Undo: \(command.info.undo)").font(.callout).foregroundStyle(Color.secondaryText)
            Button("How It Works…") { AppModel.current?.showGuide(command) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 280, alignment: .leading)
        .padding(14)
    }
}

/// Edits one submenu’s items (one level; nested submenus are edited in turn).
/// The items being edited in the Edit Submenu sheet. The Rule menu's item commands act on
/// it while the sheet is open (`MenuEditorModel.submenuSheet`).
@MainActor @Observable
final class SubmenuSheet {
    var entries: [LayoutEntry]
    var selection: LayoutEntry.ID?
    /// Set by the Rule menu to open the sheet's command picker or app chooser.
    var request: MenuEditorModel.Request?

    init(entries: [LayoutEntry]) { self.entries = entries }

    var selectedIndex: Int? { entries.firstIndex { $0.id == selection } }
    var selected: LayoutEntry? { selectedIndex.map { entries[$0] } }

    func canMove(by offset: Int) -> Bool { selectedIndex.map { entries.indices.contains($0 + offset) } ?? false }

    func move(by offset: Int) {
        guard canMove(by: offset), let index = selectedIndex else { return }
        entries.swapAt(index, index + offset)
    }

    func removeSelected() {
        guard let index = selectedIndex else { return }
        entries.remove(at: index)
        selection = entries.indices.contains(index) ? entries[index].id : entries.last?.id
    }

    func add(_ item: LayoutItem) {
        let entry = LayoutEntry(item)
        entries.append(entry)
        selection = entry.id
    }
}

struct SubmenuEditor: View {
    @State var title: String
    @State private var sheet: SubmenuSheet
    /// The editor, so the Rule menu acts on this sheet while it's open.
    let editor: MenuEditorModel?
    let scripts: [Script]
    let cancel: () -> Void
    let done: (String, [LayoutItem]) -> Void
    private let original: (String, [LayoutItem])

    /// The submenu being edited with changes not yet confirmed with Done; Quit asks about it.
    @MainActor static var unfinished: String?

    init(title: String, items: [LayoutItem], editor: MenuEditorModel?, scripts: [Script], cancel: @escaping () -> Void,
         done: @escaping (String, [LayoutItem]) -> Void) {
        _title = State(initialValue: title)
        _sheet = State(initialValue: SubmenuSheet(entries: items.map { LayoutEntry($0) }))
        self.editor = editor
        original = (title, items)
        self.scripts = scripts
        self.cancel = cancel
        self.done = done
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $title)
                } footer: {
                    if title.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("Type a title; Finder shows it as the submenu’s name.").foregroundStyle(Color.dangerText)
                    }
                }
                Section {
                    VStack(spacing: 0) {
                        ItemList(entries: sheet.entries, scripts: scripts, selection: $sheet.selection, model: nil) { mutation in
                            mutation(&sheet.entries)
                            return sheet.entries
                        }
                    }
                } header: {
                    HStack {
                        Text("Items")
                        Spacer()
                        AddItemMenu(scripts: scripts, request: $sheet.request, allowsSubmenus: false) { sheet.add($0) }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Done") { done(title, sheet.entries.map(\.item)) }.keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 560, height: 460)
        .onChange(of: title) { noteChanges() }
        .onChange(of: sheet.entries.map(\.item)) { noteChanges() }
        .onAppear { editor?.submenuSheet = sheet }
        .onDisappear {
            Self.unfinished = nil
            if editor?.submenuSheet === sheet { editor?.submenuSheet = nil }
        }
    }

    private func noteChanges() {
        Self.unfinished = title == original.0 && sheet.entries.map(\.item) == original.1 ? nil : original.0
    }
}

func title(of item: LayoutItem) -> String {
    switch item {
    case let .builtIn(builtIn): builtIn.title
    case let .app(app): "Open in \(app.name)"
    case let .script(path): URL(filePath: path).deletingPathExtension().lastPathComponent
    case .separator: "Separator"
    case let .submenu(title, _): title
    }
}

// MARK: Preview

/// The menu Finder would show for a sample selection, drawn like a menu.
private struct MenuPreview: View {
    @Bindable var model: MenuEditorModel
    @State private var dropTargeted = false
    private var samples: [URL] { model.previewSamples }

    var body: some View {
        let snapshot = model.previewSnapshot()
        let matching = snapshot.matching
        VStack(alignment: .leading, spacing: 10) {
            Text("Preview").font(.headline)
            HStack(spacing: 6) {
                Menu(sampleTitle) {
                    ForEach(MenuEditorModel.builtInSamples, id: \.self) { path in
                        Button((path as NSString).lastPathComponent) { model.previewSample(path) }
                    }
                    Divider()
                    Button("Choose Files…") { model.choosePreviewFiles() }
                }
                .fixedSize()
                .accessibilityLabel("Preview selection")
                .accessibilityValue(sampleTitle)
                Picker("Menu", selection: $model.previewKind) {
                    ForEach(MenuKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .accessibilityLabel("Preview menu")
                .fixedSize()
            }
            ScrollView {
                menu(snapshot.lines)
                    .padding(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Menu preview")
            .accessibilityIdentifier("menu-preview")
            Text(matching.isEmpty ? "No rule matches this." : "Matching rules: \(matching.joined(separator: ", "))")
                .font(.caption)
            Text("Drop files here to preview them.").font(.caption).foregroundStyle(Color.secondaryText)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(dropTargeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .windowBackgroundColor))
        .dropDestination(for: URL.self) { urls, _ in
            model.setPreviewSamples(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    private func menu(_ lines: [MenuEditorModel.PreviewSnapshot.Line]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if lines.isEmpty {
                Text("Nothing from RightClickEntries").foregroundStyle(Color.secondaryText).padding(8)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                switch line {
                case let .item(title, symbol, submenu):
                    HStack(spacing: 7) {
                        Image(systemName: symbol ?? "circle").opacity(symbol == nil ? 0 : 1).frame(width: 16).foregroundStyle(Color.secondaryText)
                            .accessibilityHidden(true)
                        Text(title).lineLimit(1)
                        Spacer()
                        if submenu { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Color.secondaryText).accessibilityHidden(true) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(submenu ? "\(title), submenu" : title)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                case .separator:
                    Divider().padding(.vertical, 4).padding(.horizontal, 8)
                }
            }
        }
        .font(.system(size: 13))
        .padding(5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private var sampleTitle: String {
        switch samples.count {
        case 0: "No selection"
        case 1: samples[0].lastPathComponent
        default: "\(samples.count) items"
        }
    }
}

/// Finder Menu's toolbar (see `MainToolbar`).
struct FinderMenuToolbar: ToolbarContent {
    let app: AppModel
    private var model: MenuEditorModel { app.menuEditor }
    private var previewShown: Bool { app.showsMenuPreview && model.previewFits }

    var body: some ToolbarContent {
        // Showing the preview is a view setting, so it sits apart from the rule commands.
        ToolbarItem(placement: .primaryAction) {
            // Brings the menu preview back (or hides it); the same as View ▸ Show Menu Preview.
            // Off and dimmed when the window is too narrow for it, so it never claims to show
            // a preview that isn't there.
            // A plain button, not a filled toggle, so it doesn't outweigh New Rule.
            Button { app.showsMenuPreview = !previewShown } label: {
                Label(previewShown ? "Hide Preview" : "Show Preview", systemImage: "sidebar.trailing")
            }
            .accessibilityValue(previewShown ? "Shown" : "Hidden")
            .disabled(!model.previewFits)
            .help(!model.previewFits ? "Make the window wider to show the menu preview"
                  : app.showsMenuPreview ? "Hide the menu preview" : "Show the menu preview")
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.addRule() } label: { Label("New Rule", systemImage: "plus") }
                .labelStyle(.titleAndIcon)
                .help("Add a rule")
                .accessibilityIdentifier("add-rule")
            Menu {
                Button("Duplicate Rule") { model.selection.map(model.duplicate) }.disabled(model.selection == nil)
                Button("Delete Rule") { model.selection.map(model.remove) }.disabled(model.selection == nil)
                Divider()
                Button("Reset Finder Menu to Standard") { app.resetMenu() }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .help("More commands for rules")
            .accessibilityIdentifier("menu-more")
        }
    }
}
