#!/bin/bash
# Runs inside a fresh Tart clone only (started by scripts/vm-check.sh). Installs the app,
# enables the extension, sets up fixtures and runs the Finder UI tests.
set -euo pipefail
shared='/Volumes/My Shared Files'
[ -f "$shared/run/products.tar" ] || { echo 'Run this only through scripts/vm-check.sh' >&2; exit 2; }
run=/private/tmp/findertools-run
app_id=com.sarvagnan.RightClickEntries
ext_id=$app_id.Extension
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
s() { echo admin | sudo -S -p "" "$@"; }

rm -rf "$run"
mkdir -p "$run" "$shared/run/diagnostics"
mkdir "$run/products"
tar -C "$run/products" -xf "$shared/run/products.tar"
config="$(cat "$shared/run/configuration" 2>/dev/null || echo Debug)"
edition="$(cat "$shared/run/edition" 2>/dev/null || echo developerid)"
finder_automation_pid=""
feed_pid=""

finish() {
    local diag="$shared/run/diagnostics"
    if [ -n "$finder_automation_pid" ] && jobs -pr | grep -Fxq "$finder_automation_pid"; then
        kill "$finder_automation_pid" 2>/dev/null || true
        wait "$finder_automation_pid" 2>/dev/null || true
    fi
    [ -z "$feed_pid" ] || kill "$feed_pid" 2>/dev/null || true
    pluginkit -mAvvv -p com.apple.FinderSync > "$diag/pluginkit.txt" 2>&1 || true
    pgrep -lf RightClickEntries > "$diag/processes.txt" 2>&1 || true
    ls -la /Users/Shared/RightClickEntriesFixtures > "$diag/fixtures.txt" 2>&1 || true
    ls -laR ~/Library/Application\ Support/RightClickEntries > "$diag/support-folder.txt" 2>&1 || true
    cp -f ~/Library/Application\ Support/RightClickEntries/*.json "$diag/" 2>/dev/null || true
    pbpaste > "$diag/clipboard.txt" 2>&1 || true
    log show --last 15m --info --debug --style compact \
        --predicate 'subsystem BEGINSWITH "com.sarvagnan.RightClickEntries" OR process BEGINSWITH "RightClickEntries" OR process == "pkd" OR subsystem BEGINSWITH "org.sparkle-project" OR process IN {"Autoupdate", "Updater"}' \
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
# Owned by the user, as a copy dragged from a disk image is, so a Sparkle update replaces it
# without asking for an administrator.
s chown -R "$(id -un)" /Applications/RightClickEntries.app
# A damaged bundle (a framework missing its symlinks, say) fails here rather than in a test.
codesign --verify --deep --strict /Applications/RightClickEntries.app || { echo 'The installed app fails codesign --verify' >&2; exit 1; }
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
for name in ren-a ren-b dates perms zip-me; do echo "$name" > "$fixtures/$name.txt"; done
chmod 644 "$fixtures/perms.txt"
mkdir -p "$fixtures/SyncPair/SyncL" "$fixtures/SyncPair/SyncR"
echo same > "$fixtures/SyncPair/SyncL/a.txt"; cp -p "$fixtures/SyncPair/SyncL/a.txt" "$fixtures/SyncPair/SyncR/a.txt"
echo left > "$fixtures/SyncPair/SyncL/only-left.txt"
echo acl > "$fixtures/acl.txt"
echo root > "$fixtures/root-owned.txt"
s chown root:wheel "$fixtures/root-owned.txt"
s chmod 644 "$fixtures/root-owned.txt"
mkdir -p "$fixtures/Roomy"
echo x > "$fixtures/Roomy/x.txt"
head -c 300000 /dev/zero > "$fixtures/Roomy/big.bin"
mkdir -p "$fixtures/Roomy/Nested"
head -c 100000 /dev/zero > "$fixtures/Roomy/Nested/inner.bin"
hdiutil create -quiet -size 20m -fs APFS -volname FTExternal "$run/external.dmg"
hdiutil attach -quiet "$run/external.dmg"
echo e > /Volumes/FTExternal/external.txt
if [ -f "$shared/run/grading" ]; then
    # A file big enough that its checksums arrive late, and keyboard navigation for the walks.
    mkdir -p "$fixtures/Big"
    head -c 800000000 /dev/zero > "$fixtures/Big/big.iso"
    # A file with one entry of its own and one inherited, for the Access Control capture.
    mkdir -p "$fixtures/Inherited"
    echo i > "$fixtures/Inherited/inherited.txt"
    chmod +a "admin allow read,write" "$fixtures/Inherited/inherited.txt"
    chmod +ai "staff allow read" "$fixtures/Inherited/inherited.txt"
    defaults write -g AppleKeyboardUIMode -int 2
    # The app times its own responses (App/Measure.swift) only when asked.
    defaults write "$app_id" RightClickEntries.measure -bool true
fi
if [ -f "$shared/run/perf" ]; then
    # Big inputs for the busy-time scenarios (UITests/PerformanceTests.swift).
    perf=/Users/Shared/RightClickEntriesPerf
    rm -rf "$perf"
    mkdir -p "$perf/Many" "$perf/SyncL" "$perf/SyncR" "$perf/Sizes"
    for ((i = 0; i < 300; i++)); do
        echo "$i" > "$perf/Many/file-$i.txt"
    done
    for ((i = 0; i < 2000; i++)); do
        echo "left $i" > "$perf/SyncL/item-$i.txt"
        [ $((i % 2)) -eq 0 ] && echo "right $i" > "$perf/SyncR/item-$i.txt"
    done
    for ((d = 0; d < 30; d++)); do
        mkdir -p "$perf/Sizes/folder-$d"
        for ((i = 0; i < 100; i++)); do head -c $(((d * 100 + i) * 37 % 9000 + 1)) /dev/zero > "$perf/Sizes/folder-$d/f-$i.bin"; done
    done
    for ((i = 0; i < 2000; i++)); do head -c $((i * 13 % 7000 + 1)) /dev/zero > "$perf/Sizes/top-$i.bin"; done
    defaults write "$app_id" RightClickEntries.measure -bool true
fi
if [ -f "$shared/run/listing" ]; then
    # A sample folder for the App Store screenshots, and a desktop with nothing else on it.
    trip="/Users/Shared/Travel/Lisbon Trip"
    rm -rf /Users/Shared/Travel
    mkdir -p "$trip/Photos" "$trip/Videos" "$trip/Documents"
    number=4021
    while IFS= read -r picture && [ "$number" -lt 4029 ]; do
        sips -s format jpeg -Z $((2400 + (number * 37) % 900)) "$picture" --out "$trip/Photos/IMG_$number.jpg" >/dev/null 2>&1 || continue
        number=$((number + 1))
    done < <(find "/System/Library/Desktop Pictures" \( -name '*.heic' -o -name '*.jpg' -o -name '*.png' \) | sort)
    [ "$number" -gt 4024 ] || { echo 'Too few pictures for the sample folder' >&2; exit 1; }
    mkfile 48m "$trip/Videos/Tram 28.mov"
    mkfile 21m "$trip/Videos/Sunset at the River.mov"
    mkfile 6m "$trip/Documents/Museum Map.pdf"
    mkfile 900k "$trip/Documents/Tickets.pdf"
    printf 'Day,Food,Travel\nMon,42,12\nTue,38,9\n' > "$trip/Documents/Budget.csv"
    printf '# Itinerary\n\n- Monday: Alfama\n- Tuesday: Belém\n' > "$trip/Itinerary.md"
    printf 'Passport\nCharger\nSunscreen\n' > "$trip/Packing List.txt"
    defaults write com.apple.finder CreateDesktop -bool false
    defaults write com.apple.WindowManager StandardHideWidgets -bool true
    defaults write com.apple.dock autohide -bool true
    killall Dock WindowManager 2>/dev/null || true
fi
# Dark runs switch appearance inside the tests (GradingTests.testG00_appearance).
defaults delete -g AppleInterfaceStyle 2>/dev/null || true

# Scripts for ScriptTests: a folder to run them in, and every script type and option
# (scripts/vm-fixtures/Scripts) in the edition's Scripts folder.
lab=/Users/Shared/RightClickEntriesScriptsLab
rm -rf "$lab"
mkdir -p "$lab/FolderA" "$lab/FolderB"
echo one > "$lab/one two.txt"
echo three > "$lab/three.txt"
echo '# Notes' > "$lab/notes.md"
(cd "$lab" && zip -q bundle.zip three.txt)
# Starts the host without a window and waits until it has published a menu with the test
# scripts, then quits it.
publish() {
    open -a /Applications/RightClickEntries.app --args -RightClickEntries.openSection none
    for ((i = 0; i < 30; i++)); do
        if grep -qs "$1" "$config_file"; then break; fi
        sleep 1
    done
    sleep 2
    osascript -e "tell application id \"$app_id\" to quit" 2>/dev/null || true
    for ((i = 0; i < 15; i++)); do pgrep -xq RightClickEntries || break; sleep 1; done
}
if [ "$edition" = appstore ]; then
    # It can only read its Application Scripts folder, so it can't put the example there itself.
    scripts_dir="$HOME/Library/Application Scripts/$app_id"
    config_file="$HOME/Library/Group Containers/KWC2STWM87.$app_id/Library/Application Support/RightClickEntries/MenuConfig.json"
    mkdir -p "$scripts_dir"
    printf '#!/bin/bash\nwc -l "$@"\n' > "$scripts_dir/Count Lines.sh"
    chmod +x "$scripts_dir/Count Lines.sh"
    echo '{ "showOutput": true, "requires": "filesOnly" }' > "$scripts_dir/Count Lines.sh.json"
else
    scripts_dir="$HOME/Library/Application Support/RightClickEntries/Scripts"
    config_file="$HOME/Library/Application Support/RightClickEntries/MenuConfig.json"
    # Sparkle asks on the app's second launch whether to check for updates automatically; answer
    # "no" for it, or its window would come up over every test. (UpdateTests turns it on and off.)
    defaults write "$app_id" SUEnableAutomaticChecks -bool false
    # The first launch puts the example script in the Scripts folder.
    publish "Count Lines"
fi
if [ -f "$shared/run/listing" ]; then
    # Scripts someone might really have, instead of the test ones.
    sample() { printf '#!/bin/bash\n%s\n' "$2" > "$scripts_dir/$1.sh"; chmod +x "$scripts_dir/$1.sh"; echo "$3" > "$scripts_dir/$1.sh.json"; }
    sample "Resize for Web" 'for file in "$@"; do sips -Z 1600 "$file" --out "${file%.*} web.jpg"; done' \
        '{ "symbol": "photo", "requires": "filesOnly", "extensions": ["jpg", "png", "heic"] }'
    sample "Convert to MP3" 'for file in "$@"; do lame "$file"; done' '{ "symbol": "music.note", "requires": "filesOnly", "extensions": ["wav", "aiff"] }'
    sample "Backup to Server" 'rsync -a "$@" server:Backup/' '{ "symbol": "externaldrive", "showOutput": true }'
    last_script="Resize for Web"
else
ditto "$shared/repo/scripts/vm-fixtures/Scripts" "$scripts_dir"
osacompile -o "$scripts_dir/Compiled Args.scpt" "$scripts_dir/Compiled Args.applescript.source"
osacompile -l JavaScript -o "$scripts_dir/Compiled JavaScript.scpt" "$scripts_dir/Compiled JavaScript.jxa.source"
rm "$scripts_dir/"*.source
last_script="Workflow Args"
fi
# Python's first start is slow (Xcode's python3 comes over the shared folder).
python3 -c pass || true
publish "$last_script"
grep -qs "$last_script" "$config_file" || echo "Couldn't confirm the published menu has the test scripts" >&2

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
if [ "$edition" = appstore ]; then xctestruns=("RightClickEntries AppStore_"*.xctestrun); else xctestruns=(RightClickEntries_*.xctestrun); fi
[ "${#xctestruns[@]}" -eq 1 ] || { echo 'Expected one xctestrun' >&2; exit 1; }
# XCUITest resolves the host app through the xctestrun's target path. Point it at the
# installed copy, and forget the build-products copy so only one app has this bundle ID.
/usr/libexec/PlistBuddy -c "Set :RightClickEntriesUITests:UITargetAppPath /Applications/RightClickEntries.app" "${xctestruns[0]}"
"$lsregister" -u "$run/products/$config/RightClickEntries.app" 2>/dev/null || true
rm -rf "$run/products/$config/RightClickEntries.app"
# XCUITest puts the products folder on the framework search path, so Sparkle's helpers would
# run from this copy instead of the one inside the installed app.
rm -rf "$run/products/$config/Sparkle.framework"
only=()
grading=(TEST_RUNNER_FT_EDITION="$edition")
[ ! -f "$shared/run/listing" ] || grading+=(TEST_RUNNER_FT_LISTING=1)
# The Developer ID build has a throwaway Sparkle key (scripts/vm-check.sh), so it has an updater.
[ ! -f "$shared/run/updates-key" ] || grading+=(TEST_RUNNER_FT_UPDATES_KEY=1)
# RIGHTCLICKENTRIES_UPDATE_TEST=1: serve the newer build and its appcast where the app's feed points.
if [ -d "$shared/run/update" ]; then
    ditto "$shared/run/update" "$run/update"
    python3 -I -m http.server 8787 --bind 127.0.0.1 --directory "$run/update" \
        > "$shared/run/diagnostics/feed-server.txt" 2>&1 &
    feed_pid=$!
    grading+=(TEST_RUNNER_FT_UPDATE_TEST=1 TEST_RUNNER_FT_UPDATE_BUILD="$(cat "$shared/run/update-build")")
fi
[ ! -f "$shared/run/no-system-prompts" ] || grading+=(TEST_RUNNER_FT_NO_SYSTEM_PROMPTS=1)
allowance=180
if [ -f "$shared/run/grading" ]; then
    grading+=(TEST_RUNNER_FT_GRADING=1)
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
elif [ -f "$shared/run/perf" ]; then
    grading+=(TEST_RUNNER_FT_PERF=1)
    allowance=600
    only+=("-only-testing:RightClickEntriesUITests/PerformanceTests")
elif [ -f "$shared/run/only" ]; then
    IFS=',' read -ra names < "$shared/run/only"
    for name in "${names[@]}"; do
        case "$name" in [A-Z]*) only+=("-only-testing:RightClickEntriesUITests/$name") ;;
            *) only+=("-only-testing:RightClickEntriesUITests/FinderMenuTests/$name") ;; esac
    done
fi

# The test signals after clicking Finder Selection. Tart's guest process can read the
# system dialog's accessibility tree even when the XCTest runner can't see it.
if [ "$edition" = developerid ] && [ ! -f "$shared/run/no-system-prompts" ] &&
   [ ! -f "$shared/run/grading" ] && [ ! -f "$shared/run/perf" ] &&
   { [ ! -f "$shared/run/only" ] || grep -Eq '(^|,)WorkerSmokeTests(/[^,]+)?(,|$)' "$shared/run/only"; }; then
    automation="RightClickEntriesFinderAutomationTest-$(uuidgen)"
    grading+=(TEST_RUNNER_FT_FINDER_AUTOMATION_PASTEBOARD="$automation")
    /usr/bin/osascript -l JavaScript "$shared/repo/scripts/vm-finder-automation.js" "$automation" \
        > "$shared/run/diagnostics/finder-automation.txt" 2>&1 &
    finder_automation_pid=$!
fi
env "${grading[@]+"${grading[@]}"}" xcodebuild test-without-building -xctestrun "${xctestruns[0]}" "${only[@]+"${only[@]}"}" \
    -destination 'platform=macOS' -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance "$allowance" -maximum-test-execution-time-allowance "$((allowance + 60))" \
    -resultBundlePath "$run/Tests.xcresult"
