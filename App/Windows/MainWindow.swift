import AppKit
import FinderToolsCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// The sections of the main Finder Tools window.
enum MainSection: String, CaseIterable, Identifiable {
    case menu, scripts, templates, shortcuts, history, setup, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .menu: "Finder Menu"
        case .scripts: "Scripts"
        case .templates: "New File Templates"
        case .shortcuts: "Keyboard Shortcuts"
        case .history: "History"
        case .setup: "System Setup"
        case .general: "General"
        }
    }

    var symbol: String {
        switch self {
        case .menu: "filemenu.and.selection"
        case .scripts: "applescript"
        case .templates: "doc.badge.plus"
        case .shortcuts: "keyboard"
        case .history: "clock.arrow.circlepath"
        case .setup: "stethoscope"
        case .general: "gearshape"
        }
    }
}

/// The app's main window: everything you can edit, in one place, with a sidebar.
struct MainWindowView: View {
    @Bindable var app: AppModel
    @State private var menuModel: MenuEditorModel

    init(app: AppModel) {
        self.app = app
        _menuModel = State(initialValue: MenuEditorModel(publisher: app.publisher))
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $app.section) {
                Section("Customize") {
                    row(.menu)
                    row(.scripts)
                    row(.templates)
                    row(.shortcuts)
                }
                Section("Status") {
                    row(.history)
                    row(.setup)
                }
                Section {
                    row(.general)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 620)
    }

    private func row(_ section: MainSection) -> some View {
        Label {
            HStack {
                Text(section.title)
                Spacer()
                if section == .setup, app.health.hasFailures {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .accessibilityLabel("Needs attention")
                }
            }
        } icon: {
            Image(systemName: section.symbol)
        }
        .tag(section)
        .accessibilityIdentifier("section-\(section.rawValue)")
    }

    @ViewBuilder private var detail: some View {
        switch app.section ?? .menu {
        case .menu: MenuEditorView(model: menuModel)
        case .scripts: ScriptsPane(app: app)
        case .templates: TemplatesPane(app: app)
        case .shortcuts: ShortcutsPane(app: app)
        case .history: HistoryPane(app: app)
        case .setup: SetupView(app: app)
        case .general: GeneralSettings(app: app)
        }
    }
}

// MARK: Scripts

/// Lists the scripts in the Scripts folder and edits each one's options (its `.json` file).
struct ScriptsPane: View {
    let app: AppModel
    @AppStorage("scriptEditorPath") private var editorPath = ""
    @State private var scripts: [Script] = []
    @State private var selection: URL?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    List(selection: $selection) {
                        ForEach(scripts, id: \.url) { script in
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(script.title)
                                    Text(script.url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: script.manifest.symbol ?? "applescript")
                            }
                            .tag(script.url)
                        }
                    }
                    .overlay { if scripts.isEmpty { Text("No scripts yet.").foregroundStyle(.secondary) } }
                    HStack {
                        Menu {
                            Button("Shell Script") { create("sh") }
                            Button("Python Script") { create("py") }
                            Button("AppleScript") { create("applescript") }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("New Script")
                        .accessibilityLabel("New script")
                        Button { trashSelected() } label: { Image(systemName: "minus") }
                            .disabled(selected == nil).help("Move to Trash").accessibilityLabel("Move script to Trash")
                        Spacer()
                        Button("Open Folder") { NSWorkspace.shared.open(ScriptCatalog.folder) }
                    }
                    .buttonStyle(.borderless)
                    .padding(8)
                }
                .frame(width: 260)
                Divider()
                Group {
                    if let script = selected {
                        ScriptEditor(script: script, editors: editors, editorPath: $editorPath, onError: { error = $0 })
                            .id(script.url)
                    } else {
                        ContentUnavailableView("No Script Selected", systemImage: "applescript",
                                               description: Text("Every script in the Scripts folder appears under Scripts in Finder's menu."))
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error {
                Divider()
                Text(error).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: app.publisher.revision) { reload() }
    }

    private var selected: Script? { scripts.first { $0.url == selection } }
    private var editors: [AppRef] { ConfigPublisher.installedApps(ConfigPublisher.knownEditors) }

    private func reload() {
        scripts = ScriptCatalog.load()
        if selected == nil { selection = scripts.first?.url }
    }

    private func create(_ ext: String) {
        let folder = ScriptCatalog.folder
        let contents: String = switch ext {
        case "py": "#!/usr/bin/env python3\n# Selected paths arrive in sys.argv[1:].\nimport sys\n\nfor path in sys.argv[1:]:\n    print(path)\n"
        case "applescript": "on run argv\n\t-- argv is the list of selected paths\n\trepeat with p in argv\n\t\tlog p\n\tend repeat\nend run\n"
        default: "#!/bin/bash\n# Selected paths arrive as arguments. Also set: FT_SELECTION, FT_TARGET_DIR, FT_MENU_KIND.\nset -euo pipefail\n\nfor path in \"$@\"; do\n    echo \"$path\"\ndone\n"
        }
        let url = folder.appending(path: UniqueName.make("New Script.\(ext)", in: folder))
        do {
            try Data(contents.utf8).write(to: url)
            if ext != "applescript" {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
            }
            reload()
            selection = url
            error = nil
        } catch {
            self.error = "Couldn't create the script: \(error.localizedDescription)"
        }
    }

    private func trashSelected() {
        guard let script = selected else { return }
        do {
            try FileManager.default.trashItem(at: script.url, resultingItemURL: nil)
            let manifest = ScriptEditor.manifestURL(for: script)
            if FileManager.default.fileExists(atPath: manifest.path(percentEncoded: false)) {
                try FileManager.default.trashItem(at: manifest, resultingItemURL: nil)
            }
            selection = nil
            reload()
        } catch {
            self.error = "Couldn't move \(script.url.lastPathComponent) to the Trash: \(error.localizedDescription)"
        }
    }
}

/// One script's options, saved to `<script file>.json` as they change.
private struct ScriptEditor: View {
    let script: Script
    let editors: [AppRef]
    @Binding var editorPath: String
    let onError: (String?) -> Void
    @State private var manifest: ScriptManifest
    @State private var extensions: String

    init(script: Script, editors: [AppRef], editorPath: Binding<String>, onError: @escaping (String?) -> Void) {
        self.script = script
        self.editors = editors
        _editorPath = editorPath
        self.onError = onError
        _manifest = State(initialValue: script.manifest)
        _extensions = State(initialValue: (script.manifest.extensions ?? []).joined(separator: ", "))
    }

    static func manifestURL(for script: Script) -> URL {
        script.url.deletingLastPathComponent().appending(path: script.url.lastPathComponent + ".json")
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("File", value: script.url.lastPathComponent)
                TextField("Menu title", text: optional(\.title), prompt: Text(script.url.deletingPathExtension().lastPathComponent))
                    .accessibilityIdentifier("script-title")
                TextField("Icon (SF Symbol)", text: optional(\.symbol), prompt: Text("applescript"))
            }
            Section("When it appears") {
                Picker("Needs", selection: Binding(get: { manifest.requires == Requirement.none ? nil : manifest.requires },
                                                   set: { manifest.requires = $0 })) {
                    Text("Nothing (acts on the folder if nothing is selected)").tag(nil as Requirement?)
                    ForEach([Requirement.selection, .filesOnly, .archives, .exactlyTwoFiles, .exactlyTwoFolders], id: \.self) {
                        Text(Self.title($0)).tag(Requirement?.some($0))
                    }
                }
                TextField("Only for extensions", text: $extensions, prompt: Text("any, or e.g. jpg, png"))
                    .onSubmit(saveExtensions)
                    .onChange(of: extensions) { saveExtensions() }
                    .accessibilityIdentifier("script-extensions")
                LabeledContent("Menus") {
                    HStack {
                        ForEach(MenuKind.allCases, id: \.self) { kind in
                            Toggle(kind.title, isOn: menuBinding(kind)).toggleStyle(.checkbox)
                        }
                    }
                }
            }
            Section {
                Toggle("Show an output window", isOn: Binding(get: { manifest.showOutput ?? false },
                                                               set: { manifest.showOutput = $0 ? true : nil }))
            } footer: {
                Text("The output window always opens when a script fails.").foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Picker("Edit with", selection: $editorPath) {
                        Text("Default app").tag("")
                        ForEach(editors, id: \.path) { Text($0.name).tag($0.path) }
                    }
                    Button("Edit Script") { edit() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([script.url]) }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: manifest) { save() }
    }

    static func title(_ requirement: Requirement) -> String {
        switch requirement {
        case .none: "Nothing"
        case .selection: "A selection"
        case .filesOnly: "Files only"
        case .archives: "Archives only"
        case .exactlyTwoFiles: "Exactly two files"
        case .exactlyTwoFolders: "Exactly two folders"
        }
    }

    /// An empty field means "not set", so the default applies.
    private func optional(_ key: WritableKeyPath<ScriptManifest, String?>) -> Binding<String> {
        Binding(get: { manifest[keyPath: key] ?? "" },
                set: { manifest[keyPath: key] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    /// No menus chosen at all means every menu.
    private func menuBinding(_ kind: MenuKind) -> Binding<Bool> {
        Binding(get: { manifest.menus?.contains(kind) ?? true },
                set: { on in
                    var menus = Set(manifest.menus ?? MenuKind.allCases)
                    if on { menus.insert(kind) } else { menus.remove(kind) }
                    manifest.menus = menus.count == MenuKind.allCases.count || menus.isEmpty
                        ? nil : MenuKind.allCases.filter(menus.contains)
                })
    }

    private func saveExtensions() {
        let list = extensions.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }
            .filter { !$0.isEmpty }
        let value = list.isEmpty ? nil : list
        if manifest.extensions != value { manifest.extensions = value }
    }

    private func save() {
        let url = Self.manifestURL(for: script)
        do {
            if manifest == ScriptManifest() {
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                    try FileManager.default.removeItem(at: url)
                }
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(manifest).write(to: url, options: .atomic)
            }
            onError(nil)
        } catch {
            onError("Couldn't save \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Text scripts open in the chosen editor; double-clicking a .sh could run it instead.
    private func edit() {
        let textKinds: Set<Script.Kind> = [.shell, .python, .javaScript, .executable]
        let editor = editorPath.isEmpty ? nil : URL(filePath: editorPath)
        if textKinds.contains(script.kind) {
            let app = editor ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")!
            NSWorkspace.shared.open([script.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(script.url)
        }
    }
}

// MARK: Templates

/// The New File templates: each file in the folder is one item in Finder's New File menu.
struct TemplatesPane: View {
    let app: AppModel
    @AppStorage("scriptEditorPath") private var editorPath = ""
    @State private var names: [String] = []
    @State private var selection: String?
    @State private var importing = false
    @State private var error: String?

    private var folder: URL { MenuConfigStore.templatesURL }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: $selection) {
                ForEach(names, id: \.self) { name in
                    Label {
                        HStack {
                            Text((name as NSString).deletingPathExtension)
                            Text(name).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: folder.appending(path: name).path(percentEncoded: false)))
                            .resizable().frame(width: 18, height: 18)
                    }
                    .tag(name)
                }
            }
            .overlay { if names.isEmpty { Text("No templates. Add a file to see it under New File.").foregroundStyle(.secondary) } }
            Divider()
            HStack {
                Button("Add Files…") { importing = true }
                Button("Edit") { edit() }.disabled(selection == nil)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(selection.map { [folder.appending(path: $0)] } ?? [folder])
                }
                Button("Move to Trash") { trash() }.disabled(selection == nil)
                Spacer()
                Button("Open Folder") { app.openTemplatesFolder() }
            }
            .padding(12)
            Text(error ?? "Choosing a template under New File puts a copy of it in the current folder. Rename a file here to rename the menu item.")
                .font(.caption).foregroundStyle(error == nil ? Color.secondary : .red)
                .padding([.horizontal, .bottom], 12)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            add(result)
        }
        .onAppear(perform: reload)
        .onChange(of: app.publisher.revision) { reload() }
    }

    private func reload() {
        names = Templates.list(in: folder)
        if let selection, !names.contains(selection) { self.selection = nil }
    }

    private func add(_ result: Result<[URL], Error>) {
        do {
            for source in try result.get() {
                let name = UniqueName.make(source.lastPathComponent, in: folder)
                try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
            }
            error = nil
            reload()
        } catch {
            self.error = "Couldn't add the template: \(error.localizedDescription)"
        }
    }

    private func edit() {
        guard let selection else { return }
        let url = folder.appending(path: selection)
        if editorPath.isEmpty {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: URL(filePath: editorPath), configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func trash() {
        guard let selection else { return }
        do {
            try FileManager.default.trashItem(at: folder.appending(path: selection), resultingItemURL: nil)
            error = nil
            reload()
        } catch {
            self.error = "Couldn't move \(selection) to the Trash: \(error.localizedDescription)"
        }
    }
}

// MARK: Shortcuts

struct ShortcutsPane: View {
    let app: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(HotKeyCommand.allCases, id: \.self) { command in
                    LabeledContent(command.title) {
                        ShortcutRecorder(combo: Binding(get: { app.hotKeys.combos[command] },
                                                        set: { app.hotKeys.combos[command] = $0 }))
                    }
                }
            } footer: {
                Text("These work in any app, on Finder's selection, while Finder Tools is running. The first use asks for permission to talk to Finder (Automation). The Finder Tools services can also get shortcuts in System Settings ▸ Keyboard ▸ Keyboard Shortcuts ▸ Services.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: History

struct HistoryPane: View {
    let app: AppModel

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Undo").font(.headline).padding([.horizontal, .top], 12).padding(.bottom, 4)
                UndoHistoryView(jobs: app.jobs)
            }
            .frame(minHeight: 240)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Recent Activity").font(.headline)
                    Spacer()
                }
                .padding([.horizontal, .top], 12).padding(.bottom, 4)
                List(app.activity.entries) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: entry.failed ? "exclamationmark.triangle.fill" : "checkmark.circle")
                            .foregroundStyle(entry.failed ? .orange : .secondary)
                        Text(entry.message).textSelection(.enabled)
                        Spacer()
                        Text(entry.date.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
                    }
                }
                .overlay { if app.activity.entries.isEmpty { Text("Nothing has run since Finder Tools started.").foregroundStyle(.secondary) } }
            }
            .frame(minHeight: 160)
        }
        .onAppear { app.activity.markSeen() }
    }
}

// MARK: General

struct GeneralSettings: View {
    let app: AppModel
    @AppStorage(ConfigPublisher.terminalPathKey) private var terminalPath = ""
    @AppStorage(AppModel.verifyCopiesKey) private var verifyCopies = false
    @AppStorage(ConfigPublisher.compareToolKey) private var compareTool = ""
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?

    var body: some View {
        Form {
            Section {
                Toggle("Open Finder Tools at login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { setOpensAtLogin(opensAtLogin) }
            } footer: {
                Text(loginNote ?? "Keeps keyboard shortcuts, Services and the menu bar item available. Without it, Finder Tools starts the first time you use its Finder menu.")
                    .foregroundStyle(.secondary)
            }
            Section("Commands") {
                Picker("Open in Terminal uses", selection: $terminalPath) {
                    ForEach(ConfigPublisher.installedApps(ConfigPublisher.knownTerminals), id: \.path) { terminal in
                        Text(terminal.name).tag(terminal.path)
                    }
                }
                .onChange(of: terminalPath) { app.publisher.publish() }
                if CompareTool.installed.isEmpty {
                    LabeledContent("Compare files") {
                        Text("Install FileMerge (Xcode), Kaleidoscope, BBEdit, VS Code or Beyond Compare").foregroundStyle(.secondary)
                    }
                } else {
                    Picker("Compare files with", selection: $compareTool) {
                        ForEach(CompareTool.installed, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    .onChange(of: compareTool) { app.publisher.publish() }
                }
                Toggle("Verify copies by default (compare SHA-256)", isOn: $verifyCopies)
                LabeledContent("Open With lists") {
                    Text(ConfigPublisher.installedApps(ConfigPublisher.knownEditors).map(\.name).joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }
                LabeledContent("7z archives") {
                    Text(Archiver.sevenZipPath().map { "Using \($0)" } ?? "Install 7-Zip to enable: brew install sevenzip")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if terminalPath.isEmpty { terminalPath = app.publisher.terminal.path }
            if compareTool.isEmpty { compareTool = app.publisher.compareTool?.rawValue ?? "" }
            opensAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func setOpensAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        guard on != (service.status == .enabled) else { return }
        do {
            if on { try service.register() } else { try service.unregister() }
            loginNote = service.status == .requiresApproval
                ? "Allow Finder Tools in System Settings ▸ General ▸ Login Items to finish." : nil
        } catch {
            loginNote = "Couldn't change the login item: \(error.localizedDescription)"
            opensAtLogin = service.status == .enabled
        }
    }
}
