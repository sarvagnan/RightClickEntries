# Developing RightClickEntries

## Layout

- `App/`: the RightClickEntries app: a main window for editing everything, a menu bar item, and the windows Finder's commands open. The GitHub (Developer ID) edition isn't sandboxed; the app does all the work.
- `Extension/`: the Finder Sync extension. It's sandboxed, only builds menus, and forwards clicks to the app over `rightclickentries://`.
- `Packages/RightClickEntriesCore/`: the shared models and engines, with no UI.
- `UITests/`: Finder UI tests, which run only in a throwaway VM (below).
- `project.yml`: the XcodeGen spec. `RightClickEntries.xcodeproj` and the Info.plists are generated from it and not committed.

The app writes the compiled menu to `MenuConfig.json` in its settings folder (`~/Library/Application Support/RightClickEntries` for the GitHub edition, the App Group container for the App Store edition), with `MenuLayout.json` (the rules as edited) and `Templates/` beside it. The extension reads them; adding, removing or renaming a template updates the menu.

The app was called Finder Tools at first, then briefly RightClickTools and Clickwright. Its bundle ID is `com.sarvagnan.RightClickEntries`. On first launch it moves the newest earlier settings (`local.rightclickentries.RightClickEntries`, `local.clickwright.Clickwright`, `local.rightclicktools.RightClickTools` or `local.findertools.FinderTools`) and its Application Support folder across to the current names. The development VM keeps its old name, `findertools-ui`.

## Build and install

```sh
brew install xcodegen
scripts/install.sh               # Debug build of the GitHub edition, installed in /Applications; restarts Finder
scripts/install.sh --app-store   # the same for the App Store edition, in place of the other
scripts/install.sh <path>.app    # an already built app, such as a release
```

Run only the `/Applications` copy. The script unregisters every other copy of the extension (build folders, earlier bundle IDs) so pluginkit doesn't load the wrong one. To check which copy is live:

```sh
pluginkit -mAvvv -p com.apple.FinderSync | grep -A1 -i rightclickentries
```

Local build products go in `build.noindex/` so Spotlight doesn't index the app bundles.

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
scripts/vm-check.sh <empty-output-dir>
RIGHTCLICKENTRIES_ONLY=ScriptTests scripts/vm-check.sh <dir>       # only some tests
RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir>       # the App Store edition
RIGHTCLICKENTRIES_CONFIGURATION=Release scripts/vm-check.sh <dir>  # a Release build, for timings closer to what people get
```

This Mac builds the app and the `RightClickEntriesUITests` bundle. A fresh copy of the VM then:

- installs the app in its `/Applications` and enables the extension;
- creates fixtures in `/Users/Shared/RightClickEntriesFixtures` and mounts a disk image as `/Volumes/FTExternal`;
- puts a script of every type and option (`scripts/vm-fixtures/Scripts`, each putting its arguments on the clipboard) in the edition's Scripts folder, with a folder to run them in at `/Users/Shared/RightClickEntriesScriptsLab`, and starts the app once so its menu lists them;
- restarts Finder with the app quit;
- runs the tests.

The copy is deleted afterwards. The output folder holds `Tests.xcresult`, the exported screenshots and UI trees, and `diagnostics/` (pluginkit state, processes, the clipboard and logs).

`UITests/GradingTests.swift` captures every screen at its default and minimum size, in Light or Dark Mode, and records each main task step by step, for design reviews. It runs only on request (`RIGHTCLICKENTRIES_GRADING=1`, plus `RIGHTCLICKENTRIES_APPEARANCE=dark`). In those runs the app also times its own responses (`App/Measure.swift`, off unless the `RightClickEntries.measure` default is set); the times are in `diagnostics/measure.txt`.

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

Builds are signed as team `KWC2STWM87`: everyday builds (Xcode, `install.sh`) with Apple Development, releases with Developer ID. Because the identity is stable, Full Disk Access and other privacy grants survive rebuilds. The VM test builds stay ad hoc, except the App Store edition's, which its App Group needs signed by the team. The GitHub edition's extension reads the app's settings through a read-only sandbox exception, which Developer ID distribution allows.

## App Store edition

The `AppStore Debug` and `AppStore Release` configurations (scheme `RightClickEntries AppStore`) build the Mac App Store edition from the same code. It's sandboxed with no exceptions (`Entitlements/AppStore-*.entitlements`), and `Edition.isAppStore` switches the differences at run time:

- Files: the app reaches only folders the user picks in an open panel, kept as security-scoped bookmarks (`App/FileAccess.swift`). Setup asks for the home folder; other places are asked for on first use.
- Settings: the menu config and templates live in the App Group `KWC2STWM87.com.sarvagnan.RightClickEntries`, shared with the extension. After the home folder is allowed, the app offers to bring over the GitHub edition's settings (`App/DeveloperIDImport.swift`).
- Scripts run from `~/Library/Application Scripts/com.sarvagnan.RightClickEntries` through `NSUserScriptTask` (`UserScriptRunner`), with the selected paths as arguments. Shell and Python scripts need a `#!` line and execute permission. JavaScript must be saved from Script Editor as a compiled script (`.scpt`): macOS won't open a `.jxa` text file this way, and the output window says so. Automator workflows get the paths as text.
- Left out: the Finder Selection menu and the global shortcuts that read Finder's selection (Apple Events), administrator actions (App Review Guideline 2.4.5(v)), outside compare tools, and Homebrew's 7-Zip (so 7z and password-protected archives).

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
