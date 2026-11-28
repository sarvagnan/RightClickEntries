import Foundation
import RightClickEntriesCore

@main @MainActor
enum ChecksumStopFixture {
    static let notChecked = "Not checked: stopped before this file."
    static let unfinished = "Stopped before it finished."
    static let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    static let abcSHA256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    nonisolated static let chunkSize = 1 << 20

    static var finishedTasks = 0
    private static var deliveries: [String] = []
    private static var pendingDelivery: CheckedContinuation<Void, Never>?
    private static var workerResult: Result<[ChecksumAlgorithm: String], any Error>?
    private static var workerPaused = false
    private nonisolated static let resumeWorker = DispatchSemaphore(value: 0)

    static func beforeDelivery(_ url: URL, _ result: Result<[ChecksumAlgorithm: String], any Error>) async {
        deliveries.append(url.lastPathComponent)
        guard url.lastPathComponent.hasPrefix("hold-delivery-") else { return }
        workerResult = result
        await withCheckedContinuation { pendingDelivery = $0 }
    }

    nonisolated static func duringHash(_ url: URL, _ bytesRead: Int64) {
        guard url.lastPathComponent == "hold-worker", bytesRead == Int64(chunkSize) else { return }
        Task { @MainActor in workerPaused = true }
        precondition(resumeWorker.wait(timeout: .now() + 10) == .success, "Timed out waiting to resume hashing")
    }

    static func main() async {
        do {
            let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
            let untouched = root.appending(path: "untouched")
            try Data("abc".utf8).write(to: untouched)
            try await completedBeforeStop(root, untouched: untouched)
            try await failureBeforeStop(root, untouched: untouched)
            try await inFlightStop(root, untouched: untouched)
            try await stopBeforeWorkerStarts(untouched)
            print("Checksum Stop fixture passed")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    private static func completedBeforeStop(_ root: URL, untouched: URL) async throws {
        let finishedBefore = finishedTasks
        let empty = root.appending(path: "hold-delivery-empty")
        try Data().write(to: empty)
        let model = ChecksumModel(files: [empty, untouched])
        model.start()
        try await waitFor("completed worker waiting for delivery") { pendingDelivery != nil }
        let digests = try workerResult?.get()
        try expect(digests?[.sha256] == emptySHA256 && digests?.count == ChecksumAlgorithm.allCases.count,
                   "The worker must already have the real empty file's digests")
        try expect(model.isHashing && !model.stopped && model.rows[0].digests.isEmpty &&
                   model.rows[0].error == nil && model.rows[0].bytesRead == 0,
                   "The worker's result must still be outside the model")
        await Task { model.cancel() }.value
        try expect(model.stopped && !model.isHashing && model.rows[0].error == nil,
                   "Stop must leave the active row pending until delivery")
        try expectUntouched(model, index: 1)

        // A new window can finish while the old window is still waiting for its result.
        let next = ChecksumModel(files: [untouched])
        next.start()
        next.start()
        try await waitFor("normal completion") { !next.isHashing }
        try expectNormalCompletion(next)
        next.cancel()
        try expect(!next.stopped, "Stop after normal completion must leave the batch complete")

        resumeDelivery()
        try await waitFor("completed row delivery") { finishedTasks == finishedBefore + 2 }
        let row = model.rows[0]
        try expect(row.digests == digests && row.error == nil && row.bytesRead == 0 && row.size == 0,
                   "Completed row must show the digests, no error and full 0/0 progress")
        model.pasted = emptySHA256
        try expect(model.matchDescription?.state == .matched, "The completed digest must remain matchable")
        try expectUntouched(model, index: 1)
        try expect(model.stopped && !model.isHashing, "The stopped batch must remain stopped after delivery")
        try expectNormalCompletion(next)
        try expect(deliveries == [empty.lastPathComponent, untouched.lastPathComponent],
                   "The old worker must leave the second row untouched and the new model must start once")
    }

    private static func failureBeforeStop(_ root: URL, untouched: URL) async throws {
        let finishedBefore = finishedTasks
        let missing = root.appending(path: "hold-delivery-missing")
        let model = ChecksumModel(files: [missing, untouched])
        model.start()
        try await waitFor("failed worker waiting for delivery") { pendingDelivery != nil }
        guard case let .failure(error)? = workerResult else { throw FixtureError("Expected a file read failure") }
        let problem = Problem(error)
        try expect(problem.recovery == .missing, "The worker must report the missing file")
        model.cancel()
        try expect(model.rows[0].error == nil, "Stop must leave the active row pending before error delivery")
        resumeDelivery()
        try await waitFor("file read failure delivery") { finishedTasks == finishedBefore + 1 }
        let row = model.rows[0]
        try expect(row.digests.isEmpty && row.error == "\(problem.message) \(problem.advice)" &&
                   row.bytesRead == 0 && row.size == 0, "Stop must preserve a genuine file read failure")
        try expectUntouched(model, index: 1)
    }

    private static func inFlightStop(_ root: URL, untouched: URL) async throws {
        let finishedBefore = finishedTasks
        let big = root.appending(path: "hold-worker")
        try Data(repeating: 7, count: 2 * chunkSize).write(to: big)
        let model = ChecksumModel(files: [big, untouched])
        model.start()
        try await waitFor("first real chunk and its progress poll") {
            workerPaused && model.rows[0].bytesRead == Int64(chunkSize)
        }
        model.cancel()
        resumeWorker.signal()
        try await waitFor("active worker cancellation") { finishedTasks == finishedBefore + 1 }
        let row = model.rows[0]
        try expect(model.stopped && !model.isHashing && row.digests.isEmpty && row.error == unfinished &&
                   row.bytesRead == Int64(chunkSize) && row.size == Int64(2 * chunkSize),
                   "Stop must cancel ongoing hashing and retain the observed partial progress")
        try expectUntouched(model, index: 1)
    }

    private static func stopBeforeWorkerStarts(_ url: URL) async throws {
        let model = ChecksumModel(files: [url])
        let previousDeliveries = deliveries
        let finishedBefore = finishedTasks
        model.start()
        model.cancel()
        try await waitFor("cancelled task to exit before starting the worker") { finishedTasks == finishedBefore + 1 }
        try expect(model.stopped && !model.isHashing && deliveries == previousDeliveries,
                   "Stop before the task gets its first turn must skip the worker")
        try expectUntouched(model, index: 0)
    }

    private static func expectNormalCompletion(_ model: ChecksumModel) throws {
        let row = model.rows[0]
        try expect(!model.stopped && !model.isHashing && row.error == nil &&
                   row.digests.count == ChecksumAlgorithm.allCases.count && row.digests[.sha256] == abcSHA256 &&
                   row.bytesRead == 3 && row.size == 3, "New model must retain its own digests and progress")
    }

    private static func expectUntouched(_ model: ChecksumModel, index: Int) throws {
        let row = model.rows[index]
        try expect(row.digests.isEmpty && row.error == notChecked && row.bytesRead == 0 && row.size == 0,
                   "\(row.url.lastPathComponent) must report stopped before hashing or progress")
    }

    private static func resumeDelivery() {
        pendingDelivery?.resume()
        pendingDelivery = nil
        workerResult = nil
    }

    private static func waitFor(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw FixtureError("Timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw FixtureError(message) }
    }
}

private struct FixtureError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
