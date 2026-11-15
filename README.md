# Finder Tools

A native macOS app that adds file tools to Finder's right-click menu and toolbar, built for personal use. The full plan is in [docs/plan.html](docs/plan.html).

## Layout

- `App/`: the menu bar host app. It isn't sandboxed and does all the work.
- `Extension/`: the Finder Sync extension. It's sandboxed, only builds menus and forwards clicks over `findertools://`.
- `Packages/FinderToolsCore/`: the shared models and engines, with no UI.
- `project.yml`: the XcodeGen spec. `FinderTools.xcodeproj` and the Info.plists are generated from it and not committed.

## What's in the menu

| Item | Appears for |
|---|---|
| Copy Path ▸ POSIX, shell-escaped, quoted, `~`, file URL, HFS, Windows, file name, SMB URL | everything |
| New File ▸ one entry per file in the Templates folder | items, empty space, toolbar |
| Make Symlink | a selection |
| Open in Terminal (pick the terminal in Settings) | everything |
| Open With ▸ editors installed on this Mac | a selection |
| Toggle Flag ▸ Hidden, Extension Hidden, Locked, Excluded from Time Machine | a selection |
| Checksums… | files only |
| Delete Permanently… (hold Option to skip the confirmation) | a selection |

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
