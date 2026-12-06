# RightClickEntries

A native macOS app that adds file tools to Finder's right-click menu and toolbar, built for personal use. The full plan is in [docs/plan.html](docs/plan.html).

The app was called Finder Tools at first, then briefly RightClickTools and Clickwright. Its bundle ID is `com.sarvagnan.RightClickEntries`. On its first launch as RightClickEntries it moves the newest earlier settings (`local.rightclickentries.RightClickEntries`, the app's first bundle ID; `local.clickwright.Clickwright`; `local.rightclicktools.RightClickTools`; or `local.findertools.FinderTools`) and its `~/Library/Application Support` folder across to the new names. The development VM keeps its old name, `findertools-ui`.

## Layout

- `App/`: the RightClickEntries app: a main window for editing everything, a menu bar item, and the windows Finder's commands open. It isn't sandboxed and does all the work.
- `Extension/`: the Finder Sync extension. It's sandboxed, only builds menus and forwards clicks over `rightclickentries://`.
- `Packages/RightClickEntriesCore/`: the shared models and engines, with no UI.
- `project.yml`: the XcodeGen spec. `RightClickEntries.xcodeproj` and the Info.plists are generated from it and not committed.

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
| Compare in <tool>, named after the compare app (FileMerge, Kaleidoscope, BBEdit, VS Code or Beyond Compare; pick in General) | exactly two files |
| Compare Folders… (differences, then update either way, mirror, or two-way) | exactly two folders |
| Show Sizes… (largest first, drill down, reveal, Move to Trash) | everything |
| Scripts ▸ one entry per script in the Scripts folder | per script |
| Compress ▸ ZIP, TAR.GZ, TAR.BZ2, TAR.XZ, TAR (and 7z, 7z with password, if 7-Zip is installed) | a selection |
| Expand | archives only |
| Copy To / Move To ▸ recent folders, Choose Folder… (conflict choices, merge, optional SHA-256 verify) | a selection |

## The RightClickEntries window

Open RightClickEntries from /Applications or Spotlight, with its own global shortcut, or with **Open RightClickEntries…** in its menu bar item. While the window is open the app has a Dock icon; closing it leaves just the menu bar item. The sidebar has:

- **Finder Menu:** the rules editor described below.
- **Scripts:** the scripts in the Scripts folder. Create one (shell, Python or AppleScript), then set its menu title, its icon (picked from a grid), which selections, file types and menus it shows for, and whether its output window opens always or only when it fails. These options are saved in the script's `.json` file.
- **Templates:** the files listed under New File, as a grid of icons. Drop files in to add them; right-click to edit, rename, duplicate or remove one.
- **Undo:** the operations you can still undo (see Undo below).
- **Setup:** the health checks below, with a summary at the top.
- **Command Guide:** what each command does, how it does it, whether it can be undone and when it asks for an administrator. The ⓘ next to items in Finder Menu, the descriptions in its Add Command picker and the **?** button in every command window open it.

While a RightClickEntries window is open, the app's menu bar has every command the windows have:
- **File:** New Rule ⌘N, New Script, Add Template Files… ⌥⌘N; for the selected script or template, Open in <editor> ⌘O, Show in Finder ⇧⌘R, Rename, Duplicate and Move to Trash; and the Scripts and Templates folders.
- **Edit:** Undo and Redo for text and for changes in Finder Menu; Undo <operation> in Finder ⌥⌘Z and Redo ⇧⌥⌘Z for file operations, Undo History… and Clear Undo History; Find Command… ⌘F (the Command Guide's search); Spelling and Grammar, Substitutions, Transformations and Speech for text fields.
- **View:** Show/Hide Sidebar ⌃⌘S, each section on ⌘1–⌘6, Show/Hide Menu Preview ⌥⌘P, Make Text Bigger ⌘+ / Smaller ⌘− / Actual Size ⌘0 (enlarges what you read in every window: the Guide, previews, tables and output), and Check Setup Again ⌘R.
- **Rule** (the Finder Menu editor): Add Command… ⇧⌘K, Add App…, Add Script, Add Submenu…, Add Separator, Add Condition; Move Item Up/Down ⌥⌘↑/↓, Hide Item's Icon, Remove Item; Turn Rule On/Off, Duplicate Rule ⌘D, Delete Rule; Reset Finder Menu to Standard…, which asks first.
- **Help:** RightClickEntries Help opens the Command Guide. A page's context menu copies a link to it (`rightclickentries://guide/<command>`).

While a command window (Rename, Show Sizes, Checksums, Access Control, Compare Folders, script output, Dates, Permissions) is in front, the menu bar's fifth menu holds that window's commands instead of Rule. Help ▸ Keyboard Shortcuts lists every shortcut. Adding, renaming, duplicating or trashing templates and scripts, and changing a script's options, can be undone with Edit ▸ Undo.

In lists and grids, arrows move the selection, typing a name's first letters jumps to it, Return renames a template or opens a folder in Show Sizes, and Delete removes the selected item. Templates and files in Show Sizes can be dragged out to Finder.

Every window reopens at the size and place you last left it.

**Settings…** (⌘,) opens a separate Settings window with two tabs:
- **General:** open at login, keep in Dock, whether the menu bar item shows, the terminal, compare tool and editor (for scripts and templates), copy verification and 7-Zip.
- **Shortcuts:** global keyboard shortcuts for RightClickEntries commands, and one that opens RightClickEntries.

The app remembers its section, sidebar, selected rule, Guide page and selections between launches.

Launching it again while it's running, from Finder, Spotlight or the Dock, brings the window back. When a Finder command starts the app, or it opens at login, no window appears.

### Customizing the menu

**Finder Menu** edits the menu as a list of rules, each with an on/off switch:
- **Conditions** read as sentences, such as "Extension is any of jpg, png": kind, extension, file type, name tests, how many items are selected, and which menu. A rule can match all of them or any.
- **Items:** built-in commands, apps, scripts, separators and submenus. Drag them to reorder; hover to hide an item's icon.

The preview on the right draws the menu Finder would show for a sample file (or files you drop on it) and lists which rules matched. **More ▸ Reset to Standard Menu** brings back the default. The layout is saved in `MenuLayout.json`.

### Services, Shortcuts and keyboard shortcuts

- **Services:** Copy POSIX Path, Batch Rename…, Checksums…, Show Sizes… and Compress to ZIP, under Finder ▸ Services. System Settings can give them shortcuts.
- **Shortcuts:** Copy Path, Get Checksum and Compress Files are available as actions. A shortcut that takes files can also be a Finder Quick Action.
- **Global keyboard shortcuts:** set them in the Shortcuts section. They act on Finder's selection, and the first one you use asks for Automation permission.

### Administrator operations

Some changes need an administrator:
- changing an item's owner or group;
- changing permissions or ACLs on items you don't own.

For these, RightClickEntries asks with the standard macOS administrator prompt each time, then runs just those commands as root. They're written to a private temporary script, and no root process stays running.

Undo works for owner, permission and ACL changes, and asks for the password again. Because the app is ad-hoc signed, macOS shows its own generic wording in the prompt, including a note that it couldn't verify the script.

### Scripts

Put scripts in `~/Library/Application Support/RightClickEntries/Scripts`. Supported types are executables, `.sh`/`.bash`/`.zsh`, `.py`, `.applescript`/`.scpt`, `.jxa` and Automator `.workflow`. Each gets the selected paths as arguments and nothing else, in both editions: no environment variables, and no particular working folder. Right-clicking empty space passes the window's folder; from the sidebar's menu, a script gets the sidebar item right-clicked. A shell or Python script with a `#!` line and execute permission runs with the interpreter it names; otherwise `.zsh` runs with zsh, other shell scripts with bash, and `.py` with `python3`.

An optional `<script file>.json` beside a script sets its title, icon, which menus it appears in, what selection it needs and which file extensions it accepts. It can also open an output window, which always opens when a script fails. Menus are named `items`, `container`, `sidebar` and `toolbar`. The folder's `README.txt` has the details.

### Folder sync

Compare Folders… lists the differences and syncs in one of these modes:
- **Update one way:** copies new and changed items, and deletes nothing.
- **Mirror:** also moves extra items on the other side to the Trash.
- **Two-way:** without a record of the last sync, a deletion can't be told apart from a new file. So this mode copies newer files both ways and deletes nothing. Files changed on both sides with the same date are left alone.

### Undo

Renames, date and permission changes, archives, copies and moves can be undone until RightClickEntries quits. The history is kept in memory only, like undo in other Mac apps; macOS itself doesn't record changes made by other apps, so nothing else can reverse them. **Undo <operation>** in the menu bar, or the Undo section, reverses the latest one:
- created items go to the Trash rather than being deleted;
- items a copy or move replaced come back out of the Trash.

Long jobs show progress in the menu bar and, after a second, in a small progress window, each with Cancel. Undone operations can be redone (Edit ▸ Redo <operation> in Finder, or the menu bar item) until something new is done. If a job is cancelled or fails partway, Undo reverses whatever it had already done.

7z support uses `7zz` from Homebrew (`brew install sevenzip`), or a copy bundled in the app's Resources.

The host app writes the menu to `~/Library/Application Support/RightClickEntries/MenuConfig.json`, and New File templates live in `Templates/` next to it. Add, remove or rename a template and the menu updates. The sandboxed extension reads that folder through a read-only `temporary-exception` entitlement, because an App Group needs a Team ID.

RightClickEntries keeps no log of what it does. Successes are silent, as with Finder's own commands; a failure shows as a notification. The menu bar icon switches to a warning triangle when a Setup check needs attention. Setup checks:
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
pluginkit -mAvvv -p com.apple.FinderSync | grep -A1 rightclickentries
```

## UI grading

`docs/ui-grades/` holds grading rounds against the UI guidelines in `~/Documents/UI guidelines`: two independent graders, an evidence ledger and a comparison. The evidence comes from `UITests/GradingTests.swift`, which runs only on request:

```sh
RIGHTCLICKENTRIES_GRADING=1 scripts/vm-check.sh <empty-dir>                              # Light Mode
RIGHTCLICKENTRIES_GRADING=1 RIGHTCLICKENTRIES_APPEARANCE=dark scripts/vm-check.sh <empty-dir>  # Dark Mode
```

It captures every screen at its default and minimum size, and records each main task step by step. In those runs the app also times its own responses (`App/Measure.swift`, off unless the `RightClickEntries.measure` default is set); the times are in `diagnostics/measure.txt`. Add `RIGHTCLICKENTRIES_CONFIGURATION=Release` to test a Release build, for timings closer to what people get.

## Tests

Core logic, on this Mac:

```sh
cd Packages/RightClickEntriesCore && swift test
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
RIGHTCLICKENTRIES_ONLY=ScriptTests scripts/vm-check.sh <dir>                                   # just the script checks
RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir>                                   # the App Store edition's script checks
```

This Mac builds the app and the `RightClickEntriesUITests` bundle. A fresh copy of the VM then:

- installs the app in its `/Applications` and enables the extension;
- creates fixtures in `/Users/Shared/RightClickEntriesFixtures` and mounts a disk image as `/Volumes/FTExternal`;
- puts a script of every type and option (`scripts/vm-fixtures/Scripts`, each putting its arguments on the clipboard) in the edition's Scripts folder, with a folder to run them in at `/Users/Shared/RightClickEntriesScriptsLab`, and starts the app once so its menu lists them;
- restarts Finder with the host app quit;
- runs the tests.

The copy is deleted afterwards. The output folder holds `Tests.xcresult`, the exported screenshots and UI trees, and `diagnostics/` (pluginkit state, processes, the clipboard and logs).

## Linting, warnings and the pre-commit hook

```sh
scripts/lint.sh                  # swift-format (the copy in Xcode) over App, Extension, UITests and the package
scripts/lint.sh FILE...          # only these files
scripts/build-check.sh [dev|appstore]   # unsigned build of the app, extension and UI tests; nothing is installed
scripts/install-hooks.sh         # once per clone: git config core.hooksPath scripts/git-hooks
```

- **Lint.** `.swift-format` holds the rules; `scripts/lint.sh` exits non-zero on any finding. It checks real problems (import order, `fileprivate` at file scope, `forEach` with a closure, and so on) and leaves layout alone: swift-format's wrapping and indentation findings, and the rules about `;`, several `case`s on a line and `case .a(let x)`, are off because they contradict the code's style. Don't run `swift-format format` over the tree.
- **Warnings are errors.** `SWIFT_TREAT_WARNINGS_AS_ERRORS` and `GCC_TREAT_WARNINGS_AS_ERRORS` are on for every target and configuration in `project.yml`, and `Package.swift` sets `.treatAllWarnings(as: .error)` on the package's Swift targets, tests included. Fix a warning rather than relaxing the setting.
- **Pre-commit hook** (`scripts/git-hooks/pre-commit`): lints the staged Swift files, builds the package with warnings as errors, and runs `swift test` for it. A commit that stages no Swift, C, `project.yml` or `Package.swift` changes skips the checks. Step 4, `scripts/build-check.sh` on both editions, takes about a minute after a one-file change, so it runs only with `RIGHTCLICKENTRIES_HOOK_FULL=1 git commit …`. `git commit --no-verify` skips the hook. If `.git/hooks/pre-commit` exists, the hook runs it first. Don't run `bd hooks install` while `core.hooksPath` points at `scripts/git-hooks`: it would write its hooks there.

## Signing

Local build products go in `build.noindex/` so Spotlight skips new app bundles. You can move an older `build/` directory to `build.noindex/` before your next build to preserve its contents. Spotlight can retain records for bundles it indexed before the move.

Builds are signed as team `KWC2STWM87`: everyday builds (Xcode, `install.sh`) with Apple Development, releases with Developer ID. Because the identity is stable, Full Disk Access and other privacy grants survive rebuilds. The VM test builds stay ad hoc, except the App Store edition's, which its App Group needs signed by the team. The Developer ID extension reads the host's settings through a read-only sandbox exception, which Developer ID distribution allows.

## App Store edition

The `AppStore Debug` and `AppStore Release` configurations (scheme `RightClickEntries AppStore`) build the Mac App Store edition from the same code. It's sandboxed with no exceptions (`Entitlements/AppStore-*.entitlements`), and `Edition.isAppStore` switches the differences at run time:

- Files: the app reaches only folders the user picks in an open panel, kept as security-scoped bookmarks (`App/FileAccess.swift`). Setup asks for the home folder; other places are asked for on first use.
- Settings: the menu config and templates live in the App Group `KWC2STWM87.com.sarvagnan.RightClickEntries`, shared with the extension. After the home folder is allowed, the app offers to bring over the Developer ID copy's settings (`App/DeveloperIDImport.swift`).
- Scripts run from `~/Library/Application Scripts/com.sarvagnan.RightClickEntries` through `NSUserScriptTask` (`UserScriptRunner`), with the selected paths as arguments, as in the Developer ID edition. Shell and Python scripts need a `#!` line and execute permission. JavaScript must be saved from Script Editor as a compiled script (`.scpt`): macOS won't open a `.jxa` text file this way, and the output window says so. Automator workflows get the paths as text.
- Left out: shortcuts and the Finder Selection menu that read Finder's selection (Apple Events), admin actions (App Review Guideline 2.4.5(v)), outside compare tools, and Homebrew's 7-Zip (so 7z and password-protected archives).

To try it locally:

```sh
xcodebuild -project RightClickEntries.xcodeproj -scheme "RightClickEntries AppStore" -configuration "AppStore Debug" \
  -derivedDataPath build.noindex/DerivedData build
scripts/install.sh "build.noindex/DerivedData/Build/Products/AppStore Debug/RightClickEntries.app"
```

## Releasing

```sh
scripts/release.sh 1.0.0      # sets the version, commits, builds, notarizes, tags v1.0.0
scripts/release.sh --trial    # the same for the current version, without a commit or tag
```

It archives a Release build signed with Developer ID (hardened runtime, secure timestamp), checks the signatures, notarizes and staples the app, then builds `build.noindex/release/<version>/RightClickEntries-<version>.dmg` (the app and an Applications link), signs, notarizes and staples that, and asks Gatekeeper (`spctl`) to assess both. It needs the Developer ID Application certificate in the keychain and a notarytool profile:

```sh
xcrun notarytool store-credentials RightClickEntries-notary --apple-id <Apple ID> --team-id KWC2STWM87
```

It also writes the disk image's SHA-256 to `RightClickEntries-<version>.dmg.sha256`. To publish, push the tag and attach both files to a GitHub release:

```sh
v=1.0.0; d=build.noindex/release/$v
git push origin main "v$v"
gh release create "v$v" --verify-tag --title "RightClickEntries $v" --notes-file <notes.md> \
  "$d/RightClickEntries-$v.dmg" "$d/RightClickEntries-$v.dmg.sha256"
```
