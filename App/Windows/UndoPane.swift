import RightClickEntriesCore
import SwiftUI

/// Operations that can be undone, newest first. Only the newest can be undone, so changes
/// are always reversed in the opposite order they were made. Kept until the app quits.
struct UndoPane: View {
    let jobs: JobCenter
    @State private var summaries = UndoSummaries()

    var body: some View {
        let entries = jobs.undoable
        Group {
            if entries.isEmpty {
                // In a scroll view like the other sections, so the toolbar meets it the same way
                // (without one, the window draws a hairline under the toolbar).
                ScrollView {
                    EmptyState("Nothing to Undo", systemImage: "arrow.uturn.backward",
                               description: Text("Renames, copies, moves, permission changes and other changes made with RightClickEntries can be undone here until RightClickEntries quits."))
                        .containerRelativeFrame([.horizontal, .vertical])
                }
            } else {
                Form {
                    Section {
                        ForEach(Array(entries.reversed().enumerated()), id: \.element.id) { index, entry in
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: symbol(entry)).foregroundStyle(Color.secondaryText).frame(width: 18)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title).font(.content())
                                    Text("\(entry.date.formatted(date: .omitted, time: .shortened)) · \(summaries.text(for: entry))")
                                        .font(.caption).foregroundStyle(Color.secondaryText)
                                }
                                Spacer()
                                if index == 0 {
                                    Button("Undo") { Task { await jobs.undoLast() } }
                                        .disabled(jobs.undoing)
                                }
                            }
                            .padding(.vertical, 2)
                            .contextMenu {
                                Button("Undo \(entry.title)") { Task { await jobs.undoLast() } }
                                    .disabled(index != 0 || jobs.undoing)
                                Divider()
                                Button("Clear Undo History…") { AppModel.current?.confirmClearUndo() }
                            }
                        }
                    } footer: {
                        Text("Undo goes newest first. Created items go to the Trash; replaced items come back from it. This list is cleared when RightClickEntries quits.")
                            .foregroundStyle(Color.secondaryText)
                            // About 75 characters a line, however wide the window.
                            .frame(maxWidth: 520, alignment: .leading)
                    }
                }
                .formStyle(.grouped)
                .readableWidth(700)
            }
        }
        .onChange(of: Set(entries.map(\.id))) { _, ids in summaries.retain(ids) }
    }

    private func symbol(_ entry: JournalEntry) -> String {
        if entry.adminUndo != nil { return "lock.shield" }
        switch entry.steps.first {
        case .renamed?: return "pencil"
        case .created?: return "doc.badge.plus"
        case .moved?, .transferMove?: return "folder"
        case .trashed?: return "trash"
        case let .attributes(_, saved)?: return saved.permissions != nil ? "lock.shield" : "calendar"
        case .acl?: return "person.2.badge.key"
        case .flag?: return "flag"
        case .removedEmptyFolder?, nil: return "arrow.uturn.backward"
        }
    }
}

/// A partial undo can change an entry's steps while keeping its ID.
private final class UndoSummaries {
    private var cached: [UUID: (steps: [UndoStep], text: String)] = [:]

    func text(for entry: JournalEntry) -> String {
        if let previous = cached[entry.id], previous.steps == entry.steps { return previous.text }
        let text = summary(entry)
        cached[entry.id] = (entry.steps, text)
        return text
    }

    func retain(_ ids: Set<UUID>) {
        cached = cached.filter { ids.contains($0.key) }
    }

    private func summary(_ entry: JournalEntry) -> String {
        if entry.steps.isEmpty { return "as an administrator" }
        var counts: [String: Int] = [:]
        for step in entry.steps {
            let kind = switch step {
            case .renamed: "renamed"
            case .created: "created"
            case .moved: "moved"
            case let .transferMove(_, sourceRemoved, _): sourceRemoved ? "moved" : "recovery copy"
            case .trashed: "replaced"
            case .attributes: "changed"
            case .removedEmptyFolder: "folder removed"
            case .acl: "ACL changed"
            case .flag: "flag changed"
            }
            counts[kind, default: 0] += 1
        }
        return counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    }
}

/// Undo History's toolbar (see `MainToolbar`).
struct UndoToolbar: ToolbarContent {
    let jobs: JobCenter

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Clear Undo History…") { AppModel.current?.confirmClearUndo() }
                .disabled(jobs.undoable.isEmpty)
        }
    }
}
