import FinderToolsCore
import SwiftUI

/// What every built-in command does and how, with what can be undone and when it asks for
/// an administrator. The ? buttons in the command windows open it at their command.
struct CommandGuideView: View {
    @Bindable var app: AppModel
    @State private var search = ""

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $app.guideCommand) {
                ForEach(BuiltIn.Group.allCases, id: \.self) { group in
                    let commands = matching.filter { $0.group == group }
                    if !commands.isEmpty {
                        Section(group.rawValue) {
                            ForEach(commands, id: \.self) { command in
                                Label(command.plainTitle, systemImage: command.symbol)
                                    .tag(command)
                                    .accessibilityIdentifier("guide-\(command.rawValue)")
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search commands")
            .frame(width: 250)
            Divider()
            Group {
                if let command = app.guideCommand {
                    CommandPage(command: command, app: app)
                } else {
                    ContentUnavailableView("No Command Selected", systemImage: "book")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar { PaneTitle("Command Guide") }
    }

    private var matching: [BuiltIn] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return BuiltIn.allCases }
        return BuiltIn.allCases.filter {
            $0.plainTitle.localizedCaseInsensitiveContains(query) || $0.info.summary.localizedCaseInsensitiveContains(query)
                || $0.info.details.localizedCaseInsensitiveContains(query)
        }
    }
}

private struct CommandPage: View {
    let command: BuiltIn
    let app: AppModel

    var body: some View {
        let info = command.info
        Form {
            Section {
                HStack(spacing: 12) {
                    SymbolTile(symbol: command.symbol, color: command.tint, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(command.title.replacingOccurrences(of: " ▸", with: "")).font(.title2.weight(.semibold))
                        Text(info.summary).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("How it works") {
                Text(info.details)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.vertical, 2)
            }
            Section {
                fact("Undo", symbol: "arrow.uturn.backward", info.undo)
                fact("Shows for", symbol: "cursorarrow.click", info.needs)
                if let administrator = info.administrator { fact("Administrator", symbol: "lock", administrator) }
                if let option = info.optionKey { fact("Option key", symbol: "option", option) }
            }
            Section {
                HStack {
                    Button("Show in Finder Menu Editor") { app.showMain(.menu) }
                    if let hotKey = HotKeyCommand.allCases.first(where: { $0.builtIn == command }) {
                        Button("Add a Keyboard Shortcut…") { app.showMain(.shortcuts) }
                            .help("Set a shortcut for \(hotKey.title)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth(680)
    }

    private func fact(_ title: String, symbol: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).fontWeight(.medium)
            Text(text).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}
