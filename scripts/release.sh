#!/bin/bash
# Builds a signed, notarized RightClickEntries-<version>.dmg in build.noindex/release/<version> (with
# --trial, build.noindex/release/<version>-trial), and the Sparkle appcast.xml that offers it as an update.
#
#   scripts/release.sh 1.0.0 [--notes notes.md] [--delta-from old.app]...   # sets the version, commits, builds, notarizes, tags v1.0.0
#   scripts/release.sh --trial [--notes notes.md] [--delta-from old.app]... # builds and notarizes the current version; no commit or tag
#
# --notes adds release notes to the appcast, which Sparkle shows above its Install button: Markdown
# (.md), HTML (.html) or plain text.
# --delta-from (repeatable) generates and signs a Sparkle binary delta from a previous release's
# .app bundle and adds it to the appcast's <sparkle:deltas>.
#
# Needs the "Developer ID Application" certificate for team KWC2STWM87 in the keychain, and a
# notarytool keychain profile (RELEASE_NOTARY_PROFILE, default RightClickEntries-notary):
#   xcrun notarytool store-credentials RightClickEntries-notary --apple-id <Apple ID> --team-id KWC2STWM87
#
# And Sparkle's EdDSA key pair: the private key in the login keychain, where Sparkle's generate_keys
# puts it, and the public key in project.yml (SPARKLE_PUBLIC_ED_KEY). The script refuses to run if
# that setting is empty or doesn't match the keychain's key, which would ship an app that rejects
# every later update.
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM=KWC2STWM87
PROFILE=${RELEASE_NOTARY_PROFILE:-RightClickEntries-notary}
APP_NAME=RightClickEntries

usage() { echo "usage: scripts/release.sh <x.y.z> | --trial [--notes <file>] [--delta-from <old.app>]..." >&2; exit 2; }
case "${1:-}" in
  --trial) version=""; trial=1 ;;
  [0-9]*.[0-9]*.[0-9]*) version=$1; trial=0 ;;
  *) usage ;;
esac
shift
notes=""
delta_froms=()
while [ $# -gt 0 ]; do
  case "$1" in
    --notes)
      [ $# -ge 2 ] && [ -f "$2" ] || { echo "--notes needs a readable file" >&2; exit 2; }
      notes=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
      shift 2 ;;
    --delta-from)
      [ $# -ge 2 ] && [ -d "$2" ] && [ -f "$2/Contents/Info.plist" ] \
        || { echo "--delta-from needs an existing .app bundle" >&2; exit 2; }
      delta_froms+=("$(cd "$(dirname "$2")" && pwd)/$(basename "$2")")
      shift 2 ;;
    *) usage ;;
  esac
done

# The build this run makes: a new version gets the next build number, and a retry after a failed
# run reuses the version (and build) that run committed.
current_version=$(sed -n 's/^ *MARKETING_VERSION: *//p' project.yml)
current_build=$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *//p' project.yml)
[ "$trial" = 0 ] || version=$current_version
if [ "$version" = "$current_version" ]; then build=$current_build; else build=$((current_build + 1)); fi

# Each --delta-from must be an earlier build, and a different one each time. Checked before
# anything is committed, archived or notarized.
delta_builds=()
for old_app in ${delta_froms[@]+"${delta_froms[@]}"}; do
  old_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$old_app/Contents/Info.plist" 2>/dev/null || true)
  [ -n "$old_build" ] || { echo "No CFBundleVersion in $old_app" >&2; exit 2; }
  [ "$old_build" != "$build" ] || { echo "--delta-from $old_app has the same build ($build) as this release" >&2; exit 2; }
  for seen in ${delta_builds[@]+"${delta_builds[@]}"}; do
    [ "$seen" != "$old_build" ] || { echo "Duplicate --delta-from build ($old_build): $old_app" >&2; exit 2; }
  done
  delta_builds+=("$old_build")
done

# Sparkle's public EdDSA key, from project.yml. Without it the app has no updater, and users of
# this release would never be offered the next one.
public_key=$(sed -n 's/^ *SPARKLE_PUBLIC_ED_KEY: *//p' project.yml | tr -d '"' | head -1)
[ -n "$public_key" ] || { echo "SPARKLE_PUBLIC_ED_KEY is empty in project.yml. Generate the key pair once with Sparkle's generate_keys and paste the public key there; see Releasing in docs/DEVELOPMENT.md." >&2; exit 1; }

identity=$(security find-identity -v -p codesigning | sed -n "s/.*\"\(Developer ID Application: .* ($TEAM)\)\"/\1/p" | head -1)
[ -n "$identity" ] || { echo "No Developer ID Application certificate for team $TEAM in the keychain" >&2; exit 1; }
xcrun notarytool history --keychain-profile "$PROFILE" > /dev/null \
  || { echo "notarytool profile $PROFILE doesn't work; see the header of this script" >&2; exit 1; }

xcodegen generate --quiet
# Package resolution downloads Sparkle, with its sign_update and generate_keys tools. The netrc
# provider keeps SwiftPM from looking up github.com credentials in the keychain.
derived=build.noindex/release-derived
# Xcode registers the archived app with macOS; this Mac's Finder should only know the installed copy.
trap 'scripts/forget-builds.sh build.noindex || true' EXIT
xcodebuild -resolvePackageDependencies -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" \
  -derivedDataPath "$derived" -packageAuthorizationProvider netrc > "$derived.log" 2>&1 \
  || { tail -30 "$derived.log" >&2; exit 1; }
sparkle_bin=$derived/SourcePackages/artifacts/sparkle/Sparkle/bin
for tool in sign_update generate_keys; do
  [ -x "$sparkle_bin/$tool" ] || { echo "Sparkle's $tool isn't at $sparkle_bin/$tool; did package resolution fail? See $derived.log" >&2; exit 1; }
done
if [ "${#delta_froms[@]}" -gt 0 ]; then
  [ -x "$sparkle_bin/BinaryDelta" ] || { echo "Sparkle's BinaryDelta isn't at $sparkle_bin/BinaryDelta; did package resolution fail? See $derived.log" >&2; exit 1; }
fi
# generate_keys -p only prints the public half of the key in the login keychain (macOS may ask to
# let it read the keychain item).
keychain_key=$("$sparkle_bin/generate_keys" -p 2>/dev/null | tail -1 | tr -d '[:space:]') || keychain_key=""
[ -n "$keychain_key" ] || { echo "No Sparkle EdDSA key in the login keychain; run $sparkle_bin/generate_keys once" >&2; exit 1; }
[ "$keychain_key" = "$public_key" ] || { echo "SPARKLE_PUBLIC_ED_KEY in project.yml ($public_key) isn't the keychain's public key ($keychain_key)" >&2; exit 1; }

if [ "$trial" = 0 ]; then
  git diff --quiet && git diff --cached --quiet || { echo "Commit or stash your changes first" >&2; exit 1; }
  ! git rev-parse -q --verify "refs/tags/v$version" > /dev/null || { echo "Tag v$version already exists" >&2; exit 1; }
  if [ "$version" != "$current_version" ]; then
    sed -i '' -e "s/^\( *MARKETING_VERSION:\).*/\1 $version/" -e "s/^\( *CURRENT_PROJECT_VERSION:\).*/\1 $build/" project.yml
    git commit -q -m "Release $version (build $build)" project.yml
  fi
fi
# A trial builds the version already released, so it gets a folder of its own: the shipped
# release's stapled app, archive and dSYMs in build.noindex/release/<version> stay.
if [ "$trial" = 1 ]; then out=build.noindex/release/$version-trial; else out=build.noindex/release/$version; fi
rm -rf "${out:?}"
mkdir -p "$out"
echo "Building $APP_NAME $version ($build), signed by ${identity}…"

xcodegen generate --quiet
xcodebuild archive -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$out/$APP_NAME.xcarchive" \
  -derivedDataPath "$derived" -packageAuthorizationProvider netrc \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$TEAM" \
  OTHER_CODE_SIGN_FLAGS=--timestamp > "$out/archive.log" 2>&1 \
  || { tail -30 "$out/archive.log" >&2; exit 1; }
app=$out/$APP_NAME.app
ditto "$out/$APP_NAME.xcarchive/Products/Applications/$APP_NAME.app" "$app"

# The built app must carry the same key, and the published feed.
info=$app/Contents/Info.plist
built_key=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$info" 2>/dev/null || true)
[ "$built_key" = "$keychain_key" ] || { echo "The built app's SUPublicEDKey ($built_key) isn't the keychain's public key ($keychain_key)" >&2; exit 1; }
feed=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$info")
[ "$feed" = "https://github.com/sarvagnan/$APP_NAME/releases/latest/download/appcast.xml" ] || { echo "Unexpected SUFeedURL in the built app: $feed" >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c "Print :SUEnableSystemProfiling" "$info")" = false ] || { echo "SUEnableSystemProfiling must be false" >&2; exit 1; }

# A release must have the hardened runtime and no debugging entitlement, or notarization refuses it.
codesign --verify --deep --strict --verbose=2 "$app"
# (Each output is saved before it's searched: with pipefail, grep -q stopping early fails the pipe.)
# Sparkle's helpers come ad hoc signed; scripts/edition-build-phase.sh signs them with this identity.
sparkle=$app/Contents/Frameworks/Sparkle.framework
[ ! -e "$sparkle/Versions/B/XPCServices" ] || { echo "Sparkle's XPC services should have been removed: $sparkle" >&2; exit 1; }
for code in "$app" "$app/Contents/PlugIns/${APP_NAME}Extension.appex" \
            "$sparkle" "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app"; do
  details=$(codesign -d --verbose=2 "$code" 2>&1)
  entitlements=$(codesign -d --entitlements - "$code" 2>/dev/null || true)
  [[ $details == *"flags="*"(runtime)"* ]] || { echo "No hardened runtime: $code" >&2; exit 1; }
  [[ $details == *"Timestamp="* ]] || { echo "No secure timestamp: $code" >&2; exit 1; }
  [[ $entitlements != *get-task-allow* ]] || { echo "Debug entitlement in $code" >&2; exit 1; }
  [[ $details == *"Authority=$identity"* ]] || { echo "Not signed by $identity: $code" >&2; exit 1; }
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
hdiutil create -quiet -volname "$APP_NAME $version" -srcfolder "$stage" -format ULMO -ov "$dmg"
rm -rf "$stage"
codesign --sign "$identity" --timestamp "$dmg"
notarize "$dmg"
xcrun stapler staple -q "$dmg"

# Gatekeeper's own verdict, as a downloaded copy would get it.
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

# Published beside the disk image; `shasum -a 256 -c` checks a download against it.
(cd "$out" && shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256")

# The appcast: one item, for this release, signed with the private key in the login keychain
# (after stapling, which changes the disk image). Attached to the GitHub release, it's what the
# app's feed URL (…/releases/latest/download/appcast.xml) serves.
echo "Signing the disk image for Sparkle and writing the appcast…"
signature=$("$sparkle_bin/sign_update" -p "$dmg")
"$sparkle_bin/sign_update" --verify "$dmg" "$signature" > /dev/null \
  || { echo "sign_update couldn't verify its own signature of $dmg" >&2; exit 1; }
swift build -q -c release --package-path Packages/RightClickEntriesCore --product make-appcast
make_appcast=$(swift build -c release --package-path Packages/RightClickEntriesCore --show-bin-path)/make-appcast
appcast_args=(--short-version "$version" --version "$build"
  --minimum-system-version "$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$info")"
  --url "https://github.com/sarvagnan/$APP_NAME/releases/download/v$version/$(basename "$dmg")"
  --length "$(stat -f %z "$dmg")" --ed-signature "$signature" --output "$out/appcast.xml")
[ -z "$notes" ] || appcast_args+=(--notes "$notes")
delta_files=()
if [ "${#delta_froms[@]}" -gt 0 ]; then
  echo "Generating and signing Sparkle binary deltas…"
  for i in "${!delta_froms[@]}"; do
    old_app=${delta_froms[$i]}
    old_build=${delta_builds[$i]}
    delta_name="${APP_NAME}${build}-${old_build}.delta"
    delta_path="$out/$delta_name"
    "$sparkle_bin/BinaryDelta" create --version 4 --compression lzma "$old_app" "$app" "$delta_path"
    delta_sig=$("$sparkle_bin/sign_update" -p "$delta_path")
    "$sparkle_bin/sign_update" --verify "$delta_path" "$delta_sig" > /dev/null \
      || { echo "sign_update couldn't verify its own signature of $delta_path" >&2; exit 1; }
    delta_spec="${old_build},https://github.com/sarvagnan/$APP_NAME/releases/download/v$version/$delta_name,$(stat -f %z "$delta_path"),$delta_sig"
    old_sparkle_bin="$old_app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
    if [ -f "$old_sparkle_bin" ]; then
      delta_spec+=",$(stat -f %z "$old_sparkle_bin")"
    fi
    appcast_args+=(--delta "$delta_spec")
    delta_files+=("$delta_path")
  done
fi
"$make_appcast" "${appcast_args[@]}"

if [ "$trial" = 0 ]; then
  git tag -a "v$version" -m "$APP_NAME $version (build $build)"
  echo "Tagged v$version."
fi
if [ "${#delta_files[@]}" -gt 0 ]; then
  echo "Done: $dmg, $dmg.sha256, $out/appcast.xml and ${#delta_files[@]} delta(s): ${delta_files[*]}"
else
  echo "Done: $dmg, $dmg.sha256 and $out/appcast.xml"
fi
