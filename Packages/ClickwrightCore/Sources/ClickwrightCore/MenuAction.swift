import Foundation

/// What a menu item does. The extension sends the action itself to the host, so the host
/// never needs to look anything up in the menu config.
public enum MenuAction: Codable, Hashable, Sendable {
    case copyPath(PathStyle)
    /// `template` is a file name inside the Templates folder.
    case newFile(template: String)
    case makeSymlink
    case toggleFlag(FileFlag)
    case checksums
    case openWith(appPath: String)
    case openInTerminal(appPath: String)
    case rename
    case editDates
    case editPermissions
    case compress(ArchiveFormat, withPassword: Bool)
    case expand
    /// `folder` nil asks where.
    case copyTo(folder: String?)
    case moveTo(folder: String?)
    /// `tool` is the compare tool’s executable.
    case compareFiles(tool: String)
    case compareFolders
    case runScript(path: String, showsOutput: Bool)
    case showSizes
    case editACL
    /// Undo the host's last file operation, offered in Finder's menu while it can be undone.
    /// `id` is the operation's journal entry, so a stale menu never undoes something else.
    case undo(id: UUID)
}

/// Which Finder menu a command came from. Raw values match `FIMenuKind`.
public enum MenuKind: Int, Codable, CaseIterable, Sendable {
    case items = 0
    case container = 1
    case sidebar = 2
    case toolbar = 3
}

public enum PathStyle: String, Codable, CaseIterable, Sendable {
    case posix, shellEscaped, quoted, tilde, fileURL, hfs, windows, name, smbURL

    public var title: String {
        switch self {
        case .posix: "POSIX Path"
        case .shellEscaped: "Shell-Escaped Path"
        case .quoted: "Quoted Path"
        case .tilde: "Path with ~"
        case .fileURL: "File URL"
        case .hfs: "HFS Path"
        case .windows: "Windows Path"
        case .name: "File Name"
        case .smbURL: "SMB URL"
        }
    }
}

public enum FileFlag: String, Codable, CaseIterable, Sendable {
    case hidden, extensionHidden, locked, excludedFromBackup

    /// The operation's name, for Undo: "Lock", "Show Extension of" …
    public func verb(_ on: Bool) -> String {
        switch self {
        case .hidden: on ? "Hide" : "Unhide"
        case .extensionHidden: on ? "Hide Extension of" : "Show Extension of"
        case .locked: on ? "Lock" : "Unlock"
        case .excludedFromBackup: on ? "Exclude from Time Machine" : "Include in Time Machine"
        }
    }

    public var title: String {
        switch self {
        case .hidden: "Hidden"
        case .extensionHidden: "Extension Hidden"
        case .locked: "Locked"
        case .excludedFromBackup: "Excluded from Time Machine"
        }
    }
}
