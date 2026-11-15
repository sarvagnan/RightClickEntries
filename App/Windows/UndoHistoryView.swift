import FinderToolsCore
import SwiftUI

/// Recent undoable operations, newest first. Only the newest can be undone, so changes
/// are always reversed in the opposite order they were made.
struct UndoHistoryView: View {
    let jobs: JobCenter

    var body: some View {
        VStack(spacing: 0) {
            List {
                ForEach(Array(jobs.undoable.reversed().enumerated()), id: \.element.id) { index, entry in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                            Text("\(entry.date.formatted(date: .abbreviated, time: .shortened)) · \(summary(entry))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if index == 0 {
                            Button("Undo") { Task { await jobs.undoLast() } }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .overlay { if jobs.undoable.isEmpty { Text("Nothing to undo.").foregroundStyle(.secondary) } }
            Divider()
            Text("Undo reverses the newest operation first. Created items go to the Trash; replaced items come back from it.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(minWidth: 460, minHeight: 320)
        .onAppear { jobs.reloadUndo() }
    }

    private func summary(_ entry: JournalEntry) -> String {
        var counts: [String: Int] = [:]
        for step in entry.steps {
            let kind = switch step {
            case .renamed: "renamed"
            case .created: "created"
            case .moved: "moved"
            case .trashed: "replaced"
            case .attributes: "changed"
            case .removedEmptyFolder: "folder removed"
            case .acl: "ACL changed"
            }
            counts[kind, default: 0] += 1
        }
        return counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    }
}
