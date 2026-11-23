import AppKit
import RightClickEntriesCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: Templates

/// The New File templates, as a grid of file icons: each file is one item in Finder’s
/// New File menu, named after the file.
struct TemplatesPane: View {
    let app: AppModel
    @State private var names: [String] = []
    @State private var renaming: String? {
        didSet { app.templateRenaming = renaming != nil }
    }
    @State private var columns = 1
    @Environment(\.undoManager) private var undoManager
    @Environment(\.controlActiveState) private var activeState
    /// Templates is the main window's current section (panes stay alive while hidden).
    @Environment(\.isActivePane) private var isActive

    private var windowIsKey: Bool { activeState == .key || activeState == .active }
    @State private var typeSelect = TypeSelect()
    @FocusState private var gridFocused: Bool
    @State private var newName = ""
    @State private var importing = false
    @State private var dropTargeted = false
    @State private var error: String?
    /// How many dropped or chosen files are still being copied in.
    @State private var adding = 0
    /// Their names, shown as placeholder tiles where they'll appear.
    @State private var pending: [String] = []
    /// Why the name being typed can't be used, shown under the field.
    @State private var renameProblem: String?
    /// How far the grid was scrolled, kept between launches.
    @AppStorage("templatesScrollOffset") private var savedOffset = 0.0
    @State private var position = ScrollPosition()

    private var folder: URL { MenuConfigStore.templatesURL }

    /// Kept in the app model so the File menu can act on it. With ⌘- or ⇧-click more
    /// templates join it (`added`); dragging, copying and Move to Trash take them all.
    private var selection: String? {
        get { app.templateSelection }
        nonmutating set {
            app.templateSelection = newValue
            added = []
        }
    }
    /// Kept between launches with the anchor, so a multiple selection comes back whole.
    @State private var added: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "templateExtraSelection") ?? []) {
        didSet { UserDefaults.standard.set(Array(added), forKey: "templateExtraSelection") }
    }
    /// The moving end of a ⇧-arrow selection (the anchor is `selection`).
    @State private var cursor: String?
    /// Every selected template, in grid order.
    private var selectedNames: [String] { names.filter { $0 == selection || added.contains($0) } }

    /// A click: ⌘ adds or removes the template, ⇧ selects the run from the last one clicked,
    /// and a plain click selects only it.
    private func click(_ name: String) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command), let current = selection {
            if name == current {
                let rest = selectedNames.filter { $0 != name }
                app.templateSelection = rest.first
                added = Set(rest.dropFirst())
            } else if added.contains(name) {
                added.remove(name)
            } else {
                added.insert(name)
            }
        } else if flags.contains(.shift), let current = selection,
                  let from = names.firstIndex(of: current), let to = names.firstIndex(of: name) {
            added = Set(names[min(from, to)...max(from, to)]).subtracting([current])
        } else {
            selection = name
        }
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 116, maximum: 140), spacing: 14)], spacing: 14) {
                ForEach(names, id: \.self) { name in
                    tile(name)
                }
                ForEach(pending, id: \.self) { name in
                    pendingTile(name)
                }
                addTile
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Templates")
            .padding(20)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                columns = max(1, Int((width - 40 + 14) / (116 + 14)))
            }
            Group {
                if adding > 0 {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Adding \(adding == 1 ? "a template" : "\(adding) templates")…")
                    }
                } else {
                    Text(error ?? "Choosing a template under New File in Finder puts a copy of it in that folder. The file’s name is the menu title.")
                }
            }
                .font(.callout)
                .foregroundStyle(error == nil ? Color.secondaryText : Color.dangerText)
                // About 75 characters a line, however wide the window.
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, y in savedOffset = y }
        .onAppear { if savedOffset > 0 { position.scrollTo(y: savedOffset) } }
        .contentShape(Rectangle())
        .onTapGesture { if commitRename() { selection = nil } }
        // Keyboard: arrows move the selection, Return renames, Delete moves to the Trash, and
        // File ▸ Open in <editor> (⌘O) edits.
        .focusable()
        .focused($gridFocused)
        .onMoveCommand { moveSelection($0, extending: NSEvent.modifierFlags.contains(.shift)) }
        // Edit ▸ Select All selects every template.
        .onCommand(Selector(("selectAll:"))) {
            guard renaming == nil, let first = names.first else { return }
            if selection == nil { app.templateSelection = first }
            added = Set(names).subtracting([selection ?? first])
        }
        .onKeyPress(.return) {
            guard renaming == nil, let selection else { return .ignored }
            startRename(selection)
            return .handled
        }
        .onDeleteCommand { if renaming == nil, !selectedNames.isEmpty { trash(selectedNames) } }
        .onKeyPress(characters: .alphanumerics) { press in
            guard renaming == nil,
                  let index = typeSelect.match(press.characters, in: names.map { ($0 as NSString).deletingPathExtension })
            else { return .ignored }
            selection = names[index]
            return .handled
        }
        .onCopyCommand {
            guard renaming == nil else { return [] }
            return selectedNames.map { .file(folder.appending(path: $0)) }
        }
        // Dragging a selected template drags every selected one.
        .dragContainer(for: URL.self, itemID: \.lastPathComponent) { ids in ids.map { folder.appending(path: $0) } }
        .dragContainerSelection(selectedNames)
        .dropDestination(for: URL.self) { urls, _ in
            add(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .onAppear { handle(app.paneRequest) }
        .onChange(of: app.paneRequest) { handle(app.paneRequest) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { add(urls) }
        }
        .onAppear {
            reload()
            if isActive { resumeRename() }
        }
        .onChange(of: isActive) { _, active in
            if active {
                reload()
                resumeRename()
                handle(app.paneRequest)
            } else {
                finishRename()
            }
        }
        // Closing the window ends the pane.
        .onDisappear { finishRename() }
        .onChange(of: app.publisher.revision) { reload() }
    }

    /// Resumes a rename that was still being typed when the window closed, or that couldn't
    /// be applied when the section was left.
    private func resumeRename() {
        if let draft = app.templateRenameDraft, names.contains(draft.template) {
            startRename(draft.template)
            newName = draft.name
            commitRename(keepingDraft: true)
        }
        app.templateRenameDraft = nil
    }

    /// Leaving the section finishes a rename like clicking elsewhere does; a name that can't
    /// be used is kept and comes back with the section.
    private func finishRename() {
        if let old = renaming, !commitRename() { app.templateRenameDraft = (old, newName) }
    }

    /// File-menu commands, from the menu bar, when Templates is the current section.
    private func handle(_ request: AppModel.PaneRequest?) {
        guard isActive else { return }
        switch request {
        case .addTemplates: importing = true
        case .editSelected: if let selection { Editing.open(folder.appending(path: selection)) }
        case .revealSelected: if !selectedNames.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(selectedNames.map { folder.appending(path: $0) }) }
        case .renameSelected: if let selection { startRename(selection) }
        case .duplicateSelected: if let selection { duplicate(selection) }
        case .trashSelected: if !selectedNames.isEmpty { trash(selectedNames) }
        default: return
        }
        app.paneRequest = nil
    }

    /// Arrows move the selection; with ⇧ they extend it from where it started, as in Finder.
    private func moveSelection(_ direction: MoveCommandDirection, extending: Bool = false) {
        guard !names.isEmpty, renaming == nil else { return }
        guard let anchor = selection.flatMap(names.firstIndex(of:)) else {
            selection = names.first
            return
        }
        let current = extending ? (cursor.flatMap(names.firstIndex(of:)) ?? anchor) : anchor
        let step = switch direction {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        @unknown default: 0
        }
        let next = current + step
        guard names.indices.contains(next) else { return }
        if extending {
            cursor = names[next]
            added = Set(names[min(anchor, next)...max(anchor, next)]).subtracting([names[anchor]])
        } else {
            cursor = nil
            selection = names[next]
        }
    }

    private func tile(_ name: String) -> some View {
        let url = folder.appending(path: name)
        let selected = selection == name || added.contains(name)
        return VStack(spacing: 6) {
            FileIcon(url: url, size: 56)
            if renaming == name {
                // A visible label while the field is filled (the prompt disappears once typed in).
                Text("Template name").font(.caption).foregroundStyle(Color.secondaryText)
                TextField("Name", text: $newName, prompt: .hint("Name"))
                    .multilineTextAlignment(.center)
                    .accessibilityLabel("Name of the \((name as NSString).deletingPathExtension) template")
                    .onSubmit { commitRename() }
                    .onExitCommand { cancelRename() }
                    .onChange(of: newName) { renameProblem = nil }
                if let renameProblem {
                    Text(renameProblem)
                        .font(.caption).foregroundStyle(Color.dangerText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text((name as NSString).deletingPathExtension)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                    // Like a selected name in Finder: accent while the grid has focus, gray when not.
                    .background(selected ? (windowIsKey && gridFocused ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(selected && windowIsKey && gridFocused ? .white : .primary)
            }
            Text(url.pathExtension.isEmpty ? "no extension" : ".\(url.pathExtension)")
                .font(.caption).foregroundStyle(Color.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .selectionBackground(selected, cornerRadius: 10, emphasized: gridFocused)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { Editing.open(url) }
        .onTapGesture {
            guard renaming != name, commitRename() else { return }
            click(name)
            gridFocused = true
        }
        // Drag templates out to put copies of them in Finder or another app.
        .draggable(containerItemID: name)
        // One element for VoiceOver: the template's name, whether it's selected, and its actions.
        // While it's being renamed, its name field is reachable instead.
        .accessibilityElement(children: renaming == name ? .contain : .ignore)
        .accessibilityLabel("\((name as NSString).deletingPathExtension), \(url.pathExtension.isEmpty ? "no extension" : url.pathExtension) template")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection = name }
        .accessibilityAction(named: selected ? "Remove from Selection" : "Add to Selection") {
            if selection == nil { selection = name } else if added.contains(name) { added.remove(name) } else if selection != name { added.insert(name) }
        }
        .accessibilityAction(named: "Open in \(Editing.editorName)") { Editing.open(url) }
        .accessibilityAction(named: "Rename") { startRename(name) }
        .accessibilityAction(named: "Duplicate") { duplicate(name) }
        .accessibilityAction(named: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        .accessibilityAction(named: "Move to Trash") { trash([name]) }
        .contextMenu {
            // On a template in a multiple selection, the commands that can act on several do.
            let group = selected && selectedNames.count > 1 ? selectedNames : [name]
            if group.count == 1 {
                Button("Open in \(Editing.editorName)") { Editing.open(url) }
                Button("Rename…") { startRename(name) }
                Button("Duplicate") { duplicate(name) }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(group.map { folder.appending(path: $0) }) }
            Divider()
            Button(group.count == 1 ? "Move to Trash" : "Move \(group.count) Templates to Trash") { trash(group) }
        }
    }

    /// A file still being copied in: its name with a spinner, where its tile will appear.
    private func pendingTile(_ name: String) -> some View {
        VStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.secondaryText)
        .frame(maxWidth: .infinity, minHeight: 104)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Adding \(name)")
    }

    private var addTile: some View {
        Button { importing = true } label: {
            // While files are dragged over the grid, the tile changes more than its colour: it
            // fills, its outline turns solid and heavier, and it says what releasing will do.
            VStack(spacing: 4) {
                Image(systemName: dropTargeted ? "plus.circle.fill" : "plus").font(.title2)
                Text(dropTargeted ? "Release to add" : "Drop files here\nor click to add").font(.caption).multilineTextAlignment(.center)
            }
            .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 104)
            .background {
                RoundedRectangle(cornerRadius: 10).fill(dropTargeted ? Color.accentColor.opacity(0.12) : .clear)
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: dropTargeted ? 2.5 : 1.5, dash: dropTargeted ? [] : [5, 4]))
                    .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.5))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add template")
    }

    private func reload() {
        names = Templates.list(in: folder)
        if let selection, !names.contains(selection) { self.selection = nil }
        added.formIntersection(names)
    }

    /// Copies the files in off the main thread (a big file takes a while), showing progress
    /// under the grid meanwhile.
    private func add(_ urls: [URL]) {
        let folder = folder
        let sources = urls.filter { $0.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL }
        guard !sources.isEmpty else { return }
        adding += sources.count
        pending += sources.map(\.lastPathComponent)
        let selectionAtStart = selection
        Task {
            let copying = { await Task.detached { () -> ([UndoStep], [String], Error?) in
                var created: [UndoStep] = []
                var names: [String] = []
                do {
                    for source in sources {
                        let name = UniqueName.make(source.lastPathComponent) {
                            FileManager.default.fileExists(atPath: folder.appending(path: $0).path(percentEncoded: false))
                        }
                        try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
                        created.append(.created(path: folder.appending(path: name).path(percentEncoded: false)))
                        names.append(name)
                    }
                    return (created, names, nil)
                } catch {
                    return (created, names, error)
                }
            }.value }
            // Shows in progress, and Quit asks, while big files copy in.
            let title = sources.count == 1 ? "Add Template" : "Add \(sources.count) Templates"
            let (created, addedNames, failure) = if let jobs = AppModel.current?.jobs {
                await jobs.track(title) { await copying() }
            } else {
                await copying()
            }
            adding -= sources.count
            pending.removeAll { name in sources.contains { $0.lastPathComponent == name } }
            recordUndo(created.count == 1 ? "Add Template" : "Add Templates", created)
            if let failure { show(failure, doing: "add the template") } else { error = nil }
            reload()
            // Everything just added is selected, so it can be moved on together, unless a
            // different template was chosen while they were copying.
            if let first = addedNames.first, selection == selectionAtStart {
                selection = first
                added = Set(addedNames.dropFirst())
            }
        }
    }

    /// Edit ▸ Undo for a change to the Templates folder.
    /// After Undo or Redo, the first of `select` that exists is selected, so the restored
    /// template is the one in view.
    private func recordUndo(_ title: String, _ steps: [UndoStep], select: [String] = []) {
        FileUndo.register(JournalEntry(title: title, steps: steps), with: undoManager) {
            reload()
            if let name = select.first(where: names.contains) { selection = name }
        }
    }

    private func show(_ error: Error, doing action: String) {
        let problem = Problem(error)
        self.error = "Couldn’t \(action): \(problem.message) \(problem.advice)"
    }

    private func startRename(_ name: String) {
        selection = name
        newName = (name as NSString).deletingPathExtension
        renameProblem = nil
        renaming = name
    }

    private func cancelRename() {
        renaming = nil
        renameProblem = nil
    }

    /// Renames the file; the extension stays unless a new one is typed. A name that can't be
    /// used keeps the field open with the reason under it, and returns false.
    @discardableResult
    private func commitRename(keepingDraft: Bool = false) -> Bool {
        guard let old = renaming else { return true }
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        let ext = (old as NSString).pathExtension
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains(":") else {
            renameProblem = trimmed.isEmpty ? "Type a name, or press Escape to keep “\((old as NSString).deletingPathExtension)”."
                                            : "Names can’t contain “/” or “:”. Remove it, or press Escape."
            return false
        }
        let target = (trimmed as NSString).pathExtension.isEmpty && !ext.isEmpty ? "\(trimmed).\(ext)" : trimmed
        guard target != old else {
            cancelRename()
            return true
        }
        guard !FileManager.default.fileExists(atPath: folder.appending(path: target).path(percentEncoded: false)) else {
            renameProblem = "There’s already a template called \(target). Type a different name, or press Escape."
            return false
        }
        if keepingDraft { return false }
        do {
            try FileManager.default.moveItem(at: folder.appending(path: old), to: folder.appending(path: target))
            recordUndo("Rename Template", [.renamed(from: folder.appending(path: old).path(percentEncoded: false),
                                                     to: folder.appending(path: target).path(percentEncoded: false))],
                       select: [old, target])
            cancelRename()
            selection = target
            error = nil
            reload()
            return true
        } catch {
            // The typed name stays in the field, with the reason under it, ready to try again.
            let problem = Problem(error)
            renameProblem = "Couldn’t rename it: \(problem.message) \(problem.advice)"
            return false
        }
    }

    private func duplicate(_ name: String) {
        do {
            let copy = UniqueName.make(name, in: folder)
            try FileManager.default.copyItem(at: folder.appending(path: name), to: folder.appending(path: copy))
            recordUndo("Duplicate Template", [.created(path: folder.appending(path: copy).path(percentEncoded: false))],
                       select: [copy, name])
            selection = copy
            error = nil
            reload()
        } catch {
            show(error, doing: "duplicate \(name)")
        }
    }

    private func trash(_ group: [String]) {
        var steps: [UndoStep] = []
        defer {
            if !steps.isEmpty {
                recordUndo(steps.count == 1 ? "Move Template to Trash" : "Move \(steps.count) Templates to Trash", steps, select: group)
            }
            reload()
        }
        for name in group {
            do {
                var trashed: NSURL?
                try FileManager.default.trashItem(at: folder.appending(path: name), resultingItemURL: &trashed)
                if let trashed = trashed as URL? {
                    steps.append(.trashed(original: folder.appending(path: name).path(percentEncoded: false),
                                          trashedAt: trashed.path(percentEncoded: false)))
                }
                error = nil
            } catch {
                show(error, doing: "move \(name) to the Trash")
                return
            }
        }
    }
}

// MARK: Shortcuts

struct ShortcutsPane: View {
    let app: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(HotKeyCommand.available, id: \.self) { command in
                    LabeledContent {
                        HStack(spacing: 4) {
                            ShortcutRecorder(combo: Binding(get: { app.hotKeys.combos[command] },
                                                            set: { app.hotKeys.combos[command] = $0 }),
                                             name: "Shortcut for \(command.title)",
                                             startRequested: app.recordShortcutFor == command,
                                             started: { app.recordShortcutFor = nil })
                                .frame(width: 170)
                            // Delete while recording does the same; this makes it visible.
                            Button { app.hotKeys.combos[command] = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(Color.secondaryText)
                            }
                            .buttonStyle(.borderless)
                            .disabled(app.hotKeys.combos[command] == nil)
                            .opacity(app.hotKeys.combos[command] == nil ? 0 : 1)
                            .help("Remove this shortcut")
                            .accessibilityLabel("Remove the shortcut for \(command.title)")
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(command.title)
                                if app.hotKeys.unavailable.contains(command) {
                                    Text("Another app already uses this shortcut. Pick a different one.")
                                        .font(.caption).foregroundStyle(Color.warningText)
                                }
                            }
                        } icon: {
                            // A fixed width, so every title starts at the same x whatever the symbol's width.
                            Image(systemName: command.builtIn?.symbol ?? "macwindow").foregroundStyle(Color.secondaryText)
                                .frame(width: 20)
                        }
                    }
                }
            } header: {
                Text("Work in any app. All but Open RightClickEntries act on Finder’s selection.")
            } footer: {
                Text("The first use asks for permission to control Finder.").foregroundStyle(Color.secondaryText)
            }
            Section("Services") {
                LabeledContent("RightClickEntries’ five Services can have shortcuts too") {
                    Button("Open Keyboard Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .windowMenu("Settings", Self.tabItems(app, selected: .shortcuts) + [
            .divider("shortcuts"),
            // Each row's ⓧ button.
            .menu("Remove Shortcut", enabled: !app.hotKeys.combos.isEmpty,
                  HotKeyCommand.available.filter { app.hotKeys.combos[$0] != nil }.map { command in
                      .button(command.title) { app.hotKeys.combos[command] = nil }
                  }),
        ])
    }

    /// The window's General and Shortcuts tabs, as menu commands.
    static func tabItems(_ app: AppModel, selected: AppModel.SettingsTab) -> [WindowMenu.Item] {
        [
            .toggle("General", isOn: selected == .general) { app.showSettings(.general) },
            .toggle("Shortcuts", isOn: selected == .shortcuts) { app.showSettings(.shortcuts) },
            // Each row's Record Shortcut button: shows the row and starts recording; type the keys.
            .menu("Record Shortcut For", HotKeyCommand.available.map { command in
                WindowMenu.Item(id: "record-\(command.rawValue)", title: command.title, action: {
                    app.showSettings(.shortcuts)
                    app.recordShortcutFor = command
                })
            }),
        ]
    }
}

extension HotKeyCommand {
    /// The Finder command it runs; nil for Open RightClickEntries.
    var builtIn: BuiltIn? {
        switch self {
        case .openWindow: nil
        case .copyPath: .copyPath
        case .batchRename: .rename
        case .checksums: .checksums
        case .showSizes: .showSizes
        case .compressZIP: .compress
        case .openInTerminal: .openInTerminal
        }
    }
}

// MARK: General

struct GeneralSettings: View {
    let app: AppModel
    @AppStorage("showsMenuBarItem") private var showsMenuBarItem = true
    @AppStorage("keepsInDock") private var keepsInDock = false
    @AppStorage(ConfigPublisher.terminalPathKey) private var terminalPath = ""
    @AppStorage(AppModel.verifyCopiesKey) private var verifyCopies = false
    @AppStorage(ConfigPublisher.compareToolKey) private var compareTool = ""
    @AppStorage(Editing.editorKey) private var editorPath = ""
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $opensAtLogin) {
                    Text("Open at login")
                    Text(loginNote ?? "Keeps shortcuts, Services and the menu bar item ready. Otherwise RightClickEntries starts the first time you use its Finder menu.").foregroundStyle(Color.secondaryText)
                }
                .onChange(of: opensAtLogin) { setOpensAtLogin(opensAtLogin) }
                Toggle(isOn: $keepsInDock) {
                    Text("Keep in Dock")
                    Text("Otherwise RightClickEntries shows in the Dock only while one of its windows is open.").foregroundStyle(Color.secondaryText)
                }
                .onChange(of: keepsInDock) { app.windows.updateActivationPolicy() }
                Toggle(isOn: $showsMenuBarItem) {
                    Text("Show in menu bar")
                    Text("Undo, progress and the Command Guide are one click away there. Without it, open RightClickEntries from Applications, Spotlight or its shortcut; long operations still show their progress in a window.").foregroundStyle(Color.secondaryText)
                }
            }
            Section("Apps") {
                Picker("Open in Terminal uses", selection: $terminalPath) {
                    ForEach(ConfigPublisher.installedApps(ConfigPublisher.knownTerminals), id: \.path) { terminal in
                        Text(terminal.name).tag(terminal.path)
                    }
                }
                .onChange(of: terminalPath) { app.publisher.publish() }
                if CompareTool.installed.isEmpty {
                    LabeledContent("Compare files with") {
                        Text("Install FileMerge (Xcode), Kaleidoscope, BBEdit, VS Code or Beyond Compare").foregroundStyle(Color.secondaryText)
                    }
                } else {
                    Picker("Compare files with", selection: $compareTool) {
                        ForEach(CompareTool.installed, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    .onChange(of: compareTool) { app.publisher.publish() }
                }
                Picker(selection: $editorPath) {
                    Text("TextEdit").tag("")
                    ForEach(ConfigPublisher.installedApps(ConfigPublisher.knownEditors).filter { $0.name != "TextEdit" }, id: \.path) {
                        Text($0.name).tag($0.path)
                    }
                } label: {
                    Text("Edit scripts and templates with")
                    Text("Text files always open here, never in their default app, which for a shell script could run it.").foregroundStyle(Color.secondaryText)
                }
                LabeledContent {
                    Text(ConfigPublisher.installedApps(ConfigPublisher.knownEditors).map(\.name).joined(separator: ", "))
                        .foregroundStyle(Color.secondaryText)
                } label: {
                    Text("Editors in Open in Editor")
                    Text("Finder’s Open in Editor submenu lists the editors found on this Mac.").foregroundStyle(Color.secondaryText)
                }
            }
            Section("Copying") {
                Toggle(isOn: $verifyCopies) {
                    Text("Verify copies")
                    Text("Compare SHA-256 checksums after Copy To and Move To. Slower for big files.").foregroundStyle(Color.secondaryText)
                }
            }
            Section("Optional tools") {
                LabeledContent {
                    if let path = Archiver.sevenZipPath() {
                        Text(path).foregroundStyle(Color.secondaryText)
                    } else {
                        HStack {
                            Text("Not installed").foregroundStyle(Color.secondaryText)
                            Button(copied ? "Copied" : "Copy Install Command") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(HealthMonitor.sevenZipInstall, forType: .string)
                                copied = true
                            }
                        }
                    }
                } label: {
                    Text("7-Zip")
                    Text("Adds 7z and password-protected archives to Compress.").foregroundStyle(Color.secondaryText)
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .windowMenu("Settings", ShortcutsPane.tabItems(app, selected: .general) + [
            .divider("general"),
            .toggle("Open at Login", isOn: opensAtLogin) { opensAtLogin.toggle() },
            .toggle("Keep in Dock", isOn: keepsInDock) { keepsInDock.toggle() },
            .toggle("Show in Menu Bar", isOn: showsMenuBarItem) { showsMenuBarItem.toggle() },
            .divider("apps"),
            .menu("Open in Terminal Uses", ConfigPublisher.installedApps(ConfigPublisher.knownTerminals).map { terminal in
                WindowMenu.Item(id: "terminal-\(terminal.path)", title: terminal.name, checked: terminalPath == terminal.path,
                                action: { terminalPath = terminal.path })
            }),
            .menu("Compare Files With", enabled: !CompareTool.installed.isEmpty, CompareTool.installed.map { tool in
                .toggle(tool.title, isOn: compareTool == tool.rawValue) { compareTool = tool.rawValue }
            }),
            .menu("Edit Scripts and Templates With", [.toggle("TextEdit", isOn: editorPath.isEmpty) { editorPath = "" }]
                  + ConfigPublisher.installedApps(ConfigPublisher.knownEditors).filter { $0.name != "TextEdit" }.map { editor in
                      WindowMenu.Item(id: "editor-\(editor.path)", title: editor.name, checked: editorPath == editor.path,
                                      action: { editorPath = editor.path })
                  }),
            .toggle("Verify Copies", isOn: verifyCopies) { verifyCopies.toggle() },
            .divider("tools"),
            .button("Copy 7-Zip Install Command", enabled: Archiver.sevenZipPath() == nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(HealthMonitor.sevenZipInstall, forType: .string)
                copied = true
            },
        ])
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
                ? "Allow RightClickEntries in System Settings ▸ General ▸ Login Items to finish." : nil
        } catch {
            loginNote = "Couldn’t change the login item: \(error.localizedDescription) Try again, or add RightClickEntries in System Settings ▸ General ▸ Login Items & Extensions."
            opensAtLogin = service.status == .enabled
        }
    }
}

/// Templates' toolbar (see `MainToolbar`).
struct TemplatesToolbar: ToolbarContent {
    let app: AppModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { app.request(.addTemplates, in: .templates) } label: { Label("Add Files…", systemImage: "plus") }
                .help("Add files as templates")
            Button { app.openTemplatesFolder() } label: { Label("Open Templates Folder", systemImage: "folder") }
                .help("Open the Templates folder in Finder")
            Button { app.showGuide(.newFile) } label: { Label("How Templates Work", systemImage: "questionmark.circle") }
                .help("What counts as a template and what New File makes, in the Command Guide")
        }
    }
}
