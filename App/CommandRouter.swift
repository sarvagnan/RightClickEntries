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
            }
        } catch {
            fail((error as? Failure)?.message ?? (error as? PathFormat.FormatError)?.description ?? error.localizedDescription)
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
        } else {
            let names = failures.map { "\($0.url.lastPathComponent): \($0.message)" }.joined(separator: "\n")
            throw Failure("Couldn't delete \(count(failures.map(\.url), "item")):\n\(names)")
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
