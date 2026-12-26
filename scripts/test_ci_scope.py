#!/usr/bin/env python3
"""Offline tests for scripts/ci_scope.py: which pull requests need the app builds.

A wrong "text" entry would let a pull request merge without a build of the apps,
so most cases here must answer "build", among them paths that look like text and
are not.

Stdlib only; Repo Hygiene runs it on every pull request.
"""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "ci_scope.py"
CORE = "CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore"
# The files of #901, the pull request of the 1.67.0 release day.
RELEASE_DAY = ["PRIVACY.md"] + [
    f"whatsnew_167/macos-{lang}.txt" for lang in ("en-US", "es-ES", "es-MX", "ja", "ko", "zh-Hans", "zh-Hant")
]

failures: list[str] = []


def check(name: str, stdin: bytes, want: str) -> None:
    got = subprocess.run([sys.executable, str(SCRIPT)], input=stdin, capture_output=True, check=True).stdout.decode()
    if got != f"apps={want}\n":
        failures.append(f"{name}: got {got!r}, want apps={want}")


def z(*paths: str) -> bytes:
    """The paths as `git diff -z` writes them."""
    return b"".join(p.encode() + b"\0" for p in paths)


check("a release day's texts", z(*RELEASE_DAY), "false")
check("documents and store material",
      z("AGENTS.md", "docs/index.yaml", "CLI Pulse Bar/screenshots/ios-raw/ja/01.png", "whatsnew_149.txt"), "false")
check("a store text", z("CLI Pulse Bar/appstore/ja/description.txt"), "false")

check("one Swift file among the texts", z(*RELEASE_DAY, f"{CORE}/DayKey.swift"), "true")
check("a Swift file moved into docs/ (--no-renames lists both paths)",
      z(f"{CORE}/DayKey.swift", "docs/DayKey.swift"), "true")
check("PRIVACY.md with the helper", z("PRIVACY.md", "helper/x.py"), "true")
for shipped in (
    "CLI Pulse Bar/ThirdPartyNotices.txt",
    f"{CORE}/Resources/ja.lproj/Localizable.strings",
    "CLI Pulse Bar/CLI Pulse Bar.xcodeproj/project.pbxproj",
    "scripts/ci_scope.py",
    ".github/workflows/swift-ci.yml",
    "CLI Pulse Bar/設定.swift",
    # .md files, docs/ and whatsnew_* are text only at the top of the repository.
    "HelperSwift/Tests/HelperKitTests/x.md",
    f"{CORE}/Resources/x.md",
    "HelperSwift/docs/x.swift",
    "HelperSwift/whatsnew_1/x.swift",
):
    check(shipped, z("PRIVACY.md", shipped), "true")

check("no path (git diff failed)", b"", "true")
check("a name that is not UTF-8", b"PRIVACY.md\0CLI Pulse Bar/\xff.swift\0", "true")
check("a line break inside a name", z(f"{CORE}/DayKey.swift\nPRIVACY.md"), "true")

if failures:
    print("FAIL")
    for f in failures:
        print("  -", f)
    sys.exit(1)
print("OK: ci_scope")
