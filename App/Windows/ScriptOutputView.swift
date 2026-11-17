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
    @FocusState private var outputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.text.isEmpty ? (model.status == nil ? "Running…" : "(no output)") : model.text)
                        .font(.content(monospaced: true))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .id("end")
                }
                .onChange(of: model.text) { proxy.scrollTo("end", anchor: .bottom) }
                // The output takes focus, so arrows and Page Up/Down scroll it straight away.
                .focusable()
                .focused($outputFocused)
                .onAppear { DispatchQueue.main.async { outputFocused = true } }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .accessibilityIdentifier("script-output")
            WindowFooter(command: .scripts) {
                statusLabel
            } buttons: {
                Button("Copy Output") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.text, forType: .string)
                }
                .disabled(model.text.isEmpty)
                if model.status == nil {
                    Button("Stop") { model.cancel.cancel() }
                }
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
    }

    @ViewBuilder private var statusLabel: some View {
        switch model.status {
        case nil:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Running") }
        case 0?:
            Label {
                Text("Finished").foregroundStyle(Color.successText)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case let code?:
            Label(model.cancelled ? "Stopped" : "Exited with status \(code)", systemImage: "xmark.circle.fill")
                .foregroundStyle(model.cancelled ? Color.secondaryText : Color.dangerText)
        }
    }
}
