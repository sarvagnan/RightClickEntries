import RightClickEntriesCore
import SwiftUI

/// What every built-in command does and how, with what can be undone and when it asks for
/// an administrator. The ? buttons in the command windows open it at their command.
struct CommandGuideView: View {
    @Bindable var app: AppModel
    /// Kept between launches, like the rest of the window's state.
    @AppStorage("guideSearch") private var search = ""
    @State private var focusSearch = false
    /// The Guide is the main window's current section (panes stay alive while hidden).
    @Environment(\.isActivePane) private var isActive
    /// A clicked command, highlighted before its page is built.
    @State private var pendingCommand: PendingSelection<BuiltIn?>?
    @State private var filterCache = CommandFilterCache()

    var body: some View {
        let matching = filterCache.matching(for: search)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
            // In the list's column rather than the toolbar, where macOS draws the prompt
            // below 4.5:1 whatever colour it's given.
            // A label that stays once something is typed; the prompt says what's searched.
            VStack(alignment: .leading, spacing: 4) {
                Text("Search Commands").font(.callout).foregroundStyle(Color.secondaryText)
                    .accessibilityHidden(true)
                SearchField(text: $search, prompt: "Name or what it does", label: "Search Commands", focusRequest: $focusSearch)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
            ScrollViewReader { proxy in
            List(selection: $app.guideCommand.highlightingFirst($pendingCommand)) {
                ForEach(BuiltIn.Group.allCases, id: \.self) { group in
                    if let commands = matching[group] {
                        // List section headers can float over the commands as they scroll.
                        // A non-selectable heading row stays with the start of its group.
                        Text(group.rawValue)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Color.secondaryText)
                            .padding(.top, 8)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("guide-group-\(group.rawValue)")
                            .selectionDisabled()
                        ForEach(commands, id: \.self) { command in
                            GuideRow(command: command, app: app)
                        }
                    }
                }
            }
            .accessibilityLabel("Commands")
            // Edit ▸ Copy copies the selected page's link.
            .onCopyCommand {
                guard let command = app.guideCommand else { return [] }
                return [NSItemProvider(object: AppModel.guideLink(command) as NSString)]
            }
            // Back where it was left; or, when a ? button opened it at a command, at that command.
            .restoringScroll(using: app.scrollOffsets, for: .guide, reveal: app.guideRevealsCommand) {
                if let command = app.guideCommand { proxy.scrollTo(command, anchor: .center) }
                app.guideRevealsCommand = false
            }
            .overlay {
                if matching.isEmpty {
                    EmptyState("No Matches", systemImage: "magnifyingglass",
                               description: Text("No command mentions “\(search)”. Try another word, or clear the search.")) {
                        Button("Clear Search") { search = "" }
                    }
                }
            }
            }
            }
            .frame(width: 250)
            Divider()
            Group {
                if let command = app.guideCommand {
                    CommandPage(command: command, app: app)
                } else {
                    EmptyState("No Command Selected", systemImage: "book",
                               description: Text("Select a command in the list to see what it does, how to undo it and when it shows."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { handle(app.paneRequest) }
        .onChange(of: app.paneRequest) { handle(app.paneRequest) }
        .onChange(of: isActive) { if isActive { handle(app.paneRequest) } }
    }

    /// Edit ▸ Find ▸ Find Command…
    private func handle(_ request: AppModel.PaneRequest?) {
        guard isActive, request == .focusSearch else { return }
        app.paneRequest = nil
        focusSearch = true
    }
}

private final class CommandFilterCache {
    private var lastQuery: String?
    private var cached: [BuiltIn.Group: [BuiltIn]] = [:]

    func matching(for search: String) -> [BuiltIn.Group: [BuiltIn]] {
        let query = search.trimmingCharacters(in: .whitespaces)
        if query == lastQuery { return cached }
        let commands = BuiltIn.allCases.filter {
            query.isEmpty || $0.guideTitle.localizedCaseInsensitiveContains(query)
                || $0.info.searchableText.localizedCaseInsensitiveContains(query)
        }
        let grouped = Dictionary(grouping: commands, by: \.group)
        lastQuery = query
        cached = grouped
        return grouped
    }
}

/// One command in the Guide's list, with a context menu.
private struct GuideRow: View {
    let command: BuiltIn
    let app: AppModel

    var body: some View {
        Label(command.guideTitle, systemImage: command.symbol)
            .tag(command)
            .accessibilityIdentifier("guide-\(command.rawValue)")
            .contextMenu {
                Button("Show in Finder Menu Editor") { app.showMain(.menu) }
                // A link that opens this page, for notes or another app.
                Button("Copy Link to This Page") { app.copyGuideLink(command) }
                if HotKeyCommand.allCases.contains(where: { $0.builtIn == command }) {
                    Button("Add a Keyboard Shortcut…") { app.showMain(.shortcuts) }
                }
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
                        Text(command == .newFile ? command.guideTitle : command.title.replacingOccurrences(of: " ▸", with: ""))
                            .font(.title2.weight(.semibold))
                        Text(info.summary).font(.content()).foregroundStyle(Color.secondaryText)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("How it works") {
                Text(info.details)
                    .font(.content())
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.vertical, 2)
            }
            // Scripts and templates: what each kind is, what it gets and what it gives.
            ForEach(info.topics, id: \.title) { topic in
                Section(topic.title) {
                    ForEach(topic.entries, id: \.name) { entry in
                        TopicRow(entry: entry)
                    }
                }
            }
            Section {
                fact("Undo", symbol: "arrow.uturn.backward", info.undo)
                fact("Shows for", symbol: "cursorarrow.click", info.needs)
                if let administrator = info.administrator { fact("Administrator", symbol: "lock", administrator) }
            }
            Section {
                HStack {
                    // The sections where you add your own.
                    if command == .newFile { Button("Open Templates") { app.showMain(.templates) } }
                    if command == .scripts { Button("Open Scripts") { app.showMain(.scripts) } }
                    Button("Show in Finder Menu Editor") { app.showMain(.menu) }
                    if let hotKey = HotKeyCommand.allCases.first(where: { $0.builtIn == command }) {
                        Button("Add a Keyboard Shortcut…") { app.showMain(.shortcuts) }
                            .help("Set a shortcut for \(hotKey.title)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        // About 75 characters a line at the default text size.
        .readableWidth(560)
    }

    private func fact(_ title: String, symbol: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).fontWeight(.medium)
            Text(text).foregroundStyle(Color.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}

/// One kind of script, setting or template on a Guide page.
private struct TopicRow: View {
    let entry: CommandInfo.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.name).fontWeight(.medium)
                if let tag = entry.tag {
                    Text(tag)
                        .font(.callout.monospaced())
                        .foregroundStyle(Color.secondaryText)
                }
            }
            Text(entry.detail)
                .font(.content())
                .foregroundStyle(Color.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let code = entry.code {
                // Long lines scroll sideways rather than wrapping, so columns stay lined up.
                ScrollView(.horizontal) {
                    Text(code)
                        .font(.callout.monospaced())
                        .fixedSize()
                        .padding(8)
                }
                .scrollIndicators(.automatic)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .padding(.top, 3)
            }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
        .padding(.vertical, 2)
    }
}
