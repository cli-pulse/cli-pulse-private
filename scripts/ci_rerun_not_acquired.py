#!/usr/bin/env python3
"""Rerun the jobs of a CI run that GitHub never gave a runner.

Since 2026-11-10, hosted macOS arm64 runners are often not acquired. Such a job
waits 15-60 min, is dropped with the annotation "The job was not acquired by
Runner of type hosted even after multiple attempts", ends as `cancelled` with no
runner and no steps, and its run concludes `failure`. That was the cause of
every red main Swift CI from 11-10 to 12-01, and every affected PR needed a
rerun by hand.

.github/workflows/ci-rerun-not-acquired.yml runs this on `workflow_run`
(completed) of the WATCHED workflows, with the default branch's code, never the
PR's. It reruns the failed jobs only when ALL of these hold:

  - the run belongs to this repository (no forks), is a push to the default
    branch or a pull request that is still open with the run's commit as its
    head, comes from one of the WATCHED workflow files, concluded `failure`,
    and is at most on its MAX_ATTEMPT-th attempt (so at most MAX_ATTEMPT + 1
    attempts in all); the event that started this is for that latest attempt;
  - every job that did not succeed (or skip) ended `cancelled` or `failure`
    with no runner, no steps, and the not-acquired annotation on its check run.

One real failure, timeout, or job whose evidence cannot be read, and nothing
is rerun. Then, for a pull request and a workflow the gate waits for (GATED),
the failed CI Gate run on the same commit is rerun too: the gate goes red the
moment such a workflow concludes `failure`, and a rerun of the gate waits for
the new attempt.

The decisions are pure functions; scripts/test_ci_rerun_not_acquired.py tests
them offline. Stdlib only.
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request

API = "https://api.github.com"
WATCHED = {
    ".github/workflows/swift-ci.yml": "Swift CI",
    ".github/workflows/lint-ci.yml": "Lint (warning-only)",
    ".github/workflows/helper-ci.yml": "Helper CI",
}
GATE_PATH = ".github/workflows/ci-gate.yml"
# CI Gate waits for Swift CI and Helper CI but not for Lint (ci-gate.yml's
# GATES), so a Lint rerun has no gate to repair.
GATED = {".github/workflows/swift-ci.yml", ".github/workflows/helper-ci.yml"}
NOT_ACQUIRED = "was not acquired by Runner"
# Rerun attempts 1 and 2 only: at most three attempts in all.
MAX_ATTEMPT = 2
# The gate is also rerun by hand and by merge_when_green.sh; stop adding to a
# gate that has already been tried this many times.
MAX_GATE_ATTEMPT = 4
OK_CONCLUSIONS = {"success", "skipped", "neutral"}


def workflow_path(run: dict) -> str:
    # `path` can carry a ref suffix ("....yml@refs/heads/main").
    return (run.get("path") or "").split("@", 1)[0]


def decide_run(run: dict, repo: str, default_branch: str, event_attempt: int) -> tuple[bool, str]:
    """Whether this run is one we may act on at all (before reading its jobs)."""
    if workflow_path(run) not in WATCHED:
        return False, f"not a watched workflow: {workflow_path(run) or '?'}"
    if (run.get("head_repository") or {}).get("full_name") != repo:
        return False, "the run's head is not in this repository (fork or unknown)"
    if run.get("status") != "completed" or run.get("conclusion") != "failure":
        return False, f"run is {run.get('status')}/{run.get('conclusion')}, not completed/failure"
    attempt = run.get("run_attempt") or 0
    if attempt != event_attempt:
        return False, f"stale event: it is for attempt {event_attempt}, the run is on attempt {attempt}"
    if attempt > MAX_ATTEMPT:
        return False, f"attempt {attempt} is past the cap ({MAX_ATTEMPT})"
    event = run.get("event")
    if event == "push":
        if run.get("head_branch") != default_branch:
            return False, f"push to {run.get('head_branch')}, not {default_branch}"
        return True, "push to the default branch"
    if event == "pull_request":
        return True, "pull request (checked next)"
    return False, f"event {event} is not push or pull_request"


def decide_prs(run: dict, prs: list[dict], repo: str) -> tuple[bool, str]:
    """A pull-request run is acted on only while its PR is open with this commit as head."""
    if not prs:
        return False, "the run lists no pull request in this repository"
    for pr in prs:
        head = pr.get("head") or {}
        if pr.get("state") != "open":
            return False, f"PR #{pr.get('number')} is {pr.get('state')}"
        if (head.get("repo") or {}).get("full_name") != repo:
            return False, f"PR #{pr.get('number')} comes from another repository"
        if head.get("sha") != run.get("head_sha"):
            return False, f"PR #{pr.get('number')} has moved on from this commit"
    return True, "PR open, same repository, head is this commit"


def failed_jobs(jobs: list[dict]) -> list[dict]:
    return [j for j in jobs if j.get("conclusion") not in OK_CONCLUSIONS]


def check_run_id(job: dict) -> int | None:
    """The job's check run, from its check_run_url; None when the URL does not name one
    (the job's own id is not assumed to be its check run's)."""
    url = job.get("check_run_url") or ""
    head, _, tail = url.rstrip("/").rpartition("/")
    if not head.endswith("/check-runs") or not tail.isdigit():
        return None
    return int(tail)


def decide_jobs(jobs: list[dict], annotations: dict[int, list[dict] | None]) -> tuple[bool, str]:
    """Every job that did not succeed must be a not-acquired one; anything else stops it.

    `annotations` maps a failed job's id to its check run's annotations, or to None
    when they could not be read (which also stops it).
    """
    failed = failed_jobs(jobs)
    if not failed:
        return False, "no failed job"
    for j in failed:
        name = j.get("name") or j.get("id")
        if j.get("conclusion") not in ("cancelled", "failure"):
            return False, f"{name}: {j.get('conclusion')}"
        if j.get("runner_id") or j.get("runner_name"):
            return False, f"{name}: ran on a runner"
        if j.get("steps"):
            return False, f"{name}: ran steps"
        notes = annotations.get(j.get("id"))
        if notes is None:
            return False, f"{name}: annotations could not be read"
        if not any(NOT_ACQUIRED in (a.get("message") or "") for a in notes):
            return False, f"{name}: no not-acquired annotation"
    return True, f"{len(failed)} job(s) never got a runner"


def latest_gate(runs: list[dict], head_sha: str) -> dict | None:
    """This commit's newest CI Gate run (an older one is superseded: ci-gate.yml cancels in
    progress per ref, and rerunning two would cancel each other)."""
    gates = [
        r for r in runs
        if workflow_path(r) == GATE_PATH and r.get("head_sha") == head_sha and r.get("event") == "pull_request"
    ]
    return max(gates, key=lambda r: r["id"]) if gates else None


def gate_needs_rerun(gate: dict | None) -> bool:
    return (
        gate is not None
        and gate.get("status") == "completed"
        and gate.get("conclusion") == "failure"
        and (gate.get("run_attempt") or 0) < MAX_GATE_ATTEMPT
    )


# ── GitHub API (main only) ──────────────────────────────────────────────────


def request_rerun(api, repo: str, run_id: int, attempt: int, sleep=time.sleep) -> bool:
    """POSTs rerun-failed-jobs for `attempt` of the run. A POST is not retried blindly: after
    a failure that might have been accepted (5xx, no answer), the run is read again; a newer
    attempt means it was accepted, and only a run still completed on `attempt` gets one more
    POST. A 4xx is a definite refusal and is raised. True when a rerun was requested."""
    path = f"/repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs"
    try:
        api.call("POST", path)
        return True
    except urllib.error.HTTPError as e:
        if e.code < 500:
            raise
    except urllib.error.URLError:
        pass
    sleep(5)
    now = api.call("GET", f"/repos/{repo}/actions/runs/{run_id}")
    if (now.get("run_attempt") or 0) > attempt:
        return True
    if now.get("run_attempt") == attempt and now.get("status") == "completed" and now.get("conclusion") == "failure":
        api.call("POST", path)
        return True
    return False


def repair_gate(api, repo: str, head_sha: str, sleep=time.sleep, polls: int = 6, interval: int = 30) -> int | None:
    """Reruns this commit's newest CI Gate run if it failed, watching it for up to
    polls x interval seconds. Returns the id rerun, or None.

    A gate that already saw the workflow fail may still be in progress when first listed,
    and turns red a poll later (it polls every 30-60 s); a single listing would miss it, and
    nothing would rerun it after the workflow's rerun passes. A gate that stays in progress
    is waiting for the new attempt, which is what it should do; the bound ends the watch. A
    refused rerun (403/409: rerun by hand meanwhile, say) is reported, not raised.
    """
    for poll in range(polls):
        runs = api.paged(f"/repos/{repo}/actions/runs?head_sha={head_sha}&event=pull_request", "workflow_runs")
        gate = latest_gate(runs, head_sha)
        if gate is None:
            return None
        if gate_needs_rerun(gate):
            try:
                api.call("POST", f"/repos/{repo}/actions/runs/{gate['id']}/rerun-failed-jobs")
            except urllib.error.HTTPError as e:
                if e.code not in (403, 409):
                    raise
                print(f"CI Gate run {gate['id']}: rerun refused (HTTP {e.code})")
                return None
            return gate["id"]
        if gate.get("status") == "completed":
            return None
        if poll < polls - 1:
            sleep(interval)
    return None


class Api:
    def __init__(self, token: str):
        self.token = token

    def call(self, method: str, path: str, body: dict | None = None):
        """One request. Only a GET is retried here (5xx, no answer); see request_rerun for
        why a POST is not."""
        data = json.dumps(body).encode() if body is not None else None
        tries = 3 if method == "GET" else 1
        for attempt in range(tries):
            req = urllib.request.Request(API + path, data=data, method=method, headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "ci-rerun-not-acquired",
            })
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    raw = resp.read()
                    return json.loads(raw) if raw else None
            except urllib.error.HTTPError as e:
                if e.code >= 500 and attempt < tries - 1:
                    time.sleep(5 * (attempt + 1))
                    continue
                raise
            except urllib.error.URLError:
                if attempt < tries - 1:
                    time.sleep(5 * (attempt + 1))
                    continue
                raise
        raise RuntimeError("unreachable")

    def paged(self, path: str, key: str) -> list[dict]:
        out: list[dict] = []
        sep = "&" if "?" in path else "?"
        for page in range(1, 11):
            chunk = self.call("GET", f"{path}{sep}per_page=100&page={page}")[key]
            out += chunk
            if len(chunk) < 100:
                break
        return out


def main() -> int:
    repo = os.environ["REPO"]
    run_id = int(os.environ["RUN_ID"])
    event_attempt = int(os.environ["RUN_ATTEMPT"])
    api = Api(os.environ["GH_TOKEN"])

    default_branch = api.call("GET", f"/repos/{repo}")["default_branch"]
    run = api.call("GET", f"/repos/{repo}/actions/runs/{run_id}")
    ok, why = decide_run(run, repo, default_branch, event_attempt)
    print(f"run {run_id} attempt {run.get('run_attempt')}: {why}")
    if not ok:
        return 0

    if run["event"] == "pull_request":
        prs = [api.call("GET", f"/repos/{repo}/pulls/{p['number']}") for p in run.get("pull_requests") or []]
        ok, why = decide_prs(run, prs, repo)
        print(f"pull request: {why}")
        if not ok:
            return 0

    attempt = run["run_attempt"]
    jobs = api.paged(f"/repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs", "jobs")
    annotations: dict[int, list[dict] | None] = {}
    for j in failed_jobs(jobs):
        check_run = check_run_id(j)
        if check_run is None:
            print(f"{j.get('name')}: no check run URL")
            annotations[j["id"]] = None
            continue
        try:
            annotations[j["id"]] = api.call("GET", f"/repos/{repo}/check-runs/{check_run}/annotations?per_page=50")
        except (urllib.error.HTTPError, urllib.error.URLError) as e:
            print(f"{j.get('name')}: annotations not readable ({getattr(e, 'code', e)})")
            annotations[j["id"]] = None
    ok, why = decide_jobs(jobs, annotations)
    print(f"jobs: {why}")
    if not ok:
        return 0

    # The run may have been rerun by hand meanwhile: act only on what was just read.
    now = api.call("GET", f"/repos/{repo}/actions/runs/{run_id}")
    if now.get("run_attempt") != attempt or now.get("status") != "completed":
        print(f"run changed meanwhile (attempt {now.get('run_attempt')}, {now.get('status')}); nothing done")
        return 0
    if not request_rerun(api, repo, run_id, attempt):
        print(f"run {run_id} changed after an unclear rerun request; nothing more done")
        return 0
    print(f"rerun requested for the failed jobs of run {run_id} (attempt {attempt + 1})")

    if run["event"] == "pull_request" and workflow_path(run) in GATED:
        gate = repair_gate(api, repo, run["head_sha"])
        if gate is not None:
            print(f"CI Gate run {gate} rerun (it waits for the new attempt)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
