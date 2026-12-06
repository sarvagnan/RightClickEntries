#!/bin/bash
# Lints the Swift sources with the swift-format bundled with Xcode (nothing to install).
#
#   scripts/lint.sh                 lint App/, Extension/, UITests/ and the package's Sources and Tests
#   scripts/lint.sh FILE...         lint only these files (the pre-commit hook passes the staged ones)
#
# Exits non-zero on any finding. Configuration: .swift-format. Never run `swift-format format` over the
# tree: the house style is not swift-format's, and the linter is set up to leave layout alone.
#
# swift-format's lint also reports where its pretty-printer would re-wrap or re-indent the code
# (AddLines, Indentation, LineLength, RemoveLine, Spacing, TrailingComma). Those rules cannot be turned
# off in the configuration, and they disagree with the code's layout everywhere, so they are filtered
# out of the output here. Every other finding, and any error, fails the run.
set -uo pipefail
cd "$(dirname "$0")/.."

LAYOUT_RULES='AddLines|Indentation|LineLength|RemoveLine|Spacing|TrailingComma'

if [ "$#" -gt 0 ]; then
    files=()
    for f in "$@"; do
        case "$f" in
            build.noindex/* | */build.noindex/* | .build/* | */.build/*) continue ;;
            *.swift) [ -f "$f" ] && files+=("$f") ;;
        esac
    done
else
    files=()
    while IFS= read -r f; do
        files+=("$f")
    done < <(find App Extension UITests Packages/RightClickEntriesCore/Sources Packages/RightClickEntriesCore/Tests \
        \( -name build.noindex -o -name .build \) -prune -o -name '*.swift' -print | sort)
fi

if [ "${#files[@]}" -eq 0 ]; then
    echo "lint: no Swift files to check"
    exit 0
fi

raw=$(xcrun swift-format lint --configuration .swift-format --parallel "${files[@]}" 2>&1)
status=$?
findings=$(printf '%s\n' "$raw" | grep -Ev "^[^:]+:[0-9]+:[0-9]+: (warning|error): \\[($LAYOUT_RULES)\\]" | grep -v '^$' || true)

if [ -n "$findings" ]; then
    printf '%s\n' "$findings"
    echo "lint: $(printf '%s\n' "$findings" | wc -l | tr -d ' ') finding(s) in ${#files[@]} file(s)" >&2
    exit 1
fi
if [ "$status" -ne 0 ]; then
    printf '%s\n' "$raw"
    echo "lint: swift-format failed (exit $status)" >&2
    exit "$status"
fi
echo "lint: ${#files[@]} file(s) clean"
