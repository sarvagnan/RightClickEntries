// Run with python3 scripts/fixtures/run-rename-stop.py.
import AppKit
import RightClickEntriesCore
import SwiftUI

@main @MainActor
enum RenameStopFixture {
    static let headless = true
    static var windows: [String: (title: String, view: RenameView)] = [:]
    static var buttons: [String: @MainActor () -> Void] = [:]
    static var menu: [WindowMenu.Item] = []
    nonisolated static let gates = Gates()

    static func button(_ title: String, action: @escaping @MainActor () -> Void) -> Button<Text> {
        buttons[title] = action
        return Button(title, action: action)
    }

    final class Gates: @unchecked Sendable {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private let release = DispatchSemaphore(value: 0)
            private var reached = false
            var waiting: Bool { lock.withLock { reached } }

            func wait() {
                lock.withLock { reached = true }
                precondition(release.wait(timeout: .now() + 15) == .success, "Fixture did not release a rename")
            }

            func resume() { release.signal() }
        }

        private let lock = NSLock()
        private var armed: [String: Gate] = [:]

        func arm(_ folder: URL) -> Gate {
            let gate = Gate()
            lock.withLock { armed[key(for: folder)] = gate }
            return gate
        }

        func wait(for source: URL) {
            let folder = key(for: source.deletingLastPathComponent())
            let gate = lock.withLock { armed.removeValue(forKey: folder) }
            guard let gate else { fatalError("No gate for \(folder)") }
            gate.wait()
        }

        private func key(for folder: URL) -> String {
            (folder.resolvingSymlinksInPath().path as NSString).standardizingPath
        }
    }

    @MainActor
    struct Window {
        let id: String
        let view: RenameView
        let folder: URL

        func render() -> WindowMenu.Item {
            buttons.removeAll()
            menu.removeAll()
            _ = view.body
            guard let stop = menu.first(where: { $0.title == "Stop Renaming" }) else {
                fatalError("Rename menu is missing Stop Renaming")
            }
            return stop
        }

        func hasFile(_ name: String, item: Int) -> Bool {
            let url = folder.appending(path: "\(name)-\(item).txt")
            return (try? String(contentsOf: url, encoding: .utf8)) == "Fixture item \(item)"
        }

        func hasOnlyFiles(named prefix: String) -> Bool {
            let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
            return files?.sorted() == ["\(prefix)-1.txt", "\(prefix)-2.txt"]
                && hasFile(prefix, item: 1) && hasFile(prefix, item: 2)
        }
    }

    struct Run {
        let gate: Gates.Gate
        let job: JobCenter.Job
        let stopButton: @MainActor () -> Void
        let stopMenu: WindowMenu.Item
    }

    static func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(.now < deadline, "Timed out waiting for rename state")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    static func open(_ folder: URL, with app: AppModel) async throws -> Window {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let files = try (1...2).map { item in
            let url = folder.appending(path: "old-\(item).txt")
            try "Fixture item \(item)".write(to: url, atomically: false, encoding: .utf8)
            return url.path
        }
        let previous = Set(windows.keys)
        app.router.handle(try CommandURL.encode(.init(action: .rename, menuKind: .items, selection: files, folder: nil)))
        try await until { windows.count == previous.count + 1 }
        let id = Set(windows.keys).subtracting(previous).first!
        let (title, view) = windows[id]!
        precondition(title == "Batch Rename: 2 Items", "Unexpected window title \(title)")
        view.model.rules[0].find = "old"
        view.model.rules[0].replacement = "new"
        return Window(id: id, view: view, folder: folder)
    }

    static func start(_ window: Window, with jobs: JobCenter) async throws -> Run {
        try await until { window.view.model.planForRename != nil }
        let gate = gates.arm(window.folder)
        let previous = Set(jobs.jobs.map(\.id))
        _ = window.render()
        buttons["Rename"]!()
        try await until { gate.waiting }
        let job = jobs.jobs.first { !previous.contains($0.id) }!
        let stopMenu = window.render()
        precondition(stopMenu.enabled, "Stop Renaming should be enabled during a rename")
        precondition(window.hasFile("new", item: 1), "The first change must be on disk before Stop")
        return Run(gate: gate, job: job, stopButton: buttons["Stop"]!, stopMenu: stopMenu)
    }

    static func finish(_ run: Run, for window: Window, with jobs: JobCenter) async throws {
        run.gate.resume()
        try await until { !window.view.model.isRenaming && !jobs.jobs.contains { $0.id == run.job.id } }
    }

    static func main() async throws {
        let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let app = AppModel(initialLayout: MenuLayout(rules: []))
        let jobs = app.jobs
        jobs.onLongJob = nil

        try await verifyStepMenu(root: root, app: app)

        let first = try await open(root.appending(path: "first"), with: app)
        let second = try await open(root.appending(path: "second"), with: app)
        let firstRun = try await start(first, with: jobs)
        let secondRun = try await start(second, with: jobs)
        precondition(jobs.jobs.map(\.title) == ["Rename 2 items", "Rename 2 items"])
        precondition(firstRun.job.id != secondRun.job.id)

        secondRun.stopButton()
        precondition(!firstRun.job.cancel.isCancelled, "Second window's Stop cancelled the first job")
        precondition(secondRun.job.cancel.isCancelled, "Second window's Stop missed its own job")
        try await finish(secondRun, for: second, with: jobs)
        precondition(second.hasOnlyFiles(named: "old"), "Stop failed to roll back the first published rename")
        precondition(jobs.jobs.map(\.id) == [firstRun.job.id] && jobs.undoable.isEmpty)
        precondition(windows[second.id] != nil && !second.render().enabled)

        secondRun.stopButton()
        secondRun.stopMenu.action!()
        precondition(!firstRun.job.cancel.isCancelled, "A stale Stop cancelled another window's job")

        let retry = try await start(second, with: jobs)
        precondition(retry.job.id != secondRun.job.id && retry.job.title == secondRun.job.title)
        precondition(retry.stopMenu != secondRun.stopMenu, "The registrar needs a new Stop menu action for a retry")
        secondRun.stopButton()
        secondRun.stopMenu.action!()
        precondition(!retry.job.cancel.isCancelled, "A stale Stop cancelled the retry")
        retry.stopMenu.action!()
        precondition(retry.job.cancel.isCancelled, "The fresh menu Stop missed the retry")
        precondition(!firstRun.job.cancel.isCancelled, "The fresh menu Stop cancelled the first job")
        try await finish(retry, for: second, with: jobs)
        precondition(second.hasOnlyFiles(named: "old"))

        let completed = try await start(second, with: jobs)
        try await finish(completed, for: second, with: jobs)
        precondition(second.hasOnlyFiles(named: "new") && windows[second.id] == nil)
        precondition(jobs.undoable.last?.steps.count == 2)
        completed.stopButton()
        completed.stopMenu.action!()
        precondition(!firstRun.job.cancel.isCancelled, "Stop from a completed window cancelled the first job")
        await undoRename(in: second, with: jobs)

        try await finish(firstRun, for: first, with: jobs)
        precondition(first.hasOnlyFiles(named: "new") && windows[first.id] == nil)
        await undoRename(in: first, with: jobs)
        print("Batch Rename Stop passed for equal job titles, stale controls, retry, rollback, and Undo")
    }

    static func undoRename(in window: Window, with jobs: JobCenter) async {
        await jobs.undoLast()
        precondition(window.hasOnlyFiles(named: "old") && jobs.undoable.isEmpty, "Undo failed to restore the original files")
    }
}
