import AppKit
import RightClickEntriesCore
import SwiftUI
import UniformTypeIdentifiers

/// Opens scripts and templates for editing in the app chosen in General.
enum Editing {
    static let editorKey = "scriptEditorPath"

    /// The chosen editor, or TextEdit when none is set.
    static var editorURL: URL {
        let path = UserDefaults.standard.string(forKey: editorKey) ?? ""
        if !path.isEmpty, FileManager.default.fileExists(atPath: path) { return URL(filePath: path) }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")!
    }

    static var editorName: String {
        FileManager.default.displayName(atPath: editorURL.path(percentEncoded: false)).replacingOccurrences(of: ".app", with: "")
    }

    /// Text files open in the editor, never their default app: double-clicking a `.sh` can run it.
    /// Anything else (a Pages template, say) opens the usual way.
    static func open(_ url: URL) {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? .data
        let isText = [UTType.text, .sourceCode, .script, .shellScript, .propertyList, .json].contains { type.conforms(to: $0) }
            || url.pathExtension.isEmpty
        if isText {
            NSWorkspace.shared.open([url], withApplicationAt: editorURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: Scripts

/// Lists the scripts in the Scripts folder and edits each one’s options (its `.json` file).
struct ScriptsPane: View {
    @State private var choosingSymbol = false
    let app: AppModel
    @Environment(\.undoManager) private var undoManager
    /// Scripts is the main window's current section (panes stay alive while hidden).
    @Environment(\.isActivePane) private var isActive
    @FocusState private var listFocused: Bool
    @State private var scripts: [Script] = []
    @State private var error: String?
    /// How far the list was scrolled, kept between launches.
    @AppStorage("scriptsListScrollOffset") private var listOffset = 0.0
    @State private var listPosition = ScrollPosition()
    /// A clicked script, highlighted before its editor is built.
    @State private var pendingScript: PendingSelection<URL?>?

    /// Kept in the app model so the File menu can act on it.
    private var selection: URL? {
        get { app.scriptSelection }
        nonmutating set { app.scriptSelection = newValue }
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { app.scriptSelection }, set: { app.scriptSelection = $0 }).highlightingFirst($pendingScript)) {
                ForEach(scripts, id: \.url) { script in
                    HStack(spacing: 9) {
                        SymbolTile(symbol: script.manifest.symbol ?? ScriptEditor.defaultSymbol, color: script.kind.tint, size: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(script.title)
                            Text(Self.summary(script)).font(.caption).rowSecondaryText().lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    // Drag a script out to Finder, Terminal or an editor.
                    .draggable(script.url)
                    .tag(script.url)
                    .listRowBackground(script.url == (pendingScript?.value ?? app.scriptSelection)
                                       ? Color.clear.selectionBackground(true, emphasized: listFocused).padding(.horizontal, 6) : nil)
                }
            }
            .focused($listFocused)
            .accessibilityLabel("Scripts")
            // Double-click opens the script in the editor, as Return does.
            .contextMenu(forSelectionType: URL.self) { urls in
                if let url = urls.first, let script = scripts.first(where: { $0.url == url }) {
                    Button("Open in \(Editing.editorName)") { Editing.open(script.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([script.url]) }
                    Divider()
                    Button("Move to Trash") { trash(script) }
                }
            } primaryAction: { urls in
                urls.first.map(Editing.open)
            }
            .scrollPosition($listPosition)
            .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, y in listOffset = y }
            .onAppear { if listOffset > 0 { listPosition.scrollTo(y: listOffset) } }
            .onDeleteCommand(perform: trashSelected)
            .onKeyPress(.return) {
                guard let selected else { return .ignored }
                Editing.open(selected.url)
                return .handled
            }
            .onCopyCommand { selected.map { [.file($0.url)] } ?? [] }
            .overlay {
                if scripts.isEmpty {
                    EmptyState("No Scripts", systemImage: "chevron.left.forwardslash.chevron.right",
                                           description: Text("Make one with New Script."))
                }
            }
            .frame(width: 250)
            Divider()
            Group {
                if let script = selected {
                    ScriptEditor(script: script, onError: { error = $0 }, choosingSymbol: $choosingSymbol).id(script.url)
                } else {
                    EmptyState("No Script Selected", systemImage: "chevron.left.forwardslash.chevron.right",
                                           description: Text("Select a script in the list to change where it shows and how it runs, or make one with New Script."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // A message is about the script it came from: selecting another clears it (a script
        // with unsaved options still says so, below, when selected again).
        .onChange(of: app.scriptSelection) { error = nil }
        .safeAreaInset(edge: .bottom) {
            if let error {
                HStack {
                    Text(error).font(.callout).foregroundStyle(Color.dangerText)
                    Spacer()
                    // Options kept after a failed save can be saved again from here or File ▸ Try Saving Script Options Again.
                    if let selected, app.unsavedScriptManifests[selected.url] != nil {
                        Button("Try Saving Again") { app.request(.saveScriptOptions, in: .scripts) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.bar)
            } else if let selected, app.unsavedScriptManifests[selected.url] != nil {
                // Back at a script whose options couldn't be saved earlier.
                HStack {
                    Text("\(selected.title)’s options haven’t been saved yet.").font(.callout).foregroundStyle(Color.dangerText)
                    Spacer()
                    Button("Try Saving Again") { app.request(.saveScriptOptions, in: .scripts) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.bar)
            }
        }
        .onAppear {
            reload()
            handle(app.paneRequest)
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            reload()
            handle(app.paneRequest)
        }
        .onChange(of: app.publisher.revision) { reload() }
        .onChange(of: app.paneRequest) { handle(app.paneRequest) }
    }

    static func summary(_ script: Script) -> String {
        let kind = script.kind.title.replacingOccurrences(of: " script", with: "")
        let types = script.manifest.extensions.map { $0.joined(separator: ", ") }
        return [kind, types ?? ScriptEditor.requirementTitle(script.manifest.requires).lowercased()].joined(separator: " · ")
    }

    private var selected: Script? { scripts.first { $0.url == selection } }

    private func show(_ error: Error, doing action: String) {
        let problem = Problem(error)
        self.error = "Couldn’t \(action): \(problem.message) \(problem.advice)"
    }

    /// File-menu commands, from the menu bar, when Scripts is the current section.
    private func handle(_ request: AppModel.PaneRequest?) {
        guard isActive else { return }
        switch request {
        case let .newScript(ext): create(ext)
        case .editSelected: if let selected { Editing.open(selected.url) }
        case .revealSelected: if let selected { NSWorkspace.shared.activateFileViewerSelecting([selected.url]) }
        case .trashSelected: trashSelected()
        case .chooseIcon: if selected != nil { choosingSymbol = true }
        default: return
        }
        app.paneRequest = nil
    }

    private func reload() {
        scripts = ScriptCatalog.load()
        if selected == nil { selection = scripts.first?.url }
    }

    private func create(_ ext: String) {
        let folder = ScriptCatalog.folder
        let contents: String = switch ext {
        case "py": "#!/usr/bin/env python3\n# Selected paths arrive in sys.argv[1:].\nimport sys\n\nfor path in sys.argv[1:]:\n    print(path)\n"
        case "applescript": "on run argv\n\t-- argv is the list of selected paths\n\trepeat with p in argv\n\t\tlog p\n\tend repeat\nend run\n"
        default: "#!/bin/bash\n# The selected paths arrive as arguments.\nset -euo pipefail\n\nfor path in \"$@\"; do\n    echo \"$path\"\ndone\n"
        }
        let url = folder.appending(path: UniqueName.make("New Script.\(ext)", in: folder))
        do {
            try Data(contents.utf8).write(to: url)
            if ext != "applescript" {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
            }
            FileUndo.register(JournalEntry(title: "New Script", steps: [.created(path: url.path(percentEncoded: false))]),
                              with: undoManager) { reload() }
            reload()
            selection = url
            error = nil
        } catch {
            show(error, doing: "create the script")
        }
    }

    private func trashSelected() {
        guard let script = selected else { return }
        trash(script)
    }

    /// Moves a script (and its options file) to the Trash; the selection moves on only if it
    /// was this script.
    private func trash(_ script: Script) {
        var steps: [UndoStep] = []
        defer {
            FileUndo.register(JournalEntry(title: "Move Script to Trash", steps: steps), with: undoManager) { reload() }
        }
        do {
            for url in [script.url, ScriptEditor.manifestURL(for: script)]
            where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                if let trashed = trashed as URL? {
                    steps.append(.trashed(original: url.path(percentEncoded: false), trashedAt: trashed.path(percentEncoded: false)))
                }
            }
            if selection == script.url { selection = nil }
            reload()
        } catch {
            show(error, doing: "move \(script.url.lastPathComponent) to the Trash")
        }
    }
}

/// One script’s options, saved to `<script file>.json` as they change.
struct ScriptEditor: View {
    static let defaultSymbol = "chevron.left.forwardslash.chevron.right"

    let script: Script
    let onError: (String?) -> Void
    @State private var manifest: ScriptManifest
    @Environment(\.undoManager) private var undoManager
    @AppStorage("showsScriptEnvironment") private var showsEnvironment = false
    @State private var extensions: String
    /// Kept by the pane, so File ▸ Choose Script Icon… can open the picker.
    @Binding var choosingSymbol: Bool

    init(script: Script, onError: @escaping (String?) -> Void, choosingSymbol: Binding<Bool>) {
        self.script = script
        self.onError = onError
        _choosingSymbol = choosingSymbol
        // Options that couldn't be saved come back as they were left, not as last saved.
        let manifest = AppModel.current?.unsavedScriptManifests[script.url] ?? script.manifest
        _manifest = State(initialValue: manifest)
        _extensions = State(initialValue: (manifest.extensions ?? []).joined(separator: ", "))
    }

    static func manifestURL(for script: Script) -> URL {
        script.url.deletingLastPathComponent().appending(path: script.url.lastPathComponent + ".json")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .readableWidth(620)
            Form {
                Section {
                    Picker("Selection", selection: Binding(get: { manifest.requires == Requirement.none ? nil : manifest.requires },
                                                           set: { manifest.requires = $0 })) {
                        ForEach(Self.requirements, id: \.self) { requirement in
                            Text(Self.requirementTitle(requirement)).tag(requirement)
                        }
                    }
                    VStack(alignment: .trailing, spacing: 3) {
                        TextField("File types", text: $extensions, prompt: .hint("Any"))
                            .onSubmit(saveExtensions)
                            .onChange(of: extensions) { saveExtensions() }
                            .accessibilityIdentifier("script-extensions")
                        Text("Leave empty for any file, or list extensions such as jpg, png.")
                            .font(.caption).foregroundStyle(Color.secondaryText)
                    }
                    LabeledContent("Menus") {
                        HStack(spacing: 6) {
                            ForEach(MenuKind.allCases, id: \.self) { kind in
                                Chip(title: kind.title, isOn: menuBinding(kind))
                                    .disabled(isLastMenu(kind))
                                    .help(isLastMenu(kind) ? "A script shows in at least one menu"
                                          : "Show this script in Finder’s \(kind.title.lowercased()) menu")
                            }
                        }
                    }
                } header: {
                    Text("Shows in Finder’s menu when")
                } footer: {
                    if manifest.requires == nil || manifest.requires == Requirement.none {
                        Text("With nothing selected, it runs on the folder you right-clicked in.").foregroundStyle(Color.secondaryText)
                    }
                }
                Section("When it runs") {
                    Picker("Output window", selection: Binding(get: { manifest.showOutput ?? false },
                                                               set: { manifest.showOutput = $0 ? true : nil })) {
                        Text("Only on Failure").tag(false)
                        Text("Always").tag(true)
                    }
                    .pickerStyle(.segmented).tint(.accentFill)
                }
                Section {
                    // Stays open or closed between scripts and launches.
                    DisclosureGroup("Script environment", isExpanded: $showsEnvironment) {
                        Text("""
                        The selected paths are the arguments, and nothing else.
                        Empty space: the window's folder. Sidebar: the item.
                        """)
                        .font(.callout.monospaced())
                        .foregroundStyle(Color.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .formStyle(.grouped)
            .readableWidth(640)
        }
        // File ▸ Use Default Script Icon, Script Shows For/In and Script Output Window, from the menu bar.
        .onChange(of: AppModel.current?.paneRequest) {
            switch AppModel.current?.paneRequest {
            case .useDefaultIcon: manifest.symbol = nil
            case let .outputWindow(always)?: manifest.showOutput = always ? true : nil
            case let .scriptRequirement(requirement)?: manifest.requires = requirement
            case let .scriptMenu(kind)?: menuBinding(kind).wrappedValue.toggle()
            case .saveScriptOptions?: save()
            default: return
            }
            AppModel.current?.paneRequest = nil
        }
        .onChange(of: manifest) { old, _ in
            save()
            // Edit ▸ Undo puts the options back; undoing sets manifest, which registers Redo.
            undoManager?.registerUndo(withTarget: UndoBox.shared) { _ in
                MainActor.assumeIsolated { manifest = old }
            }
            undoManager?.setActionName("Change Script Options")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { choosingSymbol = true } label: {
                SymbolTile(symbol: manifest.symbol ?? Self.defaultSymbol, color: script.kind.tint, size: 44)
            }
            .buttonStyle(.plain)
            .help("Choose the icon shown in Finder’s menu")
            .accessibilityLabel("Choose icon")
            .popover(isPresented: $choosingSymbol, arrowEdge: .bottom) {
                SymbolPicker(symbol: $manifest.symbol)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Title in Finder’s menu").font(.caption).foregroundStyle(Color.secondaryText)
                // Shows the title Finder uses; emptying it goes back to the file name.
                TextField("Title in Finder’s menu", text: titleBinding, prompt: .hint("Title in Finder’s menu"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("script-title")
                // One line: in a narrow window the file name shortens rather than the line breaking at "·".
                Text("\(script.url.lastPathComponent) · \(script.kind.title)")
                    .font(.callout).foregroundStyle(Color.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Open in \(Editing.editorName)") { edit() }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([script.url]) }
        }
    }

    static let requirements: [Requirement?] = [nil, .selection, .filesOnly, .archives, .exactlyTwoFiles, .exactlyTwoFolders]

    static func requirementTitle(_ requirement: Requirement?) -> String {
        switch requirement {
        case nil, .none?: "Anything"
        case .selection?: "Something Selected"
        case .filesOnly?: "Files Only"
        case .archives?: "Archives"
        case .exactlyTwoFiles?: "Two Files"
        case .exactlyTwoFolders?: "Two Folders"
        }
    }

    /// The script’s title in Finder’s menu: its own, or the file name.
    private var titleBinding: Binding<String> {
        let fileName = script.url.deletingPathExtension().lastPathComponent
        return Binding(get: { manifest.title ?? fileName },
                       set: { value in
                           let trimmed = value.trimmingCharacters(in: .whitespaces)
                           manifest.title = trimmed.isEmpty || trimmed == fileName ? nil : value
                       })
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
                    // At least one stays on (the last checkbox is dimmed); all four is stored as "every menu".
                    guard !menus.isEmpty else { return }
                    manifest.menus = menus.count == MenuKind.allCases.count ? nil : MenuKind.allCases.filter(menus.contains)
                })
    }

    /// The only menu still chosen can't be turned off: a script has to show somewhere.
    private func isLastMenu(_ kind: MenuKind) -> Bool {
        (manifest.menus ?? MenuKind.allCases) == [kind]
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
            AppModel.current?.unsavedScriptManifests[script.url] = nil
        } catch {
            let problem = Problem(error)
            onError("Couldn’t save \(url.lastPathComponent)’s options: \(problem.message) \(problem.advice)")
            AppModel.current?.unsavedScriptManifests[script.url] = manifest
        }
    }

    private func edit() {
        if script.kind == .appleScript || script.kind == .workflow {
            NSWorkspace.shared.open(script.url)  // Script Editor or Automator
        } else {
            Editing.open(script.url)
        }
    }
}

/// A grid of common symbols, plus a field for any other SF Symbol name.
private struct SymbolPicker: View {
    @Binding var symbol: String?
    /// A symbol name being typed; kept when the popover closes, until it names a symbol.
    @MainActor private static var customDraft = ""
    @State private var custom = SymbolPicker.customDraft
    private var customIsSymbol: Bool { NSImage(systemSymbolName: custom, accessibilityDescription: nil) != nil }

    static let symbols = [
        "chevron.left.forwardslash.chevron.right", "terminal", "applescript", "gearshape", "wand.and.stars", "hammer",
        "doc.text", "doc.on.doc", "photo", "film", "music.note", "archivebox", "folder", "tray.and.arrow.down",
        "arrow.triangle.2.circlepath", "arrow.up.arrow.down", "text.magnifyingglass", "number", "tag", "link",
        "globe", "icloud", "bolt", "paperplane", "trash", "scissors", "paintbrush", "crop", "textformat",
        "list.bullet", "checkmark.seal", "lock", "key", "printer", "square.and.arrow.up", "sparkles",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 9), spacing: 6) {
                ForEach(Self.symbols, id: \.self) { name in
                    let words = name.replacingOccurrences(of: ".", with: " ")
                    Button { symbol = name } label: {
                        // The chosen icon has an outline and a check, not only a tint.
                        Image(systemName: name)
                            .frame(width: 30, height: 30)
                            .background(symbol == name ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .overlay {
                                if symbol == name {
                                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 1.5)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if symbol == name {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white, Color.accentColor)
                                        .offset(x: 3, y: 3)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help("Use the \(words) icon")
                    // The chosen icon reads as selected to VoiceOver, not only by its tint.
                    .accessibilityLabel("\(words) icon")
                    .accessibilityAddTraits(symbol == name ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Icons")
            HStack {
                // A visible label, since the prompt disappears once something is typed.
                Text("Symbol name:")
                TextField("Symbol name", text: $custom, prompt: .hint("e.g. tray.full"))
                    .labelsHidden()
                    .onSubmit { if customIsSymbol { symbol = custom } }
                    // Used as soon as it names a symbol, so clicking away doesn't lose it.
                    .onChange(of: custom) {
                        Self.customDraft = customIsSymbol ? "" : custom
                        if customIsSymbol { symbol = custom }
                    }
                Button("Default") { symbol = nil }
            }
            if !custom.isEmpty, !customIsSymbol {
                Text("No symbol has that name. Use a name from the SF Symbols app, such as tray.full.")
                    .font(.callout)
                    .foregroundStyle(Color.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 330)
    }
}

/// A stable target for undo registrations made by views.
final class UndoBox: NSObject, Sendable {
    static let shared = UndoBox()
}

/// Scripts' toolbar (see `MainToolbar`). Its commands go through the same requests as the
/// File menu's.
struct ScriptsToolbar: ToolbarContent {
    let app: AppModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Shell Script") { app.request(.newScript("sh"), in: .scripts) }
                Button("Python Script") { app.request(.newScript("py"), in: .scripts) }
                Button("AppleScript") { app.request(.newScript("applescript"), in: .scripts) }
            } label: {
                Label("New Script", systemImage: "plus")
            }
            .help("Make a new script")
            .accessibilityIdentifier("new-script")
            Button { NSWorkspace.shared.open(ScriptCatalog.folder) } label: {
                Label("Open Scripts Folder", systemImage: "folder")
            }
            .help("Open the Scripts folder in Finder")
            Button { app.request(.trashSelected, in: .scripts) } label: {
                Label("Move to Trash", systemImage: "trash")
            }
            .disabled(app.scriptSelection == nil)
            .help("Move the script to the Trash")
            .accessibilityIdentifier("trash-script")
            Button { app.showGuide(.scripts) } label: { Label("How Scripts Work", systemImage: "questionmark.circle") }
                .help("What a script gets, with an example, in the Command Guide")
        }
    }
}
