import AppKit
import Carbon.HIToolbox
import Observation
import RightClickEntriesCore
import SwiftUI

/// A key plus modifiers, stored in Carbon’s terms because that’s what RegisterEventHotKey takes.
struct KeyCombo: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32
    /// What to show, e.g. "⌃⌥C".
    var display: String

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // A global shortcut needs Command, Control or Option, or it would swallow plain typing.
        guard !flags.intersection([.command, .control, .option]).isEmpty else { return nil }
        var carbon: UInt32 = 0
        var symbols = ""
        if flags.contains(.control) { carbon |= UInt32(controlKey); symbols += "⌃" }
        if flags.contains(.option) { carbon |= UInt32(optionKey); symbols += "⌥" }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey); symbols += "⇧" }
        if flags.contains(.command) { carbon |= UInt32(cmdKey); symbols += "⌘" }
        keyCode = UInt32(event.keyCode)
        modifiers = carbon
        display = symbols + Self.keyName(event)
    }

    private static func keyName(_ event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Return: "↩"
        case kVK_Space: "Space"
        case kVK_Tab: "⇥"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        default:
            // F-key codes aren't in order (F1 is 0x7A, F12 is 0x6F), so look them up.
            if let number = Self.functionKeys[Int(event.keyCode)] { "F\(number)" }
            else { (event.charactersIgnoringModifiers ?? "?").uppercased() }
        }
    }

    /// The same keys as a menu item's shortcut, so a menu can show it.
    var keyboardShortcut: KeyboardShortcut? {
        var flags: SwiftUI.EventModifiers = []
        if has(UInt32(controlKey)) { flags.insert(.control) }
        if has(UInt32(optionKey)) { flags.insert(.option) }
        if has(UInt32(shiftKey)) { flags.insert(.shift) }
        if has(UInt32(cmdKey)) { flags.insert(.command) }
        let key: KeyEquivalent
        switch Int(keyCode) {
        case kVK_Return: key = .return
        case kVK_Space: key = .space
        case kVK_Tab: key = .tab
        case kVK_LeftArrow: key = .leftArrow
        case kVK_RightArrow: key = .rightArrow
        case kVK_UpArrow: key = .upArrow
        case kVK_DownArrow: key = .downArrow
        default:
            if let number = Self.functionKeys[Int(keyCode)], let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
                key = KeyEquivalent(Character(scalar))
            } else {
                let symbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
                guard let last = display.filter({ !symbols.contains($0) }).lowercased().first else { return nil }
                key = KeyEquivalent(last)
            }
        }
        return KeyboardShortcut(key, modifiers: flags)
    }

    /// The same keys in AppKit's form, for native `NSMenuItem` shortcuts.
    var appKitKeyEquivalent: (key: String, modifiers: NSEvent.ModifierFlags)? {
        var flags: NSEvent.ModifierFlags = []
        if has(UInt32(controlKey)) { flags.insert(.control) }
        if has(UInt32(optionKey)) { flags.insert(.option) }
        if has(UInt32(shiftKey)) { flags.insert(.shift) }
        if has(UInt32(cmdKey)) { flags.insert(.command) }
        let key: String
        switch Int(keyCode) {
        case kVK_Return: key = "\r"
        case kVK_Space: key = " "
        case kVK_Tab: key = "\t"
        case kVK_LeftArrow: key = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case kVK_RightArrow: key = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case kVK_UpArrow: key = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case kVK_DownArrow: key = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        default:
            if let number = Self.functionKeys[Int(keyCode)], let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
                key = String(scalar)
            } else {
                let symbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
                guard let last = display.filter({ !symbols.contains($0) }).lowercased().first else { return nil }
                key = String(last)
            }
        }
        return (key, flags)
    }

    private func has(_ flag: UInt32) -> Bool { modifiers & flag != 0 }

    private static let functionKeys: [Int: Int] = [
        kVK_F1: 1, kVK_F2: 2, kVK_F3: 3, kVK_F4: 4, kVK_F5: 5, kVK_F6: 6,
        kVK_F7: 7, kVK_F8: 8, kVK_F9: 9, kVK_F10: 10, kVK_F11: 11, kVK_F12: 12,
    ]
}

/// Commands that can have a global keyboard shortcut. All but Open RightClickEntries act on
/// Finder’s selection.
enum HotKeyCommand: String, CaseIterable, Codable, Sendable {
    case copyPath, batchRename, checksums, showSizes, compressZIP, openInTerminal, openWindow

    var title: String {
        switch self {
        case .copyPath: "Copy POSIX Path"
        case .batchRename: "Batch Rename…"
        case .checksums: "Checksums…"
        case .showSizes: "Show Sizes…"
        case .compressZIP: "Compress to ZIP"
        case .openInTerminal: "Open in Terminal"
        case .openWindow: "Open RightClickEntries"
        }
    }

    var id: UInt32 { UInt32(Self.allCases.firstIndex(of: self)! + 1) }

    /// The App Store edition can't ask Finder what's selected (that takes Apple Events, which
    /// its sandbox allows only with an exception), so only Open RightClickEntries is offered.
    static var available: [HotKeyCommand] { Edition.isAppStore ? [.openWindow] : allCases }

    /// What it does to Finder’s selection; nil for Open RightClickEntries.
    func action(terminal: @autoclosure () -> AppRef) -> MenuAction? {
        switch self {
        case .openWindow: nil
        case .copyPath: .copyPath(.posix)
        case .batchRename: .rename
        case .checksums: .checksums
        case .showSizes: .showSizes
        case .compressZIP: .compress(.zip, withPassword: false)
        case .openInTerminal: .openInTerminal(appPath: terminal().path)
        }
    }
}

/// Registers the shortcuts with Carbon and runs commands on Finder’s selection.
@MainActor @Observable
final class HotKeyCenter {
    static let defaultsKey = "hotKeys"

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var registered: [HotKeyCommand: EventHotKeyRef] = [:]
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var loadedCombos: [HotKeyCommand: KeyCombo]?
    @ObservationIgnored private var cachedShortcuts: (revision: Int, terminalPath: String, map: [MenuAction: KeyboardShortcut])?
    @ObservationIgnored private var cachedAppKitShortcuts: (revision: Int, terminalPath: String, map: [MenuAction: (key: String, modifiers: NSEvent.ModifierFlags)])?
    /// Shortcuts macOS refused, usually because another app already uses them.
    private(set) var unavailable: Set<HotKeyCommand> = []
    /// Bumped when the shortcuts change, so views and menus showing `combos` refresh.
    private(set) var revision = 0

    init(app: AppModel) {
        self.app = app
    }

    var combos: [HotKeyCommand: KeyCombo] {
        get {
            _ = revision
            if let loadedCombos { return loadedCombos }
            let combos: [HotKeyCommand: KeyCombo]
            if let data = UserDefaults.standard.data(forKey: Self.defaultsKey) {
                let stored = (try? JSONDecoder().decode([String: KeyCombo].self, from: data)) ?? [:]
                combos = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in HotKeyCommand(rawValue: key).map { ($0, value) } })
            } else {
                combos = [:]
            }
            loadedCombos = combos
            return combos
        }
        set {
            guard newValue != loadedCombos else { return }
            loadedCombos = newValue
            cachedShortcuts = nil
            cachedAppKitShortcuts = nil
            let stored = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })
            let data = try? JSONEncoder().encode(stored)
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
            revision += 1
            registerAll()
        }
    }

    /// Cached SwiftUI shortcuts keyed by action for Finder Selection menus.
    func keyboardShortcuts(terminal: AppRef) -> [MenuAction: KeyboardShortcut] {
        let currentRevision = revision
        if let cachedShortcuts, cachedShortcuts.revision == currentRevision, cachedShortcuts.terminalPath == terminal.path {
            return cachedShortcuts.map
        }
        let map: [MenuAction: KeyboardShortcut] = Dictionary(uniqueKeysWithValues: combos.compactMap { command, combo in
            guard let action = command.action(terminal: terminal), let shortcut = combo.keyboardShortcut else { return nil }
            return (action, shortcut)
        })
        cachedShortcuts = (currentRevision, terminal.path, map)
        return map
    }

    /// Cached AppKit shortcuts keyed by action for the native status bar submenu.
    func appKitShortcuts(terminal: AppRef) -> [MenuAction: (key: String, modifiers: NSEvent.ModifierFlags)] {
        let currentRevision = revision
        if let cachedAppKitShortcuts, cachedAppKitShortcuts.revision == currentRevision, cachedAppKitShortcuts.terminalPath == terminal.path {
            return cachedAppKitShortcuts.map
        }
        let map: [MenuAction: (key: String, modifiers: NSEvent.ModifierFlags)] = Dictionary(uniqueKeysWithValues: combos.compactMap { command, combo in
            guard let action = command.action(terminal: terminal), let shortcut = combo.appKitKeyEquivalent else { return nil }
            return (action, shortcut)
        })
        cachedAppKitShortcuts = (currentRevision, terminal.path, map)
        return map
    }

    func registerAll() {
        installHandler()
        for ref in registered.values { UnregisterEventHotKey(ref) }
        registered = [:]
        unavailable = []
        for (command, combo) in combos where HotKeyCommand.available.contains(command) {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4654_6C6B), id: command.id)  // "FTlk"
            if RegisterEventHotKey(combo.keyCode, combo.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                registered[command] = ref
            } else {
                unavailable.insert(command)
            }
        }
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard let context else { return noErr }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if let command = HotKeyCommand.allCases.first(where: { $0.id == id.id }) { center.trigger(command) }
            }
            return noErr
        }, 1, &spec, context, &handler)
    }

    private func trigger(_ command: HotKeyCommand) {
        if command == .openWindow {
            app.showMain()
            return
        }
        let terminal = app.publisher.currentContext().terminal
        app.runOnFinderSelection(command.action(terminal: terminal), title: command.title)
    }
}

// MARK: Recorder

/// Click, then press the shortcut. Escape cancels; Delete clears.
struct ShortcutRecorder: NSViewRepresentable {
    @Binding var combo: KeyCombo?
    /// What the shortcut does, for VoiceOver ("Shortcut for Copy Path").
    var name = "Shortcut"

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.setAccessibilityLabel(name)
        view.onChange = { combo = $0 }
        view.combo = combo
        return view
    }

    func updateNSView(_ view: RecorderView, context: Context) {
        view.setAccessibilityLabel(name)
        view.combo = combo
        view.onChange = { combo = $0 }
    }

    final class RecorderView: NSButton {
        var combo: KeyCombo? { didSet { updateTitle() } }
        var onChange: (KeyCombo?) -> Void = { _ in }
        private var recording = false { didSet { updateTitle() } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            bezelStyle = .push
            target = self
            action = #selector(startRecording)
            updateTitle()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var intrinsicContentSize: NSSize { NSSize(width: 150, height: super.intrinsicContentSize.height) }
        override var acceptsFirstResponder: Bool { true }

        @objc func startRecording() {
            recording = true
            window?.makeFirstResponder(self)
        }

        override func resignFirstResponder() -> Bool {
            recording = false
            return super.resignFirstResponder()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            guard recording else { return super.keyDown(with: event) }
            switch Int(event.keyCode) {
            case kVK_Escape:
                recording = false
            case kVK_Delete, kVK_ForwardDelete:
                recording = false
                onChange(nil)
            default:
                guard let combo = KeyCombo(event: event) else { NSSound.beep(); return }
                recording = false
                onChange(combo)
            }
        }

        private func updateTitle() {
            title = recording ? "Type shortcut…" : (combo?.display ?? "Record Shortcut")
        }
    }
}
