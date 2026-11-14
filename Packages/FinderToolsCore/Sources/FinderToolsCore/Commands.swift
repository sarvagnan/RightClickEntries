/// Every command the extension can send to the host app.
///
/// The extension puts `index` into each menu item's tag, because Finder keeps only the
/// title, image, tag, action and submenu when it copies the menu.
public enum CommandID: String, Codable, CaseIterable, Sendable {
    case copyPOSIXPath

    public var title: String {
        switch self {
        case .copyPOSIXPath: "Copy POSIX Path"
        }
    }

    public var symbolName: String {
        switch self {
        case .copyPOSIXPath: "doc.on.clipboard"
        }
    }

    public var index: Int { Self.allCases.firstIndex(of: self)! }

    public init?(index: Int) {
        guard Self.allCases.indices.contains(index) else { return nil }
        self = Self.allCases[index]
    }
}

/// Which Finder menu a command came from. Raw values match `FIMenuKind`.
public enum MenuKind: Int, Codable, CaseIterable, Sendable {
    case items = 0
    case container = 1
    case sidebar = 2
    case toolbar = 3
}
