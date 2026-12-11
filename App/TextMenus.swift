import AppKit
import SwiftUI

/// The standard Spelling and Grammar, Substitutions, Transformations and Speech submenus.
///
/// SwiftUI rebuilds its Edit menu when it opens, so these are SwiftUI commands. To behave like
/// the system's, they follow the text field being edited: enabled only while one is, with
/// each setting's checkmark read from it.
@MainActor @Observable
final class TextEditingState {
    struct Settings: Equatable {
        var spelling = false, grammar = false, autocorrect = false
        var smartCopyPaste = false, quotes = false, dashes = false, links = false, replacement = false
    }

    /// What the front window's own Undo and Redo would do, as their menu titles ("Undo
    /// Typing"), or nil when it has nothing to undo or redo.
    struct WindowUndo: Equatable {
        var undo: String?
        var redo: String?
    }

    /// The settings of the field being edited, or nil when no text is being edited.
    private(set) var settings: Settings?
    private(set) var windowUndo = WindowUndo()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Tracks focus, editing, undo changes and menu openings directly instead of running on
    /// every `NSApplication.didUpdateNotification` (which fired on every mouse move and keystroke).
    /// Not `NSUndoManagerCheckpoint`: `canRedo` in `refresh()` posts it.
    func startObserving() {
        guard observers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSText.didBeginEditingNotification,
            NSText.didEndEditingNotification,
            .NSUndoManagerDidCloseUndoGroup,
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            NSMenu.didBeginTrackingNotification,
        ]
        let center = NotificationCenter.default
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.refresh() }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.refresh() }
                    }
                }
            }
        }
        refresh()
    }

    /// Called when focus, undo state, or a menu changes; cheap when nothing changed.
    func refresh() {
        let window = NSApp.keyWindow
        let manager = window?.firstResponder?.undoManager ?? window?.undoManager
        let undo = WindowUndo(undo: manager?.canUndo == true ? manager?.undoMenuItemTitle : nil,
                              redo: manager?.canRedo == true ? manager?.redoMenuItemTitle : nil)
        if windowUndo != undo { windowUndo = undo }
        guard let view = window?.firstResponder as? NSTextView, view.isEditable else {
            if settings != nil { settings = nil }
            return
        }
        let now = Settings(spelling: view.isContinuousSpellCheckingEnabled, grammar: view.isGrammarCheckingEnabled,
                           autocorrect: view.isAutomaticSpellingCorrectionEnabled, smartCopyPaste: view.smartInsertDeleteEnabled,
                           quotes: view.isAutomaticQuoteSubstitutionEnabled, dashes: view.isAutomaticDashSubstitutionEnabled,
                           links: view.isAutomaticLinkDetectionEnabled, replacement: view.isAutomaticTextReplacementEnabled)
        if settings != now { settings = now }
    }

    static func send(_ action: Selector) {
        NSApp.sendAction(action, to: nil, from: nil)
    }
}

struct TextMenus: View {
    let state: TextEditingState

    var body: some View {
        let s = state.settings
        let editing = s != nil
        Menu("Spelling and Grammar") {
            button("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), key: ":")
            button("Check Document Now", #selector(NSText.checkSpelling(_:)), key: ";")
            Divider()
            toggle("Check Spelling While Typing", s?.spelling, #selector(NSTextView.toggleContinuousSpellChecking(_:)))
            toggle("Check Grammar With Spelling", s?.grammar, #selector(NSTextView.toggleGrammarChecking(_:)))
            toggle("Correct Spelling Automatically", s?.autocorrect, #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)))
        }
        .disabled(!editing)
        Menu("Substitutions") {
            button("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)))
            Divider()
            toggle("Smart Copy/Paste", s?.smartCopyPaste, #selector(NSTextView.toggleSmartInsertDelete(_:)))
            toggle("Smart Quotes", s?.quotes, #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)))
            toggle("Smart Dashes", s?.dashes, #selector(NSTextView.toggleAutomaticDashSubstitution(_:)))
            toggle("Smart Links", s?.links, #selector(NSTextView.toggleAutomaticLinkDetection(_:)))
            toggle("Text Replacement", s?.replacement, #selector(NSTextView.toggleAutomaticTextReplacement(_:)))
        }
        .disabled(!editing)
        Menu("Transformations") {
            button("Make Uppercase", #selector(NSTextView.uppercaseWord(_:)))
            button("Make Lowercase", #selector(NSTextView.lowercaseWord(_:)))
            button("Capitalize", #selector(NSTextView.capitalizeWord(_:)))
        }
        .disabled(!editing)
        Menu("Speech") {
            button("Start Speaking", #selector(NSTextView.startSpeaking(_:)))
            button("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)))
        }
        .disabled(!editing)
    }

    @ViewBuilder
    private func button(_ title: String, _ action: Selector, key: Character? = nil) -> some View {
        if let key {
            Button(title) { TextEditingState.send(action) }.keyboardShortcut(KeyEquivalent(key))
        } else {
            Button(title) { TextEditingState.send(action) }
        }
    }

    private func toggle(_ title: String, _ isOn: Bool?, _ action: Selector) -> some View {
        Toggle(title, isOn: Binding(get: { isOn ?? false }, set: { _ in
            TextEditingState.send(action)
            state.refresh()
        }))
    }
}
