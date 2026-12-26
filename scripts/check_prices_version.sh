#!/bin/bash
# The two price tables name the release they were last compared for, each in one
# line of its header:
#
#     Prices compared with the vendor's page for CLI Pulse 1.67 on 2026-12-23.
#
# That X.Y must be the major.minor of MARKETING_VERSION in the Xcode project.
#
# WHY THIS EXISTS
# Until 1.56 the Claude table stopped three models short, so the newest ones
# were charged another model's price, some cache reads at four times their own.
# Prices change between our releases, and nothing asked anyone to look.
#
# WHAT IT ASKS OF A RELEASE
# Every minor version's bump PR compares both tables with the vendors' pages
# (AGENTS.md, "The release PR: prices") and sets both lines, also when no price
# changed. A patch release (1.67.1) changes nothing. The check cannot see
# whether somebody really looked; it only stops a release that forgot to.
#
# usage: check_prices_version.sh [--root DIR]   (DIR defaults to this repo)
# exit:  0 both lines match, 1 one does not or cannot be read, 2 bad usage.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
while [ $# -gt 0 ]; do
    case "$1" in
        --root)
            [ $# -ge 2 ] || { echo "usage: $0 [--root DIR]" >&2; exit 2; }
            ROOT="$2"; shift 2 ;;
        *) echo "usage: $0 [--root DIR]" >&2; exit 2 ;;
    esac
done

PBXPROJ="$ROOT/CLI Pulse Bar/CLI Pulse Bar.xcodeproj/project.pbxproj"
TABLES="CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore"
PREFIX="Prices compared with"

fail() {
    echo "::error::check_prices_version: $*" >&2
    exit 1
}

# One value on every site; check_privacy_version.sh reads the odd shapes a site
# can have, so here a plain read is enough.
[ -f "$PBXPROJ" ] || fail "no Xcode project at $PBXPROJ"
version="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION = ([^;]*);.*$/\1/p' "$PBXPROJ" | sort -u)"
grep -qxE '[0-9]+\.[0-9]+(\.[0-9]+)?' <<< "$version" && [ "$(wc -l <<< "$version")" -eq 1 ] \
    || fail "MARKETING_VERSION is not one X.Y or X.Y.Z in the Xcode project: '$(tr '\n' ' ' <<< "$version")'"
want="$(cut -d. -f1,2 <<< "$version")"

for name in ClaudePricingTable.swift CodexPricingTable.swift; do
    file="$TABLES/$name"
    [ -f "$ROOT/$file" ] || fail "no price table at $ROOT/$file"
    lines="$(grep -nE "^//+ $PREFIX" "$ROOT/$file")"
    [ -n "$lines" ] \
        || fail "$name has no header line starting '$PREFIX'. Add: $PREFIX the vendor's page for CLI Pulse $want on YYYY-MM-DD."
    [ "$(wc -l <<< "$lines")" -eq 1 ] \
        || fail "$name has more than one header line starting '$PREFIX' (lines $(cut -d: -f1 <<< "$lines" | tr '\n' ' ')); keep one."
    lineno="${lines%%:*}"
    text="${lines#*:}"
    # Exactly that sentence: anything else would be half-read into a false pass.
    [[ "$text" =~ ^//+\ Prices\ compared\ with\ the\ vendor\'s\ page\ for\ CLI\ Pulse\ ([0-9]+\.[0-9]+)\ on\ ([0-9]{4}-[0-9]{2}-[0-9]{2})\.$ ]] \
        || fail "$name line $lineno reads '$text'; it must be: $PREFIX the vendor's page for CLI Pulse $want on YYYY-MM-DD."
    have="${BASH_REMATCH[1]}"
    day="${BASH_REMATCH[2]}"
    python3 -c 'import datetime, sys; datetime.date.fromisoformat(sys.argv[1])' "$day" 2>/dev/null \
        || fail "$name line $lineno: $day is not a date."
    if [ "$have" != "$want" ]; then
        echo "::error file=$file,line=$lineno::check_prices_version: $name was last compared for CLI Pulse $have, but MARKETING_VERSION is $version. Compare the table with the vendor's page (AGENTS.md, \"The release PR: prices\"), then set line $lineno to $want and today." >&2
        exit 1
    fi
    echo "OK: $name was compared for CLI Pulse $have on $day."
done
