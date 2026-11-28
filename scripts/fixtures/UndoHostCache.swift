// Run through run-undo-host-cache.py. Finder and the host are never contacted.
import AppKit
import FinderSync
import RightClickEntriesCore
import Synchronization

enum Fixture {
    static let headless = true
    static let folder: URL? = URL(filePath: "/fixture", directoryHint: .isDirectory)
    static let selection: [URL]? = [URL(filePath: "/fixture/item.txt")]
    static let workspace = FixtureWorkspace()
    static let sent = Mutex<[CommandEnvelope]>([])
    static let lookups = Mutex(0)

    static func capture(_ url: URL) throws {
        let command = try CommandURL.decode(url)
        sent.withLock { $0.append(command) }
    }
}

struct ConfigCache {
    static let shared = ConfigCache()
    let config = MenuConfig(nodes: [.entry(MenuEntry("Copy Path", action: .copyPath(.posix)))])
}

final class FixtureWorkspace: NSObject, @unchecked Sendable {
    private(set) var apps: [FixtureApplication] = []
    @objc dynamic var runningApplications: [FixtureApplication] {
        get {
            Fixture.lookups.withLock { $0 += 1 }
            return apps
        }
        set { apps = newValue }
    }
}

final class FixtureApplication: NSObject, @unchecked Sendable {
    let bundleIdentifier: String?
    var isTerminated = false

    init(_ bundleIdentifier: String = UndoCache.hostID) {
        self.bundleIdentifier = bundleIdentifier
    }

    static func runningApplications(withBundleIdentifier id: String) -> [FixtureApplication] {
        Fixture.lookups.withLock { $0 += 1 }
        return Fixture.workspace.apps.filter { $0.bundleIdentifier == id && !$0.isTerminated }
    }
}

final class FixtureAnnouncements: Sendable {
    static let shared = FixtureAnnouncements()
    private let center = NotificationCenter()
    let requests = Mutex(0)
    let current = Mutex<UndoAnnouncement.State?>(nil)

    func addObserver(forName name: Notification.Name, object: Any?, queue: OperationQueue?,
                     using block: @escaping @Sendable (Notification) -> Void) -> NSObjectProtocol {
        center.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    func postNotificationName(_ name: Notification.Name, object: String?, userInfo: [AnyHashable: Any]?,
                              deliverImmediately: Bool) {
        precondition(name == UndoAnnouncement.request)
        requests.withLock { $0 += 1 }
        if Fixture.workspace.apps.contains(where: { $0.bundleIdentifier == UndoCache.hostID && !$0.isTerminated }) {
            publish(current.withLock { $0 })
        }
    }

    func publish(_ undo: UndoAnnouncement.State?) {
        current.withLock { $0 = undo }
        center.post(name: UndoAnnouncement.changed, object: UndoAnnouncement.encode(undo))
    }
}

@main
struct UndoHostCacheFixture {
    @MainActor
    static func main() {
        let startsRunning = CommandLine.arguments[1] == "running"
        let host = FixtureApplication()
        let unrelated = FixtureApplication("com.example.unrelated")
        let first = UndoAnnouncement.State(id: UUID(), title: "Undo Rename")
        let replacement = UndoAnnouncement.State(id: UUID(), title: first.title)
        let afterRestart = UndoAnnouncement.State(id: UUID(), title: "Undo Move")
        let announcements = FixtureAnnouncements.shared
        Fixture.workspace.runningApplications = startsRunning ? [unrelated, host] : [unrelated]
        if startsRunning { announcements.current.withLock { $0 = first } }
        let builder = FinderSync()
        let clickHandler = FinderSync()
        var failures = 0

        func check(_ label: String, _ passed: Bool) {
            if !passed {
                print("FAIL: \(label)")
                failures += 1
            }
        }

        func menu(_ kind: FIMenuKind = .contextualMenuForItems) -> NSMenu {
            builder.menu(for: kind)!
        }

        func undo(_ kind: FIMenuKind = .contextualMenuForItems) -> NSMenuItem? {
            menu(kind).items.last { $0.title.hasPrefix("Undo ") }
        }

        func click(_ item: NSMenuItem?, expecting command: CommandEnvelope?) {
            guard let item else {
                check("click has its original menu item", false)
                return
            }
            let sender = NSMenuItem(title: item.title, action: item.action, keyEquivalent: "")
            sender.tag = item.tag
            Fixture.sent.withLock { $0.removeAll() }
            clickHandler.runCommand(sender)
            check("click on \(item.title) sends \(String(describing: command?.action))",
                  Fixture.sent.withLock { $0 } == (command.map { [$0] } ?? []))
        }

        func undoCommand(_ undo: UndoAnnouncement.State, kind: MenuKind = .items) -> CommandEnvelope {
            CommandEnvelope(action: .undo(id: undo.id), menuKind: kind, selection: [], folder: nil)
        }

        func lookupCount(_ label: String, perform: () -> Void) {
            let before = Fixture.lookups.withLock { $0 }
            let requests = announcements.requests.withLock { $0 }
            perform()
            let delta = Fixture.lookups.withLock { $0 } - before
            let requestDelta = announcements.requests.withLock { $0 } - requests
            print("\(label): \(delta) host lookups, \(requestDelta) Undo requests")
            check("\(label) has no redundant host queries or requests", delta == 0 && requestDelta == 0)
        }

        print("Startup host \(startsRunning ? "running" : "absent")")
        check("startup availability", undo()?.title == (startsRunning ? first.title : nil))
        if !startsRunning {
            Fixture.workspace.runningApplications = [unrelated, host]
            check("host launch alone offers no Undo", undo() == nil)
            announcements.publish(first)
        }
        let original = undo()
        check("initial Undo title", original?.title == first.title)
        lookupCount("24 repeated menu opens") {
            for _ in 0..<8 {
                check("item menu offers Undo", undo()?.title == first.title)
                check("container menu offers Undo", undo(.contextualMenuForContainer)?.title == first.title)
                check("toolbar menu offers Undo", undo(.toolbarItemMenu)?.title == first.title)
            }
        }
        let ordinary = menu().items.first
        lookupCount("sidebar and ordinary click") {
            check("sidebar excludes Undo", undo(.contextualMenuForSidebar) == nil)
            click(ordinary, expecting: CommandEnvelope(
                action: .copyPath(.posix), menuKind: .items, selection: ["/fixture/item.txt"],
                folder: Fixture.folder?.path(percentEncoded: false)
            ))
        }
        let toolbar = undo(.toolbarItemMenu)
        lookupCount("8 copied Undo clicks") {
            for _ in 0..<4 {
                click(original, expecting: undoCommand(first))
                click(toolbar, expecting: undoCommand(first, kind: .toolbar))
            }
        }

        announcements.publish(replacement)
        let superseding = undo()
        check("replacement Undo with the same title is displayed", superseding?.title == first.title)
        lookupCount("superseded and replacement clicks") {
            click(original, expecting: nil)
            click(superseding, expecting: undoCommand(replacement))
        }

        announcements.publish(nil)
        lookupCount("withdrawn Undo menu and click") {
            check("withdrawal removes Undo", undo() == nil)
            click(superseding, expecting: nil)
        }
        announcements.publish(replacement)
        let beforeExit = undo()

        // Model a crash without a withdrawal, and a menu between termination and KVO delivery.
        host.isTerminated = true
        lookupCount("exited host menu and click before lifecycle delivery") {
            check("exit removes Undo", undo() == nil)
            click(beforeExit, expecting: nil)
        }
        Fixture.workspace.runningApplications = [unrelated]
        check("exit stays hidden after lifecycle delivery", undo() == nil)

        // The replacement process is visible before it has published Undo.
        announcements.current.withLock { $0 = nil }
        let relaunched = FixtureApplication()
        Fixture.workspace.runningApplications = [unrelated, relaunched]
        lookupCount("relaunched host before publication") {
            check("relaunch does not resurrect Undo", undo() == nil)
            click(beforeExit, expecting: nil)
        }

        announcements.publish(afterRestart)
        let requestsBeforeUnrelatedLaunch = announcements.requests.withLock { $0 }
        Fixture.workspace.runningApplications = [unrelated, relaunched, FixtureApplication("com.example.another")]
        check("unrelated launch does not request Undo", announcements.requests.withLock { $0 } == requestsBeforeUnrelatedLaunch)
        lookupCount("relaunched host after publication") {
            check("relaunch offers only the new Undo", undo()?.title == afterRestart.title)
            click(beforeExit, expecting: nil)
            click(undo(.contextualMenuForContainer), expecting: undoCommand(afterRestart, kind: .container))
        }

        let beforeReplacement = undo()
        relaunched.isTerminated = true
        announcements.current.withLock { $0 = nil }
        Fixture.workspace.runningApplications = [unrelated, FixtureApplication()]
        lookupCount("host replacement without an observed empty list") {
            check("replacement process does not inherit Undo", undo() == nil)
            click(beforeReplacement, expecting: nil)
        }

        Fixture.workspace.runningApplications = [unrelated]
        announcements.publish(first)
        check("publication alone does not make Undo available while the host is absent", undo() == nil)
        Fixture.workspace.runningApplications = [unrelated, FixtureApplication()]
        click(undo(), expecting: undoCommand(first))

        let total = Fixture.lookups.withLock { $0 }
        print("Total: \(total) host lookups, \(failures) failures")
        exit(failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
