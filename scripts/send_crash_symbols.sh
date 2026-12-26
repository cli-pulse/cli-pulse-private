#!/bin/bash
# Sends the crash symbols (*.dSYM) of one build to Sentry, so that its crash
# reports name functions and lines, and marks the release as finished there.
#
# build_devid_dmg.sh and CLI Pulse Bar/scripts/build-appstore.sh call it. By
# hand it sends the symbols of a build made with --no-sentry, or while Sentry
# could not be reached: signing, notarizing and stapling do not change what the
# symbols match, and sending the same ones twice does no harm.
#
# usage: send_crash_symbols.sh --project apple-macos|apple-ios --release VERSION+BUILD DIR
#        send_crash_symbols.sh --check
# DIR is the folder that holds the *.dSYM. --check only looks whether sentry-cli
# and the token are there; it sends nothing.
#
# exit: 0 sent (or the check passed), 1 wrong arguments, 2 sentry-cli or the
#       token is missing, 3 no *.dSYM in DIR, 4 the upload failed.
set -uo pipefail

SENTRY_ORG="jason-yeyuhe"

# --project is a slug. iPhone and Watch share apple-ios (id 4511263241601024),
# told apart by the platform_family tag; the Mac is apple-macos. Android sends
# its own, through the Sentry Gradle plugin.
#
# ⚠️ A slug HAS CHANGED before and silently broke uploads twice: after the
# iPhone's became `apple-ios`, the stale value 400'd with "Project not found" and
# dSYMs stopped uploading for iOS/watchOS while the build still reported success
# (caught 2026-07-27, 1.43.0). sentry-cli --project takes the SLUG, not the
# display name. Re-verify with `sentry-cli projects list --org jason-yeyuhe`
# (needs a token with project:read, not the upload-only one below).

# The token: $SENTRY_AUTH_TOKEN, else the line `SENTRY_AUTH_TOKEN=sntrys_...` of
# this file outside the repo (chmod 600). Its scope is `org:ci`: enough for
# `debug-files upload` and `releases finalize`, not for anything destructive.
# Generate at https://jason-yeyuhe.sentry.io/settings/auth-tokens/ if missing.
# Nothing here may print it.
SENTRY_AUTH_TOKEN_FILE="$HOME/Library/Application Support/CLI-Pulse-Secrets/sentry-cli-auth-token-2026-04-29.txt"

usage() {
    echo "error: $1" >&2
    echo "usage: $0 --project apple-macos|apple-ios --release VERSION+BUILD DIR" >&2
    echo "       $0 --check" >&2
    exit 1
}

CHECK=0
PROJECT=""
RELEASE=""
DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1; shift ;;
        --project) [ $# -ge 2 ] || usage "--project needs a value"; PROJECT="$2"; shift 2 ;;
        --release) [ $# -ge 2 ] || usage "--release needs a value"; RELEASE="$2"; shift 2 ;;
        -*) usage "unknown argument: $1" ;;
        *) [ -z "$DIR" ] || usage "more than one folder: $DIR and $1"; DIR="$1"; shift ;;
    esac
done
if [ "$CHECK" -eq 1 ]; then
    [ -z "$PROJECT$RELEASE$DIR" ] || usage "--check takes nothing else"
else
    case "$PROJECT" in apple-macos|apple-ios) ;; *) usage "--project must be apple-macos or apple-ios" ;; esac
    [[ "$RELEASE" =~ ^[0-9]+(\.[0-9]+)+\+[0-9]+$ ]] || usage "--release must be VERSION+BUILD, like 1.68.0+129"
    [ -n "$DIR" ] || usage "no folder given"
fi

if ! command -v sentry-cli >/dev/null 2>&1; then
    echo "error: crash symbols cannot be sent: sentry-cli is not installed." >&2
    echo "       Install: brew install getsentry/tools/sentry-cli" >&2
    exit 2
fi
if [ -z "${SENTRY_AUTH_TOKEN:-}" ] && [ -f "$SENTRY_AUTH_TOKEN_FILE" ]; then
    SENTRY_AUTH_TOKEN="$(grep -E '^SENTRY_AUTH_TOKEN=' "$SENTRY_AUTH_TOKEN_FILE" | head -1 | cut -d= -f2-)"
fi
if [ -z "${SENTRY_AUTH_TOKEN:-}" ]; then
    echo "error: crash symbols cannot be sent: there is no Sentry token." >&2
    echo "       Set SENTRY_AUTH_TOKEN, or put it in: $SENTRY_AUTH_TOKEN_FILE" >&2
    exit 2
fi
export SENTRY_AUTH_TOKEN
if [ "$CHECK" -eq 1 ]; then
    echo "OK: sentry-cli and its token are there."
    exit 0
fi

if ! ls -d "$DIR"/*.dSYM >/dev/null 2>&1; then
    echo "error: no *.dSYM in $DIR" >&2
    echo "       (Release must emit DEBUG_INFORMATION_FORMAT=dwarf-with-dsym.)" >&2
    exit 3
fi

echo "  ↗ Uploading dSYMs to Sentry (org=$SENTRY_ORG project=$PROJECT)..."
if ! sentry-cli debug-files upload \
        --org "$SENTRY_ORG" \
        --project "$PROJECT" \
        --include-sources \
        "$DIR" 2>&1 | sed 's/^/    /'; then
    echo "error: the dSYM upload failed; see above." >&2
    exit 4
fi
echo "  ✓ dSYMs uploaded"

# Finalize the release so that Sentry says "first seen in <version>" correctly.
# Again for the same version, it is a no-op.
SENTRY_RELEASE="cli-pulse@$RELEASE"
echo "  ↗ Finalizing Sentry release $SENTRY_RELEASE for project $PROJECT..."
for step in new finalize; do
    sentry-cli releases --org "$SENTRY_ORG" --project "$PROJECT" \
        "$step" "$SENTRY_RELEASE" 2>&1 | sed 's/^/    /' \
        || echo "  note: 'releases $step' failed; the symbols themselves are there."
done
exit 0
