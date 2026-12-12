#!/bin/bash
# The RightClickEntries target's last build phase (project.yml, postBuildScripts). Xcode runs it after
# embedding frameworks and before it signs the app.
#
# Sparkle belongs to the Developer ID edition only. Package products link in every configuration
# (XcodeGen can't make a package dependency depend on the configuration), so:
#
#   App Store configurations (RCE_APP_GROUP set): no Sparkle code is compiled (no RCE_SPARKLE),
#   -dead_strip_dylibs drops the unused load command, and this phase deletes the embedded
#   Sparkle.framework and Sparkle's Info.plist keys. It then fails the build if the app still
#   names Sparkle anywhere, so a mistake can't reach App Review, or if the privacy manifests,
#   the category or the encryption declaration App Store Connect asks for are missing.
#
#   Developer ID configurations: the app isn't sandboxed, so Sparkle's XPC services aren't used;
#   they're removed. Sparkle ships its helpers (Autoupdate, Updater.app) signed ad hoc, and Xcode
#   signs only the framework's top level when it embeds it, so the helpers are signed here with
#   the app's identity, hardened runtime and (for releases) a secure timestamp: notarization
#   rejects them otherwise, and Autoupdate turns away an app signed by a different team. The
#   framework is signed again around them. (This is Sparkle's documented recipe; it drops the
#   application-identifier entitlement Sparkle's ad hoc Autoupdate carries, which a Developer ID
#   binary without a provisioning profile can't have.)
set -euo pipefail

app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
framework="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/Sparkle.framework"
info="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
binary="$TARGET_BUILD_DIR/$EXECUTABLE_PATH"
conditions=" ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} "

fail() { echo "error: $*" >&2; exit 1; }

if [ -n "${RCE_APP_GROUP:-}" ]; then
    [[ $conditions != *" RCE_SPARKLE "* ]] || fail "$CONFIGURATION is the App Store edition but compiles RCE_SPARKLE"
    rm -rf "$framework"
    # Sparkle was the only embedded framework.
    rmdir "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH" 2>/dev/null || true
    # It sends no Apple Events, so it has nothing to explain in a permission question either.
    for key in SUFeedURL SUPublicEDKey SUEnableSystemProfiling NSAppleEventsUsageDescription; do
        /usr/libexec/PlistBuddy -c "Delete :$key" "$info" 2>/dev/null || true
    done
    # The proof: nothing of Sparkle's is left in the bundle, the binary loads no Sparkle, and
    # Info.plist has no Sparkle keys.
    leftovers=$(find "$app" -iname '*sparkle*' -print)
    [ -z "$leftovers" ] || fail "Sparkle is still in the App Store edition: $leftovers"
    # Debug builds put the code in RightClickEntries.debug.dylib beside a small launcher, so
    # every Mach-O file in Contents/MacOS is checked.
    for file in "$(dirname "$binary")"/*; do
        libraries=$(otool -L "$file" 2>/dev/null || true)
        [[ $libraries != *[Ss]parkle* ]] || fail "The App Store edition still links Sparkle: $file"
    done
    keys=$(/usr/libexec/PlistBuddy -c Print "$info")
    [[ $keys != *"SUFeedURL"* && $keys != *"SUPublicEDKey"* ]] || fail "Sparkle keys are still in $info"
    echo "App Store edition: no Sparkle framework, load command or Info.plist keys"
    # What App Store Connect asks of every upload.
    for manifest in "$app/Contents/Resources/PrivacyInfo.xcprivacy" \
                    "$app/Contents/PlugIns/RightClickEntriesExtension.appex/Contents/Resources/PrivacyInfo.xcprivacy"; do
        [ -f "$manifest" ] || fail "No privacy manifest at $manifest"
    done
    [[ $keys == *"LSApplicationCategoryType = public.app-category."* ]] || fail "No App Store category (LSApplicationCategoryType) in $info"
    [[ $keys == *"ITSAppUsesNonExemptEncryption = false"* ]] || fail "ITSAppUsesNonExemptEncryption isn't false in $info"
    echo "App Store edition: privacy manifests, category and encryption declaration in place"
    exit 0
fi

[[ $conditions == *" RCE_SPARKLE "* ]] \
    || fail "$CONFIGURATION is the Developer ID edition but doesn't compile RCE_SPARKLE (overriding SWIFT_ACTIVE_COMPILATION_CONDITIONS? keep \$(inherited))"
[ -d "$framework" ] || fail "Sparkle.framework wasn't embedded in $app"

# Only an unsandboxed app's updater runs without them (SUEnableInstallerLauncherService and
# SUEnableDownloaderService stay off).
rm -rf "$framework/Versions/B/XPCServices" "$framework/XPCServices"

# Thin universal Sparkle binaries to arm64 when building arm64-only (saves ~1 MB uncompressed).
if [ "${ARCHS:-}" = "arm64" ]; then
    for macho in "$framework/Versions/B/Sparkle" \
                 "$framework/Versions/B/Autoupdate" \
                 "$framework/Versions/B/Updater.app/Contents/MacOS/Updater"; do
        [ -f "$macho" ] || continue
        archs=" $(lipo -archs "$macho" 2>/dev/null || true) "
        if [[ $archs == *" arm64 "* && $archs == *" x86_64 "* ]]; then
            lipo -thin arm64 "$macho" -output "$macho.arm64"
            mv "$macho.arm64" "$macho"
        fi
    done
fi

if [ "${CODE_SIGNING_ALLOWED:-NO}" != YES ] || [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    exit 0
fi
flags=(--force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime)
if [[ " ${OTHER_CODE_SIGN_FLAGS:-} " == *" --timestamp "* ]]; then flags+=(--timestamp); else flags+=(--timestamp=none); fi
codesign "${flags[@]}" "$framework/Versions/B/Autoupdate"
codesign "${flags[@]}" "$framework/Versions/B/Updater.app"
codesign "${flags[@]}" "$framework"
