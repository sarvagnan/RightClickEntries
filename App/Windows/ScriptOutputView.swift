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
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case let code?:
            Label(model.cancelled ? "Stopped" : "Exited with status \(code): the output above says why", systemImage: "xmark.circle.fill")
                .foregroundStyle(model.cancelled ? Color.secondaryText : Color.dangerText)
        }
    }
}
