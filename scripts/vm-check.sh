#!/bin/bash
# Build on this Mac, then run the Finder UI tests in a throwaway clone of the prepared VM
# (scripts/vm-prepare.sh). Nothing is installed or launched on this Mac, and its Finder
# is never touched.
#
#   scripts/vm-check.sh <empty-output-dir>
#   RIGHTCLICKENTRIES_VM=<vm-name> scripts/vm-check.sh <dir>     # default: findertools-ui
#   RIGHTCLICKENTRIES_EDITION=appstore scripts/vm-check.sh <dir> # the App Store edition's scripts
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
clone=""
vm_pid=""
cleanup() {
    if [ -n "$clone" ]; then
        tart stop "$clone" >/dev/null 2>&1 || true
        [ -z "$vm_pid" ] || wait "$vm_pid" 2>/dev/null || true
        tart delete "$clone" >/dev/null 2>&1 || true
    fi
    rm -rf "$run"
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
# a team signature, so it's signed with Apple Development rather than ad hoc. Its other Finder
# checks would stop at the folder-access panel, so only the script checks run by default.
edition="${RIGHTCLICKENTRIES_EDITION:-developerid}"
case "$edition" in
    developerid) ;;
    appstore)
        scheme="RightClickEntries AppStore"; config="AppStore $config"; derived="$derived-appstore"; signing=()
        RIGHTCLICKENTRIES_ONLY="${RIGHTCLICKENTRIES_ONLY:-ScriptTests}" ;;
    *) echo "RIGHTCLICKENTRIES_EDITION must be developerid or appstore" >&2; exit 2 ;;
esac
echo "Building $scheme ($config)…"
xcodegen generate --quiet
xcodebuild build-for-testing -project RightClickEntries.xcodeproj -scheme "$scheme" -configuration "$config" \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RIGHTCLICKENTRIES_UI_TESTS' \
    "${signing[@]+"${signing[@]}"}" \
    > "$out/build.log" 2>&1 || { tail -30 "$out/build.log" >&2; exit 1; }
mkdir "$run/products"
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
cp -R "$derived/Build/Products/." "$run/products/"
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
developer="$(xcode-select -p)"
tart run --no-graphics --no-audio --dir="run:$run" --dir="repo:$repo:ro" \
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
