import CoreGraphics
import Foundation
import os

enum Inventory: String, Sendable {
    case initial, updated, newest

    var choices: [String] {
        switch self {
        case .initial: ["Terminal", "TextEdit", "Code", "fileMerge", "-"]
        case .updated: ["Terminal", "iTerm", "TextEdit", "Zed", "bbedit", "/fixture/7zz"]
        case .newest: ["Terminal", "TextEdit", "Nova", "vscode", "-"]
        }
    }
}

final class Discovery: Sendable {
    static let shared = Discovery()

    struct Scan: Sendable {
        let inventory: Inventory
        let gate: Gate
    }

    final class Gate: Sendable {
        private let release = DispatchSemaphore(value: 0)

        func hold() {
            precondition(release.wait(timeout: .now() + 3) == .success, "Discovery was not released")
        }

        func open() { release.signal() }
    }

    private struct State {
        var pending: [Scan] = []
        var calls = 0
        var callsOnMain = 0
        var waiting = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func prepare(_ inventory: Inventory) -> Gate {
        let gate = Gate()
        state.withLock { $0.pending.append(Scan(inventory: inventory, gate: gate)) }
        return gate
    }

    var counts: (calls: Int, onMain: Int, waiting: Int) {
        state.withLock { ($0.calls, $0.callsOnMain, $0.waiting) }
    }

    func recordCall() {
        state.withLock {
            $0.calls += 1
            if Thread.isMainThread { $0.callsOnMain += 1 }
        }
    }

    func begin() {
        let scan = state.withLock { state in
            precondition(!state.pending.isEmpty, "Unexpected discovery")
            return state.pending.removeFirst()
        }
        // All four synchronous discovery groups run on the same detached worker.
        Thread.current.threadDictionary["SettingsDiscovery.scan"] = scan
    }

    var current: Scan {
        Thread.current.threadDictionary["SettingsDiscovery.scan"] as! Scan
    }

    func finish() -> String? {
        let scan = current
        state.withLock { $0.waiting += 1 }
        scan.gate.hold()
        state.withLock { $0.waiting -= 1 }
        Thread.current.threadDictionary.removeObject(forKey: "SettingsDiscovery.scan")
        return scan.inventory == .updated ? "/fixture/7zz" : nil
    }
}

struct AppRef: Equatable, Sendable {
    let name: String
    let path: String
    static let terminal = AppRef(name: "Terminal", path: "/System/Applications/Utilities/Terminal.app")
}

struct NSWorkspace: Sendable {
    static let shared = Self()

    func urlForApplication(withBundleIdentifier id: String) -> URL? {
        let discovery = Discovery.shared
        if id == "com.apple.Terminal" { discovery.begin() }
        discovery.recordCall()
        let name: String? = switch (id, discovery.current.inventory) {
        case ("com.apple.Terminal", _): "Terminal"
        case ("com.apple.TextEdit", _): "TextEdit"
        case ("com.googlecode.iterm2", .updated): "iTerm"
        case ("com.microsoft.VSCode", .initial): "Code"
        case ("dev.zed.Zed", .updated): "Zed"
        case ("com.panic.Nova", .newest): "Nova"
        default: nil
        }
        return name.map { URL(fileURLWithPath: "/fixture/\($0).app") }
    }
}

struct FileManager: Sendable {
    static let `default` = Self()
    func displayName(atPath path: String) -> String { (path as NSString).lastPathComponent }
}

enum CompareTool: String, Sendable {
    case fileMerge, bbedit, vscode
    static var installed: [Self] {
        let discovery = Discovery.shared
        discovery.recordCall()
        return switch discovery.current.inventory {
        case .initial: [.fileMerge]
        case .updated: [.bbedit]
        case .newest: [.vscode]
        }
    }
}

enum Archiver {
    static func sevenZipPath() -> String? {
        Discovery.shared.recordCall()
        return Discovery.shared.finish()
    }
}

enum MainSection { case general, shortcuts, other }
enum Editing { static let editorKey = "editor" }
enum SMAppService { static let mainApp = MainApp() }
struct MainApp { var status: Status { .disabled } }
enum Status { case enabled, disabled }

@MainActor @propertyWrapper struct State<Value> { var wrappedValue: Value }

@MainActor @propertyWrapper struct AppStorage<Value> {
    let key: String
    let fallback: Value
    init(wrappedValue: Value, _ key: String) { self.key = key; fallback = wrappedValue }
    var wrappedValue: Value {
        get { SettingsDiscovery.saved[key] as? Value ?? fallback }
        nonmutating set { SettingsDiscovery.saved[key] = newValue }
    }
}

@MainActor struct UserDefaults {
    static let standard = Self()
    func integer(forKey key: String) -> Int { SettingsDiscovery.saved[key] as? Int ?? 0 }
}

@MainActor protocol HostedTab: AnyObject {
    func mount()
    func unmount()
}

extension HostedTab {
    func frame(width: Double, height: Double) -> Self { self }
}

@MainActor final class ShortcutsPane: HostedTab {
    init(app: AppModel) {}
    func mount() {}
    func unmount() {}
}

@MainActor final class TabLifecycle {
    private var activation: (@MainActor () -> Void)?
    private var observer: NSObjectProtocol?
    private var revision: Int?
    private(set) var requests: [Task<Void, Never>] = []

    func mount(render: @escaping @MainActor () -> Void) {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.activation?()
                render()
            }
        }
        render()
    }

    func unmount() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        activation = nil
        revision = nil
        requests.last?.cancel()
    }

    func receive(_ action: @escaping @MainActor () -> Void) { activation = action }

    func run(id: Int, action: @escaping @MainActor () async -> Void) {
        guard id != revision else { return }
        revision = id
        requests.last?.cancel()
        requests.append(Task { await action() })
    }
}

extension GeneralSettings {
    func onAppear(_ action: () -> Void) -> Self { action(); return self }

    func onReceive(_ name: Notification.Name, _ action: @escaping @MainActor (Notification.Name) -> Void) -> Self {
        precondition(name == NSApplication.didBecomeActiveNotification)
        hosting.receive { action(name) }
        return self
    }

    func task(id: Int, _ action: @escaping @MainActor () async -> Void) {
        hosting.run(id: id, action: action)
    }
}

extension NotificationCenter {
    func publisher(for name: Notification.Name) -> Notification.Name { name }
}

@MainActor struct AnyView {
    let view: any HostedTab
    init(_ view: any HostedTab) { self.view = view }
}

enum NSApplication { static let didBecomeActiveNotification = Notification.Name("HeadlessDidBecomeActive") }
@MainActor final class ApplicationDouble {
    var isActive = true
    func activate() {
        guard !isActive else { return }
        isActive = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }
}
// swift-format-ignore: AlwaysUseLowerCamelCase
// Stands in for AppKit's NSApp, so it keeps that name.
@MainActor let NSApp = ApplicationDouble()

@MainActor final class NSHostingController {
    let rootView: AnyView
    var title = ""
    var sceneBridgingOptions: [Int] = []
    var preferredContentSize = CGSize.zero
    init(rootView: AnyView) { self.rootView = rootView }
}

@MainActor final class NSTabViewItem {
    let viewController: NSHostingController
    var label = ""
    var image: NSImage?
    init(viewController: NSHostingController) { self.viewController = viewController }
}

struct NSImage { init(systemSymbolName: String, accessibilityDescription: String) {} }

@MainActor final class NSTabViewController {
    enum Style { case toolbar }
    var tabStyle = Style.toolbar
    var items: [NSTabViewItem] = []
    private(set) var selections = 0
    var selectedTabViewItemIndex = 0 { didSet { selections += 1 } }
    func addTabViewItem(_ item: NSTabViewItem) { items.append(item) }
}

struct NSUserInterfaceItemIdentifier { init(_ id: String) {} }

@MainActor final class NSWindow {
    enum Style { case titled, closable }
    let contentViewController: Any?
    var styleMask: [Style] = []
    var identifier: NSUserInterfaceItemIdentifier?
    var isReleasedWhenClosed = false
    weak var delegate: WindowManager?
    var mounted: Int?
    var focusCount = 0

    init(contentViewController: NSTabViewController) { self.contentViewController = contentViewController }
    func center() {}
    func orderFrontRegardless() {}

    func makeKeyAndOrderFront(_ sender: Any?) {
        focusCount += 1
        let tabs = contentViewController as! NSTabViewController
        let index = tabs.selectedTabViewItemIndex
        guard mounted != index else { return }
        if let mounted { tabs.items[mounted].viewController.rootView.view.unmount() }
        mounted = index
        tabs.items[index].viewController.rootView.view.mount()
    }
}

@main @MainActor struct SettingsDiscovery {
    static var saved: [String: Any] = [:]
    static var generalConstructions = 0
    private static let discovery = Discovery.shared
    private static let callsPerScan = 16

    static func main() async {
        saved = [
            "terminalAppPath": "/fixture/Terminal.app", "compareTool": "fileMerge",
            "editor": "/fixture/Code.app",
        ]
        let preferences = saved as NSDictionary
        let app = AppModel()
        let initial = discovery.prepare(.initial)
        await queuedInput("initial Settings open") { app.showSettings() }
        let window = app.windows.windows["settings"]!
        let tabs = window.contentViewController as! NSTabViewController
        let general = tabs.items[0].viewController.rootView.view as! GeneralSettings
        await waitForScans(1)
        precondition(general.choices == nil)
        precondition(discovery.counts.calls == callsPerScan)
        initial.open()
        await general.hosting.requests.last?.value
        precondition(general.choices == Inventory.initial.choices)

        await queuedInput("10 repeated focus requests") {
            for _ in 0..<5 {
                app.showSettings()
                app.showSettings(.general)
            }
        }
        precondition(app.windows.windows["settings"] === window && window.focusCount == 11)
        precondition(tabs.selections == 1 && generalConstructions == 1)
        precondition(discovery.counts.calls == callsPerScan && general.hosting.requests.count == 1)

        let updated = discovery.prepare(.updated)
        NSApp.isActive = false
        await queuedInput("activation with changed inventory") { app.showSettings() }
        await waitForScans(1)
        precondition(discovery.counts.calls == callsPerScan * 2)
        precondition(general.choices == Inventory.initial.choices, "Pending refresh should keep current choices")
        updated.open()
        await general.hosting.requests.last?.value
        precondition(general.choices == Inventory.updated.choices)
        precondition(saved as NSDictionary == preferences)

        let older = discovery.prepare(.initial)
        NSApp.isActive = false
        NSApp.activate()
        await waitForScans(1)
        let olderRequest = general.hosting.requests.last!
        let newer = discovery.prepare(.newest)
        NSApp.isActive = false
        NSApp.activate()
        await waitForScans(2)
        precondition(discovery.counts.calls == callsPerScan * 4)
        newer.open()
        await general.hosting.requests.last?.value
        precondition(general.choices == Inventory.newest.choices)
        older.open()
        await olderRequest.value
        precondition(general.choices == Inventory.newest.choices, "Older discovery replaced new choices")
        precondition(saved as NSDictionary == preferences)
        print("overlapping activations: newer choices survived older completion")

        general.unmount()
        saved = ["settingsTab": 1]
        let firstRun = AppModel()
        await queuedInput("open on saved Shortcuts tab") { firstRun.showSettings() }
        let firstWindow = firstRun.windows.windows["settings"]!
        let firstTabs = firstWindow.contentViewController as! NSTabViewController
        precondition(firstTabs.selectedTabViewItemIndex == 1 && discovery.counts.calls == callsPerScan * 4)
        let defaults = discovery.prepare(.updated)
        await queuedInput("open General with unset choices") { firstRun.showSettings(.general) }
        await waitForScans(1)
        precondition(firstRun.windows.windows["settings"] === firstWindow)
        precondition(discovery.counts.calls == callsPerScan * 5)
        let firstGeneral = firstTabs.items[0].viewController.rootView.view as! GeneralSettings
        defaults.open()
        await firstGeneral.hosting.requests.last?.value
        precondition(firstGeneral.choices == Inventory.updated.choices)
        precondition(saved["terminalAppPath"] as? String == "/fixture/Terminal.app")
        precondition(saved["compareTool"] as? String == "bbedit")
        precondition(discovery.counts.onMain == 0)
        print("lookup calls: open 16, 10 refocuses 0, activation 16, Shortcuts 0, unset General 16 (all off-main)")
    }

    private static func waitForScans(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while discovery.counts.waiting != count {
            precondition(.now < deadline, "Timed out waiting for discovery")
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func queuedInput(_ label: String, perform: () -> Void) async {
        let start = ContinuousClock.now
        let delay = await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume(returning: start.duration(to: .now)) }
            perform()
        }
        print("\(label): queued input serviced after \(delay)")
    }
}
