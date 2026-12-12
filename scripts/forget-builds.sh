#!/bin/bash
# Makes macOS forget copies of RightClickEntries outside /Applications. Every Xcode build registers
# its copy with Launch Services, and its Finder extension with pluginkit, so Finder could load a
# test build's extension instead of the installed one. Nothing is deleted, and the installed copy
# isn't touched.
#
#   scripts/forget-builds.sh            # every other copy, including ones already deleted
#   scripts/forget-builds.sh <folder>   # only the copies in that folder
set -uo pipefail
extension=com.sarvagnan.RightClickEntries.Extension
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
within="${1:-}"
[ -z "$within" ] || within="$(cd "$within" 2>/dev/null && pwd -P)" || exit 0  # no folder, no builds

# "+" is an extension that's turned on.
was_on=0
! pluginkit -mADv -i "$extension" 2>/dev/null | grep -q '^+.*[[:space:]]/Applications/RightClickEntries\.app/' || was_on=1

removed="$({
    # -D lists every copy; without it, pluginkit shows only one per version.
    pluginkit -mADvvv -i "$extension" 2>/dev/null \
        | sed -n 's|^[[:space:]]*Path = \(.*/RightClickEntries\.app\)/Contents/PlugIns/.*|\1|p'
    "$lsregister" -dump 2>/dev/null \
        | sed -nE 's#^path:[[:space:]]*(/.*/RightClickEntries\.app)(/Contents/PlugIns/RightClickEntriesExtension\.appex)? \(0x.*#\1#p'
} | sort -u | while IFS= read -r app; do
    [ "$app" != /Applications/RightClickEntries.app ] || continue
    [[ -z "$within" || "$app" == "$within"/* ]] || continue
    pluginkit -r "$app/Contents/PlugIns/RightClickEntriesExtension.appex" 2>/dev/null
    "$lsregister" -R -u "$app" >/dev/null 2>&1
    echo "$app"
done)"
# Forgetting one copy's extension stops every running copy, and Finder starts the installed one
# again only when it's turned on.
if [ -n "$removed" ] && [ "$was_on" = 1 ]; then pluginkit -e use -i "$extension"; fi
exit 0
