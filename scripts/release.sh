#!/bin/bash
# Builds a signed, notarized RightClickEntries-<version>.dmg in build.noindex/release/<version>.
#
#   scripts/release.sh 1.0.0      # sets the version, commits, builds, notarizes, then tags v1.0.0
#   scripts/release.sh --trial    # builds and notarizes the current version; no commit or tag
#
# Needs the "Developer ID Application" certificate for team KWC2STWM87 in the keychain, and a
# notarytool keychain profile (RELEASE_NOTARY_PROFILE, default RightClickEntries-notary):
#   xcrun notarytool store-credentials RightClickEntries-notary --apple-id <Apple ID> --team-id KWC2STWM87
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM=KWC2STWM87
PROFILE=${RELEASE_NOTARY_PROFILE:-RightClickEntries-notary}
APP_NAME=RightClickEntries

case "${1:-}" in
  --trial) version=""; trial=1 ;;
  [0-9]*.[0-9]*.[0-9]*) version=$1; trial=0 ;;
  *) echo "usage: scripts/release.sh <x.y.z> | --trial" >&2; exit 2 ;;
esac

identity=$(security find-identity -v -p codesigning | sed -n "s/.*\"\(Developer ID Application: .* ($TEAM)\)\"/\1/p" | head -1)
[ -n "$identity" ] || { echo "No Developer ID Application certificate for team $TEAM in the keychain" >&2; exit 1; }
xcrun notarytool history --keychain-profile "$PROFILE" > /dev/null \
  || { echo "notarytool profile $PROFILE doesn't work; see the header of this script" >&2; exit 1; }

if [ "$trial" = 0 ]; then
  git diff --quiet && git diff --cached --quiet || { echo "Commit or stash your changes first" >&2; exit 1; }
  ! git rev-parse -q --verify "refs/tags/v$version" > /dev/null || { echo "Tag v$version already exists" >&2; exit 1; }
  # A retry after a failed run reuses the version that run committed.
  if [ "$(sed -n 's/^ *MARKETING_VERSION: *//p' project.yml)" != "$version" ]; then
    build=$(( $(sed -n 's/^ *CURRENT_PROJECT_VERSION: *//p' project.yml) + 1 ))
    sed -i '' -e "s/^\( *MARKETING_VERSION:\).*/\1 $version/" -e "s/^\( *CURRENT_PROJECT_VERSION:\).*/\1 $build/" project.yml
    git commit -q -m "Release $version (build $build)" project.yml
  fi
fi
version=$(sed -n 's/^ *MARKETING_VERSION: *//p' project.yml)
build=$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *//p' project.yml)
out=build.noindex/release/$version
rm -rf "${out:?}"
mkdir -p "$out"
echo "Building $APP_NAME $version ($build), signed by ${identity}…"

xcodegen generate --quiet
xcodebuild archive -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$out/$APP_NAME.xcarchive" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$TEAM" \
  OTHER_CODE_SIGN_FLAGS=--timestamp > "$out/archive.log" 2>&1 \
  || { tail -30 "$out/archive.log" >&2; exit 1; }
app=$out/$APP_NAME.app
ditto "$out/$APP_NAME.xcarchive/Products/Applications/$APP_NAME.app" "$app"

# A release must have the hardened runtime and no debugging entitlement, or notarization refuses it.
codesign --verify --deep --strict --verbose=2 "$app"
# (Each output is saved before it's searched: with pipefail, grep -q stopping early fails the pipe.)
for code in "$app" "$app/Contents/PlugIns/${APP_NAME}Extension.appex"; do
  details=$(codesign -d --verbose=2 "$code" 2>&1)
  entitlements=$(codesign -d --entitlements - "$code" 2>/dev/null || true)
  [[ $details == *"flags="*"(runtime)"* ]] || { echo "No hardened runtime: $code" >&2; exit 1; }
  [[ $details == *"Timestamp="* ]] || { echo "No secure timestamp: $code" >&2; exit 1; }
  [[ $entitlements != *get-task-allow* ]] || { echo "Debug entitlement in $code" >&2; exit 1; }
done

# Submits $1 and waits; prints Apple's log and stops if it isn't accepted.
notarize() {
  local result id status
  result=$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json)
  id=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<< "$result")
  status=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["status"])' <<< "$result")
  echo "Notarization of $(basename "$1"): $status ($id)"
  if [ "$status" != Accepted ]; then
    xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2
    exit 1
  fi
}

echo "Notarizing the app…"
ditto -c -k --keepParent "$app" "$out/$APP_NAME.zip"
notarize "$out/$APP_NAME.zip"
rm "$out/$APP_NAME.zip"
xcrun stapler staple -q "$app"

echo "Making the disk image…"
dmg=$out/$APP_NAME-$version.dmg
stage=$out/dmg
mkdir "$stage"
ditto "$app" "$stage/$APP_NAME.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "$APP_NAME $version" -srcfolder "$stage" -format UDZO -ov "$dmg"
rm -rf "$stage"
codesign --sign "$identity" --timestamp "$dmg"
notarize "$dmg"
xcrun stapler staple -q "$dmg"

# Gatekeeper's own verdict, as a downloaded copy would get it.
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

# Published beside the disk image; `shasum -a 256 -c` checks a download against it.
(cd "$out" && shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256")

if [ "$trial" = 0 ]; then
  git tag -a "v$version" -m "$APP_NAME $version (build $build)"
  echo "Tagged v$version."
fi
echo "Done: $dmg"
