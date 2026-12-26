#!/bin/bash
# Positive and negative controls for check_no_internal_docs.sh.
#
# Each case is a small git repository of its own with a copy of the guard, which
# finds its root from its own path. Every negative case must exit with exactly 1
# (a crash is not a rejection) and name the planted file and its reason. Only the
# first case reads the real repository.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$ROOT/scripts/check_no_internal_docs.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CASE="$TMP/case"

pass=0
fail=0

fixture() {
    rm -rf "$CASE"
    mkdir -p "$CASE/scripts" "$CASE/docs/release-notes"
    cp "$GUARD" "$CASE/scripts/"
    git -C "$CASE" init -q
    printf '%s\n' '# App' 'Usage of coding tools.' > "$CASE/README.md"
    note v1.64.0 '## Shipped' '## Known limits' '## Release texts' 'Shipping (each step) is not a heading here.'
}

# note VERSION LINE... — a release note with these lines.
note() {
    local name="$1"; shift
    printf '%s\n' "# $name release notes" '' "$@" > "$CASE/docs/release-notes/$name.md"
}

# expect CODE NEEDLE LABEL — run the fixture's guard; NEEDLE must be in its output.
expect() {
    local want="$1" needle="$2" label="$3" out code
    git -C "$CASE" add -A
    out="$(bash "$CASE/scripts/check_no_internal_docs.sh" 2>&1)"; code=$?
    if [[ $code -eq $want && "$out" == *"$needle"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf '✗ %s: exit %s, wanted %s with "%s"\n%s\n' "$label" "$code" "$want" "$needle" "$out" >&2
    fi
}

OK="no internal documents tracked"

if out="$(bash "$GUARD" 2>&1)"; then pass=$((pass + 1)); else
    fail=$((fail + 1)); printf '✗ the real repository fails\n%s\n' "$out" >&2
fi

fixture; expect 0 "$OK" "the clean fixture passes"
fixture; touch "$CASE/docs/SHIP_CHECKLIST.md"
expect 1 "SHIP_CHECKLIST.md — filename matches" "a file name still fails"
fixture; printf '# Plan\nInternal only.\n' > "$CASE/docs/plan.md"
expect 1 "docs/plan.md — declares itself internal" "a declaration still fails"

# Release notes
for heading in '## Release gates' '## Shipping (each step needs a yes)' '### Before submitting the Apple build' \
    '## This release PR' '## release GATES'; do
    fixture; note v1.68.0 '## New' "$heading"
    expect 1 "v1.68.0.md — release steps under the heading \"${heading##*# }\"" "\"$heading\" in v1.68.0.md fails"
done
fixture; note v1.63.0 '## Shipping'
expect 1 "v1.63.0.md — release steps" "the rule starts at 1.63.0"
fixture; note v2.0.0 '## Shipping'
expect 1 "v2.0.0.md — release steps" "2.0.0 is not older than 1.63.0"
fixture; note next '## Shipping'
expect 1 "next.md — release steps" "a note without a version in its name fails"
fixture; note v1.62.0 '## This release PR' '## Shipping'
expect 0 "$OK" "a note older than 1.63.0 passes"
fixture; printf '# Store\n## Shipping\n' > "$CASE/docs/store.md"
expect 0 "$OK" "the same heading outside docs/release-notes passes"

# Guides
for said in 'Start from private `main`.' '`origin` = private source repo' 'the private main branch' \
    'Integration branch in the **private** repo' 'Commit it in the private
source repo.' '`origin` is private.' 'the private `cli-pulse-private` repo' \
    'This repository is private.' 'the source repo is **private**' 'the repo is _private_'; do
    fixture; printf '# Guide\n%s\n' "$said" > "$CASE/BRANCHING.md"
    expect 1 "BRANCHING.md — says: " "\"$said\" in a guide fails"
done
for guide in AGENTS.md CLAUDE.md MERGE_AND_PUBLISH_RULES.md TASK_START_PROMPT.md README.md 'CLI Pulse Bar/AGENTS.md'; do
    fixture; mkdir -p "$CASE/CLI Pulse Bar"; printf '从 private main 新开分支\n' > "$CASE/$guide"
    expect 1 "$guide — says: " "$guide is checked"
done
fixture; printf '%s\n' '`cli-pulse-private` (`origin`) is PUBLIC. Start from `main`.' \
    'cli-pulse/cli-pulse-private main' 'no secret or private key' \
    'a private report' 'The domain is private.' > "$CASE/AGENTS.md"
expect 0 "$OK" "the repository's name passes"

echo "check_no_internal_docs: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
