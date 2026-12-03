#!/usr/bin/env bash
# Does a quiet keychain read stay quiet on THIS macOS?
#
# WHY THIS EXISTS
# ---------------
# CLI Pulse reads items of the login keychain that other apps wrote (Claude
# Code's login, a browser's Safe Storage key). When the item's access list does
# not name CLI Pulse, macOS asks, and the read waits for the answer. A refresh
# nobody started must never do that: on 2026-12-01 one waited 1 h 57 min.
#
# What keeps the dialog away is macOS's to change, and no test can see it. The
# first fix relied on the query flag kSecUseAuthenticationUIFail, every test
# passed, and on macOS 27.2.1 the flag does nothing for such an item. So this
# asks a real keychain, with the shipped code.
#
# WHAT IT DOES
#   1. Adds a throwaway item to the login keychain that trusts only
#      /usr/bin/security.
#   2. Compiles the shipped KeychainInteraction.swift with a small main, which
#      is not on the item's access list, and reads the item's secret 5 times in
#      quiet mode, with the query the app uses.
#   3. Passes when every read says errSecInteractionNotAllowed (-25308) within
#      2 s, and securityd logged no prompt for the program.
#   4. Deletes the item.
# It never touches a real item. Every step has a time limit.
#
# Run it by hand on a Mac, logged in and unlocked, before each Mac release and
# after a macOS update. When the check fails, a dialog naming
# "quiet-read-check" can be on screen: click Deny. CI cannot run it: a runner
# has nobody to see a dialog, and this must fail where one would show.
#
# It covers background reads only. What a read that MAY ask does (Refresh, with
# the dialog left open or answered) needs a person, and the app.
#
# Usage: scripts/check_keychain_quiet_read.sh
# Exit 0 = quiet. 1 = not quiet. 2 = could not check, which is not a pass.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore/KeychainInteraction.swift"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SERVICE="CLIPulse-quiet-read-check-$(uuidgen)"
ACCOUNT="throwaway"

cannot() { echo "CANNOT CHECK: $*" >&2; exit 2; }

[ "$(uname)" = "Darwin" ] || cannot "this needs a Mac"
[ -f "$SOURCE" ] || cannot "not found: $SOURCE"
# With the screen locked the login keychain can be locked too, and then a read
# fails whether or not the dialog is kept away.
if ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | grep '<true/>' > /dev/null; then
    cannot "the screen is locked"
fi

# bounded SECONDS COMMAND...: ends COMMAND with SIGALRM when the time is up.
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

TMP="$(mktemp -d)" || cannot "no temporary directory"
cleanup() {
    # A second Ctrl-C must not stop the deletion half-way.
    trap '' INT TERM HUP
    if bounded 20 /usr/bin/security find-generic-password -s "$SERVICE" -a "$ACCOUNT" "$KEYCHAIN" > /dev/null 2>&1; then
        bounded 20 /usr/bin/security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" "$KEYCHAIN" > /dev/null 2>&1 \
            || echo "LEFT BEHIND: delete \"$SERVICE\" in Keychain Access (login keychain)" >&2
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 2' INT TERM HUP

cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
import os
import Security

// Arguments: the throwaway item's service, and a line for the log to find again.
setvbuf(stdout, nil, _IONBF, 0)
guard CommandLine.arguments.count == 3,
      CommandLine.arguments[1].hasPrefix("CLIPulse-quiet-read-check-") else {
    print("usage: quiet-read-check <throwaway service> <marker>")
    exit(2)
}
let service = CommandLine.arguments[1]
let marker = CommandLine.arguments[2]

func read(_ key: CFString) -> (status: OSStatus, gotSomething: Bool, seconds: Double) {
    // As the app's quiet reads ask (ClaudeCredentials.readKeychainCredentials).
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        key as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
        kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
    ]
    var item: CFTypeRef?
    let start = DispatchTime.now().uptimeNanoseconds
    let status = KeychainInteraction.shared.copyMatching(query as CFDictionary, &item, mode: .quiet)
    return (status, item != nil, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
}

// A read that waits on a dialog cannot be cancelled; the program can.
DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
    print("FAIL: a read is still waiting after 15 s: macOS is asking. Click Deny.")
    exit(1)
}

var failed = false
// Control: the item is there, and quiet calls do reach the keychain. Its
// attributes are not behind its access list.
let attributes = read(kSecReturnAttributes)
if attributes.status != errSecSuccess || !attributes.gotSomething {
    print("FAIL: the item's attributes could not be read quietly: status \(attributes.status)")
    failed = true
}
for number in 1...5 {
    let secret = read(kSecReturnData)
    let quiet = secret.status == errSecInteractionNotAllowed && !secret.gotSomething && secret.seconds < 2
    print("\(quiet ? "ok  " : "FAIL"): quiet read \(number): status \(secret.status)"
        + "\(secret.gotSomething ? ", and it returned the secret" : ""), \(String(format: "%.3f", secret.seconds)) s")
    if !quiet { failed = true }
}
Logger(subsystem: "com.clipulse.quiet-read-check", category: "check").notice("\(marker, privacy: .public)")
exit(failed ? 1 : 0)
SWIFT

echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
PROGRAM="$TMP/quiet-read-check"
if ! bounded 300 xcrun swiftc -swift-version 5 -suppress-warnings -o "$PROGRAM" "$SOURCE" "$TMP/main.swift"; then
    cannot "KeychainInteraction.swift does not compile on its own"
fi

bounded 30 /usr/bin/security add-generic-password -s "$SERVICE" -a "$ACCOUNT" -w "$(uuidgen)" \
    -T /usr/bin/security "$KEYCHAIN" || cannot "the throwaway item could not be added"

MARKER="quiet-read-check $(uuidgen)"
STARTED="$(date -v-2S '+%Y-%m-%d %H:%M:%S')"
bounded 30 "$PROGRAM" "$SERVICE" "$MARKER"
READS=$?

# securityd writes a line for every dialog it shows, with the program's path.
# The same query has to find the program's own last line: an empty answer from
# a log that could not be read is not "no dialog".
: > "$TMP/log.txt"
PREDICATE="(process == \"securityd\" AND eventMessage CONTAINS \"displaying keychain prompt\") OR eventMessage CONTAINS \"$MARKER\""
LOGGED=0
for _ in 1 2 3 4 5 6; do
    sleep 2
    bounded 60 /usr/bin/log show --info --style compact --start "$STARTED" --predicate "$PREDICATE" \
        > "$TMP/log.raw" 2> "$TMP/log.err"
    # `log show` begins by repeating the predicate, which is no finding.
    grep -v '^Filtering the log data' "$TMP/log.raw" > "$TMP/log.txt"
    if grep -F "$MARKER" "$TMP/log.txt" > /dev/null; then LOGGED=1; break; fi
done

VERDICT=0
[ "$READS" = 0 ] || VERDICT=1
if grep -F "displaying keychain prompt" "$TMP/log.txt" | grep -F "quiet-read-check" > "$TMP/prompts.txt"; then
    echo "FAIL: securityd showed a dialog for the program:"
    cat "$TMP/prompts.txt"
    VERDICT=1
elif [ "$LOGGED" = 1 ]; then
    echo "ok  : securityd logged no dialog for the program"
elif [ "$READS" = 0 ]; then
    cat "$TMP/log.err" >&2
    cannot "the system log could not be read back, so it does not show that there was no dialog"
fi

if [ "$VERDICT" = 0 ]; then
    echo "QUIET: a background read of an item that does not trust CLI Pulse shows no dialog on this macOS."
else
    echo "NOT QUIET: do not ship a Mac build from this source."
fi
exit "$VERDICT"
