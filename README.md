# RightClickEntries

RightClickEntries adds file tools to Finder's right-click menu and toolbar on macOS: copy paths, make new files from templates, rename in bulk, check sizes, compare folders, run your own scripts and more. You decide what appears and when, with rules such as "only for images" or "only when two folders are selected".

It's a native Mac app. Successes are silent, like Finder's own commands; failures show as a notification. Most changes can be undone. It keeps no log or history of what you do, and sends nothing anywhere (see [Privacy](#privacy)).

Requires macOS 27 or later.

## What's in the menu

| Command | Shows for |
|---|---|
| **Copy Path ▸** POSIX, shell-escaped, quoted, `~`, file URL, HFS, Windows, file name, SMB URL | everything |
| **New File ▸** one entry per file in your Templates folder | items, empty space, toolbar |
| **Make Symlink**: a symbolic link, which Terminal and command-line tools follow (Finder only makes aliases) | a selection |
| **Open in Terminal**, in the terminal app you choose | everything |
| **Open in Editor ▸** the editors you pick, in your order (at first, those installed on your Mac) | a selection |
| **Batch Rename…** with rules, presets and a live preview | a selection |
| **Change Dates…** created, modified, last opened and date added; Touch | a selection |
| **Permissions…** owner, group, everyone, special bits, octal, recursive | a selection |
| **Toggle Flag ▸** Hidden, Extension Hidden, Locked, Excluded from Time Machine | a selection |
| **Checksums…** MD5 to SHA-512, and checks a pasted checksum | files |
| **Access Control…** ACL entries, inheritance, and who can do what | a selection |
| **Compare Files** in FileMerge, Kaleidoscope, BBEdit, VS Code or Beyond Compare | two files |
| **Compare Folders…** differences, then update one way, mirror, or two-way | two folders |
| **Show Sizes…** largest first, drill down, reveal, Move to Trash | everything |
| **Compress ▸** ZIP, TAR.GZ, TAR.BZ2, TAR.XZ, TAR, and 7z with or without a password if 7-Zip is installed | a selection |
| **Copy To / Move To ▸** recent folders or one you choose, with conflict choices, merge and optional SHA-256 verification | a selection |
| **Scripts ▸** one entry per script in your Scripts folder | per script |

The **Command Guide** in the app explains each command: what it does, how, whether it can be undone, and when it needs an administrator.

## Two editions

| | GitHub edition | Mac App Store edition |
|---|---|---|
| Where | [Releases](https://github.com/sarvagnan/RightClickEntries/releases) on this page | the Mac App Store, when it's available |
| Updates | built in (see [Updates](#updates)) | through the App Store |
| File access | anywhere your account can reach; macOS asks once for Desktop, Documents, Downloads, iCloud Drive and each external drive | folders you allow: your home folder at setup, other places the first time a command needs them |
| Finder Selection menu and global shortcuts that act on Finder's selection | yes | no: they need Apple Events, which the App Store sandbox doesn't allow |
| Owner, group and permission changes that need an administrator | yes | no: App Store apps can't ask for administrator rights |
| Outside compare tools; 7z and password-protected archives | yes | no |

Everything else is the same, from the same code. The App Store edition offers to bring over your menu, templates and settings from the GitHub edition.

## Install

1. Download `RightClickEntries-<version>.dmg` from [Releases](https://github.com/sarvagnan/RightClickEntries/releases) and drag the app to Applications. It's signed with a Developer ID and notarized by Apple. Each release also lists the disk image's SHA-256.
2. Open RightClickEntries. Its **Setup** section walks you through turning on its Finder extension in System Settings and allowing notifications.
3. Right-click a file in Finder.

Full Disk Access is optional. Without it, macOS asks the first time a command works in a protected place, such as Desktop or an external drive, and Show Sizes can't count other apps' private data.

To uninstall, quit RightClickEntries from its menu bar item and move it to the Trash. Your settings are in `~/Library/Application Support/RightClickEntries`.

## Updates

The GitHub edition checks for updates with [Sparkle](https://sparkle-project.org), the standard updater for Mac apps outside the App Store. It asks before the first automatic check. You can turn checking off in **Settings ▸ General**, or check any time with **RightClickEntries ▸ Check for Updates…**. A check downloads the list of releases from GitHub and nothing else: no system profile is sent. Updates are signed, and the app installs only ones signed with the project's key.

## Using it

Open RightClickEntries from Applications, Spotlight, its menu bar item or its own global shortcut. It shows in the Dock only while one of its windows is open. The window's sidebar has:

- **Finder Menu:** the menu as a list of rules, each with an on/off switch. Conditions read as sentences, such as "Extension is any of jpg, png": kind, extension, file type, name, how many items are selected, and which Finder menu. A rule's items are built-in commands, apps, scripts, separators and submenus; drag to reorder. A live preview shows the menu Finder would show for a sample file, or for files you drop on it.
- **Scripts:** create a shell, Python or AppleScript script, or put your own in the Scripts folder (executables, JavaScript and Automator workflows work too). Set its menu title, icon, file types and menus, and whether its output window opens always or only when it fails. A script gets the selected paths as arguments.
- **Templates:** the files New File makes copies of. Drop files in to add them.
- **Undo:** operations you can still undo. Renames, date and permission changes, archives, copies and moves can be undone until the app quits. Created items go to the Trash rather than being deleted, and replaced items come back out of it.
- **Setup:** health checks, such as whether the Finder extension is on, with fixes.
- **Command Guide:** the help for every command.

**Settings** (⌘,) has **General** (open at login, keep in Dock, the menu bar item, terminal, compare tool, script editor, the apps in Open in Editor, copy verification, updates) and **Shortcuts** (global keyboard shortcuts).

RightClickEntries also adds **Services** (Finder ▸ Services) and **Shortcuts** actions: Copy Path, Get Checksum and Compress Files.

Long jobs show progress in the menu bar, and in a small window after a second, with Cancel. If a job fails or is cancelled partway, Undo reverses what it had done.

## Privacy

- No analytics, telemetry or crash reporting.
- No log or history of what you do; undo history is kept in memory only and is gone when the app quits.
- The only network request is the GitHub edition's update check, which you can turn off.
- Changes that need an administrator use macOS's standard password prompt each time, run just those commands, and leave no root process running.

## Building from source

You need Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
scripts/install.sh               # builds the GitHub edition, installs it in /Applications, turns on the extension, restarts Finder
scripts/install.sh --app-store   # the same for the App Store edition
```

Builds are signed for the project's team. To build under your own, change `DEVELOPMENT_TEAM` and the App Group in `project.yml` and `Entitlements/`. [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) covers the code layout, tests, linting and releasing.

## License

[MIT](LICENSE)
