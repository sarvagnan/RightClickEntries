#!/bin/bash
# One-time setup of the macOS VM that runs the Finder UI tests (scripts/vm-check.sh).
#
#   brew install cirruslabs/cli/tart
#   tart pull ghcr.io/cirruslabs/macos-golden-gate-base:latest   # ~32 GB, once
#   scripts/vm-prepare.sh [base-image] [new-vm]
#
# Points a clone of the base image at this Mac's Xcode (shared read-only), accepts its
# licence, and lets UI tests enable Automation Mode without a password. That is safe only
# because the VM is a throwaway test machine; never run the automationmodetool step on a
# real Mac. Cirrus Labs images use the documented default account admin/admin.
set -euo pipefail
base="${1:-ghcr.io/cirruslabs/macos-golden-gate-base:latest}"
vm="${2:-findertools-ui}"
developer="$(xcode-select -p)"
xcode="${developer%/Contents/Developer}"
[ -d "$xcode/Contents/Developer" ] || { echo "Xcode not found at $xcode" >&2; exit 1; }

tart clone "$base" "$vm"
tart set "$vm" --cpu 4 --memory 8192 --display 1920x1200pt
tart run --no-graphics --no-clipboard --dir="xcode:$xcode:ro" "$vm" > /dev/null 2>&1 &
vm_pid=$!
trap 'tart stop "$vm" > /dev/null 2>&1 || true; wait "$vm_pid" 2> /dev/null || true' EXIT
for ((i = 0; i < 300; i++)); do
    if tart exec "$vm" true > /dev/null 2>&1; then break; fi
    sleep 1
done
tart exec "$vm" true

tart exec "$vm" /bin/bash -c '
set -euo pipefail
s() { echo admin | sudo -S -p "" "$@"; }
# The base image is too small for Xcode, so the VM uses the host Xcode through a
# read-only share; every run mounts it at the same place.
s ln -sfn "/Volumes/My Shared Files/xcode" /Applications/Xcode.app
s xcode-select -s /Applications/Xcode.app
s xcodebuild -license accept
s xcodebuild -runFirstLaunch
s DevToolsSecurity -enable
s automationmodetool enable-automationmode-without-authentication
xcodebuild -version
automationmodetool
'
echo "Prepared VM $vm. Run the checks with: scripts/vm-check.sh <empty-output-dir>"
