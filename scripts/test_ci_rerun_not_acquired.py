#!/usr/bin/env python3
"""Offline tests for scripts/ci_rerun_not_acquired.py's decisions.

The job and annotation shapes below are copied from real runs of this
repository (fields trimmed):

  - run 46659710380 (Swift CI, push to main e49cce47, 2026-12-01), attempt 1:
    "Build CLI Pulse Watch" was never given a runner;
  - run 44148176697 (Swift CI, push to main 698bd7b2, 2026-11-17), attempt 1:
    two jobs never got a runner AND "HelperSwift Package tests" really failed.
    The second must not be rerun automatically: a real failure has to be seen;
  - run 51732108945 (Helper CI, push to main 2a5c01e1, 2026-12-25), attempt 1:
    its one macOS job was never given a runner, and nothing reran it.

It also reads the workflow files: the pull request workflows with a macOS job
are the watched ones, and the lists in the script, ci-rerun-not-acquired.yml and
ci-gate.yml agree.

What these cannot show is GitHub's side: that `workflow_run` fires, and that
the job's token may read annotations and rerun. That is checked live, on the
first not-acquired run after this is on main.

Stdlib only; Repo Hygiene runs it on every pull request.
"""
from __future__ import annotations

import copy
import importlib.util
import json
import re
import sys
import urllib.error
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
# Run 51732108945 attempt 1.
RUN_HELPER = {
    **RUN_MAIN, "id": 51732108945, "name": "Helper CI", "path": ".github/workflows/helper-ci.yml",
    "head_sha": "2a5c01e1d733581116c16d974f2441483911109d",
}
HELPER_JOBS = [
    {"id": 159923328391, "name": "Companion reads the app's copy through cfprefsd (macOS)", "conclusion": "cancelled",
     "runner_id": 0, "runner_name": "", "steps": []},
    {"id": 159923328473, "name": "Helper parity (version sync + method parity)", "conclusion": "success",
     "runner_id": 1000049748, "runner_name": "GitHub Actions 1000049748", "steps": [{}] * 6},
    {"id": 159923328594, "name": "test", "conclusion": "success", "runner_id": 1000049749,
     "runner_name": "GitHub Actions 1000049749", "steps": [{}] * 9},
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
check("Helper CI on main", m.decide_run(RUN_HELPER, REPO, "main", 1), True)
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
check("the real Helper CI run 51732108945 is rerun",
      m.decide_jobs(HELPER_JOBS, {159923328391: ANNOTATIONS}), True)
check("annotations unreadable", m.decide_jobs([NOT_ACQUIRED_JOB], {NA: None}), False, "could not be read")
check("annotations missing from the map", m.decide_jobs([NOT_ACQUIRED_JOB], {}), False)
check("cancelled before a runner but no not-acquired annotation (e.g. a concurrency cancel)",
      m.decide_jobs([NOT_ACQUIRED_JOB], {NA: ANNOTATIONS[1:]}), False, "no not-acquired")
check("timed out", m.decide_jobs([{**NOT_ACQUIRED_JOB, "conclusion": "timed_out"}], {NA: ANNOTATIONS}), False)
check("a job that ran steps", m.decide_jobs([{**NOT_ACQUIRED_JOB, "steps": [{}]}], {NA: ANNOTATIONS}), False)
check("a job that had a runner", m.decide_jobs([{**NOT_ACQUIRED_JOB, "runner_id": 5}], {NA: ANNOTATIONS}), False)
check("nothing failed", m.decide_jobs([OK_JOB, SKIPPED_JOB], {}), False, "no failed job")

# ── check_run_id ────────────────────────────────────────────────────────────
# Distinct ids, so reading the job's id instead of the URL's cannot pass.
job_with_other_check_run = {"id": 1, "check_run_url": f"https://api.github.com/repos/{REPO}/check-runs/777"}
if m.check_run_id(job_with_other_check_run) != 777:
    failures.append("check_run_id did not read the id from check_run_url")
for bad in ("", f"https://api.github.com/repos/{REPO}/check-runs/", f"https://api.github.com/repos/{REPO}/jobs/5", None):
    if m.check_run_id({"id": 9, "check_run_url": bad}) is not None:
        failures.append(f"check_run_id guessed an id from {bad!r}")

# ── latest_gate / gate_needs_rerun ──────────────────────────────────────────
GATE = {"id": 5, "path": ".github/workflows/ci-gate.yml", "head_sha": SHA, "event": "pull_request",
        "status": "completed", "conclusion": "failure", "run_attempt": 1}
newest = m.latest_gate([
    {**GATE, "id": 3},
    GATE,
    {**GATE, "id": 9, "head_sha": "0" * 40},
    {**GATE, "id": 10, "path": ".github/workflows/swift-ci.yml"},
    {**GATE, "id": 12, "event": "push"},
], SHA)
if not newest or newest["id"] != 5:
    failures.append(f"latest_gate picked {newest and newest['id']}, want 5 (the newest of this commit's PR gates)")
if m.latest_gate([], SHA) is not None:
    failures.append("latest_gate of nothing")
for name, gate, want in [
    ("failed", GATE, True),
    ("succeeded", {**GATE, "conclusion": "success"}, False),
    ("still running", {**GATE, "status": "in_progress", "conclusion": None}, False),
    ("attempt cap", {**GATE, "run_attempt": 4}, False),
    ("none", None, False),
]:
    if m.gate_needs_rerun(gate) != want:
        failures.append(f"gate_needs_rerun {name}: want {want}")
if m.GATED != {".github/workflows/swift-ci.yml", ".github/workflows/helper-ci.yml"}:
    failures.append("a rerun of Swift CI or Helper CI has a gate to repair (ci-gate.yml does not wait for Lint)")

# ── the workflow files ──────────────────────────────────────────────────────
WORKFLOWS = {f".github/workflows/{p.name}": p.read_text(encoding="utf-8")
             for p in (HERE.parent / ".github/workflows").glob("*.y*ml")}


def found(pattern: str, text: str) -> str:
    hit = re.search(pattern, text, re.M)
    return hit.group(1) if hit else ""


listed = json.loads(found(r"^    workflows: (\[.*\])$", WORKFLOWS[".github/workflows/ci-rerun-not-acquired.yml"]) or "[]")
if sorted(listed) != sorted(m.WATCHED.values()):
    failures.append(f"ci-rerun-not-acquired.yml starts on {listed}, the script watches {list(m.WATCHED.values())}")
for path, name in m.WATCHED.items():
    if found(r"^name: (.+)$", WORKFLOWS.get(path, "")) != name:
        failures.append(f"{path} is not named {name!r}: `workflow_run` and CI Gate match by name")
gates = re.findall(r'"([^"]+)"', found(r"^ +GATES=\((.*)\)$", WORKFLOWS[m.GATE_PATH]))
if m.GATED != {path for path, name in m.WATCHED.items() if name in gates}:
    failures.append(f"GATED is {sorted(m.GATED)}, but CI Gate waits for {gates}")

# A macOS job may never get a machine, so every pull request workflow with one is
# watched. And it runs on pushes to main only: on another branch it would take the
# same machines twice for one commit, and nothing reads that second run.
macos = {path for path, text in WORKFLOWS.items()
         if re.search(r"^ +runs-on:.*macos", text, re.M) and re.search(r"^  pull_request:", text, re.M)}
if macos != set(m.WATCHED):
    failures.append(f"pull request workflows with a macOS job: {sorted(macos)}; watched: {sorted(m.WATCHED)}")
for path in sorted(macos):
    if not re.search(r"^  push:\n    branches: \[main\]$", WORKFLOWS[path], re.M):
        failures.append(f"{path}: `push:` must start with `branches: [main]`")

# ── request_rerun: a POST is not retried blindly ─────────────────────────────
def http_error(code: int) -> urllib.error.HTTPError:
    return urllib.error.HTTPError("https://api.github.com/x", code, "x", None, None)


class FakeApi:
    """Scripted answers: POST outcomes in order (None = OK, an exception = raised), and GET
    answers by path (a list is consumed in order, the last one repeating)."""

    def __init__(self, posts=(), gets=None, pages=None):
        self.posts = list(posts)
        self.gets = gets or {}
        self.pages = list(pages or [])
        self.calls: list[tuple[str, str]] = []

    def call(self, method, path, body=None):
        self.calls.append((method, path))
        if method == "POST":
            outcome = self.posts.pop(0) if self.posts else None
            if isinstance(outcome, Exception):
                raise outcome
            return None
        answers = self.gets[path]
        return answers.pop(0) if isinstance(answers, list) and len(answers) > 1 else (
            answers[0] if isinstance(answers, list) else answers)

    def paged(self, path, key):
        self.calls.append(("PAGED", path))
        return self.pages.pop(0) if len(self.pages) > 1 else self.pages[0]

    def posted(self):
        return [p for meth, p in self.calls if meth == "POST"]


RUN_PATH = f"/repos/{REPO}/actions/runs/{RUN_MAIN['id']}"
no_sleep = lambda _s: None  # noqa: E731

api = FakeApi(posts=[None])
if not m.request_rerun(api, REPO, RUN_MAIN["id"], 1, sleep=no_sleep) or len(api.posted()) != 1:
    failures.append("a plain accepted POST")

api = FakeApi(posts=[http_error(502)], gets={RUN_PATH: run(run_attempt=2, status="queued", conclusion=None)})
if not m.request_rerun(api, REPO, RUN_MAIN["id"], 1, sleep=no_sleep) or len(api.posted()) != 1:
    failures.append("a 502 whose rerun was in fact accepted must not be posted again")

api = FakeApi(posts=[urllib.error.URLError("reset")], gets={RUN_PATH: run(run_attempt=2, status="in_progress", conclusion=None)})
if not m.request_rerun(api, REPO, RUN_MAIN["id"], 1, sleep=no_sleep) or len(api.posted()) != 1:
    failures.append("no answer, but the rerun was accepted: no second POST")

api = FakeApi(posts=[http_error(502), None], gets={RUN_PATH: run()})
if not m.request_rerun(api, REPO, RUN_MAIN["id"], 1, sleep=no_sleep) or len(api.posted()) != 2:
    failures.append("a 502 that left the run as it was gets exactly one more POST")

api = FakeApi(posts=[http_error(502)], gets={RUN_PATH: run(status="in_progress", conclusion=None)})
if m.request_rerun(api, REPO, RUN_MAIN["id"], 1, sleep=no_sleep) or len(api.posted()) != 1:
    failures.append("a run that changed some other way gets no second POST")

try:
    m.request_rerun(FakeApi(posts=[http_error(409)]), REPO, RUN_MAIN["id"], 1, sleep=no_sleep)
    failures.append("a 409 refusal must be raised, not retried")
except urllib.error.HTTPError:
    pass

# ── repair_gate: the newest gate, watched for a while ────────────────────────
running = {**GATE, "status": "in_progress", "conclusion": None}
POST5 = f"/repos/{REPO}/actions/runs/5/rerun-failed-jobs"

sleeps: list[int] = []
api = FakeApi(pages=[[running], [GATE]])
got = m.repair_gate(api, REPO, SHA, sleep=sleeps.append, polls=6, interval=30)
if got != 5 or api.posted() != [POST5] or sleeps != [30]:
    failures.append(f"in_progress -> failure across listings: rerun {got}, posts {api.posted()}, sleeps {sleeps}")

sleeps = []
api = FakeApi(pages=[[GATE]])
if m.repair_gate(api, REPO, SHA, sleep=sleeps.append) != 5 or sleeps or api.posted() != [POST5]:
    failures.append("a gate already failed is rerun at once, once, with no waiting")

sleeps = []
api = FakeApi(pages=[[{**GATE, "id": 3}, {**GATE, "id": 4, "conclusion": "cancelled"}, GATE]])
m.repair_gate(api, REPO, SHA, sleep=sleeps.append)
if api.posted() != [POST5]:
    failures.append(f"only the newest gate is rerun, not older ones: {api.posted()}")

sleeps = []
api = FakeApi(pages=[[{**GATE, "conclusion": "success"}]])
if m.repair_gate(api, REPO, SHA, sleep=sleeps.append) is not None or api.posted() or sleeps:
    failures.append("a gate that passed is left alone, at once")

sleeps = []
api = FakeApi(pages=[[running]])
if m.repair_gate(api, REPO, SHA, sleep=sleeps.append, polls=4, interval=30) is not None or sleeps != [30, 30, 30]:
    failures.append(f"a gate that keeps waiting is left alone, within the bound: sleeps {sleeps}")

for code in (403, 409):
    api = FakeApi(pages=[[GATE]], posts=[http_error(code)])
    try:
        if m.repair_gate(api, REPO, SHA, sleep=no_sleep) is not None:
            failures.append(f"a refused gate rerun ({code}) returns None")
    except urllib.error.HTTPError:
        failures.append(f"a refused gate rerun ({code}) must not crash the job")
api = FakeApi(pages=[[GATE]], posts=[http_error(500)])
try:
    m.repair_gate(api, REPO, SHA, sleep=no_sleep)
    failures.append("a 500 on the gate rerun is raised (visible in Actions)")
except urllib.error.HTTPError:
    pass

# ── Api.call: GETs are retried, a POST never is ──────────────────────────────
real_urlopen, real_sleep = m.urllib.request.urlopen, m.time.sleep
opened: list[str] = []


def failing_urlopen(req, timeout=None):
    opened.append(req.get_method())
    raise urllib.error.HTTPError(req.full_url, 502, "bad gateway", None, None)


m.urllib.request.urlopen, m.time.sleep = failing_urlopen, (lambda _s: None)
try:
    for method in ("GET", "POST"):
        opened.clear()
        try:
            m.Api("t").call(method, "/x")
        except urllib.error.HTTPError:
            pass
        want = 3 if method == "GET" else 1
        if len(opened) != want:
            failures.append(f"Api.call {method} on 502 sent {len(opened)} request(s), want {want}")
finally:
    m.urllib.request.urlopen, m.time.sleep = real_urlopen, real_sleep

if failures:
    print("FAIL")
    for f in failures:
        print("  -", f)
    sys.exit(1)
print("OK: ci_rerun_not_acquired decisions")
