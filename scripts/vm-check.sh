#!/bin/bash
# Build on this Mac, then run the Finder UI tests in a throwaway clone of the prepared VM
# (scripts/vm-prepare.sh). Nothing is installed or launched on this Mac, and its Finder
# is never touched.
#
#   scripts/vm-check.sh <empty-output-dir>
#   RIGHTCLICKENTRIES_VM=<vm-name> scripts/vm-check.sh <dir>     # default: findertools-ui
#   RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir> # the App Store edition's scripts
#   RIGHTCLICKENTRIES_UPDATE_TEST=1 scripts/vm-check.sh <dir>    # a Sparkle update installs (UpdateTests)
set -euo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 <empty-output-dir>" >&2; exit 2; }
cd "$(dirname "$0")/.."
repo="$PWD"
out="$1"
mkdir -p "$out"
[ -z "$(ls -A "$out")" ] || { echo "$out is not empty" >&2; exit 2; }
out="$(cd "$out" && pwd)"
vm="${RIGHTCLICKENTRIES_VM:-findertools-ui}"
command -v tart >/dev/null || { echo "vm-check needs tart" >&2; exit 2; }
tart get "$vm" >/dev/null 2>&1 || { echo "No VM named $vm; run scripts/vm-prepare.sh first" >&2; exit 2; }

run_id="$(uuidgen | tr 'A-Z' 'a-z' | cut -c1-8)"
run="$(mktemp -d /private/tmp/findertools-vm.XXXXXX)"
# What stays on this Mac: the throwaway update key and the update's staging folder.
private="$(mktemp -d /private/tmp/findertools-vm-private.XXXXXX)"
clone=""
vm_pid=""
cleanup() {
    if [ -n "$clone" ]; then
        tart stop "$clone" >/dev/null 2>&1 || true
        [ -z "$vm_pid" ] || wait "$vm_pid" 2>/dev/null || true
        tart delete "$clone" >/dev/null 2>&1 || true
    fi
    rm -rf "$run" "$private"
    # Again here, in case a build registered its copy and then failed.
    scripts/forget-builds.sh build.noindex || true
}
trap cleanup EXIT

# RIGHTCLICKENTRIES_CONFIGURATION=Release tests a Release build, for timings closer to what people
# get; the default is Debug.
config="${RIGHTCLICKENTRIES_CONFIGURATION:-Debug}"
case "$config" in Debug) derived=build.noindex/vm-derived ;; Release) derived=build.noindex/vm-derived-release ;;
    *) echo "RIGHTCLICKENTRIES_CONFIGURATION must be Debug or Release" >&2; exit 2 ;; esac
scheme=RightClickEntries
signing=(CODE_SIGN_IDENTITY=-)
# RIGHTCLICKENTRIES_EDITION=appstore tests the sandboxed App Store edition. Its App Group needs
# a team signature, so it's signed with Apple Development rather than ad hoc. The script checks run
# by default, because they need a Mac where the home folder hasn't been allowed yet. The others
# allow it first (test01b), in a run of their own:
#   RIGHTCLICKENTRIES_EDITION=appstore RIGHTCLICKENTRIES_ONLY=FinderMenuTests,WindowCloseTests,UpdateTests
edition="${RIGHTCLICKENTRIES_EDITION:-developerid}"
# RIGHTCLICKENTRIES_LISTING=1 takes only the App Store listing's screenshots (UITests/ListingTests.swift).
listing="${RIGHTCLICKENTRIES_LISTING:-0}"
[ "$listing" != 1 ] || RIGHTCLICKENTRIES_ONLY=ListingTests
case "$edition" in
    developerid) ;;
    appstore)
        scheme="RightClickEntries AppStore"; config="AppStore $config"; derived="$derived-appstore"; signing=()
        RIGHTCLICKENTRIES_ONLY="${RIGHTCLICKENTRIES_ONLY:-ScriptTests}" ;;
    *) echo "RIGHTCLICKENTRIES_EDITION must be developerid or appstore" >&2; exit 2 ;;
esac
# Sparkle (Developer ID edition). Its updater starts only with a public EdDSA key, so each run makes
# a throwaway key pair (scripts/vm-fixtures/sparkle-test-key.swift) that never leaves this Mac's
# temporary folder, and points the feed at the VM's loopback address, so the VM never asks GitHub.
# UpdateTests checks the update commands; RIGHTCLICKENTRIES_UPDATE_TEST=1 also builds a newer copy,
# signed with the throwaway key, for the guest to serve, and runs only UpdateTests by default
# (installing the update replaces the app the other tests use).
updates=()
update_test="${RIGHTCLICKENTRIES_UPDATE_TEST:-0}"
if [ "$edition" = developerid ]; then
    keys="$(swift scripts/vm-fixtures/sparkle-test-key.swift)"
    (umask 077 && sed -n 1p <<< "$keys" > "$private/sparkle-test-key")
    updates=(SPARKLE_PUBLIC_ED_KEY="$(sed -n 2p <<< "$keys")" SPARKLE_FEED_URL=http://127.0.0.1:8787/appcast.xml)
    touch "$run/updates-key"
    [ "$update_test" != 1 ] || RIGHTCLICKENTRIES_ONLY="${RIGHTCLICKENTRIES_ONLY:-UpdateTests}"
elif [ "$update_test" = 1 ]; then
    echo "The update test is for the Developer ID edition" >&2; exit 2
fi
echo "Building $scheme ($config)…"
xcodegen generate --quiet
# The netrc provider keeps SwiftPM from looking up github.com credentials in the keychain when it
# downloads Sparkle.
xcodebuild build-for-testing -project RightClickEntries.xcodeproj -scheme "$scheme" -configuration "$config" \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" -packageAuthorizationProvider netrc \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RIGHTCLICKENTRIES_UI_TESTS' \
    "${updates[@]+"${updates[@]}"}" "${signing[@]+"${signing[@]}"}" \
    > "$out/build.log" 2>&1 || { tail -30 "$out/build.log" >&2; exit 1; }
if [ "$update_test" = 1 ]; then
    # The same app with the next build number, on a disk image like a release's, signed for Sparkle
    # with the throwaway key, and a one-item appcast that offers it.
    marketing="$(sed -n 's/^ *MARKETING_VERSION: *//p' project.yml)"
    next=$(( $(sed -n 's/^ *CURRENT_PROJECT_VERSION: *//p' project.yml) + 1 ))
    echo "Building the update ($marketing, build $next)…"
    xcodebuild build -project RightClickEntries.xcodeproj -scheme "$scheme" -configuration "$config" \
        -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived-update" -packageAuthorizationProvider netrc \
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RIGHTCLICKENTRIES_UI_TESTS' CURRENT_PROJECT_VERSION="$next" \
        "${updates[@]}" "${signing[@]+"${signing[@]}"}" \
        > "$out/update-build.log" 2>&1 || { tail -30 "$out/update-build.log" >&2; exit 1; }
    update_app="$derived-update/Build/Products/$config/RightClickEntries.app"
    mkdir "$private/dmg" "$run/update"
    ditto "$update_app" "$private/dmg/RightClickEntries.app"
    ln -s /Applications "$private/dmg/Applications"
    dmg="$run/update/RightClickEntries-$marketing.dmg"
    hdiutil create -quiet -volname "RightClickEntries $marketing" -srcfolder "$private/dmg" -format UDZO -ov "$dmg"
    signature="$("$derived/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" --ed-key-file "$private/sparkle-test-key" -p "$dmg")"
    swift build -q -c release --package-path Packages/RightClickEntriesCore --product make-appcast
    "$(swift build -c release --package-path Packages/RightClickEntriesCore --show-bin-path)/make-appcast" \
        --short-version "$marketing" --version "$next" --allow-loopback-http \
        --minimum-system-version "$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$update_app/Contents/Info.plist")" \
        --url "http://127.0.0.1:8787/$(basename "$dmg")" --length "$(stat -f %z "$dmg")" --ed-signature "$signature" \
        --output "$run/update/appcast.xml"
    echo "$next" > "$run/update-build"
fi
# The builds registered their copies on this Mac; its Finder should only know the installed one.
scripts/forget-builds.sh build.noindex || true
# RIGHTCLICKENTRIES_ONLY=test05_newFileFromTemplate,test90_... runs just those tests (of
# FinderMenuTests); a name starting with a capital, such as ScriptTests or
# ScriptTests/testS04_zsh, is a class or a test in another class.
[ -z "${RIGHTCLICKENTRIES_ONLY:-}" ] || echo "$RIGHTCLICKENTRIES_ONLY" > "$run/only"
# Leave system prompts unanswered in unattended runs that request it.
[ "${RIGHTCLICKENTRIES_NO_SYSTEM_PROMPTS:-0}" != 1 ] || touch "$run/no-system-prompts"
# RIGHTCLICKENTRIES_GRADING=1 runs only the grading captures (UITests/GradingTests.swift);
# RIGHTCLICKENTRIES_APPEARANCE=dark runs in Dark Mode.
[ -z "${RIGHTCLICKENTRIES_GRADING:-}" ] || touch "$run/grading"
# RIGHTCLICKENTRIES_PERF=1 runs only the busy-time scenarios (UITests/PerformanceTests.swift);
# their results are in diagnostics/measure.txt.
[ -z "${RIGHTCLICKENTRIES_PERF:-}" ] || touch "$run/perf"
[ "${RIGHTCLICKENTRIES_APPEARANCE:-light}" != dark ] || touch "$run/dark"
[ "$listing" != 1 ] || touch "$run/listing"
# As a tar: the guest can't read symlinks through the shared folder, and Sparkle.framework's
# Resources, Versions/Current and the rest would be missing there.
tar -C "$derived/Build/Products" -cf "$run/products.tar" .
echo "$config" > "$run/configuration"
echo "$edition" > "$run/edition"

# Two VMs at once (another project's, or a second run) starve each other and make Finder's
# accessibility queries time out; macOS also caps how many VMs can run. Wait for a turn.
running_vms() {
    local listed
    listed="$(tart list --source local --format json | python3 -I -c 'import json, sys; print(" ".join(v["Name"] for v in json.load(sys.stdin) if v["Running"]))')"
    if [ -n "$listed" ]; then echo "$listed"
    elif pgrep -f 'tart.app/Contents/MacOS/tart run' >/dev/null; then echo "(a tart run process)"
    fi
}
while [ -n "$(running_vms)" ]; do
    echo "Waiting for other VMs to finish: $(running_vms)"
    sleep 60
done

echo "Starting a throwaway copy of ${vm}…"
clone="findertools-run-$run_id"
tart clone "$vm" "$clone"
# 2880 × 1800 pixels, a size App Store Connect takes.
[ "$listing" != 1 ] || tart set "$clone" --display 1440x900
developer="$(xcode-select -p)"
tart run --no-graphics --no-audio --no-clipboard --dir="run:$run" --dir="repo:$repo:ro" \
    --dir="xcode:${developer%/Contents/Developer}:ro" "$clone" > "$out/vm.log" 2>&1 &
vm_pid=$!
for ((i = 0; i < 300; i++)); do
    if tart exec "$clone" true >/dev/null 2>&1; then break; fi
    if ! kill -0 "$vm_pid" 2>/dev/null; then cat "$out/vm.log" >&2; exit 1; fi
    sleep 1
done
tart exec "$clone" true

echo "Running the Finder tests in the VM…"
status=0
tart exec "$clone" /bin/bash "/Volumes/My Shared Files/repo/scripts/vm-guest.sh" \
    > "$out/guest.log" 2>&1 || status=$?

[ ! -d "$run/diagnostics" ] || cp -R "$run/diagnostics" "$out/"
if [ -d "$run/Tests.xcresult" ]; then
    ditto "$run/Tests.xcresult" "$out/Tests.xcresult"
    xcrun xcresulttool export attachments --path "$out/Tests.xcresult" \
        --output-path "$out/attachments" >/dev/null 2>&1 || true
fi

grep -E "Test Case .*(passed|failed)|error:|\*\* TEST" "$out/guest.log" || true
if [ "$status" -eq 0 ]; then
    echo "All Finder checks passed. Results: $out"
else
    echo "Finder checks failed (exit $status). Results and logs: $out" >&2
fi
exit "$status"
