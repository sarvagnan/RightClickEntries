import Foundation

/// What a built-in command does and how, for the Command Guide, the Add Command picker and
/// the help buttons in the command windows.
public struct CommandInfo: Sendable, Equatable {
    /// One line: what it does.
    public var summary: String { didSet { cachedSearchableText = nil } }
    /// A short paragraph: what it changes, where results go, which system tool it uses.
    public var details: String { didSet { cachedSearchableText = nil } }
    /// Whether and how it can be reversed.
    public var undo: String { didSet { cachedSearchableText = nil } }
    /// What has to be selected for it to show.
    public var needs: String { didSet { cachedSearchableText = nil } }
    /// When it asks for an administrator, if ever.
    public var administrator: String? { didSet { cachedSearchableText = nil } }
    /// Reference sections below the details, for commands you extend yourself (scripts and
    /// templates): what each kind of thing is, what it gets and what it gives.
    public var topics: [Topic] = [] { didSet { cachedSearchableText = nil } }

    private var cachedSearchableText: String?

    init(summary: String, details: String, undo: String, needs: String, administrator: String? = nil, topics: [Topic] = []) {
        self.summary = summary
        self.details = details
        self.undo = undo
        self.needs = needs
        self.administrator = administrator
        self.topics = topics
        cachedSearchableText = Self.buildSearchableText(summary: summary, details: details, undo: undo,
                                                        needs: needs, administrator: administrator, topics: topics)
    }

    public static func == (lhs: CommandInfo, rhs: CommandInfo) -> Bool {
        lhs.summary == rhs.summary
            && lhs.details == rhs.details
            && lhs.undo == rhs.undo
            && lhs.needs == rhs.needs
            && lhs.administrator == rhs.administrator
            && lhs.topics == rhs.topics
    }

    public struct Topic: Sendable, Equatable {
        public var title: String
        public var entries: [Entry]
    }

    /// One row of a topic: a name ("Shell script", "Files Only") and what it means.
    public struct Entry: Sendable, Equatable {
        public var name: String
        /// File extensions or values, shown under the name ("sh, bash, zsh").
        public var tag: String?
        public var detail: String
        /// A script, a command line or its output, shown as code under the detail.
        public var code: String?

        public init(_ name: String, tag: String? = nil, _ detail: String, code: String? = nil) {
            self.name = name
            self.tag = tag
            self.detail = detail
            self.code = code
        }
    }

    /// All the text, for the Guide's search.
    public var searchableText: String {
        cachedSearchableText ?? Self.buildSearchableText(summary: summary, details: details, undo: undo,
                                                         needs: needs, administrator: administrator, topics: topics)
    }

    private static func buildSearchableText(summary: String, details: String, undo: String,
                                            needs: String, administrator: String?, topics: [Topic]) -> String {
        var parts = [summary, details, undo, needs, administrator ?? ""]
        for topic in topics {
            parts.append(topic.title)
            for entry in topic.entries {
                parts.append(entry.name)
                parts.append(entry.tag ?? "")
                parts.append(entry.detail)
                parts.append(entry.code ?? "")
            }
        }
        return parts.joined(separator: "\n")
    }
}

extension BuiltIn {
    /// The command’s name without the submenu or dialog marker ("Copy Path", "Batch Rename").
    public var plainTitle: String {
        switch self {
        case .copyPath: "Copy Path"
        case .newFile: "New File"
        case .makeSymlink: "Make Symlink"
        case .openInTerminal: "Open in Terminal"
        case .openWith: "Open in Editor"
        case .rename: "Batch Rename"
        case .dates: "Change Dates"
        case .permissions: "Permissions"
        case .flags: "Toggle Flag"
        case .checksums: "Checksums"
        case .accessControl: "Access Control"
        case .compareFiles: "Compare Files"
        case .compareFolders: "Compare Folders"
        case .showSizes: "Show Sizes"
        case .compress: "Compress"
        case .scripts: "Scripts"
        }
    }

    /// The name in the Command Guide, which also says where the things you add are explained.
    public var guideTitle: String {
        self == .newFile ? "New File and Templates" : plainTitle
    }

    /// The SF Symbol Finder’s menu shows for it.
    public var symbol: String {
        switch self {
        case .copyPath: "doc.plaintext"
        case .newFile: "doc.badge.plus"
        case .makeSymlink: "link"
        case .openInTerminal: "terminal"
        case .openWith: "arrow.up.forward.app"
        case .rename: "pencil"
        case .dates: "calendar"
        case .permissions: "lock.shield"
        case .flags: "flag"
        case .checksums: "number"
        case .accessControl: "person.2.badge.key"
        case .compareFiles: "rectangle.split.2x1"
        case .compareFolders: "arrow.left.arrow.right.square"
        case .showSizes: "chart.pie"
        case .compress: "archivebox"
        case .scripts: "applescript"
        }
    }

    public enum Group: String, CaseIterable, Sendable {
        case files = "Paths and Files"
        case change = "Change"
        case inspect = "Inspect and Compare"
        case archives = "Archives"
        case scripts = "Scripts"
    }

    public var group: Group {
        switch self {
        case .copyPath, .newFile, .makeSymlink, .openInTerminal, .openWith: .files
        case .rename, .dates, .permissions, .flags, .accessControl: .change
        case .checksums, .compareFiles, .compareFolders, .showSizes: .inspect
        case .compress: .archives
        case .scripts: .scripts
        }
    }

    private static let cachedInfo: [BuiltIn: CommandInfo] = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.buildInfo()) })

    public var info: CommandInfo { Self.cachedInfo[self]! }

    private func buildInfo() -> CommandInfo {
        switch self {
        case .copyPath:
            CommandInfo(
                summary: "Copies the path of the selection, or of the folder you’re in, in the format you pick.",
                details: "Puts plain text on the clipboard, one path per line. Shell-escaped paths are joined by spaces, ready to paste into a command. HFS gives Macintosh HD:Users:…; Windows gives \\\\server\\share\\… for files on a network share; SMB URL only works for files on a network share. Nothing on disk changes.",
                undo: "Nothing to undo.", needs: "Anything; on a window’s background it copies that folder.")
        case .newFile:
            CommandInfo(
                summary: "Creates a new file here from one of your templates.",
                details: "Each template is a file in the Templates folder, and each one is an item in the New File submenu. Choosing one copies it into the folder. Add, rename and edit templates in the Templates section of the RightClickEntries window, or change the folder itself (File ▸ Open Templates Folder): the menu follows either way.",
                undo: "No. Move the new file to the Trash.", needs: "A folder: a window’s background, the sidebar or the toolbar.",
                topics: Self.templateTopics)
        case .makeSymlink:
            CommandInfo(
                summary: "Makes a link next to each item that points at it.",
                details: "Creates a symbolic link named “<name> symlink” that points at the item by its relative name, so the pair keeps working if you move the folder that holds both. Unlike a Finder alias, the link breaks if you move the original on its own. Terminal and other command-line tools follow it.",
                undo: "No. Delete the link; the original isn’t touched.", needs: "A selection.")
        case .openInTerminal:
            CommandInfo(
                summary: "Opens a terminal window at this folder.",
                details: "Opens the selected folder, or the folder you’re in, with the terminal app chosen in Settings ▸ General (Terminal, iTerm, Ghostty, Warp and others).",
                undo: "Nothing to undo.", needs: "Anything.")
        case .openWith:
            CommandInfo(
                summary: "Opens the selection in one of your text or code editors.",
                details: "Lists the apps turned on in Settings ▸ General ▸ Open in Editor, in that order: at first the editors found on this Mac, such as TextEdit, VS Code, Zed and BBEdit, and any app you add there. It opens files even when macOS doesn’t associate them with that editor.",
                undo: "Nothing to undo.", needs: "A selection.")
        case .rename:
            CommandInfo(
                summary: "Renames many items at once with steps you build, showing every new name first.",
                details: "Steps run in order on each name: replace text, regular expression, insert, remove characters, change case, trim spaces, number sequence, add date, set extension. Clashes are caught before anything is renamed. Items are renamed in place.",
                undo: "Yes, until RightClickEntries quits.", needs: "A selection.")
        case .dates:
            CommandInfo(
                summary: "Sets Created, Modified, Last Opened and Date Added.",
                details: "Created, Modified and Last Opened are file system dates. Date Added is the date Finder sorts by in Downloads and Recents, and it’s set separately with setattrlist. Touch sets Modified and Last Opened to now, like the touch command.",
                undo: "Yes, until RightClickEntries quits.", needs: "A selection.")
        case .permissions:
            CommandInfo(
                summary: "Changes who can read, write and run the items.",
                details: "Sets the Unix permission bits (what chmod does). When you change items inside a folder too, files only get execute permission if they already had it.",
                undo: "Yes, until RightClickEntries quits.", needs: "A selection.",
                administrator: Edition.isAppStore
                    ? "The App Store edition changes permissions within your current access. Changing the owner or group in Permissions requires the Developer ID edition."
                    : "macOS asks for administrator access when it’s needed to change permissions or when you change the owner or group.")
        case .flags:
            CommandInfo(
                summary: "Turns Hidden, Extension Hidden, Locked or Excluded from Time Machine on or off.",
                details: "Hidden hides the item in Finder (⇧⌘. shows hidden items). Locked is Finder’s Locked: the item can’t be changed, renamed or deleted until it’s unlocked. Excluded from Time Machine sets the same attribute as tmutil addexclusion, which stays with the item when it’s moved. With a mixed selection, every item gets the opposite of the first one’s state.",
                undo: "Choose the same flag again.", needs: "A selection.")
        case .checksums:
            CommandInfo(
                summary: "Calculates MD5 to SHA-512 for each file; paste a checksum to check a download.",
                details: "Reads each file once and computes every chosen checksum in the same pass. Files are only read. MD5 and SHA-1 catch corruption but aren’t safe against tampering; use SHA-256 for that.",
                undo: "Nothing to undo.", needs: "Files.")
        case .accessControl:
            CommandInfo(
                summary: "Edits the access control list of an item and shows who can do what.",
                details: "Access control entries are extra allow and deny rules that macOS checks before the Unix permission bits. “Who Can Do What” combines them with the permission bits and the enclosing folder to explain each permission.",
                undo: "Yes, until RightClickEntries quits.", needs: "A selection.",
                administrator: Edition.isAppStore
                    ? "The App Store edition saves ACL changes within your current access."
                    : "If macOS refuses a change because you lack permission, RightClickEntries can ask for administrator access to apply it.")
        case .compareFiles:
            CommandInfo(
                summary: "Shows the two selected files side by side in your compare app.",
                details: "Starts the app’s command-line launcher with both files: opendiff (FileMerge), ksdiff (Kaleidoscope), bbdiff (BBEdit), VS Code’s diff or bcomp (Beyond Compare). Choose the app in Settings ▸ General. Files are only read.",
                undo: "Nothing to undo.", needs: "Exactly two files.")
        case .compareFolders:
            CommandInfo(
                summary: "Lists what differs between two folders.",
                details: "Walks both folders and compares size and date, or contents if you turn that on, then lists items found on only one side, newer on one side, or different. It only reads: nothing in either folder changes. Show in Finder, Copy and Copy Path work on any listed item.",
                undo: "Nothing to undo.", needs: "Exactly two folders.")
        case .showSizes:
            CommandInfo(
                summary: "Shows what’s taking up space in a folder, biggest first.",
                details: "Scans the folder counting the space actually used on disk, counting hard links once and skipping other volumes. Folders you can’t read count as empty. It only reads, except Move to Trash.",
                undo: "Move to Trash can be undone until RightClickEntries quits.", needs: "Anything.")
        case .compress:
            CommandInfo(
                summary: "Makes an archive of the selection next to it.",
                details: "ZIP uses ditto, like Finder’s Compress, so it keeps macOS metadata. The TAR formats use bsdtar without Mac metadata, so there are no ._ files on other systems. 7z needs 7-Zip (brew install sevenzip); with a password, file names are encrypted too.",
                undo: "Yes: the archive goes to the Trash.", needs: "A selection.")
        case .scripts:
            CommandInfo(
                summary: "Runs one of your scripts on the selection.",
                details: "Every script in your Scripts folder (\(Self.tilde(ScriptCatalog.folder))) is an item in the Scripts submenu. Choosing one runs it on what you right-clicked. Make one with New Script in the Scripts section of the RightClickEntries window, or put a file in the folder; the menu follows either way.",
                undo: "Depends on the script.", needs: "Set per script: anything, unless its settings say otherwise.",
                topics: Self.scriptTopics)
        }
    }

    /// A path in the home folder, written with ~.
    static func tilde(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let home = MenuConfigStore.realHomeDirectory.path(percentEncoded: false)
        return path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path
    }

    static var scriptTopics: [CommandInfo.Topic] {
        let appStore = Edition.isAppStore
        let interpreter = appStore
            ? "It runs with the program its first line names, such as #!/bin/bash, so it needs that line and execute permission (chmod +x). New Script sets up both."
            : "It runs with the program its first line names (#!/bin/bash) if it has one and execute permission. Otherwise .zsh files run with zsh and the rest with bash."
        return [
            CommandInfo.Topic(title: "Example", entries: [
                .init("1. You right-click", "You select notes.txt and photo.jpg in your Documents folder, right-click one of them, and choose Scripts ▸ List Files."),
                .init("2. The script starts", "RightClickEntries starts List Files.sh with the two paths after it, the same as typing this in Terminal:",
                      code: "\"List Files.sh\" /Users/you/Documents/notes.txt /Users/you/Documents/photo.jpg"),
                .init("3. The script reads them", "Each path after the script’s name is an argument, and a shell script gets them as numbered variables:",
                      code: """
                      $1    /Users/you/Documents/notes.txt   the first path
                      $2    /Users/you/Documents/photo.jpg   the second path
                      $3    (empty)                          there’s no third item
                      $#    2                                how many paths there are
                      "$@"  both paths, each one whole       use it to go through them all
                      """),
                .init("4. The script", "List Files.sh says how many items it got, then prints each one’s name:",
                      code: """
                      #!/bin/bash
                      echo "You picked $# items. The first is $1"
                      for path in "$@"; do
                          basename "$path"
                      done
                      """),
                .init("5. What it prints", "Shown in the output window if the script’s Output window setting is Always:",
                      code: """
                      You picked 2 items. The first is /Users/you/Documents/notes.txt
                      notes.txt
                      photo.jpg
                      """),
                .init("In other languages", "The same paths, by other names. Python: sys.argv[1] is the first, sys.argv[1:] is all of them, and len(sys.argv) - 1 is how many. AppleScript: item 1 of argv is the first, and count of argv is how many. JavaScript: argv[0] is the first, and argv.length is how many."),
            ]),
            CommandInfo.Topic(title: "What a script gets", entries: [
                .init("Selected items", "One path for each item, as the script’s arguments, such as /Users/you/Documents/notes.txt."),
                .init("Empty space in a window", "The path of the folder the window is showing."),
                .init("A sidebar item", "The path of the item you right-clicked, such as /Applications."),
                .init("The toolbar button", "The selected items, or the window’s folder when nothing is selected."),
                .init("Nothing else", "No environment variables, no typed input and no particular starting folder. To find the folder an item is in, work it out from its path: dirname \"$1\" in a shell script."),
            ]),
            CommandInfo.Topic(title: "Kinds of script", entries: [
                .init("Shell script", tag: "sh, bash, zsh", "Reads the paths as $1, $2, $3 and so on, or all of them as \"$@\"; $# is how many. Keep them in quotes: names can have spaces. " + interpreter),
                .init("Python", tag: "py", "Reads the paths as sys.argv[1:]. " + (appStore
                    ? "Needs a first line such as #!/usr/bin/env python3, and execute permission."
                    : "Runs with python3, or with the program its first line names.")),
                .init("AppleScript", tag: "applescript, scpt", "Gets the paths as a list: on run argv. What the run handler returns shows in the output window."),
                .init("JavaScript for Automation", tag: appStore ? "scpt" : "jxa, scpt", "Gets the paths as a list: function run(argv). " + (appStore
                    ? "Save it from Script Editor as a script (.scpt); this edition can’t run JavaScript saved as text (.jxa)."
                    : "Saved as text (.jxa) or from Script Editor (.scpt).")),
                .init("Automator workflow", tag: "workflow", "Gets the paths as the workflow’s input. In a Run Shell Script action, set Pass input to “as arguments”."),
                .init("Any other program", tag: "no extension", "An executable file without an extension runs directly, with the paths as its arguments."),
                .init("Not scripts", tag: "json, txt, md, rtf", "Settings and notes in the folder never show in the menu."),
            ]),
            CommandInfo.Topic(title: "Settings", entries: [
                .init("Title", "The name in Finder’s menu. Without one, it’s the file name without its extension."),
                .init("Icon", "An SF Symbol shown next to the name."),
                .init("Shows in Finder’s menu when", "Anything (the default), Something Selected, Files Only (no folders), Archives (zip and other archives), Two Files or Two Folders (exactly two)."),
                .init("File types", "Only when every selected item has one of these extensions, such as jpg, png. Upper or lower case doesn’t matter."),
                .init("Menus", "Which right-click menus it’s in: Items, Empty Space, Sidebar and Toolbar. All of them unless you untick some."),
                .init("Output window", "Only on Failure (the default) or Always. The window shows everything the script printed. A script has failed when it exits with any code but 0."),
                .init("Where they’re kept", tag: "<script name>.json", "In a file beside the script, named after it with .json added, such as Count Lines.sh.json. The Scripts section writes it; you can also write it yourself."),
            ]),
        ]
    }

    static var templateTopics: [CommandInfo.Topic] {
        [
            CommandInfo.Topic(title: "What counts as a template", entries: [
                .init("Any file", "A text file, a Pages or Numbers document, an image, a script: whatever you want to start new files from. Finder’s menu shows its name without the extension."),
                .init("A folder", "Copied with everything inside it, for a set of files you often start with."),
                .init("Not templates", "Hidden files, whose names start with a dot, are skipped."),
            ]),
            CommandInfo.Topic(title: "What New File makes", entries: [
                .init("An exact copy", "The same contents and extension as the template. A template that’s allowed to run, like a script, makes files that are too."),
                .init("Its name", "The template’s file name. If that’s taken, a number goes before the extension: Text File 2.txt."),
                .init("Where it goes", "Into the folder you selected, or the folder the window is showing."),
            ]),
            CommandInfo.Topic(title: "Templates you start with", entries: [
                .init("Text File", tag: "txt", "An empty plain-text file."),
                .init("Markdown File", tag: "md", "Starts with “# ”, ready for a heading."),
                .init("Shell Script", tag: "sh", "Starts with #!/bin/bash and set -euo pipefail, which stops the script at the first error. Allowed to run."),
                .init("Python Script", tag: "py", "Starts with #!/usr/bin/env python3. Allowed to run."),
            ]),
            CommandInfo.Topic(title: "Changing templates", entries: [
                .init("Add", "Add Files in the Templates section copies the files you pick into the Templates folder. Dragging files onto the section does the same."),
                .init("Edit", "Open a template from the Templates section and change it. New files copy it as it is then; files made earlier don’t change."),
                .init("Rename, duplicate or remove", "From the Templates section, or in the folder in Finder. Removing every template hides New File from the menu."),
            ]),
        ]
    }
}
