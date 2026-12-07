#!/bin/bash
# Build, install to /Applications, and make sure that copy is the only one macOS loads.
# Stray copies in DerivedData otherwise make pluginkit pick the wrong extension.
#
#   scripts/install.sh                                           # a Debug build of the working tree
#   scripts/install.sh --app-store                               # the same, as the sandboxed App Store edition
#   scripts/install.sh build.noindex/release/1.0.0/RightClickEntries.app  # an already built app, such as a release
#
# The two editions keep their menu and templates in different places: the Developer ID edition in
# ~/Library/Application Support/RightClickEntries, the App Store edition in its App Group container.
# Once the home folder is allowed, the App Store edition offers to bring the Developer ID settings over.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_ID=com.sarvagnan.RightClickEntries
EXT_ID=$APP_ID.Extension
INSTALLED=/Applications/RightClickEntries.app
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

SCHEME=RightClickEntries
CONFIG=Debug
if [ "${1:-}" = --app-store ]; then
  SCHEME="RightClickEntries AppStore"
  CONFIG="AppStore Debug"
  shift
  [ $# -eq 0 ] || { echo "--app-store builds the working tree; don't pass an app as well" >&2; exit 1; }
fi

if [ $# -gt 0 ]; then
  BUILT=${1%/}
  [ -d "$BUILT/Contents/PlugIns/RightClickEntriesExtension.appex" ] || { echo "Not a RightClickEntries app: $BUILT" >&2; exit 1; }
else
  derived=build.noindex/DerivedData
  BUILT=$derived/Build/Products/$CONFIG/RightClickEntries.app
  xcodegen generate --quiet
  # netrc: SwiftPM otherwise looks up github.com credentials in the keychain to download Sparkle.
  xcodebuild -project RightClickEntries.xcodeproj -scheme "$SCHEME" -configuration "$CONFIG" \
    -derivedDataPath "$derived" -packageAuthorizationProvider netrc build -quiet
fi

# Quit the running host so the new build launches on the next click. Before the bundle ID
# became com.sarvagnan.RightClickEntries, the same app was local.rightclickentries.RightClickEntries.
for id in "$APP_ID" local.rightclickentries.RightClickEntries; do
  osascript -e "tell application id \"$id\" to quit" 2>/dev/null || true
done

rm -rf "$INSTALLED"
ditto "$BUILT" "$INSTALLED"

# The app was called FinderTools.app, then RightClickTools.app and Clickwright.app; remove
# those copies so their extensions don't add a second set of items to Finder's menu. The new
# app moves their settings and files across on first launch.
for old in FinderTools:local.findertools.FinderTools RightClickTools:local.rightclicktools.RightClickTools Clickwright:local.clickwright.Clickwright; do
  name=${old%%:*}
  OLD=/Applications/$name.app
  [ -d "$OLD" ] || continue
  osascript -e "tell application id \"${old#*:}\" to quit" 2>/dev/null || true
  pluginkit -r "$OLD/Contents/PlugIns/${name}Extension.appex" 2>/dev/null || true
  "$LSREGISTER" -u "$OLD" 2>/dev/null || true
  rm -rf "$OLD"
done

# Unregister every other copy of the extension, under this ID or an earlier one, wherever
# macOS found it (build folders, VM test products); otherwise Finder can show two sets of items.
# An earlier ID is unregistered even at the installed path, which the new build has replaced.
for id in "$EXT_ID" local.rightclickentries.RightClickEntries.Extension local.clickwright.Clickwright.Extension \
          local.rightclicktools.RightClickTools.Extension local.findertools.FinderTools.Extension; do
  pluginkit -mAvvv -i "$id" 2>/dev/null | sed -n 's/^[[:space:]]*Path = //p' | while IFS= read -r ext; do
    if [ "$id" = "$EXT_ID" ]; then case "$ext" in "$INSTALLED"/*) continue ;; esac; fi
    pluginkit -r "$ext" 2>/dev/null || true
    case "$ext" in "$INSTALLED"/*) ;; *) "$LSREGISTER" -u "${ext%/Contents/PlugIns/*}" 2>/dev/null || true ;; esac
  done
done

# Forget the build-folder copy; register and enable the installed one.
"$LSREGISTER" -u "$BUILT" 2>/dev/null || true
pluginkit -r "$BUILT/Contents/PlugIns/RightClickEntriesExtension.appex" 2>/dev/null || true
"$LSREGISTER" -f "$INSTALLED"
pluginkit -a "$INSTALLED/Contents/PlugIns/RightClickEntriesExtension.appex"
pluginkit -e use -i "$EXT_ID"
# Pick up the app's Services now rather than at the next login.
/System/Library/CoreServices/pbs -update || true

# Finder only picks up a changed extension binary after it restarts.
killall Finder

echo
pluginkit -mAvvv -i "$EXT_ID"
