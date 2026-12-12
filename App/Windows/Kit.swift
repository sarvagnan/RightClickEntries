import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

// Small pieces shared by the main window and the command windows.

@MainActor
final class ScrollOffsets {
    enum Location: Hashable {
        case rules, rule(UUID), scripts, templates, guide

        fileprivate var key: String {
            switch self {
            case .rules: "rulesListScrollOffset"
            case .rule: "ruleScrollOffsets"
            case .scripts: "scriptsListScrollOffset"
            case .templates: "templatesScrollOffset"
            case .guide: "guideScrollOffset"
            }
        }
    }

    private let defaults: UserDefaults
    private var listOffsets: [Location: Double] = [:]
    private var ruleOffsets: [String: Double]
    private var dirtyKeys: Set<Location> = []
    private var saveDeadline: ContinuousClock.Instant?
    private var pendingSave: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ruleOffsets = defaults.dictionary(forKey: "ruleScrollOffsets") as? [String: Double] ?? [:]
    }

    func offset(for location: Location) -> Double? {
        if case let .rule(id) = location { return ruleOffsets[id.uuidString] }
        return listOffsets[location] ?? (defaults.object(forKey: location.key) as? Double)
    }

    func record(_ offset: Double, for location: Location) {
        guard offset.isFinite, self.offset(for: location) != offset else { return }
        if case let .rule(id) = location {
            ruleOffsets[id.uuidString] = offset
        } else {
            listOffsets[location] = offset
        }
        dirtyKeys.insert(location)
        saveDeadline = .now + .milliseconds(250)
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            while !Task.isCancelled, let deadline = self?.saveDeadline, deadline > .now {
                do { try await Task.sleep(until: deadline) }
                catch { return }
            }
            if !Task.isCancelled { self?.flush() }
        }
    }

    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        saveDeadline = nil
        var rulesChanged = false
        for location in dirtyKeys {
            if case .rule = location {
                rulesChanged = true
            } else if let offset = listOffsets[location] {
                defaults.set(offset, forKey: location.key)
            }
        }
        if rulesChanged { defaults.set(ruleOffsets, forKey: "ruleScrollOffsets") }
        dirtyKeys.removeAll()
    }
}

/// Scroll restoration waits for the pane's first active layout and an available catalog.
private struct ScrollRestoration: ViewModifier {
    let offsets: ScrollOffsets
    let location: ScrollOffsets.Location
    let ready: Bool
    let reveal: Bool
    let revealSelection: () -> Void
    @Environment(\.isActivePane) private var isActive
    @State private var position = ScrollPosition()
    @State private var restoredLocation: ScrollOffsets.Location?

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, offset in
                if isActive, ready, restoredLocation == location { offsets.record(offset, for: location) }
            }
            .onAppear { restoreIfNeeded() }
            .onChange(of: isActive) { _, active in
                if active { restoreIfNeeded() } else { offsets.flush() }
            }
            .onChange(of: location) {
                offsets.flush()
                restoreIfNeeded()
            }
            .onChange(of: ready) { restoreIfNeeded() }
            .onChange(of: reveal) { restoreIfNeeded() }
            .onDisappear {
                offsets.flush()
                restoredLocation = nil
            }
    }

    private func restoreIfNeeded() {
        guard isActive, ready, restoredLocation != location || reveal else { return }
        restoredLocation = location
        if !reveal, let offset = savedOffset {
            position.scrollTo(y: offset)
        } else {
            revealSelection()
        }
    }

    private var savedOffset: Double? {
        guard let offset = offsets.offset(for: location), offset.isFinite else { return nil }
        if case .rule = location { return offset }
        return offset >= 0 ? offset : nil
    }
}

extension View {
    func restoringScroll(using offsets: ScrollOffsets, for location: ScrollOffsets.Location,
                         ready: Bool = true, reveal: Bool = false, revealSelection: @escaping () -> Void = {}) -> some View {
        modifier(ScrollRestoration(offsets: offsets, location: location, ready: ready,
                                   reveal: reveal, revealSelection: revealSelection))
    }
}

/// A white SF Symbol on a coloured rounded square, like System Settings' sidebar.
struct SymbolTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The round "?" button: opens the Command Guide at `command`.
struct CommandHelpButton: View {
    let command: BuiltIn

    var body: some View {
        HelpLink { AppModel.current?.showGuide(command) }
            .help("How \(command.plainTitle) works")
            .accessibilityLabel("Help for \(command.plainTitle)")
    }
}

/// A toggle drawn as a pill that fills in when on.
/// One of several independent choices: a checkbox, as Mac apps use for multiple selection.
struct Chip: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.checkbox)
    }
}

/// The bar at the bottom of a command window: help on the left, then a note, then buttons.
struct WindowFooter<Note: View, Buttons: View>: View {
    let command: BuiltIn
    @ViewBuilder var note: Note
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                CommandHelpButton(command: command)
                note.font(.callout).foregroundStyle(Color.secondaryText).lineLimit(2)
                Spacer(minLength: 8)
                buttons
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(WindowCommandRegistrar(command: command))
    }
}

/// Records which command the window is for, so Help ▸ <Command> Help can open its page.
private struct WindowCommandRegistrar: NSViewRepresentable {
    let command: BuiltIn

    final class Coordinator {
        var lastWindowID: String?
        var lastCommand: BuiltIn?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        let currentWindowID = view.window?.identifier?.rawValue
        if let currentWindowID, coordinator.lastWindowID == currentWindowID, coordinator.lastCommand == command {
            return
        }
        if let currentWindowID {
            coordinator.lastWindowID = currentWindowID
            coordinator.lastCommand = command
        }
        let command = command
        DispatchQueue.main.async {
            guard let id = view.window?.identifier?.rawValue else { return }
            coordinator.lastWindowID = id
            coordinator.lastCommand = command
            if AppModel.current?.windowCommands[id] != command { AppModel.current?.windowCommands[id] = command }
        }
    }
}

extension View {
    /// Keeps a form at a readable width, centred in a wide window.
    func readableWidth(_ width: CGFloat = 640) -> some View {
        frame(maxWidth: width).frame(maxWidth: .infinity)
    }
}

/// A file’s Finder icon.
struct FileIcon: View {
    let url: URL
    var size: CGFloat = 16
    @State private var loaded: (path: String, image: NSImage)?

    var body: some View {
        let path = url.path(percentEncoded: false)
        let image = (loaded?.path == path ? loaded?.image : nil) ?? FileIconLoader.shared.cachedIcon(forPath: path)

        Group {
            if let image {
                Image(nsImage: image).resizable()
            } else {
                Image(systemName: "doc").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: path) {
            guard loaded?.path != path,
                  let image = await FileIconLoader.shared.icon(forPath: path),
                  !Task.isCancelled else { return }
            loaded = (path, image)
        }
    }
}

@MainActor
final class FileIconLoader {
    static let shared = FileIconLoader()

    private static let maxConcurrency = 4
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 5000
        return cache
    }()
    private let queue = DispatchQueue(label: "FileIconLoader", qos: .userInitiated,
                                      attributes: .concurrent, autoreleaseFrequency: .workItem)
    private var activePaths: Set<String> = []
    private var pendingQueue: [String] = []
    private var pendingHead = 0
    private var pendingSet: Set<String> = []
    private var waitersByPath: [String: [UUID: CheckedContinuation<NSImage?, Never>]] = [:]

    func cachedIcon(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func icon(forPath path: String) async -> NSImage? {
        if let icon = cachedIcon(forPath: path) { return icon }
        if Task.isCancelled { return nil }

        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if let icon = cachedIcon(forPath: path) {
                    continuation.resume(returning: icon)
                    return
                }
                waitersByPath[path, default: [:]][id] = continuation
                enqueueIfNeeded(path)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id, forPath: path)
            }
        }
    }

    private func enqueueIfNeeded(_ path: String) {
        guard !activePaths.contains(path), !pendingSet.contains(path) else { return }
        if activePaths.count < Self.maxConcurrency {
            startLookup(path)
        } else {
            pendingSet.insert(path)
            pendingQueue.append(path)
        }
    }

    private func cancelWaiter(_ id: UUID, forPath path: String) {
        guard var waiters = waitersByPath[path], let continuation = waiters.removeValue(forKey: id) else { return }
        if waiters.isEmpty {
            waitersByPath.removeValue(forKey: path)
            pendingSet.remove(path)
        } else {
            waitersByPath[path] = waiters
        }
        continuation.resume(returning: nil)
    }

    private func startLookup(_ path: String) {
        activePaths.insert(path)
        queue.async {
            // AppKit permits this lookup on any thread. Hand the image off for main-thread drawing.
            let icon = NSWorkspace.shared.icon(forFile: path)
            DispatchQueue.main.async {
                self.completeLookup(path, icon: icon)
            }
        }
    }

    private func completeLookup(_ path: String, icon: NSImage) {
        cache.setObject(icon, forKey: path as NSString)
        activePaths.remove(path)
        if let waiters = waitersByPath.removeValue(forKey: path) {
            for continuation in waiters.values {
                continuation.resume(returning: icon)
            }
        }
        drainQueue()
    }

    private func drainQueue() {
        while activePaths.count < Self.maxConcurrency, pendingHead < pendingQueue.count {
            let next = pendingQueue[pendingHead]
            pendingHead += 1
            if pendingHead > 64, pendingHead * 2 >= pendingQueue.count {
                pendingQueue.removeFirst(pendingHead)
                pendingHead = 0
            }
            guard pendingSet.remove(next) != nil else { continue }
            guard !activePaths.contains(next) else { continue }
            guard let waiters = waitersByPath[next], !waiters.isEmpty else { continue }
            if let cached = cachedIcon(forPath: next) {
                waitersByPath.removeValue(forKey: next)
                for continuation in waiters.values {
                    continuation.resume(returning: cached)
                }
                continue
            }
            startLookup(next)
        }
        if pendingHead >= pendingQueue.count {
            pendingQueue.removeAll(keepingCapacity: true)
            pendingHead = 0
        }
    }
}

extension Script.Kind {
    var title: String {
        switch self {
        case .executable: "Executable"
        case .shell: "Shell script"
        case .python: "Python script"
        case .appleScript: "AppleScript"
        case .javaScript: "JavaScript"
        case .workflow: "Automator workflow"
        }
    }

    var tint: Color {
        switch self {
        case .shell, .executable: .green
        case .python: .blue
        case .appleScript, .javaScript: .indigo
        case .workflow: .orange
        }
    }
}

extension BuiltIn {
    var tint: Color {
        switch group {
        case .files: .blue
        case .change: .orange
        case .inspect: .teal
        case .archives: .brown
        case .scripts: .green
        }
    }
}

// MARK: Problems

/// An error said plainly, with what to do about it. Used where a window can’t show its result.
struct Problem: Equatable {
    enum Recovery: Equatable {
        /// Something transient: trying again may work.
        case retry
        /// macOS kept RightClickEntries out: Full Disk Access fixes it, or in the App Store
        /// edition, whose sandbox ignores that, allowing the folder in Setup.
        case permission
        /// The item isn’t where it was.
        case missing
        /// The person stopped it.
        case stopped
    }

    var message: String
    var recovery: Recovery

    init(_ error: Error) {
        let ns = error as NSError
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
            ?? (ns.domain == NSPOSIXErrorDomain ? ns.code : nil)
        if error is CancellationError {
            recovery = .stopped
        } else if [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code) || [Int(EACCES), Int(EPERM)].contains(posix) {
            recovery = .permission
        } else if [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(ns.code) || posix == Int(ENOENT) {
            recovery = .missing
        } else {
            recovery = .retry
        }
        message = ns.localizedDescription
    }

    /// Whether Full Disk Access is the next step, so worth a button to System Settings.
    var offersPrivacySettings: Bool { recovery == .permission && !Edition.isAppStore }

    /// Full Disk Access in System Settings: the next step for a `.permission` problem (also in
    /// the window's menu).
    @MainActor static func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    /// Open Privacy Settings for a window's menu; nothing in the App Store edition.
    @MainActor static func privacySettingsItems(for problem: Problem?) -> [WindowMenu.Item] {
        guard !Edition.isAppStore else { return [] }
        return [.button("Open Privacy Settings", enabled: problem?.offersPrivacySettings == true) { openPrivacySettings() }]
    }

    /// The next step, in a sentence.
    var advice: String {
        switch recovery {
        case .retry: "Try again. If it keeps happening, check that the disk is still connected."
        case .permission where Edition.isAppStore:
            "In RightClickEntries’ Setup, check that it has access to your files. If it does, check who can open this item in Finder’s Get Info. Then try again."
        case .permission: "macOS didn’t let RightClickEntries read it. Turn on Full Disk Access for RightClickEntries in System Settings ▸ Privacy & Security, then try again."
        case .missing: "It may have been moved, renamed or deleted. Choose it again in Finder."
        case .stopped: "Nothing was changed."
        }
    }
}

/// A problem in place of a window’s result, with buttons for the next step.
struct ProblemView: View {
    let title: String
    let problem: Problem
    let retryTitle: String
    let retry: () -> Void

    var body: some View {
        EmptyState(title, systemImage: problem.recovery == .stopped ? "stop.circle" : "exclamationmark.triangle",
                   description: Text(problem.recovery == .stopped ? problem.advice : "\(problem.message) \(problem.advice)")) {
            HStack {
                if problem.offersPrivacySettings {
                    Button("Open Privacy Settings", action: Problem.openPrivacySettings)
                }
                if problem.recovery != .missing {
                    Button(retryTitle, action: retry)
                }
            }
        }
    }
}

// MARK: Progress

/// Every operation still running, with its progress and a Cancel button. Closes itself when
/// the last one finishes.
struct ProgressWindow: View {
    let jobs: JobCenter
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(jobs.jobs) { job in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.title).lineLimit(1).truncationMode(.middle)
                        if let fraction = job.fraction {
                            ProgressView(value: fraction).accessibilityLabel(job.title)
                            Text("\(Int(fraction * 100))% done").font(.caption).foregroundStyle(Color.secondaryText)
                        } else {
                            ProgressView().progressViewStyle(.linear).accessibilityLabel(job.title)
                        }
                    }
                    Button { job.cancel.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                        .disabled(!job.canStop)
                        .opacity(job.canStop ? 1 : 0)
                        // Out of VoiceOver's way while it isn't shown.
                        .accessibilityHidden(!job.canStop)
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.secondaryText)
                        .help("Stop \(job.title)")
                        .accessibilityLabel("Stop \(job.title)")
                }
            }
        }
        .padding(18)
        .frame(minWidth: 400, alignment: .topLeading)
        .onChange(of: jobs.jobs.isEmpty) { if jobs.jobs.isEmpty { close() } }
    }
}

// MARK: Readable colours and scalable content text

extension Color {
    /// A colour with a variant for each appearance: light, dark, and each with Increase
    /// Contrast on.
    private static func adaptive(light: NSColor, dark: NSColor, lightHigh: NSColor, darkHigh: NSColor) -> Color {
        Color(nsColor: NSColor.adaptive(light: light, dark: dark, lightHigh: lightHigh, darkHigh: darkHigh))
    }

    /// Secondary text that stays at 4.5:1 or better on window, form and list backgrounds in
    /// both appearances (the system’s secondary label is about 4:1 on white), and stronger
    /// still with Increase Contrast.
    static let secondaryText = Color(nsColor: .readableSecondary)

    /// Green for success text, readable on white (the system green is about 2.2:1).
    static let successText = adaptive(light: NSColor(srgbRed: 0.10, green: 0.47, blue: 0.20, alpha: 1),
                                      dark: NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1),
                                      lightHigh: NSColor(srgbRed: 0.04, green: 0.33, blue: 0.12, alpha: 1),
                                      darkHigh: NSColor(srgbRed: 0.45, green: 0.93, blue: 0.55, alpha: 1))
    /// Orange for caution text, readable on white (the system orange is about 2.2:1).
    static let warningText = adaptive(light: NSColor(srgbRed: 0.62, green: 0.33, blue: 0.0, alpha: 1),
                                      dark: NSColor(srgbRed: 1, green: 0.70, blue: 0.25, alpha: 1),
                                      lightHigh: NSColor(srgbRed: 0.45, green: 0.22, blue: 0.0, alpha: 1),
                                      darkHigh: NSColor(srgbRed: 1, green: 0.82, blue: 0.50, alpha: 1))
    /// Orange for warning symbols: 4:1 on white (the system orange is about 2.3:1) but still
    /// orange, where `warningText` would look brown at a symbol's size.
    static let warningSymbol = adaptive(light: NSColor(srgbRed: 0.784, green: 0.392, blue: 0, alpha: 1),
                                        dark: .systemOrange,
                                        lightHigh: NSColor(srgbRed: 0.62, green: 0.33, blue: 0, alpha: 1),
                                        darkHigh: NSColor(srgbRed: 1, green: 0.82, blue: 0.50, alpha: 1))
    /// The edge of a field, tag or drop area the app draws itself, at 3:1 or better (the
    /// system's separator is about 1.3:1).
    static let controlOutline = adaptive(light: NSColor(white: 0, alpha: 0.45), dark: NSColor(white: 1, alpha: 0.38),
                                         lightHigh: NSColor(white: 0, alpha: 0.7), darkHigh: NSColor(white: 1, alpha: 0.7))
    /// Red for problem text, readable on white (the system red is about 3.6:1).
    static let dangerText = adaptive(light: NSColor(srgbRed: 0.75, green: 0.11, blue: 0.11, alpha: 1),
                                     dark: NSColor(srgbRed: 1, green: 0.55, blue: 0.53, alpha: 1),
                                     lightHigh: NSColor(srgbRed: 0.55, green: 0.04, blue: 0.04, alpha: 1),
                                     darkHigh: NSColor(srgbRed: 1, green: 0.72, blue: 0.70, alpha: 1))
}

extension NSColor {
    /// A colour with a variant for each appearance: light, dark, and each with Increase
    /// Contrast on.
    static func adaptive(light: NSColor, dark: NSColor, lightHigh: NSColor, darkHigh: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: lightHigh
            case .accessibilityHighContrastDarkAqua: darkHigh
            default: light
            }
        }
    }

    /// The app's readable secondary text colour (`Color.secondaryText`).
    static let readableSecondary = adaptive(light: NSColor(white: 0, alpha: 0.6), dark: NSColor(white: 1, alpha: 0.66),
                                            lightHigh: NSColor(white: 0, alpha: 0.8), darkHigh: NSColor(white: 1, alpha: 0.85))
}

/// View ▸ Make Text Bigger / Smaller: how much the content text in every window is enlarged.
enum TextScale {
    static let steps: [CGFloat] = [1, 1.15, 1.3, 1.5, 1.75, 2]
    static let key = "textScaleStep"

    @MainActor private static var baseSizes: [NSFont.TextStyle: CGFloat] = [:]

    @MainActor static func basePointSize(for style: NSFont.TextStyle) -> CGFloat {
        if let cached = baseSizes[style] { return cached }
        let size = NSFont.preferredFont(forTextStyle: style).pointSize
        baseSizes[style] = size
        return size
    }

    @MainActor static func pointSize(for style: NSFont.TextStyle = .body, scale: CGFloat? = nil) -> CGFloat {
        basePointSize(for: style) * (scale ?? AppModel.current?.textScale ?? 1)
    }
}

extension NSFont {
    /// Content font matching `Font.content(...)`, for AppKit table and outline views.
    @MainActor static func content(_ style: NSFont.TextStyle = .body, weight: NSFont.Weight = .regular,
                                   monospaced: Bool = false, monospacedDigits: Bool = false,
                                   scale: CGFloat? = nil) -> NSFont {
        let size = TextScale.pointSize(for: style, scale: scale)
        if monospaced { return .monospacedSystemFont(ofSize: size, weight: weight) }
        if monospacedDigits { return .monospacedDigitSystemFont(ofSize: size, weight: weight) }
        return .systemFont(ofSize: size, weight: weight)
    }
}

extension Font {
    /// A text style for content people read (the Guide, previews, tables, output), enlarged by
    /// View ▸ Make Text Bigger. Interface labels keep the system size.
    @MainActor static func content(_ style: NSFont.TextStyle = .body, weight: Font.Weight = .regular,
                                   monospaced: Bool = false) -> Font {
        let size = TextScale.pointSize(for: style)
        return .system(size: size, weight: weight, design: monospaced ? .monospaced : .default)
    }
}

// MARK: Window menus

/// A command window's own menu, shown in the menu bar while that window is frontmost.
struct WindowMenu: Equatable {
    struct Item: Identifiable, Equatable {
        let id: String
        let title: String
        var key: KeyEquivalent?
        var modifiers: EventModifiers = .command
        var enabled = true
        var children: [Item]?
        var deferredChildren: (@MainActor () -> [Item])?
        /// What `deferredChildren` shows (a checkmark, how many items), compared in place of
        /// the closure so the menu bar takes a new one when it changes.
        var deferredState: AnyHashable?
        var isDivider = false
        /// Shown with a checkmark when true; nil for an ordinary command.
        var checked: Bool?
        var action: (@MainActor () -> Void)?

        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.title == b.title && a.enabled == b.enabled && a.children == b.children && a.checked == b.checked
                && (a.deferredChildren == nil) == (b.deferredChildren == nil) && a.deferredState == b.deferredState
        }

        static func toggle(_ title: String, isOn: Bool, enabled: Bool = true, _ action: @escaping @MainActor () -> Void) -> Item {
            Item(id: title, title: title, enabled: enabled, checked: isOn, action: action)
        }

        static func button(_ title: String, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command,
                           enabled: Bool = true, _ action: @escaping @MainActor () -> Void) -> Item {
            Item(id: title, title: title, key: key, modifiers: modifiers, enabled: enabled, action: action)
        }

        static func menu(_ title: String, enabled: Bool = true, _ children: [Item]) -> Item {
            Item(id: title, title: title, enabled: enabled, children: children)
        }

        /// Builds large submenus in the menu's own view. `state` is everything `children`
        /// reads that can change, such as the checked item: the registered menu is replaced
        /// only when it changes.
        static func deferredMenu(_ title: String, enabled: Bool = true, state: AnyHashable,
                                 children: @escaping @MainActor () -> [Item]) -> Item {
            Item(id: title, title: title, enabled: enabled, deferredChildren: children, deferredState: state)
        }

        static func divider(_ id: String) -> Item {
            Item(id: "divider-\(id)", title: "", isDivider: true)
        }
    }

    let title: String
    let items: [Item]

    /// `items` with every command dimmed, for while the window's job runs.
    static func dimmed(_ items: [Item]) -> [Item] {
        items.map { item in
            var item = item
            item.enabled = item.isDivider
            return item
        }
    }
}

/// Registers `menu` for the window this view is in, so the menu bar shows it while that
/// window is key.
private struct WindowMenuRegistrar: NSViewRepresentable {
    let menu: WindowMenu

    final class Coordinator {
        var lastWindowID: String?
        var lastMenu: WindowMenu?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        let currentWindowID = view.window?.identifier?.rawValue
        if let currentWindowID, coordinator.lastWindowID == currentWindowID, coordinator.lastMenu == menu {
            return
        }
        if let currentWindowID {
            coordinator.lastWindowID = currentWindowID
            coordinator.lastMenu = menu
        }
        let menu = menu
        DispatchQueue.main.async {
            guard let id = view.window?.identifier?.rawValue else { return }
            coordinator.lastWindowID = id
            coordinator.lastMenu = menu
            if AppModel.current?.windowMenus[id] != menu { AppModel.current?.windowMenus[id] = menu }
        }
    }
}

extension View {
    /// The window's own menu (see `WindowMenu`).
    func windowMenu(_ title: String, _ items: [WindowMenu.Item]) -> some View {
        background(WindowMenuRegistrar(menu: WindowMenu(title: title, items: items)))
    }

    /// The window's menu, dimmed while `locked` (its job is running), plus any `extra`
    /// commands that apply then (such as Stop).
    func windowMenu(_ title: String, lockedWhile locked: Bool, extra: [WindowMenu.Item] = [], _ items: [WindowMenu.Item]) -> some View {
        windowMenu(title, locked ? WindowMenu.dimmed(items) + extra : items)
    }
}

/// Draws a `WindowMenu`'s items as menu bar commands.
struct WindowMenuItems: View {
    let items: [WindowMenu.Item]

    var body: some View {
        ForEach(items) { item in
            if item.isDivider {
                Divider()
            } else if let children = item.deferredChildren {
                if item.enabled {
                    Menu(item.title) { DeferredWindowMenuItems(children: children) }
                } else {
                    Button(item.title) {}.disabled(true)
                }
            } else if let children = item.children {
                // A dimmed item stands in for a submenu that doesn't apply: `.disabled` on a
                // menu-bar Menu dims its items but leaves the submenu looking available.
                if item.enabled {
                    Menu(item.title) { WindowMenuItems(items: children) }
                } else {
                    Button(item.title) {}.disabled(true)
                }
            } else if let checked = item.checked {
                Toggle(item.title, isOn: Binding(get: { checked }, set: { _ in item.action?() })).disabled(!item.enabled)
            } else if let key = item.key {
                Button(item.title) { item.action?() }
                    .keyboardShortcut(key, modifiers: item.modifiers)
                    .disabled(!item.enabled)
            } else {
                Button(item.title) { item.action?() }.disabled(!item.enabled)
            }
        }
    }
}

private struct DeferredWindowMenuItems: View {
    let children: @MainActor () -> [WindowMenu.Item]

    var body: some View { WindowMenuItems(items: children()) }
}

// MARK: Empty states

/// A view with nothing to show yet: a symbol, a title, what to do, and any buttons. Like
/// ContentUnavailableView, but its description uses the readable secondary colour.
struct EmptyState<Actions: View>: View {
    let title: String
    let systemImage: String
    var description: Text?
    @ViewBuilder var actions: Actions

    init(_ title: String, systemImage: String, description: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Color.secondaryText)
                .accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let description {
                description
                    .foregroundStyle(Color.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            actions.padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: String, systemImage: String, description: Text? = nil) {
        self.init(title, systemImage: systemImage, description: description) { EmptyView() }
    }
}

// MARK: Type to select

/// Typing a name's first letters in a list or grid jumps to it, as in Finder. Letters typed
/// within a second of each other add up to one search.
@MainActor
final class TypeSelect {
    private var typed = ""
    private var last = Date.distantPast

    /// The first of `names` that starts with what's been typed, after adding `characters`.
    func match(_ characters: String, in names: [String]) -> Int? {
        if Date().timeIntervalSince(last) > 1 { typed = "" }
        last = Date()
        typed += characters.lowercased()
        return names.firstIndex { $0.lowercased().hasPrefix(typed) }
    }
}

// MARK: Files changed in a window

/// Orders catalog reads, mutations and their UI updates across the two panes.
@MainActor @Observable
final class PaneFileActions {
    private(set) var changesInProgress = 0
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var queued = 0

    func enqueue(changingFiles: Bool = false, _ action: @escaping @MainActor () async -> Void) {
        let previous = tail
        queued += 1
        if changingFiles { changesInProgress += 1 }
        tail = Task {
            await previous?.value
            await action()
            if changingFiles { changesInProgress -= 1 }
            queued -= 1
            if queued == 0 { tail = nil }
        }
    }

    func finish() async {
        while let tail { await tail.value }
    }
}

/// Edit ▸ Undo and Redo for files a window changes itself (templates, scripts), using the same
/// reversible steps as file operations: undo puts created items in the Trash and brings
/// trashed ones back.
@MainActor
enum FileUndo {
    typealias Reversal = @MainActor (JournalEntry?) async -> JournalEntry?

    @MainActor private final class Target {
        var entry: JournalEntry?
        init(_ entry: JournalEntry? = nil) { self.entry = entry }
    }

    static func register(_ entry: JournalEntry, with undoManager: UndoManager?, on queue: PaneFileActions,
                         prepare: @escaping @MainActor () -> Reversal) {
        guard let undoManager, !entry.steps.isEmpty else { return }
        register(Target(entry), title: entry.title, with: undoManager, on: queue, prepare: prepare)
    }

    private static func register(_ target: Target, title: String, with undoManager: UndoManager, on queue: PaneFileActions,
                                 prepare: @escaping @MainActor () -> Reversal) {
        // Keep the target alive for as long as the undo handler is on a stack.
        undoManager.registerUndo(withTarget: target) { [weak undoManager] _ in
            MainActor.assumeIsolated {
                guard let undoManager else { return }
                // UndoManager assigns the inverse to the right stack only within this callback.
                let inverse = Target()
                register(inverse, title: title, with: undoManager, on: queue, prepare: prepare)
                let reverse = prepare()
                queue.enqueue(changingFiles: true) {
                    inverse.entry = await reverse(target.entry)
                    if inverse.entry == nil { undoManager.removeAllActions(withTarget: inverse) }
                }
            }
        }
        undoManager.setActionName(title)
    }
}

// MARK: Selection highlight

/// The highlight for a selected item in a custom list or grid: the accent colour while the
/// window is key and the list has keyboard focus, the system's gray otherwise, like a
/// native list.
private struct SelectionBackground: ViewModifier {
    let isSelected: Bool
    var cornerRadius: CGFloat = 6
    var emphasized = true
    @Environment(\.controlActiveState) private var activeState

    func body(content: Content) -> some View {
        content.background(fill, in: RoundedRectangle(cornerRadius: cornerRadius))
    }

    private var fill: Color {
        guard isSelected else { return .clear }
        return emphasized && (activeState == .key || activeState == .active)
            ? Color.accentColor.opacity(0.18)
            : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    }
}

extension View {
    /// `emphasized` is whether the list or grid has keyboard focus.
    func selectionBackground(_ isSelected: Bool, cornerRadius: CGFloat = 6, emphasized: Bool = true) -> some View {
        modifier(SelectionBackground(isSelected: isSelected, cornerRadius: cornerRadius, emphasized: emphasized))
    }
}

// MARK: Reordering

extension ReorderDifference.Destination {
    /// The item a dragged one lands in front of; nil for the end of the list.
    var target: ItemID? {
        if case let .before(id) = position { id } else { nil }
    }
}

// MARK: Secondary text in list rows

/// Secondary text in a list row: the readable secondary colour normally, and the system's
/// own on a selected (accent) row, where a fixed gray would lose contrast.
private struct RowSecondaryText: ViewModifier {
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        if prominence == .increased {
            // On an accent-filled selection the system's secondary tint is about 3.4:1;
            // near-white keeps it secondary and above 4.5:1 on both appearances' accents.
            content.foregroundStyle(Color.white.opacity(0.92))
        } else {
            content.foregroundStyle(Color.secondaryText)
        }
    }
}

extension View {
    func rowSecondaryText() -> some View { modifier(RowSecondaryText()) }
}

/// A status colour on a list row's symbol: the colour normally, and white on a selected (accent)
/// row, where green or red on blue falls to about 1.3:1.
private struct RowStatusColor: ViewModifier {
    let color: Color
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        content.foregroundStyle(prominence == .increased ? Color.white : color)
    }
}

extension View {
    func rowStatusColor(_ color: Color) -> some View { modifier(RowStatusColor(color: color)) }
}

extension NSItemProvider {
    /// What Copy puts on the pasteboard for a file, as Finder does: the file itself, so it
    /// can be pasted into a Finder window, plus its path as text for Terminal and editors.
    static func file(_ url: URL) -> NSItemProvider {
        let provider = NSItemProvider(object: url as NSURL)
        provider.registerObject(url.path(percentEncoded: false) as NSString, visibility: .all)
        return provider
    }
}

extension Color {
    /// The accent as a fill under white text (default buttons, prominent buttons, selected
    /// segments). In Dark, with the system accent left at Multicolor, it's a deeper blue
    /// than the app's accent, so white labels reach 4.5:1; the accent itself stays the
    /// system blue, because macOS also draws text in it (the Settings pane label) that a
    /// deeper blue would make too faint. A person's own accent choice is always kept.
    static let accentFill = Color(nsColor: NSColor(name: "accentFill") { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard dark, UserDefaults.standard.object(forKey: "AppleAccentColor") == nil else { return .controlAccentColor }
        let high = appearance.bestMatch(from: [.darkAqua, .accessibilityHighContrastDarkAqua]) == .accessibilityHighContrastDarkAqua
        return high ? NSColor(srgbRed: 0, green: 0x52 / 255, blue: 0xA8 / 255, alpha: 1)
                    : NSColor(srgbRed: 0, green: 0x62 / 255, blue: 0xC4 / 255, alpha: 1)
    })

    /// The accent as text on a window or card. In Dark, with the system accent left at
    /// Multicolor, it's a lighter blue than the app's accent, which is about 4:1 there. A
    /// person's own accent choice is always kept.
    static let accentText = Color(nsColor: NSColor(name: "accentText") { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard dark, UserDefaults.standard.object(forKey: "AppleAccentColor") == nil else { return .controlAccentColor }
        let high = appearance.bestMatch(from: [.darkAqua, .accessibilityHighContrastDarkAqua]) == .accessibilityHighContrastDarkAqua
        return high ? NSColor(srgbRed: 0x7A / 255, green: 0xBB / 255, blue: 1, alpha: 1)
                    : NSColor(srgbRed: 0x3D / 255, green: 0x9B / 255, blue: 1, alpha: 1)
    })
}

/// Whether a command window holds edits that haven't been applied, as the question to ask
/// before closing it (nil when there's nothing to lose). The window's view keeps it current;
/// the window manager asks it on Close and Quit.
@MainActor @Observable
final class DraftState {
    var question: String?
    /// The window's change is being applied: it can't be closed or cancelled until it ends.
    var busy = false
}

/// A light gray card; with Increase Contrast it also gets an edge, as the system's own
/// grouped boxes do.
private struct CardBackground: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor))
                }
            }
    }
}

extension View {
    func cardBackground() -> some View { modifier(CardBackground()) }
}

/// Why a command failed, in the window that stays open for another try (the same message
/// as the failure notification).
struct FailureNote: View {
    let message: String
    init(_ message: String) { self.message = message }

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.dangerText)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("failure-note")
    }
}

extension Text {
    /// A text field's placeholder in the secondary text colour. The system placeholder
    /// colour is about 3.9:1 on a light window, too faint for prompts that carry meaning.
    static func hint(_ string: String) -> Text {
        Text(string).foregroundStyle(Color.secondaryText)
    }

    /// Short facts on one line, separated by " · " on screen and by pauses in VoiceOver.
    static func facts(_ string: String) -> Text {
        Text(string).accessibilityLabel(string.replacingOccurrences(of: " · ", with: ", "))
    }
}

/// Asks for a name in a popover: a labelled field, a line on what happens, and a warning when
/// the name is already taken. Return saves a new name; a taken name is replaced only by
/// clicking Replace, never by Return. Escape cancels. A name typed and then left (the popover
/// closes when you click elsewhere) comes back the next time the popover opens.
struct NamePopover: View {
    let title: String
    let label: String
    let example: String
    let note: String
    var existing: [String] = []
    var existingNote: (String) -> String = { "Replaces “\($0)”." }
    var actionTitle = "Save"
    /// Keeps this popover's unfinished name apart from the same popover in other windows.
    var draftKey: String?
    let save: (String) -> Void
    let cancel: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool
    /// Unfinished names, by draft key (the popover's title unless it gives one), until saved or cancelled.
    @MainActor private static var drafts: [String: (title: String, name: String)] = [:]
    private var key: String { draftKey ?? title }

    /// Whether the popover with `key` holds a typed name that wasn't saved or cancelled.
    @MainActor static func hasDraft(_ key: String) -> Bool {
        !(drafts[key]?.name.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }

    /// Forgets the draft with `key` (its window closed after asking).
    @MainActor static func clearDraft(_ key: String) { drafts[key] = nil }

    /// The popovers (by title) holding a typed name that wasn't saved or cancelled; Quit asks about them.
    @MainActor static var unfinished: [String] {
        drafts.values.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }.map(\.title).sorted()
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var taken: Bool { existing.contains(trimmed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            LabeledContent(label) {
                TextField(label, text: $name, prompt: .hint(example))
                    .labelsHidden()
                    .frame(width: 200)
                    .focused($focused)
                    .onSubmit { if !trimmed.isEmpty, !taken { finish(save, trimmed) } }
                    .onChange(of: name) { Self.drafts[key] = (title, name) }
            }
            Text(taken ? existingNote(trimmed) : note)
                .font(.callout)
                .foregroundStyle(taken ? Color.warningText : Color.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { Self.drafts[key] = nil; cancel() }.keyboardShortcut(.cancelAction)
                if taken {
                    // Not the default button: replacing takes a deliberate click.
                    Button("Replace") { finish(save, trimmed) }
                } else {
                    Button(actionTitle) { finish(save, trimmed) }
                        .keyboardShortcut(.defaultAction).tint(.accentFill)
                        .disabled(trimmed.isEmpty)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            name = Self.drafts[key]?.name ?? ""
            focused = true
        }
    }

    private func finish(_ save: (String) -> Void, _ name: String) {
        Self.drafts[key] = nil
        save(name)
    }
}

// MARK: Search field with a readable prompt

/// A search field for the top of a list. Its prompt is drawn in the readable secondary
/// colour; the system's placeholder (and a toolbar `.searchable` prompt, which ignores
/// styling) is about 3.9:1.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    /// The field's accessibility name, matching its visible label.
    var label: String? = nil
    /// Set to true to put the insertion point in the field; it's set back to false.
    @Binding var focusRequest: Bool

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [
            .foregroundColor: NSColor.readableSecondary,
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ])
        field.setAccessibilityLabel(label ?? prompt)
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if focusRequest {
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
                focusRequest = false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchField
        init(parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func searchFieldDidEndSearching(_ sender: NSSearchField) { parent.text = "" }
    }
}

// MARK: Highlight first

/// A list click that hasn't reached the real selection yet. See `Binding.highlightingFirst`.
struct PendingSelection<Value> {
    var value: Value
}

extension Binding where Value: Equatable {
    /// For a list whose detail is slow to build: a click moves the list's highlight at once,
    /// and the real selection (so the detail) follows once that frame is on screen. Without
    /// this the highlight waits for the detail. A later click wins.
    /// `pending` is the view's own state; the list shows `pending ?? selection`.
    @MainActor func highlightingFirst(_ pending: Binding<PendingSelection<Value>?>) -> Binding<Value> {
        Binding(get: { pending.wrappedValue?.value ?? wrappedValue }, set: { selection in
            guard selection != (pending.wrappedValue?.value ?? wrappedValue) else { return }
            pending.wrappedValue = PendingSelection(value: selection)
            AppModel.afterFrameCommits {
                guard let latest = pending.wrappedValue, latest.value == selection else { return }
                wrappedValue = selection
                pending.wrappedValue = nil
            }
        })
    }
}

extension View {
    /// For a field that saves as you type: Return finishes editing and takes the cursor out,
    /// as clicking elsewhere would, instead of leaving it in the field.
    /// Not for a field that already has a `.focused` binding: set that to false in `onSubmit`.
    func returnFinishesEditing() -> some View { modifier(ReturnFinishesEditing()) }
}

/// SwiftUI's own focus, rather than resigning `NSApp.keyWindow`: that's nil whenever the app
/// isn't frontmost, and then the cursor stayed in the field.
private struct ReturnFinishesEditing: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused).onSubmit { focused = false }
    }
}
