import AppKit
import FinderToolsCore
import Observation
import os

/// Long-running operations: progress and Cancel in the menu bar, results in the activity
/// log, and an undo journal for everything that can be reversed.
@MainActor @Observable
final class JobCenter {
    struct Job: Identifiable {
        let id = UUID()
        let title: String
        /// 0…1, or nil while the size is unknown.
        var fraction: Double?
        let cancel: CancelFlag
    }

    private(set) var jobs: [Job] = []
    /// Newest last, mirrored from the journal file.
    private(set) var undoable: [JournalEntry] = []
    @ObservationIgnored private let journal = Journal()
    @ObservationIgnored private let log = Logger(subsystem: "local.findertools.FinderTools", category: "JobCenter")
    @ObservationIgnored private unowned let activity: ActivityLog

    init(activity: ActivityLog) {
        self.activity = activity
        undoable = journal.entries()
    }

    /// Runs `work` off the main thread. `work` gets a progress reporter (0…1) and a cancel
    /// check, and returns the journal entry plus a message for the activity log.
    @discardableResult
    func run(_ title: String,
             work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: CancelFlag) throws -> (JournalEntry?, String))
        async -> Bool {
        let flag = CancelFlag()
        let job = Job(title: title, fraction: nil, cancel: flag)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        let id = job.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let index = self?.jobs.firstIndex(where: { $0.id == id }) else { return }
                self?.jobs[index].fraction = min(max(fraction, 0), 1)
            }
        }
        let result = await Task.detached(priority: .userInitiated) { Result { try work(report, flag) } }.value
        switch result {
        case let .success((entry, message)):
            if let entry { record(entry) }
            activity.record(message)
            return true
        case let .failure(error):
            if let partial = error as? PartialFailure {
                record(partial.entry)
                if partial.underlying is CancellationError {
                    activity.record("\(title) cancelled. Undo reverses what was done.")
                    return false
                }
                fail("\(title) failed: \(partial.message)" + (partial.entry.steps.isEmpty ? "" : " Undo reverses what was done."))
            } else if error is CancellationError || (error as? Admin.Failure)?.cancelled == true {
                activity.record("\(title) cancelled.")
            } else {
                fail("\(title) failed: \(describe(error))")
            }
            return false
        }
    }

    private func record(_ entry: JournalEntry) {
        guard !entry.steps.isEmpty else { return }
        do {
            try journal.append(entry)
        } catch {
            activity.record("Couldn't save undo information: \(error.localizedDescription)", failed: true)
        }
        undoable = journal.entries()
    }

    /// Picks up entries written outside the job center (App Intents).
    func reloadUndo() { undoable = journal.entries() }

    func undoLast() async {
        guard let entry = undoable.last else { return }
        if let commands = entry.adminUndo, !commands.isEmpty {
            do {
                try await Task.detached { try Admin.run(commands, reason: "Finder Tools needs to undo “\(entry.title)”.") }.value
                try? journal.remove(entry.id)
                undoable = journal.entries()
                activity.record("Undid \(entry.title)")
            } catch let failure as Admin.Failure where failure.cancelled {
                activity.record("Undo of \(entry.title) cancelled.")
            } catch {
                fail("Couldn't undo \(entry.title): \(describe(error))")
            }
            return
        }
        let failures = await Task.detached { Undo.undo(entry) }.value
        try? journal.remove(entry.id)
        undoable = journal.entries()
        if failures.isEmpty {
            activity.record("Undid \(entry.title)")
        } else {
            fail("Couldn't fully undo \(entry.title): " + failures.map { "\(URL(filePath: $0.path).lastPathComponent): \($0.message)" }
                .joined(separator: "; "))
        }
    }

    private func fail(_ message: String) {
        log.error("\(message, privacy: .public)")
        activity.record(message, failed: true)
        Notifier.post(message)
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

/// Set from the menu bar's Cancel; read by the job's worker thread.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}
