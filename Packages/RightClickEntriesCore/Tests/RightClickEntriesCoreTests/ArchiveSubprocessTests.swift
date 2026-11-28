import Dispatch
import Foundation
import Testing
@testable import RightClickEntriesCore

struct ArchiveSubprocessTests {
    @Test func heldArchiveLetsAnotherTaskRunAndCleansUpOnCancellation() async throws {
        let fixture = try Fixture()
        let source = try fixture.file("source.txt", "source")
        let helper = try fixture.file("archive-helper", """
            #!/bin/sh
            trap 'exit 0' TERM
            printf partial > "$4"
            touch started
            for attempt in $(seq 1 200); do
                [ -e release ] && exit 0
                sleep 0.05
            done
            exit 1
            """)
        try fixture.fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path(percentEncoded: false))
        let started = fixture.root.appending(path: "started")
        let release = fixture.root.appending(path: "release")
        let executor = SingleWorkerExecutor()
        let archive = Task.detached(executorPreference: executor) {
            try await Archiver.compressAsync([source], format: .sevenZip, sevenZip: helper.path(percentEncoded: false))
        }

        let startDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !fixture.fm.fileExists(atPath: started.path(percentEncoded: false)), ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let didStart = fixture.fm.fileExists(atPath: started.path(percentEncoded: false))
        let heartbeat = DispatchSemaphore(value: 0)
        Task.detached(executorPreference: executor) { heartbeat.signal() }
        let progressed = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: heartbeat.wait(timeout: .now() + .seconds(1)) == .success)
            }
        }

        archive.cancel()
        if !didStart || !progressed {
            // Release a helper that occupied the only worker so a regression fails promptly.
            try Data().write(to: release)
        }
        #expect(didStart)
        #expect(progressed)
        await #expect(throws: CancellationError.self) { try await archive.value }
        let names = try fixture.fm.contentsOfDirectory(atPath: fixture.root.path(percentEncoded: false))
        #expect(!names.contains(where: { $0.hasPrefix(".ft-") || $0.hasSuffix(".7z") }))
    }
}

private final class SingleWorkerExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "ArchiveSubprocessTests.swift-tasks")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
