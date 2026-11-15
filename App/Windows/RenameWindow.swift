import FinderToolsCore
import Observation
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

    let inputs: [RenameInput]
    let caseSensitive: Bool
    var rules: [EditableRule] = [EditableRule(kind: .replace)] { didSet { updatePlan() } }
    private(set) var plan = RenamePlan(items: [])
    var presets: [RenamePreset] = [] { didSet { savePresets() } }
    var isRenaming = false

    init(files: [URL]) {
        inputs = files.map(RenameInput.read)
        caseSensitive = (try? files.first?.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))??
            .volumeSupportsCaseSensitiveNames ?? false
        if let data = UserDefaults.standard.data(forKey: Self.presetsKey),
           let saved = try? JSONDecoder().decode([RenamePreset].self, from: data) {
            presets = saved
        }
        updatePlan()
    }

    func updatePlan() {
        let fileManager = FileManager.default
        plan = Renamer.plan(inputs, rules: rules.map(\.rule), caseSensitive: caseSensitive) {
            (try? fileManager.attributesOfItem(atPath: $0.path(percentEncoded: false))) != nil
        }
    }

    func apply(preset: RenamePreset) { rules = preset.rules.map(EditableRule.init) }

    func savePreset(named name: String) {
        presets.removeAll { $0.name == name }
        presets.append(RenamePreset(name: name, rules: rules.map(\.rule)))
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) { UserDefaults.standard.set(data, forKey: Self.presetsKey) }
    }

    var summary: String {
        let changes = plan.changes.count
        let problems = plan.items.filter { $0.issue != nil }.count
        if problems > 0 { return "\(problems) name\(problems == 1 ? " has a" : "s have") problem\(problems == 1 ? "" : "s")" }
        return "\(changes) of \(plan.items.count) will be renamed"
    }
}

struct RenameView: View {
    @State var model: RenameModel
    let onRename: (RenamePlan) -> Void
    let onCancel: () -> Void
    @State private var presetName = ""
    @State private var showingSavePreset = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Rules").font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(model.presets) { preset in
                        Button(preset.name) { model.apply(preset: preset) }
                    }
                    if !model.presets.isEmpty { Divider() }
                    Button("Save Current Rules as Preset…") { showingSavePreset = true }
                    if !model.presets.isEmpty {
                        Menu("Delete Preset") {
                            ForEach(model.presets) { preset in
                                Button(preset.name) { model.presets.removeAll { $0.id == preset.id } }
                            }
                        }
                    }
                }
                .fixedSize()
                Menu {
                    ForEach(EditableRule.Kind.allCases) { kind in
                        Button(kind.title) { model.rules.append(EditableRule(kind: kind)) }
                    }
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .fixedSize()
            }
            .padding([.horizontal, .top], 12)
            .padding(.bottom, 6)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach($model.rules) { $rule in
                        RuleEditor(rule: $rule,
                                   canMoveUp: model.rules.first?.id != rule.id,
                                   canMoveDown: model.rules.last?.id != rule.id,
                                   move: { offset in move(rule.id, by: offset) },
                                   remove: { model.rules.removeAll { $0.id == rule.id } })
                    }
                    if model.rules.isEmpty {
                        Text("Add a rule to start.").foregroundStyle(.secondary).padding()
                    }
                }
                .padding(.horizontal, 12)
            }
            // Hug the rules (about 52 points each) and scroll past five.
            .frame(height: min(CGFloat(max(model.rules.count, 1)) * 52 + 8, 268))

            Divider()
            Table(model.plan.items) {
                TableColumn("Current Name") { item in
                    Text(item.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                }
                TableColumn("New Name") { item in
                    HStack(spacing: 4) {
                        if let issue = item.issue {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                                .help(issue.description)
                                .accessibilityLabel(issue.description)
                        }
                        Text(item.newName)
                            .lineLimit(1).truncationMode(.middle)
                            .fontWeight(item.isChange ? .semibold : .regular)
                            .foregroundStyle(item.issue != nil ? .red : (item.isChange ? .primary : .secondary))
                    }
                    .help(item.issue?.description ?? "")
                }
            }
            .frame(minHeight: 180)

            Divider()
            HStack {
                Text(model.summary)
                    .foregroundStyle(model.plan.canApply ? Color.secondary : Color.red)
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { onRename(model.plan) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("rename-apply")
                    .disabled(!model.plan.canApply || model.isRenaming)
            }
            .padding(12)
        }
        .frame(minWidth: 640, minHeight: 520)
        .alert("Save Preset", isPresented: $showingSavePreset) {
            TextField("Name", text: $presetName)
            Button("Save") {
                let name = presetName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { model.savePreset(named: name) }
                presetName = ""
            }
            Button("Cancel", role: .cancel) { presetName = "" }
        } message: {
            Text("Saves the current rules so you can reuse them.")
        }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = model.rules.firstIndex(where: { $0.id == id }),
              model.rules.indices.contains(index + offset) else { return }
        model.rules.swapAt(index, index + offset)
    }
}

private struct RuleEditor: View {
    @Binding var rule: EditableRule
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Picker("Rule", selection: $rule.kind) {
                ForEach(EditableRule.Kind.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 170)
            fields
            Spacer(minLength: 0)
            Button { move(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(!canMoveUp).help("Move Up").accessibilityLabel("Move rule up")
            Button { move(1) } label: { Image(systemName: "chevron.down") }
                .disabled(!canMoveDown).help("Move Down").accessibilityLabel("Move rule down")
            Button(action: remove) { Image(systemName: "minus.circle") }
                .help("Remove Rule").accessibilityLabel("Remove rule")
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var fields: some View {
        switch rule.kind {
        case .replace, .regex:
            TextField(rule.kind == .regex ? "Pattern" : "Find", text: $rule.find).frame(minWidth: 90)
                .accessibilityIdentifier("rule-find")
            TextField(rule.kind == .regex ? "Replace ($1…)" : "Replace with", text: $rule.replacement).frame(minWidth: 90)
                .accessibilityIdentifier("rule-replacement")
            if rule.kind == .replace {
                Picker("Occurrence", selection: $rule.occurrence) {
                    ForEach(Occurrence.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize()
            }
            targetPicker
            Toggle("Match case", isOn: $rule.caseSensitive).toggleStyle(.checkbox).fixedSize()
        case .insert:
            TextField("Text", text: $rule.text).frame(minWidth: 120)
            positionPicker
        case .remove:
            Stepper("\(rule.count) character\(rule.count == 1 ? "" : "s")", value: $rule.count, in: 1...255).fixedSize()
            Text("from the").foregroundStyle(.secondary)
            positionPicker
        case .changeCase:
            Picker("Case", selection: $rule.textCase) {
                ForEach(TextCase.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
            targetPicker
        case .trim:
            Text("Removes spaces at the ends and collapses repeated spaces.").foregroundStyle(.secondary)
        case .sequence:
            Stepper("Start \(rule.start)", value: $rule.start, in: 0...999_999).fixedSize()
            Stepper("Step \(rule.step)", value: $rule.step, in: 1...1000).fixedSize()
            Stepper("Digits \(rule.padding)", value: $rule.padding, in: 1...8).fixedSize()
            separatorField
            positionPicker
        case .date:
            Picker("Date", selection: $rule.dateSource) {
                ForEach(DateSource.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
            TextField("Format", text: $rule.dateFormat).frame(width: 110)
                .help("A date pattern such as yyyy-MM-dd or yyyyMMdd_HHmm")
            separatorField
            positionPicker
        case .setExtension:
            TextField("Extension (empty removes it)", text: $rule.newExtension).frame(minWidth: 180)
        }
    }

    private var targetPicker: some View {
        Picker("Apply to", selection: $rule.target) {
            ForEach(RenameTarget.allCases, id: \.self) { Text($0.title).tag($0) }
        }.labelsHidden().fixedSize()
    }

    private var positionPicker: some View {
        Picker("Position", selection: $rule.position) {
            ForEach(RenamePosition.allCases, id: \.self) { Text($0.title).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }

    private var separatorField: some View {
        TextField("Separator", text: $rule.separator).frame(width: 50).help("Separator")
    }
}
