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

`UITests/UpdateTests.swift` checks the update commands: `testU01` runs in both editions (the App Store edition needs `RIGHTCLICKENTRIES_EDITION=appstore RIGHTCLICKENTRIES_ONLY=UpdateTests`, since it runs only ScriptTests by default). Every GitHub-edition VM build gets a throwaway Sparkle key pair and a feed at `http://127.0.0.1:8787`, so the VM never contacts GitHub. `RIGHTCLICKENTRIES_UPDATE_TEST=1 scripts/vm-check.sh <dir>` also builds the next build number as a signed update and runs `testU02`: Sparkle finds it, installs it and relaunches, and Finder's menu still works with the new extension.

`UITests/ListingTests.swift` takes the App Store listing's screenshots at 2880 × 1800, using a sample folder and scripts: `RIGHTCLICKENTRIES_LISTING=1 RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir>`. They're in the results' `attachments` folder; don't commit them.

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
- **Pull requests** (`.github/workflows/checks.yml`): GitHub runs lint, the package tests and `scripts/build-check.sh` on its `xcode-27` Mac, unsigned and with no secrets. It doesn't run the Finder tests; run `scripts/vm-check.sh` for those. Update the Xcode and XcodeGen versions there when this Mac's change.

## Signing

Builds are signed as team `KWC2STWM87`: everyday builds (Xcode, `install.sh`) with Apple Development, releases with Developer ID. Because the identity is stable, Full Disk Access and other privacy grants survive rebuilds. The VM test builds stay ad hoc, except the App Store edition's, which its App Group needs signed by the team. The GitHub edition's extension reads the app's settings through a read-only sandbox exception, which Developer ID distribution allows.

## App Store edition

The `AppStore Debug` and `AppStore Release` configurations (scheme `RightClickEntries AppStore`) build the Mac App Store edition from the same code. It's sandboxed with no exceptions (`Entitlements/AppStore-*.entitlements`), and `Edition.isAppStore` switches the differences at run time:

- Files: the app reaches only folders the user picks in an open panel, kept as security-scoped bookmarks (`App/FileAccess.swift`). Setup asks for the home folder; other places are asked for on first use.
- Settings: the menu config and templates live in the App Group `KWC2STWM87.com.sarvagnan.RightClickEntries`, shared with the extension. After the home folder is allowed, the app offers to bring over the GitHub edition's settings (`App/DeveloperIDImport.swift`).
- Scripts run from `~/Library/Application Scripts/com.sarvagnan.RightClickEntries` through `NSUserScriptTask` (`UserScriptRunner`), with the selected paths as arguments. Shell and Python scripts need a `#!` line and execute permission. JavaScript must be saved from Script Editor as a compiled script (`.scpt`): macOS won't open a `.jxa` text file this way, and the output window says so. Automator workflows get the paths as text.
- Left out: the Finder Selection menu and the global shortcuts that read Finder's selection (Apple Events), administrator actions (App Review Guideline 2.4.5(v)), outside compare tools, and Homebrew's 7-Zip (so 7z and password-protected archives).

### Submitting to the App Store

`AppStore Release` uses automatic signing, so Xcode registers the App IDs, makes the provisioning profiles and signs for the store with Apple's cloud-managed distribution certificate. The App Group's team-ID form needs no registration on macOS. Every other configuration stays manually signed.

What App Store Connect asks of the build is already in it, and `scripts/edition-build-phase.sh` fails any App Store build that lacks it:

- privacy manifests for the app and the extension (`App/PrivacyInfo.xcprivacy`, `Extension/PrivacyInfo.xcprivacy`): no tracking, no collected data, and the reasons for the file-timestamp, boot-time and `UserDefaults` APIs;
- the category (`LSApplicationCategoryType`, Utilities);
- `ITSAppUsesNonExemptEncryption` = `false` (the app uses only the system's HTTPS), so uploads skip the export-compliance question.

To submit:

1. Xcode ▸ Settings ▸ Accounts: sign in with the team's Apple ID.
2. In [App Store Connect](https://appstoreconnect.apple.com), create the app with bundle ID `com.sarvagnan.RightClickEntries` (it appears in the list once Xcode has registered it, or register it under Certificates, Identifiers & Profiles first). Fill in the listing, screenshots, privacy answers ("Data Not Collected"), pricing and age rating.
3. Run `xcodegen generate`, open `RightClickEntries.xcodeproj`, pick the `RightClickEntries AppStore` scheme and choose Product ▸ Archive (it archives `AppStore Release`).
4. In the Organizer, choose Distribute App ▸ App Store Connect ▸ Distribute. Xcode validates, signs and uploads it.
5. Once the build has processed, add it to the version in App Store Connect, write the review notes (what the Finder extension does and how to turn it on in System Settings) and submit for review.

The version and build number come from `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`, shared with the GitHub edition. Each upload needs a build number App Store Connect hasn't seen.

## Updates

The GitHub edition updates itself with [Sparkle](https://sparkle-project.org) 2, added with SwiftPM in `project.yml`. The App Store edition must not contain it, so:

- the Sparkle code compiles only under `RCE_SPARKLE`, set in the `Debug` and `Release` configurations;
- the AppStore configurations link with `-Wl,-dead_strip_dylibs`;
- `scripts/edition-build-phase.sh`, the app's last build phase, deletes `Sparkle.framework` and the `SU…` Info.plist keys from App Store builds and fails the build if any trace is left. In GitHub builds it removes Sparkle's XPC services (the app isn't sandboxed) and signs Sparkle's helpers with the app's identity, which notarization needs.

The feed is `https://github.com/sarvagnan/RightClickEntries/releases/latest/download/appcast.xml`: each release attaches its own `appcast.xml`, and `releases/latest` points at the newest one that isn't a pre-release. Updates must be signed with the EdDSA key whose public half is `SPARKLE_PUBLIC_ED_KEY` in `project.yml`; while that's empty, the app has no updater, menu item or setting. System profiling is off.

While Sparkle's windows are up, the app stays a regular app (`WindowManager.keepRegular`), as it does for its own windows. On the first launch of a new build, `ExtensionRefresher` re-registers its extension with pluginkit and stops extension processes left from the old build, so Finder starts the new one; it never restarts Finder.

All the scripts pass `-packageAuthorizationProvider netrc` to xcodebuild, so fetching packages never asks the login keychain for GitHub credentials.

### Setting up the update key (once)

```sh
scripts/build-check.sh dev    # any build fetches Sparkle and its tools
build.noindex/check-derived-dev/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys
```

`generate_keys` saves the private key in your login keychain and prints the public key. Put that in `SPARKLE_PUBLIC_ED_KEY` in `project.yml` and commit. Back up the private key (`generate_keys -x <file>`) somewhere safe: without it, no future update can be signed for apps already out there.

## Releasing

```sh
scripts/release.sh 1.0.0      # sets the version, commits, builds, notarizes, tags v1.0.0
scripts/release.sh --trial    # the same for the current version, without a commit or tag
```

A trial writes to `build.noindex/release/<version>-trial`, so it never replaces the shipped release's stapled app, archive and dSYMs in `build.noindex/release/<version>`.

It archives a Release build signed with Developer ID (hardened runtime, secure timestamp), checks the signatures, notarizes and staples the app, then builds `build.noindex/release/<version>/RightClickEntries-<version>.dmg` (the app and an Applications link), signs, notarizes and staples that, and asks Gatekeeper (`spctl`) to assess both. It needs the Developer ID Application certificate in the keychain and a notarytool profile:

```sh
xcrun notarytool store-credentials RightClickEntries-notary --apple-id <Apple ID> --team-id KWC2STWM87
```

It refuses to start if `SPARKLE_PUBLIC_ED_KEY` is empty or doesn't match the key in your keychain, and checks the built app's key, feed and helper signatures. After stapling, it signs the disk image for Sparkle (`sign_update`) and writes `appcast.xml` for this version; `--notes notes.md` (or `.html`, `.txt`) adds release notes to it. It also writes the disk image's SHA-256 to `RightClickEntries-<version>.dmg.sha256`. Each `--delta-from <old>.app` (a previous release's app; repeatable) adds a signed Sparkle binary delta, `RightClickEntries<build>-<old build>.delta`, that the appcast offers to that build. The script checks these before it builds: no two may be the same build, nor the build being released.

To publish, push the tag and attach the disk image, its `.sha256`, `appcast.xml` and any `.delta` files to a GitHub release (the appcast points at the deltas there). Don't mark it as a pre-release: the update feed reads `releases/latest`.

```sh
v=1.0.0; d=build.noindex/release/$v
git push origin main "v$v"
gh release create "v$v" --verify-tag --title "RightClickEntries $v" --notes-file <notes.md> \
  "$d/RightClickEntries-$v.dmg" "$d/RightClickEntries-$v.dmg.sha256" "$d/appcast.xml" \
  $(find "$d" -maxdepth 1 -name '*.delta')
```
