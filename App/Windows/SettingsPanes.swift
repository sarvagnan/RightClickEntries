import AppKit
import RightClickEntriesCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: Templates

/// The New File templates, as a grid of file icons: each file is one item in Finder’s
/// New File menu, named after the file.
struct TemplatesPane: View {
    /// Redraws "Open in …" when Settings changes the editor (Editing reads it directly).
    @AppStorage(Editing.editorKey) private var editorPath = ""
    private struct PendingTemplate: Identifiable {
        struct ID: Hashable {
            let batch: UUID
            let index: Int
        }

        let id: ID
        let name: String
    }

    private struct TemplateEntry: Identifiable, Equatable {
        let name: String
        let stem: String
        let ext: String
        let url: URL
        var id: String { name }
    }

    let app: AppModel
    @State private var names: [String] = []
    @State private var entries: [TemplateEntry] = []
    @State private var lastDiskReloadRevision: Int?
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
    @State private var renameInFlight = false
    @State private var keepFailedRenameDraft = false
    @State private var importing = false
    @State private var dropTargeted = false
    @State private var error: String?
    /// How many dropped or chosen files are still being copied in.
    @State private var adding = 0
    /// Placeholder tiles shown while their import batch is pending.
    @State private var pending: [PendingTemplate] = []
    @State private var pendingTrash: Set<String> = []
    /// Why the name being typed can't be used, shown under the field.
    @State private var renameProblem: String?

    private var folder: URL { MenuConfigStore.templatesURL }

    /// An explicit selection takes precedence over a queued file action's result.
    @State private var selectionRevision = 0
    /// Kept in the app model so the File menu can act on it. With ⌘- or ⇧-click more
    /// templates join it (`added`); dragging, copying and Move to Trash take them all.
    private var selection: String? {
        get { app.templateSelection }
        nonmutating set {
            selectionRevision += 1
            selectAutomatically(newValue)
        }
    }
    private func selectAutomatically(_ name: String?) {
        app.templateSelection = name
        added = []
    }
    /// Kept between launches with the anchor, so a multiple selection comes back whole.
    @State private var added: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "templateExtraSelection") ?? [])
    @State private var saveAddedTask: Task<Void, Never>?
    /// The moving end of a ⇧-arrow selection (the anchor is `selection`).
    @State private var cursor: String?
    /// Every selected template, in grid order.
    private var selectedNames: [String] { names.filter { $0 == selection || added.contains($0) } }

    /// A click: ⌘ adds or removes the template, ⇧ selects the run from the last one clicked,
    /// and a plain click selects only it.
    private func click(_ name: String) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command), let current = selection {
            selectionRevision += 1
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
            selectionRevision += 1
            added = Set(names[min(from, to)...max(from, to)]).subtracting([current])
        } else {
            selection = name
        }
    }

    var body: some View {
        let _ = editorPath
        let editorName = Editing.editorName
        let emphasizedSelection = windowIsKey && gridFocused
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 116, maximum: 140), spacing: 14)], spacing: 14) {
                ForEach(entries) { entry in
                    let isSelected = selection == entry.name || added.contains(entry.name)
                    if renaming == entry.name {
                        renamingTile(entry, selected: isSelected)
                    } else {
                        TemplateTile(entry: entry, isSelected: isSelected,
                                     emphasized: isSelected && emphasizedSelection,
                                     editorName: editorName,
                                     onTap: {
                                         guard renaming != entry.name, commitRename() else { return }
                                         click(entry.name)
                                         gridFocused = true
                                     },
                                     onDoubleTap: { Editing.open(entry.url) },
                                     onSelect: { selection = entry.name },
                                     onToggleSelection: {
                                         selectionRevision += 1
                                         if selection == nil {
                                             selection = entry.name
                                         } else if added.contains(entry.name) {
                                             added.remove(entry.name)
                                         } else if selection != entry.name {
                                             added.insert(entry.name)
                                         }
                                     },
                                     onOpen: { Editing.open(entry.url) },
                                     onRename: { startRename(entry.name) },
                                     onDuplicate: { duplicate(entry.name) },
                                     onReveal: { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) },
                                     onTrash: { trash([entry.name]) },
                                     contextGroup: {
                                         let currentlySelected = selection == entry.name || added.contains(entry.name)
                                         return currentlySelected && selectedNames.count > 1 ? selectedNames : [entry.name]
                                     },
                                     onRevealGroup: { group in
                                         NSWorkspace.shared.activateFileViewerSelecting(group.map { folder.appending(path: $0) })
                                     },
                                     onTrashGroup: { trash($0) })
                            .equatable()
                    }
                }
                ForEach(pending) { item in
                    pendingTile(item.name)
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
        .restoringScroll(using: app.scrollOffsets, for: .templates, ready: !names.isEmpty)
        .contentShape(Rectangle())
        .onTapGesture { if commitRename() { selection = nil } }
        // Keyboard: arrows move the selection, Return renames, Delete moves to the Trash, and
        // File ▸ Open in <editor> (⌘O) edits.
        .focusable()
        .focused($gridFocused)
        .onMoveCommand { moveSelection($0, extending: NSEvent.modifierFlags.contains(.shift)) }
        // Edit ▸ Select All selects every template.
        .onCommand(#selector(NSResponder.selectAll(_:))) {
            guard renaming == nil, let first = names.first else { return }
            selectionRevision += 1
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
        .onChange(of: app.paneRequest) { handle(app.paneRequest) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { add(urls) }
        }
        .onAppear { reloadPublishedNames() }
        .onChange(of: isActive, initial: true) { wasActive, active in
            if active {
                reload()
                handle(app.paneRequest)
            } else if wasActive {
                finishRename()
                flushSaveAdded()
            }
        }
        // Closing the window ends the pane.
        .onDisappear {
            finishRename()
            flushSaveAdded()
        }
        .onChange(of: added) { scheduleSaveAdded() }
        .onChange(of: app.publisher.templatesRevision) { reloadPublishedNames() }
        .onChange(of: app.paneFiles.changesInProgress) { reloadPublishedNames() }
    }

    private func scheduleSaveAdded() {
        saveAddedTask?.cancel()
        saveAddedTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            flushSaveAdded()
        }
    }

    private func flushSaveAdded() {
        saveAddedTask?.cancel()
        saveAddedTask = nil
        UserDefaults.standard.set(Array(added), forKey: "templateExtraSelection")
    }

    /// Resumes a rename that was still being typed when the window closed, or that couldn't
    /// be applied when the section was left.
    private func resumeRename() {
        if let draft = app.templateRenameDraft, names.contains(draft.template),
           renaming == nil || renaming == draft.template {
            startRename(draft.template)
            newName = draft.name
            commitRename(keepingDraft: true)
        }
        app.templateRenameDraft = nil
    }

    /// Leaving the section finishes a rename like clicking elsewhere does; a name that can't
    /// be used is kept and comes back with the section.
    private func finishRename() {
        keepFailedRenameDraft = true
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
            selectionRevision += 1
            cursor = names[next]
            added = Set(names[min(anchor, next)...max(anchor, next)]).subtracting([names[anchor]])
        } else {
            cursor = nil
            selection = names[next]
        }
    }

    private func renamingTile(_ entry: TemplateEntry, selected: Bool) -> some View {
        VStack(spacing: 6) {
            FileIcon(url: entry.url, size: 56)
            // A visible label while the field is filled (the prompt disappears once typed in).
            Text("Template name").font(.caption).foregroundStyle(Color.secondaryText)
            TextField("Name", text: $newName, prompt: .hint("Name"))
                .multilineTextAlignment(.center)
                .disabled(renameInFlight)
                .accessibilityLabel("Name of the \(entry.stem) template")
                .onSubmit { commitRename() }
                .onExitCommand { cancelRename() }
                .onChange(of: newName) { renameProblem = nil }
            if let renameProblem {
                Text(renameProblem)
                    .font(.caption).foregroundStyle(Color.dangerText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(entry.ext.isEmpty ? "no extension" : ".\(entry.ext)")
                .font(.caption).foregroundStyle(Color.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .selectionBackground(selected, cornerRadius: 10, emphasized: gridFocused)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(entry.stem), \(entry.ext.isEmpty ? "no extension" : entry.ext) template")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private struct TemplateTile: View, Equatable {
        let entry: TemplateEntry
        let isSelected: Bool
        let emphasized: Bool
        let editorName: String
        let onTap: () -> Void
        let onDoubleTap: () -> Void
        let onSelect: () -> Void
        let onToggleSelection: () -> Void
        let onOpen: () -> Void
        let onRename: () -> Void
        let onDuplicate: () -> Void
        let onReveal: () -> Void
        let onTrash: () -> Void
        let contextGroup: () -> [String]
        let onRevealGroup: ([String]) -> Void
        let onTrashGroup: ([String]) -> Void

        nonisolated static func == (lhs: TemplateTile, rhs: TemplateTile) -> Bool {
            lhs.entry == rhs.entry
                && lhs.isSelected == rhs.isSelected
                && lhs.emphasized == rhs.emphasized
                && lhs.editorName == rhs.editorName
        }

        var body: some View {
            tileContent
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .selectionBackground(isSelected, cornerRadius: 10, emphasized: emphasized)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onDoubleTap)
                .onTapGesture(perform: onTap)
                // Drag templates out to put copies of them in Finder or another app.
                .draggable(containerItemID: entry.name)
                // One element for VoiceOver: the template's name, whether it's selected, and its actions.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(entry.stem), \(entry.ext.isEmpty ? "no extension" : entry.ext) template")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { onSelect() }
                .accessibilityAction(named: isSelected ? "Remove from Selection" : "Add to Selection", onToggleSelection)
                .accessibilityAction(named: "Open in \(editorName)", onOpen)
                .accessibilityAction(named: "Rename", onRename)
                .accessibilityAction(named: "Duplicate", onDuplicate)
                .accessibilityAction(named: "Show in Finder", onReveal)
                .accessibilityAction(named: "Move to Trash", onTrash)
                .contextMenu { contextMenuContent }
        }

        private var tileContent: some View {
            let nameBackground: Color = if isSelected {
                emphasized ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
            } else {
                .clear
            }
            return VStack(spacing: 6) {
                FileIcon(url: entry.url, size: 56)
                Text(entry.stem)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                    // Like a selected name in Finder: accent while the grid has focus, gray when not.
                    .background(nameBackground, in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(isSelected && emphasized ? .white : .primary)
                Text(entry.ext.isEmpty ? "no extension" : ".\(entry.ext)")
                    .font(.caption).foregroundStyle(Color.secondaryText)
            }
        }

        @ViewBuilder
        private var contextMenuContent: some View {
            // On a template in a multiple selection, the commands that can act on several do.
            let group = contextGroup()
            if group.count == 1 {
                Button("Open in \(editorName)", action: onOpen)
                Button("Rename…", action: onRename)
                Button("Duplicate", action: onDuplicate)
            }
            Button("Show in Finder") { onRevealGroup(group) }
            Divider()
            Button(group.count == 1 ? "Move to Trash" : "Move \(group.count) Templates to Trash") { onTrashGroup(group) }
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

    private func reloadPublishedNames() {
        let publishedNames = app.publisher.currentContext().templates
        guard app.paneFiles.changesInProgress == 0, lastDiskReloadRevision != app.publisher.templatesRevision,
              publishedNames != names else { return }
        applyNames(publishedNames)
    }

    private func reload() {
        keepFailedRenameDraft = false
        app.paneFiles.enqueue {
            await reloadFromDisk()
            if isActive, !keepFailedRenameDraft { resumeRename() }
        }
    }

    private func readNames() async -> [String] {
        let folder = folder
        return await Task.detached(priority: .userInitiated) { Templates.list(in: folder) }.value
    }

    private func reloadFromDisk() async {
        let revision = app.publisher.templatesRevision
        applyDiskNames(await readNames(), at: revision)
    }

    private func applyDiskNames(_ names: [String], at revision: Int) {
        lastDiskReloadRevision = revision
        if app.paneFiles.changesInProgress == 0, app.publisher.templatesRevision != revision {
            applyNames(app.publisher.currentContext().templates)
        } else {
            applyNames(names)
        }
    }

    private func applyNames(_ names: [String]) {
        self.names = names
        let folder = folder
        entries = names.map { name in
            let url = folder.appending(path: name)
            return TemplateEntry(name: name, stem: (name as NSString).deletingPathExtension,
                                 ext: url.pathExtension, url: url)
        }
        if let selection, !names.contains(selection) { selectAutomatically(nil) }
        added.formIntersection(names)
    }

    /// Copies the files in off the main thread (a big file takes a while), showing progress
    /// under the grid meanwhile.
    private func add(_ urls: [URL]) {
        let folder = folder
        let sources = urls.filter { $0.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL }
        guard !sources.isEmpty else { return }
        let batch = UUID()
        adding += sources.count
        pending += sources.enumerated().map { index, source in
            PendingTemplate(id: .init(batch: batch, index: index), name: source.lastPathComponent)
        }
        let selectionAtStart = selectionRevision
        let undoManager = undoManager
        app.paneFiles.enqueue(changingFiles: true) {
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
            let (created, addedNames, failure) = await app.jobs.track(title) { await copying() }
            adding -= sources.count
            pending.removeAll { $0.id.batch == batch }
            recordUndo(created.count == 1 ? "Add Template" : "Add Templates", created, with: undoManager)
            if let failure { show(failure, doing: "add the template") } else { error = nil }
            await refreshAfterChange()
            // Everything just added is selected, so it can be moved on together, unless a
            // different template was chosen while they were copying.
            if let first = addedNames.first, selectionRevision == selectionAtStart {
                selectAutomatically(first)
                added = Set(addedNames.dropFirst())
            }
        }
    }

    /// Edit ▸ Undo for a change to the Templates folder.
    /// After Undo or Redo, the first of `select` that exists is selected, so the restored
    /// template is the one in view.
    private func recordUndo(_ title: String, _ steps: [UndoStep], with undoManager: UndoManager?, select: [String] = []) {
        FileUndo.register(JournalEntry(title: title, steps: steps), with: undoManager, on: app.paneFiles) {
            let selectionAtStart = selectionRevision
            return { entry in
                guard let entry else { return nil }
                let (inverse, failures) = await Task.detached(priority: .userInitiated) { Undo.reverse(entry) }.value
                app.publisher.catalogChanged()
                let revision = app.publisher.templatesRevision
                let names = await readNames()
                applyDiskNames(names, at: revision)
                if selectionRevision == selectionAtStart, let name = select.first(where: names.contains) {
                    selectAutomatically(name)
                }
                if let failure = failures.first {
                    error = "Couldn’t finish \(entry.title): \(failure.message)"
                } else {
                    error = nil
                }
                return inverse
            }
        }
    }

    private func refreshAfterChange() async {
        app.publisher.catalogChanged()
        await reloadFromDisk()
    }

    private func show(_ error: Error, doing action: String) {
        let problem = Problem(error)
        self.error = "Couldn’t \(action): \(problem.message) \(problem.advice)"
    }

    private func startRename(_ name: String) {
        guard !renameInFlight, !pendingTrash.contains(name) else { return }
        selection = name
        newName = (name as NSString).deletingPathExtension
        renameProblem = nil
        renaming = name
    }

    private func cancelRename() {
        guard !renameInFlight else { return }
        renaming = nil
        renameProblem = nil
    }

    /// Renames the file; the extension stays unless a new one is typed. A name that can't be
    /// used keeps the field open with the reason under it, and returns false.
    @discardableResult
    private func commitRename(keepingDraft: Bool = false) -> Bool {
        guard let old = renaming else { return true }
        guard !renameInFlight else { return true }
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
        if keepingDraft {
            if names.contains(target) {
                renameProblem = "There’s already a template called \(target). Type a different name, or press Escape."
            }
            return false
        }
        let from = folder.appending(path: old)
        let to = folder.appending(path: target)
        let undoManager = undoManager
        renameInFlight = true
        app.templateRenaming = false
        app.paneFiles.enqueue(changingFiles: true) {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try FileManager.default.moveItem(at: from, to: to) }
            }.value
            renameInFlight = false
            switch result {
            case .success:
                recordUndo("Rename Template", [.renamed(from: from.path(percentEncoded: false), to: to.path(percentEncoded: false))],
                           with: undoManager, select: [old, target])
                cancelRename()
                if selection == old { selectAutomatically(target) }
                error = nil
                await refreshAfterChange()
            case let .failure(failure):
                if keepFailedRenameDraft {
                    app.templateRenameDraft = (old, newName)
                    cancelRename()
                } else {
                    app.templateRenaming = true
                    if (failure as NSError).code == NSFileWriteFileExistsError {
                        renameProblem = "There’s already a template called \(target). Type a different name, or press Escape."
                    } else {
                        let problem = Problem(failure)
                        renameProblem = "Couldn’t rename it: \(problem.message) \(problem.advice)"
                    }
                }
            }
        }
        return true
    }

    private func duplicate(_ name: String) {
        guard !pendingTrash.contains(name), !renameInFlight || renaming != name else { return }
        let folder = folder
        let selectionAtStart = selectionRevision
        let undoManager = undoManager
        app.paneFiles.enqueue(changingFiles: true) {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let copy = UniqueName.make(name, in: folder)
                    try FileManager.default.copyItem(at: folder.appending(path: name), to: folder.appending(path: copy))
                    return copy
                }
            }.value
            switch result {
            case let .success(copy):
                recordUndo("Duplicate Template", [.created(path: folder.appending(path: copy).path(percentEncoded: false))],
                           with: undoManager, select: [copy, name])
                if selectionRevision == selectionAtStart { selectAutomatically(copy) }
                error = nil
                await refreshAfterChange()
            case let .failure(failure):
                show(failure, doing: "duplicate \(name)")
            }
        }
    }

    private func trash(_ group: [String]) {
        guard !renameInFlight || !group.contains(where: { $0 == renaming }) else { return }
        let group = group.filter { !pendingTrash.contains($0) }
        guard !group.isEmpty else { return }
        pendingTrash.formUnion(group)
        let folder = folder
        let undoManager = undoManager
        app.paneFiles.enqueue(changingFiles: true) {
            let (steps, failed) = await Task.detached(priority: .userInitiated) { () -> ([UndoStep], (String, Error)?) in
                var steps: [UndoStep] = []
                for name in group {
                    let url = folder.appending(path: name)
                    do {
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                        if let trashed = trashed as URL? {
                            steps.append(.trashed(original: url.path(percentEncoded: false), trashedAt: trashed.path(percentEncoded: false)))
                        }
                    } catch {
                        return (steps, (name, error))
                    }
                }
                return (steps, nil)
            }.value
            recordUndo(steps.count == 1 ? "Move Template to Trash" : "Move \(steps.count) Templates to Trash",
                       steps, with: undoManager, select: group)
            if let (name, failure) = failed {
                show(failure, doing: "move \(name) to the Trash")
            } else {
                error = nil
            }
            await refreshAfterChange()
            pendingTrash.subtract(group)
        }
    }
}

// MARK: Shortcuts

struct ShortcutsPane: View {
    let app: AppModel

    var body: some View {
        let combos = app.hotKeys.combos
        Form {
            Section {
                ForEach(HotKeyCommand.available, id: \.self) { command in
                    LabeledContent {
                        HStack(spacing: 4) {
                            ShortcutRecorder(combo: Binding(get: { combos[command] },
                                                            set: { app.hotKeys.combos[command] = $0 }),
                                             name: "Shortcut for \(command.title)")
                                .frame(width: 170)
                            // Delete while recording does the same; this makes it visible.
                            Button { app.hotKeys.combos[command] = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(Color.secondaryText)
                            }
                            .buttonStyle(.borderless)
                            .disabled(combos[command] == nil)
                            .opacity(combos[command] == nil ? 0 : 1)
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
    @AppStorage(ConfigPublisher.compareToolKey) private var compareTool = ""
    @AppStorage(Editing.editorKey) private var editorPath = ""
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?
    @State private var copied = false
    @State private var installed: Installed?
    @State private var activationRevision = 0

    /// The apps and tools this pane offers.
    private struct Installed: Equatable, Sendable {
        var terminals: [AppRef]
        var editors: [AppRef]
        /// The known editors on this Mac, which Open in Editor's list starts with.
        let knownEditors: [String]
        let compareTools: [CompareTool]
        let sevenZip: String?

        nonisolated static func lookUp() -> Installed {
            Installed(terminals: ConfigPublisher.installedTerminals(), editors: ConfigPublisher.installedEditors(),
                      knownEditors: ConfigPublisher.knownEditorPaths(),
                      compareTools: CompareTool.installed, sevenZip: Archiver.sevenZipPath())
        }
    }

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
            // Developer ID edition only, once it has an updater (AppUpdates).
            if app.updates.isAvailable {
                Section("Updates") {
                    @Bindable var updates = app.updates
                    Toggle(isOn: $updates.automaticallyChecks) {
                        Text("Check for updates automatically")
                        Text("Once a day, RightClickEntries asks GitHub whether a newer version is out. The request carries only the app’s version, nothing about you or this Mac. Check for Updates… in the RightClickEntries menu checks now.").foregroundStyle(Color.secondaryText)
                    }
                    .accessibilityIdentifier("automatic-update-checks")
                }
            }
            Section("Apps") {
                if let installed {
                    Picker("Open in Terminal uses", selection: choosingOther($terminalPath, choose: chooseTerminal)) {
                        ForEach(installed.terminals, id: \.path) { terminal in
                            Text(terminal.name).tag(terminal.path)
                        }
                        Divider()
                        Text("Other…").tag(Self.other)
                    }
                    .accessibilityIdentifier("terminal-app")
                    .onChange(of: terminalPath) { app.publisher.publish() }
                    if installed.compareTools.isEmpty {
                        LabeledContent("Compare files with") {
                            Text("Install FileMerge (Xcode), Kaleidoscope, BBEdit, VS Code or Beyond Compare").foregroundStyle(Color.secondaryText)
                        }
                    } else {
                        Picker("Compare files with", selection: $compareTool) {
                            ForEach(installed.compareTools, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                        }
                        .onChange(of: compareTool) { app.publisher.publish() }
                    }
                    Picker(selection: choosingOther($editorPath, choose: chooseEditor)) {
                        Text("TextEdit").tag("")
                        ForEach(installed.editors.filter { $0.name != "TextEdit" }, id: \.path) {
                            Text($0.name).tag($0.path)
                        }
                        Divider()
                        Text("Other…").tag(Self.other)
                    } label: {
                        Text("Edit scripts and templates with")
                        Text("Text files always open here, never in their default app, which for a shell script could run it.").foregroundStyle(Color.secondaryText)
                    }
                    .accessibilityIdentifier("editor-app")
                } else {
                    ProgressView("Looking for installed apps…")
                }
            }
            if let installed {
                OpenInEditorSection(app: app, known: installed.knownEditors, resolvedApps: installed.editors) {
                    // Apps added there are choices for editing scripts too.
                    Task {
                        let editors = await Task.detached(priority: .userInitiated) { ConfigPublisher.installedEditors() }.value
                        if self.installed?.editors != editors { self.installed?.editors = editors }
                    }
                }
            }
            if let installed {
                Section("Optional tools") {
                    LabeledContent {
                        if let path = installed.sevenZip {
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
        }
        .formStyle(.grouped)
        .readableWidth()
        .onAppear {
            opensAtLogin = SMAppService.mainApp.status == .enabled
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activationRevision += 1
        }
        // Keep the last choices visible while Launch Services and the file system are queried.
        .task(id: activationRevision) { [activationRevision] in
            guard !Task.isCancelled else { return }
            let now = await Task.detached(priority: .userInitiated) { Installed.lookUp() }.value
            guard !Task.isCancelled, activationRevision == self.activationRevision else { return }
            if now != installed { installed = now }
            if terminalPath.isEmpty { terminalPath = (now.terminals.first ?? .terminal).path }
            if compareTool.isEmpty, let tool = now.compareTools.first { compareTool = tool.rawValue }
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

    /// The Other… item's tag: it opens a panel for any app instead of being chosen.
    private static let other = "\u{0}other"

    private func choosingOther(_ path: Binding<String>, choose: @escaping () -> Void) -> Binding<String> {
        Binding { path.wrappedValue } set: { if $0 == Self.other { choose() } else { path.wrappedValue = $0 } }
    }

    // Tasks, so the panel opens once the pop-up menu has closed.
    private func chooseTerminal() {
        Task {
            guard let chosen = await ConfigPublisher.chooseApp(prompt: "Choose", message: "Choose the app Open in Terminal opens folders in.") else { return }
            if installed?.terminals.contains(where: { $0.path == chosen.path }) == false { installed?.terminals.append(chosen) }
            terminalPath = chosen.path
        }
    }

    private func chooseEditor() {
        Task {
            guard let chosen = await ConfigPublisher.chooseApp(prompt: "Choose", message: "Choose the app scripts and templates open in.") else { return }
            if installed?.editors.contains(where: { $0.path == chosen.path }) == false { installed?.editors.append(chosen) }
            editorPath = chosen.path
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

/// Settings ▸ General ▸ Open in Editor: the apps in Finder's Open in Editor submenu, in order,
/// each with a switch and Remove. Rows are dragged to reorder; VoiceOver gets Move Up and Move
/// Down instead.
private struct OpenInEditorSection: View {
    let app: AppModel
    /// The known editors on this Mac, in their default order.
    let known: [String]
    /// Editors already resolved off-main by `GeneralSettings`, used to seed caches without disk I/O.
    let resolvedApps: [AppRef]
    let changed: () -> Void
    @State private var list = ConfigPublisher.editorList()
    @State private var rows: [Row] = []
    @State private var appCache: [String: AppRef] = [:]
    @State private var existsCache: Set<String> = []
    @State private var activeKnown: [String] = []
    /// The row a dragged app would land beside; "" for the end.
    @State private var dropTarget: String?
    @State private var dragging: String?
    @State private var confirmingReset = false

    private struct Row: Identifiable, Equatable {
        let app: AppRef
        let isOn: Bool
        var id: String { app.path }
    }

    private var activeApps: [AppRef] { rows.filter(\.isOn).map(\.app) }

    var body: some View {
        Section {
            Text("Finder’s Open in Editor submenu lists the apps turned on here, in this order. Drag to reorder.")
                .foregroundStyle(Color.secondaryText)
            ForEach(rows) { row in
                let isDropTarget = dropTarget == row.id && dragging != row.id
                let dropEdge = isDropTarget ? insertionEdge(at: row.id) : .top
                OpenInEditorRow(row: row, isDropTarget: isDropTarget, dropEdge: dropEdge,
                                onToggle: { toggle(row.id, isOn: $0) },
                                onMove: { move(row.id, by: $0) },
                                onRemove: { remove(row.id) },
                                onDragStart: { dragging = row.id },
                                onDrop: { drop($0, before: row.id) },
                                onTarget: { target(row.id, $0) })
                    .equatable()
            }
            HStack {
                Spacer()
                Button("Reset") { confirmingReset = true }
                    .accessibilityIdentifier("open-in-editor-reset")
                Button("Add App…", action: add)
                    .accessibilityIdentifier("open-in-editor-add")
            }
            .overlay(alignment: .top) { dropLine(for: "") }
            .dropDestination(for: String.self) { paths, _ in drop(paths, before: nil) } isTargeted: { target("", $0) }
        } header: {
            Text("Open in Editor")
        }
        .onAppear(perform: syncFromResolved)
        .onChange(of: known) { syncFromResolved() }
        .onChange(of: resolvedApps) { syncFromResolved() }
        .confirmationDialog("Reset Open in Editor?", isPresented: $confirmingReset) {
            Button("Reset", role: .destructive) {
                list = EditorList()
                ConfigPublisher.saveEditorList(nil)
                reload()
                app.publisher.openInEditorChanged(activeApps)
                changed()
            }
        } message: {
            Text("The list goes back to the editors found on this Mac, all turned on, in the default order.")
        }
    }

    private struct OpenInEditorRow: View, Equatable {
        let row: Row
        let isDropTarget: Bool
        let dropEdge: Alignment
        let onToggle: (Bool) -> Void
        let onMove: (Int) -> Void
        let onRemove: () -> Void
        let onDragStart: () -> Void
        let onDrop: ([String]) -> Bool
        let onTarget: (Bool) -> Void

        nonisolated static func == (lhs: OpenInEditorRow, rhs: OpenInEditorRow) -> Bool {
            lhs.row == rhs.row && lhs.isDropTarget == rhs.isDropTarget && lhs.dropEdge == rhs.dropEdge
        }

        var body: some View {
            let name = row.app.name
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(Color.secondaryText)
                    .accessibilityHidden(true)
                FileIcon(url: URL(filePath: row.app.path), size: 20)
                    .accessibilityHidden(true)
                Toggle(isOn: Binding(get: { row.isOn }, set: { onToggle($0) })) {
                    Text(name).foregroundStyle(row.isOn ? Color.primary : Color.secondaryText)
                }
                .accessibilityIdentifier("open-in-editor-\(name)")
                .accessibilityActions {
                    Button("Move Up") { onMove(-1) }
                    Button("Move Down") { onMove(1) }
                    Button("Remove", action: onRemove)
                }
                Button(action: onRemove) {
                    Image(systemName: "minus.circle").foregroundStyle(Color.secondaryText)
                }
                .buttonStyle(.borderless)
                .help("Remove \(name) from Open in Editor")
                .accessibilityLabel("Remove \(name)")
                .accessibilityIdentifier("open-in-editor-remove-\(name)")
            }
            .overlay(alignment: dropEdge) {
                if isDropTarget {
                    Capsule().fill(Color.accentColor).frame(height: 3)
                        .offset(y: dropEdge == .top ? -6 : 6)
                        .accessibilityHidden(true)
                }
            }
            // A container, so the switch and Remove keep their own identifiers.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("open-in-editor-row-\(name)")
            .draggable(row.id) {
                Label(name, systemImage: "line.3.horizontal").padding(4).onAppear(perform: onDragStart)
            }
            .dropDestination(for: String.self) { paths, _ in onDrop(paths) } isTargeted: { onTarget($0) }
        }
    }

    /// Where a dragged row would land: above the row, or below it when moving down.
    @ViewBuilder private func dropLine(for id: String) -> some View {
        if dropTarget == id, dragging != id {
            Capsule().fill(Color.accentColor).frame(height: 3)
                .offset(y: insertionEdge(at: id) == .top ? -6 : 6)
                .accessibilityHidden(true)
        }
    }

    private func insertionEdge(at target: String) -> Alignment {
        guard let dragging, let from = rows.firstIndex(where: { $0.id == dragging }),
              let to = rows.firstIndex(where: { $0.id == target }), from < to else { return .top }
        return .bottom
    }

    private func target(_ id: String, _ isTargeted: Bool) {
        if isTargeted {
            dropTarget = id
        } else if dropTarget == id {
            dropTarget = nil
        }
    }

    /// Only this list's own rows can be dropped here. Dropped on a row further down, an app
    /// lands below it; further up, above it.
    private func drop(_ paths: [String], before target: String?) -> Bool {
        defer { dropTarget = nil; dragging = nil }
        guard let path = paths.first, let from = rows.firstIndex(where: { $0.id == path }) else { return false }
        var before = target
        if let target, let to = rows.firstIndex(where: { $0.id == target }), from < to {
            before = rows.indices.contains(to + 1) ? rows[to + 1].id : nil
        }
        reorder(path, before: before)
        return true
    }

    private func move(_ id: String, by offset: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard rows.indices.contains(destination) else { return }
        // In front of the row above, or of the one after the row below.
        let target = offset < 0 ? rows[destination].id : rows.indices.contains(destination + 1) ? rows[destination + 1].id : nil
        reorder(id, before: target)
    }

    private func toggle(_ id: String, isOn: Bool) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].isOn != isOn else { return }
        let cached = existsCache
        list.setOn(isOn, for: id, known: activeKnown, exists: { cached.contains($0) })
        rows[index] = Row(app: rows[index].app, isOn: isOn)
        ConfigPublisher.saveEditorList(list)
        app.publisher.openInEditorChanged(activeApps)
    }

    private func reorder(_ path: String, before target: String?) {
        let cached = existsCache
        list.move(path, before: target, known: activeKnown, exists: { cached.contains($0) })
        rebuildRowsFromCache()
        ConfigPublisher.saveEditorList(list)
        app.publisher.openInEditorChanged(activeApps)
    }

    private func remove(_ id: String) {
        let cached = existsCache
        list.remove(id, known: activeKnown, exists: { cached.contains($0) })
        ConfigPublisher.saveEditorList(list)
        rebuildRowsFromCache()
        app.publisher.openInEditorChanged(activeApps)
        changed()
    }

    private func add() {
        Task {
            guard let chosen = await ConfigPublisher.chooseApp(prompt: "Add", message: "Choose an app for Finder’s Open in Editor submenu.") else { return }
            appCache[chosen.path] = chosen
            existsCache.insert(chosen.path)
            let cached = existsCache
            list.add(chosen.path, known: activeKnown, exists: { cached.contains($0) })
            ConfigPublisher.saveEditorList(list)
            rebuildRowsFromCache()
            app.publisher.openInEditorChanged(activeApps)
            changed()
        }
    }

    private func syncFromResolved() {
        activeKnown = known
        appCache = Dictionary(resolvedApps.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        existsCache = Set(resolvedApps.map(\.path))
        reload()
    }

    private func rebuildRowsFromCache() {
        let cached = existsCache
        rows = list.shown(known: activeKnown, exists: { cached.contains($0) }).compactMap { entry in
            appCache[entry.path].map { Row(app: $0, isOn: entry.isOn) }
        }
    }

    private func reload() {
        let checkExists: (String) -> Bool = { path in
            if existsCache.contains(path) { return true }
            if ConfigPublisher.appExists(path) {
                existsCache.insert(path)
                return true
            }
            return false
        }
        let shown = list.shown(known: activeKnown, exists: checkExists)
        rows = shown.compactMap { entry in
            if let cached = appCache[entry.path] {
                return Row(app: cached, isOn: entry.isOn)
            }
            guard let resolved = ConfigPublisher.app(at: entry.path) else { return nil }
            appCache[entry.path] = resolved
            existsCache.insert(entry.path)
            return Row(app: resolved, isOn: entry.isOn)
        }
    }
}
