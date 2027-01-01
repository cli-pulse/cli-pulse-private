"""Claude OAuth token resolution for managed sessions (v-next P0-A).

A managed `claude` session needs a *valid* OAuth access token at spawn
time. On this class of macOS install the keychain item
``Claude Code-credentials`` can hold an EXPIRED access token with an EMPTY
``refreshToken``, while ``~/.claude/.credentials.json`` (the file) holds
the real, refreshable credential. claude reads the keychain first and
cannot self-refresh from an empty refresh token, so a launchd-spawned
claude presents a stale bearer and 401s ("Please run /login").

This module resolves a fresh access token by:

  1. reading the credential **file-first** (the file holds the refresh
     token; keychain is the fallback source),
  2. for a credential from the **keychain**, only reading it: the access
     token is returned while it has more than an hour left, and otherwise
     nothing is, so that claude signs itself in. It is never refreshed
     here: the refresh token works once and this module does not write the
     keychain, so claude would be left there with a used one,
  3. for a credential from the **file**, **refreshing** via Anthropic's
     OAuth token endpoint when the access token is expired — the request
     REQUIRES the public Claude Code ``client_id`` and the endpoint ROTATES
     the refresh token — and **persisting** the rotated credential back to
     the file atomically (temp + rename, 0600, preserving every other
     field), so the next spawn doesn't refresh again and the rotated
     refresh token survives; if the file holds another login by then, or
     none, it is left alone and the new token is dropped,
  4. returning the fresh access token for FD/env injection into the
     spawned child (``RemoteAgentManager._inject_provider_auth``).

Request shape + FD-injection were proven on-device 2026-06-20 — see the
``feedback_managed_claude_agy_auth`` memory. This module NEVER logs the
raw token.
"""
from __future__ import annotations

import json
import logging
import os
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
from typing import Any, Callable

logger = logging.getLogger("cli_pulse.claude_oauth")

# Well-known PUBLIC Claude Code OAuth client_id (PKCE installed-app client;
# documented + shipped in the claude binary, NOT a secret). The refresh
# endpoint rejects a body without it.
CLAUDE_CODE_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

# console.anthropic.com is the live token endpoint (proven 2026-06-20);
# api.anthropic.com kept as a fallback in case the routing changes.
_REFRESH_ENDPOINTS = (
    "https://console.anthropic.com/v1/oauth/token",
    "https://api.anthropic.com/v1/oauth/token",
)

# Module-level (overridable by tests via monkeypatch).
_CREDENTIALS_FILE = os.path.expanduser("~/.claude/.credentials.json")
_KEYCHAIN_SERVICE = "Claude Code-credentials"

# Refresh a token from the FILE if it expires within this many seconds (or is
# already past). Keeps a margin so a token doesn't expire mid-spawn.
_EXPIRY_SKEW_SECS = 300
# A token from the KEYCHAIN is handed over only with more than this left. The
# session cannot renew a token it was handed, and claude's own sign-in can.
_KEYCHAIN_MIN_LEFT_SECS = 3600
# Conservative cache/expiry lifetime used when a refresh response omits
# `expires_in` (defensive — the endpoint always sends it today). Without
# this, a missing expires_in would leave the OLD expired expiresAt in
# place + skip the cache, forcing the next spawn to re-refresh and burn the
# just-rotated single-use token (review M1).
_FALLBACK_EXPIRY_SECS = 3600
# Per-endpoint network timeout. The refresh runs on the spawn path (the
# single-writer executor), so keep it tight — a stuck endpoint must not
# freeze other sessions for long. With the in-memory cache below, the
# network is only reached on a cold cache + expired token, so this is a
# rare cold path. Worst case = this × len(_REFRESH_ENDPOINTS); a timeout at
# the first endpoint ends the attempt (`_not_used_up`).
_REFRESH_TIMEOUT_SECS = 6
# A refresh token works once. When a request leaves open whether it was used (a
# timeout, a dropped connection, a 500), or refuses it, it is not sent to the
# second endpoint, nor by the second resolve of the same session start. A later
# start may try again: if the token was used, nothing more is lost. The same
# goes for one that was just replaced and is still in the file, because the new
# one could not be saved.
_RESEND_AFTER_SECS = 60
_sent: dict[str, Any] = {"token": None, "at": 0.0}


def _now() -> float:
    return time.time()


def _min_left(source: str | None) -> int:
    """Seconds a stored token must still have to be handed over as it is."""
    return _KEYCHAIN_MIN_LEFT_SECS if source == "keychain" else _EXPIRY_SKEW_SECS


# In-memory cache of the last resolved access token + its expiry (epoch
# seconds). Lets repeated spawns within the token's validity window skip
# BOTH the file read and the network refresh on the single-writer
# executor thread — so a managed-session spawn never blocks other live
# sessions in the steady state. Reset between tests via the helper below.
# Stored as a SINGLE key holding a `(token, expires_at_secs)` tuple so a
# lock-free reader always sees a consistent pair (a single dict-key read is
# atomic under the GIL — two separate keys could be read torn).
#
# v1.55: the entry also records where the token came from ("file" or
# "keychain"), so a token read from Claude Code's keychain item stops being
# reused once Settings › Privacy says not to read that item (`_cache_hit`).
_cache: dict[str, Any] = {"entry": None}
# Serializes concurrent helper-thread refreshes. The refresh token is
# single-use (the endpoint rotates it), so two threads refreshing the
# same token would have one fail. The stored login is read under the lock
# too, after a second look at the cache: the loser returns the
# freshly-cached token, or goes by what the file holds now, and never
# sends the token the winner used.
_refresh_lock = threading.Lock()


def _cache_token(token: str | None, expires_at_secs: float | None, source: str | None = "file") -> None:
    if token and expires_at_secs:
        _cache["entry"] = (token, float(expires_at_secs), source)


# ── Settings › Privacy's Claude keychain switches (v1.55) ────────────
#
# Asked before the keychain fallback below reads Claude Code's item. The daemon
# sets it to `privacy_switches`' gate, so "Strict privacy mode" and "Skip Claude
# Code keychain access" in the app hold for a managed session's token too.
# Skipped, only the credential file is used, as the bundled Swift helper does
# (`ClaudeOAuthInjector`, which never reads the item). Nothing read from the
# item is refreshed or written into the file, whatever the switches say. None
# (tests, direct imports) reads as before. A gate that raises counts as no.
_keychain_gate: Callable[[], bool] | None = None


def set_keychain_gate(gate: Callable[[], bool] | None) -> None:
    global _keychain_gate
    _keychain_gate = gate


def _keychain_allowed() -> bool:
    gate = _keychain_gate
    if gate is None:
        return True
    try:
        return bool(gate())
    except Exception as exc:  # noqa: BLE001 — cannot tell, so do not read
        logger.debug("claude keychain gate failed: %s", exc)
        return False


def _reset_cache_for_testing() -> None:
    _cache["entry"] = None
    _sent.update(token=None, at=0.0)


# ── credential reading ───────────────────────────────────────────────


def _exp_to_secs(expires_at: Any) -> float | None:
    """Normalize an ``expiresAt`` value (ms or s) to epoch seconds."""
    if not isinstance(expires_at, (int, float)) or expires_at <= 0:
        return None
    return expires_at / 1000.0 if expires_at > 1e12 else float(expires_at)


def _oauth_of(doc: Any) -> dict | None:
    if not isinstance(doc, dict):
        return None
    o = doc.get("claudeAiOauth") or doc.get("claude_ai_oauth")
    return o if isinstance(o, dict) else None


def _access_of(o: dict) -> str | None:
    return o.get("accessToken") or o.get("access_token") or None


def _refresh_of(o: dict) -> str | None:
    return o.get("refreshToken") or o.get("refresh_token") or None


def _expiry_of(o: dict) -> float | None:
    return _exp_to_secs(o.get("expiresAt") or o.get("expires_at"))


def _read_file_doc() -> dict | None:
    try:
        with open(_CREDENTIALS_FILE, encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else None
    except (OSError, ValueError):
        return None


def _read_keychain_oauth() -> dict | None:
    try:
        proc = subprocess.run(
            ["security", "find-generic-password", "-s", _KEYCHAIN_SERVICE, "-w"],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        return _oauth_of(json.loads(proc.stdout.strip()))
    except ValueError:
        return None


def read_claude_oauth() -> tuple[dict | None, str | None]:
    """Return ``(oauth_dict, source)`` where source ∈ {'file','keychain'}.

    Prefers the source that actually holds a (non-empty) refresh token —
    the file on this class of install, where a refresh is possible. Falls
    back to whichever credential exists if neither has a refresh token.
    """
    file_oauth = _oauth_of(_read_file_doc())
    if file_oauth and _refresh_of(file_oauth):
        return file_oauth, "file"
    kc_oauth = _read_keychain_oauth() if _keychain_allowed() else None
    if kc_oauth and _refresh_of(kc_oauth):
        return kc_oauth, "keychain"
    if file_oauth:
        return file_oauth, "file"
    if kc_oauth:
        return kc_oauth, "keychain"
    return None, None


# ── refresh + persist ────────────────────────────────────────────────


def _not_used_up(exc: Exception) -> bool:
    """Whether this failure shows that the endpoint did not take the token."""
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code == 503 or (exc.code < 500 and exc.code not in (400, 401))
    reason = getattr(exc, "reason", exc)
    # ValueError: the answer was not JSON, so it was not the token endpoint's;
    # or the certificate was refused (SSLCertVerificationError is a ValueError
    # too), so nothing was sent.
    return isinstance(reason, (ValueError, socket.gaierror, ConnectionRefusedError))


def refresh_claude_token(
    refresh_token: str,
    *,
    client_id: str = CLAUDE_CODE_CLIENT_ID,
    urlopen: Callable | None = None,
) -> dict | None:
    """POST the refresh grant; return the parsed token response or None.

    The response we consume: ``access_token``, ``refresh_token`` (ROTATED
    — a new value each refresh), ``expires_in`` (seconds). ``client_id``
    is REQUIRED by the endpoint (a bare grant_type+refresh_token body is
    rejected). Tries the next endpoint only when the failure says that the one
    before did not take the token (`_not_used_up`), and otherwise not again for
    `_RESEND_AFTER_SECS`.
    """
    if not refresh_token:
        return None
    if refresh_token == _sent["token"] and abs(_now() - _sent["at"]) < _RESEND_AFTER_SECS:
        logger.debug("claude refresh token was sent a moment ago — not sent again")
        return None
    opener = urlopen or urllib.request.urlopen
    body = json.dumps({
        "grant_type": "refresh_token",
        "refresh_token": refresh_token,
        "client_id": client_id,
    }).encode()
    for endpoint in _REFRESH_ENDPOINTS:
        try:
            req = urllib.request.Request(
                endpoint, data=body,
                headers={
                    "Content-Type": "application/json",
                    "User-Agent": "CLI-Pulse-Helper/0.2",
                },
            )
            with opener(req, timeout=_REFRESH_TIMEOUT_SECS) as resp:
                data = json.loads(resp.read())
            at = data.get("access_token")
            if isinstance(at, str) and at.startswith("sk-ant-oat"):
                rotated = data.get("refresh_token")
                if not rotated:
                    # Endpoint normally rotates; a missing one means we keep
                    # the prior refresh token (correct iff it wasn't rotated).
                    logger.debug("claude refresh returned no rotated refresh_token")
                elif rotated != refresh_token:
                    _sent.update(token=refresh_token, at=_now())
                logger.debug("claude token refresh succeeded via %s", endpoint)
                return data
            logger.debug("claude refresh via %s returned no usable token", endpoint)
            break
        except Exception as exc:  # noqa: BLE001 — a failed refresh is not fatal
            logger.debug("claude refresh via %s failed: %s", endpoint, exc)
            if not _not_used_up(exc):
                break
    else:
        return None
    _sent.update(token=refresh_token, at=_now())
    return None


def _login_changed(doc: dict | None, sent_refresh: str) -> bool:
    """Whether the file, read as `doc`, holds another login than the one that
    was refreshed, or none, or is gone. A file that is there and cannot be
    read does not say so."""
    if doc is None:
        try:
            os.stat(_CREDENTIALS_FILE)
        except FileNotFoundError:
            return True
        except OSError:
            pass
        return False
    return _refresh_of(_oauth_of(doc) or {}) != sent_refresh


def _persist_refreshed_to_file(token_response: dict, sent_refresh: str) -> bool | None:
    """Atomically write the refreshed credential back to the file,
    preserving every other field (incl. ``mcpOAuth`` and unknown keys)
    and the rotated refresh token. 0600. Written only while the file still
    holds `sent_refresh`, the refresh token this response was bought with:
    anything else there is a newer login, or none, and the result is None.
    Best-effort — returns False on any error (the in-memory token still
    drives the current spawn).
    """
    new_at = token_response.get("access_token")
    if not new_at:
        return False
    doc = _read_file_doc()
    if _login_changed(doc, sent_refresh):
        logger.debug("claude creds changed during the refresh — skipping writeback")
        return None
    if doc is None:
        # File corrupt — don't fabricate one (we'd lose mcpOAuth
        # and could clobber a concurrent interactive-claude writeback).
        return False
    # review M2: changed in place, which preserves the ORIGINAL top-level key
    # (camelCase vs snake_case), so a snake_case file doesn't gain a divergent
    # second key that then shadows future interactive-claude logins.
    o = _oauth_of(doc)
    o["accessToken"] = new_at
    new_rt = token_response.get("refresh_token")
    if new_rt:
        o["refreshToken"] = new_rt
    expires_in = token_response.get("expires_in")
    if isinstance(expires_in, (int, float)) and expires_in > 0:
        o["expiresAt"] = int((_now() + expires_in) * 1000)
    else:
        # review M1: never KEEP the old (expired) expiresAt — that forces a
        # re-refresh loop that burns the just-rotated single-use token.
        o["expiresAt"] = int((_now() + _FALLBACK_EXPIRY_SECS) * 1000)
    try:
        d = os.path.dirname(_CREDENTIALS_FILE) or "."
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".cred", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(doc, f)
                f.write("\n")
            os.chmod(tmp, 0o600)
            # review L1: re-read just before the atomic replace; if a concurrent
            # interactive `claude` rotated the refresh token or signed out in the
            # gap, DON'T clobber its fresher creds with our pre-rotation view.
            # Best-effort cross-process guard (in-process is covered by
            # `_refresh_lock`).
            latest = _read_file_doc()
            if _login_changed(latest, sent_refresh):
                logger.debug("claude creds changed under us — skipping writeback")
                return None
            if latest is None:
                return False
            os.replace(tmp, _CREDENTIALS_FILE)
            return True
        finally:
            try:
                os.unlink(tmp)  # gone already if it took the file's place
            except OSError:
                pass
    except Exception as exc:  # review L2: contract is "never raises"
        logger.warning("claude credential writeback failed: %s", exc)
        return False


def _cache_hit() -> str | None:
    entry = _cache["entry"]  # single atomic read → consistent (token, expiry, source)
    if entry is not None:
        token, expires_at, source = entry
        if token and _now() + _min_left(source) < expires_at:
            if source == "keychain" and not _keychain_allowed():
                # Read from the item before a Privacy switch turned on: not
                # reused, as it would not be read now.
                _cache["entry"] = None
                return None
            return token
    return None


def resolve_fresh_claude_access_token(*, urlopen: Callable | None = None) -> str | None:
    """Return a currently-valid claude access token, refreshing +
    persisting when the one stored in the FILE is expired.

    A token from the keychain is only read: returned while its expiry is
    known and more than `_KEYCHAIN_MIN_LEFT_SECS` away, otherwise None, with
    no request and no write.

    Returns None when there is no credential OR the file's token is
    **provably expired and cannot be refreshed** — in that case we
    deliberately do NOT inject a known-dead token (it would 401 anyway and
    falsely look "authenticated"). After any None the caller spawns without
    injection and claude uses its own sign-in; if that is dead too, the
    session's own output says so. Returns the file's token when it is still
    valid or its expiry is unknown (best-effort / offline capability).

    None as well when the login in the file changed or went away while it was
    being refreshed: the new token belongs to the old one, so it is not kept,
    and the next call reads the file again.

    The fast path is a process-local cache so repeated spawns within the
    token's validity window never touch the file or network on the
    single-writer executor thread.
    """
    hit = _cache_hit()
    if hit:
        return hit
    with _refresh_lock:
        # Another thread may have just refreshed it.
        return _cache_hit() or _resolve_stored_login(urlopen)


def _resolve_stored_login(urlopen: Callable | None) -> str | None:
    """The part of `resolve_fresh_claude_access_token` after a cache miss.
    Called with `_refresh_lock` held."""
    oauth, source = read_claude_oauth()
    if oauth is None:
        logger.debug("no claude credential found for managed-session injection")
        return None
    access = _access_of(oauth)
    expiry = _expiry_of(oauth)
    # Provably valid (with skew)? Use as-is — preserves offline capability
    # and avoids needless token rotation.
    if access and expiry is not None and _now() + _min_left(source) < expiry:
        _cache_token(access, expiry, source)
        return access
    if source == "keychain":
        logger.info(
            "the Keychain sign-in has under an hour left or no known end; "
            "not handed over, Claude Code uses its own"
        )
        return None
    provably_expired = expiry is not None and _now() >= expiry
    refresh = _refresh_of(oauth)
    if not refresh:
        if provably_expired:
            logger.warning(
                "claude token expired and no refresh token available — "
                "managed claude will not be auth-injected (run `claude /login`)"
            )
            return None
        return access  # unknown expiry → best-effort
    resp = refresh_claude_token(refresh, urlopen=urlopen)
    if not resp:
        if provably_expired:
            logger.warning(
                "claude token expired and refresh failed — managed claude "
                "will not be auth-injected (network down or token revoked)"
            )
            return None
        return access  # unknown expiry → best-effort
    saved = _persist_refreshed_to_file(resp, refresh)
    if saved is None:
        return None
    if not saved:
        logger.warning(
            "claude token refreshed but credential writeback failed — the "
            "rotated refresh token was NOT saved to disk; re-run "
            "`claude /login` if the managed session later fails to auth"
        )
    new_token = resp.get("access_token") or access
    expires_in = resp.get("expires_in")
    expiry = (
        _now() + expires_in
        if isinstance(expires_in, (int, float)) and expires_in > 0
        else _now() + _FALLBACK_EXPIRY_SECS
    )
    # review M1: ALWAYS cache after a successful refresh — even if persist
    # failed or the response lacked expires_in — so the next spawn uses
    # this token instead of re-refreshing and burning the just-rotated
    # single-use refresh token.
    _cache_token(new_token, expiry, source)
    return new_token
