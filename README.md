# Finder Tools

A native macOS app that adds file tools to Finder's right-click menu and toolbar, built for personal use. The full plan is in [docs/plan.html](docs/plan.html).

## Layout

- `App/`: the menu bar host app. It isn't sandboxed and does all the work.
- `Extension/`: the Finder Sync extension. It's sandboxed, only builds menus and forwards clicks over `findertools://`.
- `Packages/FinderToolsCore/`: the shared models and engines, with no UI.
- `project.yml`: the XcodeGen spec. `FinderTools.xcodeproj` and the Info.plists are generated from it and not committed.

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

```sh
cd Packages/FinderToolsCore && swift test
```

## Signing

The app is ad-hoc signed (`CODE_SIGN_IDENTITY = "-"`) until an Apple Development identity is set up. So Full Disk Access and other privacy grants reset on every rebuild, and there's no App Group yet, because that needs a Team ID.
