from __future__ import annotations

import hashlib as _hashlib
import errno as _errno
import fcntl as _fcntl
import json as _json
import logging
import math as _math
import os
import re
import shutil
import sqlite3
import stat as _stat
import subprocess
import tempfile
import threading as _threading
import time as _time
import urllib.error
import urllib.parse
import urllib.request
import uuid as _uuid
import zoneinfo
from contextlib import closing, contextmanager, suppress
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone, tzinfo
from pathlib import Path
from typing import Callable, Optional

import user_secret as _user_secret_module

from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC

# The packaged helper's Python looks for time zones in a folder of the Mac that
# built it, which other Macs do not have. macOS keeps its own here. Without it
# they know no zone that a `claude /usage` line names.
zoneinfo.reset_tzpath(to=[*zoneinfo.TZPATH, "/usr/share/zoneinfo"])

# v1.16: bump for the Developer-ID notarized .pkg distribution channel.
# Picker version gate (Models.DeviceRecord.supportsMultiCLIManagedSessions)
# accepts >= 1.15.0; bumping to 1.16.0 lets the macOS HelperInstaller UI
# distinguish "user has the new pkg-installed helper" from "user is still
# running the v1.15 nohup helper" so the post-install state machine knows
# whether to offer the migration prompt.
#
# v1.18.0 (2026-05-12): adds gemini_exec subprocess-per-turn transport
# (helper/transports/gemini_exec.py), routing argv0=gemini through
# stream-json instead of PTY. Mirrors codex_exec carve-out from v1.17.
# Bump from 1.17.3 → 1.18.0 so the HelperInstaller UI surfaces the
# update prompt for users who'd benefit from the Gemini transport.
# 1.18.0 → 1.18.1 (v1.30.2 RC-1): the local UDS control surface now binds
# even when the helper is unpaired (was gated behind the paired manager),
# and an unpaired heartbeat ConfigError no longer crash-loops the daemon —
# so a freshly-installed-but-unpaired helper is detectable instead of
# showing "not installed". `hello` now reports a `paired` flag.
# 1.20.0 → 1.20.1 (v1.32.1 P0): PTY live-resize now actually re-flows the
# child TUI. The managed child has no controlling terminal (spawned with
# start_new_session and no TIOCSCTTY), so TIOCSWINSZ alone never delivered
# SIGWINCH — claude/agy kept rendering at the old column count on every
# in-app-terminal window resize. `PosixPtyTransport.resize` now signals the
# child's process group with SIGWINCH after updating the winsize.
# 1.27.0 → 1.28.0 (v1.41 "Mobile Machine"): heartbeat_metrics now also syncs the
# system block (uptime/load/memory-pressure/swap/disk) + Low Power Mode so the
# phone/watch Machine view shows live system state. Snapshot-uplink only; the
# per-process table is still never synced.
# 1.30.0 → 1.31.0 (v1.55): the Companion follows the app's local-scan answer,
# its account record and the Privacy switches (#626, #627, #630, #634, #636),
# and says so in `hello` (`follows_app_answer`). The app's copy says "1.30.0
# and earlier do not check", so a Companion that checks must not report 1.30.0
# (test_local_session_server.test_a_companion_that_follows_the_answer_is_newer_than_1_30_0).
# 1.31.0 → 1.32.0 (v1.56): cfprefsd is asked only for the user's own app-group
# copy, and `cli_pulse.local_scan_consent.source` logs once per change whether
# the app's answers came through cfprefsd or from the plist file (#651).
# 1.32.0 → 1.33.0 (v1.57): a process that names Kimi K2 (Moonshot's model)
# counts as Kimi, and SUPPORTED_PROVIDERS no longer lists "Kimi K2", which the
# app retired (#665).
# 1.33.0 → 1.34.0: the approval hook the .pkg installs starts the compiled
# helper itself. It was `python3 <compiled helper>`, which cannot run. The app
# offers the install from this version on (`ApprovalHookBanner`).
# 1.34.0 → 1.35.0: high-risk commands are asked about (#883); an expired Claude
# login is not sent for the quota (#885), and one read from the Keychain is
# never renewed; reset times from `/usage`; Claude's two plan limits carry
# their length.
HELPER_VERSION = "1.35.0"

logger = logging.getLogger("cli_pulse.collector")

# Asked before this module refreshes a provider token, runs `claude /usage`
# (which can refresh Claude's token itself), or writes what a cycle collected to
# disk (the Claude snapshot and session-key files the app reads).
# The daemon sets it to its `LocalScanGate`, so a "Not now" or a sign-out that
# arrives while a cycle is running stops that cycle from refreshing tokens,
# rewriting a credential file, or writing its results, as well as from sending
# them. None (the standalone subcommands, tests) acts as before.
_cycle_gate: Callable[[], bool] | None = None


def set_cycle_gate(gate: Callable[[], bool] | None) -> None:
    global _cycle_gate
    _cycle_gate = gate


def _cycle_still_allowed(what: str) -> bool:
    gate = _cycle_gate
    if gate is None:
        return True
    try:
        allowed = bool(gate())
    except Exception as exc:  # noqa: BLE001 — cannot tell, so do not act
        logger.debug("cycle gate failed: %s", exc)
        allowed = False
    if not allowed:
        logger.info("local scan paused during this cycle: %s skipped", what)
    return allowed


# Asked just before this module reads Claude Code's keychain item. The daemon
# (and the heartbeat/sync subcommands) set it to `privacy_switches`'
# `ClaudeKeychainGate.allows`, so Settings › Privacy's "Strict privacy mode" and
# "Skip Claude Code keychain access" hold here too. None (tests, direct imports)
# reads as before. A gate that raises counts as no.
_claude_keychain_gate: Callable[[str], bool] | None = None


def set_claude_keychain_gate(gate: Callable[[str], bool] | None) -> None:
    global _claude_keychain_gate
    _claude_keychain_gate = gate


def _claude_keychain_allowed(what: str) -> bool:
    gate = _claude_keychain_gate
    if gate is None:
        return True
    try:
        return bool(gate(what))
    except Exception as exc:  # noqa: BLE001 — cannot tell, so do not read
        logger.debug("Claude keychain gate failed: %s", exc)
        return False


# Asked just before this module opens a browser's cookie store and reads its
# "Safe Storage" keychain item for the claude.ai `sessionKey`
# (`_resolve_claude_session_key`). The daemon (and the heartbeat/sync
# subcommands) set it to `privacy_switches`' `BrowserCookieGate.allows`, so
# Settings › Privacy's "Strict privacy mode" stops it: strict means no reading
# other apps' secrets. None (tests, direct imports) reads as before. A gate
# that raises counts as no.
_browser_cookie_gate: Callable[[str], bool] | None = None
# Whether the app's copy says Strict privacy mode is on: the switch itself,
# not merely "do not read" (a copy that cannot be read says that too). Set
# with the gate (`BrowserCookieGate.strict_privacy_mode`). Asked by
# `forget_claude_session_key_under_strict_privacy_mode`.
_browser_cookie_strict: Callable[[], bool] | None = None


def set_browser_cookie_gate(
    gate: Callable[[str], bool] | None,
    *,
    strict_privacy_mode: Callable[[], bool] | None = None,
) -> None:
    global _browser_cookie_gate, _browser_cookie_strict
    _browser_cookie_gate = gate
    _browser_cookie_strict = strict_privacy_mode if gate is not None else None


def _browser_cookies_allowed(what: str) -> bool:
    gate = _browser_cookie_gate
    if gate is None:
        return True
    try:
        return bool(gate(what))
    except Exception as exc:  # noqa: BLE001 — cannot tell, so do not read
        logger.debug("browser cookie gate failed: %s", exc)
        return False


PROCESS_PATTERNS: list[tuple[str, str, str]] = [
    # (provider_name, regex_pattern, confidence: high|medium|low)
    ("Codex", r"\bcodex\b", "high"),
    ("Codex", r"\bopenai\b", "medium"),
    ("Gemini", r"\bgemini\b", "high"),
    ("Gemini", r"\bgoogle-generativeai\b", "medium"),
    ("Claude", r"\bclaude\b", "high"),
    ("Cursor", r"\bcursor\b", "high"),
    ("OpenCode", r"\bopencode\b", "high"),
    ("Droid", r"\bdroid\b", "low"),
    ("Antigravity", r"\bantigravity\b", "high"),
    # `agy` is the Antigravity CLI CLI Pulse spawns as the managed Gemini-on-plan
    # wrapper; placed after "antigravity" (first-match-wins) so a full Antigravity
    # reference stays Antigravity while a bare `agy` binary classifies as Gemini.
    # 1:1 with SessionDetector.swift providerPatterns.
    ("Gemini", r"\bagy\b", "high"),
    ("Copilot", r"\bcopilot\b|\bgithub.copilot\b", "high"),
    ("z.ai", r"\bz\.ai\b|\bzai\b", "high"),
    ("MiniMax", r"\bminimax\b", "high"),
    ("Augment", r"\baugment\b", "medium"),
    ("JetBrains AI", r"\bjetbrains[\s-]?ai\b|\bjbai\b", "high"),
    # Kimi K2 is Moonshot's model, so a process that names it counts as Kimi
    # (this also catches "kimik2"/"kimi_k2", which the bare pattern misses).
    # The app retired its "Kimi K2" provider in 1.57: it was a relay's credit
    # balance, and the app no longer shows that name. The whole table is 1:1
    # with SessionDetector.swift; the app's LocalScanner.swift keeps a table
    # of its own with this same row (test_system_collector.py checks both).
    ("Kimi", r"\bkimi[\s_-]*k2\b", "high"),
    ("Kimi", r"\bkimi\b", "medium"),
    ("Amp", r"\bamp\b", "low"),
    ("Synthetic", r"\bsynthetic\b", "medium"),
    ("Warp", r"\bwarp\b", "medium"),
    ("Kilo", r"\bkilo\b|\bkilo[_-]?code\b", "high"),
    ("Ollama", r"\bollama\b", "high"),
    ("OpenRouter", r"\bopenrouter\b", "high"),
    ("Alibaba", r"\balibaba\b|\bqwen\b|\btongyi\b", "high"),
    ("Kiro", r"\bkiro\b", "high"),
    ("Vertex AI", r"\bvertex[\s_-]?ai\b", "high"),
    ("Perplexity", r"\bperplexity\b", "high"),
    ("Volcano Engine", r"\bvolcano[\s_-]?engine\b|\bvolcengine\b", "high"),
]

IGNORED_COMMAND_PATTERNS: list[str] = [
    r"crashpad",
    r"--type=renderer",
    r"--type=gpu-process",
    r"--utility-sub-type",
    r"codex helper",
    r"electron framework",
    r"\.vscode-server",
    r"--ms-enable-electron",
    r"node_modules/\.bin",
    # Claude desktop GUI app's pre-launch wrapper. It re-execs the
    # actual Claude Code CLI as a child, so the *child* process
    # already shows up separately in `ps`. Including the wrapper too
    # would duplicate the row AND, because dedup picks by confidence
    # rank with stable sort on ties, can let the wrapper become the
    # primary representative — surfacing a name like
    # `/Applications/Claude.app/Contents/Helpers/disclaimer …` that
    # the macOS Sessions panel then correctly hides as an artifact,
    # leaving the user with no proc-confirmed Claude row at all.
    r"contents/helpers/disclaimer",
    # Codex support / infrastructure processes — these are NOT user
    # CLI sessions but were getting classified as Codex via the
    # `\bcodex\b` substring match and surfacing as green "running"
    # rows in the Sessions panel. Drop them at the helper level so
    # only real user-driven Codex invocations (codex CLI binary)
    # reach dedup.
    r"codex computer use\.app",   # Codex Computer Use.app MCP server + workers
    r"skycomputeruseclient",      # variant naming used by some builds
    r"app-server-broker",         # node-based Codex app-server broker
    r"app-server-launcher",       # codex.app launcher subprocess
]

# Confidence ranking for deduplication: higher is better
_CONFIDENCE_RANK = {"high": 3, "medium": 2, "low": 1}


@dataclass
class DeviceSnapshot:
    cpu_usage: int
    memory_usage: int


@dataclass
class CollectedSession:
    session_id: str
    name: str
    provider: str
    project: str
    status: str
    total_usage: int
    requests: int
    error_count: int
    started_at: str
    last_active_at: str
    exact_cost: Optional[float]
    cpu_usage: float
    command: str
    collection_confidence: str = "medium"  # high, medium, low
    project_hash: Optional[str] = None  # HMAC-SHA256 of absolute project path; None when path unknown
    project_root: Optional[str] = None  # absolute path; never sent to server, used by git scanner only
    _child_pids: list[str] = field(default_factory=list, repr=False)


@dataclass
class CollectedAlert:
    alert_id: str
    type: str
    severity: str
    title: str
    message: str
    created_at: str
    related_project_id: Optional[str] = None
    related_project_name: Optional[str] = None
    related_session_id: Optional[str] = None
    related_session_name: Optional[str] = None
    related_provider: Optional[str] = None
    related_device_name: Optional[str] = None


@dataclass
class CollectionResult:
    """Full collection result with metadata."""
    device: DeviceSnapshot
    sessions: list[CollectedSession]
    alerts: list[CollectedAlert]
    provider_remaining: dict[str, int]
    helper_version: str = HELPER_VERSION
    collection_errors: list[str] = field(default_factory=list)
    collected_at: str = ""

    def __post_init__(self) -> None:
        if not self.collected_at:
            self.collected_at = datetime.now(timezone.utc).isoformat()


def collect_all() -> CollectionResult:
    """Perform a full collection cycle with graceful degradation."""
    errors: list[str] = []

    # Device snapshot
    try:
        device = collect_device_snapshot()
    except Exception as exc:
        logger.warning("Device snapshot failed: %s", exc)
        errors.append(f"device_snapshot: {exc}")
        device = DeviceSnapshot(cpu_usage=0, memory_usage=0)

    # Sessions
    try:
        sessions = collect_sessions()
    except Exception as exc:
        logger.warning("Session collection failed: %s", exc)
        errors.append(f"sessions: {exc}")
        sessions = []

    # Alerts
    try:
        alerts = collect_alerts(sessions, device)
    except Exception as exc:
        logger.warning("Alert collection failed: %s", exc)
        errors.append(f"alerts: {exc}")
        alerts = []

    # Remaining quota estimates
    try:
        remaining = estimate_provider_remaining(sessions)
    except Exception as exc:
        logger.warning("Quota estimation failed: %s", exc)
        errors.append(f"quota_estimation: {exc}")
        remaining = {}

    return CollectionResult(
        device=device,
        sessions=sessions,
        alerts=alerts,
        provider_remaining=remaining,
        collection_errors=errors,
    )


def collect_device_snapshot() -> DeviceSnapshot:
    cpu_usage = _collect_cpu_usage()
    memory_usage = _collect_memory_usage()
    return DeviceSnapshot(cpu_usage=cpu_usage, memory_usage=memory_usage)


def collect_sessions() -> list[CollectedSession]:
    rows = _process_rows()
    raw_sessions: list[CollectedSession] = []
    secret = _user_secret_module.load_or_create_secret()

    for row in rows:
        if _should_ignore_command(row["command"]):
            continue

        match = _detect_provider(row["command"])
        if match is None:
            continue
        provider, confidence = match

        elapsed_seconds = max(1, _elapsed_to_seconds(row["etime"]))
        started_at = datetime.now(timezone.utc) - timedelta(seconds=elapsed_seconds)
        command = row["command"]
        cpu = float(row["pcpu"])
        project = _guess_project(command)
        project_root = _guess_project_root(command)
        project_hash = _user_secret_module.project_hash(secret, project_root) if project_root else None

        raw_sessions.append(
            CollectedSession(
                session_id=f"proc-{row['pid']}",
                name=_pretty_name(command),
                provider=provider,
                project=project,
                status="Running",
                total_usage=max(500, int(elapsed_seconds * max(1.5, cpu + 1.0))),
                requests=max(1, elapsed_seconds // 45),
                error_count=0,
                started_at=started_at.isoformat(),
                last_active_at=datetime.now(timezone.utc).isoformat(),
                exact_cost=None,
                cpu_usage=cpu,
                command=command,
                collection_confidence=confidence,
                project_hash=project_hash,
                project_root=str(project_root) if project_root else None,
                _child_pids=[row["pid"]],
            )
        )

    # Deduplicate: merge child processes with same provider+project
    deduplicated = _deduplicate_sessions(raw_sessions)
    deduplicated.sort(key=lambda s: (s.cpu_usage, s.last_active_at), reverse=True)
    return deduplicated[:12]


def _deduplicate_sessions(sessions: list[CollectedSession]) -> list[CollectedSession]:
    """Merge sessions with the same provider + project into a single logical session.

    When multiple processes belong to the same provider and project (e.g. parent
    process + child worker), aggregate their usage and keep the highest-confidence
    match as the representative.
    """
    groups: dict[tuple[str, str], list[CollectedSession]] = {}
    for session in sessions:
        key = (session.provider, session.project)
        groups.setdefault(key, []).append(session)

    merged: list[CollectedSession] = []
    for (provider, project), group in groups.items():
        if len(group) == 1:
            merged.append(group[0])
            continue

        # Pick the session with highest confidence as representative
        group.sort(key=lambda s: _CONFIDENCE_RANK.get(s.collection_confidence, 0), reverse=True)
        primary = group[0]

        # Aggregate metrics from children
        total_usage = sum(s.total_usage for s in group)
        total_requests = sum(s.requests for s in group)
        total_errors = sum(s.error_count for s in group)
        total_cpu = sum(s.cpu_usage for s in group)
        all_pids = []
        for s in group:
            all_pids.extend(s._child_pids)

        # Use earliest start, latest active
        earliest_start = min(s.started_at for s in group)
        latest_active = max(s.last_active_at for s in group)

        merged.append(CollectedSession(
            session_id=primary.session_id,
            name=f"{primary.name} (+{len(group) - 1} workers)" if len(group) > 1 else primary.name,
            provider=provider,
            project=project,
            status="Running",
            total_usage=total_usage,
            requests=total_requests,
            error_count=total_errors,
            started_at=earliest_start,
            last_active_at=latest_active,
            exact_cost=None,
            cpu_usage=round(total_cpu, 1),
            command=primary.command,
            project_hash=primary.project_hash,
            project_root=primary.project_root,
            collection_confidence=primary.collection_confidence,
            _child_pids=all_pids,
        ))

    return merged


def collect_alerts(
    sessions: list[CollectedSession],
    device_snapshot: DeviceSnapshot,
    device_id: str | None = None,
) -> list[CollectedAlert]:
    """Build alert payloads for the helper-sync RPC.

    `device_id` is required to dedupe device-level alerts (CPU spike).
    Pre-v1.15 every tick generated a fresh `cpu-spike-{timestamp}` id,
    so the backend's `(id, user_id)` UPSERT created a new row each
    sync instead of updating the same row — users saw 44+ identical
    "Device CPU usage is elevated" alerts piling up. Now matches the
    Swift `AlertGenerator` (CLIPulseCore iter 2B fix) which uses
    `cpu-spike-{deviceID}` for stable single-row UPSERT.

    `device_id` defaults to None so legacy callers (CLI tests, the
    `inspect` subcommand, dataclass fixtures) keep building alerts
    without the device row context. When None, we fall back to a
    constant `device-self` suffix; this still de-dupes for the
    common single-Mac case but loses cross-device disambiguation —
    acceptable for the legacy paths since they don't push to the DB.
    """
    alerts: list[CollectedAlert] = []
    now = datetime.now(timezone.utc).isoformat()
    device_key = device_id or "device-self"

    if device_snapshot.cpu_usage >= 85:
        alerts.append(
            CollectedAlert(
                # v1.15 fix: stable id so backend UPSERT updates the
                # existing open row instead of inserting a new one
                # every helper tick. Parity with
                # `CLIPulseCore/AlertGenerator.swift:67`.
                alert_id=f"cpu-spike-{device_key}",
                type="Usage Spike",
                severity="Warning",
                title="Device CPU usage is elevated",
                message=f"helper sampled CPU usage at {device_snapshot.cpu_usage}%.",
                created_at=now,
            )
        )

    for session in sessions:
        # v1.16 §2.4: alert_id includes process start_time so PID recycling
        # doesn't suppress a NEW alert for a NEW process that happens to
        # land on a recently-resolved PID. The 8-char prefix of SHA-256
        # over (pid, started_at) is short enough to keep the id readable
        # but unique enough across realistic time windows.
        sid = _alert_session_id_suffix(session)
        if session.cpu_usage >= 80:
            alerts.append(
                CollectedAlert(
                    alert_id=f"session-spike-{sid}",
                    type="Usage Spike",
                    severity="Warning",
                    title=f"{session.name} is consuming high CPU",
                    message=f"Process CPU is {session.cpu_usage:.1f}% for {session.provider}.",
                    created_at=now,
                    related_project_id=_project_id(session.project),
                    related_project_name=session.project,
                    related_session_id=session.session_id,
                    related_session_name=session.name,
                    related_provider=session.provider,
                )
            )
        # v1.16.1 hotfix (Codex+Gemini joint review 2026-05-09):
        # `Session Too Long` was firing constantly for desktop GUI apps
        # (Claude.app, Gemini.app) because (a) `requests` here is a
        # synthetic `elapsed_seconds // 45` heuristic — any process up
        # for ~5 h trips the 400 threshold, and merged worker groups
        # sum child requests so `+8 workers` trips at ~3 h, and (b)
        # process-detected rows (session_id starts with `proc-`) are
        # GUI desktop apps the user keeps open all day, not "agentic
        # CLI sessions" that should be wrapped up. Skip the alert
        # entirely for `proc-*` rows.
        #
        # So this rule never fires: `collect_alerts` is only ever passed
        # `collect_sessions()` rows (cli_pulse_helper.py's sync and
        # `inspect`, and `collect_all` here), and every one of those is a
        # `proc-<pid>` scan row, merged worker groups included. Managed
        # (remote-control) sessions are not in that list. The Mac app's
        # LoginItem helper skips its own scan rows (`local-<pid>`) the same
        # way (CLIPulseCore AlertGenerator), and the app no longer offers
        # "Session Too Long" as a webhook event.
        is_process_detected = isinstance(session.session_id, str) and session.session_id.startswith("proc-")
        if not is_process_detected and session.requests >= 400:
            alerts.append(
                CollectedAlert(
                    alert_id=f"session-long-{sid}",
                    type="Session Too Long",
                    severity="Info",
                    title=f"{session.name} has been running for a long time",
                    message="Long-running local agent session detected by helper.",
                    created_at=now,
                    related_project_id=_project_id(session.project),
                    related_project_name=session.project,
                    related_session_id=session.session_id,
                    related_session_name=session.name,
                    related_provider=session.provider,
                )
            )

    return alerts[:6]


def _alert_session_id_suffix(session: CollectedSession) -> str:
    """Stable id suffix combining session_id (PID) + started_at so PID
    recycling cannot collide. (v1.16 §2.4 — earlier Gemini-flagged race
    on the v1.15 cpu-spike fix.)

    v1.16.1 (Codex review): `started_at` is recomputed each collection
    cycle as `datetime.now() - timedelta(seconds=etime)`. Because `now()`
    has sub-second precision but `etime` only has whole-second precision,
    the ISO timestamp drifts a few hundred ms cycle-to-cycle for the
    SAME process. That made the SHA-256 digest unstable, so the alert_id
    changed every sync — server upserts couldn't dedupe and we ended up
    inserting fresh rows every cycle, flooding the alerts feed. Truncate
    `started_at` to whole-second precision before hashing so the digest
    is actually stable for a given (pid, start-second) pair.
    """
    import hashlib as _hl
    import re as _re
    # Strip any sub-second fraction (".123456") from the ISO string so
    # cycle-to-cycle clock drift doesn't fracture the digest.
    stable_started = _re.sub(r"\.\d+", "", session.started_at or "")
    digest = _hl.sha256(f"{session.session_id}|{stable_started}".encode()).hexdigest()
    # 8-char hex prefix is enough to disambiguate across all realistic
    # PID-recycle windows (PID space is 16-bit on macOS, ~32-bit in
    # practice; collision in 8 hex chars = 1/4B).
    return f"{session.session_id}-{digest[:8]}"


# NOTE: Budget alerts are evaluated server-side via evaluate_budget_alerts RPC,
# which has full weekly cost context. Local evaluation was removed because the
# helper daemon only sees currently-active session costs (incomplete data).


def estimate_provider_remaining(sessions: list[CollectedSession]) -> dict[str, int]:
    """Legacy wrapper — returns flat remaining dict for backward compat."""
    quotas = estimate_provider_quotas(sessions)
    return {p: q["remaining"] for p, q in quotas.items()}


def estimate_provider_quotas(sessions: list[CollectedSession]) -> dict[str, dict]:
    """Return per-provider quota info with real API data where possible.

    Tries real API calls for Claude/Codex/Gemini, falls back to static estimates.
    """
    result: dict[str, dict] = {}
    active_providers = {s.provider for s in sessions}

    # Try real API data first for known providers
    for provider in active_providers:
        try:
            if provider == "Claude":
                data = _fetch_claude_usage()
                if data:
                    result["Claude"] = data
                    continue
            elif provider == "Codex":
                data = _fetch_codex_usage()
                if data:
                    result["Codex"] = data
                    continue
            elif provider == "Gemini":
                data = _fetch_gemini_usage()
                if data:
                    result["Gemini"] = data
                    continue
        except Exception as e:
            logging.debug(f"Real quota fetch failed for {provider}: {e}")

        # No real data — skip (don't write fake quota data to DB)

    return result


def _fetch_claude_usage() -> dict | None:
    """Fetch Claude usage via OAuth API → Web session → CLI fallback → plan-only fallback.

    Also writes ~/.clipulse/claude_snapshot.json for the sandboxed app's
    local collector (ClaudeWebStrategy) to use as fallback when OAuth fails.
    """
    token = None
    plan_type = None
    tier_raw = ""

    # Step 1: Read OAuth token + plan from Keychain, unless Settings › Privacy
    # says not to (`privacy_switches`). Skipped, there is no token; the web and
    # CLI steps below still run, as in the app.
    try:
        proc = (
            subprocess.run(
                ["security", "find-generic-password", "-s", "Claude Code-credentials", "-w"],
                capture_output=True, text=True, timeout=5,
            )
            if _claude_keychain_allowed("Claude usage")
            else None
        )
        if proc is not None and proc.returncode == 0 and proc.stdout.strip():
            data = _json.loads(proc.stdout.strip())
            # Support both camelCase and snake_case credential formats
            oauth = data.get("claudeAiOauth", {}) or data.get("claude_ai_oauth", {})
            token = oauth.get("accessToken") or oauth.get("access_token")
            tier_raw = (oauth.get("rateLimitTier") or oauth.get("rate_limit_tier") or "").lower()
            sub_type = (oauth.get("subscriptionType") or "").lower()
            plan_type = _infer_claude_plan(tier_raw, sub_type)
            # An expired token is not sent, and not renewed here: the login is
            # Claude Code's, which renews it when it next runs.
            exp_ms = oauth.get("expiresAt") or oauth.get("expires_at") or 0
            if isinstance(exp_ms, (int, float)) and exp_ms > 1e12:
                exp_ms = exp_ms / 1000
            if exp_ms and datetime.now(timezone.utc).timestamp() > exp_ms:
                logger.debug("Claude OAuth token expired, skipping the OAuth step")
                token = None
    except (FileNotFoundError, subprocess.TimeoutExpired, Exception) as e:
        logger.debug(f"Keychain read failed: {e}")

    # Step 2: Try OAuth usage API if we have a valid token
    if token and token.startswith("sk-ant-oat"):
        api_result = _fetch_claude_oauth_api(token, plan_type)
        if api_result:
            _write_claude_snapshot(api_result, tier_raw, "oauth")
            return api_result

    # Step 3: Try real Claude web usage via sessionKey from desktop/browser
    # cookies, unless Strict privacy mode says not to (`_browser_cookies_allowed`
    # in `_resolve_claude_session_key`).
    web_result = _fetch_claude_web_usage(plan_type)
    if web_result:
        _write_claude_snapshot(web_result, tier_raw, "web")
        return web_result

    # Step 4: Try `claude /usage` CLI fallback
    cli_result = _fetch_claude_cli(plan_type)
    if cli_result:
        _write_claude_snapshot(cli_result, tier_raw, "cli")
        return cli_result

    # Step 5: Plan-only fallback (no bars, just badge)
    if plan_type:
        return {
            "quota": 0, "remaining": 0,
            "plan_type": plan_type,
            "reset_time": None, "tiers": [],
        }
    return None


def _write_claude_snapshot(result: dict, tier_raw: str, source: str) -> None:
    """Write Claude snapshot files for the app's local collector.

    The sandboxed macOS app reads the app-group container path first:
    ~/Library/Group Containers/group.yyh.CLI-Pulse/claude_snapshot.json

    We also keep writing the legacy ~/.clipulse/claude_snapshot.json path for
    compatibility with older builds and command-line diagnostics.
    Schema matches ClaudeHelperContract.swift.
    """
    if not _cycle_still_allowed("Claude snapshot write"):
        return
    try:
        # Convert tier-based result back into snapshot format
        tiers = result.get("tiers", [])
        tier_map = {t["name"]: t for t in tiers}

        def _used_pct(name: str) -> int | None:
            t = tier_map.get(name)
            if t is None:
                return None
            return max(0, t["quota"] - t["remaining"])

        # Additive launch-window passthrough: the legacy 4 *_used keys stay
        # exactly as they are so older app builds keep parsing snapshots
        # unchanged. New named tiers (currently Designs / Daily Routines)
        # ride alongside in `extra_tiers`. Extra Usage stays in its own
        # `extra_usage` field — don't duplicate it here.
        _LAUNCH_TIER_NAMES = ("Designs", "Daily Routines")
        extra_tiers = []
        for name in _LAUNCH_TIER_NAMES:
            t = tier_map.get(name)
            if t is None:
                continue
            extra_tiers.append({
                "name": name,
                "used": max(0, t["quota"] - t["remaining"]),
                "reset": t.get("reset_time"),
            })

        snapshot = {
            "session_used": _used_pct("5h Window"),
            "weekly_used": _used_pct("Weekly"),
            "opus_used": _used_pct("Opus (Weekly)"),
            "sonnet_used": _used_pct("Sonnet (Weekly)"),
            "session_reset": tier_map.get("5h Window", {}).get("reset_time"),
            "weekly_reset": tier_map.get("Weekly", {}).get("reset_time"),
            "rate_limit_tier": tier_raw or None,
            "account_email": None,
            "extra_usage": None,
            "extra_tiers": extra_tiers,
            "fetched_at": datetime.now(timezone.utc).isoformat(),
            "source": source,
        }

        # Handle extra usage tier
        extra = tier_map.get("Extra Usage")
        if extra:
            scale = 100_000
            snapshot["extra_usage"] = {
                "is_enabled": True,
                "monthly_limit": extra["quota"] / scale,
                "used_credits": (extra["quota"] - extra["remaining"]) / scale,
                "currency": "USD",
            }

        snapshot_json = _json.dumps(snapshot, indent=2)
        target_dirs = [
            Path.home() / "Library" / "Group Containers" / "group.yyh.CLI-Pulse",
            Path.home() / ".clipulse",
        ]

        wrote_any = False
        for target_dir in target_dirs:
            try:
                target_dir.mkdir(parents=True, exist_ok=True)
                snapshot_path = target_dir / "claude_snapshot.json"
                snapshot_path.write_text(snapshot_json)
                snapshot_path.chmod(0o600)
                wrote_any = True
                logger.debug(f"Wrote Claude snapshot to {snapshot_path}")
            except Exception as path_error:
                logger.debug(f"Failed to write Claude snapshot to {target_dir}: {path_error}")

        if not wrote_any:
            logger.debug("Claude snapshot write failed for all target paths")
    except Exception as e:
        logger.debug(f"Failed to write Claude snapshot: {e}")


def _claude_session_key_dirs() -> list[Path]:
    """Where `_write_claude_session_key` puts the claude.ai cookie for the
    app's Web strategy (`ClaudeHelperContract.sessionKeyCandidatePaths`)."""
    return [
        Path.home() / "Library" / "Group Containers" / "group.yyh.CLI-Pulse",
        Path.home() / ".clipulse",
    ]


def forget_claude_session_key_under_strict_privacy_mode() -> bool:
    """Strict privacy mode: remove the claude.ai cookie this helper copied
    from a browser or the Claude desktop app in an earlier cycle
    (`claude_session.json`, in both places it writes it).

    That cookie is another app's secret, and Strict privacy mode means CLI
    Pulse keeps none it took on its own: this helper stops taking new ones
    (`_resolve_claude_session_key`), and the app, in Strict privacy mode,
    ignores the file (`ClaudeWebStrategy`). Removing the copy is no read of
    this Mac, so it does not wait for the local-scan answer. Only the switch
    itself removes it: a copy of the switches that cannot be read, or none
    (an app older than 1.55), leaves the file alone.

    Returns whether Strict privacy mode was on."""
    strict = _browser_cookie_strict
    if strict is None:
        return False
    try:
        on = bool(strict())
    except Exception as exc:  # noqa: BLE001 — cannot tell, so leave the file
        logger.debug("Strict privacy mode check failed: %s", exc)
        return False
    if not on:
        return False
    for target_dir in _claude_session_key_dirs():
        session_file = target_dir / "claude_session.json"
        try:
            session_file.unlink()
        except FileNotFoundError:
            continue
        except OSError as exc:
            logger.warning("Could not remove the claude.ai cookie copied earlier (%s): %s", session_file, exc)
            continue
        logger.info(
            "Removed the claude.ai cookie copied from a browser earlier (%s): "
            "Strict privacy mode is on in the app",
            session_file,
        )
    return True


def _write_claude_session_key(session_key: str, source: str) -> None:
    """Write session key file for the app's Web strategy."""
    if not _cycle_still_allowed("Claude session key write"):
        return
    # Asked again: Strict privacy mode turned on since the cookie was read
    # means no copy of it is kept for the app either.
    if not _browser_cookies_allowed("claude.ai session cookie copy for the app"):
        return
    try:
        payload = _json.dumps({
            "sessionKey": session_key,
            "source": source,
            "fetched_at": datetime.now(timezone.utc).isoformat(),
        }, indent=2)
        for target_dir in _claude_session_key_dirs():
            try:
                target_dir.mkdir(parents=True, exist_ok=True)
                session_file = target_dir / "claude_session.json"
                session_file.write_text(payload)
                session_file.chmod(0o600)
            except Exception as path_error:
                logger.debug(f"Failed to write Claude session key to {target_dir}: {path_error}")
    except Exception as e:
        logger.debug(f"Failed to write Claude session key: {e}")


def _fetch_claude_web_usage(plan_type: str | None) -> dict | None:
    """Fetch Claude usage from the real claude.ai web API using a sessionKey cookie."""
    resolved = _resolve_claude_session_key()
    if not resolved:
        return None

    session_key, source = resolved
    try:
        headers = {
            "Cookie": f"sessionKey={session_key}",
            "Accept": "application/json",
            "User-Agent": "CLI-Pulse-Helper/0.3",
        }
        org_req = urllib.request.Request("https://claude.ai/api/organizations", headers=headers)
        with urllib.request.urlopen(org_req, timeout=15) as resp:
            orgs = _json.loads(resp.read())

        if not isinstance(orgs, list) or not orgs:
            return None
        first = orgs[0]
        org_id = first.get("uuid") or first.get("id")
        if not org_id:
            return None

        usage_req = urllib.request.Request(
            f"https://claude.ai/api/organizations/{org_id}/usage",
            headers=headers,
        )
        with urllib.request.urlopen(usage_req, timeout=15) as resp:
            usage = _json.loads(resp.read())

        result = _parse_claude_api_response(usage, plan_type or "Max")
        if result:
            _write_claude_session_key(session_key, source)
        return result
    except Exception as e:
        logger.debug(f"Claude web usage fetch failed: {e}")
        return None


def _resolve_claude_session_key() -> tuple[str, str] | None:
    """Return a decrypted claude.ai sessionKey from Claude desktop or Chromium browsers.

    That reads other apps' secrets: each browser's cookie store, and its "Safe
    Storage" keychain item to decrypt the cookie. Strict privacy mode in the
    app stops it (`_browser_cookies_allowed`), before any store is listed or
    opened, so nothing below runs, and the cookie it copied for the app in an
    earlier cycle is removed (`forget_claude_session_key_under_strict_privacy_mode`)."""
    if not _browser_cookies_allowed("claude.ai session cookie"):
        forget_claude_session_key_under_strict_privacy_mode()
        return None
    for source_label, db_path, services in _claude_cookie_candidates():
        try:
            session_key = _extract_session_key_from_cookie_db(db_path, services)
            if session_key:
                logger.debug(f"Resolved Claude session key from {source_label}: {db_path}")
                return session_key, source_label
        except Exception as e:
            logger.debug(f"Claude session key extraction failed for {db_path}: {e}")
    return None


def _claude_cookie_candidates() -> list[tuple[str, Path, list[str]]]:
    """Cookie DBs to probe, in priority order."""
    candidates: list[tuple[str, Path, list[str]]] = []

    def add(label: str, path: Path, services: list[str]) -> None:
        if path.exists():
            candidates.append((label, path, services))

    home = Path.home()
    add("claude-desktop", home / "Library" / "Application Support" / "Claude" / "Cookies", [
        "Claude Safe Storage", "Chrome Safe Storage",
    ])
    for path in sorted((home / "Library" / "Application Support" / "Google" / "Chrome").glob("*/Cookies")):
        add(f"chrome:{path.parent.name}", path, ["Chrome Safe Storage"])
    for path in sorted((home / "Library" / "Application Support" / "Microsoft Edge").glob("*/Cookies")):
        add(f"edge:{path.parent.name}", path, ["Microsoft Edge Safe Storage", "Chrome Safe Storage"])
    for path in sorted((home / "Library" / "Application Support" / "BraveSoftware" / "Brave-Browser").glob("*/Cookies")):
        add(f"brave:{path.parent.name}", path, ["Brave Safe Storage", "Chrome Safe Storage"])
    for path in sorted((home / "Library" / "Application Support" / "Chromium").glob("*/Cookies")):
        add(f"chromium:{path.parent.name}", path, ["Chromium Safe Storage", "Chrome Safe Storage"])
    for path in sorted((home / "Library" / "Application Support" / "Arc" / "User Data").glob("*/Cookies")):
        add(f"arc:{path.parent.name}", path, ["Arc Safe Storage", "Chrome Safe Storage"])
    return candidates


def _cookie_store_state(db_path: Path) -> list[tuple[int, int, int] | None]:
    """Differs after any write to the store or to its `-wal` or `-journal` file,
    and after one of them appeared or went away (None: not there)."""
    state: list[tuple[int, int, int] | None] = []
    for suffix in ("", "-wal", "-journal"):
        try:
            info = os.stat(f"{db_path}{suffix}")
            state.append((info.st_ino, info.st_size, info.st_mtime_ns))
        except FileNotFoundError:
            state.append(None)
    return state


def _extract_session_key_from_cookie_db(db_path: Path, keychain_services: list[str]) -> str | None:
    query = """
        SELECT host_key, encrypted_value
        FROM cookies
        WHERE name = 'sessionKey' AND host_key LIKE '%claude.ai%'
        ORDER BY host_key DESC
    """
    # Read from a private copy, deleted at once, never in place: even read-only,
    # opening a browser's store can leave `-wal` and `-shm` files beside it, and
    # fails while the browser is writing. The newest rows may still be in
    # `-wal`. `-journal` undoes a write the copy caught half-way, which SQLite
    # does only in a database it may write to, so the copy is not opened
    # read-only. Files copied while the browser wrote do not belong together: if
    # it moved `-wal` into the store in between, the copy would hold an old
    # cookie. Such a copy is not read but made again, in a new folder.
    for _ in range(3):
        with tempfile.TemporaryDirectory(prefix="cli-pulse-") as folder:
            copy = Path(folder) / "Cookies"
            before = _cookie_store_state(db_path)
            shutil.copyfile(db_path, copy)
            for suffix in ("-wal", "-journal"):
                with suppress(FileNotFoundError):
                    shutil.copyfile(f"{db_path}{suffix}", f"{copy}{suffix}")
            if _cookie_store_state(db_path) == before:
                with closing(sqlite3.connect(copy)) as conn:
                    rows = conn.execute(query).fetchall()
                break
        _time.sleep(0.05)  # let the browser finish its write
    else:
        raise OSError("the store changed during every copy")

    if not rows:
        return None

    passwords = [pw for service in keychain_services if (pw := _read_safe_storage_password(service))]
    for _host_key, encrypted_value in rows:
        for password in passwords:
            try:
                decrypted = _decrypt_chromium_cookie(encrypted_value, password)
                if decrypted.startswith("sk-ant-sid"):
                    return decrypted
            except Exception:
                continue
    return None


def _read_safe_storage_password(service: str) -> str | None:
    try:
        proc = subprocess.run(
            ["security", "find-generic-password", "-w", "-s", service],
            capture_output=True, text=True, timeout=5,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    except Exception as e:
        logger.debug(f"Safe storage lookup failed for {service}: {e}")
    return None


def _decrypt_chromium_cookie(encrypted_value: bytes, password: str) -> str:
    blob = bytes(encrypted_value)
    if blob.startswith(b"v10"):
        blob = blob[3:]
    key = PBKDF2HMAC(
        algorithm=hashes.SHA1(),
        length=16,
        salt=b"saltysalt",
        iterations=1003,
        backend=default_backend(),
    ).derive(password.encode())
    decryptor = Cipher(
        algorithms.AES(key),
        modes.CBC(b" " * 16),
        backend=default_backend(),
    ).decryptor()
    decrypted = decryptor.update(blob) + decryptor.finalize()
    decrypted = decrypted[:-decrypted[-1]]
    if len(decrypted) > 32:
        host_prefix = decrypted[:32]
        if not all(32 <= b <= 126 for b in host_prefix):
            decrypted = decrypted[32:]
    return decrypted.decode("utf-8", "ignore")


def _infer_claude_plan(tier: str, sub_type: str) -> str:
    """Infer Claude plan display name from rate_limit_tier or subscriptionType."""
    combined = f"{tier} {sub_type}".lower()
    # Match specific Max tiers first (20x before generic max)
    if "max_20x" in combined or "max 20x" in combined:
        return "Max 20x"
    if "max_5x" in combined or "max 5x" in combined:
        return "Max 5x"
    if "max" in combined:
        return "Max 5x"  # default Max → 5x
    for label, keyword in [("Ultra", "ultra"), ("Pro", "pro"), ("Team", "team"),
                           ("Enterprise", "enterprise"), ("Free", "free")]:
        if keyword in combined:
            return label
    return sub_type.capitalize() if sub_type else "Unknown"


# ── OAuth-429 backoff state ────────────────────────────────────
#
# The Anthropic OAuth `/api/oauth/usage` endpoint enforces a per-token
# rate budget that two callers on the same Mac can blow through —
# this helper PLUS the Mac app's `ClaudeOAuthStrategy` both hit it
# every cycle. Once a token gets 429, Anthropic typically holds the
# cooldown for minutes; hammering during the window can extend it.
#
# This module-level dict records 15-minute cooldowns keyed by SHA256
# fingerprint of the token. `_fetch_claude_oauth_api` checks the
# fingerprint before the call and short-circuits to return None
# (which the caller already treats as "fall through to web") during
# the cooldown.
#
# Mirrors the Swift-side `ClaudeOAuthBackoffState` actor on the app.
# Both sides reset their entry on a successful response so a
# transient 429 that clears doesn't get stuck in suppression.

# Module-level state. Helper daemon is single-threaded (no need for
# a lock); test isolation flushes via `_oauth_reset_all_for_testing`.
_OAUTH_BACKOFF: dict[str, float] = {}  # fingerprint → expiry epoch seconds
_OAUTH_BACKOFF_WINDOW_SECS: float = 15 * 60


def _oauth_now() -> float:
    """Indirected so tests can monkeypatch the clock."""
    return _time.time()


def _oauth_token_fingerprint(token: str) -> str:
    """16-char hex prefix of SHA256(token). Safe to log (one-way
    hash) but production code does NOT log it — principle of
    minimum disclosure.
    """
    return _hashlib.sha256(token.encode("utf-8")).hexdigest()[:16]


def _oauth_record_failure(fingerprint: str) -> None:
    _OAUTH_BACKOFF[fingerprint] = _oauth_now() + _OAUTH_BACKOFF_WINDOW_SECS


def _oauth_remaining_backoff(fingerprint: str) -> float | None:
    """Returns None when no backoff is active for `fingerprint`,
    otherwise the seconds remaining until the entry expires. Lazily
    evicts expired entries.
    """
    expiry = _OAUTH_BACKOFF.get(fingerprint)
    if expiry is None:
        return None
    now = _oauth_now()
    if now >= expiry:
        _OAUTH_BACKOFF.pop(fingerprint, None)
        return None
    return expiry - now


def _oauth_reset(fingerprint: str) -> None:
    _OAUTH_BACKOFF.pop(fingerprint, None)


def _oauth_reset_all_for_testing() -> None:
    """Tests use this between cases to reset the module-level dict.
    Production code never calls it.
    """
    _OAUTH_BACKOFF.clear()


def _fetch_claude_oauth_api(token: str, plan_type: str | None) -> dict | None:
    """Call Anthropic OAuth usage API and parse into tiers.

    Skips the call pre-emptively if a recent 429 for this token's
    fingerprint is still inside the 15-min cooldown window. Returns
    None on skip OR on any failure — caller falls through to the
    web strategy regardless.

    Failure handling: 429 records a backoff entry for the next
    cycle; 401/403 do NOT (auth failures need a token refresh, not
    a cooldown); network/parse errors do NOT (typically transient,
    one-cycle recoverable).
    """
    fingerprint = _oauth_token_fingerprint(token)
    remaining = _oauth_remaining_backoff(fingerprint)
    if remaining is not None:
        logger.debug(
            "Claude OAuth API skipped: rate-limit backoff, ~%.0fm remaining",
            remaining / 60,
        )
        return None
    try:
        req = urllib.request.Request(
            "https://api.anthropic.com/api/oauth/usage",
            headers={
                "Authorization": f"Bearer {token}",
                "anthropic-beta": "oauth-2025-04-20",
                "User-Agent": "CLI-Pulse-Helper/0.2",
                "Accept": "application/json",
            },
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _json.loads(resp.read())
        # Success — clear any stale backoff entry so the next
        # observation reflects live state, not a ghost from a 429
        # that has already cleared.
        _oauth_reset(fingerprint)
        return _parse_claude_api_response(data, plan_type)
    except urllib.error.HTTPError as e:
        if e.code == 429:
            _oauth_record_failure(fingerprint)
        logger.debug(f"Claude OAuth API HTTP {e.code}: {e}")
        return None
    except Exception as e:
        logger.debug(f"Claude OAuth API failed: {e}")
        return None


# Everything the `claude /usage` fallback passes after the binary.
#
# `--settings {"remoteControlAtStartup":false,"disableAllHooks":true}` keeps
# this probe out of Claude Code's own Remote Control (unrelated to CLI Pulse's
# LAN Remote Control), and runs none of the user's hooks for it. A
# user who turned Remote Control on for all sessions, or whose account has it
# on by default, could otherwise find an empty session in claude.ai and the
# Claude app for every refresh that reaches this fallback; the Remote Control
# setting is the one CodexBar used for the same problem (steipete/CodexBar#3651).
# A hook would run the user's own commands (SessionStart, Stop, …) for a start
# they did not make. Both are the settings the app's own probe passes
# (`ClaudeCLIPTYStrategy.probeLaunchArguments`). A flag-scope setting applies
# to this one process and leaves the user's saved settings alone.
#
# No `--bare` (the app's probe dropped it too on 2026-12-08). Measured with Claude Code 2.1.266:
# `claude --bare /usage` exits 0 and prints a cost summary ("Total cost:
# $0.0000 …") instead of the plan limits, because bare mode never reads the
# claude.ai login (`claude --help`: "OAuth and keychain are never read"). The
# parser finds no percentages in that and returns None, so `--bare` would turn
# a working fallback into one that never produces a bar.
_CLAUDE_USAGE_PROBE_ARGS: tuple[str, ...] = (
    "--settings", '{"remoteControlAtStartup":false,"disableAllHooks":true}',
    "/usage",
)


def _fetch_claude_cli(plan_type: str | None) -> dict | None:
    """Run Claude CLI to get usage data.

    With stdout not a terminal, `claude /usage` answers in print mode: it
    prints the plan limits and exits. Measured working with Claude Code
    2.1.266, where the parser below reads the session and weekly bars from it
    (an earlier note here said v2.x had removed `/usage`; it has not).

    Asks the cycle gate first: the Claude CLI can refresh its own OAuth token
    while it runs, which rewrites its Keychain item or
    ~/.claude/.credentials.json, so a "Not now" given mid-cycle must stop it
    like the token refresh below.
    """
    if not _cycle_still_allowed("claude /usage probe"):
        return None
    # Search common Claude CLI locations beyond PATH
    binary = shutil.which("claude")
    if not binary:
        for candidate in [
            str(Path.home() / ".local" / "bin" / "claude"),
            "/usr/local/bin/claude",
            str(Path.home() / ".npm-global" / "bin" / "claude"),
        ]:
            if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                binary = candidate
                break
    if not binary:
        return None
    # `stdin=DEVNULL` is defensive: if a future `claude` build prompts
    # for confirmation on an unknown subcommand, we'd block on the
    # 15-second `timeout` instead of returning instantly. Other CLIs
    # under collect_all (security/ps/vm_stat) don't read stdin so they
    # don't need the same guard.
    try:
        proc = subprocess.run(
            [binary, *_CLAUDE_USAGE_PROBE_ARGS],
            stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=15,
            env={**os.environ, "NO_COLOR": "1"},
        )
        if proc.returncode == 0 and proc.stdout.strip():
            result = _parse_claude_usage_output(proc.stdout)
            if result:
                if plan_type:
                    result["plan_type"] = plan_type
                return result
    except (FileNotFoundError, subprocess.TimeoutExpired) as e:
        logger.debug(f"Claude CLI fallback failed: {e}")
    return None


# How long Claude's two plan limits last, in minutes, sent as `windowMinutes`
# (the key of the app's `TierDTO`, as on Codex's rows). A row without a length
# is read as a week, which put the 5-hour bar's mark for an even pace in the
# wrong place. The app itself sends none for "Weekly"; its readers take that
# row for a week either way. No other row has one.
_CLAUDE_WINDOW_MINUTES = {"5h Window": 300, "Weekly": 10080}


def _add_claude_window_lengths(tiers: list[dict]) -> None:
    for tier in tiers:
        if tier["name"] in _CLAUDE_WINDOW_MINUTES:
            tier["windowMinutes"] = _CLAUDE_WINDOW_MINUTES[tier["name"]]


def _parse_claude_usage_output(output: str, now: datetime | None = None) -> dict | None:
    """Parse `claude /usage` CLI output into tier data.

    Uses quota=100 / remaining=100-percent model (percentage-based) to match
    the OAuth API and the local Swift collector. `now` is for tests.
    """
    tiers = []
    lines = output.splitlines()
    # Track section context: "session" or "week" or "opus" etc.
    section = None
    reset_for_section: dict[str, str | None] = {}

    for line in lines:
        stripped = line.strip().lower()
        if "session" in stripped:
            section = "session"
        elif "week" in stripped and "opus" in stripped:
            section = "opus"
        elif "week" in stripped and "sonnet" in stripped:
            section = "sonnet"
        elif "week" in stripped:
            section = "week"

        if "%" in line:
            pct = _extract_percent(line)
            if pct is not None and section:
                # pct might be "used" or "left" — CLI uses "X% left"
                # _extract_percent returns the raw number; determine semantics
                low = line.strip().lower()
                if "left" in low or "remaining" in low:
                    used = 100 - pct
                else:
                    used = pct
                name_map = {"session": "5h Window", "week": "Weekly",
                            "opus": "Opus (Weekly)", "sonnet": "Sonnet (Weekly)"}
                name = name_map.get(section, section)
                # Avoid duplicate tier names
                if not any(t["name"] == name for t in tiers):
                    tiers.append({"name": name, "quota": 100, "remaining": max(0, 100 - used), "reset_time": None})

        # The first reset line of a section is its limit's own, as for the
        # percentages: a per-model week is in the "week" section too.
        if section and section not in reset_for_section and "reset" in line.strip().lower():
            window = timedelta(hours=5) if section == "session" else timedelta(days=7)
            reset_for_section[section] = _extract_reset_time(line, window, now)

    # Attach reset times to matching tiers
    name_to_section = {"5h Window": "session", "Weekly": "week",
                       "Opus (Weekly)": "opus", "Sonnet (Weekly)": "sonnet"}
    for tier in tiers:
        sec = name_to_section.get(tier["name"])
        if sec and sec in reset_for_section:
            tier["reset_time"] = reset_for_section[sec]

    if not tiers:
        return None
    _add_claude_window_lengths(tiers)

    primary = tiers[0]
    return {
        "quota": primary["quota"],
        "remaining": primary["remaining"],
        "plan_type": "Max",
        "reset_time": primary.get("reset_time"),
        "tiers": tiers,
    }


def _parse_claude_api_response(data: dict, plan_type: str | None = None) -> dict | None:
    """Parse Anthropic OAuth usage API response.

    The API returns utilization percentages (0-100) per window, not absolute values.
    We normalize to quota=100, remaining=100-utilization to match the local collector.
    """
    tiers = []

    def _coerce_util(raw) -> int:
        # Accept int or float. Reject bool explicitly even though it's an
        # int subclass in Python — `True/False` should never silently
        # become utilization=1/0. Anything else (string, None, dict, …)
        # collapses to 0 for that window so a single malformed key can't
        # crash the whole parse. Matches the v1.10.4 OAuth Double-vs-Int
        # regression fix on the Swift side.
        if isinstance(raw, (int, float)) and not isinstance(raw, bool):
            try:
                return max(0, int(round(float(raw))))
            except (TypeError, ValueError, OverflowError):
                return 0
        return 0

    def _add_window(key: str, name: str, reset_key: str = "resets_at"):
        w = data.get(key)
        if isinstance(w, dict):
            util = _coerce_util(w.get("utilization", 0))
            reset = w.get(reset_key)
            tiers.append({"name": name, "quota": 100, "remaining": max(0, 100 - util), "reset_time": reset})

    def _add_launch_window(key: str, name: str, reset_key: str = "resets_at"):
        # Launch-only quota windows (Designs, Daily Routines).
        # Distinct null semantics: a present-but-null raw value means
        # "enabled-but-unused bucket" (full remaining), not "skip". An
        # absent key still skips so accounts where the windows haven't
        # rolled out don't see a phantom row.
        if key not in data:
            return
        w = data.get(key)
        if w is None:
            tiers.append({"name": name, "quota": 100, "remaining": 100, "reset_time": None})
            return
        if isinstance(w, dict):
            util = _coerce_util(w.get("utilization", 0))
            reset = w.get(reset_key)
            tiers.append({"name": name, "quota": 100, "remaining": max(0, 100 - util), "reset_time": reset})

    _add_window("five_hour", "5h Window")
    _add_window("seven_day", "Weekly")
    _add_window("seven_day_opus", "Opus (Weekly)")
    _add_window("seven_day_sonnet", "Sonnet (Weekly)")
    _add_launch_window("iguana_necktie", "Designs")
    _add_launch_window("seven_day_omelette", "Daily Routines")

    # Extra usage / overage credits
    eu = data.get("extra_usage")
    if isinstance(eu, dict) and eu.get("is_enabled"):
        limit = eu.get("monthly_limit", 0)
        used = eu.get("used_credits", 0)
        if limit and limit > 0:
            scale = 100_000
            tiers.append({
                "name": "Extra Usage",
                "quota": int(limit * scale),
                "remaining": int(max(0, limit - used) * scale),
                "reset_time": None,
            })

    if not tiers:
        return None
    _add_claude_window_lengths(tiers)

    primary = tiers[0]
    return {
        "quota": primary["quota"],
        "remaining": primary["remaining"],
        "plan_type": plan_type or "Max",
        "reset_time": primary.get("reset_time"),
        "tiers": tiers,
    }


def _fetch_codex_usage() -> dict | None:
    """Read Codex usage via auth.json token → OpenAI usage API."""
    auth_path = Path.home() / ".codex" / "auth.json"
    if not auth_path.exists():
        return None
    try:

        auth = _json.loads(auth_path.read_text())
        tokens = auth.get("tokens", {})
        # tokens may be flat {"access_token": "...", ...} or nested
        access_token = tokens.get("access_token", "")
        if not access_token:
            for _key, tok in tokens.items():
                if isinstance(tok, dict) and tok.get("access_token"):
                    access_token = tok["access_token"]
                    break
        if not access_token:
            return None

        req = urllib.request.Request(
            "https://chatgpt.com/backend-api/wham/usage",
            headers={
                "Authorization": f"Bearer {access_token}",
                "User-Agent": "CLI-Pulse-Helper/0.1",
            },
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _json.loads(resp.read())
            return _parse_codex_usage_response(data)
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError) as e:
        logger.debug("Codex usage fetch failed: %s", e)
        return None
    except (KeyError, ValueError, _json.JSONDecodeError) as e:
        logger.debug("Codex usage parse failed: %s", e)
        return None


_CODEX_WEEKLY_MINUTES = 10080

# A window of known length is named for its length, whichever lane it lands
# in — the table of the app's ``CodexQuotaWindows.tierName``, with this
# helper's own word for the 5-hour window ("Session"). A length with no name
# here is the generic "Window".
_CODEX_TIER_NAMES = {300: "Session", 1440: "Daily", _CODEX_WEEKLY_MINUTES: "Weekly", 43200: "Monthly"}


def _codex_window_minutes(window: dict) -> int | None:
    """Window length from ``limit_window_seconds``; missing or under a minute is unknown."""
    seconds = window.get("limit_window_seconds")
    if isinstance(seconds, bool) or not isinstance(seconds, (int, float)):
        return None
    minutes = int(seconds) // 60
    return minutes if minutes > 0 else None


def _codex_lanes(primary: dict | None, secondary: dict | None) -> tuple[dict | None, dict | None]:
    """Put the two API slots in the (session, weekly) lanes their lengths say.

    Line for line the table of the app's ``CodexRateWindowNormalizer`` (ported
    from CodexBar) and HelperSwift's ``CodexQuotaFetcher.lanes``, so every
    writer of ``provider_quotas`` files a window under the same lane. A lone
    window is the weekly lane if it is 10080 minutes long and the session lane
    otherwise, whichever slot it came in. Of two windows, a weekly one in the
    primary slot swaps with the other (unless that is weekly too); otherwise
    each keeps its slot.
    """
    def is_weekly(window: dict) -> bool:
        return _codex_window_minutes(window) == _CODEX_WEEKLY_MINUTES

    if primary and secondary:
        if is_weekly(primary) and not is_weekly(secondary):
            return secondary, primary
        return primary, secondary
    if primary:
        return (None, primary) if is_weekly(primary) else (primary, None)
    if secondary:
        return (None, secondary) if is_weekly(secondary) else (secondary, None)
    return None, None


def _codex_tier_name(window: dict, lane_name: str, besides: str | None = None) -> str:
    """The stored name of a Codex window: its length's name, else ``lane_name``.

    A window of UNKNOWN length keeps the name its lane has always had, the only
    information there is. ``besides`` is the name already given to the other
    window: two bars under one name cannot be told apart (and the app keys its
    bars by name), so the second of two same-named windows is the generic
    "Window" — or, when the first is already "Window", its lane's name.
    Mirrors ``CodexQuotaWindows.tierName`` and HelperSwift's
    ``CodexQuotaFetcher.tierName``.
    """
    minutes = _codex_window_minutes(window)
    name = lane_name if minutes is None else _CODEX_TIER_NAMES.get(minutes, "Window")
    if name != besides:
        return name
    return lane_name if name == "Window" else "Window"


def _parse_codex_usage_response(data: dict) -> dict | None:
    """Parse OpenAI/Codex wham/usage API response.

    Real format:
    {"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":23,"reset_after_seconds":2391,"reset_at":1775054266,"limit_window_seconds":18000},...}}

    Each window is placed by its length, not its slot (an account with only a
    weekly limit gets it in ``primary_window``), and carries ``windowMinutes``
    and ``role`` — the keys the app's ``TierDTO`` reads from
    ``provider_quotas.tiers``. It is named by its length too
    (``_codex_tier_name``), so this helper and the app store the same name for
    the same window, apart from this helper's own word for the 5-hour one
    ("Session").
    """
    tiers = []
    plan_type = (data.get("plan_type") or "Plus").capitalize()
    rl = data.get("rate_limit", {})

    session, weekly = _codex_lanes(rl.get("primary_window"), rl.get("secondary_window"))
    for window, lane_name, role in ((session, "Session", "primary"), (weekly, "Weekly", "secondary")):
        if not window:
            continue
        name = _codex_tier_name(window, lane_name, besides=tiers[0]["name"] if tiers else None)
        pct_used = window.get("used_percent", 0)
        remaining_pct = 100 - pct_used
        reset_ts = window.get("reset_at")
        reset_iso = datetime.fromtimestamp(reset_ts, tz=timezone.utc).isoformat() if reset_ts else None
        tier = {"name": name, "quota": 100, "remaining": remaining_pct, "reset_time": reset_iso, "role": role}
        minutes = _codex_window_minutes(window)
        if minutes is not None:
            tier["windowMinutes"] = minutes
        tiers.append(tier)

    if not tiers:
        return None
    return {
        "quota": tiers[0]["quota"],
        "remaining": tiers[0]["remaining"],
        "plan_type": plan_type,
        "reset_time": tiers[0].get("reset_time"),
        "tiers": tiers,
    }


_GEMINI_CREDENTIAL_PROCESS_LOCK = _threading.RLock()
_GEMINI_CREDENTIAL_LOCK_TIMEOUT_SECONDS = 2.0
_GEMINI_CREDENTIAL_MAX_BYTES = 1024 * 1024
_GEMINI_ACCESS_TOKEN_MAX_LENGTH = 64 * 1024
_GEMINI_EXPIRY_MIN_MILLISECONDS = 946_684_800_000
_GEMINI_EXPIRY_MAX_MILLISECONDS = 4_102_444_800_000
_CLIPULSE_GEMINI_CLIENT_ID = (
    "REPLACE_WITH_YOUR_CLIENT_ID.apps.googleusercontent.com"
)


def _clipulse_gemini_tokens_path() -> Path:
    return Path.home() / ".config" / "clipulse" / "gemini_tokens.json"


def _clipulse_gemini_transaction_marker_path(tokens_path: Path) -> Path:
    return Path(f"{tokens_path}.transaction")


def _clipulse_gemini_lock_path() -> Path:
    # This helper is unsandboxed. Touching `~/Library/Group Containers`
    # triggers macOS's recurring app-data consent prompt, so DEVID Swift and
    # Python deliberately share the lock beside this token file instead.
    return (
        _clipulse_gemini_tokens_path().parent
        / ".gemini-credential.lock"
    )


def _is_clipulse_gemini_tokens_path(path: Path) -> bool:
    return os.path.abspath(os.fspath(path)) == os.path.abspath(
        os.fspath(_clipulse_gemini_tokens_path())
    )


def _is_secure_owned_directory(path: Path) -> bool:
    try:
        metadata = os.lstat(path)
    except OSError:
        return False
    return (
        metadata.st_uid == os.geteuid()
        and _stat.S_ISDIR(metadata.st_mode)
        and not metadata.st_mode & 0o022
    )


@contextmanager
def _clipulse_gemini_credential_lock(
    *,
    timeout_seconds: float = _GEMINI_CREDENTIAL_LOCK_TIMEOUT_SECONDS,
):
    """Acquire the same bounded POSIX record lock used by the Swift App.

    `lockf`, rather than `flock`, is intentional: Swift's
    `GeminiCredentialMutationLock` also uses `lockf`, so App and Helper
    serialize against the same kernel lock. Any setup, validation, or timeout
    failure yields False and callers fail closed.
    """
    with _GEMINI_CREDENTIAL_PROCESS_LOCK:
        descriptor: int | None = None
        directory_descriptor: int | None = None
        acquired = False
        try:
            lock_path = _clipulse_gemini_lock_path()
            lock_path.parent.mkdir(
                mode=0o700,
                parents=True,
                exist_ok=True,
            )
            directory_flags = os.O_RDONLY
            directory_flags |= getattr(os, "O_CLOEXEC", 0)
            directory_flags |= getattr(os, "O_NOFOLLOW", 0)
            directory_flags |= getattr(os, "O_DIRECTORY", 0)
            directory_descriptor = os.open(
                lock_path.parent,
                directory_flags,
            )
            directory_metadata = os.fstat(
                directory_descriptor
            )
            if (
                directory_metadata.st_uid
                != os.geteuid()
                or not _stat.S_ISDIR(
                    directory_metadata.st_mode
                )
            ):
                raise OSError(_errno.EPERM, "unsafe Gemini lock directory")
            if directory_metadata.st_mode & 0o077:
                os.fchmod(
                    directory_descriptor,
                    0o700,
                )
            directory_metadata = os.fstat(
                directory_descriptor
            )
            if (
                directory_metadata.st_uid
                != os.geteuid()
                or not _stat.S_ISDIR(
                    directory_metadata.st_mode
                )
                or directory_metadata.st_mode & 0o077
            ):
                raise OSError(
                    _errno.EPERM,
                    "unsafe Gemini lock directory",
                )
            flags = os.O_RDWR | os.O_CREAT
            flags |= getattr(os, "O_CLOEXEC", 0)
            flags |= getattr(os, "O_NOFOLLOW", 0)
            descriptor = os.open(
                lock_path.name,
                flags,
                0o600,
                dir_fd=directory_descriptor,
            )
            metadata = os.fstat(descriptor)
            if (
                metadata.st_uid != os.geteuid()
                or metadata.st_nlink != 1
                or not _stat.S_ISREG(metadata.st_mode)
            ):
                raise OSError(_errno.EPERM, "unsafe Gemini lock file")
            if metadata.st_mode & 0o077:
                os.fchmod(descriptor, 0o600)
            metadata = os.fstat(descriptor)
            if (
                metadata.st_uid != os.geteuid()
                or metadata.st_nlink != 1
                or not _stat.S_ISREG(metadata.st_mode)
                or metadata.st_mode & 0o077
            ):
                raise OSError(_errno.EPERM, "unsafe Gemini lock file")
            path_metadata = os.stat(
                lock_path.name,
                dir_fd=directory_descriptor,
                follow_symlinks=False,
            )
            if (
                path_metadata.st_dev != metadata.st_dev
                or path_metadata.st_ino != metadata.st_ino
            ):
                raise OSError(
                    _errno.EPERM,
                    "Gemini lock path changed",
                )
            os.close(directory_descriptor)
            directory_descriptor = None
        except OSError:
            if descriptor is not None:
                try:
                    os.close(descriptor)
                except OSError:
                    pass
            if directory_descriptor is not None:
                try:
                    os.close(directory_descriptor)
                except OSError:
                    pass
            yield False
            return

        deadline = _time.monotonic() + max(0.0, timeout_seconds)
        while True:
            try:
                _fcntl.lockf(
                    descriptor,
                    _fcntl.LOCK_EX | _fcntl.LOCK_NB,
                )
                acquired = True
                break
            except OSError as exc:
                if exc.errno not in (_errno.EACCES, _errno.EAGAIN):
                    break
                if _time.monotonic() >= deadline:
                    break
                _time.sleep(0.01)
        if not acquired:
            try:
                os.close(descriptor)
            except OSError:
                pass
            yield False
            return

        try:
            yield True
        finally:
            try:
                _fcntl.lockf(descriptor, _fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(descriptor)
            except OSError:
                pass


def _read_secure_gemini_json(path: Path) -> dict | None:
    descriptor: int | None = None
    try:
        if not _is_secure_owned_directory(path.parent):
            return None
        flags = os.O_RDONLY
        flags |= getattr(os, "O_CLOEXEC", 0)
        flags |= getattr(os, "O_NOFOLLOW", 0)
        descriptor = os.open(path, flags)
        metadata = os.fstat(descriptor)
        if (
            metadata.st_uid != os.geteuid()
            or metadata.st_nlink != 1
            or not _stat.S_ISREG(metadata.st_mode)
            or metadata.st_mode & 0o077
            or metadata.st_size < 0
            or metadata.st_size > _GEMINI_CREDENTIAL_MAX_BYTES
        ):
            return None
        chunks: list[bytes] = []
        remaining = _GEMINI_CREDENTIAL_MAX_BYTES + 1
        while remaining > 0:
            chunk = os.read(descriptor, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        raw = b"".join(chunks)
        if len(raw) > _GEMINI_CREDENTIAL_MAX_BYTES:
            return None
        value = _json.loads(raw)
        return value if isinstance(value, dict) else None
    except (OSError, ValueError, _json.JSONDecodeError):
        return None
    finally:
        if descriptor is not None:
            try:
                os.close(descriptor)
            except OSError:
                pass


def _read_clipulse_gemini_credentials(tokens_path: Path) -> dict | None:
    with _clipulse_gemini_credential_lock() as acquired:
        if not acquired:
            return None
        marker_path = _clipulse_gemini_transaction_marker_path(tokens_path)
        if os.path.lexists(marker_path):
            # A valid marker means recovery is unfinished; a corrupt marker is
            # equally unsafe. Swift owns recovery because only it can reconcile
            # the Keychain half of the transaction.
            return None
        value = _read_secure_gemini_json(tokens_path)
        if not _is_valid_clipulse_gemini_credentials(value):
            return None
        return value


def _is_valid_clipulse_gemini_credentials(value: object) -> bool:
    if not isinstance(value, dict):
        return False
    if set(value) != {
        "version",
        "generation",
        "access_token",
        "client_id",
        "expiry_date",
    }:
        return False
    version = value.get("version")
    if (
        not isinstance(version, int)
        or isinstance(version, bool)
        or version != 1
    ):
        return False
    generation = value.get("generation")
    if not isinstance(generation, str):
        return False
    try:
        parsed_generation = _uuid.UUID(
            generation
        )
    except (ValueError, AttributeError):
        return False
    if str(parsed_generation) != generation:
        return False
    access_token = value.get("access_token")
    if (
        not isinstance(access_token, str)
        or not access_token
        or access_token != access_token.strip()
        or len(access_token)
        > _GEMINI_ACCESS_TOKEN_MAX_LENGTH
    ):
        return False
    if (
        value.get("client_id")
        != _CLIPULSE_GEMINI_CLIENT_ID
    ):
        return False
    expiry = value.get("expiry_date")
    if (
        not isinstance(expiry, (int, float))
        or isinstance(expiry, bool)
        or not _math.isfinite(expiry)
        or expiry
        < _GEMINI_EXPIRY_MIN_MILLISECONDS
        or expiry
        > _GEMINI_EXPIRY_MAX_MILLISECONDS
    ):
        return False
    return True


def _get_clipulse_gemini_client_id() -> str:
    """Return CLI Pulse's OAuth client_id only from a committed snapshot."""
    data = _read_clipulse_gemini_credentials(
        _clipulse_gemini_tokens_path()
    )
    if data is None:
        return ""
    client_id = data.get("client_id", "")
    return client_id if isinstance(client_id, str) else ""


def _refresh_gemini_token(creds_path: Path) -> str | None:
    """Refresh expired Gemini OAuth token using refresh_token.

    Uses CLI Pulse's own OAuth client_id (public PKCE client – no secret
    required).  Only works for tokens that originated from CLI Pulse's OAuth
    flow.  Gemini-CLI-originated tokens cannot be refreshed without that CLI's
    private credentials.
    """
    if _is_clipulse_gemini_tokens_path(creds_path):
        # CLI Pulse never writes its refresh token to the helper file. Swift
        # alone refreshes and republishes the Keychain + helper pair through
        # the crash-recoverable transaction.
        return None
    try:
        creds = _json.loads(creds_path.read_text())
        refresh_token = creds.get("refresh_token")
        if not refresh_token:
            return None
        # Only refresh if the file contains its own client_id (CLI Pulse tokens).
        # Gemini CLI tokens require the CLI's own credentials which we no longer extract.
        client_id = creds.get("client_id", "")
        if not client_id:
            logger.debug("Gemini token refresh skipped: no client_id in credential file")
            return None
        # Refreshing rewrites this credential file below.
        if not _cycle_still_allowed("Gemini token refresh"):
            return None
        body = urllib.parse.urlencode({
            "grant_type": "refresh_token",
            "refresh_token": refresh_token,
            "client_id": client_id,
        }).encode()
        req = urllib.request.Request(
            "https://oauth2.googleapis.com/token",
            data=body,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _json.loads(resp.read())
            new_token = data.get("access_token")
            if new_token:
                creds["access_token"] = new_token
                if "expires_in" in data:
                    creds["expiry_date"] = int((datetime.now(timezone.utc).timestamp() + data["expires_in"]) * 1000)
                creds_path.write_text(_json.dumps(creds, indent=2))
                creds_path.chmod(0o600)
                return new_token
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError) as e:
        logger.debug("Gemini token refresh failed: %s", e)
    except (KeyError, ValueError, _json.JSONDecodeError) as e:
        logger.debug("Gemini token refresh parse error: %s", e)
    return None


def _gemini_access_token_from_credentials(
    creds: dict,
    creds_path: Path,
    *,
    allow_refresh: bool,
    expiry_is_milliseconds: bool = False,
) -> str | None:
    access_token = creds.get("access_token", "")
    if not isinstance(access_token, str):
        return None
    expiry = creds.get("expiry_date", 0)
    if isinstance(expiry, (int, float)) and not isinstance(expiry, bool):
        exp_ts = (
            expiry / 1000
            if expiry_is_milliseconds
            else expiry / 1000
            if expiry > 1e12
            else expiry
        )
        if exp_ts < datetime.now(timezone.utc).timestamp():
            if not allow_refresh:
                return None
            access_token = _refresh_gemini_token(creds_path) or ""
    return access_token or None


def _try_read_gemini_token(creds_path: Path) -> str | None:
    """Try to read and return a valid access token from a credential file.

    Refreshes the token if expired (only works for CLI Pulse tokens that have a
    client_id).  Returns None on any failure so the caller can fall back.
    """
    if _is_clipulse_gemini_tokens_path(creds_path):
        creds = _read_clipulse_gemini_credentials(creds_path)
        if creds is None:
            return None
        return _gemini_access_token_from_credentials(
            creds,
            creds_path,
            allow_refresh=False,
            expiry_is_milliseconds=True,
        )
    try:
        creds = _json.loads(creds_path.read_text())
        if not isinstance(creds, dict):
            return None
        return _gemini_access_token_from_credentials(
            creds,
            creds_path,
            allow_refresh=True,
        )
    except (OSError, ValueError, _json.JSONDecodeError) as e:
        logger.debug("Gemini credential read failed for %s: %s", creds_path, e)
        return None


def _fetch_gemini_usage() -> dict | None:
    """Read Gemini usage via OAuth token → Google quota API."""
    # Priority 1: CLI Pulse's own OAuth tokens (written by the Swift app)
    clipulse_path = _clipulse_gemini_tokens_path()
    # Priority 2: Gemini CLI's credential file (compatibility fallback)
    gemini_cli_path = Path.home() / ".gemini" / "oauth_creds.json"

    # Try CLI Pulse tokens first, then fall back to Gemini CLI tokens
    access_token = None
    if clipulse_path.exists():
        access_token = _try_read_gemini_token(clipulse_path)
    if not access_token and gemini_cli_path.exists():
        access_token = _try_read_gemini_token(gemini_cli_path)
    if not access_token:
        return None
    try:
        project_id = _load_gemini_project_id(access_token)
        if project_id is None:
            project_id = ""

        req = urllib.request.Request(
            "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota",
            data=_json.dumps({"project": project_id}).encode(),
            headers={
                "Authorization": f"Bearer {access_token}",
                "Content-Type": "application/json",
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _json.loads(resp.read())
            return _parse_gemini_quota_response(data)
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError) as e:
        logger.debug("Gemini usage fetch failed: %s", e)
        return None
    except (KeyError, ValueError, _json.JSONDecodeError) as e:
        logger.debug("Gemini usage parse error: %s", e)
        return None


def _load_gemini_project_id(access_token: str) -> str | None:
    """Load the active Gemini Code Assist project via loadCodeAssist.

    This matches CodexBar and the local Swift collector. Without the project ID,
    retrieveUserQuota often returns generic 100% buckets that don't match the
    actual Gemini Pro usage shown in the official UI.
    """
    try:
        req = urllib.request.Request(
            "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
            data=_json.dumps({"metadata": {"ideType": "GEMINI_CLI", "pluginType": "GEMINI"}}).encode(),
            headers={
                "Authorization": f"Bearer {access_token}",
                "Content-Type": "application/json",
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _json.loads(resp.read())

        project = data.get("cloudaicompanionProject")
        if isinstance(project, str) and project.strip():
            return project.strip()
        if isinstance(project, dict):
            pid = project.get("projectId") or project.get("id")
            if isinstance(pid, str) and pid.strip():
                return pid.strip()
    except Exception as e:
        logger.debug(f"Gemini loadCodeAssist failed: {e}")
    return None


def _parse_gemini_quota_response(data: dict) -> dict | None:
    """Parse Google quota API response for Gemini models.

    Real format: {"buckets": [{"resetTime":"...","tokenType":"REQUESTS","modelId":"gemini-2.5-pro","remainingFraction":1.0}]}
    """
    family_best: dict[str, dict] = {}
    buckets = data.get("buckets", data.get("quotas", data.get("userQuotas", [])))
    if isinstance(buckets, list):
        for q in buckets:
            if q.get("tokenType") != "REQUESTS":
                continue
            model = q.get("modelId", "Default")
            if "pro" in model.lower():
                name = "Pro"
            elif "lite" in model.lower():
                name = "Flash Lite"
            elif "flash" in model.lower():
                name = "Flash"
            else:
                name = model
            fraction = q.get("remainingFraction", 1.0)
            remaining_pct = int(fraction * 100)
            reset = q.get("resetTime")
            current = family_best.get(name)
            candidate = {"name": name, "quota": 100, "remaining": remaining_pct, "reset_time": reset}
            if current is None or candidate["remaining"] < current["remaining"]:
                family_best[name] = candidate

    preferred_order = ["Pro", "Flash", "Flash Lite"]
    tiers: list[dict] = []
    for family in preferred_order:
        if family in family_best:
            tiers.append(family_best[family])
    for family in sorted(family_best):
        if family not in preferred_order:
            tiers.append(family_best[family])

    if not tiers:
        return None

    primary = next((family_best[name] for name in preferred_order if name in family_best), tiers[0])
    return {
        "quota": primary["quota"],
        "remaining": primary["remaining"],
        "plan_type": "Paid",
        "reset_time": primary.get("reset_time"),
        "tiers": tiers,
    }


def _extract_percent(text: str) -> int | None:
    """Extract percentage number from text like '15% used'."""
    m = re.search(r"(\d+)%", text)
    return int(m.group(1)) if m else None


# A reset line of `claude /usage` without its spaces, which can be missing: the
# pattern of the app's `ClaudeCLIPTYStrategy.resetTimestamp`.
_RESET_AT = re.compile(
    r"resets?(?:at)?(?:([a-z]{3})[a-z]*(\d{1,2})(?:,(\d{4}))?(?:,|at))?"
    r"(\d{1,2})(?::(\d{2}))?([ap])m(?:\(([^)]+)\))?",
    re.IGNORECASE,
)
_MONTHS = ("jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec")


def _extract_reset_time(
    text: str, window: timedelta, now: datetime | None = None, zone: tzinfo | None = None,
) -> str | None:
    """The moment a reset line of `claude /usage` names, as ISO 8601 in UTC;
    None when it names none.

    A port of the app's `ClaudeCLIPTYStrategy.resetTimestamp`. Claude Code
    writes "Resets 9pm (Asia/Tokyo)" or, a day or more ahead, "Resets Dec 29 at
    9pm (Asia/Tokyo)". The line itself is never returned: the server's column is
    a timestamp, and one value it cannot read fails the whole sync.

    `window` is the limit's length: no reset is further away. Claude Code can
    first draw figures it stored up to an hour ago, so "Resets 9pm" is still
    there after 9pm, and would be tomorrow's. `zone` is the one meant by a line
    that names none, or none we know; None is the Mac's own.
    """
    match = _RESET_AT.search("".join(text.split()))
    if not match:
        return None
    month, day, year, hour, minute, half, zone_name = match.groups()
    if not 1 <= int(hour) <= 12 or int(minute or 0) > 59:
        return None
    if month and month.lower() not in _MONTHS:
        return None
    if zone_name:
        with suppress(KeyError, ValueError, OSError):
            zone = zoneinfo.ZoneInfo(zone_name)
    now = now or datetime.now(timezone.utc)
    today = now.astimezone(zone).replace(
        hour=int(hour) % 12 + (12 if half.lower() == "p" else 0), minute=int(minute or 0),
        second=0, microsecond=0, tzinfo=None,
    )
    if month:
        days = []
        for candidate in (today.year, today.year + 1):
            if year and int(year) != candidate:
                continue
            with suppress(ValueError):  # no such day (Feb 30), or not that year
                days.append(today.replace(
                    year=candidate, month=_MONTHS.index(month.lower()) + 1, day=int(day)))
    else:
        days = [today, today + timedelta(days=1)]
    for local in days:
        for fold in (0, 1):  # the hour that comes twice when the clocks go back
            # Without a zone, `astimezone` takes the Mac's own.
            reset = local.replace(tzinfo=zone, fold=fold).astimezone(timezone.utc)
            if reset > now:
                if reset > now + window + timedelta(minutes=10):
                    return None
                # "Z" as the app writes it: the Android app reads a limit's
                # reset with `Instant.parse`, and on older Android versions
                # that takes no "+00:00".
                return reset.strftime("%Y-%m-%dT%H:%M:%SZ")
    return None


def _process_rows() -> list[dict[str, str]]:
    try:
        result = subprocess.run(
            ["ps", "-axo", "pid=,pcpu=,pmem=,etime=,command="],
            capture_output=True,
            text=True,
            timeout=10,
        )
        if result.returncode != 0:
            logger.warning("ps command failed with code %d", result.returncode)
            return []
    except subprocess.TimeoutExpired:
        logger.warning("ps command timed out")
        return []
    except FileNotFoundError:
        logger.warning("ps command not found")
        return []

    rows: list[dict[str, str]] = []
    for line in result.stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 4)
        if len(parts) < 5:
            continue
        pid, pcpu, pmem, etime, command = parts
        rows.append({"pid": pid, "pcpu": pcpu, "pmem": pmem, "etime": etime, "command": command})
    return rows


def _elapsed_to_seconds(raw: str) -> int:
    chunks = raw.split("-")
    time_part = chunks[-1]
    days = int(chunks[0]) if len(chunks) == 2 else 0
    parts = [int(part) for part in time_part.split(":")]

    if len(parts) == 3:
        hours, minutes, seconds = parts
    elif len(parts) == 2:
        hours, minutes, seconds = 0, parts[0], parts[1]
    else:
        hours, minutes, seconds = 0, 0, parts[0]

    return days * 86_400 + hours * 3_600 + minutes * 60 + seconds


def _detect_provider(command: str) -> tuple[str, str] | None:
    """Return (provider_name, confidence) or None.

    Strategy: match against the EXECUTABLE PART of the command line
    only — defined as everything before the first arg-flag (` -X`
    or ` --X`). This avoids classifying a Claude Code 2.x process
    as Codex just because its `--plugin-dir` argv contains
    `openai-codex/codex/...`.

    Why not "first whitespace-separated token": macOS paths legitimately
    contain spaces, e.g. Claude Code 2.x lives under
        /Users/<u>/Library/Application Support/Claude/claude-code/<v>/claude.app/Contents/MacOS/claude
    with two real spaces inside the path ("Application Support",
    "claude-code"). Splitting on whitespace gives us
    `/Users/<u>/Library/Application` — useless for provider detection.
    Cutting at the first arg-flag instead preserves the full
    executable path even when it contains spaces, while still
    excluding `--plugin-dir`-style argv.

    Reverse case (real Codex CLI at `/usr/local/bin/codex`,
    `~/.local/bin/codex`, or bare `codex`) still classifies as Codex
    because the executable part contains the `codex` substring at
    a word boundary.

    Rows whose executable is something generic like `node` or
    `python` and whose argv contains an AI provider name no longer
    classify as that provider — they fall through and the helper
    drops them. (`IGNORED_COMMAND_PATTERNS` already catches the
    common `node --no-warnings` / `node_modules/.bin` cases.)
    """
    lowered = command.lower().strip()
    if not lowered:
        return None
    # Cut at the first arg flag (` -X` or ` --X`). The lookahead
    # `[\w-]` ensures we only stop at real flag characters, not at
    # a literal `-` that happens to appear inside a path component
    # (path hyphens like `claude-code` have no leading whitespace
    # so they don't trigger the cut).
    flag_match = re.search(r"\s-(?=[\w-])", lowered)
    executable_part = lowered[: flag_match.start()] if flag_match else lowered
    for provider, pattern, confidence in PROCESS_PATTERNS:
        if re.search(pattern, executable_part):
            return provider, confidence
    return None


def _should_ignore_command(command: str) -> bool:
    lowered = command.lower()
    return any(re.search(pattern, lowered) for pattern in IGNORED_COMMAND_PATTERNS)


def _pretty_name(command: str) -> str:
    compact = re.sub(r"\s+", " ", command).strip()
    if len(compact) <= 48:
        return compact
    return compact[:45] + "..."


# Project marker files, checked in order of specificity
_PROJECT_MARKERS = [
    "package.json",
    "Cargo.toml",
    "go.mod",
    "pyproject.toml",
    "setup.py",
    "Makefile",
    "CMakeLists.txt",
    ".git",
]


def _guess_project_root(command: str) -> Optional[Path]:
    """Best-effort absolute project root inferred from a command's file path arguments.

    Returns the directory containing a project marker (.git, package.json, etc.)
    if one is found, else None. Used to compute project_hash for yield score
    attribution; callers that just need a display name should use _guess_project.
    """
    path_matches = re.findall(r"(/(?:Users|home|opt|var|tmp|srv)[^\s\"']+)", command)

    for match in path_matches:
        p = Path(match)
        for ancestor in [p] + list(p.parents):
            if str(ancestor) in {"/", "/Users", "/home", "/opt", "/var", "/tmp", "/srv"}:
                break
            for marker in _PROJECT_MARKERS:
                if (ancestor / marker).exists():
                    return ancestor

    return None


def _guess_project(command: str) -> str:
    """Guess the project display name from the command string.

    Strategy:
    1. Try _guess_project_root (path with marker) first
    2. Fall back to the deepest non-system directory component of the command
    3. Final fallback: current working directory name
    """
    root = _guess_project_root(command)
    if root is not None:
        return root.name

    path_matches = re.findall(r"(/(?:Users|home|opt|var|tmp|srv)[^\s\"']+)", command)
    for match in path_matches:
        p = Path(match)
        parts = [part for part in p.parts if part not in {"/", "Users", "home", "opt", "var", "tmp", "srv"}]
        if len(parts) >= 2:
            return parts[1]
        if parts:
            return parts[-1]

    return Path(os.getcwd()).name or "local-workspace"


def _project_id(value: str) -> str:
    normalized = re.sub(r"[^a-z0-9]+", "-", value.lower()).strip("-")
    return normalized or "local-workspace"


def _collect_cpu_usage() -> int:
    try:
        cpu_count = max(os.cpu_count() or 1, 1)
        load = os.getloadavg()[0]
        return max(0, min(100, int(load / cpu_count * 100)))
    except (OSError, AttributeError):
        return 0


def _collect_memory_usage() -> int:
    try:
        result = subprocess.run(
            ["vm_stat"], capture_output=True, text=True, timeout=5,
        )
        if result.returncode != 0:
            return 0

        values: dict[str, int] = {}
        for line in result.stdout.splitlines():
            if ":" not in line:
                continue
            key, raw_value = line.split(":", 1)
            digits = re.sub(r"[^0-9]", "", raw_value)
            if digits:
                values[key.strip()] = int(digits)

        free = values.get("Pages free", 0) + values.get("Pages speculative", 0)
        active = values.get("Pages active", 0) + values.get("Pages wired down", 0) + values.get("Pages occupied by compressor", 0)
        total = free + active + values.get("Pages inactive", 0)
        if total <= 0:
            return 0
        used_ratio = active / total
        return max(0, min(100, int(used_ratio * 100)))
    except (subprocess.TimeoutExpired, FileNotFoundError, OSError):
        return 0
