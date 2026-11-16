# Finder Tools

A native macOS app that adds file tools to Finder's right-click menu and toolbar, built for personal use. The full plan is in [docs/plan.html](docs/plan.html).

## Layout

- `App/`: the Finder Tools app: a main window for editing everything, a menu bar item, and the windows Finder's commands open. It isn't sandboxed and does all the work.
- `Extension/`: the Finder Sync extension. It's sandboxed, only builds menus and forwards clicks over `findertools://`.
- `Packages/FinderToolsCore/`: the shared models and engines, with no UI.
- `project.yml`: the XcodeGen spec. `FinderTools.xcodeproj` and the Info.plists are generated from it and not committed.

## What's in the menu

| Item | Appears for |
|---|---|
| Copy Path ▸ POSIX, shell-escaped, quoted, `~`, file URL, HFS, Windows, file name, SMB URL | everything |
| New File ▸ one entry per file in the Templates folder | items, empty space, toolbar |
| Make Symlink | a selection |
| Open in Terminal (pick the terminal in General) | everything |
| Open With ▸ editors installed on this Mac | a selection |
| Batch Rename… (rules, presets, live preview) | a selection |
| Change Dates… (created, modified, last opened, date added; Touch) | a selection |
| Permissions… (owner/group/everyone, special bits, octal, recursive) | a selection |
| Toggle Flag ▸ Hidden, Extension Hidden, Locked, Excluded from Time Machine | a selection |
| Checksums… | files only |
| Access Control… (ACL entries, inheritance, effective access for a user) | a selection |
| Compare in <tool> (FileMerge, Kaleidoscope, BBEdit, VS Code or Beyond Compare; pick in General) | exactly two files |
| Compare Folders… (differences, then update either way, mirror, or two-way) | exactly two folders |
| Show Sizes… (largest first, drill down, reveal, Move to Trash) | everything |
| Scripts ▸ one entry per script in the Scripts folder | per script |
| Compress ▸ ZIP, TAR.GZ, TAR.BZ2, TAR.XZ, TAR (and 7z, 7z with password, if 7-Zip is installed) | a selection |
| Expand | archives only |
| Copy To / Move To ▸ recent folders, Choose Folder… (conflict choices, merge, optional SHA-256 verify) | a selection |
| Delete Permanently… (hold Option to skip the confirmation) | a selection |

## The Finder Tools window

Open Finder Tools from /Applications or Spotlight, or choose **Open Finder Tools…** (⌘,) from its menu bar item. While the window is open the app has a Dock icon; closing it leaves just the menu bar item. The sidebar has:

- **Finder Menu:** the rules editor described below.
- **Scripts:** the scripts in the Scripts folder. Create one (shell, Python or AppleScript), set its menu title, icon, which selections, extensions and menus it shows for, and whether it opens an output window. These options are saved in the script's `.json` file. Edit opens the script in the editor you pick.
- **New File Templates:** add, edit or remove the files listed under New File.
- **Keyboard Shortcuts:** global shortcuts for Finder Tools commands.
- **History:** Undo for recent operations, and what ran recently.
- **System Setup:** the health checks below.
- **General:** open at login, the terminal and compare tool, copy verification.

Launching it again while it's running, from Finder, Spotlight or the Dock, brings the window back. When a Finder command starts the app, or it opens at login, no window appears.

### Customizing the menu

**Finder Menu** edits the menu as a list of rules:
- **Conditions:** kind, extension, file type, name tests, how many items are selected, and which menu. A rule can match all of them or any.
- **Items:** built-in commands, apps, scripts, separators and submenus. Each item has a Hide Icon option.

The rule test area previews the menu for a sample file and shows which rules matched. "Reset to Standard Menu" brings back the default. The layout is saved in `MenuLayout.json`.

### Services, Shortcuts and keyboard shortcuts

- **Services:** Copy POSIX Path, Batch Rename…, Checksums…, Show Sizes… and Compress to ZIP, under Finder ▸ Services. System Settings can give them shortcuts.
- **Shortcuts:** Copy Path, Get Checksum and Compress Files are available as actions. A shortcut that takes files can also be a Finder Quick Action.
- **Global keyboard shortcuts:** set them in the Keyboard Shortcuts section. They act on Finder's selection, and the first one you use asks for Automation permission.

### Administrator operations

Some changes need an administrator:
- changing an item's owner or group;
- changing permissions or ACLs on items you don't own;
- deleting items you can't delete.

For these, Finder Tools asks with the standard macOS administrator prompt each time, then runs just those commands as root. They're written to a private temporary script, and no root process stays running.

Undo works for owner, permission and ACL changes, and asks for the password again. Because the app is ad-hoc signed, macOS shows its own generic wording in the prompt, including a note that it couldn't verify the script.

### Scripts

Put scripts in `~/Library/Application Support/FinderTools/Scripts`. Supported types are executables, `.sh`, `.py`, `.applescript`/`.scpt`, `.jxa` and Automator `.workflow`. Each gets the selected paths as arguments, plus `FT_SELECTION`, `FT_TARGET_DIR` and `FT_MENU_KIND`.

An optional `<script file>.json` beside a script sets its title, icon, which menus it appears in, what selection it needs and which file extensions it accepts. It can also open an output window, which always opens when a script fails. The folder's `README.txt` has the details.

### Folder sync

Compare Folders… lists the differences and syncs in one of these modes:
- **Update one way:** copies new and changed items, and deletes nothing.
- **Mirror:** also moves extra items on the other side to the Trash.
- **Two-way:** without a record of the last sync, a deletion can't be told apart from a new file. So this mode copies newer files both ways and deletes nothing. Files changed on both sides with the same date are left alone.

### Undo

Renames, date and permission changes, archives, copies and moves are recorded in `Journal.json` next to the config. **Undo <operation>** in the menu bar reverses the latest one:
- created items go to the Trash rather than being deleted;
- items a copy or move replaced come back out of the Trash.

Long jobs show progress in the menu bar, with Cancel. If a job is cancelled or fails partway, Undo reverses whatever it had already done.

7z support uses `7zz` from Homebrew (`brew install sevenzip`), or a copy bundled in the app's Resources.

The host app writes the menu to `~/Library/Application Support/FinderTools/MenuConfig.json`, and New File templates live in `Templates/` next to it. Add, remove or rename a template and the menu updates. The sandboxed extension reads that folder through a read-only `temporary-exception` entitlement, because an App Group needs a Team ID.

The menu bar icon lists recent activity. It switches to a warning triangle when an action fails or a System Setup check needs attention. System Setup checks:
- that the extension is enabled;
- which copy of the app macOS loads;
- that the app and extension versions match;
- the menu config;
- Full Disk Access;
- the monitored volumes.

## Build and install

```sh
brew install xcodegen
./scripts/install.sh      # builds, installs to /Applications, enables the extension, restarts Finder
```

Run only the `/Applications` copy. The script unregisters the build-folder copy so pluginkit doesn't load the wrong extension. To check which copy is live:

```sh
pluginkit -mAvvv -p com.apple.FinderSync | grep -A1 findertools
```

## Tests

Core logic, on this Mac:

```sh
cd Packages/FinderToolsCore && swift test
```

The Finder checks right-click files in a real Finder and read the clipboard, so they run in a throwaway macOS VM with [Tart](https://tart.run) and never touch this Mac's Finder or screen. One-time setup (the base image is a ~32 GB download):

```sh
brew install cirruslabs/cli/tart
tart pull ghcr.io/cirruslabs/macos-golden-gate-base:latest
scripts/vm-prepare.sh                 # creates the findertools-ui VM
```

The VM uses this Mac's Xcode through a read-only share, and Automation Mode is enabled without a password. That's fine for a throwaway VM; never run that step on a real Mac. Each run:

```sh
scripts/vm-check.sh /tmp/findertools-check     # an empty output folder
```

This Mac builds the app and the `FinderToolsUITests` bundle. A fresh copy of the VM then:

- installs the app in its `/Applications` and enables the extension;
- creates fixtures in `/Users/Shared/FinderToolsFixtures` and mounts a disk image as `/Volumes/FTExternal`;
- restarts Finder with the host app quit;
- runs the tests.

The copy is deleted afterwards. The output folder holds `Tests.xcresult`, the exported screenshots and UI trees, and `diagnostics/` (pluginkit state, processes, the clipboard and logs).

## Signing

The app is ad-hoc signed (`CODE_SIGN_IDENTITY = "-"`) until an Apple Development identity is set up. So Full Disk Access and other privacy grants reset on every rebuild, and there's no App Group yet, because that needs a Team ID.
