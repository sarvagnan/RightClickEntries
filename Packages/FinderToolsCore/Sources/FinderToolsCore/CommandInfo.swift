import Foundation

/// What a built-in command does and how, for the Command Guide, the Add Command picker and
/// the help buttons in the command windows.
public struct CommandInfo: Sendable, Equatable {
    /// One line: what it does.
    public var summary: String
    /// A short paragraph: what it changes, where results go, which system tool it uses.
    public var details: String
    /// Whether and how it can be reversed.
    public var undo: String
    /// What has to be selected for it to show.
    public var needs: String
    /// When it asks for an administrator, if ever.
    public var administrator: String?
    /// What holding Option does, if anything.
    public var optionKey: String?
}

extension BuiltIn {
    /// The command's name without the submenu or dialog marker ("Copy Path", "Batch Rename").
    public var plainTitle: String {
        title.replacingOccurrences(of: " ▸", with: "").replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "<tool>", with: "Compare App")
    }

    /// The SF Symbol Finder's menu shows for it.
    public var symbol: String {
        switch self {
        case .copyPath: "doc.on.clipboard"
        case .newFile: "doc.badge.plus"
        case .makeSymlink: "arrowshape.turn.up.right"
        case .openInTerminal: "terminal"
        case .openWith: "arrow.up.forward.app"
        case .rename: "pencil"
        case .dates: "calendar"
        case .permissions: "lock.shield"
        case .flags: "flag"
        case .checksums: "number"
        case .accessControl: "person.2.badge.key"
        case .compareFiles: "rectangle.split.2x1"
        case .compareFolders: "rectangle.split.2x1.fill"
        case .showSizes: "chart.pie"
        case .compress: "archivebox"
        case .expand: "archivebox.fill"
        case .copyTo: "doc.on.doc"
        case .moveTo: "folder"
        case .scripts: "applescript"
        case .deletePermanently: "trash.slash"
        }
    }

    public enum Group: String, CaseIterable, Sendable {
        case files = "Paths & Files"
        case change = "Change"
        case inspect = "Inspect & Compare"
        case archives = "Archives"
        case transfer = "Copy, Move & Delete"
        case scripts = "Scripts"
    }

    public var group: Group {
        switch self {
        case .copyPath, .newFile, .makeSymlink, .openInTerminal, .openWith: .files
        case .rename, .dates, .permissions, .flags, .accessControl: .change
        case .checksums, .compareFiles, .compareFolders, .showSizes: .inspect
        case .compress, .expand: .archives
        case .copyTo, .moveTo, .deletePermanently: .transfer
        case .scripts: .scripts
        }
    }

    public var info: CommandInfo {
        switch self {
        case .copyPath:
            CommandInfo(
                summary: "Copies the path of the selection, or of the folder you're in, in the format you pick.",
                details: "Puts plain text on the clipboard, one path per line. Shell-escaped paths are joined by spaces, ready to paste into a command. HFS gives Macintosh HD:Users:…; Windows gives \\\\server\\share\\… for files on a network share; SMB URL only works for files on a network share. Nothing on disk changes.",
                undo: "Nothing to undo.", needs: "Anything; on a window's background it copies that folder.")
        case .newFile:
            CommandInfo(
                summary: "Creates a new file here from one of your templates.",
                details: "Copies the template from ~/Library/Application Support/FinderTools/Templates into the folder. If the name is taken, it adds a number. Add, rename and edit templates in the Templates section of the Finder Tools window.",
                undo: "No. Move the new file to the Trash.", needs: "A folder: a window's background, the sidebar or the toolbar.")
        case .makeSymlink:
            CommandInfo(
                summary: "Makes a link next to each item that points at it.",
                details: "Creates a symbolic link named “<name> symlink” that points at the item by its relative name, so the pair keeps working if you move the folder that holds both. Unlike a Finder alias, the link breaks if you move the original on its own. Terminal and other command-line tools follow it.",
                undo: "No. Delete the link; the original isn't touched.", needs: "A selection.")
        case .openInTerminal:
            CommandInfo(
                summary: "Opens a terminal window at this folder.",
                details: "Opens the selected folder, or the folder you're in, with the terminal app chosen in General (Terminal, iTerm, Ghostty, Warp and others).",
                undo: "Nothing to undo.", needs: "Anything.")
        case .openWith:
            CommandInfo(
                summary: "Opens the selection in one of your text or code editors.",
                details: "Lists the editors found on this Mac, such as TextEdit, VS Code, Zed and BBEdit. It opens files even when macOS doesn't associate them with that editor.",
                undo: "Nothing to undo.", needs: "A selection.")
        case .rename:
            CommandInfo(
                summary: "Renames many items at once with steps you build, showing every new name first.",
                details: "Steps run in order on each name: replace text, regular expression, insert, remove characters, change case, trim spaces, number sequence, add date, set extension. Clashes are caught before anything is renamed. Items are renamed in place.",
                undo: "Yes, until Finder Tools quits.", needs: "A selection.")
        case .dates:
            CommandInfo(
                summary: "Sets Created, Modified, Last Opened and Date Added.",
                details: "Created, Modified and Last Opened are file system dates. Date Added is the date Finder sorts by in Downloads and Recents, and it's set separately with setattrlist. Touch sets Modified and Last Opened to now, like the touch command.",
                undo: "Yes, until Finder Tools quits.", needs: "A selection.")
        case .permissions:
            CommandInfo(
                summary: "Changes who can read, write and run the items, and their owner and group.",
                details: "Sets the Unix permission bits (what chmod does) and the owner and group (chown). Your own files are changed directly. When you change items inside a folder too, files only get execute permission if they already had it.",
                undo: "Yes, until Finder Tools quits.", needs: "A selection.",
                administrator: "For items you don't own, or to change the owner: macOS asks for an administrator's password and Finder Tools runs /bin/chmod or /usr/sbin/chown as root for that one change.")
        case .flags:
            CommandInfo(
                summary: "Turns Hidden, Extension Hidden, Locked or Excluded from Time Machine on or off.",
                details: "Hidden hides the item in Finder (⌘⇧. shows hidden items). Locked is Finder's Locked: the item can't be changed, renamed or deleted until it's unlocked. Excluded from Time Machine sets the same attribute as tmutil addexclusion, which stays with the item when it's moved. With a mixed selection, every item gets the opposite of the first one's state.",
                undo: "Choose the same flag again.", needs: "A selection.")
        case .checksums:
            CommandInfo(
                summary: "Calculates MD5 to SHA-512 for each file; paste a checksum to check a download.",
                details: "Reads each file once and computes every chosen checksum in the same pass. Files are only read. MD5 and SHA-1 catch corruption but aren't safe against tampering; use SHA-256 for that.",
                undo: "Nothing to undo.", needs: "Files.")
        case .accessControl:
            CommandInfo(
                summary: "Edits the access control list of an item and shows who can do what.",
                details: "Access control entries are extra allow and deny rules that macOS checks before the Unix permission bits. “Who Can Do What” combines them with the permission bits and the enclosing folder to explain each permission.",
                undo: "Yes, until Finder Tools quits.", needs: "A selection.",
                administrator: "For items you don't own: macOS asks for an administrator's password and Finder Tools runs chmod +a as root.")
        case .compareFiles:
            CommandInfo(
                summary: "Shows the two selected files side by side in your compare app.",
                details: "Starts the app's command-line launcher with both files: opendiff (FileMerge), ksdiff (Kaleidoscope), bbdiff (BBEdit), VS Code's diff or bcomp (Beyond Compare). Choose the app in General. Files are only read.",
                undo: "Nothing to undo.", needs: "Exactly two files.")
        case .compareFolders:
            CommandInfo(
                summary: "Compares two folders and can sync one into the other.",
                details: "Walks both folders and compares size and date, or contents if you turn that on. Update copies new and changed items one way and deletes nothing. Mirror also removes extras on the other side. Two-Way copies both ways and the newer copy wins. Anything replaced or removed goes to the Trash.",
                undo: "Yes, the whole sync, until Finder Tools quits.", needs: "Exactly two folders.")
        case .showSizes:
            CommandInfo(
                summary: "Shows what's taking up space in a folder, biggest first.",
                details: "Scans the folder counting the space actually used on disk, counting hard links once and skipping other volumes. Folders you can't read count as empty. It only reads, except Move to Trash.",
                undo: "Move to Trash can be undone until Finder Tools quits.", needs: "Anything.")
        case .compress:
            CommandInfo(
                summary: "Makes an archive of the selection next to it.",
                details: "ZIP uses ditto, like Finder's Compress, so it keeps macOS metadata. The TAR formats use bsdtar without Mac metadata, so there are no ._ files on other systems. 7z needs 7-Zip (brew install sevenzip); with a password, file names are encrypted too.",
                undo: "Yes: the archive goes to the Trash.", needs: "A selection.")
        case .expand:
            CommandInfo(
                summary: "Unpacks an archive into a folder next to it.",
                details: "ZIP uses ditto, the TAR formats use bsdtar and 7z uses 7-Zip. If the archive is password-protected, it asks for the password (this needs 7-Zip).",
                undo: "Yes: the unpacked folder goes to the Trash.", needs: "Archives.")
        case .copyTo, .moveTo:
            CommandInfo(
                summary: self == .copyTo ? "Copies the selection to a recent folder or one you choose."
                    : "Moves the selection to a recent folder or one you choose.",
                details: "On the same disk, copies are APFS clones (instant, and no extra space until one side changes) and moves are renames. Across disks, it copies and then deletes the originals, after comparing SHA-256 checksums if Verify copies is on. Name clashes open a window where you choose Keep Both, Replace, Replace if Newer, Skip or Merge. Replaced items go to the Trash.",
                undo: "Yes, until Finder Tools quits.", needs: "A selection.")
        case .scripts:
            CommandInfo(
                summary: "Runs one of your scripts on the selection.",
                details: "Shell scripts run with /bin/bash, Python with python3, and AppleScript or JavaScript with osascript. The selected paths are the arguments, and FT_SELECTION, FT_TARGET_DIR and FT_MENU_KIND are set. Output shows in a window if the script asks for one, and always when it fails.",
                undo: "Depends on the script.", needs: "Set per script.")
        case .deletePermanently:
            CommandInfo(
                summary: "Deletes the selection right away, skipping the Trash.",
                details: "Counts everything that will go, including the contents of folders, and asks you to confirm. Then each item is removed at once, like rm -r in Terminal, so the space is freed straight away. Nothing goes to the Trash.",
                undo: "No. Only Time Machine or a snapshot can bring the items back.", needs: "A selection.",
                administrator: "Items you don't have permission to delete are listed afterwards with a Delete as Administrator button, which runs /bin/rm -rf as root after the password prompt.",
                optionKey: "Holding Option when you choose it skips the confirmation.")
        }
    }
}
