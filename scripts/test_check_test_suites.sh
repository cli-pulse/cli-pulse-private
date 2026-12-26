#!/bin/bash
# Positive and negative controls for check_test_suites.py.
#
# Only the first case reads the real repository. Every other one adds one
# invented test file to a throwaway tree that passes, and every negative case
# must exit with exactly 1 and name the line it is about.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$ROOT/scripts/check_test_suites.py"
CORE="CLI Pulse Bar/CLIPulseCore/Tests/CLIPulseCoreTests"
HELPER="HelperSwift/Tests/HelperKitTests"
TMP="$(mktemp -d)" && [ -d "$TMP" ] || exit 1
trap 'rm -rf "$TMP"' EXIT
T="$TMP/tree"

pass=0
fail=0

new_tree() {
    rm -rf "$T"
    mkdir -p "$T/$CORE" "$T/$HELPER"
    printf 'let name = "clipulse-tests-\\(UUID().uuidString)"\nlet store = UserDefaults(suiteName: name)\n' > "$T/$CORE/TestFiles.swift"
    printf 'defaults = UserDefaults(suiteName: TestFiles.suite("ATests"))!\n' > "$T/$CORE/ATests.swift"
    printf 'let sock = "s-\\(UUID().uuidString).sock"\n' > "$T/$HELPER/HTests.swift"
}

record() {
    if [ "$1" = ok ]; then echo "ok:   $2"; pass=$((pass + 1)); else echo "FAIL: $2"; fail=$((fail + 1)); fi
}

# expect_pass NAME [guard args...]
expect_pass() {
    local name="$1" out rc; shift
    out="$(python3 "$GUARD" "$@" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then record ok "$name"; else record bad "$name: rejected (exit $rc): $out"; fi
}

# expect_fail NAME NEEDLE: exit exactly 1, for the reason NEEDLE.
expect_fail() {
    local name="$1" needle="$2" out rc
    out="$(python3 "$GUARD" --root "$T" 2>&1)"; rc=$?
    if [ "$rc" -eq 1 ] && grep -qF -- "$needle" <<< "$out"; then
        record ok "$name"
    else
        record bad "$name: wanted exit 1 and '$needle', got exit $rc: $out"
    fi
}

# rejects NAME LINE <<< SOURCE: a new CLIPulseCore test file, rejected at LINE.
rejects() {
    new_tree; cat > "$T/$CORE/BTests.swift"
    expect_fail "$1" "$CORE/BTests.swift:$2: "
}

expect_pass "the repository as it is"

new_tree
expect_pass "the fixture, with its TestFiles.swift left out" --root "$T"

new_tree; cat > "$T/$CORE/BTests.swift" <<'SWIFT'
/// It was `UserDefaults(suiteName: "BTests-\(UUID().uuidString)")`.
suite = TestFiles.suite("BTests") // not suite = "BTests-\(UUID().uuidString)"
let store = UserDefaults(suiteName: suite)!
let group = UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard
let privacy = UserDefaults(suiteName: "\(suite!).privacy")!
let folder = "BTests-\(UUID().uuidString)"
XCTAssertTrue(source.contains(#"UserDefaults(suiteName: "BTests")"#))
SWIFT
expect_pass "the product's group, a name built on a suite's, a folder, comments and strings" --root "$T"

new_tree; cat > "$T/$CORE/BTests.swift" <<'SWIFT'
defaults = UserDefaults(suiteName: TestFiles.suite("BTests"))!
func files() { let suite = "a-folder-\(UUID().uuidString)" }
SWIFT
expect_pass "a folder called suite, next to a call of TestFiles.suite(" --root "$T"
new_tree; cat >> "$T/$CORE/BTests.swift" <<'SWIFT'
defaults = UserDefaults(suiteName: Fixtures.suite("BTests"))!
func files() { let suite = "a-folder-\(UUID().uuidString)" }
SWIFT
expect_pass "a folder called suite, next to a call of another function called suite(" --root "$T"

# Rule 1: a literal after `suiteName:`.
rejects "a literal with a UUID" 1 <<'SWIFT'
defaults = UserDefaults(suiteName: "BTests-\(UUID().uuidString)")!
SWIFT
rejects "the same over two lines" 2 <<'SWIFT'
defaults = UserDefaults(suiteName:
    "BTests-\(UUID().uuidString)")!
SWIFT
rejects "a literal that begins with a label and has a UUID" 1 <<'SWIFT'
return UserDefaults(suiteName: "\(label)-\(UUID().uuidString)")!
SWIFT
rejects "a fixed name of its own" 1 <<'SWIFT'
defaults = UserDefaults(suiteName: "BTests")!
SWIFT

# Rule 2: a literal with a UUID in a name that is passed on.
rejects "a name passed after suiteName:" 1 <<'SWIFT'
let suite = "BTests-\(UUID().uuidString)"
defaults = UserDefaults(suiteName: suite)!
SWIFT
rejects "the same over two lines, with a comment between" 3 <<'SWIFT'
suiteName =
    // one per test
    "BTests.\(UUID())"
defaults = UserDefaults(
    suiteName: suiteName)
SWIFT
rejects "a name with its type, passed after forName: only" 1 <<'SWIFT'
let name: String = "BTests.\(UUID().uuidString)"
defaults.removePersistentDomain(forName: name)
SWIFT
rejects "a property passed as Self.suite" 1 <<'SWIFT'
static let suite = "BTests-\(UUID().uuidString)"
defaults = UserDefaults(suiteName: Self.suite)!
SWIFT
rejects "a property passed as self.suite, after forName: only" 1 <<'SWIFT'
private let suite = "BTests-\(UUID().uuidString)"
defaults.removePersistentDomain(forName: self.suite)
SWIFT
rejects "a property passed with its class's name" 1 <<'SWIFT'
static let suite = "BTests-\(UUID().uuidString)"
defaults = UserDefaults(suiteName: BTests.suite)!
SWIFT

new_tree; printf 'let suite = "h-\\(UUID().uuidString)"\nlet store = UserDefaults(suiteName: suite)\n' >> "$T/$HELPER/HTests.swift"
expect_fail "the HelperSwift tests are read too" "$HELPER/HTests.swift:2: "

# Looking in the wrong place is no pass.
new_tree; rm "$T/$CORE/ATests.swift"; printf 'import XCTest\n' > "$T/$CORE/BTests.swift"
expect_fail "no TestFiles.suite( anywhere" "no TestFiles.suite( found"
new_tree; rm -r "$T/HelperSwift"
expect_fail "a folder that is not there" "HelperSwift/Tests: no Swift file found"

echo "test_check_test_suites: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
