// Run through run-extension-config-cache.py with native AppKit and disposable paths.
import AppKit
import FinderSync
import RightClickEntriesCore
import Synchronization

enum Fixture {
    struct Counts: Equatable {
        var urls = 0
        var stats = 0
        var reads = 0
        var failedReads = 0
    }

    final class ReadGate: Sendable {
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
    }

    struct State {
        var counts = Counts()
        var failRead = false
        var gate: ReadGate?
    }

    static let headless = true
    static let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
    static let home = root.appending(path: "Home")
    static let group = root.appending(path: "Group")
    static let folder: URL? = root
    static let selection: [URL]? = [root.appending(path: "selected.txt")]
    static let state = Mutex(State())
    static let sent = Mutex<CommandEnvelope?>(nil)
    static var counts: Counts { state.withLock { $0.counts } }

    static func container(_ id: String) -> URL? {
        precondition(id == "KWC2STWM87.com.sarvagnan.RightClickEntries")
        return group
    }

    static func resolved() {
        precondition(!Thread.isMainThread, "Menu config URL resolved on the main thread")
        state.withLock { $0.counts.urls += 1 }
    }

    static func stating() {
        precondition(!Thread.isMainThread, "Menu config stat on the main thread")
        state.withLock { $0.counts.stats += 1 }
    }

    static func reading() throws {
        precondition(!Thread.isMainThread, "Menu config read on the main thread")
        let fail = state.withLock { state in
            state.counts.reads += 1
            if state.failRead { state.counts.failedReads += 1 }
            return state.failRead
        }
        if fail { throw CocoaError(.fileReadNoPermission) }
    }

    static func didRead() {
        guard let gate = state.withLock({ state in
            defer { state.gate = nil }
            return state.gate
        }) else { return }
        gate.entered.signal()
        precondition(gate.resume.wait(timeout: .now() + 5) == .success, "Blocked read did not resume")
    }

    static func capture(_ url: URL) throws {
        let envelope = try CommandURL.decode(url)
        sent.withLock { $0 = envelope }
    }
}

@main
struct ExtensionConfigCacheFixture {
    @MainActor
    static func main() throws {
        let edition = CommandLine.arguments[2]
        precondition(Edition.isAppStore == (edition == "app-store"))
        let base = Edition.isAppStore ? Fixture.group : Fixture.home
        let url = base.appending(path: "Library/Application Support/RightClickEntries/MenuConfig.json")
        let wrongBase = Edition.isAppStore ? Fixture.home : Fixture.group

        func config(_ title: String, _ action: MenuAction = .copyPath(.name)) -> MenuConfig {
            MenuConfig(nodes: [.entry(MenuEntry(title, action: action))])
        }
        // A marker at the wrong edition's path must never be read.
        try MenuConfigStore.save(config("Wrong edition"), to:
            wrongBase.appending(path: "Library/Application Support/RightClickEntries/MenuConfig.json"))
        let ext = FinderSync()
        let receiver = FinderSync()
        func items() -> [NSMenuItem] { ext.menu(for: FIMenuKind(rawValue: UInt(MenuKind.items.rawValue))!)!.items }
        func wait(_ what: String, until check: () -> Bool) {
            let deadline = ContinuousClock.now + .seconds(5)
            while !check() {
                precondition(ContinuousClock.now < deadline, "Timed out: \(what)")
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        func repeatOpens(_ count: Int, title: String?, phase: String) {
            let before = Fixture.counts
            let time = ContinuousClock.now
            for _ in 0..<count {
                let titleShown = items().first?.title
                if let title { precondition(titleShown == title, "Unexpected menu in \(phase): \(String(describing: titleShown))") }
            }
            let after = Fixture.counts
            precondition(before == after, "Config I/O during \(phase): \(before) -> \(after)")
            print("\(edition) \(phase): \(count) opens in \(time.duration(to: .now)); URL/stat/read=0/0/0")
        }
        func inode() throws -> NSNumber {
            try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.systemFileNumber] as! NSNumber
        }

        let fallback = items().map(\.title)
        precondition(!fallback.isEmpty && !fallback.contains("Wrong edition"))
        wait("initial missing-file probe") { Fixture.counts.stats > 0 }
        repeatOpens(20, title: fallback.first, phase: "initially missing")

        try MenuConfigStore.save(config("A", .copyPath(.posix)), to: url)
        wait("first appearance while no menu is opening") { Fixture.counts.reads > 0 }
        wait("first configured menu") { items().first?.title == "A" }
        let displayed = items().first!
        repeatOpens(100, title: "A", phase: "unchanged")
        let idleCounts = Fixture.counts
        Thread.sleep(forTimeInterval: 1.1)
        precondition(Fixture.counts == idleCounts, "Healthy watch still polls")

        let oldInode = try inode()
        Fixture.state.withLock { $0.failRead = true }
        try MenuConfigStore.save(config("B"), to: url)
        let replacementInode = try inode()
        precondition(oldInode != replacementInode)
        wait("read failure") { Fixture.counts.failedReads > 0 }
        wait("fallback following a read failure") { items().map(\.title) == fallback }
        let failureCounts = Fixture.counts
        Fixture.state.withLock { $0.failRead = false }
        wait("retry while no menu is opening") { Fixture.counts.reads > failureCounts.reads }
        wait("retry without a second edit") { items().first?.title == "B" }
        precondition(try! inode() == replacementInode)
        precondition(Fixture.counts.failedReads == failureCounts.failedReads)
        repeatOpens(100, title: "B", phase: "after recovery")
        print("\(edition) recovered after \(failureCounts.failedReads) denied read(s) on unchanged replacement inode")

        // Pause a real read after decode, then publish two more atomic replacements.
        let gate = Fixture.ReadGate()
        Fixture.state.withLock { $0.gate = gate }
        try MenuConfigStore.save(config("C"), to: url)
        precondition(gate.entered.wait(timeout: .now() + 5) == .success, "Background read never started")
        repeatOpens(100, title: "B", phase: "read blocked")
        let clickCounts = Fixture.counts
        receiver.runCommand(displayed.copy() as! NSMenuItem)
        precondition(Fixture.counts == clickCounts)
        let sent = Fixture.sent.withLock { $0 }
        precondition(sent?.action == .copyPath(.posix) && sent?.menuKind == .items)
        precondition(sent?.selection == Fixture.selection?.map(\.path))
        print("\(edition) copied old item click forwarded A during blocked read with URL/stat/read=0/0/0")
        try MenuConfigStore.save(config("D"), to: url)
        try MenuConfigStore.save(config("E", .copyPath(.fileURL)), to: url)
        let latest = Fixture.ReadGate()
        Fixture.state.withLock { $0.gate = latest }
        gate.resume.signal()
        precondition(latest.entered.wait(timeout: .now() + 5) == .success, "Latest config read never started")
        precondition(items().first?.title == "B", "Published a superseded config")
        latest.resume.signal()
        wait("latest of overlapping replacements") { items().first?.title == "E" }
        receiver.runCommand(items().first!)
        precondition(Fixture.sent.withLock { $0?.action } == .copyPath(.fileURL))
        repeatOpens(100, title: "E", phase: "after overlapping replacements")

        // Permanently invalid content still falls back, and in-place changes are observed too.
        let currentInode = try inode()
        try Data("invalid JSON".utf8).write(to: url)
        precondition(try! inode() == currentInode)
        wait("fallback for malformed config") { items().map(\.title) == fallback }
        try JSONEncoder().encode(config("F")).write(to: url)
        precondition(try! inode() == currentInode)
        wait("in-place repair") { items().first?.title == "F" }

        try FileManager.default.removeItem(at: url)
        wait("fallback after deletion") { items().map(\.title) == fallback }
        try MenuConfigStore.save(config("G"), to: url)
        wait("reappearance after deletion") { items().first?.title == "G" }
        precondition(Fixture.counts.urls == 1)
        repeatOpens(100, title: "G", phase: "after reappearance")
        print("\(edition) totals: \(Fixture.counts)")
    }
}
