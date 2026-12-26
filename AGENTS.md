# CLI Pulse Agent Guide

This file is the canonical quick-start context for any AI or automation working
in this repository.

## Product State

CLI Pulse is a paid product shipping on the App Store (iPhone, iPad, Watch, Mac),
Google Play, a signed Developer ID DMG, and Homebrew (`brew install --cask cli-pulse`).

Current active architecture:

- `CLI Pulse Bar/`
  - Main app codebase for macOS, iOS, watchOS, widgets, and the shared
    `CLIPulseCore` package
- `helper/`
  - Local helper CLI used for pairing, daemon sync, local provider detection,
    and quota collection
- `backend/supabase/`
  - Active backend contract: SQL schema, migrations, and RPC definitions
- `docs/`
  - Release notes, QA notes and runbooks. It serves no website (see below)

## Repository Visibility Rule

**`cli-pulse-private` is PUBLIC, despite its name.** Anyone can read every
directory in it, and every branch, commit message, pull request and comment.
The product is closed-source in the legal sense only: the licence grants no
right to copy or redistribute it.

| Repository | What it holds | Visibility |
| --- | --- | --- |
| `cli-pulse/cli-pulse-private` (`origin`) | the source | **PUBLIC** |
| `cli-pulse/cli-pulse` | the website and the legal pages | **PUBLIC** |
| `cli-pulse/cli-pulse-distrib` | the Developer ID DMGs and the app's `latest.json` | **PUBLIC** |
| `cli-pulse/cli-pulse-helper-releases` | the Companion CLI `.pkg` and its `latest.json` | **PUBLIC** |
| `cli-pulse/homebrew-tap` | the cask `brew` reads | **PUBLIC** |
| `cli-pulse/cli-pulse-internal` | internal documents | not public |

- **Never commit a secret, credential, token, private key or internal document
  to `origin`.** There is no directory in it where that is safe.
- Internal material goes to `cli-pulse-internal`: plans, session checkpoints,
  credential inventories, user counts, anything you would not want a competitor
  or a stranger to read.
- **Release checklists are internal too.** `docs/release-notes/` says what
  changed for users, which limits they can meet, the release texts, and what
  shipped when. `scripts/check_no_internal_docs.sh` fails on a heading for
  release steps there.
- Secrets live in 1Password and `~/.appstoreconnect/`, never in a tracked file.

### The website: `cli-pulse/cli-pulse`

Serves https://cli-pulse.github.io/cli-pulse/ from `docs/` on its `main`. To
change the site, edit it there: **`docs/` in THIS repo serves nothing**
(`docs/README.md`). Only website, legal and support content goes there, never
app, helper or backend source, tests or internal notes. It has a history of its
own, so never push a branch of this repository to it.

The Mac downloads are not there. They are releases of `cli-pulse-distrib` (see
"Releasing the Developer ID build").

### The legacy Pages host is load-bearing — do not break it

Shipped app builds hardcode `https://jasonyeyuhe.github.io/cli-pulse/privacy.html`
and `/terms.html` in the paywall, the iOS settings screen and the
account-deletion screen. Those binaries cannot be changed, App Review's
Guideline 3.1.2 requires the links to work, and GitHub does not redirect
`<user>.github.io/<repo>` after a transfer. `JasonYeYuhe/cli-pulse` exists
solely to serve redirect stubs. **Do not delete that repository.**
`scripts/check_legal_urls.sh` fails CI if either host stops serving.

## Branches

One branch per task, from `origin/main`; never work on `main` itself. A change
reaches `main` through a pull request with a green `gate`. The rules, and how a
hotfix is built from a `release-X.Y.x` branch, are in `BRANCHING.md`.

## What CI runs

**A draft pull request is the way to get CI for a branch.** Pushing a branch
starts no Swift CI, no Lint, no Helper CI and no Repo Hygiene; only Android CI,
Supabase CI and Python Lint also run on a push, when their files changed.

| | Swift CI |
| --- | --- |
| draft pull request | the core tests, CLI Pulse Bar, HelperSwift with SensorProbe |
| ready pull request, push to `main`, "Run workflow" | these, and CLI Pulse iOS (with the Watch app and the widgets), CLIPulse QA, the signed app, the App Store archive |
| pull request that changes only text, `PRIVACY.md` among it | the core tests, which check sentences of `PRIVACY.md` (without `PRIVACY.md`: no Swift CI at all) |

- Swift CI starts only when one of its paths changed; the list is in
  `.github/workflows/swift-ci.yml`. `scripts/ci_scope.py` says what counts as
  text.
- Repo Hygiene and the secret scan run on every pull request and on `main`. The
  others start by path.
- `gate` (CI Gate) runs on every pull request and waits for Repo Hygiene, Swift
  CI, Android CI, Helper CI, Supabase CI and Python Lint. SwiftLint is not in it.
- macOS machines are few, and all pull requests share them: keep a pull request
  a draft until it is ready. A run whose only failures are jobs that never got a
  machine is run again by itself, at most twice (`ci-rerun-not-acquired.yml`).
- After changing a pull request's base by hand, close and reopen it: a new base
  starts no run.
- **Xcode.** CI uses the default Xcode of the `macos-15` image; the step "Show
  Xcode" prints which. Local and store builds use the Xcode installed on the
  Mac, whose SDK is newer.

## The release PR: third-party notices

The Mac and iPhone/iPad apps ship `CLI Pulse Bar/ThirdPartyNotices.txt` in
their resources: the license texts of the Sentry Cocoa SDK (with the notices
it carries), the vendored SweetCookieKit, xterm.js and CodexBar. No CI gate
checks it. In each release PR, run

```bash
python3 scripts/generate_third_party_notices.py --checkouts <SourcePackages>/checkouts --check
```

with any resolved checkouts folder (`swift package resolve`'s or Xcode's).
When a package pin in `CLI Pulse Bar/CLIPulseCore/Package.resolved`, a folder under
`CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore/Vendor/` or a bundled web asset's LICENSE
changed, it reports the file out of date: run it without `--check` and commit
the result. A new dependency's license goes in by itself; give it a name and a
line on what it is used for in the script's tables.

## The release PR: prices

The cost estimates use two tables in `CLIPulseCore`: `ClaudePricingTable.swift`
and `CodexPricingTable.swift`. Each names the version it was last compared for,
and `scripts/check_prices_version.sh` (Repo Hygiene, every PR) fails until that
is the major.minor of the release. In the release PR of a new major.minor,
compare them with the vendors' pages:

```bash
curl -fsS https://platform.claude.com/docs/en/about-claude/pricing.md | grep -E '^(\||#{2,4} |\*<sup)'
curl -fsS https://developers.openai.com/api/docs/pricing.md | grep -E '^(\||#{2,4} |\*<sup)'
```

- **Claude:** "Model pricing" (its columns are in the table's order) and "Fast
  mode pricing". "Long context pricing" is text: read it on the page.
- **OpenAI:** "Standard", "Fast" and "Ultrafast". The columns are input, output,
  cached input, cache write for 30 minutes and for 12 hours, then the same five
  for long context. A promotion and its end date are a sentence below a table:
  read that on the page.
- If a command prints nothing, the page moved: open it in a browser.
- A model that Claude Code or Codex can use and the table does not have gets a
  row. A changed price gets a new row from its date, and the old one stays for
  the days before it (`superseded`).
- After a change, raise the version of the stored costs, once per release:
  `costUsageCachePricingVersion` for Claude, `costUsageCodexCacheRulesVersion`
  for Codex (`CostUsageCache.swift`). Take the next number that neither of the
  two has used, add its line to the history there, and update the tests that pin
  them: `CostUsageCacheIOTests`, `ClaudePricingTableTests` and
  `CodexTokenAccountingTests`.
- Compare the plan prices in `SubscriptionPricing.swift` by eye, in a browser:
  https://claude.com/pricing and https://openai.com/chatgpt/pricing.

Then set the line `Prices compared with the vendor's page for CLI Pulse X.Y on
YYYY-MM-DD.` in both tables, also when no price changed. A patch release changes
nothing.

## Releasing a version to the App Store — the order

**The version bump PR sets the policy's version.** Moving MARKETING_VERSION to
a new major.minor also means reading PRIVACY.md against that version and
setting its `It describes CLI Pulse X.Y.` line; `scripts/check_privacy_version.sh`
(Repo Hygiene, every PR) fails until the two agree. A patch release changes
nothing. `Last Updated` (the date of the last substantive revision) and the
hosted page, cli-pulse/cli-pulse `docs/privacy.html`, change on release day.
1.62.0's bump skipped this line, which is why the check exists.

**Before a Mac build is uploaded or published**, to the App Store or as the
Developer ID DMG, run `scripts/check_keychain_quiet_read.sh` on an unlocked
Mac. It asks a real keychain, with a throwaway item, whether a background read
still shows no dialog on that macOS; CI cannot see one. It must exit 0.

**Exit code 6 of `build-appstore.sh`** means that the build is finished, and
uploaded with `--upload`, but its crash symbols are not in Sentry, so nobody can
read a crash report of it. A script that calls it goes on after 6, and moves
`SYMBOLS-NOT-SENT.txt` together with the archive into a new folder, one for each
run: the command names the archive by its file name, and a second note in the
same folder would replace the first. Run the command in that file from its
folder, then delete the file. While it is in `build/appstore`, the next build
does not start.

Four scripts write to App Store Connect, and the order matters. The listing and
screenshot pushers write only to an editable version, and a submitted version
is waiting for review and no longer editable, so the submission goes last. Each
script is a dry run unless given `--apply`: run it dry first, read what it
would change, then run it again with `--apply`. The 1.54.0 release, per
platform (IOS / MAC_OS, `ios` / `macos`):

```bash
# 0. Repo only, no key: listing texts and the release notes
python3 scripts/asc_listing_preflight.py --texts-only --whatsnew-dir whatsnew_154

# 1. The version row. App Store Connect gives it the previous version's locales
#    (en-US and zh-Hans for 1.53.0); nothing else is written.
python3 scripts/asc_submit.py --create-version ios --version 1.54.0 \
    --release-type AFTER_APPROVAL                                            # then --apply

# 2. Listing texts. This creates the zh-Hant, ja, ko, es-ES and es-MX locales.
#    App Store Connect then adds them, empty and without URLs, to the Mac
#    version as well; the MAC_OS run fills those in.
python3 scripts/asc_push_listing.py --version 1.54.0 --platform IOS
python3 scripts/asc_push_listing.py --apply --version 1.54.0 --platform IOS

# 3. Screenshots, per locale (scripts/asc_push_screenshots.py): iPhone, the
#    13" iPad and the Apple Watch on IOS, the six-language Mac set on MAC_OS.
#    App Store Connect copies the previous version's screenshots onto a new
#    version, so a set not pushed is the old one, not none (step 4 fails on it)
python3 scripts/asc_push_screenshots.py --platform IOS --version 1.54.0      # then --apply
python3 scripts/asc_push_screenshots.py --platform IOS --display-type APP_IPAD_PRO_3GEN_129 \
    --version 1.54.0                                                         # then --apply
python3 scripts/asc_push_screenshots.py --platform IOS --display-type APP_WATCH_ULTRA \
    --version 1.56.0                                                         # then --apply

# 4. The store against the repo, for the version being prepared. What's New is
#    still empty here (step 5 writes it): --whatsnew-unwritten-ok reports that
#    as NOT WRITTEN instead of failing, on an editable version only.
python3 scripts/asc_listing_preflight.py --version 1.54.0 --whatsnew-dir whatsnew_154 \
    --whatsnew-unwritten-ok

# 5. App Review notes, What's New, build, submission, once the build is VALID
#    (--list-builds ios). The notes file is this version's, written for it.
python3 scripts/asc_submit.py --submit ios --build <BUILD_ID> --version 1.54.0 \
    --whatsnew-dir whatsnew_154 --review-notes <notes-ios.txt>               # then --apply

# 6. After submitting: the same preflight WITHOUT --whatsnew-unwritten-ok. What's
#    New must now be on the store in every localization of both platforms.
python3 scripts/asc_listing_preflight.py --version 1.54.0 --whatsnew-dir whatsnew_154
```

Repeat 1, 2, 3 and 5 with `macos` / `MAC_OS` (step 3 then pushes the Mac
set: see "Mac screenshots" below).

**A release for one platform only** (1.63.4 went to the Mac App Store alone)
has What's New texts for that platform only. Pass `--platform MAC_OS` (or
`IOS`) to `asc_listing_preflight.py` in steps 0, 4 and 6: without it the
What's New check also wants the other platform's texts, fails on them, and
ends the run before anything is compared with the store. `asc_submit.py
--submit` already reads only the platform it submits.

**Release type.** Both versions are created with `--release-type
AFTER_APPROVAL`: App Store Connect releases each one as soon as Apple approves
it, with no one clicking Release. That is what 1.53.0 and 1.54.0 did, on the
owner's instruction: an approved version should reach users without waiting
for someone to release it by hand (the Developer ID build of the same version
was already out both times). Some earlier releases were MANUAL — 1.41.0,
1.49.0, 1.52.0 — so check, do not assume.
`asc_submit.py --create-version` still defaults to MANUAL, deliberately: a
forgotten flag then leaves an approved version waiting for one click in App
Store Connect, while the opposite mistake publishes a version the moment Apple
approves it, with no chance to hold it. So the flag has to be passed. The
script never changes a version's releaseType; `--create-version` prints the
one an existing version has and warns when it is not the one asked for, and
`--submit`'s dry run prints it with what it means, so it is read before the
version goes to review.

**Is a Mac version live?** Ask App Store Connect, or open the store page with
`?platform=mac`. `itunes.apple.com/lookup` answers with the iPhone version, also
with `entity=macSoftware`.

**App Review notes.** App Store Connect copies the previous version's App
Review notes onto a new version word for word — 1.54.0 arrived carrying
1.53.0's, which told the reviewer that "THE MAIN FEATURE IN 1.53.0" needs a
second device. `asc_submit.py --submit` prints the notes the version holds in
its dry run (never the contact or demo-account fields) and refuses, before any
write, notes that name an older version and never this one, or that present an
older version as the one under review ("this 1.53.0 build"; a comparison such
as "unchanged since 1.53.0" is fine). `--review-notes FILE` replaces them: the
file is checked the same way before App Store Connect is contacted, and
`--apply` PATCHes only `notes`, before What's New, and reads back that the
notes are the file and the contact and demo-account fields are unchanged.
`--accept-review-notes` submits flagged notes when the mention is deliberate.
A refusal that is really another product's version (the helper, a CLI tool the
app monitors) is fixed by naming that product in `_OTHER_PRODUCT` in the
script, not by `--accept-review-notes`, which switches the check off.
Write the notes per platform, and check what actually changed in Info.plist
and the entitlements since the last version before claiming anything about
permissions.

**What's New** lives in `whatsnew_<version>/`: `<locale>.txt` is the iOS text
and `macos-<locale>.txt` the macOS text, one file per App Store locale (seven:
es-ES and es-MX are separate files and must be identical, like the listing's
shared `es/`). The Mac falls back to `<locale>.txt` only in a directory with no
`macos-*.txt` at all; in a split directory a missing Mac file is refused, since
the fallback would be the iPhone text. `scripts/appstore_listing.py`
(`load_whatsnew`) decides which file a locale gets and checks them: at most 4000
characters, no other platform named in any of the six languages (Guideline
2.3.10; `check_release_notes_platforms.sh` only knows the Latin spellings), no
English left in a translation, the zh-Hant terms, nothing in the macOS text
that only the direct-download Mac build has (the list is under "App Store
listing" below), and only characters App Store Connect has accepted. It refuses
some with a 409 for the whole field (the 1.57 iOS text, for one "✕") and
publishes no list, so
letters and digits pass (precomposed: a text must be in Unicode NFC) and every
other character must be in `ACCEPTED_SYMBOLS` in `scripts/appstore_listing.py`,
each with a record of where the store accepted it for this app (a What's New
version, or the listing). The record keeps the entry even after no current text
uses the character; a new one goes in only once App Store Connect has taken it.
The listing fields get the same check, `check_release_notes_platforms.sh` runs
it over every `whatsnew_*/` at the repo root (`release/` is left out), and the
legacy `CLI Pulse Bar/scripts/appstore_metadata.py` applies it to
`ASC_WHATS_NEW` before its first request.

`asc_submit.py --submit` refuses before its first write when the texts fail
those checks, the version is missing or not editable, any localization of the
version has no text for that platform, a repo locale is not on the version yet
(step 2 has not run; `--allow-missing-locales` overrides), the build is not
`VALID`, is for another platform or version, or the store does not say which
platform and version it belongs to, or the App Review notes read as an older
version's. With `--apply` it writes the review notes (if `--review-notes`
differs) and What's New where it differs, reads both back, and only then
attaches the build and submits. The old `--whatsnew` fallback file is retired:
it is how English notes once reached every storefront.

The preflight's `--whatsnew-dir` checks the files (step 0) and, against the
store, that every localization of the checked version holds its platform's
text (steps 4 and 6). It used to check only the files: on 2026-09-28 it
printed PREFLIGHT OK for 1.54.0 while What's New was empty in all 14
localizations. Without `--whatsnew-dir` it now says What's New was not
compared, in its summary.

Tests, all run by `repo-hygiene.yml`: `scripts/test_asc_submit.py` (offline,
against a fake App Store Connect: What's New, review notes, release type), the
What's New cases in `scripts/test_asc_listing_preflight.sh`, and
`scripts/test_asc_listing_preflight_store.py` (the preflight's store half
against a fake: the What's New comparison).

## Releasing the Developer ID build — three surfaces

The direct-download Mac build reaches users through three places, each changed
by its own command. Publishing one is not publishing the release: 1.45.0 went out with
`latest.json` and the Homebrew tap still on 1.44.0, so almost no existing user
was offered it, and 1.53.0 never reached Homebrew at all (the tap went from
1.52.1 to 1.54.0 on 2026-09-28). A merged cask PR in this repo changes nothing
for `brew` users.

| surface | where | who reads it |
|---|---|---|
| 1. the release | `app-vX.Y.Z` on `cli-pulse/cli-pulse-distrib`, marked Latest: the DMG, its `.sha256`, `manifest-fragment-arm64.json` | people downloading by hand |
| 2. `latest.json` | the `latest` release of `cli-pulse/cli-pulse-distrib` | the in-app updater, at the `JasonYeYuhe/` URL compiled into `AppUpdater.swift` |
| 3. the cask | `Casks/cli-pulse.rb` on `cli-pulse/homebrew-tap`, branch **master** | `brew upgrade` |

```bash
# Build, notarize and staple (needs an unlocked console for the keychain
# profile; the inline APPLE_NOTARY_* mode does not). Hash only the final,
# stapled DMG: stapling changes it.
DEV_ID_APP="Developer ID Application: <Name> (<TEAMID>)" \
    scripts/build_devid_dmg.sh --arch arm64 --output-dir <dir>

# Before publishing: scripts/check_keychain_quiet_read.sh exits 0 (see the App
# Store section above), spctl --assess --type open (context:primary-signature) on
# the DMG, the app against a requirement pinning bundle id AND team,
# spctl --assess --type execute on the app, its version/build above the last
# release's, a launch smoke test (docs/DEVID_TERMINAL_SMOKE.md), and no
# SYMBOLS-NOT-SENT.txt in <dir>. If it is there (exit code 6, or a build made
# with --no-sentry), run the command in it from <dir> and delete it. Do not
# build again: the DMG is finished.

# 1. the release
gh release create app-v1.54.0 --repo cli-pulse/cli-pulse-distrib --latest \
    --title "CLI Pulse Mac 1.54.0 (Developer ID)" --notes-file <release-notes.md> \
    <dir>/CLI-Pulse-1.54.0-arm64.dmg <dir>/CLI-Pulse-1.54.0-arm64.dmg.sha256 \
    <dir>/manifest-fragment-arm64.json

# 2. latest.json, only once the DMG downloaded back from the release has the
#    sha256 you verified: a copy of the manifest fragment, uploaded under that
#    exact name. Its url keeps the JasonYeYuhe/ owner segment: the updater
#    refuses any other.
cp <dir>/manifest-fragment-arm64.json <tmp>/latest.json
gh release upload latest --repo cli-pulse/cli-pulse-distrib --clobber <tmp>/latest.json

# 3. the cask, generated from the published DMG and style-checked
#    (brew style on the new file; a failure leaves the cask unchanged)
scripts/update_cask.sh 1.54.0
#    ...then a small PR with Casks/cli-pulse.rb here, AND the same file pushed to
#    the tap, committed with hooks off (a hook in a tap checkout once ran
#    `brew fetch` for minutes).
git clone git@github.com:cli-pulse/homebrew-tap.git <tap>
cp Casks/cli-pulse.rb <tap>/Casks/
git -C <tap> add Casks/cli-pulse.rb
git -C <tap> -c core.hooksPath=/dev/null commit --no-verify -m "cask: 1.54.0"
git -C <tap> push origin master

# Afterwards, read all three back (GET only; exit 0 only if every one serves it)
scripts/check_release_surfaces.sh 1.54.0 --download
```

`check_release_surfaces.sh` checks that the release is published, Latest and
carries the three assets, that the pinned download URL answers, that
`latest.json` (through the API and at the URL the app fetches) is the
release's manifest with the DMG's version, URL, sha256 and size, and that the
tap's cask says the version and sha256, downloads from the pinned URL, and is
the same file as `Casks/cli-pulse.rb` on `main`. `--download` also fetches the
DMG `latest.json` points at, hashes it and runs `spctl` on it: the bytes users
get are the bytes that were verified. Right after the `latest.json` upload,
GitHub's download CDN can serve the old file for a few minutes; the check says
so, and a re-run settles it. `update_cask.sh` fails if the style check finds a
problem or does not run (no Homebrew: `--skip-style`, on purpose only). Tests,
offline, in `repo-hygiene.yml`: `scripts/test_check_release_surfaces.sh` and
`scripts/test_update_cask.sh` (which also runs the real `brew style` where
Homebrew is installed).

### Test builds

- **Build a test build with `--no-sentry`** (`build_devid_dmg.sh` and
  `build-appstore.sh`). Otherwise Sentry gets a finished release
  `cli-pulse@<version>+<build>` that nobody was given. The symbols stay in
  `<output>/dSYMs` or in the `.xcarchive`. If that very build ships after all,
  send them then with `scripts/send_crash_symbols.sh`: signing and notarizing do
  not change what they match. `build_devid_dmg.sh` leaves the command in
  `SYMBOLS-NOT-SENT.txt`, and its next build into that folder waits until you
  have deleted the file.
- **A test build with the version number of the installed app does not restart
  the two background helpers.** They go on running from the old copy. Stop them,
  or log out and in, before you judge what they do.

## Releasing the Companion CLI

The Companion CLI (`helper/`, the `.pkg`) ships on its own line: the release
`latest` on `cli-pulse-helper-releases` carries `latest.json`, which the app's
`HelperInstaller` reads (at the `JasonYeYuhe/` URL compiled into it) to offer
Install and Update. `scripts/build_helper_pkg.sh` takes the version from
`helper/system_collector.py:HELPER_VERSION`, and
`scripts/check_helper_version_sync.sh` keeps HelperSwift's `kHelperVersion` and
the embedded Uninstaller's `helper-uninstaller/Info.plist` on the same number.

1. **Version PR:** the three version numbers above. Merge it with a green `gate`.
2. **Build** from a clean checkout of the merge commit, with the screen
   unlocked. Git ignores two files the package needs, so copy them in:
   `CLI Pulse Bar/Resources/bin/tmux` (the build stops without it) and
   `helper/.env` (the build only warns, and the package cannot sign in).

   ```bash
   DEV_ID_APP="Developer ID Application: <Name> (<TEAMID>)" \
   DEV_ID_INSTALLER="Developer ID Installer: <Name> (<TEAMID>)" \
   NOTARY_PROFILE=<profile> \
       scripts/build_helper_pkg.sh --arch arm64 --output-dir <dir>
   ```

   It signs, notarizes and staples, and writes the `.pkg`, its `.sha256` and
   `manifest-fragment-arm64.json`.
3. **Check the package:** `pkgutil --check-signature`, `spctl --assess --type
   install`, `xcrun stapler validate`, the versions inside, and the approval hook
   end to end with the packaged helper in a temporary home.
4. **Release** `vX.Y.Z` on `cli-pulse/cli-pulse-helper-releases` with the `.pkg`
   and the `.sha256`. Download the `.pkg` again and compare its sha256.
5. **`latest.json`:** upload a copy of the manifest fragment under that name to
   the release `latest`, and read it back at the app's URL. Its `url` keeps the
   `JasonYeYuhe/` owner segment: the app refuses any other
   (`HelperPkgVerifier.allowedURLPrefix`).

**The order against the app is decided per release.** `latest.json` reaches
every app version at once: it names no lowest app version, so an app that is
still on an older version offers the new Companion too. Before step 5, check
which app version the new Companion needs, and that it is live on both Mac
channels. When an app's texts promise something that only a new Companion does,
the Companion goes first.

## App Store listing — texts, pusher, preflight

The listing texts (description, keywords, subtitle, promotional text) live in
`CLI Pulse Bar/appstore/<locale>/`, one directory per app language (en-US,
zh-Hans, zh-Hant, ja, ko, es — `es/` feeds both es-ES and es-MX). The layout,
the ASC locale mapping and the checks are in `scripts/appstore_listing.py`;
every pusher reads the files through it. iOS and macOS share one text per
locale, so every claim must be true on both — a sentence true on one platform
only goes in a `description.ios.txt` / `description.macos.txt` override (a line
telling people to add a Home Screen widget, for example: the Mac app has none).
Features that only the direct-download Mac build has are not advertised in any
App Store listing or in the macOS What's New, override or not:

- Remote Control (off by default, see below), and fan and machine controls;
- the button "Read Antigravity's limits", and passing those limits to
  Antigravity HUD;
- the CPU alert for a session: the App Store build's sandbox usually hides other
  programs, so there is nothing to measure;
- reading a provider's sign-in from your browsers (cookie source "Automatic"),
  and the Zed provider;
- starting Claude Code to read its usage or to renew its sign-in;
- the in-app updater, the in-app terminal, and the built-in Swift helper that
  starts sessions.

`DEVID_ONLY_TERMS_*` in `scripts/appstore_listing.py` holds the obvious wording
in each language. It is a tripwire, not a proof.

```bash
python3 scripts/asc_push_listing.py                     # dry run: per-locale, per-field diff
python3 scripts/asc_push_listing.py --apply --version 1.54.0 --platform IOS
python3 scripts/asc_listing_preflight.py --texts-only   # what CI runs; no key needed
python3 scripts/asc_listing_preflight.py --version 1.54.0   # before every ASC submission
```

The pusher writes only to an editable version (PREPARE_FOR_SUBMISSION /
*_REJECTED), creates missing locales, never deletes one, gives a localization
with no support or marketing URL en-US's (the store will not submit a version
while any localization lacks a support URL, and the read-back checks it), and
never touches What's New (that is `asc_submit.py --whatsnew-dir`; the order of
the release steps is in "Releasing a version to the App Store" above).

`scripts/check_paywall_claims.sh` guards the repo *sources*. It cannot see what
App Store Connect is actually serving, and the gap between those two has bitten
three times:

| date | source | what the store served |
|---|---|---|
| 2026-08-28 | caption fixed in v1.51 | 1.52.0 screenshots still sold Team + Lifetime |
| 2026-08-30 | PR #484 re-shot the paywall screenshot | never uploaded |
| 2026-08-31 | description fixed in v1.52.1 | live macOS copy still sold Team at $9.99/$99.99 |

The preflight reads ASC (read-only, GETs only) and checks what the repo
cannot answer:

1. **SKU-vs-copy** — the description must not name a tier whose SKU is not
   `APPROVED`. This compares the store's words against the store's own product
   catalogue, so it needs no repo source and cannot go stale.
2. **Listing drift** — every live locale's description, keywords, promotional
   text and subtitle vs `CLI Pulse Bar/appstore/<locale>/`, and every repo
   locale present on the store.
3. **Screenshot drift** — every live screenshot vs the local composed PNG of the
   same name, compared on decoded pixels because ASC re-encodes on ingest. In
   the iPhone, iPad, Apple Watch and Mac sets, which this repo composes whole per locale, a
   live screenshot with no local panel of its name fails: that is a set nobody
   replaced (the April 2026 iPad set would have reached 1.55.0 that way). So
   does a locale with its own panels (`SHOT_SOURCES`) and no set of one of its
   platform's types: App Store Connect shows it another locale's panels (an
   iPad push stopped part-way would have left ja, ko, es and zh-Hant on the
   English ones).

Check 5, **What's New** (with `--whatsnew-dir`), compares every localization of
the version, per platform, with the text `asc_submit.py` would write; empty
counts as different (see "Releasing a version to the App Store" above). Check
4, the panels, is repo-only (`--require-shots`, below).

⚠️ **Drift runs in both directions.** On 2026-08-31 the store was stale on the
subscription paragraph *and* newer than the repo on the privacy section.
Pushing either side verbatim would have regressed the other. Read both lists the
script prints before acting.

The store comparison needs the ASC key, so it cannot run in CI — it is a
release-time step on the owner's machine. Exit 2 means it could not check, which
is not a pass. The repo-text half (`--texts-only`: limits, keyword format,
Guideline 2.3.10 platform names in six languages, untranslated English,
characters App Store Connect has not been seen to accept, inline
copies in pushers) runs in `repo-hygiene.yml`, with `--require-shots` (every
listing locale's five composed iPhone panels, four composed iPad panels, four
Apple Watch panels and seven composed Mac panels, their `compose.json`, the committed raws they were drawn
from, and for the Mac a `render.json` that says a clean store render drew them).

### iPhone screenshots (six languages)

Captured without a tap from a DEBUG simulator build, composed with per-language
captions, pushed per locale. Layout and locale mapping: `scripts/appstore_screenshots.py`.

```bash
"CLI Pulse Bar/scripts/capture_ios_screenshots.sh"            # -> screenshots/ios-raw/<lang>/
python3 "CLI Pulse Bar/scripts/compose_appstore_ios_screenshots.py" --all   # -> ios-composed/<lang>/
python3 scripts/asc_push_screenshots.py --version 1.54.0     # dry run: per-locale files + md5
python3 scripts/asc_push_screenshots.py --apply --platform IOS --version 1.54.0
python3 scripts/asc_listing_preflight.py --texts-only --require-shots
```

The capture launches the app with `-CLIPulseScreenshotDemo YES
-CLIPulseScreenshotScreen <screen>` (compiled out of Release; see
`ScreenshotLaunch.swift`), which enters the shipped Demo mode on that screen with
no network and no permission prompt. The capture uninstalls CLI Pulse from the
simulator first (its data there goes) and refuses a device with any app running
on it, CLI Pulse included, unless `--force` (iOS's own `com.apple.*` jobs do not
count). The compositor publishes a set only when every panel passed, with a
`compose.json` of their md5s; a failing or interrupted run leaves its panels in
`ios-composed/<lang>.rejected/` or discards them, withdraws the old
`compose.json`, and nothing pushes a set without one. The pusher replaces only
the `APP_IPHONE_67` set, uploads and waits for the new panels before deleting
the old, removes its own uploads on any failure (a rerun reuses the finished
ones), and refuses while the version waits for review (withdraw the iOS
submission only). App Store Connect reports a panel COMPLETE before it fills
in its checksum, so the read-back, and a rerun that finds such a panel, wait
for the checksum rather than calling it a mismatch or replacing it. It also
lists a set in its previous order for a while after the order is set (5 of 7
iPad locales in 1.57 failed on that alone), so the read-back waits, for at most
`ORDER_TIMEOUT`, for the order it sent.

The same launch, capture script and compositor make the iPad set (below): a
caption change recomposes both.

The raw captures and the composed sets are committed (`ios-raw/<lang>/`,
`ios-composed/<lang>/` with `compose.json`), and CI fails if a listing locale's
set is missing or not what a clean compose run wrote, including a set whose
recorded captions are no longer the compositor's `COPY`: a caption change in
`compose_appstore_ios_screenshots.py` needs its recompose committed with it
(`--all` recomposes from the committed captures; no simulator needed). CI also
fails when `ios-raw/<lang>/` is not exactly the captures that `compose.json`
records the set was drawn from (by md5: a missing, changed or stray capture),
so a recapture needs its recompose committed with it too, and the committed
captures are always the ones behind the committed panels. The hand-shot 1.53.0
set (`screenshots/ios/`, `screenshots/ios-zh/`) was retired with the first
capture in this layout.

### iPad screenshots (six languages)

The iOS app runs on iPad (`TARGETED_DEVICE_FAMILY = 1,2`), so App Store Connect
requires a 13" iPad set (`APP_IPAD_PRO_3GEN_129`) to submit it. It is four
of the iPhone set's five screens, with their captions, captured by the same DEBUG launch on
the existing `iPad Pro 13-inch (M5)` simulator, where the app shows its own
regular-width layout (`iPadSplitView`), in portrait, 2064x2752, the size of the
panel (App Store Connect takes it for the 13" display, and a headless
simulator cannot be rotated). In portrait the split view keeps its sidebar
beside the screen (measured on the 1.55 capture), so the panels show the iPad
layout without a rotation step. The iPad status bar also shows the date, drawn
by SpringBoard in the simulator's own language, which `-AppleLanguages` on the
launch does not reach: for the iPad set the capture script sets the simulator's
language to each capture language (restarting SpringBoard) and puts the old one
back at the end. Never put iPhone captures on an iPad canvas: App Review rejects
iPhone screenshots dressed as iPad ones (guideline 2.3.3), and every step here
refuses them (the capture script checks the simulator's family and each
capture's size, the compositor each raw's size, the pusher and
`--require-shots` each panel's).

**Four panels, not five (1.56, owner's decision).** On the 13" iPad the
Overview fits without scrolling, so the `cost` capture repeated the overview
panel's Cost Summary and Provider Usage under a faded strip of its tiles. The
iPad set is `IPAD_SCREENS` (overview, providers, sessions, alerts), and each
panel keeps its iPhone number (`01`, `02`, `04`, `05`; `Platform.numbering`
in `scripts/appstore_screenshots.py`), so it shares the iPhone's file names and
captions. The capture script refuses `--set ipad --screens cost`, and the
compositor and `--require-shots` refuse a `03_cost` left in `ipad-raw/` or
`ipad-composed/`.

```bash
"CLI Pulse Bar/scripts/capture_ios_screenshots.sh" --set ipad --app <Debug iphonesimulator .app>
                                                   # -> screenshots/ipad-raw/<lang>/
python3 "CLI Pulse Bar/scripts/compose_appstore_ios_screenshots.py" --set ipad --all   # -> ipad-composed/<lang>/
python3 scripts/asc_push_screenshots.py --display-type APP_IPAD_PRO_3GEN_129 --version 1.55.0   # dry run
python3 scripts/asc_push_screenshots.py --apply --platform IOS --display-type APP_IPAD_PRO_3GEN_129 \
    --version 1.55.0
python3 scripts/asc_listing_preflight.py --texts-only --require-shots
```

The capture's READY line is printed only when the requested tab's screen
reports itself showing (`ScreenshotLaunch.ShowsTab`), not only when
`state.selectedTab` names it: until 1.55 the iPad split view kept a selection
of its own that started on the Overview and followed `selectedTab` only
through `.onChange`, which does not fire for the value a view starts with. By
that code, an iPad capture of any screen would have been the Overview under
that screen's name, READY and all. Found by reading the code, then confirmed:
a build with the old selection stops the capture with `ERROR alerts: showing
the Overview screen, not Alerts`. The
pusher treats the iPad set as it does the iPhone's (compose.json, upload
before delete, rollback, read-back) and touches only the `APP_IPAD_PRO_3GEN_129`
sets of the IOS version, creating the ones a locale lacks (1.54.0 had an iPad
set on en-US and zh-Hans only, both English). Its `compose.json` records the
Pillow it was composed with, and the committed sets recompose byte for byte
with that version (`scripts/test_appstore_screenshots.py`).

The April 2026 set (`screenshots/ipad/`: English only, captured on a real iPad
signed in to the owner's account, with real project names, paths, alerts and
subscriptions, and cards and settings the app no longer has), its compositor
`compose_appstore_ipad_screenshots.py` and `generate_ipad_screenshots.swift`
were retired for 1.55.0. Git history keeps them; nothing reads them.

### Apple Watch screenshots (six languages)

The iOS version also carries an Apple Watch set (`APP_WATCH_ULTRA`, 422x514,
the size App Store Connect takes for the Apple Watch Ultra 3): the Watch app's
four pages (Pulse, Quota, Live, Alerts), captured from the Watch app itself on
the existing `Apple Watch Ultra 3 (49mm)` simulator by the same capture script.
The Watch app has a capture launch of its own (`WatchScreenshotLaunch.swift`,
DEBUG only, the same two arguments): it opens the requested page and holds
Demo's data as a Watch holds it just after a signed-in iPhone relays its
refresh, since a Watch never sees the phone's Demo (the phone relays nothing
without a signed-in identity). The relay is the only way the app's own quota
alert reaches a Watch; the Watch's own refresh reads the cloud's alert rows,
which never hold it. That is the dashboard through the cloud mapping
(`APIClient.dashboardSummary(from:)`), the legacy provider summary projected as
the Watch projects it, machine cards only for devices that report machine
health (`WatchDeviceTrim`), the sessions in their REST query's order, and the
alerts in the iPhone's order (the cloud's rows newest first, then the quota
alert). It never restores a session, activates WatchConnectivity or refreshes. watchOS has no status-bar override and no
light appearance, so the Watch's clock reads the time of the capture.

A Watch panel is the capture itself, without a caption (a caption at 422x514
would be unreadable). simctl writes Watch screenshots with an alpha channel,
which App Store Connect refuses, so the compositor writes each one as opaque
8-bit RGB (any transparent pixel on black) and records `compose.json` like the
other sets, without captions.

```bash
# the "CLI Pulse iOS" Debug simulator build also builds the Watch app:
"CLI Pulse Bar/scripts/capture_ios_screenshots.sh" --set watch \
    --app <DerivedData>/Build/Products/Debug-watchsimulator/"CLI Pulse Watch.app"
                                                   # -> screenshots/watch-raw/<lang>/
python3 "CLI Pulse Bar/scripts/compose_appstore_watch_screenshots.py" --all   # -> watch-composed/<lang>/
python3 scripts/asc_push_screenshots.py --display-type APP_WATCH_ULTRA --version 1.56.0   # dry run
python3 scripts/asc_push_screenshots.py --apply --platform IOS --display-type APP_WATCH_ULTRA \
    --version 1.56.0
python3 scripts/asc_listing_preflight.py --texts-only --require-shots
```

Until 1.56 the store's Watch sets (en-US and zh-Hans only; every other locale
showed en-US's) were older captures, and `screenshots/watch/` held images
an AppKit script (`generate_watch_screenshots.swift`) drew with figures of its
own; that script and those images were retired for 1.56.0.

### Mac screenshots (six languages)

The Mac App Store set is drawn from the real SwiftUI views by the QA build's
offscreen renderer (docs/qa/macos-offscreen-renders.md, "The store set"), with
Demo data, composed with the iPhone set's caption code, and pushed per locale to
the macOS version's `APP_DESKTOP` sets. Seven store locales, six sets (es-ES and
es-MX share `es`).

```bash
scripts/lib/build_env.sh xcodebuild build -project "CLI Pulse Bar/CLI Pulse Bar.xcodeproj" -scheme "CLIPulse QA" \
  -configuration "Debug QA" -destination platform=macOS -derivedDataPath build/qa   # shared packages; see "Swift packages for local builds"
scripts/render_macos_qa_views.sh --set store --app "build/qa/Build/Products/Debug QA/CLIPulse QA.app"
                                                   # -> screenshots/macos-raw/<lang>/ (+ render.json)
python3 "CLI Pulse Bar/scripts/compose_appstore_macos_screenshots.py" --all   # -> macos-composed/<lang>/
python3 scripts/asc_push_screenshots.py --platform MAC_OS --version 1.54.0     # dry run
python3 scripts/asc_push_screenshots.py --apply --platform MAC_OS --version 1.54.0
python3 scripts/asc_listing_preflight.py --texts-only --require-shots
```

**It shows only what the Mac App Store build has.** The QA build is Debug,
unsandboxed and on the `qa` channel, so the store set (`-CLIPulseRenderSet
store`, `QARenderSnapshot.storeCatalog`) draws only surfaces whose visible UI is
the same in the Mac App Store build: Overview (first and last page), Providers,
Alerts, the first page of Pet, and the usage panel that slides out of the
Overview (the Usage Dashboard) or, since 1.58, of the Codex card on the
Providers tab (its provider mode, with this Mac's Projects and Sessions,
framed as a laptop shows it: docs/qa/macos-offscreen-renders.md). It leaves out Sessions (sells helper control and, unsandboxed, the
in-app terminal), Machine (reads a helper; differs sandboxed), Settings
(Companion CLI is hidden in QA only), the provider editor (a QA-only banner),
Subscription (no StoreKit products in QA), setup and signed-out pages (setup v2
flags are on in QA), and every Pet page after the first (the Debug build's test
buttons). `QARenderSnapshot.storeSurfaceProblem` refuses anything else, and
`QARenderSnapshotTests` plants each one. The store set refuses to run in a build
with `DEVID_BUILD`, and **`DEVID_BUILD` must never be defined in either `Debug
QA` configuration** (`scripts/ci_check_qa_scheme.py` fails if it is). The
Overview's Activity card and the usage panel read this Mac's local-scan archive,
so the store set writes a sample one (Claude and Codex only, what the scanner
records) inside the QA home before the app reads it, and refuses to write it
anywhere else.

Each language's `render.json` records what the build that drew it measured:
`devidBuild`, `remoteControlAvailable`, the language in effect and the region
it was formatted on (`-AppleLocale`, the iPhone capture's regions; Spanish on
Mexico's for both es-ES and es-MX), the backing scale, overlay scroll bars, the
local history's providers, the panel's settle and dark backdrop, the cost
shot's shortened popover (so the Overview scrolled to its end opens just above
a whole card, `QARenderSnapshot.alignedCard`), every file's md5, warnings and refused requests. The compositor,
`--require-shots` and the Mac pusher refuse raws whose `render.json` is not a
clean store render (`render_problems` in `scripts/appstore_screenshots.py`). A Mac `compose.json` also records the app
version that drew the set; the footer of every popover shows it ("CLI Pulse
v1.54.0"), so the pusher refuses `--apply --platform MAC_OS` unless it equals
`--version`: **each release that pushes Mac screenshots renders and composes
them again.** The raws and the sets are committed like the iPhone's; a caption
change in `compose_appstore_macos_screenshots.py` needs its recompose committed
with it (`--all`, from the committed raws; no QA build needed). The pusher
creates a missing `APP_DESKTOP` set, and when the old set and the new one would
not fit in App Store Connect's 10 it deletes only the overflow first (the rest
once the new ones are COMPLETE).

**What that costs the repository.** This repository is public and its history
keeps every committed PNG. One Mac set is about 46 MB (the raws about 29 MB, of
which the six 3x usage panels are about 15 MB; the composed panels about 17
MB), and because the footer carries the version, each release that pushes Mac
screenshots adds a new one rather than reusing blobs. Push new Mac screenshots
only in releases whose Mac UI changed; a release that keeps the listing's
screenshots needs no render. If that becomes routine, move the raws out of git
(a release asset, with render.json's md5s committed) rather than keep adding
them.

The v1.28 set (`screenshots/macos/`: English only, captured from a real signed-in
account, with the removed Swarm tab) and its generators
(`compose_appstore_screenshots.py`, `capture_macos_screenshots.sh`,
`generate_screenshots.swift`) were retired with the first set in this layout;
`appstore_metadata.py` and `resubmit.py` no longer upload Mac screenshots.

### Names that stay English in every language

"CLI Pulse", "Companion CLI" and "Yield Score" are names, not words to
translate: every `.lproj` catalogue, listing text, What's New and caption keeps
them in English, capitalized as here ("Yield Score" is the owner's call of
2026-09-30). `CompositionGrammarTests` pins Yield Score key by key in every
catalogue. For CLI Pulse it only keeps the name from breaking across lines and
checks that each catalogue uses it in more than 50 strings, so a single
translated "CLI Pulse" would still pass. `MacSettingsCopyTests` pins Companion
CLI, and the listing check's English-leftover heuristic accepts CLI Pulse and
Yield Score inside CJK text (`_ALLOWED_LATIN_NAMES` in
`scripts/appstore_listing.py`). The Yield Score card's hint names its switch by
the whole label, "Track git activity (Yield Score)", suffix included;
`MacSettingsCopyTests` pins that in every language. Traditional Chinese word
choices are a different list: `scripts/zh_hant_terms.json`.

## Active vs Archived

### Active

- `CLI Pulse Bar/`
- `helper/`
- `backend/supabase/`
- `docs/`
- `PRIVACY.md`
- `TERMS.md`

### Archived or historical

- `archive/legacy-root/`
- `archive/backend-fastapi-legacy/`

## Current Technical Direction

- App auth and sync are Supabase-based
- Cloud Sync is account-based, not direct device-to-device pairing
- The Mac helper is the source of local collection and sync
- Claude, Gemini, Codex, and other provider collectors are implemented inside
  `CLIPulseCore` and helper-side parsing logic

## Remote Control (phone → Mac) — read this before touching `LAN*` files

Shipped 2026-09-04/05 in PRs #527, #528, #529, #530, #531, #532. A paired
iPhone watches, types into, starts, stops and approves AI-CLI sessions on the
Mac. Developer ID only: the MAS build has no `com.apple.security.network.server`
entitlement, so `MASSandboxGate` reports it unavailable there. It is off on the
Mac unless turned on (`RemoteControlFeature`).

### Shape

```
iPhone  LANSessionControlClient ─┐                    ┌─ LocalSessionControlClient ── UDS ── helper
                                 │  TLS-PSK + frames  │
                                 └─ LANLinkAgentSession (in the APP, not the helper)
```

- **The frame layer is one thing**: 4-byte big-endian length + UTF-8 JSON, 1 MiB
  cap, four envelope kinds, per-subscription monotonic `seq`. `LANLinkChannel`
  is the seam; both a real `NWConnection` and an in-memory test pair conform, so
  the whole router is tested without sockets.
- **The agent lives in the app.** It holds the helper's auth token, which never
  crosses the network.
- **Redaction happens at egress**, in `LANEgressRedactor`, per session. The
  Swift helper's `output_delta` is NOT redacted (the Python one is) — this is
  the only thing standing between a secret and the network. Proven live at both
  layers 2026-09-04.

### Invariants — breaking one of these is the whole point of the feature

1. **No polling.** Nothing pulls; the socket and the helper's event stream push.
2. **No public or plaintext mode.** There is no unencrypted path and no
   unauthenticated topic.
3. **Pairing is QR + SAS + a Mac-side Approve**, 60 s, one at a time. The QR's
   expiry is enforced on BOTH the shown-QR and awaiting-approval states.
4. **Per-phone permission is proven at the application layer**: hello carries
   the phone's did plus an HMAC over the connection's RFC 5705 exporter, keyed
   by the shared per-peer key. Do NOT try to read the TLS PSK identity on the
   server — it works on macOS 26.5 and returns nothing on CI's older macOS, and
   installing a selection block CHANGED the handshake there.
   ⚠️ The paired records are **asymmetric**: on the Mac `id` is the phone's did,
   on the phone `id` is the MAC's did. The phone must bind with
   `PairedPeer.phoneDeviceID`, never `peer.id`. Sending the wrong one silently
   downgrades the link to read-only, and a symmetric test id will not catch it.
5. **`local_control_enabled` is the user's revocation lever** and is re-checked
   every heartbeat, fail-closed. The helper checks it only once per
   subscription, so the agent must keep asking.
6. **Do not touch `RemoteSessionPlane.isEnabled`.** That is the RETIRED cloud
   session plane's switch, mirrored in the app and the helper and drift-gated.
   It is unrelated to this feature.

### Gotchas that have already cost time

- The Mac's listener is **not** Wi-Fi-only: nothing constrains its interfaces.
  It binds a remembered port (default 51000) so a typed address stays valid.
- `posix_spawnp` searches the PARENT's PATH. The helper's LaunchAgent PATH is
  bare, so provider argv[0] must be an absolute path resolved through the
  augmented search — otherwise "available" providers fail to spawn.
- Approvals expire. `decide` refuses a past-TTL row, `waitForDecision` expires
  the row it timed out on, and the daemon sweeps every 5 s. Before this, a late
  approval "succeeded" after Claude had already fallen back to deny.
- A short PTY write is lost input, not success. The master is non-blocking.
- Driving Claude Code's TUI blind: text and the carriage return in one burst is
  treated as a PASTE and the return is swallowed. Send the text, wait ~10 s,
  then send `\r`.
- `swift test` here compiles macOS only; the iOS-only screens
  (`LANRemoteScreens.swift`) need the `CLI Pulse iOS` scheme to be type-checked.
- 🚨 **A green `swift test` is not the whole suite.** CI runs the core tests five
  times: plain, under the Japanese, ROC and Buddhist calendars, and with
  `-Xswiftc -DDEVID_BUILD`. `Package.swift` does not define `DEVID_BUILD`, so the
  plain pass compiles every `#if DEVID_BUILD` file (`AppUpdater.swift` among
  them) to nothing. **Run the plain and the DEVID pass before trusting a green
  run on anything DEVID-gated**, and prefer a `#if DEVID_BUILD` behavioural test
  to a source guard. How many tests there are: read it from the last CI run.
- 🚨 **This Mac's SDK is newer than CI's, so a local green does not mean CI
  compiles** (see "What CI runs"). `case .wifiAware` on `NWError` compiled here
  and was an error on the runner. For a non-frozen enum from a framework, prefer
  a plain `default:`; `@unknown default` is only safe once every case you NAME
  exists on the runner's SDK too. The same goes for any recently added API, and
  for `xcodebuild -destination 'generic/platform=iOS Simulator'` run here.
- ⭐ **Before building a mechanism to collect evidence, count the installs that
  could ever supply it.** A feature of one channel gets readings from that
  channel only, and no mechanism changes that.

### Checking it on real devices

The repository has no scripted phone. A small tool built against `CLIPulseCore`
can play one and drive the shipping code paths. When a hardware check has two
possible causes, log what tells them apart.

### Owner gates

The ciphertext relay (plan M2) is NOT built. Its design failed review on five
blockers, and Tailnet connect-by-address shipped instead. If it is ever built,
its `realtime.messages` RLS migration is an **owner gate** — do not apply
migrations. The Phoenix client it needs already exists in git history at
`e067c4fb^` (`RemoteSessionEventStream.swift`, 591 lines); port it rather than
writing one.

## Safe Validation Commands

Run these before shipping collector or helper changes:

```bash
(cd helper && python3 -m pytest -q)   # the WHOLE directory — see below
swift test --package-path "CLI Pulse Bar/CLIPulseCore"
```

Run the whole `helper/` suite, not one file: Helper CI's step is bare
`pytest -q` under `working-directory: helper`, and one test file can break on a
change to a module that another one covers.

A CLIPulseCore test names its `UserDefaults` suite with
`TestFiles.suite("SomeTests")`: a name of its own leaves a file in
`~/Library/Preferences` after every run.

When touching `backend/supabase/` SQL, app/helper/Android RPC call sites,
or edge functions, also run the static contract smoke (no network, no
credentials):

```bash
python3 backend/supabase/ci_check_rpc_contract.py
```

### Android validation (requires Java runtime)

```bash
cd android && ./gradlew testDebugUnitTest
```

If the machine lacks a Java runtime, state this explicitly rather than
skipping Android validation silently.

### Live integration tests

The default `swift test` run is deterministic and offline. To also run
the live Claude collector chain (requires real credentials on the machine):

```bash
RUN_LIVE_TESTS=1 swift test --package-path "CLI Pulse Bar/CLIPulseCore"
```

### Swift packages for local builds

About 2.4 GB of every derived data is sentry-cocoa's SourcePackages, so local,
non-release `xcodebuild` runs share one resolved copy,
`~/Library/Caches/CLIPulse-build/SourcePackages-<hash>`, keyed by
`Package.resolved` and the package requirements. Build through
`scripts/lib/build_env.sh xcodebuild …` (or source it and splice `SPM_ARGS`, as
`capture_ios_screenshots.sh` does): it resolves once under a lock, adds
`-clonedSourcePackagesDirPath <dir> -disableAutomaticPackageResolution` and
`COMPILER_INDEX_STORE_ENABLE=NO`, and leaves `Package.resolved` alone (measured
2026-10-15). Run the helper of the checkout you are building; for another
checkout's project it warns and adds no packages. Keep one derived data per
checkout.

By default every checkout with the same packages shares that one directory,
worktrees included, and also when they build at the same time: nothing holds a
lock during the build. Each build rewrites the directory's `workspace-state.json`,
and two worktrees building on one directory at once has not been measured (only
one after the other, 2026-10-15). When you build in several
worktrees concurrently, give each checkout its own root, e.g.
`CLIPULSE_SPM_ROOT="$HOME/Library/Caches/CLIPulse-build/<worktree>"`. Never move
or rename the directory (its `workspace-state.json` holds absolute paths), and
delete it only when no build is using it. `CLIPULSE_SPM_DIR=off` turns it off;
CI is unchanged.
Signed and release builds (`build-appstore.sh`, `build_signed_app.sh`, the
Developer ID DMG) stay cold and do not use it.

For `swift test`, agents add `--disable-index-store`. Worktrees that test one at
a time may share one `--scratch-path`: measured 2026-10-15, a second worktree's
run recompiled CLIPulseCore into the same scratch without error and reused its
2.2 GB of Sentry artifacts.

### Backend SQL validation

`supabase-ci.yml` runs when `backend/supabase/` or a caller of it changes:

- static guards: `search_path` of SECURITY DEFINER functions, the RPC contract
  with the apps and the helper, date windows, alert types, and the cascade that
  deletes an account's rows;
- the Deno tests of the edge functions;
- SQL suites on a fresh Postgres: access across users, the webhook queue of a
  fresh install, and one job for each later migration that has a
  `backend/supabase/tests/run_*.sh`.

A new migration with logic in it gets such a script and a job. The other
`*.test.sql` files there have no job: run them by hand with `psql` when you touch
what they cover. Also check that the migration and `schema.sql` agree.

After applying any migration to production, and in each release's
verification, run the read-only ops check
`backend/supabase/ops/check_cron_references.sql` (one SELECT, e.g. with the
Supabase MCP's `execute_sql`). It must return no rows: every table that a
pg_cron job's functions name exists. From v0.21 until v0.87 the nightly
retention cleanup named a table that never existed, rolled back its other
deletes with it, and cron recorded every run as succeeded.

In each release's verification, also run
`backend/supabase/ops/check_anonymous_install_retention.sql` (one SELECT). It
must return no rows (on the day v0.88 is applied, before the job's first run,
the one expected row is 'no run recorded'). Each row it can return names one
way the 400-day promise in PRIVACY.md could quietly stop holding: the nightly
prune job (v0.88) is missing, inactive, or runs another command; the prune
function is no longer v0.73's; the job has never run, its last run failed, or
no run started in the last 26 hours; or a row is older than 401 days. Until
2027-09-10 the prune has nothing to delete, so a job that works and one that
does not look the same from its run history alone.

Once migrate_v0.91 is applied, each release's verification also runs
`backend/supabase/ops/check_webhook_jobs_retention.sql` (one SELECT). It must
return no rows (after the apply and before the next nightly cleanup, the one
expected row is 'finalized jobs overdue': the backlog the old cleanup never
deleted). A finished webhook job is eligible for deletion 24 h after
finalization and is removed by the next successful nightly cleanup. Each row
the check can return names one way that could quietly stop holding: the
nightly cleanup job (`cleanup_expired_data_nightly`) is missing, inactive, or
runs another command or schedule; the cleanup function is no longer v0.91's;
the job has never run, its last run failed, or no run started in the last 26
hours; a finalized job is more than 49 hours old; a job is pending more than a
day; or a pending job has used its attempts with no request in flight
(v0.89's bug back). The overdue row is the one that matters most: the
webhook DELETE runs in its own savepoint, so when it fails with an error the
cleanup catches (a lock timeout, say) the cleanup warns and cron still records
the run as succeeded. A statement timeout is not caught: it cancels the whole
run, all four tables, and cron records it as failed. The check prints a
changed command only as its md5 and never a run's message; its header has the
private query for the raw values.

### Migration numbering — one number, one migration, forever

**Before you name a new `backend/supabase/migrate_vX.YY_*.sql`, run:**

```bash
ls backend/supabase/migrate_v*.sql | sort -V | tail -5
```

Take the next unused number. Never reuse one, **even if the existing file is on
a branch you have not merged yet** — parallel work is normal here and two
sessions picking "the next number" at the same time is exactly how this breaks.

Why it matters: these files are the only record of what has actually been
applied to production, and they are matched **by number**. Two different
migrations sharing a number means nobody can later answer "did v0.70 run?" —
the answer becomes "which v0.70?". The database will not stop you: both apply
cleanly, and the damage only surfaces months later during an incident.

If your branch already carries a number that has since been taken on `main`,
**renumber yours** — `main` wins, because its migration has usually already
been applied to production. Rename the file, update any reference to it, and
say so in the PR.

CI enforces this: `scripts/check_migration_numbers.sh` fails the build on a
duplicate. Run it locally before pushing.

## If You Are a New AI Starting Work

1. Read this file, then `README.md`.
2. Read `BRANCHING.md` before starting a task branch or reusing one.
3. Everything pushed here is public at once, a draft pull request included.
