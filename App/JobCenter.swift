import AppKit
import RightClickEntriesCore
import Observation
import os

/// Long-running operations: progress and Cancel in the menu bar, a notification when one
/// fails, and undo for everything that can be reversed. Undo history is kept in memory only.
@MainActor @Observable
final class JobCenter {
    struct Job: Identifiable {
        let id = UUID()
        let title: String
        /// 0…1, or nil while the size is unknown.
        var fraction: Double?
        let cancel: CancelFlag
        /// False for work that can't be interrupted (an administrator command, a single
        /// attribute change), so no Stop is offered for it.
        var canStop = true
    }

    private(set) var jobs: [Job] = []
    /// Called when a job is still running after a second, to show the progress window.
    @ObservationIgnored var onLongJob: (() -> Void)?
    private var journal = Journal() { didSet { announceUndo() } }
    /// Operations just undone, newest last, each as the entry that re-applies it.
    private var redoStack: [JournalEntry] = []
    @ObservationIgnored private let log = Logger(subsystem: "local.rightclickentries.RightClickEntries", category: "JobCenter")

    @ObservationIgnored private var undoRequests: NSObjectProtocol?

    init() {
        // The Finder extension asks when it starts, to offer Undo in Finder's menu.
        undoRequests = DistributedNotificationCenter.default().addObserver(forName: UndoAnnouncement.request, object: nil,
                                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.announceUndo() }
        }
        announceUndo()
    }

    /// Tells the Finder extension what Undo would reverse now, so Finder's menu can offer it.
    func announceUndo() {
        let state = journal.entries.last.map { UndoAnnouncement.State(id: $0.id, title: $0.undoTitle()) }
        DistributedNotificationCenter.default().postNotificationName(UndoAnnouncement.changed, object: UndoAnnouncement.encode(state),
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// Withdraws Finder's Undo item: undo history goes when the app quits.
    func withdrawUndo() {
        DistributedNotificationCenter.default().postNotificationName(UndoAnnouncement.changed, object: UndoAnnouncement.encode(nil),
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// Operations that can be undone, newest last.
    var undoable: [JournalEntry] { journal.entries }

    /// The operation Redo would re-apply.
    var redoable: JournalEntry? { redoStack.last }

    /// How a job ended: done, stopped (Stop, or a dismissed administrator prompt), or failed
    /// with the message the notification carries.
    enum Outcome: Equatable {
        case done, stopped
        case failed(String)

        var succeeded: Bool { self == .done }
        /// The failure, for a window that shows it next to its own controls.
        var failure: String? { if case let .failed(message) = self { message } else { nil } }
    }

    /// Runs `work` off the main thread. `work` gets a progress reporter (0…1) and a cancel
    /// check, and returns what undo needs (nil when there’s nothing to undo). True when it
    /// succeeded.
    @discardableResult
    func run(_ title: String,
             work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: CancelFlag) throws -> JournalEntry?)
        async -> Bool {
        await runReporting(title, work: work).succeeded
    }

    /// `run`, telling how it ended, so a window that stays open can say why it failed.
    /// `shownInWindow`: the caller's window shows the failure, so when notifications are off
    /// it isn't repeated in an alert.
    @discardableResult
    func runReporting(_ title: String, shownInWindow: Bool = false, canStop: Bool = true,
                      work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: CancelFlag) throws -> JournalEntry?)
        async -> Outcome {
        let flag = CancelFlag()
        let job = Job(title: title, fraction: nil, cancel: flag, canStop: canStop)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.jobs.contains(where: { $0.id == job.id }) == true { self?.onLongJob?() }
        }
        let id = job.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let index = self?.jobs.firstIndex(where: { $0.id == id }) else { return }
                self?.jobs[index].fraction = min(max(fraction, 0), 1)
            }
        }
        let result = await Task.detached(priority: .userInitiated) { Result { try work(report, flag) } }.value
        switch result {
        case let .success(entry):
            if let entry { record(entry) }
            return .done
        case let .failure(error):
            if let partial = error as? PartialFailure {
                record(partial.entry)
                guard !(partial.underlying is CancellationError) else { return .stopped }
                let message = "\(title) failed: \(partial.message)" + (partial.entry.steps.isEmpty ? "" : " Undo reverses what was done.")
                fail(message, alertIfSilenced: !shownInWindow)
                return .failed(message)
            }
            guard !(error is CancellationError || (error as? Admin.Failure)?.cancelled == true) else { return .stopped }
            let message = "\(title) failed: \(describe(error)) \(Problem(error).advice)"
            fail(message, alertIfSilenced: !shownInWindow)
            return .failed(message)
        }
    }

    /// Adds an operation done outside a job (App Intents) to the undo history.
    func record(_ entry: JournalEntry) {
        journal.append(entry)
        redoStack.removeAll()
    }

    func clearUndo() {
        journal.removeAll()
        redoStack.removeAll()
    }

    /// An undo or redo is running: Undo and Redo wait for it, so the same change isn't
    /// reversed twice.
    private(set) var undoing = false

    /// Work that runs outside `runReporting` (a script, an undo or redo, a template copy) but
    /// should still show in progress, offer Stop when it can (`cancel`), and make Quit ask.
    /// `showsProgress`: false when the work has its own window (a script's output) that shows it.
    func track<T>(_ title: String, cancel: CancelFlag? = nil, showsProgress: Bool = true, _ work: () async -> T) async -> T {
        let job = Job(title: title, fraction: nil, cancel: cancel ?? CancelFlag(), canStop: cancel != nil)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        // Like other operations: still running after a second, the progress window comes up.
        if showsProgress {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if self?.jobs.contains(where: { $0.id == job.id }) == true { self?.onLongJob?() }
            }
        }
        return await work()
    }

    func undoLast() async {
        guard !undoing, let entry = journal.entries.last else { return }
        undoing = true
        defer { undoing = false }
        await track("Undo \(entry.title)") { await reverseLast(entry) }
        NotificationCenter.default.post(name: JobCenter.filesRestored, object: nil)
    }

    /// Posted after an Undo or Redo, so windows showing the files (Compare Folders) look again.
    static let filesRestored = Notification.Name("local.rightclickentries.filesRestored")

    private func reverseLast(_ entry: JournalEntry) async {
        if let commands = entry.adminUndo, !commands.isEmpty {
            do {
                try await Task.detached { try Admin.run(commands, reason: "RightClickEntries needs to undo “\(entry.title)”.") }.value
                journal.remove(entry.id)
                if let redo = entry.adminReversal { redoStack.append(redo) }
            } catch let failure as Admin.Failure where failure.cancelled {
                // Dismissed the password prompt: leave it undoable.
            } catch {
                fail("Couldn’t undo \(entry.title): \(describe(error)) \(Problem(error).advice)")
            }
            return
        }
        let (redo, failures) = await Task.detached { Undo.reverse(entry) }.value
        journal.remove(entry.id)
        if let redo { redoStack.append(redo) }
        if !failures.isEmpty {
            fail("Couldn’t fully undo \(entry.title): " + failures.map { "\(URL(filePath: $0.path).lastPathComponent): \($0.message)" }
                .joined(separator: "; ") + ". The rest was undone; the items listed may have been moved or changed since.")
        }
    }

    /// Re-applies the operation undone last, which can then be undone again.
    func redoLast() async {
        guard !undoing, let entry = redoStack.last else { return }
        undoing = true
        defer { undoing = false }
        await track("Redo \(entry.title)") { await reapplyLast(entry) }
        NotificationCenter.default.post(name: JobCenter.filesRestored, object: nil)
    }

    private func reapplyLast(_ entry: JournalEntry) async {
        if let commands = entry.adminUndo, !commands.isEmpty {
            do {
                try await Task.detached { try Admin.run(commands, reason: "RightClickEntries needs to redo “\(entry.title)”.") }.value
                redoStack.removeLast()
                if let again = entry.adminReversal { journal.append(again) }
            } catch let failure as Admin.Failure where failure.cancelled {
                // Dismissed the password prompt: leave it redoable.
            } catch {
                redoStack.removeLast()
                fail("Couldn’t redo \(entry.title): \(describe(error)) \(Problem(error).advice)")
            }
            return
        }
        redoStack.removeLast()
        let (again, failures) = await Task.detached { Undo.reverse(entry) }.value
        if let again { journal.append(again) }
        if !failures.isEmpty {
            fail("Couldn’t fully redo \(entry.title): " + failures.map { "\(URL(filePath: $0.path).lastPathComponent): \($0.message)" }
                .joined(separator: "; ") + ". The rest was redone. Check the items listed in Finder; they may have been moved or changed since, and Undo reverses what was redone.")
        }
    }

    private func fail(_ message: String, alertIfSilenced: Bool = true) {
        log.error("\(message, privacy: .private)")
        Notifier.post(message, alertIfSilenced: alertIfSilenced)
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case let error as ArchiveError: error.description
        case let error as TransferError: error.description
        case let error as Admin.Failure: error.description
        case let error as ACLError: error.description
        case let error as CustomStringConvertible where !(error is NSError): error.description
        default: error.localizedDescription
        }
    }
}

extension JournalEntry {
    /// "Undo Rename 2 items", with an ellipsis when undoing it asks for an administrator's password.
    func undoTitle(_ suffix: String = "") -> String { "Undo \(title)\(suffix)" + (adminUndo == nil ? "" : "…") }
    /// The same for an entry on the redo stack, which re-applies the change.
    func redoTitle(_ suffix: String = "") -> String { "Redo \(title)\(suffix)" + (adminUndo == nil ? "" : "…") }
}

/// Set from the menu bar’s Cancel; read by the job’s worker thread.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}
