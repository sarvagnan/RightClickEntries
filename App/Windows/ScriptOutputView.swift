import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

@MainActor @Observable
final class ScriptOutputModel {
    let title: String
    private(set) var output = ScriptOutputBuffer.Snapshot()
    var text: String { output.text }
    /// nil while running.
    private(set) var status: Int32?
    private(set) var cancelled = false
    let cancel: CancelFlag?

    init(title: String, canStop: Bool) {
        self.title = title
        cancel = canStop ? CancelFlag() : nil
    }

    func collectOutput(_ run: (@escaping @Sendable (String) -> Void) async throws -> Int32) async -> Result<Int32, any Error> {
        let buffer = ScriptOutputBuffer()
        let updates = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                publish(buffer.snapshot)
            }
        }

        let result: Result<Int32, any Error>
        do {
            result = .success(try await run(buffer.append))
        } catch {
            if !(error is CancellationError) { buffer.append(error.localizedDescription) }
            result = .failure(error)
        }

        // Both runners join their pipe reader before returning. Publish the remaining tail
        // inside the tracked job, before the router reports completion or cancellation.
        updates.cancel()
        await updates.value
        publish(buffer.snapshot)
        return result
    }

    private func publish(_ snapshot: ScriptOutputBuffer.Snapshot) {
        guard snapshot.generation != output.generation || snapshot.text.utf8.count != text.utf8.count else { return }
        output = snapshot
    }

    func finish(_ status: Int32?, cancelled: Bool = false) {
        self.status = status ?? -1
        self.cancelled = cancelled
    }
}

struct ScriptOutputView: View {
    let model: ScriptOutputModel

    var body: some View {
        VStack(spacing: 0) {
            // A read-only text view: it scrolls with the keyboard, follows new output, and has
            // the standard find bar (Edit ▸ Find ▸ Find… ⌘F).
            OutputTextView(text: model.text.isEmpty ? (model.status == nil ? "Running…" : "(no output)") : model.text,
                           generation: model.text.isEmpty ? (model.status == nil ? -1 : -2) : model.output.generation,
                           scale: AppModel.current?.textScale ?? 1)
                .accessibilityIdentifier("script-output")
            WindowFooter(command: .scripts) {
                statusLabel
            } buttons: {
                // Status only: the window stays open, so its actions are in the toolbar.
                EmptyView()
            }
        }
        .frame(minWidth: 520, minHeight: 300)
        .windowMenu("Output", [
            .button("Copy Output", key: "c", modifiers: [.command, .shift], enabled: !model.text.isEmpty) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.text, forType: .string)
            },
            .button("Stop Script", key: ".", enabled: model.cancel != nil && model.status == nil) { model.cancel?.cancel() },
        ])
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let cancel = model.cancel {
                    Button { cancel.cancel() } label: { Label("Stop Script", systemImage: "stop.circle") }
                        .disabled(model.status != nil)
                        .help("Stop the script")
                        .accessibilityIdentifier("script-stop")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.text, forType: .string)
                } label: { Label("Copy Output", systemImage: "doc.on.doc") }
                    .disabled(model.text.isEmpty)
                    .help("Copy everything the script printed")
                    .accessibilityIdentifier("script-copy")
            }
        }
    }

    @ViewBuilder private var statusLabel: some View {
        switch model.status {
        case nil:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Running") }
        case 0?:
            Label {
                Text("Finished").foregroundStyle(Color.successText)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.successText)
            }
        case let code?:
            Label(model.cancelled ? "Stopped"
                  : model.text.isEmpty ? "Exited with status \(code) without printing anything; try it in Terminal"
                  : "Exited with status \(code). Look for the error in the output above, then fix the script in \(Editing.editorName) or try it in Terminal",
                  systemImage: "xmark.circle.fill")
                .foregroundStyle(model.cancelled ? Color.secondaryText : Color.dangerText)
        }
    }
}

/// The output as selectable, searchable text.
private struct OutputTextView: NSViewRepresentable {
    let text: String
    /// Changes when `text` was replaced rather than added to.
    let generation: Int
    let scale: CGFloat

    /// What the text view shows: which generation, and how many UTF-8 bytes of it. New output
    /// is added to the end, so a chatty script doesn't make every chunk compare and redo the
    /// whole text.
    final class Coordinator {
        var generation: Int?
        var shown = 0
        var fontScale: CGFloat?
        var font: NSFont?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 10, height: 12)
        view.drawsBackground = true
        view.backgroundColor = .textBackgroundColor
        view.textColor = .textColor
        view.setAccessibilityLabel("Script output")
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let shown = context.coordinator
        let font: NSFont
        if shown.fontScale == scale, let cached = shown.font {
            font = cached
        } else {
            font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize * scale, weight: .regular)
            shown.fontScale = scale
            shown.font = font
            view.font = font
        }
        let length = text.utf8.count
        guard shown.generation != generation || shown.shown != length else { return }
        // Follow new output only when already at the end, so reading earlier lines isn't interrupted.
        let atEnd = scroll.documentVisibleRect.maxY >= view.bounds.maxY - 4
        if shown.generation == generation, length > shown.shown, let storage = view.textStorage {
            let bytes = text.utf8
            let start = bytes.index(bytes.startIndex, offsetBy: shown.shown)
            let added = String(decoding: bytes[start...], as: UTF8.self)
            storage.beginEditing()
            storage.append(NSAttributedString(string: added, attributes: [.font: font, .foregroundColor: NSColor.textColor]))
            storage.endEditing()
        } else {
            view.string = text
            view.font = font
        }
        shown.generation = generation
        shown.shown = length
        if atEnd { view.scrollToEndOfDocument(nil) }
    }
}
