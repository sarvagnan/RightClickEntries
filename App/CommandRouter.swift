import AppKit
import RightClickEntriesCore
import os

/// Validates commands from the extension and runs them.
@MainActor
final class CommandRouter {
    private unowned let app: AppModel
    private let log = Logger(subsystem: "com.sarvagnan.RightClickEntries", category: "CommandRouter")

    init(app: AppModel) {
        self.app = app
    }

    func handle(_ url: URL) {
        Measure.commandArrived = Measure.now()
        let envelope: CommandEnvelope
        do {
            envelope = try CommandURL.decode(url)
        } catch {
            if case .versionMismatch = error { app.health.recordProtocolMismatch(error.description) }
            fail(error.description)
            return
        }
        log.info("\(String(describing: envelope.action), privacy: .public) from \(String(describing: envelope.menuKind), privacy: .public) with \(envelope.selection.count) selected")
        Task { await run(envelope) }
    }

    /// Runs a command that didn’t come through the URL scheme (Services, hotkeys).
    func perform(_ envelope: CommandEnvelope) {
        log.info("\(String(describing: envelope.action), privacy: .public) from Services or a shortcut with \(envelope.selection.count) selected")
        if envelope.needsActivation { NSApp.activate() }
        Task { await run(envelope) }
    }

    private func run(_ envelope: CommandEnvelope) async {
        let items = envelope.items
        // The App Store edition asks once for each folder its sandbox can't reach yet.
        if Edition.isAppStore, envelope.action.touchesFiles {
            let places = items + (envelope.workingFolder.map { [$0] } ?? [])
            let name = items.first?.lastPathComponent ?? envelope.workingFolder?.lastPathComponent ?? "these items"
            guard app.fileAccess.ensure(places, for: "work on “\(name)”") else { return }
        }
        do {
            switch envelope.action {
            case let .copyPath(style):
                let text = try PathFormat.format(items, as: style, context: .live())
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(text, forType: .string) else { throw Failure("Couldn’t write to the clipboard. Try Copy Path again; if it keeps failing, copy something else first, then try again.") }

            case let .newFile(template):
                guard let folder = envelope.workingFolder else { throw Failure("No folder to create the file in. Right-click inside a folder window, or select a folder, then choose New File again.") }
                let source = MenuConfigStore.templatesURL.appending(path: template)
                guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
                    throw Failure("The template “\(template)” is gone. Add it again in RightClickEntries ▸ Templates.")
                }
                let file = try NewFile.create(from: source, in: folder)
                app.jobs.record(JournalEntry(title: "New File “\(file.lastPathComponent)”",
                                             steps: [.created(path: PathFormat.posixPath(file))]))

            case .makeSymlink:
                let links = try Symlink.create(for: items)
                app.jobs.record(JournalEntry(title: links.count == 1 ? "Make Symlink “\(links[0].lastPathComponent)”" : "Make \(links.count) Symlinks",
                                             steps: links.map { .created(path: PathFormat.posixPath($0)) }))

            case let .toggleFlag(flag):
                do {
                    let (_, entry) = try Flags.toggleRecording(flag, on: items)
                    if !entry.steps.isEmpty { app.jobs.record(entry) }
                } catch let partial as PartialFailure {
                    app.jobs.record(partial.entry)
                    throw partial.underlying
                }

            case .checksums:
                let files = items.filter { !$0.hasDirectoryPath }
                guard !files.isEmpty else { throw Failure("Checksums need files, not folders. Select the files inside the folder, then choose Checksums again.") }
                let id = "checksums-\(UUID().uuidString)"
                let model = ChecksumModel(files: files)
                // A checksum pasted to compare is asked about before the window closes.
                app.windows.unappliedChanges[id] = {
                    model.pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "Close without keeping the checksum you pasted?"
                }
                app.windows.show(id: id, title: checksumTitle(files), size: CGSize(width: 720, height: 420)) {
                    ChecksumView(model: model)
                }

            case let .openWith(appPath):
                try await open(items, with: appPath)

            case let .openInTerminal(appPath):
                guard let folder = envelope.workingFolder else { throw Failure("No folder to open. Right-click inside a folder window, or select a folder, then try again.") }
                try await open([folder], with: appPath)

            case .rename:
                showRename(items)

            case .editDates:
                showDates(items)

            case .editPermissions:
                showPermissions(items)

            case let .compress(format, withPassword):
                try await compress(items, format: format, withPassword: withPassword)

            case .expand:
                await expand(items.filter(Archiver.isArchive))

            case let .copyTo(folder):
                try await transfer(items, mode: .copy, to: folder)

            case let .moveTo(folder):
                try await transfer(items, mode: .move, to: folder)

            case let .compareFiles(tool):
                try compareFiles(items, tool: tool)

            case .compareFolders:
                guard items.count == 2 else { throw Failure("Select exactly two folders to compare, then choose Compare Folders again.") }
                showSync(left: items[0], right: items[1])

            case let .runScript(path, showsOutput):
                try runScript(at: path, envelope: envelope, showOutput: showsOutput)

            case .showSizes:
                let folder = items.count == 1 && items[0].hasDirectoryPath ? items[0] : envelope.workingFolder
                guard let folder else { throw Failure("No folder to measure. Select a folder, or right-click inside one, then choose Show Sizes again.") }
                showSizes(folder)

            case .editACL:
                guard let item = items.first else { throw Failure("Nothing selected. Select a file or folder, then choose Access Control again.") }
                showACL(item)

            case let .undo(id):
                // Finder's menu offers the operation it last heard about; undo only that one.
                guard let last = app.jobs.undoable.last, last.id == id else {
                    throw Failure("That change can no longer be undone. Undo History in RightClickEntries lists what can.")
                }
                await app.jobs.undoLast()
            }
        } catch {
            fail((error as? Failure)?.message ?? (error as? PathFormat.FormatError)?.description
                 ?? "\(error.localizedDescription) \(Problem(error).advice)")
        }
    }

    // MARK: Phase 2 windows

    private func showRename(_ items: [URL]) {
        let id = "rename-\(UUID().uuidString)"
        let model = RenameModel(files: items)
        app.windows.busy[id] = { model.isRenaming }
        app.windows.unappliedChanges[id] = {
            if !model.plan.changes.isEmpty {
                return "Discard the rename of \(model.plan.changes.count == 1 ? "1 item" : "\(model.plan.changes.count) items")?"
            }
            if model.stepsEdited { return "Discard your rename steps?" }
            return NamePopover.hasDraft(model.presetDraftKey) ? "Discard the preset name you were typing?" : nil
        }
        app.windows.show(id: id, title: items.count == 1 ? "Batch Rename: \(items[0].lastPathComponent)" : "Batch Rename: \(items.count) Items",
                         size: CGSize(width: 760, height: 600)) {
            RenameView(model: model, onRename: { [app] plan in
                model.isRenaming = true
                model.failure = nil
                let title = plan.changes.count == 1 ? "Rename" : "Rename \(plan.changes.count) items"
                model.renameJobTitle = title
                Task {
                    let outcome = await app.jobs.runReporting(title, shownInWindow: true) { _, cancel in
                        try Renamer.apply(plan, isCancelled: { cancel.isCancelled })
                    }
                    model.isRenaming = false
                    model.failure = outcome.failure
                    if outcome.succeeded { app.windows.close(id) } else { model.updatePlan() }
                }
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    private func showDates(_ items: [URL]) {
        let id = "dates-\(UUID().uuidString)"
        let draft = DraftState()
        app.windows.unappliedChanges[id] = { draft.question }
        app.windows.busy[id] = { draft.busy }
        app.windows.show(id: id, title: items.count == 1 ? "Change Dates: \(items[0].lastPathComponent)" : "Change Dates: \(items.count) Items",
                         size: CGSize(width: 620, height: 380)) {
            // The window stays open, with its edits, until the change succeeds.
            DatesView(files: items, draft: draft, onApply: { [app] change in
                let outcome = await app.jobs.runReporting("Change dates", shownInWindow: true, canStop: false) { _, _ in
                    try FileAttributes.setDates(change, on: items)
                }
                if outcome.succeeded { app.windows.close(id) }
                return outcome
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    private func showPermissions(_ items: [URL]) {
        let id = "permissions-\(UUID().uuidString)"
        let draft = DraftState()
        app.windows.unappliedChanges[id] = { draft.question }
        app.windows.busy[id] = { draft.busy }
        app.windows.show(id: id, title: items.count == 1 ? "Permissions: \(items[0].lastPathComponent)" : "Permissions: \(items.count) Items",
                         size: CGSize(width: 520, height: 420)) {
            // The window stays open, with its edits, through the administrator prompt and the
            // change; it closes only when the change succeeds.
            PermissionsView(files: items, draft: draft, onApply: { [app] change, owner, group in
                let ownsAll = items.allSatisfy { (try? FileAttributes.read($0))?.isOwnedByCurrentUser == true }
                let outcome: JobCenter.Outcome
                if ownsAll, owner == nil, group == nil {
                    outcome = await app.jobs.runReporting("Change permissions", shownInWindow: true) { _, cancel in
                        try FileAttributes.setPermissions(change, on: items, isCancelled: { cancel.isCancelled })
                    }
                } else {
                    let what = items.count == 1 ? items[0].lastPathComponent : "\(items.count) items"
                    outcome = await app.jobs.runReporting("Change permissions", shownInWindow: true, canStop: false) { _, _ in
                        let (commands, undo) = try FileAttributes.adminPermissionCommands(change, owner: owner, group: group, on: items)
                        try Admin.run(commands, reason: "RightClickEntries needs to change the owner or permissions of \(what).")
                        return JournalEntry(title: "Change Permissions of \(what)", steps: [], adminUndo: undo, adminRedo: commands)
                    }
                }
                if outcome.succeeded { app.windows.close(id) }
                return outcome
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    // MARK: Phase 2 jobs

    private func compress(_ items: [URL], format: ArchiveFormat, withPassword: Bool) async throws {
        var password: String?
        if withPassword {
            password = await app.windows.askPassword(title: "Password for the 7z archive",
                                                     message: "Anyone opening the archive will need this password. File names are encrypted too.",
                                                     action: "Compress", confirm: true)
            guard password != nil else { return }
        }
        await app.jobs.run("Compress \(count(items, "item"))") { [password] _, cancel in
            try Archiver.compress(items, format: format, password: password, isCancelled: { cancel.isCancelled }).1
        }
    }

    private func expand(_ archives: [URL]) async {
        for archive in archives {
            let needsPassword = CancelFlag()
            await app.jobs.run("Expand \(archive.lastPathComponent)") { _, cancel in
                do {
                    return try Archiver.expand(archive, isCancelled: { cancel.isCancelled }).1
                } catch let error as ArchiveError where Self.looksPasswordProtected(error) {
                    needsPassword.cancel()  // used as a plain flag here
                    return nil
                }
            }
            if needsPassword.isCancelled { await expandWithPassword(archive) }
        }
    }

    private func expandWithPassword(_ archive: URL) async {
        guard Archiver.sevenZipPath() != nil else {
            fail("\(archive.lastPathComponent) needs a password, and expanding it needs 7-Zip: brew install sevenzip")
            return
        }
        guard let password = await app.windows.askPassword(title: "\(archive.lastPathComponent) is password-protected",
                                                           message: "Enter its password to expand it.", action: "Expand",
                                                           confirm: false) else { return }
        await app.jobs.run("Expand \(archive.lastPathComponent)") { _, cancel in
            try Archiver.expand(archive, password: password, isCancelled: { cancel.isCancelled }).1
        }
    }

    nonisolated static func looksPasswordProtected(_ error: ArchiveError) -> Bool {
        let text = error.description.lowercased()
        return text.contains("password") || text.contains("encrypt")
    }

    private func transfer(_ items: [URL], mode: TransferMode, to folderPath: String?) async throws {
        let folder: URL
        if let folderPath {
            folder = URL(filePath: folderPath, directoryHint: .isDirectory)
        } else {
            guard let chosen = await app.windows.chooseFolder(prompt: mode.verb,
                                                               message: "\(mode.verb) \(count(items, "item")) to:") else { return }
            // Choosing it in the panel grants access; keep it for the recent-folders menu.
            app.fileAccess.add(chosen)
            folder = chosen
        }
        guard app.fileAccess.ensure([folder], for: "\(mode.verb.lowercased()) items to “\(folder.lastPathComponent)”") else { return }
        var plan = try Transfer.plan(items, into: folder, mode: mode)
        plan.verify = UserDefaults.standard.bool(forKey: AppModel.verifyCopiesKey)
        app.rememberFolder(folder)
        if plan.conflicts.isEmpty {
            await runTransfer(plan)
            return
        }
        let id = "transfer-\(UUID().uuidString)"
        let draft = DraftState()
        app.windows.unappliedChanges[id] = { draft.question }
        app.windows.busy[id] = { draft.busy }
        app.windows.show(id: id, title: "\(mode.verb) To: \(folder.lastPathComponent)", size: CGSize(width: 580, height: 420)) {
            // The window keeps the choices until the transfer succeeds.
            TransferConflictView(plan: plan, draft: draft, onStart: { [weak self, app] plan in
                let outcome = await self?.runTransfer(plan, shownInWindow: true) ?? .stopped
                if outcome.succeeded { app.windows.close(id) }
                return outcome
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    @discardableResult
    private func runTransfer(_ plan: TransferPlan, shownInWindow: Bool = false) async -> JobCenter.Outcome {
        let total = max(Transfer.totalBytes(plan.items.map(\.source)), 1)
        let what = plan.items.count == 1 ? plan.items[0].source.lastPathComponent : "\(plan.items.count) items"
        return await app.jobs.runReporting("\(plan.mode == .copy ? "Copying" : "Moving") \(what)", shownInWindow: shownInWindow) { progress, cancel in
            let result = try Transfer.apply(plan, progress: { progress(Double($0) / Double(total)) },
                                            isCancelled: { cancel.isCancelled })
            return result.entry
        }
    }

    // MARK: Phase 3

    /// Compare tools keep running after we start them; hold on until they exit.
    private var running: Set<Process> = []

    private func compareFiles(_ items: [URL], tool: String) throws {
        guard items.count == 2 else { throw Failure("Select exactly two files to compare, then choose Compare Files again.") }
        let command = CompareTool.allCases.first { $0.executable == tool }?.command(items[0], items[1])
            ?? ArchiveCommand(executable: tool, arguments: items.map { PathFormat.posixPath($0) })
        guard FileManager.default.isExecutableFile(atPath: command.executable) else {
            throw Failure("The compare tool at \(tool) is missing. Pick another in Settings.")
        }
        let process = Process()
        process.executableURL = URL(filePath: command.executable)
        process.arguments = command.arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in self?.running.remove(finished) }
        }
        try process.run()
        running.insert(process)
    }

    private func showSync(left: URL, right: URL) {
        let id = "sync-\(PathFormat.posixPath(left))|\(PathFormat.posixPath(right))"
        // The same pair again brings its window forward, with its own choices.
        guard !app.windows.isOpen(id) else { app.windows.bringForward(id); return }
        let model = SyncModel(left: left, right: right)
        app.windows.busy[id] = { model.syncing }
        // Rows left out of the sync or a changed direction are choices worth asking about on close.
        app.windows.unappliedChanges[id] = {
            guard model.synced == nil, !model.actions.isEmpty,
                  model.actions.contains(where: { !$0.enabled }) || model.direction != .leftToRight else { return nil }
            return "Discard your choices for this sync?"
        }
        app.windows.show(id: id, title: "Compare Folders: \(left.lastPathComponent) and \(right.lastPathComponent)",
                         size: CGSize(width: 820, height: 560)) {
            SyncView(model: model, onApply: { [app] model in
                guard !model.syncing else { return }
                let (actions, left, right) = (model.actions, model.left, model.right)
                model.failure = nil
                model.syncing = true
                Task {
                    let outcome = await app.jobs.runReporting("Sync \(left.lastPathComponent) and \(right.lastPathComponent)", shownInWindow: true) { _, cancel in
                        try FolderCompare.apply(actions, left: left, right: right, isCancelled: { cancel.isCancelled })
                    }
                    model.syncing = false
                    // Compares again to show what's left (after a failure, what still differs);
                    // rows the person left out stay left out.
                    await model.scan()
                    // Says what happened, rather than an empty list that looks as if nothing did.
                    if outcome.succeeded { model.synced = actions.count }
                    model.failure = outcome.failure
                }
            })
        }
    }

    private func runScript(at path: String, envelope: CommandEnvelope, showOutput: Bool) throws {
        guard let script = ScriptCatalog.load().first(where: { PathFormat.posixPath($0.url) == PathFormat.posixPath(URL(filePath: path)) }) else {
            throw Failure("The script \(URL(filePath: path).lastPathComponent) is gone. Choose it again in RightClickEntries ▸ Scripts, or check the Scripts folder.")
        }
        let command = ScriptCatalog.command(for: script, envelope: envelope)
        let model = ScriptOutputModel(title: script.title)
        let id = "script-\(UUID().uuidString)"
        func showWindow() {
            app.windows.show(id: id, title: script.title, size: CGSize(width: 640, height: 400)) { ScriptOutputView(model: model) }
        }
        if showOutput { showWindow() }
        let cancel = model.cancel
        Task { [app] in
            let output: @Sendable (String) -> Void = { chunk in Task { @MainActor in model.append(chunk) } }
            // A running script shows in progress with Stop, and Quit asks about it.
            let result = await app.jobs.track(script.title, cancel: cancel, showsProgress: !showOutput) {
                if Edition.isAppStore {
                    let paths = envelope.items.map { PathFormat.posixPath($0) }
                    return await Task.detached { () async -> Result<Int32, any Error> in
                        do { return .success(try await UserScriptRunner.run(script, paths: paths, output: output)) } catch { return .failure(error) }
                    }.value
                }
                return await Task.detached { Result { try ScriptRunner.run(command, output: output, isCancelled: { cancel.isCancelled }) } }.value
            }
            // Let queued output land before reporting.
            await Task.yield()
            switch result {
            case let .success(status):
                model.finish(status)
                if status != 0 {
                    if !showOutput { showWindow() }
                    fail(alertIfSilenced: false, "\(script.title) exited with status \(status). Its output window shows what it printed; to change the script, select it in RightClickEntries ▸ Scripts and choose Open in \(Editing.editorName).")
                }
            case .failure(is CancellationError):
                model.finish(nil, cancelled: true)
            case let .failure(error):
                model.finish(nil)
                model.append(error.localizedDescription)
                if !showOutput { showWindow() }
                fail(alertIfSilenced: false, "Couldn’t run \(script.title): \(error.localizedDescription)")
            }
        }
    }

    private func showSizes(_ folder: URL) {
        let id = "sizes-\(PathFormat.posixPath(folder))"
        let model = SizeBrowserModel(root: folder)
        app.windows.busy[id] = { model.trashing }
        app.windows.show(id: id, title: "Show Sizes: \(folder.lastPathComponent)", size: CGSize(width: 680, height: 560)) {
            SizeBrowserView(model: model, onTrash: { [app] nodes in
                guard !model.trashing else { return }
                let title = "Move \(nodes.count == 1 ? nodes[0].name : "\(nodes.count) Items") to the Trash"
                model.failure = nil
                model.trashing = true
                Task {
                    defer { model.trashing = false }
                    let outcome = await app.jobs.runReporting(title, shownInWindow: true, canStop: false) { _, _ in
                        var steps: [UndoStep] = []
                        for node in nodes {
                            var trashed: NSURL?
                            do {
                                try FileManager.default.trashItem(at: node.url, resultingItemURL: &trashed)
                            } catch {
                                guard !steps.isEmpty else { throw error }
                                throw PartialFailure(entry: JournalEntry(title: title, steps: steps), underlying: error)
                            }
                            if let trashed = trashed as URL? {
                                steps.append(.trashed(original: node.path, trashedAt: trashed.path(percentEncoded: false)))
                            }
                        }
                        return JournalEntry(title: title, steps: steps)
                    }
                    model.failure = outcome.failure
                    // Drop what actually went (all of it, or up to a failure).
                    model.removed(nodes.filter { !FileManager.default.fileExists(atPath: $0.path) })
                }
            })
        }
    }

    private func showACL(_ item: URL) {
        let id = "acl-\(PathFormat.posixPath(item))"
        // Already open: bring it forward with its own edits (and its close question) intact.
        if app.windows.isOpen(id) {
            app.windows.bringForward(id)
            return
        }
        let model = ACLModel(url: item)
        app.windows.show(id: id, title: "Access Control: \(item.lastPathComponent)", size: CGSize(width: 760, height: 560)) {
            ACLView(model: model, onApply: { [app] model in
                let (entries, previous, url) = (model.entries, model.original, model.url)
                model.applying = true
                model.failure = nil
                Task {
                    defer { model.applying = false }
                    let denied = CancelFlag()  // set when the ACL can only be changed as root
                    var outcome = await app.jobs.runReporting("Change ACL", shownInWindow: true, canStop: false) { _, _ in
                        do {
                            return try ACL.write(entries, to: url)
                        } catch let error as ACLError where error.description.contains("not permitted") {
                            denied.cancel()
                            return nil
                        }
                    }
                    if denied.isCancelled {
                        let path = PathFormat.posixPath(url)
                        outcome = await app.jobs.runReporting("Change ACL as administrator", shownInWindow: true, canStop: false) { _, _ in
                            let apply = Admin.replaceACL(entries, path: path)
                            try Admin.run(apply, reason: "RightClickEntries needs to change the access control list of \(url.lastPathComponent).")
                            return JournalEntry(title: "Change ACL of \(url.lastPathComponent)", steps: [],
                                                 adminUndo: Admin.replaceACL(previous, path: path), adminRedo: apply)
                        }
                    }
                    // A failure or a dismissed prompt keeps the edits, ready to try again.
                    model.failure = outcome.failure
                    // Applied: the entries are reloaded from the item, so the editing steps before
                    // Apply no longer apply. A failure keeps them undoable.
                    if outcome.succeeded {
                        model.undoManager?.removeAllActions(withTarget: UndoBox.shared)
                        model.reload()
                    }
                }
            })
        }
        app.windows.busy[id] = { model.applying }
        app.windows.unappliedChanges[id] = {
            model.hasChanges ? "Discard your changes to the entries of “\(item.lastPathComponent)”?" : nil
        }
    }

    // MARK: Actions

    private func open(_ urls: [URL], with appPath: String) async throws {
        let appURL = URL(filePath: appPath, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: appPath) else { throw Failure("\(appURL.lastPathComponent) isn’t installed. Install it, or remove it from Finder’s menu in RightClickEntries ▸ Finder Menu.") }
        _ = try await NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Reporting

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Failures show as a notification; successes stay quiet, as Finder’s own commands do.
    /// `alertIfSilenced` false: a window already shows the failure, so with notifications off
    /// there's no alert as well.
    private func fail(alertIfSilenced: Bool = true, _ message: String) {
        log.error("\(message, privacy: .private)")
        Notifier.post(message, alertIfSilenced: alertIfSilenced)
    }

    private func count(_ urls: [URL], _ noun: String) -> String {
        urls.count == 1 ? "1 \(noun)" : "\(urls.count) \(noun)s"
    }

    private func checksumTitle(_ files: [URL]) -> String {
        files.count == 1 ? "Checksums: \(files[0].lastPathComponent)" : "Checksums: \(files.count) Items"
    }
}

extension MenuAction {
    /// Whether the command reads or changes files, so the App Store edition needs access first.
    /// Scripts run outside the sandbox (from the Application Scripts folder) and only get the
    /// paths, so they need none.
    var touchesFiles: Bool {
        switch self {
        case .copyPath, .undo, .runScript: false
        default: true
        }
    }
}
