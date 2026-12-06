import AppKit
import Observation
import RightClickEntriesCore
import os

/// Long-running operations: progress and Cancel in the menu bar, a notification when one
/// fails, and undo for everything that can be reversed. Undo history is kept in memory only.
@MainActor @Observable
final class JobCenter {
    @Observable
    final class Job: Identifiable {
        let id: UUID
        let title: String
        /// 0…1, or nil while the size is unknown.
        var fraction: Double?
        let cancel: CancelFlag
        /// False for work that can't be interrupted (an administrator command, a single
        /// attribute change), so no Stop is offered for it.
        let canStop: Bool

        fileprivate init(id: UUID = UUID(), title: String, cancel: CancelFlag, canStop: Bool) {
            self.id = id
            self.title = title
            self.cancel = cancel
            self.canStop = canStop
        }
    }

    private(set) var jobs: [Job] = []
    /// Called when a job is still running after a second, to show the progress window.
    @ObservationIgnored var onLongJob: (() -> Void)?
    private var journal = Journal() {
        didSet {
            if journal.entries.last?.id != oldValue.entries.last?.id { announceUndo() }
        }
    }
    /// Operations just undone, newest last, each as the entry that re-applies it.
    private var redoStack: [JournalEntry] = []
    @ObservationIgnored private let log = Logger(subsystem: "com.sarvagnan.RightClickEntries", category: "JobCenter")

    @ObservationIgnored private var undoRequests: NSObjectProtocol?
    @ObservationIgnored private var withdrawingUndo = false
    private let undoAnnouncements = DispatchQueue(label: "com.sarvagnan.RightClickEntries.undo")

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
        guard !withdrawingUndo else { return }
        let state = journal.entries.last.map { UndoAnnouncement.State(id: $0.id, title: $0.undoTitle()) }
        let payload = UndoAnnouncement.encode(state)
        undoAnnouncements.async { Self.postUndo(payload) }
    }

    /// Withdraws Finder's Undo item: undo history goes when the app quits.
    func withdrawUndo() async {
        withdrawingUndo = true
        // The withdrawal must be sent after earlier announcements and before the process exits.
        await withCheckedContinuation { continuation in
            undoAnnouncements.async {
                Self.postUndo(UndoAnnouncement.encode(nil))
                continuation.resume()
            }
        }
    }

    private nonisolated static func postUndo(_ payload: String) {
        DistributedNotificationCenter.default().postNotificationName(UndoAnnouncement.changed, object: payload,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// Operations that can be undone, newest last.
    var undoable: [JournalEntry] { journal.entries }

    /// The operation Redo would re-apply.
    var redoable: JournalEntry? { redoStack.last }

    /// How a job ended, including when Stop leaves completed changes on disk.
    enum Outcome: Equatable {
        case done, stopped
        case stoppedWithChanges(String)
        case failed(String)

        var succeeded: Bool { self == .done }
        /// The failure, for a window that shows it next to its own controls.
        var failure: String? { if case let .failed(message) = self { message } else { nil } }
        var stopMessage: String? { if case let .stoppedWithChanges(message) = self { message } else { nil } }
        var interruptionMessage: String? { failure ?? stopMessage }
    }

    struct TransferAttempt {
        let outcome: Outcome
        var retry: TransferPlan?
        var hasChanges = false
    }

    func planTransfer(_ sources: [URL], into folder: URL, mode: TransferMode) async throws -> TransferPlan {
        let cancel = CancelFlag()
        return try await track("Planning \(mode.verb.lowercased()) to “\(folder.lastPathComponent)”", cancel: cancel) {
            try await withTaskCancellationHandler {
                let result = await Task.detached(priority: .userInitiated) {
                    try Transfer.plan(sources, into: folder, mode: mode, isCancelled: { cancel.isCancelled })
                }.result
                if cancel.isCancelled { throw CancellationError() }
                return try result.get()
            } onCancel: {
                cancel.cancel()
            }
        }
    }

    func runTransfer(_ plan: TransferPlan, shownInWindow: Bool = false) async -> TransferAttempt {
        let what = plan.items.count == 1 ? plan.items[0].source.lastPathComponent : "\(plan.items.count) items"
        let action = plan.mode == .copy ? "Copying" : "Moving"
        var retry: TransferPlan?
        var hasChanges = false
        let outcome = await runReporting("\(action) \(what)", shownInWindow: shownInWindow, onPartialFailure: { partial in
            retry = partial.transferRetry
            hasChanges = !partial.entry.steps.isEmpty
            return hasChanges && retry != nil
        }, work: { progress, cancel in
            let isCancelled: @Sendable () -> Bool = { cancel.isCancelled }
            let total = try Transfer.estimateCopyBytes(plan, isCancelled: isCancelled).map { Double(max($0, 1)) }
            if isCancelled() { throw CancellationError() }
            let result = try Transfer.apply(plan, progress: { bytes in
                if let total { progress(Double(bytes) / total) }
            }, isCancelled: isCancelled)
            return result.entry
        })
        return TransferAttempt(outcome: outcome, retry: retry, hasChanges: hasChanges)
    }

    func runSizeTrash(_ nodes: [SizeNode], title: String) async -> (moved: [SizeNode], failure: String?) {
        let result = await track(title) {
            await Task.detached(priority: .userInitiated) { SizeNode.moveToTrash(nodes, title: title) }.value
        }
        if !result.entry.steps.isEmpty { record(result.entry) }
        guard let failure = result.failure else { return (result.moved, nil) }
        var message = failure
        if !result.moved.isEmpty {
            message = "Moved \(result.moved.count) of \(nodes.count) selected items to the Trash. \(failure)"
            if !result.entry.steps.isEmpty {
                message += result.entry.steps.count == result.moved.count
                    ? " Undo is available for the moved items."
                    : " Undo is available for the earlier moves."
            }
        }
        fail(message, alertIfSilenced: false)
        return (result.moved, message)
    }

    /// Runs `work` off the main thread. `work` gets a progress reporter (0…1) and a cancel
    /// check, and returns what undo needs (nil when there’s nothing to undo). True when it
    /// succeeded.
    @discardableResult
    func run(_ title: String,
             work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: CancelFlag) async throws -> JournalEntry?)
        async -> Bool {
        await runReporting(title, work: work).succeeded
    }

    /// `run`, telling how it ended, so a window that stays open can say why it failed.
    /// `shownInWindow`: the caller's window shows the failure, so when notifications are off
    /// it isn't repeated in an alert.
    /// `onPartialFailure` returns whether the caller will open a recovery window.
    @discardableResult
    func runReporting(_ title: String, shownInWindow: Bool = false, canStop: Bool = true, jobID: UUID = UUID(),
                      onPartialFailure: ((PartialFailure) -> Bool)? = nil,
                      work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: CancelFlag) async throws -> JournalEntry?)
        async -> Outcome {
        let flag = CancelFlag()
        let job = Job(id: jobID, title: title, cancel: flag, canStop: canStop)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.jobs.contains(where: { $0.id == job.id }) == true { self?.onLongJob?() }
        }
        let progress = OSAllocatedUnfairLock(initialState: Optional<Double>.none)
        let progressUpdates = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                let fraction = progress.withLock { $0 }
                if job.fraction != fraction { job.fraction = fraction }
            }
        }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<JournalEntry?, Error> in
            do {
                let entry = try await work({ fraction in
                    guard fraction.isFinite else { return }
                    progress.withLock { $0 = min(max(fraction, 0), 1) }
                }, flag)
                return .success(entry)
            } catch {
                return .failure(error)
            }
        }.value
        progressUpdates.cancel()
        job.fraction = progress.withLock { $0 }
        switch result {
        case let .success(entry):
            if let entry { record(entry) }
            return .done
        case let .failure(error):
            if let recovery = error as? Admin.ACLRecovery {
                record(recovery.entry)
                let message = "\(title) could not be confirmed: \(describe(recovery.underlying)) Administrator Undo can attempt to restore the saved ACL."
                fail(message, alertIfSilenced: !shownInWindow)
                return .failed(message)
            }
            if let partial = error as? PartialFailure {
                let hasChanges = !partial.entry.steps.isEmpty || !(partial.entry.adminUndo ?? []).isEmpty
                let showsRecovery = onPartialFailure?(partial) ?? false
                let recoveryPath = partial.transferRetry?.publishedCopyPath
                let recovery = recoveryPath.map { " A copy was published at “\($0)”. The move is incomplete." } ?? ""
                if hasChanges { record(partial.entry) }
                if partial.underlying is CancellationError {
                    guard hasChanges else { return .stopped }
                    let undo = recoveryPath == nil ? " Undo reverses them." : " See Undo History for recovery."
                    let message = "\(title) stopped: Some changes were completed." + recovery + undo
                    if !shownInWindow { Notifier.post(message, alertIfSilenced: !showsRecovery) }
                    return .stoppedWithChanges(message)
                }
                let undo = recoveryPath == nil ? (hasChanges ? " Undo reverses what was done." : "") : " See Undo History for recovery."
                let message = "\(title) failed: \(partial.message)" + recovery + undo
                fail(message, alertIfSilenced: !shownInWindow && !showsRecovery)
                return .failed(message)
            }
            guard !(error is CancellationError || (error as? Admin.Failure)?.cancelled == true) else { return .stopped }
            let message = "\(title) failed: \(describe(error)) \(Problem(error).advice)"
            fail(message, alertIfSilenced: !shownInWindow)
            return .failed(message)
        }
    }

    /// Requests Stop for one active operation.
    func stop(_ id: UUID) {
        jobs.first { $0.id == id && $0.canStop }?.cancel.cancel()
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
    func track<T>(_ title: String, cancel: CancelFlag? = nil, showsProgress: Bool = true,
                  _ work: () async throws -> T) async rethrows -> T {
        let job = Job(title: title, cancel: cancel ?? CancelFlag(), canStop: cancel != nil)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        // Like other operations: still running after a second, the progress window comes up.
        if showsProgress {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if self?.jobs.contains(where: { $0.id == job.id }) == true { self?.onLongJob?() }
            }
        }
        return try await work()
    }

    func undoLast() async {
        guard !undoing, let entry = journal.entries.last else { return }
        undoing = true
        defer { undoing = false }
        await track("Undo \(entry.title)") { await reverseLast(entry) }
        NotificationCenter.default.post(name: JobCenter.filesRestored, object: nil)
    }

    /// Posted after an Undo or Redo, so windows showing the files (Compare Folders) look again.
    static let filesRestored = Notification.Name("com.sarvagnan.RightClickEntries.filesRestored")

    private func reverseLast(_ entry: JournalEntry) async {
        if let commands = entry.adminUndo, !commands.isEmpty {
            do {
                try await Task.detached { try await Admin.run(commands, reason: "RightClickEntries needs to undo “\(entry.title)”.") }.value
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
        let unresolved = Set(failures.compactMap(\.recoveryStep))
        journal.retainSteps(unresolved, in: entry.id)
        if let redo { redoStack.append(redo) }
        if !failures.isEmpty {
            let guidance = unresolved.isEmpty ? " The rest was undone; the items listed may have been moved or changed since."
                : " Undo History still lists the unfinished recovery."
            fail("Couldn’t fully undo \(entry.title): " + failures.map { "\(URL(filePath: $0.path).lastPathComponent): \($0.message)" }
                .joined(separator: "; ") + "." + guidance)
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
                try await Task.detached { try await Admin.run(commands, reason: "RightClickEntries needs to redo “\(entry.title)”.") }.value
                redoStack.removeAll { $0.id == entry.id }
                if let again = entry.adminReversal { journal.append(again) }
            } catch let failure as Admin.Failure where failure.cancelled {
                // Dismissed the password prompt: leave it redoable.
            } catch {
                fail("Couldn’t redo \(entry.title): \(describe(error)) Some changes may already have been applied. \(Problem(error).advice)")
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
