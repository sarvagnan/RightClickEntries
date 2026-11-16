import AppKit
import FinderToolsCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class MenuEditorModel {
    var layout: MenuLayout { didSet { save() } }
    var selection: MenuRule.ID?
    private(set) var error: String?
    @ObservationIgnored private let publisher: ConfigPublisher

    init(publisher: ConfigPublisher) {
        self.publisher = publisher
        layout = MenuLayout.load()
        selection = layout.rules.first?.id
    }

    var selectedIndex: Int? { layout.rules.firstIndex { $0.id == selection } }

    private func save() {
        do {
            try layout.save()
            publisher.publish()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func addRule() {
        let rule = MenuRule(name: "New Rule", visibility: .init(conditions: [.fileExtension(["txt"])]), entries: [])
        layout.rules.append(rule)
        selection = rule.id
    }

    func removeSelectedRule() {
        layout.rules.removeAll { $0.id == selection }
        selection = layout.rules.first?.id
    }

    func moveRule(by offset: Int) {
        guard let index = selectedIndex, layout.rules.indices.contains(index + offset) else { return }
        layout.rules.swapAt(index, index + offset)
    }

    func reset() {
        layout = .standard
        selection = layout.rules.first?.id
    }

    var context: MenuContext { publisher.makeContext() }
}

struct MenuEditorView: View {
    @State var model: MenuEditorModel

    var body: some View {
        VSplitView {
            // A fixed-width list beside a flexible editor: an HSplitView sizes the editor to its
            // ideal width, which overflows the window when it's in the main window's detail pane.
            HStack(spacing: 0) {
                rulesList.frame(width: 270)
                Divider()
                Group {
                    if let index = model.selectedIndex {
                        RuleEditor(rule: $model.layout.rules[index], scripts: model.context.scripts)
                    } else {
                        Text("Add a rule to start.").foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minHeight: 340)
            RuleTestArea(layout: model.layout, context: model.context)
                .frame(minHeight: 180)
        }
    }

    private var rulesList: some View {
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                ForEach($model.layout.rules) { $rule in
                    HStack {
                        Toggle("Enabled", isOn: $rule.enabled).labelsHidden().toggleStyle(.checkbox)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(rule.name)
                            Text(rule.visibility.conditions.isEmpty ? "Always" : rule.visibility.conditions.map(\.title).joined(separator: rule.visibility.match == .all ? " and " : " or "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(rule.id)
                }
            }
            HStack {
                Button { model.addRule() } label: { Image(systemName: "plus") }.help("Add Rule").accessibilityLabel("Add rule")
                Button { model.removeSelectedRule() } label: { Image(systemName: "minus") }
                    .disabled(model.selection == nil).help("Remove Rule").accessibilityLabel("Remove rule")
                Spacer()
                Button { model.moveRule(by: -1) } label: { Image(systemName: "chevron.up") }
                    .disabled(model.selection == nil).help("Move Up").accessibilityLabel("Move rule up")
                Button { model.moveRule(by: 1) } label: { Image(systemName: "chevron.down") }
                    .disabled(model.selection == nil).help("Move Down").accessibilityLabel("Move rule down")
                Menu("More") {
                    Button("Reset to Standard Menu") { model.reset() }
                }
                .fixedSize()
            }
            .buttonStyle(.borderless)
            .padding(8)
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 8) }
        }
    }
}

// MARK: Rule editor

private struct RuleEditor: View {
    @Binding var rule: MenuRule
    let scripts: [Script]

    var body: some View {
        Form {
            TextField("Name", text: $rule.name)
            Section {
                Picker("Show when", selection: $rule.visibility.match) {
                    ForEach(VisibilityRule.Match.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                ForEach(rule.visibility.conditions.indices, id: \.self) { index in
                    ConditionRow(condition: $rule.visibility.conditions[index]) {
                        rule.visibility.conditions.remove(at: index)
                    }
                }
                Menu("Add Condition") {
                    Button("Kind") { rule.visibility.conditions.append(.kind(.file)) }
                    Button("Extension") { rule.visibility.conditions.append(.fileExtension(["jpg"])) }
                    Button("File Type") { rule.visibility.conditions.append(.conformsTo(UTType.image.identifier)) }
                    Button("Name Contains") { rule.visibility.conditions.append(.nameContains("")) }
                    Button("Name Begins With") { rule.visibility.conditions.append(.nameBeginsWith("")) }
                    Button("Name Ends With") { rule.visibility.conditions.append(.nameEndsWith("")) }
                    Button("Name Matches Regex") { rule.visibility.conditions.append(.nameMatches(regex: "")) }
                    Button("Number Selected") { rule.visibility.conditions.append(.count(min: 1, max: nil)) }
                    Button("Which Menu") { rule.visibility.conditions.append(.menu([.items])) }
                }
                .fixedSize()
            } header: {
                Text("Conditions")
            } footer: {
                if rule.visibility.conditions.isEmpty { Text("No conditions: this rule always shows.").foregroundStyle(.secondary) }
            }
            Section("Menu Items") {
                ItemList(entries: $rule.entries, scripts: scripts)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ConditionRow: View {
    @Binding var condition: Condition
    let remove: () -> Void

    var body: some View {
        HStack {
            switch condition {
            case let .kind(kind):
                Text("Kind is")
                Picker("Kind", selection: Binding(get: { kind }, set: { condition = .kind($0) })) {
                    ForEach(ItemKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize()
            case let .fileExtension(list):
                Text("Extension is")
                TextField("jpg, png", text: Binding(get: { list.joined(separator: ", ") },
                                                    set: { condition = .fileExtension($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }))
            case let .conformsTo(identifier):
                Text("File type is")
                Picker("Type", selection: Binding(get: { identifier }, set: { condition = .conformsTo($0) })) {
                    ForEach(Self.commonTypes, id: \.identifier) { Text($0.localizedDescription ?? $0.identifier).tag($0.identifier) }
                    if !Self.commonTypes.contains(where: { $0.identifier == identifier }) { Text(identifier).tag(identifier) }
                }.labelsHidden().fixedSize()
            case let .nameContains(text):
                Text("Name contains"); textField(text) { .nameContains($0) }
            case let .nameBeginsWith(text):
                Text("Name begins with"); textField(text) { .nameBeginsWith($0) }
            case let .nameEndsWith(text):
                Text("Name ends with"); textField(text) { .nameEndsWith($0) }
            case let .nameMatches(regex):
                Text("Name matches"); textField(regex) { .nameMatches(regex: $0) }
            case let .count(min, max):
                Stepper("At least \(min)", value: Binding(get: { min }, set: { condition = .count(min: $0, max: max) }), in: 0...999).fixedSize()
                Toggle("At most", isOn: Binding(get: { max != nil }, set: { condition = .count(min: min, max: $0 ? Swift.max(min, 1) : nil) }))
                    .toggleStyle(.checkbox).fixedSize()
                if let max {
                    Stepper("\(max)", value: Binding(get: { max }, set: { condition = .count(min: min, max: $0) }), in: min...999).fixedSize()
                }
            case let .menu(kinds):
                Text("Menu is")
                ForEach(MenuKind.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: Binding(get: { kinds.contains(kind) },
                                                     set: { on in condition = .menu(on ? kinds.union([kind]) : kinds.subtracting([kind])) }))
                        .toggleStyle(.checkbox).fixedSize()
                }
            }
            Spacer()
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).help("Remove Condition").accessibilityLabel("Remove condition")
        }
    }

    private func textField(_ value: String, _ make: @escaping (String) -> Condition) -> some View {
        TextField("Text", text: Binding(get: { value }, set: { condition = make($0) }))
    }

    static let commonTypes: [UTType] = [.image, .movie, .audio, .pdf, .text, .sourceCode, .archive, .spreadsheet,
                                         .presentation, .folder, .application, .data]
}

// MARK: Items

private struct ItemList: View {
    @Binding var entries: [LayoutEntry]
    let scripts: [Script]
    @State private var newSubmenuTitle = ""
    @State private var askingSubmenuTitle = false
    @State private var editingSubmenu: LayoutEntry.ID?

    var body: some View {
        List {
            ForEach($entries) { $entry in
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(title(of: entry.item))
                        .foregroundStyle(entry.item == .separator ? .secondary : .primary)
                    Spacer()
                    if case .submenu = entry.item {
                        Button("Edit…") { editingSubmenu = entry.id }.buttonStyle(.borderless)
                    }
                    if entry.item != .separator {
                        Toggle("Hide Icon", isOn: $entry.hideIcon).toggleStyle(.checkbox).fixedSize()
                    }
                    Button { entries.removeAll { $0.id == entry.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove Item").accessibilityLabel("Remove \(title(of: entry.item))")
                }
            }
            .onMove { entries.move(fromOffsets: $0, toOffset: $1) }
        }
        .frame(minHeight: 160)
        HStack {
            Menu("Add Command") {
                ForEach(BuiltIn.allCases, id: \.self) { builtIn in
                    Button(builtIn.title) { entries.append(LayoutEntry(.builtIn(builtIn))) }
                }
            }
            Button("Add App…") { chooseApp() }
            Menu("Add Script") {
                if scripts.isEmpty { Text("No scripts in the Scripts folder") }
                ForEach(scripts, id: \.url) { script in
                    Button(script.title) { entries.append(LayoutEntry(.script(path: script.url.path(percentEncoded: false)))) }
                }
            }
            Button("Add Separator") { entries.append(LayoutEntry(.separator)) }
            Button("Add Submenu…") { askingSubmenuTitle = true }
        }
        .fixedSize()
        .alert("Submenu Title", isPresented: $askingSubmenuTitle) {
            TextField("Title", text: $newSubmenuTitle)
            Button("Add") {
                let title = newSubmenuTitle.trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { entries.append(LayoutEntry(.submenu(title: title, items: []))) }
                newSubmenuTitle = ""
            }
            Button("Cancel", role: .cancel) { newSubmenuTitle = "" }
        }
        .sheet(item: Binding(get: { editingSubmenu.map(SubmenuID.init) }, set: { editingSubmenu = $0?.id })) { submenu in
            if let index = entries.firstIndex(where: { $0.id == submenu.id }), case let .submenu(title, items) = entries[index].item {
                SubmenuEditor(title: title, items: items, scripts: scripts) { newTitle, newItems in
                    entries[index].item = .submenu(title: newTitle, items: newItems)
                    editingSubmenu = nil
                }
            }
        }
    }

    private struct SubmenuID: Identifiable { let id: LayoutEntry.ID }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = FileManager.default.displayName(atPath: url.path(percentEncoded: false))
        entries.append(LayoutEntry(.app(AppRef(name: (name as NSString).deletingPathExtension, path: url.path(percentEncoded: false)))))
    }
}

/// Edits one submenu's items (one level; nested submenus are edited in turn).
private struct SubmenuEditor: View {
    @State var title: String
    @State var entries: [LayoutEntry]
    let scripts: [Script]
    let done: (String, [LayoutItem]) -> Void

    init(title: String, items: [LayoutItem], scripts: [Script], done: @escaping (String, [LayoutItem]) -> Void) {
        _title = State(initialValue: title)
        _entries = State(initialValue: items.map { LayoutEntry($0) })
        self.scripts = scripts
        self.done = done
    }

    var body: some View {
        VStack(alignment: .leading) {
            TextField("Title", text: $title).font(.headline)
            ItemList(entries: $entries, scripts: scripts)
            HStack {
                Spacer()
                Button("Done") { done(title, entries.map(\.item)) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 560, height: 420)
    }
}

func title(of item: LayoutItem) -> String {
    switch item {
    case let .builtIn(builtIn): builtIn.title
    case let .app(app): "Open in \(app.name)"
    case let .script(path): "Script: \(URL(filePath: path).deletingPathExtension().lastPathComponent)"
    case .separator: "— Separator —"
    case let .submenu(title, items): "\(title) ▸ (\(items.count))"
    }
}

// MARK: Test area

/// Shows the computed menu for a sample file and menu, and which rules matched.
private struct RuleTestArea: View {
    let layout: MenuLayout
    let context: MenuContext
    @State private var samples: [URL] = []
    @State private var kind = MenuKind.items

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Test Your Rules").font(.headline)
                Text("Choose or drop sample files to see the menu Finder would show.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Choose Files…") { choose() }
                    Menu("Samples") {
                        ForEach(Self.builtInSamples, id: \.self) { path in
                            Button(path) { samples = [URL(filePath: path, directoryHint: path.hasSuffix("/") ? .isDirectory : .notDirectory)] }
                        }
                    }
                    .fixedSize()
                }
                Picker("Menu", selection: $kind) {
                    ForEach(MenuKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .fixedSize()
                Text(samples.isEmpty ? "No sample chosen" : samples.map(\.lastPathComponent).joined(separator: ", "))
                    .foregroundStyle(.secondary).lineLimit(2)
                if !samples.isEmpty || kind != .items {
                    Text("Matching rules: \(matching.isEmpty ? "none" : matching.joined(separator: ", "))")
                        .font(.caption)
                }
            }
            .frame(width: 260, alignment: .leading)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.body.monospaced()).foregroundStyle(line.hasPrefix("—") ? .secondary : .primary)
                    }
                    if lines.isEmpty { Text("(empty menu)").foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("menu-preview")
        }
        .padding(12)
        .dropDestination(for: URL.self) { urls, _ in
            samples = urls.map { url in
                let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return URL(filePath: url.path(percentEncoded: false), directoryHint: isFolder ? .isDirectory : .notDirectory)
            }
            return true
        }
    }

    static let builtInSamples = ["/Users/Shared/photo.jpg", "/Users/Shared/notes.txt", "/Users/Shared/report.pdf",
                                 "/Users/Shared/archive.zip", "/Users/Shared/Folder/", "/Applications/Safari.app/"]

    private var config: MenuConfig { layout.compile(context) }
    private var matching: [String] { config.matchingGroups(for: kind, selection: samples) }

    private var lines: [String] {
        var result: [String] = []
        func walk(_ nodes: [VisibleNode], depth: Int) {
            for node in nodes {
                let indent = String(repeating: "    ", count: depth)
                switch node {
                case let .entry(_, entry): result.append(indent + entry.title)
                case let .submenu(title, _, children):
                    result.append(indent + title + " ▸")
                    walk(children, depth: depth + 1)
                case .separator: result.append(indent + "———")
                }
            }
        }
        walk(config.visibleTree(for: kind, selection: kind == .items || kind == .toolbar ? samples : []), depth: 0)
        return result
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Test"
        guard panel.runModal() == .OK else { return }
        samples = panel.urls.map { url in
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return URL(filePath: url.path(percentEncoded: false), directoryHint: isFolder ? .isDirectory : .notDirectory)
        }
    }
}
