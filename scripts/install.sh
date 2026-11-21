#!/bin/bash
# Build, install to /Applications, and make sure that copy is the only one macOS loads.
# Stray copies in DerivedData otherwise make pluginkit pick the wrong extension.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_ID=local.findertools.FinderTools
EXT_ID=$APP_ID.Extension
BUILT=build/DerivedData/Build/Products/Debug/RightClickTools.app
INSTALLED=/Applications/RightClickTools.app
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

xcodegen generate --quiet
xcodebuild -project FinderTools.xcodeproj -scheme FinderTools -configuration Debug \
  -derivedDataPath build/DerivedData build -quiet

# Quit the running host so the new build launches on the next click.
osascript -e "tell application id \"$APP_ID\" to quit" 2>/dev/null || true

rm -rf "$INSTALLED"
ditto "$BUILT" "$INSTALLED"

# The app was called FinderTools.app before; remove that copy so only one is registered.
OLD=/Applications/FinderTools.app
if [ -d "$OLD" ]; then
  pluginkit -r "$OLD/Contents/PlugIns/FinderToolsExtension.appex" 2>/dev/null || true
  "$LSREGISTER" -u "$OLD" 2>/dev/null || true
  rm -rf "$OLD"
fi

# Forget the build-folder copy; register and enable the installed one.
"$LSREGISTER" -u "$BUILT" 2>/dev/null || true
pluginkit -r "$BUILT/Contents/PlugIns/FinderToolsExtension.appex" 2>/dev/null || true
"$LSREGISTER" -f "$INSTALLED"
pluginkit -a "$INSTALLED/Contents/PlugIns/FinderToolsExtension.appex"
pluginkit -e use -i "$EXT_ID"
# Pick up the app's Services now rather than at the next login.
/System/Library/CoreServices/pbs -update || true

# Finder only picks up a changed extension binary after it restarts.
killall Finder

echo
pluginkit -mAvvv -i "$EXT_ID"
