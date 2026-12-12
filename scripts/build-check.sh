#!/bin/bash
# Builds the app, the extension and the UI test bundle without signing, to catch compile errors and
# warnings (warnings are errors: SWIFT_TREAT_WARNINGS_AS_ERRORS in project.yml). Nothing is installed,
# launched or signed, so no keychain prompt can appear.
#
#   scripts/build-check.sh              both editions
#   scripts/build-check.sh dev          the Developer ID edition (scheme RightClickEntries, Debug)
#   scripts/build-check.sh appstore     the App Store edition (scheme "RightClickEntries AppStore", AppStore Debug)
#
# Derived data stays in build.noindex/check-derived-*, so repeat runs are incremental.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$#" -gt 0 ]; then editions=("$@"); else editions=(dev appstore); fi

mkdir -p build.noindex
xcodegen generate --quiet
# Xcode registers each build with macOS; this Mac's Finder should only know the installed copy.
trap 'scripts/forget-builds.sh build.noindex || true' EXIT

for edition in "${editions[@]}"; do
    case "$edition" in
        dev) scheme="RightClickEntries"; configuration="Debug" ;;
        appstore) scheme="RightClickEntries AppStore"; configuration="AppStore Debug" ;;
        *) echo "usage: $0 [dev|appstore]..." >&2; exit 2 ;;
    esac
    log="build.noindex/check-derived-$edition.log"
    if ! xcodebuild build-for-testing -project RightClickEntries.xcodeproj -scheme "$scheme" \
        -configuration "$configuration" -destination 'platform=macOS' \
        -derivedDataPath "build.noindex/check-derived-$edition" -packageAuthorizationProvider netrc \
        CODE_SIGNING_ALLOWED=NO > "$log" 2>&1; then
        grep -E 'error:' "$log" | sort -u >&2
        echo "build-check: $edition failed (full log: $log)" >&2
        exit 1
    fi
    echo "build-check: $edition ok"
done
