#!/usr/bin/env bash
# v1.19 — Build a Developer ID notarized .dmg of CLI Pulse for direct-
# download distribution. Output is hosted on a public GitHub repo
# (cli-pulse-distrib) and consumed by the macOS app's AppUpdater via
# manifest fetch → download → user drag-replace.
#
# This script orchestrates the existing scripts/build_signed_app.sh
# (which already does helper embed + bottom-up entitlements-preserving
# codesign) with the Developer ID identity + Apple timestamp service +
# notarization + DMG packaging + notarization-of-DMG. The MAS pipeline
# (CLI Pulse Bar/scripts/build-appstore.sh) is untouched.
#
# Usage:
#   scripts/build_devid_dmg.sh [--arch arm64|x86_64]
#                              [--skip-notarize]
#                              [--skip-sign]
#                              [--no-sentry]
#                              [--dry-run]
#                              [--output-dir DIR]
#
# Defaults:
#   --arch          host arch (`uname -m`)
#   output dir      build/v1.19-dmg/
#   sign + notarize ON (require DEV_ID_APP, NOTARY_PROFILE env)
#   crash symbols   sent to Sentry (require sentry-cli and its token); not with
#                   --no-sentry, for a test build, and not with --skip-sign
#
# Required env (full sign + notarize):
#   DEV_ID_APP        e.g. "Developer ID Application: Yuhe Ye (KHMK6Q3L3K)"
#
# Notarytool credential modes (G8 — pick ONE):
#   keychain profile (local default):
#     NOTARY_PROFILE  defaults to "AC_NOTARY_PROFILE"; must exist in
#                     login keychain via xcrun notarytool store-credentials
#
#   inline (for CI; preferred when all three set):
#     APPLE_NOTARY_USER       Apple ID (e.g. "yyyyy.yeyuhe@icloud.com")
#     APPLE_NOTARY_APP_PASSWORD app-specific password (xxxx-xxxx-xxxx-xxxx)
#     APPLE_TEAM_ID           KHMK6Q3L3K
#   If any of the three is unset, script falls back to keychain profile.
#
# Outputs (under --output-dir):
#   CLI Pulse.app                                  (signed + notarized + stapled)
#   CLI-Pulse-<version>-<arch>.dmg                 (signed + notarized + stapled)
#   CLI-Pulse-<version>-<arch>.dmg.sha256
#   manifest-fragment-<arch>.json                  (for the public mirror repo)
#   dSYMs/                                         (the crash symbols)
#   SYMBOLS-NOT-SENT.txt                           (only when a signed build's symbols
#                                                   were not sent: how to send them)
#
# Exit codes:
#   0  success
#   1  argument error
#   2  prerequisite missing
#   3  the app could not be built or signed, or it has no crash symbols
#   4  dmg build failure
#   5  notarization failure
#   6  the DMG is finished, but its crash symbols could not be sent to Sentry

set -euo pipefail

# === Defaults ===
ARCH=""
SKIP_NOTARIZE=0
SKIP_SIGN=0
NO_SENTRY=0
DRY_RUN=0
OUTPUT_DIR=""

# === Argument parsing ===
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --skip-notarize) SKIP_NOTARIZE=1; shift ;;
        --skip-sign) SKIP_SIGN=1; SKIP_NOTARIZE=1; NO_SENTRY=1; shift ;;
        --no-sentry) NO_SENTRY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --output-dir) OUTPUT_DIR="$2"; OUTPUT_DIR_EXPLICIT=1; shift 2 ;;
        --help|-h)
            awk 'NR>1 && !/^#/{exit} NR>1' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            echo "Run with --help for usage." >&2
            exit 1
            ;;
    esac
done

# === Resolve paths ===
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_INFO_PLIST="$PROJECT_ROOT/CLI Pulse Bar/CLI Pulse Bar/Info.plist"
BUILD_SIGNED_APP="$SCRIPT_DIR/build_signed_app.sh"
SEND_CRASH_SYMBOLS="$SCRIPT_DIR/send_crash_symbols.sh"
: "${OUTPUT_DIR:=$PROJECT_ROOT/build/v1.19-dmg}"

# === Refuse to sign inside a file-provider (cloud-sync) domain ===
#
# 2026-08-25: five consecutive `codesign` attempts on the top-level bundle
# failed with "resource fork, Finder information, or similar detritus not
# allowed", exhausting the strip+sign retry loop that #440 added for exactly
# this error. The retries were not flaky — they were losing a race.
#
# Measured, side by side, on the same machine in the same minute:
#
#   ~/Documents/cli pulse/build/…/CLI Pulse Bar.app
#       xattr -c  ->  com.apple.FinderInfo AND com.apple.fileprovider.fpfs#P
#                     are both back within 2 seconds, with nothing else running
#   /private/tmp/…/CLIPulseBar.app  (ditto of the same bundle)
#       xattr -c  ->  still clean after 12 seconds, and codesign succeeds
#                     first try with the real Developer ID identity
#
# The cause is the location, not the nesting. `~/Documents` on this machine
# carries `com.apple.file-provider-domain-id =
# com.apple.CloudDocs.iCloudDriveFileProvider/…`, and that provider re-stamps
# FinderInfo faster than any strip+sign loop can win.
#
# ⚠️ This CONTRADICTS the note in `feedback_icloud_finderinfo_breaks_codesign`
# that said iCloud had been "ruled out — do not move the build out of
# ~/Documents". That correction was right that signing nested bundles also
# regrows FinderInfo; it was wrong that the file provider is uninvolved. The
# controlled comparison above is the evidence, and it is reproducible in ten
# seconds with `xattr -c` and a `sleep`.
#
# So: detect the domain and relocate rather than fight it. Deterministic
# (an xattr lookup, no sleep) and a no-op on a machine whose build path is not
# provider-managed — nothing changes there. `--output-dir` still wins if you
# pass it explicitly, because an explicit choice should not be second-guessed.
file_provider_domain_for() {
    local dir="$1"
    while [[ "$dir" != "/" && -n "$dir" ]]; do
        if xattr -p com.apple.file-provider-domain-id "$dir" >/dev/null 2>&1; then
            printf '%s' "$dir"
            return 0
        fi
        dir="$(dirname "$dir")"
    done
    return 1
}

if [[ -z "${OUTPUT_DIR_EXPLICIT:-}" ]]; then
    mkdir -p "$OUTPUT_DIR"
    if managed_root="$(file_provider_domain_for "$OUTPUT_DIR")"; then
        SAFE_OUTPUT_DIR="$HOME/Library/Caches/CLIPulse/devid-build"
        echo "warning: $OUTPUT_DIR sits inside a file-provider (cloud-sync) domain"
        echo "         rooted at: $managed_root"
        echo "         Its daemon re-stamps com.apple.FinderInfo on the app bundle"
        echo "         within ~2s, which makes 'codesign' fail with 'resource fork,"
        echo "         Finder information, or similar detritus not allowed' no matter"
        echo "         how many times the signing step retries."
        echo "         -> building in $SAFE_OUTPUT_DIR instead."
        echo "         Pass --output-dir to override this and build wherever you like."
        OUTPUT_DIR="$SAFE_OUTPUT_DIR"
    fi
fi
mkdir -p "$OUTPUT_DIR"

# === Detect arch ===
HOST_ARCH="$(uname -m)"
[[ "$HOST_ARCH" == "aarch64" ]] && HOST_ARCH="arm64"
if [[ -z "$ARCH" ]]; then
    ARCH="$HOST_ARCH"
fi
case "$ARCH" in
    arm64|x86_64) ;;
    *) echo "error: unsupported arch: $ARCH (expected arm64 or x86_64)" >&2; exit 1 ;;
esac
# The RELEASE LABEL (DMG name + manifest `arch`) is the build host's arch —
# in practice always arm64, and since the post-1.42.0 audit the binary
# matches it: build_signed_app.sh passes ARCHS=arm64 for DEVID builds and
# hard-fails (exit 7) if lipo disagrees. (Through 1.42.0 the main binary
# was silently UNIVERSAL while helpers were arm64-only — an app that
# launched on Intel with its helper features dead.) Intel is not a
# supported DEVID configuration (docs/v1.19_DEVID_CHANNEL.md); MAS stays
# universal. Do NOT "fix" the label semantics: shipped apps compare the
# manifest `arch` against their compile-time host arch
# (AppUpdater.assertArchitectureMatches), so any value other than "arm64"
# makes every existing arm64 install REJECT the manifest — same pinned-
# contract situation as the legacy JasonYeYuhe/ URL prefix below.
if [[ "$ARCH" != "$HOST_ARCH" ]]; then
    echo "error: requested --arch $ARCH but host is $HOST_ARCH." >&2
    echo "       xcodebuild produces host-arch output unless ARCHS is overridden;" >&2
    echo "       cross-arch DMG must run on a $ARCH host." >&2
    exit 1
fi

# === Read app version from build settings (v1.20 A8) ===
# Source plist uses $(MARKETING_VERSION) / $(CURRENT_PROJECT_VERSION)
# substitutions; `defaults read` returns the literal `$(MARKETING_VERSION)`
# string. Resolve via pbxproj grep — `xcodebuild -showBuildSettings`
# was tried but fails on macos-14 GitHub Actions runners with empty
# output (json.load → JSONDecodeError) when no signing identity is set
# up yet. The pbxproj grep is portable across local + CI, and
# sync-versions.sh keeps all 10 target × config entries in sync so
# `head -1` always returns the canonical value.
XCODE_PROJECT="$PROJECT_ROOT/CLI Pulse Bar/CLI Pulse Bar.xcodeproj"
PBXPROJ="$XCODE_PROJECT/project.pbxproj"
read_build_setting() {
    # All target×config entries must agree (sync-versions.sh keeps them in
    # lockstep). Guard against divergence instead of silently taking head -1:
    # emit nothing on a multi-value mismatch so the caller fails closed.
    # Mirrors the Apple-side guard in scripts/check-versions.sh.
    local vals
    vals=$(grep -E "^\s+$1 = " "$PBXPROJ" | sed -E "s/.*$1 = ([^;]+);.*/\1/" | tr -d ' \t' | sort -u)
    if [[ -n "$vals" && "$(printf '%s\n' "$vals" | wc -l | tr -d ' ')" -gt 1 ]]; then
        echo "error: inconsistent $1 in pbxproj — run scripts/sync-versions.sh:" >&2
        printf '  %s\n' "$vals" >&2
        return 0
    fi
    printf '%s' "$vals"
}
APP_VERSION="$(read_build_setting MARKETING_VERSION)"
APP_BUILD="$(read_build_setting CURRENT_PROJECT_VERSION)"
if [[ -z "$APP_VERSION" ]] || [[ -z "$APP_BUILD" ]]; then
    echo "error: could not read MARKETING_VERSION / CURRENT_PROJECT_VERSION from $PBXPROJ" >&2
    exit 2
fi
echo "Resolved version $APP_VERSION build $APP_BUILD from pbxproj"

DMG_NAME="CLI-Pulse-${APP_VERSION}-${ARCH}.dmg"
DMG_OUT="$OUTPUT_DIR/$DMG_NAME"
APP_NAME="CLI Pulse.app"
APP_STAGING="$OUTPUT_DIR/staging"
APP_OUT="$APP_STAGING/$APP_NAME"

echo "=== build_devid_dmg.sh v1.19 ==="
echo "App version    : $APP_VERSION (build $APP_BUILD)"
echo "Arch           : $ARCH"
echo "Skip notarize  : $SKIP_NOTARIZE"
echo "Skip sign      : $SKIP_SIGN"
echo "Output dir     : $OUTPUT_DIR"
echo

run() {
    echo "+ $*"
    if [[ $DRY_RUN -eq 0 ]]; then
        "$@"
    fi
}

# === Step 1: Prerequisite check ===
require() {
    command -v "$1" >/dev/null 2>&1 || { echo "error: '$1' not found in PATH" >&2; exit 2; }
}
require xcodebuild
require hdiutil
require shasum
[[ -x "$BUILD_SIGNED_APP" ]] || { echo "error: $BUILD_SIGNED_APP missing or not executable" >&2; exit 2; }
[[ $SKIP_SIGN -eq 0 ]] && require codesign
[[ $SKIP_NOTARIZE -eq 0 ]] && require xcrun

if [[ $SKIP_SIGN -eq 0 ]]; then
    : "${DEV_ID_APP:?Set DEV_ID_APP env (e.g. 'Developer ID Application: Yuhe Ye (KHMK6Q3L3K)') or pass --skip-sign}"
fi

# The symbols of the last build may be the only ones of a DMG people have, and
# Step 2b replaces them.
NOT_SENT="$OUTPUT_DIR/SYMBOLS-NOT-SENT.txt"
if [[ $DRY_RUN -eq 0 && -e "$NOT_SENT" ]]; then
    echo "error: the crash symbols of the last build in $OUTPUT_DIR were not sent." >&2
    echo "       If anyone has that build, run the command in $NOT_SENT." >&2
    echo "       Then delete that file, or pass another --output-dir." >&2
    exit 2
fi
# Now, not after a build of 20 minutes.
if [[ $DRY_RUN -eq 0 && $NO_SENTRY -eq 0 ]]; then
    "$SEND_CRASH_SYMBOLS" --check || { echo "       For a test build, pass --no-sentry." >&2; exit 2; }
fi

# === Step 1b: Resolve notarytool credential mode (G8) ===
# Inline mode is preferred for CI (which can't access UI-created keychain
# profiles). Local mode uses the keychain profile created via
# `xcrun notarytool store-credentials`.
NOTARY_MODE="none"
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
    if [[ -n "${APPLE_NOTARY_USER:-}" ]] && [[ -n "${APPLE_NOTARY_APP_PASSWORD:-}" ]] && [[ -n "${APPLE_TEAM_ID:-}" ]]; then
        NOTARY_MODE="inline"
        echo "Notarytool mode: inline (CI-friendly: APPLE_NOTARY_USER / APPLE_NOTARY_APP_PASSWORD / APPLE_TEAM_ID)"
    else
        : "${NOTARY_PROFILE:=AC_NOTARY_PROFILE}"
        NOTARY_MODE="keychain"
        echo "Notarytool mode: keychain profile '$NOTARY_PROFILE'"
    fi
fi

# Helper: emit the right `xcrun notarytool` flags for the active mode.
notarytool_args() {
    if [[ "$NOTARY_MODE" == "inline" ]]; then
        printf -- "--apple-id %q --password %q --team-id %q" \
            "$APPLE_NOTARY_USER" "$APPLE_NOTARY_APP_PASSWORD" "$APPLE_TEAM_ID"
    else
        printf -- "--keychain-profile %q" "$NOTARY_PROFILE"
    fi
}

# === Step 2: Build the signed .app via build_signed_app.sh ===
# Its exit codes are its own (6 = no bundled tmux): any of them is a 3 here.
echo
echo "--- Step 2: Build signed .app (Release, Developer ID Application) ---"
SIGN_IDENTITY_FOR_INNER="${DEV_ID_APP:--}"
TIMESTAMP_FOR_INNER=""
if [[ $SKIP_SIGN -eq 0 ]]; then
    TIMESTAMP_FOR_INNER="1"
fi
run env \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY_FOR_INNER" \
    CODESIGN_TIMESTAMP="$TIMESTAMP_FOR_INNER" \
    DEVID_BUILD_FLAG=1 \
    "$BUILD_SIGNED_APP" Release "$APP_STAGING" \
    || { echo "error: build_signed_app.sh failed (exit $?)" >&2; exit 3; }

# build_signed_app.sh writes to $APP_STAGING/DerivedData/Build/Products/Release/CLI Pulse Bar.app
INNER_APP_PATH="$APP_STAGING/DerivedData/Build/Products/Release/CLI Pulse Bar.app"
if [[ $DRY_RUN -eq 0 ]] && [[ ! -d "$INNER_APP_PATH" ]]; then
    echo "error: build_signed_app.sh did not produce $INNER_APP_PATH" >&2
    exit 3
fi

# Hoist the .app out of DerivedData into the staging root so the DMG is
# clean. Rename "CLI Pulse Bar.app" → "CLI Pulse.app" for user-facing
# friendliness (the bundle's CFBundleName already says "CLI Pulse"; only
# the .app filename inherits the Xcode product name).
if [[ $DRY_RUN -eq 0 ]]; then
    rm -rf "$APP_OUT"
    cp -R "$INNER_APP_PATH" "$APP_OUT"
fi

# === Step 2b: Crash symbols ===
# Kept next to the DMG, and sent to Sentry unless --no-sentry (--skip-sign
# implies it: nobody gets such a build). Done here, BEFORE notarization:
# codesign and notarization do NOT change the Mach-O LC_UUID, so these symbols
# match the shipped binary exactly. A failed upload does not stop the build. It
# leaves the command that sends them, the last lines say so, and the exit code
# is 6.
SYMBOLS_SENT=0
if [[ $DRY_RUN -eq 0 ]]; then
    echo
    echo "--- Step 2b: crash symbols ---"
    DSYMS_DIR="$OUTPUT_DIR/dSYMs"
    rm -rf "$DSYMS_DIR"
    mkdir -p "$DSYMS_DIR"
    # build_signed_app.sh runs `xcodebuild build`, not `archive`, so the app's
    # and the frameworks' dSYMs are siblings of the .app in the Products dir.
    for dsym in "$(dirname "$INNER_APP_PATH")"/*.dSYM; do
        [[ -d "$dsym" ]] && cp -R "$dsym" "$DSYMS_DIR/"
    done
    if ! ls -d "$DSYMS_DIR"/*.dSYM >/dev/null 2>&1; then
        echo "error: the build has no *.dSYM, so no crash report of it could be read." >&2
        echo "       (Release must emit DEBUG_INFORMATION_FORMAT=dwarf-with-dsym.)" >&2
        exit 3
    fi

    SEND_COMMAND="$(printf '%q' "$SEND_CRASH_SYMBOLS") --project apple-macos --release $APP_VERSION+$APP_BUILD"
    if [[ $NO_SENTRY -eq 0 ]] && "$SEND_CRASH_SYMBOLS" --project apple-macos \
            --release "$APP_VERSION+$APP_BUILD" "$DSYMS_DIR"; then
        SYMBOLS_SENT=1
    elif [[ $SKIP_SIGN -eq 0 ]]; then
        # Relative to its own folder: it stays right when the folder is moved.
        {
            echo "Run this from the folder this file is in (the script is scripts/send_crash_symbols.sh of any checkout):"
            echo "$SEND_COMMAND dSYMs"
        } > "$NOT_SENT"
    fi
fi

# === Step 3: Notarize the .app ===
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
    echo
    echo "--- Step 3: notarytool submit (app) ---"
    APP_ZIP="$OUTPUT_DIR/app-for-notarize.zip"
    run rm -f "$APP_ZIP"
    # notarytool prefers a flat archive (zip) for upload, not a bundle.
    # `ditto -c -k --keepParent` produces the format Apple's notary
    # service expects, preserving extended attributes + symlinks.
    run ditto -c -k --keepParent "$APP_OUT" "$APP_ZIP"

    if [[ $DRY_RUN -eq 0 ]]; then
        eval "xcrun notarytool submit \"$APP_ZIP\" $(notarytool_args) --wait"
    else
        echo "+ (dry-run) xcrun notarytool submit ... --wait"
    fi
    run rm -f "$APP_ZIP"

    echo
    echo "--- Step 4: stapler staple (app) ---"
    run xcrun stapler staple "$APP_OUT"
fi

# === Step 5: Build the DMG ===
echo
echo "--- Step 5: hdiutil create DMG ---"
# UDZO = compressed read-only. HFS+ filesystem is more compatible than
# APFS for older macOS versions; CLI Pulse min OS is 13.0 (Ventura)
# which supports both, but HFS+ avoids potential mount issues on the
# fringe (e.g., user double-clicks on a 13.0 install with Time Machine
# from older). v1.19.x can polish the DMG layout (background image,
# /Applications symlink, .DS_Store positioning) — bare .app inside the
# DMG is functional for MVP.
run rm -f "$DMG_OUT"
if [[ $DRY_RUN -eq 0 ]]; then
    hdiutil create \
        -volname "CLI Pulse" \
        -srcfolder "$APP_OUT" \
        -ov \
        -format UDZO \
        -fs HFS+ \
        "$DMG_OUT"
fi

if [[ $DRY_RUN -eq 0 ]] && [[ ! -f "$DMG_OUT" ]]; then
    echo "error: hdiutil did not produce $DMG_OUT" >&2
    exit 4
fi

# === Step 6: Sign the DMG ===
if [[ $SKIP_SIGN -eq 0 ]]; then
    echo
    echo "--- Step 6: codesign DMG ---"
    run codesign --force --sign "$DEV_ID_APP" --timestamp "$DMG_OUT"
fi

# === Step 7: Notarize the DMG ===
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
    echo
    echo "--- Step 7: notarytool submit (dmg) ---"
    if [[ $DRY_RUN -eq 0 ]]; then
        eval "xcrun notarytool submit \"$DMG_OUT\" $(notarytool_args) --wait"
    else
        echo "+ (dry-run) xcrun notarytool submit ... --wait"
    fi

    echo
    echo "--- Step 8: stapler staple (dmg) ---"
    run xcrun stapler staple "$DMG_OUT"
fi

# === Step 9: spctl assess ===
if [[ $SKIP_SIGN -eq 0 ]] && [[ $SKIP_NOTARIZE -eq 0 ]] && [[ $DRY_RUN -eq 0 ]]; then
    echo
    echo "--- Step 9: spctl --assess ---"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_OUT" \
        || { echo "error: spctl rejected the DMG — see output above" >&2; exit 5; }
    # Also assess the staged .app standalone (caller may inspect both).
    spctl --assess --type exec --verbose=2 "$APP_OUT" \
        || { echo "error: spctl rejected the .app — see output above" >&2; exit 5; }
fi

# === Step 10: Manifest fragment ===
echo
echo "--- Step 10: Generate manifest fragment ---"
if [[ $DRY_RUN -eq 0 ]]; then
    SHA256="$(shasum -a 256 "$DMG_OUT" | awk '{print $1}')"
    echo "$SHA256  $DMG_NAME" > "$DMG_OUT.sha256"

    # NOTE: keep the LEGACY JasonYeYuhe/ path in the JSON below. The repo moved to the
    # cli-pulse org 2026-07-18, but every SHIPPED app pins this exact prefix in
    # UpdateVerifier.allowedURLPrefix — emitting the new org path would make shipped
    # apps REJECT the update. GitHub redirects the old URL so downloads still resolve.
    # Migration order: ship a dual-prefix verifier -> wait for adoption -> flip this.
    cat > "$OUTPUT_DIR/manifest-fragment-${ARCH}.json" <<EOF
{
  "version": "$APP_VERSION",
  "build": "$APP_BUILD",
  "channel": "devid",
  "arch": "$ARCH",
  "url": "https://github.com/JasonYeYuhe/cli-pulse-distrib/releases/download/app-v$APP_VERSION/$DMG_NAME",
  "sha256": "$SHA256",
  "size_bytes": $(stat -f%z "$DMG_OUT" 2>/dev/null || stat -c%s "$DMG_OUT"),
  "min_os_version": "13.0",
  "release_notes_url": "https://github.com/JasonYeYuhe/cli-pulse-distrib/releases/tag/app-v$APP_VERSION"
}
EOF
fi

echo
echo "=== build_devid_dmg.sh complete ==="
echo "App     : $APP_OUT"
echo "DMG     : $DMG_OUT"
[[ $DRY_RUN -eq 0 ]] && [[ -f "$DMG_OUT.sha256" ]] && cat "$DMG_OUT.sha256"
if [[ $SYMBOLS_SENT -eq 1 ]]; then
    echo "Crash symbols: sent"
elif [[ $DRY_RUN -eq 0 ]]; then
    echo "Crash symbols: NOT SENT. To send them: $SEND_COMMAND $(printf '%q' "$(cd "$DSYMS_DIR" && pwd)")"
    [[ $NO_SENTRY -eq 1 ]] || exit 6
fi
