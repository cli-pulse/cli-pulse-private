#!/bin/bash
# Positive and negative controls for check_prices_version.sh.
#
# The fixtures are invented and pinned at 1.67, so the next version bump cannot
# turn a case into a no-op; only the first case reads the real repository. Every
# negative case must exit with exactly 1 and name its reason, and every mutation
# must change the file, or the case proves nothing.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$ROOT/scripts/check_prices_version.sh"
TMP="$(mktemp -d)" && [ -d "$TMP" ] || exit 1
trap 'rm -rf "$TMP"' EXIT

CASE="$TMP/case"
PBX="$CASE/CLI Pulse Bar/CLI Pulse Bar.xcodeproj/project.pbxproj"
SOURCES="$CASE/CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore"
CLAUDE="$SOURCES/ClaudePricingTable.swift"
CODEX="$SOURCES/CodexPricingTable.swift"
LINE="Prices compared with the vendor's page for CLI Pulse 1.67 on 2026-12-23."

pass=0
fail=0

build_fixture() {
    rm -rf "$CASE"
    mkdir -p "$(dirname "$PBX")" "$SOURCES"
    printf '\t\t\t\tMARKETING_VERSION = 1.67.0;\n\t\t\t\tMARKETING_VERSION = 1.67.0;\n' > "$PBX"
    printf 'import Foundation\n\n/// List prices.\n///\n/// %s\npublic enum ClaudePricingTable {}\n' "$LINE" > "$CLAUDE"
    printf '// List prices.\n// %s\nimport Foundation\n' "$LINE" > "$CODEX"
}

record() {
    if [ "$1" = ok ]; then echo "ok:   $2"; pass=$((pass + 1)); else echo "FAIL: $2"; fail=$((fail + 1)); fi
}

# expect_pass NAME [guard args...]
expect_pass() {
    local name="$1" out rc; shift
    out="$(bash "$GUARD" "$@" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then record ok "$name"; else record bad "$name: rejected (exit $rc): $out"; fi
}

# expect_fail NAME NEEDLE: exit exactly 1, for the reason NEEDLE.
expect_fail() {
    local name="$1" needle="$2" out rc
    out="$(bash "$GUARD" --root "$CASE" 2>&1)"; rc=$?
    if [ "$rc" -eq 1 ] && grep -qF -- "$needle" <<< "$out"; then
        record ok "$name"
    else
        record bad "$name: wanted exit 1 and '$needle', got exit $rc: $out"
    fi
}

# mutate NAME FILE OLD NEW: a fresh fixture with every OLD in FILE replaced.
# Python, not `sed -i`, which differs between macOS and Linux.
mutate() {
    build_fixture
    python3 - "$2" "$3" "$4" <<'PY' || { record bad "$1: the mutation was a no-op"; return 1; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
open(path, "w").write(text.replace(old, new))
sys.exit(old not in text or old == new)
PY
}

expect_pass "the real repository"
build_fixture
expect_pass "both tables compared for this version" --root "$CASE"
mutate "patch release" "$PBX" "1.67.0;" "1.67.2;" \
    && expect_pass "a patch release asks for nothing" --root "$CASE"

mutate "next version" "$PBX" "1.67.0;" "1.68.0;" \
    && expect_fail "the next version, tables not compared" "ClaudePricingTable.swift was last compared for CLI Pulse 1.67, but MARKETING_VERSION is 1.68.0"
mutate "only one table" "$CODEX" "Pulse 1.67 on" "Pulse 1.66 on" \
    && expect_fail "only the Claude table compared" "CodexPricingTable.swift was last compared for CLI Pulse 1.66"
mutate "1.6 is not 1.67" "$CLAUDE" "Pulse 1.67 on" "Pulse 1.6 on" \
    && expect_fail "1.6 is not 1.67" "was last compared for CLI Pulse 1.6,"
for table in "$CLAUDE" "$CODEX"; do
    name="$(basename "$table")"
    mutate "$name: missing" "$table" "$LINE" "Prices are list prices." \
        && expect_fail "$name: the line is missing" "$name has no header line"
    mutate "$name: twice" "$table" "// $LINE" "// $LINE"$'\n'"// $LINE" \
        && expect_fail "$name: the line is there twice" "$name has more than one header line"
    mutate "$name: bad date" "$table" "2026-12-23" "2026-13-23" \
        && expect_fail "$name: a date that does not exist" "2026-13-23 is not a date"
done
mutate "trailing words" "$CLAUDE" "2026-12-23." "2026-12-23, mostly." \
    && expect_fail "words after the date" "it must be: Prices compared with"
mutate "three-part version" "$CLAUDE" "Pulse 1.67 on" "Pulse 1.67.0 on" \
    && expect_fail "a three-part version" "it must be: Prices compared with"
mutate "two versions" "$PBX" $'1.67.0;\n\t\t\t\tMARKETING_VERSION = 1.67.0;' $'1.67.0;\n\t\t\t\tMARKETING_VERSION = 1.68.0;' \
    && expect_fail "the project has two versions" "is not one X.Y or X.Y.Z"
build_fixture; rm "$PBX"
expect_fail "no Xcode project" "no Xcode project at"
build_fixture; rm "$CODEX"
expect_fail "no Codex table" "no price table at"

for args in "--root" "--bogus"; do
    out="$(bash "$GUARD" "$args" 2>&1)"; rc=$?
    if [ "$rc" -eq 2 ] && grep -qF "usage:" <<< "$out"; then
        record ok "usage: $args"
    else
        record bad "usage: $args: wanted exit 2 and a usage line, got exit $rc: $out"
    fi
done

echo
echo "test_check_prices_version: $pass passed, $fail failed."
[ "$fail" -eq 0 ]
