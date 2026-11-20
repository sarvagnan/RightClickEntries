import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class ScriptOutputModel {
    let title: String
    private(set) var text = ""
    /// nil while running.
    private(set) var status: Int32?
    private(set) var cancelled = false
    let cancel = CancelFlag()

    init(title: String) { self.title = title }

    func append(_ chunk: String) {
        text += chunk
        // Keep the window responsive for very chatty scripts.
        if text.count > 1_000_000 { text = "…\n" + String(text.suffix(800_000)) }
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
            .button("Stop Script", key: ".", enabled: model.status == nil) { model.cancel.cancel() },
        ])
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.cancel.cancel() } label: { Label("Stop Script", systemImage: "stop.circle") }
                    .disabled(model.status != nil)
                    .help("Stop the script")
                    .accessibilityIdentifier("script-stop")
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
    let scale: CGFloat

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
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize * scale, weight: .regular)
        if view.font != font { view.font = font }
        guard view.string != text else { return }
        // Follow new output only when already at the end, so reading earlier lines isn't interrupted.
        let atEnd = scroll.documentVisibleRect.maxY >= view.bounds.maxY - 4
        view.string = text
        view.font = font
        if atEnd { view.scrollToEndOfDocument(nil) }
    }
}