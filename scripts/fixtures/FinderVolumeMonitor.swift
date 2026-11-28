import AppKit
import FinderSync
import RightClickEntriesCore
import Synchronization

struct ConfigCache {
    static let shared = ConfigCache()
    let config = MenuConfig(nodes: [.entry(MenuEntry("Copy Path", action: .copyPath(.posix)))])
}

struct UndoCache {
    static let shared = UndoCache()
    var current: UndoAnnouncement.State? { nil }
    func start() {}
}

enum Forwarder {
    static func send(_ envelope: CommandEnvelope) { preconditionFailure("Unexpected menu action") }
}

enum Fixture {
    final class Gate: Sendable {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let released = Mutex(false)
    }

    struct State {
        var volumes: [URL]?
        var gate: Gate?
        var scansOnMain: [Bool] = []
    }

    final class Controller: Sendable {
        private let registrations = Mutex<[Set<URL>]>([])
        var writes: [Set<String>] {
            registrations.withLock { history in
                history.map { Set($0.map { $0.path(percentEncoded: false) }) }
            }
        }

        var directoryURLs: Set<URL> {
            get { registrations.withLock { $0.last ?? [] } }
            set {
                precondition(Thread.isMainThread, "Finder directory registration must be on the main thread")
                registrations.withLock { $0.append(newValue) }
            }
        }

        func selectedItemURLs() -> [URL]? { [URL(filePath: "/fixture/item.txt")] }
        func targetedURL() -> URL? { URL(filePath: "/fixture") }
    }

    static let notifications = NotificationCenter()
    static let controller = Controller()
    static let state = Mutex(State())

    static func mountSet(_ names: [String]?, gate: Gate? = nil) {
        state.withLock { state in
            state.volumes = names?.map { URL(filePath: "/Volumes/\($0)", directoryHint: .isDirectory) }
            state.gate = gate
        }
    }

    static func mountedVolumeURLs(includingResourceValuesForKeys keys: [URLResourceKey]?,
                                  options: FileManager.VolumeEnumerationOptions) -> [URL]? {
        precondition(keys == nil && options == [.skipHiddenVolumes])
        let (volumes, gate) = state.withLock { state in
            state.scansOnMain.append(Thread.isMainThread)
            defer { state.gate = nil }
            return (state.volumes, state.gate)
        }
        if let gate {
            gate.started.signal()
            precondition(gate.resume.wait(timeout: .now() + 4) == .success, "Volume gate never released")
        }
        return volumes
    }
}

@main @MainActor
final class FinderVolumeMonitorFixture {
    @MainActor
    private final class Probe {
        var inputMs: Double?
        var menuMs: Double?
        var inputWhileHeld = false
        var menuWhileHeld = false
        var directories: Set<String> = []
    }

    private var finder: FinderSync!
    private var failures = 0
    private let gateDuration = DispatchTimeInterval.milliseconds(300)

    static func main() {
        let fixture = FinderVolumeMonitorFixture()
        fixture.run()
        exit(fixture.failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    private func check(_ message: String, _ passed: Bool) {
        guard !passed else { return }
        failures += 1
        print("FAIL: \(message)")
    }

    private func paths(_ names: String...) -> Set<String> {
        Set(["/"] + names.map { "/Volumes/\($0)/" })
    }

    private func wait(_ label: String, until finished: () -> Bool) {
        let deadline = ContinuousClock.now + .seconds(4)
        while !finished() && ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        check("finished \(label)", finished())
    }

    private func pumpMain(for duration: Duration) {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
    }

    private func exercise(_ label: String, volumes: [String]?, whileBlocked: Set<String>, eventually: Set<String>,
                          trigger: () -> Void, overlapping: @escaping @MainActor () -> Void = {}) {
        let gate = Fixture.Gate()
        Fixture.mountSet(volumes, gate: gate)
        let probe = Probe()
        let hold = gateDuration
        DispatchQueue.global(qos: .userInitiated).async {
            precondition(gate.started.wait(timeout: .now() + 4) == .success, "Volume scan never started")
            let queuedAt = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.async {
                probe.inputMs = Double(DispatchTime.now().uptimeNanoseconds - queuedAt) / 1_000_000
                probe.inputWhileHeld = !gate.released.withLock { $0 }
            }
            DispatchQueue.main.async {
                let menu = self.finder.menu(for: .contextualMenuForItems)
                probe.menuMs = Double(DispatchTime.now().uptimeNanoseconds - queuedAt) / 1_000_000
                probe.menuWhileHeld = !gate.released.withLock { $0 }
                probe.directories = Fixture.controller.writes.last ?? []
                self.check("\(label) menu contains the configured action", menu?.items.map(\.title) == ["Copy Path"])
                overlapping()
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + hold) {
                gate.released.withLock { $0 = true }
                gate.resume.signal()
            }
        }
        trigger()
        wait("\(label) menu and monitoring") {
            probe.menuMs != nil && Fixture.controller.writes.last == eventually && gate.released.withLock { $0 }
        }
        let timing = String(format: "input %.1f ms, menu %.1f ms", probe.inputMs ?? -1, probe.menuMs ?? -1)
        print("\(label): \(timing); queued work ran during gate \(probe.inputWhileHeld)/\(probe.menuWhileHeld); "
            + "at menu \(probe.directories.sorted()); final \(Fixture.controller.writes.last?.sorted() ?? [])")
        check("\(label) input and menu ran while scan was held and within 150 ms",
              probe.inputWhileHeld && probe.menuWhileHeld && (probe.inputMs ?? .infinity) < 150 && (probe.menuMs ?? .infinity) < 150)
        check("\(label) retained monitored directories \(whileBlocked.sorted()) during slow enumeration",
              probe.directories == whileBlocked)
    }

    private func post(_ name: Notification.Name) {
        Fixture.notifications.post(name: name, object: nil)
    }

    private func run() {
        exercise("startup", volumes: ["A"], whileBlocked: paths(), eventually: paths("A")) {
            finder = FinderSync()
        }
        let writesAfterStartup = Fixture.controller.writes
        let scansAfterStartup = Fixture.state.withLock { $0.scansOnMain.count }
        let secondFinder = FinderSync()
        check("a second extension instance has the configured menu",
              secondFinder.menu(for: .contextualMenuForItems)?.items.map(\.title) == ["Copy Path"])
        pumpMain(for: .milliseconds(40))
        check("a second extension instance shares the existing monitor",
              Fixture.controller.writes == writesAfterStartup
                  && Fixture.state.withLock { $0.scansOnMain.count } == scansAfterStartup)

        exercise("mount", volumes: ["A", "B"], whileBlocked: paths("A"), eventually: paths("A", "B")) {
            post(NSWorkspace.didMountNotification)
        }
        exercise("unmount", volumes: ["B"], whileBlocked: paths("A", "B"), eventually: paths("B")) {
            post(NSWorkspace.didUnmountNotification)
        }

        let writesBeforeBurst = Fixture.controller.writes.count
        let scansBeforeBurst = Fixture.state.withLock { $0.scansOnMain.count }
        exercise("burst", volumes: ["B", "C"], whileBlocked: paths("B"), eventually: paths("E")) {
            post(NSWorkspace.didMountNotification)
        } overlapping: {
            Fixture.mountSet(["C"])
            self.post(NSWorkspace.didUnmountNotification)
            Fixture.mountSet(["C", "D", "E"])
            self.post(NSWorkspace.didMountNotification)
            Fixture.mountSet(["E"])
            self.post(NSWorkspace.didUnmountNotification)
        }
        pumpMain(for: .milliseconds(40))
        let burstWrites = Fixture.controller.writes.dropFirst(writesBeforeBurst)
        let scans = Fixture.state.withLock { $0.scansOnMain }
        print("burst registrations: \(burstWrites.map { $0.sorted() }); scans: \(scans.count - scansBeforeBurst)")
        check("superseded scans never published directories", Array(burstWrites) == [paths("E")])
        check("burst was coalesced into the held scan and one follow-up", scans.count - scansBeforeBurst == 2)

        exercise("off-main post", volumes: ["E", "F"], whileBlocked: paths("E"), eventually: paths("E", "F")) {
            DispatchQueue.global().async {
                Fixture.notifications.post(name: NSWorkspace.didMountNotification, object: nil)
            }
        }

        Fixture.mountSet(nil)
        post(NSWorkspace.didUnmountNotification)
        wait("root remains registered when enumeration returns nil") { Fixture.controller.writes.last == paths() }
        print("fallback registrations: \(Fixture.controller.writes.last?.sorted() ?? [])")
        check("volume enumeration stayed off the main thread", Fixture.state.withLock { !$0.scansOnMain.contains(true) })
        print("\(failures) failures")
    }
}
