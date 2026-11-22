import Foundation

/// How the host tells the Finder extension which operation it can undo, so Finder's menu can
/// offer "Undo <operation>" where the change was made.
///
/// The host keeps undo in memory only, so this travels as a distributed notification rather
/// than a file. Everything is in the notification's object string, because a sandboxed
/// extension can only send notifications without a user info dictionary, and it asks for the
/// current state the same way when it starts.
public enum UndoAnnouncement {
    /// Posted by the host whenever the operation Undo would reverse changes.
    public static let changed = Notification.Name("com.sarvagnan.RightClickEntries.undo.changed")
    /// Posted by the extension when it starts, asking the host to post `changed`.
    public static let request = Notification.Name("com.sarvagnan.RightClickEntries.undo.request")

    public struct State: Equatable, Sendable {
        public var id: UUID
        public var title: String

        public init(id: UUID, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// "<id>\t<title>", or an empty string when there's nothing to undo.
    public static func encode(_ state: State?) -> String {
        state.map { "\($0.id.uuidString)\t\($0.title)" } ?? ""
    }

    public static func decode(_ object: String?) -> State? {
        guard let object, let tab = object.firstIndex(of: "\t"),
              let id = UUID(uuidString: String(object[..<tab])) else { return nil }
        let title = String(object[object.index(after: tab)...])
        return title.isEmpty ? nil : State(id: id, title: title)
    }
}
