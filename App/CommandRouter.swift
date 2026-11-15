import AppKit
import FinderToolsCore
import os

/// Validates commands from the extension and runs them.
@MainActor
final class CommandRouter {
    private unowned let app: AppModel
    private let log = Logger(subsystem: "local.findertools.FinderTools", category: "CommandRouter")

    init(app: AppModel) {
        self.app = app
    }

    func handle(_ url: URL) {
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

    /// Runs a command that didn't come through the URL scheme (Services, hotkeys).
    func perform(_ envelope: CommandEnvelope) {
        log.info("\(String(describing: envelope.action), privacy: .public) from Services or a shortcut with \(envelope.selection.count) selected")
        if envelope.needsActivation { NSApp.activate() }
        Task { await run(envelope) }
    }

    private func run(_ envelope: CommandEnvelope) async {
        let items = envelope.items
        do {
            switch envelope.action {
            case let .copyPath(style):
                let text = try PathFormat.format(items, as: style, context: .live())
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(text, forType: .string) else { throw Failure("Couldn't write to the clipboard.") }
                succeed("Copied \(count(items, "path")) (\(style.title))")

            case let .newFile(template):
                guard let folder = envelope.workingFolder else { throw Failure("No folder to create the file in.") }
                let source = MenuConfigStore.templatesURL.appending(path: template)
                guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
                    throw Failure("The template \"\(template)\" is gone. Check the Templates folder.")
                }
                let created = try NewFile.create(from: source, in: folder)
                succeed("Created \(created.lastPathComponent)")

            case .makeSymlink:
                let links = try Symlink.create(for: items)
                succeed(links.count == 1 ? "Created \(links[0].lastPathComponent)" : "Created \(links.count) symlinks")

            case let .toggleFlag(flag):
                let value = try Flags.toggle(flag, on: items)
                succeed("\(flag.title) \(value ? "on" : "off") for \(count(items, "item"))")

            case .checksums:
                let files = items.filter { !$0.hasDirectoryPath }
                guard !files.isEmpty else { throw Failure("Checksums need files, not folders.") }
                app.windows.show(id: "checksums-\(UUID().uuidString)", title: checksumTitle(files),
                                 size: CGSize(width: 720, height: 420)) {
                    ChecksumView(model: ChecksumModel(files: files))
                }

            case .deleteImmediately:
                try await deleteImmediately(items, confirm: !envelope.optionKey)

            case let .openWith(appPath):
                try await open(items, with: appPath)

            case let .openInTerminal(appPath):
                guard let folder = envelope.workingFolder else { throw Failure("No folder to open.") }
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
                guard items.count == 2 else { throw Failure("Select exactly two folders to compare.") }
                showSync(left: items[0], right: items[1])

            case let .runScript(path, showsOutput):
                try runScript(at: path, envelope: envelope, showOutput: showsOutput)

            case .showSizes:
                let folder = items.count == 1 && items[0].hasDirectoryPath ? items[0] : envelope.workingFolder
                guard let folder else { throw Failure("No folder to measure.") }
                showSizes(folder)

            case .editACL:
                guard let item = items.first else { throw Failure("Nothing selected.") }
                showACL(item)
            }
        } catch {
            fail((error as? Failure)?.message ?? (error as? PathFormat.FormatError)?.description ?? error.localizedDescription)
        }
    }

    // MARK: Phase 2 windows

    private func showRename(_ items: [URL]) {
        let id = "rename-\(UUID().uuidString)"
        let model = RenameModel(files: items)
        app.windows.show(id: id, title: items.count == 1 ? "Rename \(items[0].lastPathComponent)" : "Rename \(items.count) Items",
                         size: CGSize(width: 760, height: 600)) {
            RenameView(model: model, onRename: { [app] plan in
                model.isRenaming = true
                Task {
                    let renamed = await app.jobs.run(plan.changes.count == 1 ? "Rename" : "Rename \(plan.changes.count) items") { _, _ in
                        let entry = try Renamer.apply(plan)
                        return (entry, "Renamed \(plan.changes.count) item\(plan.changes.count == 1 ? "" : "s")")
                    }
                    model.isRenaming = false
                    if renamed { app.windows.close(id) } else { model.updatePlan() }
                }
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    private func showDates(_ items: [URL]) {
        let id = "dates-\(UUID().uuidString)"
        app.windows.show(id: id, title: items.count == 1 ? "Dates: \(items[0].lastPathComponent)" : "Dates: \(items.count) Items",
                         size: CGSize(width: 620, height: 380)) {
            DatesView(files: items, onApply: { [app] change in
                app.windows.close(id)
                Task {
                    await app.jobs.run("Change dates") { _, _ in
                        let entry = try FileAttributes.setDates(change, on: items)
                        return (entry, "Changed dates of \(items.count == 1 ? items[0].lastPathComponent : "\(items.count) items")")
                    }
                }
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    private func showPermissions(_ items: [URL]) {
        let id = "permissions-\(UUID().uuidString)"
        app.windows.show(id: id, title: items.count == 1 ? "Permissions: \(items[0].lastPathComponent)" : "Permissions: \(items.count) Items",
                         size: CGSize(width: 520, height: 420)) {
            PermissionsView(files: items, onApply: { [app] change, owner, group in
                app.windows.close(id)
                let ownsAll = items.allSatisfy { (try? FileAttributes.read($0))?.isOwnedByCurrentUser == true }
                Task {
                    if ownsAll, owner == nil, group == nil {
                        await app.jobs.run("Change permissions") { _, _ in
                            let entry = try FileAttributes.setPermissions(change, on: items)
                            return (entry, "Set permissions to \(String(change.mode, radix: 8)) (\(FileAttributes.symbolic(change.mode)))")
                        }
                        return
                    }
                    let what = items.count == 1 ? items[0].lastPathComponent : "\(items.count) items"
                    await app.jobs.run("Change permissions") { _, _ in
                        let (commands, undo) = try FileAttributes.adminPermissionCommands(change, owner: owner, group: group, on: items)
                        try Admin.run(commands, reason: "Finder Tools needs to change the owner or permissions of \(what).")
                        return (JournalEntry(title: "Change Permissions of \(what)", steps: [], adminUndo: undo),
                                "Changed \(what) as an administrator")
                    }
                }
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    // MARK: Phase 2 jobs

    private func compress(_ items: [URL], format: ArchiveFormat, withPassword: Bool) async throws {
        var password: String?
        if withPassword {
            password = await app.windows.askPassword(title: "Password for the 7z archive",
                                                     message: "Anyone opening the archive will need this password. File names are encrypted too.",
                                                     confirm: true)
            guard password != nil else { return }
        }
        await app.jobs.run("Compress \(count(items, "item"))") { [password] _, cancel in
            let (archive, entry) = try Archiver.compress(items, format: format, password: password,
                                                         isCancelled: { cancel.isCancelled })
            return (entry, "Created \(archive.lastPathComponent)")
        }
    }

    private func expand(_ archives: [URL]) async {
        for archive in archives {
            let needsPassword = CancelFlag()
            await app.jobs.run("Expand \(archive.lastPathComponent)") { _, cancel in
                do {
                    let (result, entry) = try Archiver.expand(archive, isCancelled: { cancel.isCancelled })
                    return (entry, "Expanded to \(result.lastPathComponent)")
                } catch let error as ArchiveError where Self.looksPasswordProtected(error) {
                    needsPassword.cancel()  // used as a plain flag here
                    return (nil, "\(archive.lastPathComponent) is password-protected")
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
                                                           message: "Enter its password to expand it.", confirm: false) else { return }
        await app.jobs.run("Expand \(archive.lastPathComponent)") { _, cancel in
            let (result, entry) = try Archiver.expand(archive, password: password, isCancelled: { cancel.isCancelled })
            return (entry, "Expanded to \(result.lastPathComponent)")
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
            folder = chosen
        }
        var plan = try Transfer.plan(items, into: folder, mode: mode)
        plan.verify = UserDefaults.standard.bool(forKey: AppModel.verifyCopiesKey)
        app.rememberFolder(folder)
        if plan.conflicts.isEmpty {
            await runTransfer(plan)
            return
        }
        let id = "transfer-\(UUID().uuidString)"
        app.windows.show(id: id, title: "\(mode.verb) to \(folder.lastPathComponent)", size: CGSize(width: 580, height: 420)) {
            TransferConflictView(plan: plan, onStart: { [weak self, app] plan in
                app.windows.close(id)
                Task { await self?.runTransfer(plan) }
            }, onCancel: { [app] in app.windows.close(id) })
        }
    }

    private func runTransfer(_ plan: TransferPlan) async {
        let total = max(Transfer.totalBytes(plan.items.map(\.source)), 1)
        let what = plan.items.count == 1 ? plan.items[0].source.lastPathComponent : "\(plan.items.count) items"
        await app.jobs.run("\(plan.mode == .copy ? "Copying" : "Moving") \(what)") { progress, cancel in
            let result = try Transfer.apply(plan, progress: { progress(Double($0) / Double(total)) },
                                            isCancelled: { cancel.isCancelled })
            let skipped = result.skipped > 0 ? ", skipped \(result.skipped)" : ""
            let verified = plan.verify ? ", verified" : ""
            return (result.entry, "\(plan.mode == .copy ? "Copied" : "Moved") \(what) to \(plan.folder.lastPathComponent)\(skipped)\(verified)")
        }
    }

    // MARK: Phase 3

    /// Compare tools keep running after we start them; hold on until they exit.
    private var running: Set<Process> = []

    private func compareFiles(_ items: [URL], tool: String) throws {
        guard items.count == 2 else { throw Failure("Select exactly two files to compare.") }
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
        succeed("Comparing \(items[0].lastPathComponent) and \(items[1].lastPathComponent)")
    }

    private func showSync(left: URL, right: URL) {
        let id = "sync-\(PathFormat.posixPath(left))|\(PathFormat.posixPath(right))"
        let model = SyncModel(left: left, right: right)
        app.windows.show(id: id, title: "Compare \(left.lastPathComponent) and \(right.lastPathComponent)",
                         size: CGSize(width: 820, height: 560)) {
            SyncView(model: model, onApply: { [app] model in
                let (actions, left, right) = (model.actions, model.left, model.right)
                Task {
                    await app.jobs.run("Sync \(left.lastPathComponent) and \(right.lastPathComponent)") { _, cancel in
                        let entry = try FolderCompare.apply(actions, left: left, right: right, isCancelled: { cancel.isCancelled })
                        return (entry, "Synced \(actions.filter(\.enabled).count) items between \(left.lastPathComponent) and \(right.lastPathComponent)")
                    }
                    await model.scan()
                }
            }, onClose: { [app] in app.windows.close(id) })
        }
    }

    private func runScript(at path: String, envelope: CommandEnvelope, showOutput: Bool) throws {
        guard let script = ScriptCatalog.load().first(where: { PathFormat.posixPath($0.url) == PathFormat.posixPath(URL(filePath: path)) }) else {
            throw Failure("The script \(URL(filePath: path).lastPathComponent) is gone. Check the Scripts folder.")
        }
        let command = ScriptCatalog.command(for: script, envelope: envelope)
        let model = ScriptOutputModel(title: script.title)
        let id = "script-\(UUID().uuidString)"
        func showWindow() {
            app.windows.show(id: id, title: script.title, size: CGSize(width: 640, height: 400)) { ScriptOutputView(model: model) }
        }
        if showOutput { showWindow() }
        let cancel = model.cancel
        Task {
            let output: @Sendable (String) -> Void = { chunk in Task { @MainActor in model.append(chunk) } }
            let result = await Task.detached { Result { try ScriptRunner.run(command, output: output, isCancelled: { cancel.isCancelled }) } }.value
            // Let queued output land before reporting.
            await Task.yield()
            switch result {
            case let .success(status):
                model.finish(status)
                if status == 0 {
                    succeed("Ran \(script.title)")
                } else {
                    if !showOutput { showWindow() }
                    fail("\(script.title) exited with status \(status)")
                }
            case .failure(is CancellationError):
                model.finish(nil, cancelled: true)
                succeed("Stopped \(script.title)")
            case let .failure(error):
                model.finish(nil)
                model.append(error.localizedDescription)
                if !showOutput { showWindow() }
                fail("Couldn't run \(script.title): \(error.localizedDescription)")
            }
        }
    }

    private func showSizes(_ folder: URL) {
        let id = "sizes-\(PathFormat.posixPath(folder))"
        let model = SizeBrowserModel(root: folder)
        app.windows.show(id: id, title: "Sizes: \(folder.lastPathComponent)", size: CGSize(width: 680, height: 560)) {
            SizeBrowserView(model: model, onTrash: { [app] node in
                Task {
                    let ok = await app.jobs.run("Move \(node.name) to the Trash") { _, _ in
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: node.url, resultingItemURL: &trashed)
                        let steps: [UndoStep] = (trashed as URL?).map {
                            [.trashed(original: node.path, trashedAt: $0.path(percentEncoded: false))]
                        } ?? []
                        return (JournalEntry(title: "Move \(node.name) to the Trash", steps: steps), "Moved \(node.name) to the Trash")
                    }
                    if ok { model.removed(node) }
                }
            })
        }
    }

    private func showACL(_ item: URL) {
        let id = "acl-\(PathFormat.posixPath(item))"
        let model = ACLModel(url: item)
        app.windows.show(id: id, title: "Access Control: \(item.lastPathComponent)", size: CGSize(width: 760, height: 560)) {
            ACLView(model: model, onApply: { [app] model in
                let (entries, previous, url) = (model.entries, model.original, model.url)
                Task {
                    let denied = CancelFlag()  // set when the ACL can only be changed as root
                    await app.jobs.run("Change ACL") { _, _ in
                        do {
                            return (try ACL.write(entries, to: url), "Changed the ACL of \(url.lastPathComponent)")
                        } catch let error as ACLError where error.description.contains("not permitted") {
                            denied.cancel()
                            return (nil, "Changing the ACL of \(url.lastPathComponent) needs an administrator")
                        }
                    }
                    if denied.isCancelled {
                        let path = PathFormat.posixPath(url)
                        await app.jobs.run("Change ACL as administrator") { _, _ in
                            try Admin.run(Admin.replaceACL(entries, path: path),
                                          reason: "Finder Tools needs to change the access control list of \(url.lastPathComponent).")
                            return (JournalEntry(title: "Change ACL of \(url.lastPathComponent)", steps: [],
                                                 adminUndo: Admin.replaceACL(previous, path: path)),
                                    "Changed the ACL of \(url.lastPathComponent) as an administrator")
                        }
                    }
                    model.reload()
                }
            }, onClose: { [app] in app.windows.close(id) })
        }
    }

    // MARK: Actions

    private func deleteImmediately(_ items: [URL], confirm: Bool) async throws {
        let plan = await Task.detached { Delete.plan(items) }.value
        if confirm {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Permanently delete \(plan.summary)?"
            alert.informativeText = items.count <= 5
                ? items.map { PathFormat.posixPath($0) }.joined(separator: "\n") + "\n\nThis can't be undone."
                : "This can't be undone."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].hasDestructiveAction = true
            guard await app.windows.runModal(alert) == .alertFirstButtonReturn else { return }
        }
        let failures = await Task.detached { Delete.apply(plan) }.value
        if failures.isEmpty {
            succeed("Deleted \(plan.summary)")
            return
        }
        let names = failures.map { "\($0.url.lastPathComponent): \($0.message)" }.joined(separator: "\n")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn't delete \(count(failures.map(\.url), "item"))"
        alert.informativeText = names + "\n\nDelete as an administrator instead? This can't be undone."
        alert.addButton(withTitle: "Delete as Administrator…")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        guard await app.windows.runModal(alert) == .alertFirstButtonReturn else {
            throw Failure("Couldn't delete \(count(failures.map(\.url), "item")):\n\(names)")
        }
        let paths = failures.map { PathFormat.posixPath($0.url) }
        await app.jobs.run("Delete as administrator") { _, _ in
            try Admin.run([Admin.remove(paths)], reason: "Finder Tools needs to permanently delete \(paths.count) item\(paths.count == 1 ? "" : "s").")
            return (nil, "Deleted \(paths.count) item\(paths.count == 1 ? "" : "s") as an administrator")
        }
    }

    private func open(_ urls: [URL], with appPath: String) async throws {
        let appURL = URL(filePath: appPath, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: appPath) else { throw Failure("\(appURL.lastPathComponent) isn't installed.") }
        _ = try await NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        succeed("Opened \(count(urls, "item")) in \(appURL.deletingPathExtension().lastPathComponent)")
    }

    // MARK: Reporting

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func succeed(_ message: String) {
        app.activity.record(message)
    }

    private func fail(_ message: String) {
        log.error("\(message, privacy: .public)")
        app.activity.record(message, failed: true)
        Notifier.post(message)
    }

    private func count(_ urls: [URL], _ noun: String) -> String {
        urls.count == 1 ? "1 \(noun)" : "\(urls.count) \(noun)s"
    }

    private func checksumTitle(_ files: [URL]) -> String {
        files.count == 1 ? "Checksums: \(files[0].lastPathComponent)" : "Checksums: \(files.count) files"
    }
}
