import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI
import UniformTypeIdentifiers
import os

/// Opens scripts and templates for editing in the app chosen in General.
enum Editing {
    nonisolated static let editorKey = "scriptEditorPath"

    /// The chosen editor, or TextEdit when none is set or it's gone.
    @MainActor static var editorURL: URL { editor(at: chosenPath).url }

    /// Its name, for messages. Views use `name(ofEditor:)`.
    @MainActor static var editorName: String { name(ofEditor: chosenPath) }

    /// The name for "Open in …" buttons and menu items. A view passes its own
    /// `@AppStorage(editorKey)` value: SwiftUI redraws a view only for settings its body reads.
    @MainActor static func name(ofEditor path: String) -> String { editor(at: path).name }

    private static var chosenPath: String { UserDefaults.standard.string(forKey: editorKey) ?? "" }

    /// Looked up once per choice of editor: these are read while drawing (template tiles, the
    /// script editor, menus), and the lookup asks the file system and Launch Services. Checked
    /// again before opening a file, in case the app was removed.
    @MainActor private static var cached: (path: String, url: URL, name: String)?

    @MainActor private static func editor(at path: String) -> (url: URL, name: String) {
        if let cached, cached.path == path { return (cached.url, cached.name) }
        let url = !path.isEmpty && FileManager.default.fileExists(atPath: path)
            ? URL(filePath: path) : NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")!
        let name = FileManager.default.displayName(atPath: url.path(percentEncoded: false)).replacingOccurrences(of: ".app", with: "")
        cached = (path, url, name)
        return (url, name)
    }

    /// Text files open in the editor, never their default app: double-clicking a `.sh` can run it.
    /// Anything else (a Pages template, say) opens the usual way.
    @MainActor static func open(_ url: URL) {
        if let cached, !FileManager.default.fileExists(atPath: cached.url.path(percentEncoded: false)) { self.cached = nil }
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

/// Keeps edits and Undo attached to the script URL even when its editor leaves the window.
@MainActor @Observable
final class ScriptOptions {
    private nonisolated static let writeQueue = DispatchQueue(
        label: "com.sarvagnan.RightClickEntries.script-options", qos: .userInitiated
    )

    struct FileChange: Sendable {
        let script: URL
        let manifest: ScriptManifest?

        func savePending() -> Result<Void, Error>? {
            manifest.map { manifest in
                ScriptOptions.writeQueue.sync { Result { try ScriptOptions.write(manifest, for: script) } }
            }
        }
    }

    private struct CompletedWrite: Sendable {
        let script: URL
        let generation: Int
        let manifest: ScriptManifest
        let result: Result<Void, Error>
    }

    private let publisher: ConfigPublisher
    private let fileActions: PaneFileActions
    private let fileAccess: FileAccess
    /// The App Store edition can read its scripts but needs the home folder allowed to change
    /// them. The panel is up, or it was turned down: later edits then show the failed save and
    /// Try Saving Again, rather than asking every time.
    @ObservationIgnored private var askingForAccess = false
    @ObservationIgnored private var accessDeclined = false
    private var pending: [URL: ScriptManifest] = [:]
    private var writing: [URL: (generation: Int, manifest: ScriptManifest)] = [:]
    private var fileChanges: [URL: FileChange] = [:]
    private var failures: [URL: (manifest: ScriptManifest, message: String, generation: Int)] = [:]
    /// A switched editor can reopen before the saved catalog has been published.
    private var saved: [URL: ScriptManifest] = [:]
    /// Keeps the pane's latest disk reload in sync with the File menu and delayed draft commits.
    private var diskSnapshot: (revision: Int, manifests: [URL: ScriptManifest])?
    @ObservationIgnored private var writeGeneration = 0
    @ObservationIgnored private var latestGeneration: [URL: Int] = [:]
    @ObservationIgnored private let completedWrites = OSAllocatedUnfairLock<[CompletedWrite]>(initialState: [])
    @ObservationIgnored private var draftCommitters: [URL: @MainActor () -> Void] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var publication: Task<Void, Never>?

    init(publisher: ConfigPublisher, fileActions: PaneFileActions, fileAccess: FileAccess) {
        self.publisher = publisher
        self.fileActions = fileActions
        self.fileAccess = fileAccess
    }

    func draft(for url: URL) -> ScriptManifest? {
        pending[url] ?? fileChanges[url]?.manifest ?? writing[url]?.manifest ?? failures[url]?.manifest ?? saved[url]
    }

    func updateDiskSnapshot(_ scripts: [Script], revision: Int) {
        diskSnapshot = (revision, Dictionary(uniqueKeysWithValues: scripts.map { ($0.url, $0.manifest) }))
    }

    /// Resolves the manifest currently displayed for `url`, honoring a freshly reloaded disk
    /// snapshot over an older publisher cache so the pane, File menu, and delayed draft commits agree.
    func liveManifest(for url: URL) -> ScriptManifest? {
        if let draft = draft(for: url) { return draft }
        if let snapshot = diskSnapshot,
           snapshot.revision == publisher.scriptsRevision || fileActions.changesInProgress > 0,
           let manifest = snapshot.manifests[url] {
            return manifest
        }
        return publisher.scriptManifest(for: url)
    }

    /// Resolves the latest manifest for `url`. Prefers `fallback` when the pane is displaying a
    /// freshly reloaded disk snapshot that is newer than the publisher's cached catalog.
    func currentManifest(for url: URL, fallback: ScriptManifest, preferFallback: Bool) -> ScriptManifest {
        if let draft = draft(for: url) { return draft }
        if preferFallback { return fallback }
        return liveManifest(for: url) ?? fallback
    }

    var failedURLs: [URL] { Array(failures.keys) }

    var failedRevisions: [URL: Int] { failures.mapValues(\.generation) }

    func error(for url: URL) -> String? { failures[url]?.message }

    func isChangingFile(_ url: URL) -> Bool { fileChanges[url] != nil }

    func change(_ manifest: ScriptManifest, from old: ScriptManifest, for url: URL, undoManager: UndoManager?) {
        let reversing = undoManager?.isUndoing == true || undoManager?.isRedoing == true
        guard manifest != old, reversing || !isChangingFile(url) else { return }
        pending[url] = manifest
        if let undoManager {
            let register = { [weak undoManager] in
                undoManager?.registerUndo(withTarget: self) { [weak undoManager] options in
                    MainActor.assumeIsolated {
                        options.change(old, from: manifest, for: url, undoManager: undoManager)
                    }
                }
                undoManager?.setActionName("Change Script Options")
            }
            if fileActions.changesInProgress > 0, !reversing {
                fileActions.enqueue(changingFiles: true) { register() }
            } else {
                register()
            }
        }
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            if Edition.isAppStore, !accessDeclined {
                // While the panel is up, its answer saves every edit made meanwhile.
                guard !askingForAccess else { return }
                await askForAccess()
            }
            flushPendingAsync()
        }
    }

    private func askForAccess() async {
        askingForAccess = true
        accessDeclined = !(await fileAccess.ensure([ScriptCatalog.folder], for: "save script options"))
        askingForAccess = false
    }

    private func flushPendingAsync() {
        saveTask?.cancel()
        saveTask = nil
        for url in Array(pending.keys) { flushPending(for: url) }
    }

    func registerDraftCommitter(for url: URL, commit: @escaping @MainActor () -> Void) {
        draftCommitters[url] = commit
    }

    func unregisterDraftCommitter(for url: URL) {
        draftCommitters.removeValue(forKey: url)
    }

    func commitDraft(for url: URL) {
        draftCommitters[url]?()
    }

    /// Synchronous flush for app quit and pane deactivation so failures are reported immediately.
    func flushPending() {
        for commit in Array(draftCommitters.values) { commit() }
        saveTask?.cancel()
        saveTask = nil
        Self.writeQueue.sync {}
        drainCompletedWrites()
        for url in Array(pending.keys) {
            guard !isChangingFile(url), let manifest = pending.removeValue(forKey: url) else { continue }
            writeGeneration += 1
            let generation = writeGeneration
            latestGeneration[url] = generation
            let result = Self.writeQueue.sync { Result { try Self.write(manifest, for: url) } }
            finishSave(result, manifest: manifest, for: url, generation: generation)
        }
    }

    func flushPending(for url: URL) {
        draftCommitters[url]?()
        guard !isChangingFile(url), let manifest = pending.removeValue(forKey: url) else { return }
        saveAsync(manifest, for: url)
    }

    func retry(_ url: URL) {
        guard Edition.isAppStore else { return saveAgain(url) }
        guard !askingForAccess else { return }
        Task {
            await askForAccess()
            // Access covers the whole folder, so anything else that failed can be saved too.
            for failed in Set(accessDeclined ? [url] : failedURLs + [url]) { saveAgain(failed) }
        }
    }

    private func saveAgain(_ url: URL) {
        guard !isChangingFile(url) else { return }
        if let manifest = pending.removeValue(forKey: url) ?? failures[url]?.manifest {
            saveAsync(manifest, for: url)
        }
    }

    /// Take the pending edit before selection changes can flush it on the main actor.
    func beginFileChange(for script: URL, onlyWithPendingOptions: Bool = false) -> FileChange? {
        guard !isChangingFile(script) else { return nil }
        draftCommitters[script]?()
        guard !onlyWithPendingOptions || pending[script] != nil else { return nil }
        let change = FileChange(script: script, manifest: pending.removeValue(forKey: script))
        fileChanges[script] = change
        return change
    }

    func finishFileChange(_ change: FileChange, save: Result<Void, Error>?) {
        if let manifest = change.manifest {
            if let save {
                writeGeneration += 1
                let generation = writeGeneration
                latestGeneration[change.script] = generation
                finishSave(save, manifest: manifest, for: change.script, generation: generation)
            } else if pending[change.script] == nil {
                pending[change.script] = manifest
            }
        }
        fileChanges[change.script] = nil
        if pending[change.script] != nil { scheduleSave() }
    }

    nonisolated static func manifestURL(for script: URL) -> URL {
        script.deletingLastPathComponent().appending(path: script.lastPathComponent + ".json")
    }

    private func saveAsync(_ manifest: ScriptManifest, for script: URL) {
        writeGeneration += 1
        let generation = writeGeneration
        latestGeneration[script] = generation
        writing[script] = (generation, manifest)
        Self.writeQueue.async { [weak self] in
            let result = Result { try Self.write(manifest, for: script) }
            guard let self else { return }
            self.completedWrites.withLock {
                $0.append(CompletedWrite(script: script, generation: generation, manifest: manifest, result: result))
            }
            Task { @MainActor [weak self] in
                self?.drainCompletedWrites()
            }
        }
    }

    private func drainCompletedWrites() {
        let completed = completedWrites.withLock { queue -> [CompletedWrite] in
            let drained = queue
            queue.removeAll(keepingCapacity: true)
            return drained
        }
        for item in completed {
            if writing[item.script]?.generation == item.generation {
                writing[item.script] = nil
            }
            finishSave(item.result, manifest: item.manifest, for: item.script, generation: item.generation)
        }
    }

    private nonisolated static func write(_ manifest: ScriptManifest, for script: URL) throws {
        let url = Self.manifestURL(for: script)
        // An external removal may have happened since the edit or Undo was queued.
        _ = try FileManager.default.attributesOfItem(atPath: script.path(percentEncoded: false))
        if manifest == ScriptManifest() {
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: url)
            }
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: url, options: .atomic)
        }
    }

    private func finishSave(_ result: Result<Void, Error>, manifest: ScriptManifest, for script: URL, generation: Int) {
        guard latestGeneration[script] == generation else { return }
        switch result {
        case .success:
            failures[script] = nil
            saved[script] = manifest

            // Request publication even if the directory watcher hasn't delivered the write yet.
            // The watcher and editor share the same worker and debounce window.
            let refresh = publisher.catalogChanged()
            publication?.cancel()
            publication = Task { [weak self] in
                await refresh.value
                guard !Task.isCancelled else { return }
                self?.saved.removeAll()
                self?.publication = nil
            }
        case let .failure(error):
            let problem = Problem(error)
            failures[script] = (manifest, "Couldn’t save \(script.lastPathComponent)’s options: \(problem.message) \(problem.advice)", generation)
        }
    }
}

/// Lists the scripts in the Scripts folder and edits each one’s options (its `.json` file).
struct ScriptsPane: View {
    @State private var choosingSymbol = false
    /// Names the editor in "Open in …".
    @AppStorage(Editing.editorKey) private var editorPath = ""
    let app: AppModel
    @Environment(\.undoManager) private var undoManager
    /// Scripts is the main window's current section (panes stay alive while hidden).
    @Environment(\.isActivePane) private var isActive
    @FocusState private var listFocused: Bool
    @State private var diskScripts: [Script] = []
    @State private var lastDiskReloadRevision: Int?
    @State private var error: (selection: URL?, message: String)?
    @State private var selectionRevision = 0
    /// A clicked script, highlighted before its editor is built.
    @State private var pendingScript: PendingSelection<URL?>?

    /// Kept in the app model so the File menu can act on it.
    private var selection: URL? {
        get { app.scriptSelection }
        nonmutating set { app.scriptSelection = newValue }
    }

    private var showingDiskScripts: Bool {
        lastDiskReloadRevision == app.publisher.scriptsRevision
            || (lastDiskReloadRevision != nil && app.paneFiles.changesInProgress > 0)
    }

    private var scripts: [Script] {
        // A local action can read disk before the publisher finishes its refresh.
        showingDiskScripts ? diskScripts : app.publisher.currentContext().scripts
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { selection }, set: selectFromList).highlightingFirst($pendingScript)) {
                ForEach(scripts, id: \.url) { script in
                    HStack(spacing: 9) {
                        SymbolTile(symbol: script.manifest.symbol ?? ScriptEditor.defaultSymbol, color: script.kind.tint, size: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(script.title)
                            Text.facts(Self.summary(script)).font(.caption).rowSecondaryText().lineLimit(1)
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
                    Button("Open in \(Editing.name(ofEditor: editorPath))") { Editing.open(script.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([script.url]) }
                    Divider()
                    Button("Move to Trash") { trash(script) }
                }
            } primaryAction: { urls in
                urls.first.map(Editing.open)
            }
            .restoringScroll(using: app.scrollOffsets, for: .scripts, ready: !scripts.isEmpty)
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
                    ScriptEditor(app: app, script: script, fromDiskSnapshot: showingDiskScripts,
                                 choosingSymbol: $choosingSymbol).id(script.url)
                        .disabled(app.scriptOptions.isChangingFile(script.url))
                } else {
                    EmptyState("No Script Selected", systemImage: "chevron.left.forwardslash.chevron.right",
                                           description: Text("Select a script in the list to change where it shows and how it runs, or make one with New Script."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Clear a command error when selecting another script. Save errors follow their URLs.
        .onChange(of: app.scriptSelection) { _, selection in
            if error?.selection != selection { error = nil }
        }
        .safeAreaInset(edge: .bottom) {
            let saveError = selected.flatMap { app.scriptOptions.error(for: $0.url) }
            if let error = error?.message ?? saveError {
                HStack {
                    Text(error).font(.callout).foregroundStyle(Color.dangerText)
                    Spacer()
                    // Options kept after a failed save can be saved again from here or File ▸ Try Saving Script Options Again.
                    if saveError != nil {
                        Button("Try Saving Again") { app.request(.saveScriptOptions, in: .scripts) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.bar)
            }
        }
        .onChange(of: isActive, initial: true) { wasActive, active in
            guard active else {
                if wasActive { app.scriptOptions.flushPending() }
                return
            }
            reload()
            handle(app.paneRequest)
        }
        .onChange(of: app.publisher.scriptsRevision) {
            if app.paneFiles.changesInProgress == 0 { selectAvailableScript() }
        }
        .onChange(of: app.paneFiles.changesInProgress) { _, count in
            if count == 0 { selectAvailableScript() }
        }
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
        self.error = (selection, "Couldn’t \(action): \(problem.message) \(problem.advice)")
    }

    /// File-menu commands, from the menu bar, when Scripts is the current section.
    private func handle(_ request: AppModel.PaneRequest?) {
        guard isActive else { return }
        switch request {
        case let .newScript(ext): withAccess(to: "create scripts") { create(ext) }
        case .editSelected: if let selected { Editing.open(selected.url) }
        case .revealSelected: if let selected { NSWorkspace.shared.activateFileViewerSelecting([selected.url]) }
        case .trashSelected: trashSelected()
        case .chooseIcon: if selected != nil { choosingSymbol = true }
        default: return
        }
        app.paneRequest = nil
    }

    private func reload() {
        app.paneFiles.enqueue { await reloadFromDisk() }
    }

    private func reloadFromDisk() async {
        let revision = app.publisher.scriptsRevision
        diskScripts = await Task.detached(priority: .userInitiated) { ScriptCatalog.load() }.value
        lastDiskReloadRevision = revision
        app.scriptOptions.updateDiskSnapshot(diskScripts, revision: revision)
        selectAvailableScript()
    }

    private func refreshAfterChange() async {
        app.publisher.catalogChanged()
        await reloadFromDisk()
    }

    private func selectAvailableScript() {
        if selected == nil { selection = scripts.first?.url }
    }

    private func selectFromList(_ url: URL?) {
        guard url != selection else { return }
        selectionRevision += 1
        selection = url
    }

    /// The App Store edition can read its Scripts folder, but asks for the home folder before
    /// the first change there. Does nothing if that's cancelled.
    private func withAccess(to purpose: String, _ change: @escaping @MainActor () -> Void) {
        guard Edition.isAppStore else { return change() }
        Task {
            if await app.fileAccess.ensure([ScriptCatalog.folder], for: purpose) { change() }
        }
    }

    private func create(_ ext: String) {
        let contents: String = switch ext {
        case "py": "#!/usr/bin/env python3\n# Selected paths arrive in sys.argv[1:].\nimport sys\n\nfor path in sys.argv[1:]:\n    print(path)\n"
        case "applescript": "on run argv\n\t-- argv is the list of selected paths\n\trepeat with p in argv\n\t\tlog p\n\tend repeat\nend run\n"
        default: "#!/bin/bash\n# The selected paths arrive as arguments.\nset -euo pipefail\n\nfor path in \"$@\"; do\n    echo \"$path\"\ndone\n"
        }
        let selectionAtStart = selectionRevision
        let change = selection.flatMap { app.scriptOptions.beginFileChange(for: $0, onlyWithPendingOptions: true) }
        let undoManager = undoManager
        app.paneFiles.enqueue(changingFiles: true) {
            let (created, failure) = await Task.detached(priority: .userInitiated) { () -> (URL?, Error?) in
                let folder = ScriptCatalog.folder
                let url = folder.appending(path: UniqueName.make("New Script.\(ext)", in: folder))
                do {
                    try Data(contents.utf8).write(to: url, options: .withoutOverwriting)
                } catch {
                    return (nil, error)
                }
                do {
                    if ext != "applescript" {
                        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
                    }
                    return (url, nil)
                } catch let failure {
                    // If cleanup fails, the leftover file still gets an Undo step.
                    do {
                        try FileManager.default.removeItem(at: url)
                        return (nil, failure)
                    } catch {
                        return (url, failure)
                    }
                }
            }.value
            if let change { await savePendingOptions(change) }
            if let created {
                recordUndo("New Script", [.created(path: created.path(percentEncoded: false))],
                           script: created, with: undoManager)
            }
            if let created, failure == nil, selectionRevision == selectionAtStart {
                if let selection, let change = app.scriptOptions.beginFileChange(for: selection, onlyWithPendingOptions: true) {
                    await savePendingOptions(change)
                }
                if selectionRevision == selectionAtStart { selection = created }
            }
            await refreshAfterChange()
            if let failure { show(failure, doing: "create the script") } else { error = nil }
        }
    }

    private func savePendingOptions(_ change: ScriptOptions.FileChange) async {
        let save = await Task.detached(priority: .userInitiated) { change.savePending() }.value
        app.scriptOptions.finishFileChange(change, save: save)
    }

    private func trashSelected() {
        guard let script = selected else { return }
        trash(script)
    }

    /// Moves a script (and its options file) to the Trash; the selection moves on only if it
    /// was this script.
    private func trash(_ script: Script) {
        withAccess(to: "move scripts to the Trash") { trash(script.url) }
    }

    private func trash(_ script: URL) {
        guard let change = app.scriptOptions.beginFileChange(for: script) else { return }
        let undoManager = undoManager
        app.paneFiles.enqueue(changingFiles: true) {
            let (save, steps, failure) = await Task.detached(priority: .userInitiated) {
                let save = change.savePending()
                var steps: [UndoStep] = []
                do {
                    for url in [script, ScriptOptions.manifestURL(for: script)]
                    where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                        if let trashed = trashed as URL? {
                            steps.append(.trashed(original: url.path(percentEncoded: false), trashedAt: trashed.path(percentEncoded: false)))
                        }
                    }
                    return (save, steps, nil as Error?)
                } catch {
                    return (save, steps, error)
                }
            }.value
            app.scriptOptions.finishFileChange(change, save: save)
            recordUndo("Move Script to Trash", steps, script: script, with: undoManager)
            if failure == nil, selection == script { selection = nil }
            await refreshAfterChange()
            if let failure { show(failure, doing: "move \(script.lastPathComponent) to the Trash") } else { error = nil }
        }
    }

    private func recordUndo(_ title: String, _ steps: [UndoStep], script: URL, with undoManager: UndoManager?) {
        FileUndo.register(JournalEntry(title: title, steps: steps), with: undoManager, on: app.paneFiles) {
            let change = app.scriptOptions.beginFileChange(for: script)
            return { entry in
                guard let entry else {
                    if let change { app.scriptOptions.finishFileChange(change, save: nil) }
                    return nil
                }
                let (save, inverse, failures) = await Task.detached(priority: .userInitiated) {
                    let save = change?.savePending()
                    let (inverse, failures) = Undo.reverse(entry)
                    return (save, inverse, failures)
                }.value
                if let change { app.scriptOptions.finishFileChange(change, save: save) }
                await refreshAfterChange()
                if let failure = failures.first {
                    error = (selection, "Couldn’t finish \(entry.title): \(failure.message)")
                } else {
                    error = nil
                }
                return inverse
            }
        }
    }
}

/// One script’s options, saved to `<script file>.json` as they change.
struct ScriptEditor: View {
    private enum Field { case title, extensions }

    static let defaultSymbol = "chevron.left.forwardslash.chevron.right"
    /// Names the editor in "Open in …".
    @AppStorage(Editing.editorKey) private var editorPath = ""

    let app: AppModel
    let script: Script
    let fromDiskSnapshot: Bool
    @Environment(\.undoManager) private var undoManager
    @AppStorage("showsScriptEnvironment") private var showsEnvironment = false
    @State private var titleDraft: String?
    @State private var extensionsDraft: String?
    @State private var draftCommitTask: Task<Void, Never>?
    @FocusState private var focusedField: Field?
    /// Kept by the pane, so File ▸ Choose Script Icon… can open the picker.
    @Binding var choosingSymbol: Bool

    private var manifest: ScriptManifest {
        get { app.scriptOptions.currentManifest(for: script.url, fallback: script.manifest, preferFallback: fromDiskSnapshot) }
        nonmutating set {
            app.scriptOptions.change(newValue, from: manifest, for: script.url, undoManager: undoManager)
        }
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
                        TextField("File types", text: extensionBinding, prompt: .hint("Any"))
                            .accessibilityIdentifier("script-extensions")
                            .focused($focusedField, equals: .extensions)
                            .onSubmit { commitDrafts(clearing: true) }
                            .returnFinishesEditing()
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
                    Text("Shows in Finder’s menu when").accessibilityAddTraits(.isHeader)
                } footer: {
                    if manifest.requires == nil || manifest.requires == Requirement.none {
                        Text("With nothing selected, it runs on the folder you right-clicked in.").foregroundStyle(Color.secondaryText)
                    }
                }
                Section {
                    Picker("Output window", selection: Binding(get: { manifest.showOutput ?? false },
                                                               set: { manifest.showOutput = $0 ? true : nil })) {
                        Text("Only on Failure").tag(false)
                        Text("Always").tag(true)
                    }
                    .pickerStyle(.segmented).tint(.accentFill)
                } header: {
                    Text("When it runs").accessibilityAddTraits(.isHeader)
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
        .onChange(of: app.paneRequest) {
            guard app.scriptSelection == script.url else { return }
            commitDrafts()
            switch app.paneRequest {
            case .useDefaultIcon: manifest.symbol = nil
            case let .outputWindow(always)?: manifest.showOutput = always ? true : nil
            case let .scriptRequirement(requirement)?: manifest.requires = requirement
            case let .scriptMenu(kind)?: menuBinding(kind).wrappedValue.toggle()
            case .saveScriptOptions?: app.scriptOptions.retry(script.url)
            default: return
            }
            app.paneRequest = nil
        }
        .onAppear {
            app.scriptOptions.registerDraftCommitter(for: script.url) { commitDrafts() }
        }
        .onChange(of: script) { _, _ in
            app.scriptOptions.registerDraftCommitter(for: script.url) { commitDrafts() }
        }
        .onChange(of: fromDiskSnapshot) { _, _ in
            app.scriptOptions.registerDraftCommitter(for: script.url) { commitDrafts() }
        }
        .onChange(of: focusedField) { _, _ in commitDrafts() }
        .onDisappear {
            commitDrafts(clearing: true)
            app.scriptOptions.unregisterDraftCommitter(for: script.url)
        }
        .onChange(of: manifest.title) { _, value in
            if let titleDraft {
                let fileName = script.url.deletingPathExtension().lastPathComponent
                let trimmed = titleDraft.trimmingCharacters(in: .whitespaces)
                let parsed = trimmed.isEmpty || trimmed == fileName ? nil : titleDraft
                if parsed != value { self.titleDraft = nil }
            }
        }
        .onChange(of: manifest.extensions) { _, value in
            if let extensionsDraft, Self.parseExtensions(extensionsDraft) != value {
                self.extensionsDraft = nil
            }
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
                SymbolPicker(symbol: Binding(get: { manifest.symbol }, set: { manifest.symbol = $0 }))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Title in Finder’s menu").font(.caption).foregroundStyle(Color.secondaryText)
                // Shows the title Finder uses; emptying it goes back to the file name.
                TextField("Title in Finder’s menu", text: titleBinding, prompt: .hint("Title in Finder’s menu"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("script-title")
                    .focused($focusedField, equals: .title)
                    .onSubmit { commitDrafts(clearing: true) }
                    .returnFinishesEditing()
                // One line: in a narrow window the file name shortens rather than the line breaking at "·".
                Text.facts("\(script.url.lastPathComponent) · \(script.kind.title)")
                    .font(.callout).foregroundStyle(Color.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Open in \(Editing.name(ofEditor: editorPath))") { edit() }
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
        return Binding(get: { titleDraft ?? manifest.title ?? fileName },
                       set: { value in
                           titleDraft = value
                           scheduleDraftCommit()
                       })
    }

    private func scheduleDraftCommit() {
        let url = script.url
        let options = app.scriptOptions
        draftCommitTask?.cancel()
        draftCommitTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            // Invoke the currently registered committer so a fresher ScriptEditor value is used.
            options.commitDraft(for: url)
        }
    }

    private func commitDrafts(clearing: Bool = false) {
        draftCommitTask?.cancel()
        draftCommitTask = nil
        var updated = manifest
        var changed = false
        if let titleDraft {
            let fileName = script.url.deletingPathExtension().lastPathComponent
            let trimmed = titleDraft.trimmingCharacters(in: .whitespaces)
            let nextTitle = trimmed.isEmpty || trimmed == fileName ? nil : titleDraft
            if updated.title != nextTitle {
                updated.title = nextTitle
                changed = true
            }
            if clearing || focusedField != .title { self.titleDraft = nil }
        }
        if let extensionsDraft {
            let nextExtensions = Self.parseExtensions(extensionsDraft)
            if updated.extensions != nextExtensions {
                updated.extensions = nextExtensions
                changed = true
            }
            if clearing || focusedField != .extensions { self.extensionsDraft = nil }
        }
        if changed { manifest = updated }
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

    private var extensionBinding: Binding<String> {
        Binding(get: { extensionsDraft ?? (manifest.extensions ?? []).joined(separator: ", ") }, set: { text in
            extensionsDraft = text
            scheduleDraftCommit()
        })
    }

    private static func parseExtensions(_ text: String) -> [String]? {
        let list = text.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }
            .filter { !$0.isEmpty }
        return list.isEmpty ? nil : list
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
    @State private var custom: String
    @State private var customIsSymbol: Bool

    init(symbol: Binding<String?>) {
        _symbol = symbol
        let draft = Self.customDraft
        _custom = State(initialValue: draft)
        _customIsSymbol = State(initialValue: !draft.isEmpty && NSImage(systemSymbolName: draft, accessibilityDescription: nil) != nil)
    }

    private var customBinding: Binding<String> {
        Binding(get: { custom }, set: { name in
            custom = name
            // Use a valid name as soon as it's typed so clicking away keeps it.
            let valid = !name.isEmpty && NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
            customIsSymbol = valid
            Self.customDraft = valid ? "" : name
            if valid { symbol = name }
        })
    }

    static let symbols = [
        "chevron.left.forwardslash.chevron.right", "terminal", "applescript", "gearshape", "wand.and.stars", "hammer",
        "doc.text", "doc.on.doc", "photo", "film", "music.note", "archivebox", "folder", "tray.and.arrow.down",
        "arrow.triangle.2.circlepath", "arrow.up.arrow.down", "text.magnifyingglass", "number", "tag", "link",
        "globe", "icloud", "bolt", "paperplane", "trash", "scissors", "paintbrush", "crop", "textformat",
        "list.bullet", "checkmark.seal", "lock", "key", "printer", "square.and.arrow.up", "sparkles",
    ]

    /// What VoiceOver calls each icon, rather than its SF Symbols name.
    static let spokenNames = [
        "chevron.left.forwardslash.chevron.right": "Code", "terminal": "Terminal", "applescript": "AppleScript",
        "gearshape": "Gear", "wand.and.stars": "Magic wand", "hammer": "Hammer", "doc.text": "Document",
        "doc.on.doc": "Two documents", "photo": "Photo", "film": "Film", "music.note": "Music note",
        "archivebox": "Archive box", "folder": "Folder", "tray.and.arrow.down": "Tray with down arrow",
        "arrow.triangle.2.circlepath": "Circling arrows", "arrow.up.arrow.down": "Up and down arrows",
        "text.magnifyingglass": "Text search", "number": "Number sign", "tag": "Tag", "link": "Link",
        "globe": "Globe", "icloud": "Cloud", "bolt": "Lightning bolt", "paperplane": "Paper plane", "trash": "Trash",
        "scissors": "Scissors", "paintbrush": "Paintbrush", "crop": "Crop", "textformat": "Text format",
        "list.bullet": "Bulleted list", "checkmark.seal": "Checkmark seal", "lock": "Lock", "key": "Key",
        "printer": "Printer", "square.and.arrow.up": "Share", "sparkles": "Sparkles",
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
                    .accessibilityLabel("\(Self.spokenNames[name] ?? words) icon")
                    .accessibilityAddTraits(symbol == name ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Icons")
            HStack {
                // A visible label, since the prompt disappears once something is typed.
                Text("Symbol name:")
                TextField("Symbol name", text: customBinding, prompt: .hint("e.g. tray.full"))
                    .labelsHidden()
                    .onSubmit { if customIsSymbol { symbol = custom } }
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
