#!/usr/bin/env bash
# Tests for check-versions.sh, against small throwaway repositories.
#
# What matters besides the comparison itself: running it must not shorten the
# history of the clone it runs in. It fetched with --depth=1 everywhere, which
# turned a developer's full clone (and every worktree sharing it) into a shallow one.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/check-versions.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; failures=$((failures + 1)); }
check() { # name, expected, actual
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

g() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }

write_tree() { # dir, apple version, android version, versionCode
  mkdir -p "$1/CLI Pulse Bar/CLI Pulse Bar.xcodeproj" "$1/android/app" "$1/scripts"
  printf '\t\t\t\tMARKETING_VERSION = %s;\n' "$2" > "$1/CLI Pulse Bar/CLI Pulse Bar.xcodeproj/project.pbxproj"
  printf '        versionCode = %s\n        versionName = "%s"\n' "$4" "$3" > "$1/android/app/build.gradle.kts"
  cp "$script" "$1/scripts/check-versions.sh"
}

commit() { # dir, message
  g -C "$1" add -A && g -C "$1" commit -q --allow-empty -m "$2"
}

run() { # dir -> output in $out, exit status in $status
  status=0
  out="$(bash "$1/scripts/check-versions.sh" 2>&1)" || status=$?
}

# An origin with three commits on main.
origin="$tmp/origin"
g init -q "$origin"
write_tree "$origin" 1.0.0 1.0.0 10; commit "$origin" one
commit "$origin" two
commit "$origin" three

# A full clone keeps its history, and the baseline is still read.
git clone -q "file://$origin" "$tmp/full"
run "$tmp/full"
check "full clone: passes" 0 "$status"
check "full clone: still has its whole history" false "$(git -C "$tmp/full" rev-parse --is-shallow-repository)"
check "full clone: main still has three commits" 3 "$(git -C "$tmp/full" rev-list --count origin/main)"
case "$out" in
  *"origin/main baseline 10"*) pass "full clone: the baseline is read" ;;
  *) fail "full clone: the baseline is read: $out" ;;
esac

# The full clone also picks up a newer main (it fetches, it does not only read what it had).
write_tree "$origin" 1.0.0 1.0.0 12; commit "$origin" four
run "$tmp/full"
case "$out" in
  *"origin/main baseline 12"*) pass "full clone: a newer main is fetched" ;;
  *) fail "full clone: a newer main is fetched: $out" ;;
esac

# A shallow checkout, as in CI, stays shallow: no more than one commit of main.
git clone -q --depth=1 "file://$origin" "$tmp/shallow"
commit "$origin" five
run "$tmp/shallow"
check "shallow clone: passes" 0 "$status"
check "shallow clone: main has one commit" 1 "$(git -C "$tmp/shallow" rev-list --count origin/main)"
check "shallow clone: that commit is the newest" "$(git -C "$origin" rev-parse HEAD)" "$(git -C "$tmp/shallow" rev-parse origin/main)"

# The comparisons themselves.
write_tree "$tmp/full" 1.1.0 1.0.0 13
run "$tmp/full"
check "Apple and Android differ: fails" 1 "$status"
write_tree "$tmp/full" 1.1.0 1.1.0 12
run "$tmp/full"
check "new versionName, same versionCode: fails" 1 "$status"
write_tree "$tmp/full" 1.1.0 1.1.0 13
run "$tmp/full"
check "new versionName, higher versionCode: passes" 0 "$status"

if [[ "$failures" -gt 0 ]]; then echo "$failures failed" >&2; exit 1; fi
echo "all passed"
