#!/bin/bash
# Tests scripts/send_crash_symbols.sh and the two build scripts that call it,
# offline.
#
# WHY THIS EXISTS
# ---------------
# Until 1.67 a missing sentry-cli, a missing token or a failed upload was one
# warning line in 20 minutes of build output, with exit code 0. A wrong project
# name lost the crash symbols of released builds that way twice. And
# `build-appstore.sh ios --uplod` built for 20 minutes and uploaded nothing,
# after it had removed the last archives with their symbols.
#
# So this runs the real scripts in a throwaway tree, with stand-ins for
# sentry-cli, xcodebuild and the Mac's signing tools that write down how they
# were called. It never runs the real ones: the environment is empty but for
# the values below, HOME is a temporary folder, and the stand-ins come first on
# PATH.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)" && [ -d "$TMP" ] || exit 1
trap 'rm -rf "$TMP"' EXIT

TREE="$TMP/a tree"   # with a space, as a checkout can have
BAR="$TREE/CLI Pulse Bar"
SEND="$TREE/scripts/send_crash_symbols.sh"
DMG_SCRIPT="$TREE/scripts/build_devid_dmg.sh"
STORE_SCRIPT="$BAR/scripts/build-appstore.sh"
STORE="$BAR/build/appstore"
OUTDIR="$TMP/dmg out"
CALLS="$TMP/calls.log"
FAKEHOME="$TMP/home"
TOKEN_FILE="$FAKEHOME/Library/Application Support/CLI-Pulse-Secrets/sentry-cli-auth-token-2026-04-29.txt"
TOKEN="sntrys_invented-for-this-test"

# ── the stand-ins ───────────────────────────────────────────────────────────
BIN="$TMP/bin"
SENTRYBIN="$TMP/bin-sentry"
mkdir -p "$BIN" "$SENTRYBIN"

# sentry-cli: refuses a call without the token, as the real one does, and one
# without symbols in the folder (the real one only prints a line and exits 0, so
# the script has to look itself). FAKE_SENTRY=down fails the upload, norelease
# the rest.
cat > "$SENTRYBIN/sentry-cli" <<'SH2'
#!/bin/bash
echo "sentry-cli $*" >> "$CALLS"
[ "${SENTRY_AUTH_TOKEN:-}" = "$WANT_TOKEN" ] || { echo "error: not signed in"; exit 1; }
case "$1" in
    debug-files)
        [ "${FAKE_SENTRY:-}" != down ] || { echo "error: API request failed"; exit 1; }
        for last in "$@"; do :; done
        ls -d "$last"/*.dSYM >/dev/null || exit 1 ;;
    releases) [ "${FAKE_SENTRY:-}" != norelease ] || { echo "error: no such release"; exit 1; } ;;
esac
SH2
# xcodebuild: the version, an archive with one dSYM (FAKE_DSYM=none: without),
# an export or upload that only creates its folder.
cat > "$BIN/xcodebuild" <<'SH2'
#!/bin/bash
echo "xcodebuild $*" >> "$CALLS"
kind=""; archive=""; export=""; plist=""
while [ $# -gt 0 ]; do
    case "$1" in
        -showBuildSettings) kind=settings ;;
        archive) kind=archive ;;
        -exportArchive) kind=export ;;
        -archivePath) archive="$2"; shift ;;
        -exportPath) export="$2"; shift ;;
        -exportOptionsPlist) plist="$2"; shift ;;
    esac
    shift
done
case "$kind" in
    settings) echo '[{"buildSettings": {"MARKETING_VERSION": "9.8.7", "CURRENT_PROJECT_VERSION": "654"}}]' ;;
    archive)
        login="$archive/Products/Applications/CLI Pulse Bar.app/Contents/Library/LoginItems/CLIPulseHelper.app/Contents/MacOS"
        mkdir -p "$archive/dSYMs" "$login"
        printf '#!/bin/sh\n' > "$login/CLIPulseHelper"; chmod +x "$login/CLIPulseHelper"
        [ "${FAKE_DSYM:-}" = none ] || mkdir "$archive/dSYMs/App.app.dSYM" ;;
    export)
        mkdir -p "$export"
        if grep -q '<string>upload</string>' "$plist"; then echo "UPLOADED $(basename "$archive")" >> "$CALLS"; fi ;;
esac
SH2
cat > "$BIN/hdiutil" <<'SH2'
#!/bin/bash
echo "hdiutil $*" >> "$CALLS"
for last in "$@"; do :; done
echo dmg > "$last"
SH2
cat > "$BIN/codesign" <<'SH2'
#!/bin/bash
echo "codesign $*" >> "$CALLS"
echo '<key>com.apple.security.app-sandbox</key><true/><key>com.apple.developer.applesignin</key>'
SH2
cat > "$BIN/security" <<'SH2'
#!/bin/bash
echo "security $*" >> "$CALLS"
echo '<key>com.apple.developer.applesignin</key>'
SH2
# Never needed here; on a Mac the real ones would be next on PATH.
for tool in xcrun spctl ditto notarytool; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 1\n' "$tool" > "$BIN/$tool"
done
chmod +x "$BIN"/* "$SENTRYBIN"/*

WITH="$SENTRYBIN:$BIN:/usr/bin:/bin"
WITHOUT="$BIN:/usr/bin:/bin"
if (PATH="$WITHOUT"; hash -r; command -v sentry-cli >/dev/null); then
    echo "FAIL: a real sentry-cli is in /usr/bin or /bin; these cases would reach it"
    exit 1
fi

# ── the tree ────────────────────────────────────────────────────────────────
# fresh: the scripts under test, a project file, the token in its file, no build.
fresh() {
    rm -rf "$TREE" "$OUTDIR" "$FAKEHOME" "$TMP/moved"
    : > "$CALLS"
    mkdir -p "$TREE/scripts" "$BAR/scripts" "$BAR/CLI Pulse Bar.xcodeproj" "$(dirname "$TOKEN_FILE")"
    cp "$ROOT/scripts/send_crash_symbols.sh" "$ROOT/scripts/build_devid_dmg.sh" "$TREE/scripts/"
    cp "$ROOT/CLI Pulse Bar/scripts/build-appstore.sh" "$BAR/scripts/"
    printf '\t\tMARKETING_VERSION = 9.8.7;\n\t\tCURRENT_PROJECT_VERSION = 654;\n' \
        > "$BAR/CLI Pulse Bar.xcodeproj/project.pbxproj"
    printf 'The token for uploads.\nSENTRY_AUTH_TOKEN=%s\n' "$TOKEN" > "$TOKEN_FILE"
    : > "$TMP/key.p8"
    # build_signed_app.sh: an app and one dSYM where the real one puts them.
    cat > "$TREE/scripts/build_signed_app.sh" <<'SH2'
#!/bin/bash
echo "build_signed_app.sh $*" >> "$CALLS"
[ -z "${FAKE_BUILD_EXIT:-}" ] || exit "$FAKE_BUILD_EXIT"
products="$2/DerivedData/Build/Products/Release"
mkdir -p "$products/CLI Pulse Bar.app/Contents"
[ "${FAKE_DSYM:-}" = none ] || mkdir -p "$products/CLI Pulse Bar.app.dSYM" "$products/Sentry.framework.dSYM"
SH2
    chmod +x "$TREE/scripts/build_signed_app.sh"
}

# run PATH [NAME=VALUE...] COMMAND...: with nothing else in the environment.
rc=0
run() {
    local path="$1"; shift
    env -i PATH="$path" HOME="$FAKEHOME" TMPDIR="$TMP" CALLS="$CALLS" WANT_TOKEN="$TOKEN" \
        ASC_KEY_PATH="$TMP/key.p8" DEV_ID_APP=x "$@" > "$TMP/out" 2>&1
    rc=$?
}

pass=0
fail=0
# check NAME COMMAND...: the command must succeed.
check() {
    local name="$1"; shift
    if "$@"; then
        echo "ok:   $name"; pass=$((pass + 1))
    else
        echo "FAIL: $name (exit $rc)"; sed 's/^/        /' "$TMP/out" "$CALLS"; fail=$((fail + 1))
    fi
}
code() { [ "$rc" -eq "$1" ]; }
says() { grep -qF -- "$1" "$TMP/out"; }
no() { ! "$@"; }
called() { grep -qF -- "$1" "$CALLS"; }
# sentry_calls EXPECTED: exactly these calls, in this order.
sentry_calls() { [ "$(grep '^sentry-cli' "$CALLS")" = "$1" ]; }
# sent PROJECT FOLDER: the three calls that send one build.
sent() {
    echo "sentry-cli debug-files upload --org jason-yeyuhe --project $1 --include-sources $2
sentry-cli releases --org jason-yeyuhe --project $1 new cli-pulse@9.8.7+654
sentry-cli releases --org jason-yeyuhe --project $1 finalize cli-pulse@9.8.7+654"
}
# run_note FOLDER: does what SYMBOLS-NOT-SENT.txt says, in the folder it is in.
run_note() {
    : > "$CALLS"
    (cd "$1" && sed 1d SYMBOLS-NOT-SENT.txt > "$TMP/command") && run "$WITH" bash -c 'cd "$1" && bash "$2"' _ "$1" "$TMP/command"
}

# ── send_crash_symbols.sh ───────────────────────────────────────────────────
fresh; mkdir -p "$TMP/moved/x y/App.dSYM" "$TMP/moved/empty"
symbols="$TMP/moved/x y"
send() { run "$1" "$SEND" --project apple-ios --release 9.8.7+654 "$2"; }

send "$WITH" "$symbols"
check "send: exit 0" code 0
check "send: uploads, then creates and finalizes the release" sentry_calls "$(sent apple-ios "$symbols")"
check "send: the token is never printed, nor passed as an argument" no grep -qF "$TOKEN" "$TMP/out" "$CALLS"
rm "$TOKEN_FILE"
run "$WITH" SENTRY_AUTH_TOKEN="$TOKEN" "$SEND" --project apple-ios --release 9.8.7+654 "$symbols"
check "send: SENTRY_AUTH_TOKEN works without the file" code 0
: > "$CALLS"; send "$WITH" "$symbols"
check "send: no token is exit 2, and nothing is called" test "$rc:$(cat "$CALLS")" = "2:"
run "$WITH" "$SEND" --check
check "send: --check finds that out" code 2

fresh; mkdir -p "$symbols/App.dSYM" "$TMP/moved/empty"
run "$WITH" "$SEND" --check
check "send: --check passes and calls nothing" test "$rc:$(cat "$CALLS")" = "0:"
send "$WITHOUT" "$symbols"
check "send: no sentry-cli is exit 2" code 2
send "$WITH" "$TMP/moved/empty"
check "send: no *.dSYM is exit 3, and nothing is called" test "$rc:$(cat "$CALLS")" = "3:"
run "$WITH" FAKE_SENTRY=down "$SEND" --project apple-ios --release 9.8.7+654 "$symbols"
check "send: a failed upload is exit 4" code 4
check "send: ... and makes no release" no called "sentry-cli releases"
check "send: ... and does not print the token" no grep -qF "$TOKEN" "$TMP/out" "$CALLS"
run "$WITH" FAKE_SENTRY=norelease "$SEND" --project apple-ios --release 9.8.7+654 "$symbols"
check "send: a release that cannot be made is only a note" code 0
check "send: ... which is printed" says "'releases finalize' failed"
: > "$CALLS"
while read -r args; do
    # shellcheck disable=SC2086 — the words are the arguments
    run "$WITH" "$SEND" $args
    check "send: wrong arguments are exit 1: ${args:-(none)}" code 1
done <<'CASES'

--project apple-tv --release 9.8.7+654 .
--project apple-ios --release 9.8.7 .
--project apple-ios --release 9.8.7+654
--project apple-ios --release 9.8.7+654 . extra
--project apple-ios --release
--check --project apple-ios
--dry-run
CASES
check "send: ... and nothing is called" test ! -s "$CALLS"

# ── build-appstore.sh ───────────────────────────────────────────────────────
old_archive() { mkdir -p "$STORE/CLIPulse-iOS.xcarchive/dSYMs/Old.dSYM"; }
old_is_there() { [ -d "$STORE/CLIPulse-iOS.xcarchive/dSYMs/Old.dSYM" ]; }
note="$STORE/SYMBOLS-NOT-SENT.txt"

# With a sentry-cli that works, a build does what it did in 1.67: the same calls
# in the same order, each archive to its own project, exit 0.
fresh; old_archive
run "$WITH" "$STORE_SCRIPT" all --upload
check "store: all --upload is exit 0" code 0
check "store: ... sends the Mac's and the iPhone's symbols" \
    sentry_calls "$(sent apple-macos "$STORE/CLIPulseBar-macOS.xcarchive/dSYMs")
$(sent apple-ios "$STORE/CLIPulse-iOS.xcarchive/dSYMs")"
check "store: ... each before its upload" test "$(grep -E 'debug-files|^UPLOADED' "$CALLS" | awk '{print $1}' | tr '\n' ' ')" \
    = "sentry-cli UPLOADED sentry-cli UPLOADED "
check "store: ... says so, and leaves no note" eval 'says "Crash symbols: sent" && [ ! -e "$note" ]'
check "store: ... and removed the last build first, as before" no old_is_there

# --upload with a Sentry that does not answer: Apple gets the build.
fresh
run "$WITH" FAKE_SENTRY=down "$STORE_SCRIPT" ios --upload
check "store: a failed send does not stop the upload" called "UPLOADED CLIPulse-iOS.xcarchive"
check "store: ... but the exit code is 6" code 6
check "store: ... and the last lines say so" says "Crash symbols: NOT SENT. To send them:"
mv "$STORE" "$TMP/moved"
run_note "$TMP/moved"
check "store: ... the command in the note works, also after the folder was moved" code 0
check "store: ... and sends the archive's symbols" sentry_calls "$(sent apple-ios CLIPulse-iOS.xcarchive/dSYMs)"

fresh
run "$WITH" FAKE_SENTRY=down "$STORE_SCRIPT" --upload
check "store: with two archives not sent, exit 6" code 6
run_note "$STORE"
check "store: ... and the note sends both" \
    sentry_calls "$(sent apple-macos CLIPulseBar-macOS.xcarchive/dSYMs)
$(sent apple-ios CLIPulse-iOS.xcarchive/dSYMs)"

: > "$CALLS"
run "$WITH" "$STORE_SCRIPT" macos
check "store: the next build stops while the note is there" code 2
check "store: ... before xcodebuild, with the archives in place" \
    eval '[ ! -s "$CALLS" ] && [ -d "$STORE/CLIPulse-iOS.xcarchive/dSYMs/App.app.dSYM" ]'
run "$WITH" "$STORE_SCRIPT" macos --no-sentry
check "store: ... also with --no-sentry" code 2

# An archive without symbols is a broken build, not a Sentry that is down: no
# command could send them later.
fresh
run "$WITH" FAKE_DSYM=none "$STORE_SCRIPT" ios --upload
check "store: an archive without symbols stops before the upload" \
    eval 'code 1 && says "the archive has no *.dSYM" && ! called UPLOADED && [ ! -e "$note" ]'
run "$WITHOUT" FAKE_DSYM=none "$STORE_SCRIPT" ios --no-sentry
check "store: ... also with --no-sentry, without a command that cannot work" \
    eval 'code 1 && says "the archive has no *.dSYM" && no says "To send them"'

fresh; old_archive
while read -r args; do
    # shellcheck disable=SC2086
    run "$WITH" "$STORE_SCRIPT" $args
    check "store: refused with exit 1: $args" code 1
done <<'CASES'
ios --uplod
foo
ios macos
--upload --no-sentry
CASES
check "store: ... before the last archive is removed and xcodebuild is called" eval 'old_is_there && [ ! -s "$CALLS" ]'
run "$WITHOUT" "$STORE_SCRIPT" ios --upload
check "store: no sentry-cli is exit 2, before anything is removed or built" eval 'code 2 && old_is_there && [ ! -s "$CALLS" ]'

run "$WITHOUT" "$STORE_SCRIPT" --no-sentry ios
check "store: --no-sentry builds without sentry-cli, exit 0" eval 'code 0 && called "xcodebuild archive"'
check "store: ... prints how to send them, and leaves no note" eval 'says "Crash symbols: NOT SENT." && [ ! -e "$note" ]'
run "$WITH" "$STORE_SCRIPT" ios --no-sentry
check "store: --no-sentry never calls sentry-cli" no called sentry-cli

# ── build_devid_dmg.sh ──────────────────────────────────────────────────────
dmg() { local path="$1"; shift; run "$path" "$@" --skip-notarize --output-dir "$OUTDIR"; }
note="$OUTDIR/SYMBOLS-NOT-SENT.txt"
dmg_name="$(uname -m | sed 's/aarch64/arm64/')"
dmg_name="CLI-Pulse-9.8.7-$dmg_name.dmg"
finished() { [ -f "$OUTDIR/$dmg_name" ] && [ -f "$OUTDIR/$dmg_name.sha256" ] && [ -d "$OUTDIR/dSYMs/CLI Pulse Bar.app.dSYM" ]; }

fresh
dmg "$WITH" "$DMG_SCRIPT"
check "dmg: a signed build is exit 0" code 0
check "dmg: ... sends its symbols" sentry_calls "$(sent apple-macos "$OUTDIR/dSYMs")"
check "dmg: ... every one the build made" test -d "$OUTDIR/dSYMs/Sentry.framework.dSYM"
check "dmg: ... is finished, says so, and leaves no note" eval 'finished && says "Crash symbols: sent" && [ ! -e "$note" ]'

fresh
dmg "$WITH" FAKE_SENTRY=down "$DMG_SCRIPT"
check "dmg: a failed send is exit 6" code 6
check "dmg: ... with the DMG, its sha256 and the symbols there" finished
check "dmg: ... and the last line says so" eval 'tail -1 "$TMP/out" | grep -q "^Crash symbols: NOT SENT. To send them: "'
touch "$OUTDIR/dSYMs/mark"; : > "$CALLS"
dmg "$WITH" "$DMG_SCRIPT"
check "dmg: the next build stops while the note is there" code 2
check "dmg: ... before anything is built, with the symbols in place" eval '[ ! -s "$CALLS" ] && [ -e "$OUTDIR/dSYMs/mark" ]'
mv "$OUTDIR" "$TMP/moved"
run_note "$TMP/moved"
check "dmg: ... the command in the note works, also after the folder was moved" \
    eval 'code 0 && sentry_calls "$(sent apple-macos dSYMs)"'

fresh
dmg "$WITH" "$DMG_SCRIPT" --no-sentry
check "dmg: --no-sentry is exit 0, with a note" eval 'code 0 && finished && [ -s "$note" ]'
check "dmg: ... and never calls sentry-cli" no called sentry-cli

fresh
dmg "$WITHOUT" "$DMG_SCRIPT"
check "dmg: no sentry-cli is exit 2, before anything is built" eval 'code 2 && [ ! -s "$CALLS" ]'
dmg "$WITHOUT" "$DMG_SCRIPT" --skip-sign
check "dmg: --skip-sign needs no sentry-cli and leaves no note" eval 'code 0 && finished && [ ! -e "$note" ]'
echo x > "$note"
dmg "$WITHOUT" "$DMG_SCRIPT" --dry-run
check "dmg: --dry-run neither needs sentry-cli nor minds a note" eval 'code 0 && ! called sentry-cli'

fresh
dmg "$WITH" FAKE_DSYM=none "$DMG_SCRIPT"
check "dmg: a build without symbols is exit 3" code 3
fresh
dmg "$WITH" FAKE_BUILD_EXIT=6 "$DMG_SCRIPT"
check "dmg: build_signed_app.sh's own exit 6 is not taken for a finished DMG" code 3
run "$WITH" "$DMG_SCRIPT" --help
check "dmg: --help shows the options and every exit code" \
    eval 'says "[--no-sentry]" && says "  6  the DMG is finished" && no says "set -euo"'

echo
echo "test_send_crash_symbols: $pass passed, $fail failed."
[ "$fail" -eq 0 ]
