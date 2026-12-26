#!/usr/bin/env python3
"""
Tests take a UserDefaults suite's name from TestFiles.suite(), not from a literal with a UUID.

`UserDefaults(suiteName: "SomeTests-<UUID>")` makes a file in
~/Library/Preferences. `removePersistentDomain` empties it and does not delete
it, and the next run has the next UUID, so a developer's Mac collects one file
per suite and run. `TestFiles.suite("SomeTests")` names the suite by a path in
the test run's own folder, which is removed when the run ends.

WHAT FAILS, in the Swift tests of CLIPulseCore and HelperSwift:
  1. a literal after `suiteName:`, other than "group.yyh.CLI-Pulse" (the
     product's own group) and a name built on another one, "\\(suite).privacy",
     without a UUID of its own;
  2. a literal with a UUID that is assigned to a name the file passes after
     `suiteName:` or `forName:`, also as `Self.name` or `SomeTests.name`.
Comments and the text of strings do not count, and line breaks do not matter.

It does not see a name put together with `+`, a UUID with no literal around it
or kept in a variable first, a property of another object (`fixture.suite`), or
a name passed on by a function. The last step of the core tests in swift-ci.yml
looks for the files themselves; nothing does after the HelperSwift tests.

Pure Python on purpose: repo-hygiene runs on Linux.

Usage:
  python3 scripts/check_test_suites.py [--root <tree>]
Exit codes: 0 OK, 1 a suite is named by hand or nothing was scanned.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_apple_strings_parity import swift_masks  # noqa: E402

FOLDERS = ("CLI Pulse Bar/CLIPulseCore/Tests/CLIPulseCoreTests", "HelperSwift/Tests")
HELPER = "TestFiles.swift"
GROUP = '"group.yyh.CLI-Pulse"'

# A property counts by its own name; a call, as TestFiles.suite(, does not count.
PASSED = re.compile(r"\b(?:suiteName|forName):\s*(?:(?:self|[A-Z]\w*)\.)?([A-Za-z_]\w*)\b(?!\s*\()")
AS_SUITE = re.compile(r"\bsuiteName:$")
ASSIGNED = re.compile(r"\b([A-Za-z_]\w*)\s*(?::\s*String[!?]?)?\s*=$")


def suites_named_by_hand(src: str) -> tuple[list[tuple[int, str]], int]:
    """([(line, literal)], how many names come from TestFiles.suite)."""
    literals: list[tuple[int, int]] = []
    text, code = swift_masks(src, literals)
    passed = set(PASSED.findall(code))
    found = []
    for start, end in sorted(literals):
        literal = text[start:end]
        before = code[:start].rstrip()[-200:]
        if AS_SUITE.search(before):
            bad = literal != GROUP and not (literal.startswith('"\\(') and "UUID()" not in literal)
        else:
            assigned = ASSIGNED.search(before)
            bad = "UUID()" in literal and assigned is not None and assigned.group(1) in passed
        if bad:
            found.append((src.count("\n", 0, start) + 1, literal))
    return found, code.count("TestFiles.suite(")


def main() -> int:
    parser = argparse.ArgumentParser(description="UserDefaults suites in tests: use TestFiles.suite().")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    root = parser.parse_args().root.resolve()

    errors, named = [], 0
    for folder in FOLDERS:
        files = [f for f in sorted((root / folder).rglob("*.swift")) if f.name != HELPER]
        if not files:
            errors.append(f"{folder}: no Swift file found, nothing was checked")
        for file in files:
            found, count = suites_named_by_hand(file.read_text(encoding="utf-8"))
            named += count
            errors += [f"{file.relative_to(root)}:{line}: {literal}" for line, literal in found]
    if not named:
        errors.append("no TestFiles.suite( found anywhere: this looked in the wrong place")

    if errors:
        print("test suites: FAILED\n")
        for error in errors:
            print(f"  - {error}")
        print('\nA suite with a name of its own leaves a file in ~/Library/Preferences:\n'
              'use TestFiles.suite("SomeTests"). (TestFiles.swift is in CLIPulseCoreTests; a\n'
              'HelperSwift test needs a copy of it.)')
        return 1
    print(f"test suites: OK, {named} names from TestFiles.suite().")
    return 0


if __name__ == "__main__":
    sys.exit(main())
