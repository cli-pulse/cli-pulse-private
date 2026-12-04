#!/bin/bash
# Negative controls for `asc_listing_preflight.py --texts-only`, i.e. for the
# listing-text checks in scripts/appstore_listing.py.
#
# WHY THIS EXISTS
# ---------------
# A check that has never been watched to fail is not known to work — this repo
# has shipped guards that were green because they never matched anything (see
# test_check_paywall_claims.sh for the history). So this copies the listing
# texts and the pushers into a throwaway tree, breaks them one way at a time,
# and asserts the check rejects each break FOR THE RIGHT REASON. It also asserts
# the unmodified copy passes: without that positive control, a check that
# always failed would sail through every case below — and the positive control
# is also the false-positive test, since it runs the English-leftover heuristic
# over all five real translations.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFLIGHT="$ROOT/scripts/asc_listing_preflight.py"
LISTING_REL="CLI Pulse Bar/appstore"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CASE="$TMP/case"

PUSHERS="$(cd "$ROOT" && python3 -c '
import sys; sys.path.insert(0, "scripts")
import appstore_listing as l; print("\n".join(l.PUSHERS_REL))')"

build_fixture() {
    rm -rf "$CASE"
    mkdir -p "$CASE/$LISTING_REL"
    cp -R "$ROOT/$LISTING_REL/." "$CASE/$LISTING_REL/"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        mkdir -p "$CASE/$(dirname "$rel")"
        cp "$ROOT/$rel" "$CASE/$rel"
    done <<EOF
$PUSHERS
EOF
}

pass=0
fail=0

run_check() {
    python3 "$PREFLIGHT" --texts-only --root "$CASE" >"$TMP/out" 2>&1
}

expect_pass() {
    local name="$1"
    if run_check; then
        echo "ok:   [$name] passes."
        pass=$((pass + 1))
    else
        echo "FAIL: [$name] was rejected, but it should pass:"
        sed 's/^/        /' "$TMP/out"
        fail=$((fail + 1))
    fi
}

# expect_fail <name> <substring the rejection must contain>
expect_fail() {
    local name="$1" why="$2"
    if run_check; then
        echo "FAIL: [$name] the check PASSED a broken listing."
        fail=$((fail + 1))
    elif grep -qF -- "$why" "$TMP/out"; then
        echo "ok:   [$name] rejected, for the right reason."
        pass=$((pass + 1))
    else
        echo "FAIL: [$name] rejected, but not for '$why':"
        sed 's/^/        /' "$TMP/out"
        fail=$((fail + 1))
    fi
}

# mutate <file relative to the listing dir> <python expression over s>
# Rewrites the file to the expression's value; refuses a no-op mutation, which
# would make the case prove nothing.
mutate() {
    local rel="$1" expr="$2"
    python3 - "$CASE/$LISTING_REL/$rel" "$expr" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8") if p.exists() else ""
new = eval(sys.argv[2], {"s": s})
if new == s:
    sys.exit(f"mutation of {p} changed nothing — the case would prove nothing")
p.write_text(new, encoding="utf-8")
PY
}

# ── positive control ─────────────────────────────────────────────────────────
build_fixture
expect_pass "unmodified listing (all six languages)"

# ── files and layout ─────────────────────────────────────────────────────────
build_fixture; rm "$CASE/$LISTING_REL/ja/keywords.txt"
expect_fail "a missing file" "ja/keywords.txt: missing"

build_fixture; : > "$CASE/$LISTING_REL/ko/subtitle.txt"
expect_fail "an empty file" "ko/subtitle.txt: empty"

build_fixture; rm -r "$CASE/$LISTING_REL/zh-Hant"
expect_fail "a missing locale directory" "zh-Hant/: locale directory is missing"

build_fixture; mkdir "$CASE/$LISTING_REL/fr"; echo "Texte" > "$CASE/$LISTING_REL/fr/description.txt"
expect_fail "a directory nothing pushes" "not in LOCALE_SOURCES"

build_fixture; cp "$CASE/$LISTING_REL/en-US/description.txt" "$CASE/$LISTING_REL/description_en-US.txt"
expect_fail "the old flat layout growing back" "legacy flat-layout file"

build_fixture; cp "$CASE/$LISTING_REL/es/keywords.txt" "$CASE/$LISTING_REL/es/keyword.txt"
expect_fail "a misnamed file" "es/keyword.txt: unexpected file"

# ── App Store Connect's limits ───────────────────────────────────────────────
build_fixture; mutate "es/description.txt" 's + "\n" + "Más texto. " * 400'
expect_fail "description over 4000" "limit of 4000"

build_fixture; mutate "zh-Hant/subtitle.txt" 's + "，而且還有更多更多更多的說明文字"'
expect_fail "subtitle over 30" "limit of 30"

build_fixture; mutate "en-US/promotional_text.txt" 's + " And then some more words to push it well past the limit."'
expect_fail "promotional text over 170" "limit of 170"

build_fixture; mutate "ja/keywords.txt" 's + ",ながいキーワード" * 3'
expect_fail "keywords over 100" "limit of 100"

build_fixture; printf '%s' "$(head -c 4001 < /dev/zero | tr '\0' 'x')" > "$CASE/$LISTING_REL/es/description.macos.txt"
expect_fail "a per-platform override over the limit" "es/description.macos.txt: 4001 characters"

# ── keyword format ───────────────────────────────────────────────────────────
build_fixture; mutate "en-US/keywords.txt" 's.replace(",", ", ", 1)'
expect_fail "a space after a keyword comma" "without spaces around the commas"

build_fixture; mutate "ko/keywords.txt" 's + ",,API"'
expect_fail "an empty keyword" "empty item"

build_fixture; mutate "es/keywords.txt" 's.replace(",llm,", ",llm,Gemini,")'
expect_fail "a duplicate keyword (case-insensitive)" "appears twice"

build_fixture; mutate "en-US/keywords.txt" 's.replace(",dashboard", ",usage")'
expect_fail "a keyword repeating the subtitle" "repeats a word of the subtitle"

build_fixture; mutate "zh-Hans/keywords.txt" 's.replace(",统计", ",用量")'
expect_fail "a CJK keyword repeating the subtitle" "repeats a word of the subtitle"

build_fixture; mutate "en-US/keywords.txt" 's.replace(",dashboard", ",pulse")'
expect_fail "a keyword repeating the app name" "repeats a word of the app name"

build_fixture; mutate "en-US/keywords.txt" 's.replace(",dashboard", ",codexbar")'
expect_fail "a competitor's name in keywords" "names a competing app"

# ── Guideline 2.3.10: other platforms ────────────────────────────────────────
build_fixture; mutate "es/description.txt" 's.replace("en tu Mac y", "en tu Mac, en Android y", 1)'
expect_fail "Android in the Spanish description" "names 'Android'"

build_fixture; mutate "en-US/promotional_text.txt" '"Also on Google Play. " + s[:120]'
expect_fail "Google Play in the promotional text" "names 'Google Play'"

build_fixture; mutate "zh-Hans/description.txt" 's.replace("在你的 Mac 上运行", "在你的 Mac 和安卓上运行", 1)'
expect_fail "安卓 in the Chinese description" "names '安卓'"

build_fixture; mutate "ko/description.txt" 's.replace("Mac에서 실행되며", "Mac과 윈도우에서 실행되며", 1)'
expect_fail "윈도우 in the Korean description" "names '윈도우'"

build_fixture; mutate "en-US/description.txt" 's.replace("an activity heatmap", "an activity heatmap across quota windows", 1)'
expect_fail "the word 'windows' (matches the release-notes guard)" "names 'Windows'"

# ── untranslated English ─────────────────────────────────────────────────────
build_fixture; mutate "ja/description.txt" 's.replace("\n\nプライバシー", "\n\nYour usage data syncs to your own account over an encrypted connection.\n\nプライバシー", 1)'
expect_fail "an English sentence left in the Japanese description" "looks like untranslated English"

build_fixture; mutate "es/description.txt" 's.replace("\n\nPrivacidad", "\n\nThe same quotas and alerts, synced from your Mac to the phone.\n\nPrivacidad", 1)'
expect_fail "an English sentence left in the Spanish description" "looks like untranslated English"

build_fixture; mutate "zh-Hant/description.txt" 's.replace("\n\n隱私", "\n\nReal time usage monitoring across major providers\n\n隱私", 1)'
expect_fail "an English phrase (no function words) in zh-Hant" "looks like untranslated English"

build_fixture; mutate "ko/promotional_text.txt" '"See how much quota is left and when it resets on your Mac."'
expect_fail "an English promotional text in Korean" "looks like untranslated English"

export EN_DESC="$CASE/$LISTING_REL/en-US/description.txt"
build_fixture; mutate "zh-Hans/description.txt" 'open(__import__("os").environ["EN_DESC"], encoding="utf-8").read().splitlines()[0] + "\n" + s'
expect_fail "the English first line pasted into a translation" "English description's first line verbatim"

# ── characters App Store Connect refuses ─────────────────────────────────────
# One "✕" got the 1.57 iOS What's New refused with a 409 for the whole field
# (2026-10-20). The listing fields go through the same check.
build_fixture; mutate "en-US/promotional_text.txt" 's.replace(".", " ✕.", 1)'
expect_fail "the '✕' App Store Connect refused, in the promotional text" "en-US/promotional_text.txt: line 1: '✕' (U+2715 MULTIPLICATION X): App Store Connect refused it"

build_fixture; mutate "ja/subtitle.txt" 's + "✓"'
expect_fail "a check mark in the Japanese subtitle" "ja/subtitle.txt: line 1: '✓' (U+2713 CHECK MARK): not among the characters"

build_fixture; mutate "zh-Hans/description.txt" 's.replace("。", "\u200b。", 1)'
expect_fail "a zero-width space in the Chinese description" "zh-Hans/description.txt: line 1: '\\u200b' (U+200B ZERO WIDTH SPACE)"

# ── What's New (--whatsnew-dir) ──────────────────────────────────────────────
# The fixture is the real whatsnew_154/: fourteen release notes in seven
# languages, so the positive control is also the false-positive test of the
# platform-name, English-leftover and zh-Hant checks on real text. These run
# with their own helpers because the listing cases above use run_check.
WN="$CASE/whatsnew_154"
wn_fixture() { build_fixture; cp -R "$ROOT/whatsnew_154" "$WN"; WN_ARGS=(); }
WN_ARGS=()   # extra preflight arguments for one case (--platform), reset by wn_fixture
wn_check() {
    python3 "$PREFLIGHT" --texts-only --root "$CASE" --whatsnew-dir "$WN" ${WN_ARGS[@]+"${WN_ARGS[@]}"} >"$TMP/out" 2>&1
}
wn_pass() {
    if wn_check; then
        echo "ok:   [$1] passes."; pass=$((pass + 1))
    else
        echo "FAIL: [$1] was rejected, but it should pass:"; sed 's/^/        /' "$TMP/out"
        fail=$((fail + 1))
    fi
}
wn_fail() {   # wn_fail <name> <substring the rejection must contain>
    if wn_check; then
        echo "FAIL: [$1] the check PASSED broken release notes."; fail=$((fail + 1))
    elif grep -qF -- "$2" "$TMP/out"; then
        echo "ok:   [$1] rejected, for the right reason."; pass=$((pass + 1))
    else
        echo "FAIL: [$1] rejected, but not for '$2':"; sed 's/^/        /' "$TMP/out"
        fail=$((fail + 1))
    fi
}
wn_mutate() {   # wn_mutate <file in the notes dir> <python expression over s>
    python3 - "$WN/$1" "$2" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8")
new = eval(sys.argv[2], {"s": s})
if new == s:
    sys.exit(f"mutation of {p} changed nothing — the case would prove nothing")
p.write_text(new, encoding="utf-8")
PY
}

wn_fixture
wn_pass "whatsnew_154 as committed (iOS and macOS, seven locales)"
grep -qF "TEXTS OK" "$TMP/out" && { echo "ok:   [What's New passing lets the listing check run]"; pass=$((pass + 1)); } \
    || { echo "FAIL: [What's New passing lets the listing check run]"; fail=$((fail + 1)); }

wn_fixture; rm "$WN"/macos-*.txt
wn_pass "no macOS texts at all: one text per locale serves both platforms"

wn_fixture; rm "$WN/macos-ja.txt"
wn_fail "a split directory missing one macOS text" "macos-ja.txt: missing: ja has no macOS What's New"

# A release that submits only the Mac (1.63.4) has no iOS texts. Without
# --platform that is still a failure; with --platform MAC_OS only the macOS
# texts are checked, and every macOS check still applies.
wn_fixture; find "$WN" -name '*.txt' ! -name 'macos-*' -delete
wn_fail "macOS texts only, both platforms checked" "en-US.txt: missing: en-US has no iOS What's New"

wn_fixture; find "$WN" -name '*.txt' ! -name 'macos-*' -delete; WN_ARGS=(--platform MAC_OS)
wn_pass "macOS texts only, --platform MAC_OS"

wn_fixture; find "$WN" -name '*.txt' ! -name 'macos-*' -delete; rm "$WN/macos-ko.txt"; WN_ARGS=(--platform MAC_OS)
wn_fail "macOS texts only, --platform MAC_OS, one macOS text missing" "macos-ko.txt: missing: ko has no macOS What's New"

wn_fixture; find "$WN" -name '*.txt' ! -name 'macos-*' -delete; WN_ARGS=(--platform MAC_OS)
wn_mutate "macos-en-US.txt" 's + "\n• New: Remote Control from your iPhone.\n"'
wn_fail "macOS texts only, --platform MAC_OS, Remote Control named" "names 'Remote Control', which only the direct-download"

wn_fixture; find "$WN" -name '*.txt' ! -name 'macos-*' -delete; WN_ARGS=(--platform IOS)
wn_fail "macOS texts only, --platform IOS" "en-US.txt: missing: en-US has no iOS What's New"

# --platform ignores the other platform's texts, not only missing ones: a broken
# text for the platform not being submitted no longer fails the run (both cases
# fail with the fix reverted, which checked both platforms whatever --platform said).
wn_fixture; : > "$WN/en-US.txt"; WN_ARGS=(--platform MAC_OS)
wn_pass "an empty iOS text, --platform MAC_OS"

wn_fixture; WN_ARGS=(--platform IOS)
wn_mutate "macos-en-US.txt" 's + "\n• New: Remote Control from your iPhone.\n"'
wn_pass "Remote Control in the macOS text, --platform IOS"

wn_fixture; rm "$WN/es-MX.txt"
wn_fail "a store locale without its iOS text" "es-MX.txt: missing"

wn_fixture; : > "$WN/ko.txt"
wn_fail "an empty text" "ko.txt: empty"

wn_fixture; wn_mutate "macos-es-ES.txt" 's + "\n" + "Más texto. " * 400'
wn_fail "a text over 4000 characters" "limit of 4000"

wn_fixture; wn_mutate "macos-en-US.txt" 's + "\n• New: Remote Control from your iPhone.\n"'
wn_fail "Remote Control in the macOS text" "names 'Remote Control', which only the direct-download"

wn_fixture; wn_mutate "macos-ja.txt" 's + "\n・リモート操作に対応しました。\n"'
wn_fail "リモート操作 in the Japanese macOS text" "names 'リモート操作'"

wn_fixture; wn_mutate "en-US.txt" 's + "\n• Fixed: Remote Control reconnects after a restart.\n"'
wn_pass "Remote Control in the iOS text (the direct-download check is macOS only)"

wn_fixture; wn_mutate "ko.txt" 's + "\n• 안드로이드 앱도 같은 수정이 적용되었습니다.\n"'
wn_fail "안드로이드 in Korean (the bash release-notes guard is Latin-only)" "names '안드로이드'"

wn_fixture; wn_mutate "zh-Hans.txt" 's.replace("• 翻译：", "• Also on Google Play. 翻译：", 1)'
wn_fail "Google Play in the Chinese text" "names 'Google Play'"

wn_fixture; wn_mutate "ja.txt" 's + "\nThe usage history chart is now filled in for every account.\n"'
wn_fail "an English sentence left in the Japanese text" "looks like untranslated English"

wn_fixture; wn_mutate "es-MX.txt" 's.replace("Casi todo en esta versión", "Casi todo en esta versión nueva", 1)'
wn_fail "es-MX no longer equal to es-ES" "share the listing directory 'es/'"

wn_fixture; wn_mutate "macos-zh-Hant.txt" 's.replace("工作階段", "會話", 1)'
wn_fail "a Mainland term in zh-Hant" "uses '會話'; zh-Hant says '工作階段'"

wn_fixture; wn_mutate "en-US.txt" 's.rstrip("\n") + "\n• Tap the day again, or ✕, to close the list.\n"'
wn_fail "the '✕' App Store Connect refused in the 1.57 iOS What's New" "whatsnew_154/en-US.txt: line 24: '✕' (U+2715 MULTIPLICATION X): App Store Connect refused it"

wn_fixture; wn_mutate "macos-ko.txt" 's + "\n• 새 기능 🎉\n"'
wn_fail "an emoji in a Korean macOS text" "U+1F389 PARTY POPPER"

wn_fixture; cp "$WN/en-US.txt" "$WN/fr-FR.txt"
wn_fail "a file for a locale the store listing does not have" "fr-FR.txt: unexpected file"

wn_fixture; rm -r "$WN"
wn_fail "a directory that is not there" "What's New directory not found"

# ── pushers must read the files, not carry copies ────────────────────────────
build_fixture
kw="$(cat "$CASE/$LISTING_REL/en-US/keywords.txt")"
printf '\nKEYWORDS = "%s"\n' "$kw" >> "$CASE/CLI Pulse Bar/scripts/appstore_metadata.py"
expect_fail "an inline keyword list in a pusher" "appstore_metadata.py: carries an inline copy of en-US/keywords.txt"

build_fixture
printf '\nDESC = "CLI Pulse monitors your AI coding tool usage across everything"\n' >> "$CASE/CLI Pulse Bar/scripts/resubmit.py"
expect_fail "the old description literal in a pusher" "carries an inline copy of legacy description"

build_fixture; rm "$CASE/scripts/asc_push_listing.py"
expect_fail "a pusher that vanished" "pusher missing"

# ── the platform-name list must cover the release-notes guard's list ─────────
# Two lists of the same rule is how rules drift. The release-notes guard is
# bash; the listing check is Python. This asserts every term the bash guard
# forbids is forbidden here too — and, as its own negative control, that the
# comparison notices a term missing from the Python side.
coverage="$(python3 - "$ROOT" <<'PY'
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
import appstore_listing as l
sh = (root / "scripts/check_release_notes_platforms.sh").read_text()
m = re.search(r'FORBIDDEN="([^"]*)"', sh)
if not m:
    print("UNPARSEABLE"); sys.exit()
bash_terms = [t.strip() for t in m.group(1).splitlines() if t.strip()]
def missing(py_terms):
    have = {t.casefold() for t in py_terms}
    return [t for t in bash_terms if t.casefold() not in have]
print("MISSING:" + ",".join(missing(l.PLATFORM_TERMS_LATIN)) if missing(l.PLATFORM_TERMS_LATIN)
      else f"OK {len(bash_terms)}")
# negative control: drop one term and the comparison must notice
print("CONTROL:" + ("noticed" if missing(l.PLATFORM_TERMS_LATIN[1:]) else "BLIND"))
PY
)"
case "$coverage" in
    "OK "*"CONTROL:noticed")
        echo "ok:   [platform list covers check_release_notes_platforms.sh] ${coverage%%$'\n'*}"
        pass=$((pass + 1)) ;;
    *)
        echo "FAIL: [platform list covers check_release_notes_platforms.sh] $coverage"
        fail=$((fail + 1)) ;;
esac

# ── brand terms are not untranslated English ─────────────────────────────────
# "Yield Score" stays English in every language (the owner's call, 2026-09-30),
# so its two words must not count toward the five-word Latin run the
# English-leftover heuristic looks for in CJK text. The control swaps in a pair
# that is not a brand, and the same line must then be flagged.
brand="$(python3 - "$ROOT" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_listing as l
brand = l.english_lines("新增 Yield Score cost per commit", cjk=True)
control = l.english_lines("新增 Yield Rate cost per commit", cjk=True)
print(("BRAND-OK" if not brand else f"BRAND-FLAGGED {brand}") + " " +
      ("CONTROL:noticed" if control else "CONTROL:BLIND"))
PY
)"
if [ "$brand" = "BRAND-OK CONTROL:noticed" ]; then
    echo "ok:   [\"Yield Score\" in CJK text is a brand, not English left in]"
    pass=$((pass + 1))
else
    echo "FAIL: [\"Yield Score\" in CJK text is a brand, not English left in] $brand"
    fail=$((fail + 1))
fi

# ── --require-shots: every listing locale's iPhone, iPad, Watch and Mac panels ─
# A flag (CI passes it; the fixtures above carry listing texts only), so the
# run without it must stay green without panels, and the flag must turn a
# missing, stray or unuploadable panel into a failure, in any of the sets.
run_check() {
    python3 "$PREFLIGHT" --texts-only --root "$CASE" $EXTRA >"$TMP/out" 2>&1
}
panels() {   # panels <lang...>: the valid panels of a clean compose run, per language:
             # five iPhone ones, four iPad ones, four Apple Watch ones and seven Mac ones
    python3 - "$ROOT" "$CASE" "$@" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
root = pathlib.Path(sys.argv[2])
for lang in sys.argv[3:]:
    for plat in (s.IPHONE, s.IPAD, s.WATCH, s.MAC):
        for p in s.expected_composed(lang, root, plat):
            s.write_png(p, *plat.canvas)
        s.write_manifest(s.composed_dir(lang, root, plat), lang, platform=plat)
PY
}

EXTRA=""; build_fixture
expect_pass "no iPhone, iPad, Watch or Mac panels, --require-shots not given"

EXTRA="--require-shots"; build_fixture
expect_fail "--require-shots with no panels at all" "[en-US] en: screenshots/ios-composed/en/ does not exist"

build_fixture; panels en zh-Hans zh-Hant ja ko es
expect_pass "--require-shots with all six languages' panels"

build_fixture; panels en zh-Hans zh-Hant ja ko
expect_fail "--require-shots without the Spanish set (es-ES and es-MX)" "[es-MX] es:"

build_fixture; panels en zh-Hans zh-Hant ja ko es
rm "$CASE/CLI Pulse Bar/screenshots/ios-composed/ko/03_cost_1290x2796.png"
expect_fail "--require-shots with one panel missing" "[ko] ko: 03_cost_1290x2796.png: missing"

build_fixture; panels en zh-Hans zh-Hant ja ko es
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
s.write_png(s.expected_composed("ja", pathlib.Path(sys.argv[2]))[0], 1290, 2796, color_type=6)
PY
expect_fail "--require-shots with a panel that has alpha" "[ja] ja: 01_overview_1290x2796.png: RGBA"

# A set the compositor did not finish cleanly: valid PNGs, no compose.json
# (a failing run deletes it), or a panel replaced after the run.
build_fixture; panels en zh-Hans zh-Hant ja ko es
rm "$CASE/CLI Pulse Bar/screenshots/ios-composed/zh-Hant/compose.json"
expect_fail "--require-shots with a set a clean compose run did not write" "[zh-Hant] zh-Hant: compose.json is missing"

build_fixture; panels en zh-Hans zh-Hant ja ko es
printf 'x' >> "$CASE/CLI Pulse Bar/screenshots/ios-composed/ko/02_providers_1290x2796.png"
expect_fail "--require-shots with a panel changed after the compose run" "[ko] ko: 02_providers_1290x2796.png: not the file the last clean compose run wrote"

# A caption edited in the compositor after its set was composed: every panel is
# still the file compose.json records, but the words drawn on it are not COPY,
# and the pusher trusts this same check.
build_fixture; panels en zh-Hans zh-Hant ja ko es
mkdir -p "$CASE/CLI Pulse Bar/scripts"
cp "$ROOT/CLI Pulse Bar/scripts/compose_appstore_ios_screenshots.py" "$CASE/CLI Pulse Bar/scripts/"
expect_fail "--require-shots with a compose.json that records no captions" "[en-US] en: 01_overview, 02_providers, 03_cost, 04_sessions, 05_alerts: the caption drawn is not the compositor's COPY"
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
root = pathlib.Path(sys.argv[2])
copy = s.caption_copy(root)
for lang in s.LANGS:
    for plat in (s.IPHONE, s.IPAD):   # one COPY, both sets
        s.write_manifest(s.composed_dir(lang, root, plat), lang,
                         {"captions": {st: list(pair) for st, pair in copy[lang].items()}}, platform=plat)
PY
expect_pass "--require-shots with every set's captions the compositor's COPY"
python3 - "$CASE/CLI Pulse Bar/scripts/compose_appstore_ios_screenshots.py" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = '"04_sessions": ("See what’s running",'
assert s.count(old) == 1, "the mutation target moved; update this case"
p.write_text(s.replace(old, '"04_sessions": ("See what’s running now",'), encoding="utf-8")
PY
expect_fail "--require-shots with a caption edited after the compose run" "[en-US] en: 04_sessions: the caption drawn is not the compositor's COPY"
grep -qF "run compose_appstore_ios_screenshots.py --set ipad --lang en" "$TMP/out" \
    && { echo "ok:   [... and the iPad set, which shares the captions, fails too, naming its own recompose]"; pass=$((pass + 1)); } \
    || { echo "FAIL: [the iPad set did not fail on the shared caption edit]"; sed 's/^/        /' "$TMP/out"; fail=$((fail + 1)); }

# The iPad sets: four 2064x2752 panels per language (01, 02, 04, 05: no cost),
# their own set, never the iPhone's (App Review rejects iPhone screenshots
# dressed as iPad ones).
build_fixture; panels en zh-Hans zh-Hant ja ko es
rm -r "$CASE/CLI Pulse Bar/screenshots/ipad-composed/ko"
expect_fail "--require-shots without the Korean iPad set" "[ko] ko: screenshots/ipad-composed/ko/ does not exist"

build_fixture; panels en zh-Hans zh-Hant ja ko es
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
root = pathlib.Path(sys.argv[2])
d = s.composed_dir("ja", root, s.IPAD)
for st in s.stems(s.IPAD):
    s.write_png(d / s.composed_name(st, s.IPAD), 1290, 2796)
s.write_manifest(d, "ja", platform=s.IPAD)
PY
expect_fail "--require-shots with iPhone-sized panels in an iPad set" "[ja] ja: 01_overview_2064x2752.png: 1290x2796, expected 2064x2752"

build_fixture; panels en zh-Hans zh-Hant ja ko es
rm "$CASE/CLI Pulse Bar/screenshots/ipad-composed/es/compose.json"
expect_fail "--require-shots with an iPad set a clean compose run did not write" "[es-ES] es: compose.json is missing"

build_fixture; panels en zh-Hans zh-Hant ja ko es
cp "$CASE/CLI Pulse Bar/screenshots/ios-composed/en/04_sessions_1290x2796.png" "$CASE/CLI Pulse Bar/screenshots/ipad-composed/en/"
expect_fail "--require-shots with an iPhone panel left in an iPad set" "[en-US] en: 04_sessions_1290x2796.png: not one of the 4 panels"

build_fixture; panels en zh-Hans zh-Hant ja ko es
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
s.write_png(s.composed_dir("ko", pathlib.Path(sys.argv[2]), s.IPAD) / s.composed_name("03_cost", s.IPAD), 2064, 2752)
PY
expect_fail "--require-shots with a cost panel back in an iPad set" "[ko] ko: 03_cost_2064x2752.png: not one of the 4 panels"

# The Apple Watch sets: four 422x514 panels per language, opaque, in their own set.
build_fixture; panels en zh-Hans zh-Hant ja ko es
rm -r "$CASE/CLI Pulse Bar/screenshots/watch-composed/zh-Hans"
expect_fail "--require-shots without the Simplified Chinese Watch set" "[zh-Hans] zh-Hans: screenshots/watch-composed/zh-Hans/ does not exist"

build_fixture; panels en zh-Hans zh-Hant ja ko es
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
s.write_png(s.expected_composed("en", pathlib.Path(sys.argv[2]), s.WATCH)[1], 422, 514, color_type=6)
PY
expect_fail "--require-shots with a Watch panel that keeps simctl's alpha" "[en-US] en: 02_quota_422x514.png: RGBA"

# The Mac sets, the same way: every locale needs its six 2880x1800 panels too.
build_fixture; panels en zh-Hans zh-Hant ja ko es
rm -r "$CASE/CLI Pulse Bar/screenshots/macos-composed/ja"
expect_fail "--require-shots without the Japanese Mac set" "[ja] ja: screenshots/macos-composed/ja/ does not exist"

build_fixture; panels en zh-Hans zh-Hant ja ko es
rm "$CASE/CLI Pulse Bar/screenshots/macos-composed/ko/03_usage_history_2880x1800.png"
expect_fail "--require-shots with a Mac panel missing" "[ko] ko: 03_usage_history_2880x1800.png: missing"

build_fixture; panels en zh-Hans zh-Hant ja ko es
python3 - "$ROOT" "$CASE" <<'PY'
import sys, pathlib
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts"))
import appstore_screenshots as s
s.write_png(s.expected_composed("es", pathlib.Path(sys.argv[2]), s.MAC)[5], 1290, 2796)
PY
expect_fail "--require-shots with an iPhone-sized panel in a Mac set" "[es-ES] es: 06_alerts_2880x1800.png: 1290x2796, expected 2880x1800"

build_fixture; panels en zh-Hans zh-Hant ja ko es
rm "$CASE/CLI Pulse Bar/screenshots/macos-composed/zh-Hant/compose.json"
expect_fail "--require-shots with a Mac set a clean compose run did not write" "compose run (compose_appstore_macos_screenshots.py writes it"

# The raw captures are committed so that a set can be recomposed without a
# simulator (compose --all), which holds only while ios-raw/<lang>/ holds the
# captures compose.json records the panels were drawn from. The fixture is the
# real tree's screenshots and compositor, so the positive control is the
# committed state itself; each case then breaks one capture.
real_shots() {
    build_fixture
    mkdir -p "$CASE/CLI Pulse Bar/screenshots" "$CASE/CLI Pulse Bar/scripts"
    cp -R "$ROOT/CLI Pulse Bar/screenshots/ios-raw" "$ROOT/CLI Pulse Bar/screenshots/ios-composed" \
        "$ROOT/CLI Pulse Bar/screenshots/ipad-raw" "$ROOT/CLI Pulse Bar/screenshots/ipad-composed" \
        "$ROOT/CLI Pulse Bar/screenshots/watch-raw" "$ROOT/CLI Pulse Bar/screenshots/watch-composed" \
        "$ROOT/CLI Pulse Bar/screenshots/macos-raw" "$ROOT/CLI Pulse Bar/screenshots/macos-composed" \
        "$CASE/CLI Pulse Bar/screenshots/"
    cp "$ROOT/CLI Pulse Bar/scripts/compose_appstore_ios_screenshots.py" \
        "$ROOT/CLI Pulse Bar/scripts/compose_appstore_macos_screenshots.py" "$CASE/CLI Pulse Bar/scripts/"
}
RAW="$CASE/CLI Pulse Bar/screenshots/ios-raw"
IRAW="$CASE/CLI Pulse Bar/screenshots/ipad-raw"
WRAW="$CASE/CLI Pulse Bar/screenshots/watch-raw"
MRAW="$CASE/CLI Pulse Bar/screenshots/macos-raw"

real_shots
expect_pass "--require-shots with the committed panels and raw captures"

# The likeliest slip: a capture of the right screen, from the wrong language.
real_shots; cp "$RAW/zh-Hans/01_overview.png" "$RAW/zh-Hant/01_overview.png"
expect_fail "--require-shots with another language's capture in place of a raw capture" "[zh-Hant] zh-Hant: screenshots/ios-raw/zh-Hant/01_overview.png: not the capture compose.json records"

real_shots; printf 'x' >> "$RAW/ja/02_providers.png"
expect_fail "--require-shots with a raw capture changed after the compose run" "[ja] ja: screenshots/ios-raw/ja/02_providers.png: not the capture compose.json records"

real_shots; rm "$RAW/ko/05_alerts.png"
expect_fail "--require-shots with a raw capture missing" "[ko] ko: screenshots/ios-raw/ko/05_alerts.png: missing"

real_shots; rm -r "$RAW/es"
expect_fail "--require-shots with a language's raw captures all missing (es-ES and es-MX)" "[es-MX] es: screenshots/ios-raw/es/01_overview.png: missing"

real_shots; cp "$RAW/en/01_overview.png" "$RAW/en/06_settings.png"
expect_fail "--require-shots with a stray raw capture the compositor would refuse" "[en-US] en: screenshots/ios-raw/en/06_settings.png: not a capture of the set"

# The iPad raws the same way, and the swap that matters most for them: an
# iPhone capture of the same screen where an iPad one was.
real_shots; cp "$RAW/ja/04_sessions.png" "$IRAW/ja/04_sessions.png"
expect_fail "--require-shots with an iPhone capture in place of an iPad one" "[ja] ja: screenshots/ipad-raw/ja/04_sessions.png: not the capture compose.json records"

real_shots; cp "$RAW/ja/03_cost.png" "$IRAW/ja/03_cost.png"
expect_fail "--require-shots with a cost capture back in ipad-raw" "[ja] ja: screenshots/ipad-raw/ja/03_cost.png: not a capture of the set"

# The Watch raws: a page from another language, and a page missing.
real_shots; cp "$WRAW/en/02_quota.png" "$WRAW/ko/02_quota.png"
expect_fail "--require-shots with another language's Watch capture" "[ko] ko: screenshots/watch-raw/ko/02_quota.png: not the capture compose.json records"

real_shots; rm "$WRAW/es/04_alerts.png"
expect_fail "--require-shots with a Watch capture missing" "[es-MX] es: screenshots/watch-raw/es/04_alerts.png: missing"

real_shots; cp "$IRAW/zh-Hans/04_sessions.png" "$IRAW/zh-Hant/04_sessions.png"
expect_fail "--require-shots with another language's iPad capture" "[zh-Hant] zh-Hant: screenshots/ipad-raw/zh-Hant/04_sessions.png: not the capture compose.json records"

real_shots; rm "$IRAW/ko/05_alerts.png"
expect_fail "--require-shots with an iPad capture missing" "[ko] ko: screenshots/ipad-raw/ko/05_alerts.png: missing"

# The Mac raws are the QA build's store renders, and render.json is what makes
# them the Mac App Store build's: each break must fail, for its own reason.
real_shots; cp "$MRAW/zh-Hans/02_providers.png" "$MRAW/zh-Hant/02_providers.png"
expect_fail "--require-shots with another language's Mac render in place of a raw" "[zh-Hant] zh-Hant: screenshots/macos-raw/zh-Hant/02_providers.png: not the capture compose.json records"

real_shots; rm "$MRAW/ko/03_usage_history.panel.png"
expect_fail "--require-shots with the usage panel's raw missing" "[ko] ko: screenshots/macos-raw/ko/03_usage_history.panel.png: missing"

real_shots; rm "$MRAW/ko/04_projects.panel.png"
expect_fail "--require-shots with the provider panel's raw missing" "[ko] ko: screenshots/macos-raw/ko/04_projects.panel.png: missing"

real_shots; python3 - "$MRAW/zh-Hans/render.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
next(s for s in d["shots"] if s["id"] == "04_projects")["panelHeight"] = 900
json.dump(d, open(p, "w"))
PY
expect_fail "--require-shots with a provider panel taller than a laptop gives it" "[zh-Hans] zh-Hans: screenshots/macos-raw/zh-Hans/render.json: 04_projects: a provider panel 900 points high"

real_shots; python3 - "$MRAW/ja/render.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["variant"]["devidBuild"] = True
json.dump(d, open(p, "w"))
PY
expect_fail "--require-shots with a render.json from a Developer ID build" "[ja] ja: screenshots/macos-raw/ja/render.json: drawn by a build with DEVID_BUILD"

real_shots; python3 - "$MRAW/es/render.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["variant"]["localScanProviders"] = ["Claude", "Codex", "Gemini"]
json.dump(d, open(p, "w"))
PY
expect_fail "--require-shots with Gemini in the local usage history" "[es-MX] es: screenshots/macos-raw/es/render.json: local usage history of ['Claude', 'Codex', 'Gemini']"

real_shots; rm "$MRAW/en/render.json"
expect_fail "--require-shots with the Mac render.json missing" "[en-US] en: screenshots/macos-raw/en/render.json: missing"

real_shots; python3 - "$CASE/CLI Pulse Bar/scripts/compose_appstore_macos_screenshots.py" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = '"07_pulse_cat": ("Meet Pulse Cat",'
assert s.count(old) == 1, "the mutation target moved; update this case"
p.write_text(s.replace(old, '"07_pulse_cat": ("Say hello to Pulse Cat",'), encoding="utf-8")
PY
expect_fail "--require-shots with a Mac caption edited after the compose run" "[en-US] en: 07_pulse_cat: the caption drawn is not the compositor's COPY (edited without recomposing; run compose_appstore_macos_screenshots.py"

# And the tree CI actually checks: this checkout, where a compose.json that
# records no captures would fail rather than skip (test_appstore_screenshots.py).
if python3 "$PREFLIGHT" --texts-only --require-shots >"$TMP/out" 2>&1; then
    echo "ok:   [--require-shots on this checkout itself] passes."
    pass=$((pass + 1))
else
    echo "FAIL: [--require-shots on this checkout itself] was rejected:"
    sed 's/^/        /' "$TMP/out"
    fail=$((fail + 1))
fi
EXTRA=""

echo "test_asc_listing_preflight: $pass passed, $fail failed."
[ "$fail" -eq 0 ] || exit 1
exit 0
