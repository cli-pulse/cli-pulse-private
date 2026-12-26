#!/usr/bin/env python3
"""Say whether a pull request needs the app builds, from the paths it changes.

.github/workflows/swift-ci.yml pipes `git diff --no-renames --name-only -z` in
here and appends the answer to $GITHUB_OUTPUT. `apps=false` only when every
path is text that no build reads. Anything else means `apps=true`: a path this
list does not know, and no path at all (`git diff` failed).

scripts/test_ci_scope.py tests it offline. Stdlib only.
"""
from __future__ import annotations

import re
import sys

# The documents at the top and in docs/, What's New, and the App Store texts and
# screenshots. Not every .md: a package may read one as a resource or in a test.
# Not every .txt: the apps ship ThirdPartyNotices.txt.
TEXT = re.compile(r"[^/]+\.md|docs/.*|whatsnew_[^/]*(/.*|\.txt)|CLI Pulse Bar/(appstore|screenshots)/.*")


def needs_apps(paths: list[str]) -> bool:
    return not paths or not all(TEXT.fullmatch(p) for p in paths)


if __name__ == "__main__":
    names = sys.stdin.buffer.read().decode("utf-8", "surrogateescape").split("\0")
    print("apps=" + ("true" if needs_apps([n for n in names if n]) else "false"))
