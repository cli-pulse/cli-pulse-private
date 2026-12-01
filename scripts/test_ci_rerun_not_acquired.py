#!/usr/bin/env python3
"""Offline tests for scripts/ci_rerun_not_acquired.py's decisions.

The job and annotation shapes below are copied from real runs of this
repository (fields trimmed):

  - run 46659710380 (Swift CI, push to main e49cce47, 2026-12-01), attempt 1:
    "Build CLI Pulse Watch" was never given a runner;
  - run 44148176697 (Swift CI, push to main 698bd7b2, 2026-11-17), attempt 1:
    two jobs never got a runner AND "HelperSwift Package tests" really failed.
    The second must not be rerun automatically: a real failure has to be seen.

What these cannot show is GitHub's side: that `workflow_run` fires, and that
the job's token may read annotations and rerun. That is checked live, on the
first not-acquired run after this is on main.

Stdlib only; Repo Hygiene runs it on every pull request.
"""
from __future__ import annotations

import copy
import importlib.util
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("ci_rerun_not_acquired", HERE / "ci_rerun_not_acquired.py")
m = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(m)

REPO = "cli-pulse/cli-pulse-private"
SHA = "e49cce47ec0ec93e1130b5aae8bec553f8376714"

RUN_MAIN = {
    "id": 46659710380, "name": "Swift CI", "path": ".github/workflows/swift-ci.yml", "event": "push",
    "status": "completed", "conclusion": "failure", "run_attempt": 1, "head_branch": "main",
    "head_sha": SHA, "head_repository": {"full_name": REPO}, "pull_requests": [],
}
NOT_ACQUIRED_JOB = {
    "id": 142685695202, "name": "Build CLI Pulse Watch", "status": "completed", "conclusion": "cancelled",
    "runner_id": 0, "runner_name": "", "steps": [],
    "check_run_url": f"https://api.github.com/repos/{REPO}/check-runs/142685695202",
}
OK_JOB = {"id": 1, "name": "CLIPulseCore unit tests", "conclusion": "success", "runner_id": 7,
          "runner_name": "GitHub Actions 7", "steps": [{}] * 6}
SKIPPED_JOB = {"id": 2, "name": "Full matrix gate", "conclusion": "skipped", "runner_id": 0,
               "runner_name": "", "steps": []}
ANNOTATIONS = [
    {"annotation_level": "failure", "path": ".github",
     "message": "The job was not acquired by Runner of type hosted even after multiple attempts"},
    {"annotation_level": "notice", "path": ".github",
     "message": "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."},
]
# Run 44148176697 attempt 1: two never acquired, one real test failure.
MIXED = [
    {"id": 134268972799, "name": "SensorProbe Package tests", "conclusion": "cancelled", "runner_id": 0,
     "runner_name": "", "steps": []},
    {"id": 134268972813, "name": "HelperSwift Package tests", "conclusion": "failure", "runner_id": 1000037026,
     "runner_name": "GitHub Actions 1000037026", "steps": [{}] * 8},
    {"id": 134268972974, "name": "Build CLI Pulse Bar", "conclusion": "cancelled", "runner_id": 0,
     "runner_name": "", "steps": []},
]

failures: list[str] = []


def check(name: str, got: tuple[bool, str], want: bool, why_has: str = "") -> None:
    ok, why = got
    if ok != want or (why_has and why_has not in why):
        failures.append(f"{name}: got ({ok}, {why!r}), want {want}" + (f" with {why_has!r}" if why_has else ""))


def run(**changes) -> dict:
    r = copy.deepcopy(RUN_MAIN)
    r.update(changes)
    return r


# ── decide_run ──────────────────────────────────────────────────────────────
check("main push, attempt 1", m.decide_run(run(), REPO, "main", 1), True)
check("attempt 2 still allowed", m.decide_run(run(run_attempt=2), REPO, "main", 2), True)
check("attempt 3 is past the cap", m.decide_run(run(run_attempt=3), REPO, "main", 3), False, "cap")
check("stale event for an older attempt", m.decide_run(run(run_attempt=2), REPO, "main", 1), False, "stale")
check("cancelled run (concurrency)", m.decide_run(run(conclusion="cancelled"), REPO, "main", 1), False)
check("success", m.decide_run(run(conclusion="success"), REPO, "main", 1), False)
check("still running", m.decide_run(run(status="in_progress", conclusion=None), REPO, "main", 1), False)
check("fork", m.decide_run(run(head_repository={"full_name": "someone/fork"}), REPO, "main", 1), False, "fork")
check("no head repository", m.decide_run(run(head_repository=None), REPO, "main", 1), False)
check("push to another branch", m.decide_run(run(head_branch="feature"), REPO, "main", 1), False)
check("unwatched workflow", m.decide_run(run(path=".github/workflows/android-ci.yml"), REPO, "main", 1), False)
check("watched path with a ref suffix",
      m.decide_run(run(path=".github/workflows/lint-ci.yml@refs/heads/main"), REPO, "main", 1), True)
check("pull request goes on to the PR check",
      m.decide_run(run(event="pull_request", head_branch="fix/x"), REPO, "main", 1), True)
check("other events", m.decide_run(run(event="workflow_dispatch"), REPO, "main", 1), False)

# ── decide_prs ──────────────────────────────────────────────────────────────
PR = {"number": 810, "state": "open", "head": {"sha": SHA, "repo": {"full_name": REPO}}}
pr_run = run(event="pull_request")
check("open PR at this commit", m.decide_prs(pr_run, [PR], REPO), True)
check("no PR listed (forks list none)", m.decide_prs(pr_run, [], REPO), False)
check("closed PR", m.decide_prs(pr_run, [{**PR, "state": "closed"}], REPO), False, "closed")
check("PR moved on", m.decide_prs(pr_run, [{**PR, "head": {"sha": "0" * 40, "repo": {"full_name": REPO}}}], REPO),
      False, "moved on")
check("PR from a fork", m.decide_prs(pr_run, [{**PR, "head": {"sha": SHA, "repo": {"full_name": "x/y"}}}], REPO),
      False, "another repository")

# ── decide_jobs ─────────────────────────────────────────────────────────────
NA = NOT_ACQUIRED_JOB["id"]
check("one not-acquired job among successes",
      m.decide_jobs([OK_JOB, SKIPPED_JOB, NOT_ACQUIRED_JOB], {NA: ANNOTATIONS}), True)
check("the real mixed run 44148176697 is left alone",
      m.decide_jobs(MIXED, {j["id"]: ANNOTATIONS for j in MIXED}), False, "HelperSwift")
check("annotations unreadable", m.decide_jobs([NOT_ACQUIRED_JOB], {NA: None}), False, "could not be read")
check("annotations missing from the map", m.decide_jobs([NOT_ACQUIRED_JOB], {}), False)
check("cancelled before a runner but no not-acquired annotation (e.g. a concurrency cancel)",
      m.decide_jobs([NOT_ACQUIRED_JOB], {NA: ANNOTATIONS[1:]}), False, "no not-acquired")
check("timed out", m.decide_jobs([{**NOT_ACQUIRED_JOB, "conclusion": "timed_out"}], {NA: ANNOTATIONS}), False)
check("a job that ran steps", m.decide_jobs([{**NOT_ACQUIRED_JOB, "steps": [{}]}], {NA: ANNOTATIONS}), False)
check("a job that had a runner", m.decide_jobs([{**NOT_ACQUIRED_JOB, "runner_id": 5}], {NA: ANNOTATIONS}), False)
check("nothing failed", m.decide_jobs([OK_JOB, SKIPPED_JOB], {}), False, "no failed job")

# ── check_run_id ────────────────────────────────────────────────────────────
if m.check_run_id(NOT_ACQUIRED_JOB) != 142685695202:
    failures.append("check_run_id did not read the id from check_run_url")
if m.check_run_id({"id": 9, "check_run_url": ""}) != 9:
    failures.append("check_run_id did not fall back to the job id")

# ── gate_runs_to_rerun ──────────────────────────────────────────────────────
GATE = {"id": 5, "path": ".github/workflows/ci-gate.yml", "head_sha": SHA, "event": "pull_request",
        "status": "completed", "conclusion": "failure", "run_attempt": 1}
picked = m.gate_runs_to_rerun([
    GATE,
    {**GATE, "id": 6, "conclusion": "success"},
    {**GATE, "id": 7, "status": "in_progress", "conclusion": None},
    {**GATE, "id": 8, "run_attempt": 4},
    {**GATE, "id": 9, "head_sha": "0" * 40},
    {**GATE, "id": 10, "path": ".github/workflows/swift-ci.yml"},
], SHA)
if [g["id"] for g in picked] != [5]:
    failures.append(f"gate_runs_to_rerun picked {[g['id'] for g in picked]}, want [5]")

if failures:
    print("FAIL")
    for f in failures:
        print("  -", f)
    sys.exit(1)
print("OK: ci_rerun_not_acquired decisions")
