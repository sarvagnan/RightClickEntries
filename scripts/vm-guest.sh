#!/bin/bash
# Runs inside a fresh Tart clone only (started by scripts/vm-check.sh). Installs the app,
# enables the extension, sets up fixtures and runs the Finder UI tests.
set -euo pipefail
shared='/Volumes/My Shared Files'
[ -d "$shared/run/products" ] || { echo 'Run this only through scripts/vm-check.sh' >&2; exit 2; }
run=/private/tmp/findertools-run
app_id=com.sarvagnan.RightClickEntries
ext_id=$app_id.Extension
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
s() { echo admin | sudo -S -p "" "$@"; }

rm -rf "$run"
mkdir -p "$run" "$shared/run/diagnostics"
ditto "$shared/run/products" "$run/products"
config="$(cat "$shared/run/configuration" 2>/dev/null || echo Debug)"

finish() {
    local diag="$shared/run/diagnostics"
    pluginkit -mAvvv -p com.apple.FinderSync > "$diag/pluginkit.txt" 2>&1 || true
    pgrep -lf RightClickEntries > "$diag/processes.txt" 2>&1 || true
    ls -la /Users/Shared/RightClickEntriesFixtures > "$diag/fixtures.txt" 2>&1 || true
    ls -laR ~/Library/Application\ Support/RightClickEntries > "$diag/support-folder.txt" 2>&1 || true
    cp -f ~/Library/Application\ Support/RightClickEntries/*.json "$diag/" 2>/dev/null || true
    pbpaste > "$diag/clipboard.txt" 2>&1 || true
    log show --last 15m --info --debug --style compact \
        --predicate 'subsystem BEGINSWITH "com.sarvagnan.RightClickEntries" OR process BEGINSWITH "RightClickEntries" OR process == "pkd"' \
        > "$diag/log.txt" 2>&1 || true
    log show --last 120m --style compact --predicate 'subsystem == "com.sarvagnan.RightClickEntries" AND category == "measure"' \
        > "$diag/measure.txt" 2>&1 || true
    cp -f ~/Library/Logs/DiagnosticReports/*RightClickEntries* ~/Library/Logs/DiagnosticReports/Finder* "$diag/" 2>/dev/null || true
    [ ! -d "$run/Tests.xcresult" ] || ditto "$run/Tests.xcresult" "$shared/run/Tests.xcresult"
}
trap finish EXIT

# Install the app the same way scripts/install.sh does on a real Mac.
s rm -rf /Applications/RightClickEntries.app
s ditto "$run/products/$config/RightClickEntries.app" /Applications/RightClickEntries.app
"$lsregister" -f /Applications/RightClickEntries.app
# Right after boot the plug-in daemon can drop registrations, so retry until it's enabled.
enabled=""
for ((i = 0; i < 30; i++)); do
    pluginkit -a /Applications/RightClickEntries.app/Contents/PlugIns/RightClickEntriesExtension.appex || true
    pluginkit -e use -i "$ext_id" || true
    if pluginkit -m -i "$ext_id" | grep -q '^+'; then enabled=1; break; fi
    sleep 2
done
[ -n "$enabled" ] || { echo 'The extension never registered with pluginkit' >&2; exit 1; }
echo "Extension registered and enabled after $((i + 1)) attempt(s)"
# Pick up the app's NSServices now rather than at the next login.
/System/Library/CoreServices/pbs -update || true

# Fixtures: a local folder and a mounted volume standing in for an external drive.
fixtures=/Users/Shared/RightClickEntriesFixtures
rm -rf "$fixtures"
mkdir -p "$fixtures/Folder"
echo a > "$fixtures/alpha.txt"
echo b > "$fixtures/café with space.txt"
printf abc > "$fixtures/abc.txt"
for name in ren-a ren-b dates perms zip-me copy-me; do echo "$name" > "$fixtures/$name.txt"; done
chmod 644 "$fixtures/perms.txt"
mkdir -p "$fixtures/Dest" "$fixtures/SyncPair/SyncL" "$fixtures/SyncPair/SyncR"
echo same > "$fixtures/SyncPair/SyncL/a.txt"; cp -p "$fixtures/SyncPair/SyncL/a.txt" "$fixtures/SyncPair/SyncR/a.txt"
echo left > "$fixtures/SyncPair/SyncL/only-left.txt"
echo acl > "$fixtures/acl.txt"
echo root > "$fixtures/root-owned.txt"
s chown root:wheel "$fixtures/root-owned.txt"
s chmod 644 "$fixtures/root-owned.txt"
mkdir -p "$fixtures/Roomy"
echo x > "$fixtures/Roomy/x.txt"
head -c 300000 /dev/zero > "$fixtures/Roomy/big.bin"
hdiutil create -quiet -size 20m -fs APFS -volname FTExternal "$run/external.dmg"
hdiutil attach -quiet "$run/external.dmg"
echo e > /Volumes/FTExternal/external.txt
if [ -f "$shared/run/grading" ]; then
    # A file big enough that its checksums arrive late, and keyboard navigation for the walks.
    mkdir -p "$fixtures/Big"
    head -c 800000000 /dev/zero > "$fixtures/Big/big.iso"
    defaults write -g AppleKeyboardUIMode -int 2
    # The app times its own responses (App/Measure.swift) only when asked.
    defaults write "$app_id" RightClickEntries.measure -bool true
fi
# Dark runs switch appearance inside the tests (GradingTests.testG00_appearance).
defaults delete -g AppleInterfaceStyle 2>/dev/null || true

# Restart Finder so it loads the extension and sees the new volume; the host stays quit.
osascript -e "tell application id \"$app_id\" to quit" 2>/dev/null || true
# Finder sometimes takes a while to bring extensions up after a restart; give it two tries.
loaded=""
for attempt in 1 2 3; do
    # The plug-in daemon can drop the registration a little after boot, even after the loop
    # above saw it enabled, so register and enable again before each restart.
    pluginkit -a /Applications/RightClickEntries.app/Contents/PlugIns/RightClickEntriesExtension.appex || true
    pluginkit -e use -i "$ext_id" || true
    killall Finder || true
    for ((i = 0; i < 60; i++)); do
        if pgrep -f RightClickEntriesExtension.appex >/dev/null; then loaded=1; break; fi
        sleep 1
    done
    [ -z "$loaded" ] || break
    echo "Finder hadn't loaded the extension after a minute; restarting it again" >&2
done
[ -n "$loaded" ] || { echo 'Finder did not load the extension' >&2; exit 1; }
# Login banners and Finder's first launch can cover the window.
sleep 20

cd "$run/products"
# Only this scheme's: a build folder can still hold one from before a rename.
xctestruns=(RightClickEntries_*.xctestrun)
[ "${#xctestruns[@]}" -eq 1 ] || { echo 'Expected one xctestrun' >&2; exit 1; }
# XCUITest resolves the host app through the xctestrun's target path. Point it at the
# installed copy, and forget the build-products copy so only one app has this bundle ID.
/usr/libexec/PlistBuddy -c "Set :RightClickEntriesUITests:UITargetAppPath /Applications/RightClickEntries.app" "${xctestruns[0]}"
"$lsregister" -u "$run/products/$config/RightClickEntries.app" 2>/dev/null || true
rm -rf "$run/products/$config/RightClickEntries.app"
only=()
grading=()
allowance=180
if [ -f "$shared/run/grading" ]; then
    grading=(TEST_RUNNER_FT_GRADING=1)
    if [ -f "$shared/run/dark" ]; then
        grading+=(TEST_RUNNER_FT_APPEARANCE=dark)
        only+=("-only-testing:RightClickEntriesUITests/GradingTests/testG00_appearance")
    fi
    allowance=420  # the captures walk many screens
    if [ -f "$shared/run/only" ]; then
        IFS=',' read -ra names < "$shared/run/only"
        for name in "${names[@]}"; do only+=("-only-testing:RightClickEntriesUITests/GradingTests/$name"); done
    else
        only+=("-only-testing:RightClickEntriesUITests/GradingTests")
    fi
elif [ -f "$shared/run/only" ]; then
    IFS=',' read -ra names < "$shared/run/only"
    for name in "${names[@]}"; do only+=("-only-testing:RightClickEntriesUITests/FinderMenuTests/$name"); done
fi
env "${grading[@]+"${grading[@]}"}" xcodebuild test-without-building -xctestrun "${xctestruns[0]}" "${only[@]+"${only[@]}"}" \
    -destination 'platform=macOS' -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance "$allowance" -maximum-test-execution-time-allowance "$((allowance + 60))" \
    -resultBundlePath "$run/Tests.xcresult"
