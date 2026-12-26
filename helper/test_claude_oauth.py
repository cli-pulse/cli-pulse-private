"""Tests for `claude_oauth` — managed-session Claude token resolution.

Covers the v-next P0-A contract proven on-device 2026-06-20:
  * read credentials file-first (the file holds the refresh token; the
    keychain item's refreshToken is empty on the affected installs),
  * a credential from the keychain is only read: never refreshed, and
    handed over only with more than an hour left,
  * refresh the file's with the public client_id (a bare body is rejected)
    and handle a ROTATED refresh token; it works once, so it is sent once
    unless the endpoint certainly did not take it,
  * persist the refreshed credential back to the file atomically (0600,
    preserving every other field), unless the file holds another login by
    then, or none: the new token is then dropped, and
  * resolve a fresh access token (skip refresh when still valid).

No network: `urlopen` is injected per-test. No real keychain/file: the
credential file path is monkeypatched to a tmp file and the keychain
reader is stubbed.
"""
from __future__ import annotations

import json
import os
import socket
import ssl
import stat
import sys
import threading
import urllib.error
from pathlib import Path

import pytest

HELPER_DIR = Path(__file__).resolve().parent
if str(HELPER_DIR) not in sys.path:
    sys.path.insert(0, str(HELPER_DIR))

import claude_oauth as co  # noqa: E402

_FRESH_AT = "sk-ant-oat01-FRESHaccess"
_ROTATED_RT = "sk-ant-ort01-ROTATEDrefresh"


# ── fixtures / stubs ────────────────────────────────────────────────


class _Resp:
    def __init__(self, payload: dict | bytes) -> None:
        self._payload = payload if isinstance(payload, bytes) else json.dumps(payload).encode()

    def read(self) -> bytes:
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def _urlopen_ok(payload: dict, capture: list | None = None):
    def _open(req, timeout=10):
        if capture is not None:
            capture.append(req)
        return _Resp(payload)
    return _open


def _urlopen_fail(exc: Exception):
    def _open(req, timeout=10):
        raise exc
    return _open


class _Endpoint:
    """Stands in for `urlopen`: keeps the refresh token of every request, and
    answers the first from the first of `answers`, and so on; the last one
    again and again. Counting matters: `refresh_claude_token` catches whatever
    a stub raises, so one that only raises cannot show that nothing was sent."""

    def __init__(self, *answers: dict | bytes | Exception) -> None:
        self.answers = answers
        self.sent: list[str] = []

    def __call__(self, req, timeout=10):
        answer = self.answers[min(len(self.sent), len(self.answers) - 1)]
        self.sent.append(json.loads(req.data)["refresh_token"])
        if isinstance(answer, Exception):
            raise answer
        return _Resp(answer)


_NEW_PAIR = {"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT, "expires_in": 28800}


def _http(code: int) -> urllib.error.HTTPError:
    return urllib.error.HTTPError("https://example.invalid", code, "made up", {}, None)


def _expired_file(path: Path, clock: dict, **oauth) -> None:
    _write_creds(path, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000), **oauth,
    })


def _write_creds(path: Path, oauth: dict, *, extra_top: dict | None = None) -> None:
    doc = {"claudeAiOauth": oauth}
    if extra_top:
        doc.update(extra_top)
    path.write_text(json.dumps(doc))
    os.chmod(path, 0o600)


@pytest.fixture(autouse=True)
def _reset_cache():
    # The resolver keeps a process-local token cache; reset it around
    # every test so one test's cached token can't short-circuit another.
    co._reset_cache_for_testing()
    yield
    co._reset_cache_for_testing()


@pytest.fixture
def creds_file(tmp_path, monkeypatch):
    p = tmp_path / ".credentials.json"
    monkeypatch.setattr(co, "_CREDENTIALS_FILE", str(p))
    # Default: keychain has nothing (the affected-install reality).
    monkeypatch.setattr(co, "_read_keychain_oauth", lambda: None)
    return p


@pytest.fixture
def clock(monkeypatch):
    # Realistic epoch so `expiresAt` (ms = now*1000 ≈ 1.7e12) trips the
    # ms-vs-seconds heuristic in `_exp_to_secs` the way real creds do.
    state = {"now": 1_700_000_000.0}
    monkeypatch.setattr(co, "_now", lambda: state["now"])
    return state


# ── read_claude_oauth ───────────────────────────────────────────────


def test_read_prefers_file_with_refresh_token(creds_file):
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-A", "refreshToken": "sk-ant-ort01-R",
        "expiresAt": 9_999_999_999_000,
    })
    oauth, source = co.read_claude_oauth()
    assert source == "file"
    assert co._refresh_of(oauth) == "sk-ant-ort01-R"


def test_read_falls_back_to_keychain_when_file_lacks_refresh(creds_file, monkeypatch):
    # File has an EMPTY refresh token (the keychain-vs-file inversion).
    _write_creds(creds_file, {"accessToken": "sk-ant-oat01-A", "refreshToken": ""})
    monkeypatch.setattr(co, "_read_keychain_oauth", lambda: {
        "accessToken": "sk-ant-oat01-KC", "refreshToken": "sk-ant-ort01-KCR",
    })
    oauth, source = co.read_claude_oauth()
    assert source == "keychain"
    assert co._refresh_of(oauth) == "sk-ant-ort01-KCR"


def test_read_returns_none_when_nothing(creds_file):
    oauth, source = co.read_claude_oauth()
    assert oauth is None and source is None


# ── refresh_claude_token ────────────────────────────────────────────


def test_refresh_includes_client_id_in_body(creds_file):
    cap: list = []
    resp = co.refresh_claude_token(
        "sk-ant-ort01-R",
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                             "expires_in": 28800}, capture=cap),
    )
    assert resp["access_token"] == _FRESH_AT
    assert resp["refresh_token"] == _ROTATED_RT
    # client_id is REQUIRED — assert it's in the posted body.
    body = json.loads(cap[0].data.decode())
    assert body["client_id"] == co.CLAUDE_CODE_CLIENT_ID
    assert body["grant_type"] == "refresh_token"
    assert body["refresh_token"] == "sk-ant-ort01-R"


def test_refresh_returns_none_without_refresh_token(creds_file):
    assert co.refresh_claude_token("", urlopen=_urlopen_ok({})) is None


def test_refresh_returns_none_on_non_oauth_token(creds_file):
    # A response whose access_token isn't an sk-ant-oat* token is ignored.
    assert co.refresh_claude_token(
        "r", urlopen=_urlopen_ok({"access_token": "garbage"})
    ) is None


def test_refresh_tries_second_endpoint_on_first_failure(creds_file, monkeypatch):
    calls: list = []

    def _open(req, timeout=10):
        calls.append(req.full_url)
        if len(calls) == 1:
            raise _http(404)
        return _Resp({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                      "expires_in": 28800})

    resp = co.refresh_claude_token("r", urlopen=_open)
    assert resp and resp["access_token"] == _FRESH_AT
    assert len(calls) == 2  # fell through to the second endpoint


# ── resolve_fresh_claude_access_token ───────────────────────────────


def test_resolve_skips_refresh_when_valid(creds_file, clock):
    # Token valid for another hour → no network, returns it as-is.
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-VALID", "refreshToken": "sk-ant-ort01-R",
        "expiresAt": int((clock["now"] + 3600) * 1000),
    })

    def _boom(req, timeout=10):
        raise AssertionError("must not refresh a still-valid token")

    assert co.resolve_fresh_claude_access_token(urlopen=_boom) == "sk-ant-oat01-VALID"


def test_resolve_refreshes_and_persists_when_expired(creds_file, clock):
    _write_creds(
        creds_file,
        {
            "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
            "expiresAt": int((clock["now"] - 3600) * 1000),  # expired 1h ago
            "scopes": ["user:inference"], "subscriptionType": "max",
        },
        extra_top={"mcpOAuth": {"keep": "me"}},
    )
    token = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                             "expires_in": 28800}),
    )
    assert token == _FRESH_AT
    # Persisted: rotated refresh + new access + recomputed expiry, with
    # every other field (mcpOAuth, scopes, subscriptionType) preserved.
    doc = json.loads(creds_file.read_text())
    o = doc["claudeAiOauth"]
    assert o["accessToken"] == _FRESH_AT
    assert o["refreshToken"] == _ROTATED_RT
    assert o["expiresAt"] == int((clock["now"] + 28800) * 1000)
    assert o["scopes"] == ["user:inference"]
    assert o["subscriptionType"] == "max"
    assert doc["mcpOAuth"] == {"keep": "me"}
    # Still 0600.
    assert stat.S_IMODE(os.stat(creds_file).st_mode) == 0o600


def test_resolve_returns_none_when_expired_and_refresh_fails(creds_file, clock):
    """A PROVABLY-expired token whose refresh fails must NOT be injected —
    we return None (spawn without injection) rather than a known-dead token
    that would 401 while looking authenticated (codex review)."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-STALE", "refreshToken": "sk-ant-ort01-R",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    token = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_fail(OSError("network down")),
    )
    assert token is None
    # File is NOT rewritten (no successful refresh).
    assert json.loads(creds_file.read_text())["claudeAiOauth"]["accessToken"] == "sk-ant-oat01-STALE"


def test_resolve_caches_token_even_when_persist_fails(creds_file, clock, monkeypatch):
    """review M1: a successful refresh whose WRITEBACK fails must still
    populate the in-memory cache, so the next spawn uses it instead of
    re-refreshing and burning the just-rotated single-use refresh token."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    monkeypatch.setattr(co.os, "replace",
                        lambda *a, **k: (_ for _ in ()).throw(OSError("disk full")))
    t1 = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                             "expires_in": 28800}))
    assert t1 == _FRESH_AT

    def _boom(req, timeout=10):
        raise AssertionError("must NOT re-refresh — token should be cached after refresh")

    assert co.resolve_fresh_claude_access_token(urlopen=_boom) == _FRESH_AT


def test_resolve_caches_token_when_response_lacks_expires_in(creds_file, clock):
    """review M1: a refresh response without `expires_in` must still cache
    (with a conservative fallback expiry), not skip the cache and re-refresh."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    t1 = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT}))  # no expires_in
    assert t1 == _FRESH_AT

    def _boom(req, timeout=10):
        raise AssertionError("must NOT re-refresh — token should be cached with fallback expiry")

    assert co.resolve_fresh_claude_access_token(urlopen=_boom) == _FRESH_AT


def test_persist_preserves_snake_case_top_level_key(creds_file, clock):
    """review M2: a `claude_ai_oauth` file must NOT gain a divergent
    `claudeAiOauth` key on writeback (which would shadow future logins)."""
    doc = {"claude_ai_oauth": {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    }}
    creds_file.write_text(json.dumps(doc))
    os.chmod(creds_file, 0o600)
    co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                             "expires_in": 28800}))
    persisted = json.loads(creds_file.read_text())
    assert "claudeAiOauth" not in persisted  # no divergent camelCase key added
    assert persisted["claude_ai_oauth"]["accessToken"] == _FRESH_AT
    assert persisted["claude_ai_oauth"]["refreshToken"] == _ROTATED_RT


def test_resolve_returns_stale_token_when_expiry_unknown(creds_file, clock):
    """If expiry is unknown (not provably expired), best-effort: return the
    stored token rather than failing — preserves offline capability."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-NOEXP", "refreshToken": "sk-ant-ort01-R",
        # no expiresAt
    })
    token = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_fail(OSError("network down")),
    )
    assert token == "sk-ant-oat01-NOEXP"


def test_resolve_returns_none_without_credentials(creds_file):
    assert co.resolve_fresh_claude_access_token(urlopen=_urlopen_ok({})) is None


def test_resolve_caches_token_to_avoid_repeat_network(creds_file, clock):
    """Executor-stall guard: after one refresh, a subsequent resolve within
    the validity window returns the cached token WITHOUT any network call."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    calls: list = []

    def _open(req, timeout=10):
        calls.append(1)
        return _Resp({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                      "expires_in": 28800})

    t1 = co.resolve_fresh_claude_access_token(urlopen=_open)

    def _boom(req, timeout=10):
        raise AssertionError("second resolve must hit the cache, not the network")

    t2 = co.resolve_fresh_claude_access_token(urlopen=_boom)
    assert t1 == t2 == _FRESH_AT
    assert len(calls) == 1


def test_refresh_keeps_old_refresh_when_response_lacks_rotation(creds_file, clock):
    """If the endpoint returns an access token but no rotated refresh token,
    persist the new access while KEEPING the prior refresh token."""
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-KEEP",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    token = co.resolve_fresh_claude_access_token(
        urlopen=_urlopen_ok({"access_token": _FRESH_AT, "expires_in": 28800}),  # no refresh_token
    )
    assert token == _FRESH_AT
    o = json.loads(creds_file.read_text())["claudeAiOauth"]
    assert o["accessToken"] == _FRESH_AT
    assert o["refreshToken"] == "sk-ant-ort01-KEEP"  # preserved


def test_resolve_does_not_leak_token_via_logs(creds_file, clock, caplog):
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    with caplog.at_level("DEBUG"):
        co.resolve_fresh_claude_access_token(
            urlopen=_urlopen_ok({"access_token": _FRESH_AT, "refresh_token": _ROTATED_RT,
                                 "expires_in": 28800}),
        )
    blob = "\n".join(r.getMessage() for r in caplog.records)
    assert _FRESH_AT not in blob
    assert _ROTATED_RT not in blob
    assert "sk-ant-ort01-OLD" not in blob


def test_persist_is_atomic_no_partial_on_serialize_failure(creds_file, clock, monkeypatch):
    _write_creds(creds_file, {
        "accessToken": "sk-ant-oat01-OLD", "refreshToken": "sk-ant-ort01-OLD",
        "expiresAt": int((clock["now"] - 10) * 1000),
    })
    original = creds_file.read_text()

    # Force the temp-file write to blow up after mkstemp; the original
    # must remain intact (atomic replace never happened) + no .tmp leak.
    real_dump = co.json.dump

    def _boom_dump(obj, fp):
        raise OSError("disk full")

    monkeypatch.setattr(co.json, "dump", _boom_dump)
    ok = co._persist_refreshed_to_file(
        {"access_token": _FRESH_AT, "expires_in": 1}, "sk-ant-ort01-OLD")
    monkeypatch.setattr(co.json, "dump", real_dump)
    assert ok is False
    assert creds_file.read_text() == original
    leftover = [p for p in creds_file.parent.iterdir() if p.name.endswith(".tmp")]
    assert leftover == []


# ── a login from the keychain is only read ──────────────────────────


@pytest.fixture
def keychain(monkeypatch, creds_file, clock):
    """Claude Code's item holds a full login, and there is no file. Called with
    the seconds its access token has left (None: no end), and with what else
    to change in it."""
    def hold(left: float | None, **oauth) -> None:
        item = {"accessToken": "sk-ant-oat01-KC", "refreshToken": "sk-ant-ort01-KCR"}
        if left is not None:
            item["expiresAt"] = int((clock["now"] + left) * 1000)
        item.update(oauth)
        monkeypatch.setattr(co, "_read_keychain_oauth", lambda: dict(item))
    return hold


@pytest.mark.parametrize("left", [2 * 3600, 3601])
def test_a_keychain_token_with_over_an_hour_left_is_handed_over(keychain, creds_file, left):
    keychain(left)
    endpoint = _Endpoint(_NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == "sk-ant-oat01-KC"
    assert endpoint.sent == []
    assert not creds_file.exists()


@pytest.mark.parametrize("left", [3600, 600, 0, -8 * 3600, None])
def test_a_keychain_token_without_a_sure_hour_is_neither_renewed_nor_handed_over(
    keychain, creds_file, caplog, left,
):
    """Its refresh token works once and only claude writes the keychain: a
    renewal here would leave claude with a used one, and ask for a sign-in."""
    keychain(left)
    endpoint = _Endpoint(_NEW_PAIR)
    with caplog.at_level("INFO"):
        assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == []
    assert not creds_file.exists()
    assert [r.levelname for r in caplog.records] == ["INFO"]
    assert "not handed over" in caplog.text


def test_a_keychain_item_without_an_access_token_is_not_renewed(keychain, creds_file):
    keychain(2 * 3600, accessToken="")
    endpoint = _Endpoint(_NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == []
    assert not creds_file.exists()


def test_a_file_token_with_ten_minutes_left_is_still_handed_over(creds_file, clock):
    """The hour is the keychain's alone."""
    _expired_file(creds_file, clock, expiresAt=int((clock["now"] + 600) * 1000))
    endpoint = _Endpoint(_NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == "sk-ant-oat01-OLD"
    assert endpoint.sent == []


def test_a_cached_keychain_token_is_not_handed_over_in_its_last_hour(keychain, clock):
    keychain(2 * 3600)
    endpoint = _Endpoint(_NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == "sk-ant-oat01-KC"
    clock["now"] += 3700
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == []


def test_an_expired_keychain_login_is_not_written_into_a_file_without_a_refresh_token(
    keychain, creds_file, clock,
):
    """Nor is the file's own token handed over: claude reads the keychain."""
    keychain(-10)
    _expired_file(creds_file, clock, refreshToken="", expiresAt=int((clock["now"] + 7200) * 1000))
    before = creds_file.read_bytes()
    endpoint = _Endpoint(_NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == []
    assert creds_file.read_bytes() == before


# ── the file is written only while it holds the login we renewed ────


_OTHER_LOGIN = json.dumps({"claudeAiOauth": {
    "accessToken": "sk-ant-oat01-OTHER", "refreshToken": "sk-ant-ort01-OTHER", "expiresAt": 9_999_999_999_000}})
# What is in the file by then (None: it is gone), and the token of that login.
_MEANWHILE = {
    "another login": (_OTHER_LOGIN, "sk-ant-oat01-OTHER"),
    "signed out": (json.dumps({"claudeAiOauth": {"accessToken": "", "refreshToken": ""}}), None),
    "login removed": (json.dumps({"mcpOAuth": {"keep": "me"}}), None),
    "file gone": (None, None),
}


def _put(path: Path, text: str | None) -> None:
    if text is None:
        path.unlink()
    else:
        path.write_text(text)


def _temp_files(path: Path) -> list[str]:
    return [p.name for p in path.parent.iterdir() if p.name.endswith(".tmp")]


def _change_the_file(monkeypatch, path: Path, endpoint: _Endpoint, when: str, text: str | None):
    """An `urlopen` that answers as `endpoint` does, and the file changed at
    that moment: while the request is on its way, or once the new one is
    written beside it, right before it would take the file's place."""
    real_chmod = os.chmod

    def answer(req, timeout=10):
        if when == "during the request":
            _put(path, text)
        return endpoint(req, timeout)

    def chmod(*args, **kwargs):
        real_chmod(*args, **kwargs)
        assert len(_temp_files(path)) == 1
        _put(path, text)

    if when == "before the replace":
        monkeypatch.setattr(co.os, "chmod", chmod)
    return answer


@pytest.mark.parametrize("meanwhile", _MEANWHILE)
@pytest.mark.parametrize("when", ["during the request", "before the replace"])
def test_a_login_that_changed_meanwhile_is_left_alone_and_ours_is_dropped(
    creds_file, clock, monkeypatch, caplog, when, meanwhile,
):
    """claude renewed the login itself, or the person signed out or changed
    the account, while ours was on its way: theirs counts. Our token is not
    handed to this session, nor to a later one."""
    text, token = _MEANWHILE[meanwhile]
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(_NEW_PAIR)
    answer = _change_the_file(monkeypatch, creds_file, endpoint, when, text)
    with caplog.at_level("INFO"):
        assert co.resolve_fresh_claude_access_token(urlopen=answer) is None
    assert caplog.records == []
    assert (creds_file.read_text() if creds_file.exists() else None) == text
    assert _temp_files(creds_file) == []
    # The next start reads the file again; the used refresh token stays here.
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == token
    assert endpoint.sent == ["sk-ant-ort01-OLD"]


@pytest.mark.parametrize("when", ["during the request", "before the replace"])
def test_a_file_that_cannot_be_read_is_a_failed_write(creds_file, clock, monkeypatch, caplog, when):
    """It says nothing about the login. As with a full disk, the only copy of
    the new token is kept and handed over, and the log says so."""
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(_NEW_PAIR)
    answer = _change_the_file(monkeypatch, creds_file, endpoint, when, '{"claudeAiOauth": {"acc')
    assert co.resolve_fresh_claude_access_token(urlopen=answer) == _FRESH_AT
    assert "was NOT saved to disk" in caplog.text
    assert "sk-ant" not in caplog.text
    assert creds_file.read_text() == '{"claudeAiOauth": {"acc'
    assert _temp_files(creds_file) == []
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert endpoint.sent == ["sk-ant-ort01-OLD"]


def test_a_folder_that_cannot_be_opened_is_a_failed_write(creds_file, clock, caplog):
    """The file is not gone, so nobody signed out."""
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(_NEW_PAIR)

    def answer(req, timeout=10):
        creds_file.parent.chmod(0)
        return endpoint(req, timeout)

    try:
        assert co.resolve_fresh_claude_access_token(urlopen=answer) == _FRESH_AT
    finally:
        creds_file.parent.chmod(0o700)
    assert "was NOT saved to disk" in caplog.text


# ── two starts at the same moment ───────────────────────────────────


class _WatchedLock:
    """`_refresh_lock`, and whether somebody waits for it."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.waited_for = threading.Event()

    def __enter__(self) -> None:
        if not self._lock.acquire(blocking=False):
            self.waited_for.set()
            self._lock.acquire()

    def __exit__(self, *_a) -> None:
        self._lock.release()


_SHORT_PAIR = {"access_token": "sk-ant-oat01-SHORT", "refresh_token": "sk-ant-ort01-SHORT", "expires_in": 200}
# What the endpoint answers, what the two starts hand over, what was sent.
_TWO_STARTS = {
    "renewed": ([_NEW_PAIR], [_FRESH_AT, _FRESH_AT], ["OLD"]),
    # The first one's result is no cache hit, so the second needs its own.
    "renewed for 200 seconds": ([_SHORT_PAIR, _NEW_PAIR], ["sk-ant-oat01-SHORT", _FRESH_AT], ["OLD", "SHORT"]),
    # The used one is still in the file.
    "disk full": ([_NEW_PAIR], [_FRESH_AT, _FRESH_AT], ["OLD"]),
    "disk full, renewed for 200 seconds": ([_SHORT_PAIR, _NEW_PAIR], ["sk-ant-oat01-SHORT", None], ["OLD"]),
    "another login": ([_NEW_PAIR], [None, "sk-ant-oat01-OTHER"], ["OLD"]),
    "signed out": ([_NEW_PAIR], [None, None], ["OLD"]),
    "file gone": ([_NEW_PAIR], [None, None], ["OLD"]),
}


@pytest.mark.parametrize("case", _TWO_STARTS)
def test_a_second_start_does_not_send_the_refresh_token_the_first_one_used(
    creds_file, clock, monkeypatch, case,
):
    """It begins while the first one's request is on its way, and waits."""
    answers, tokens, sent = _TWO_STARTS[case]
    _expired_file(creds_file, clock)
    lock = _WatchedLock()
    monkeypatch.setattr(co, "_refresh_lock", lock)
    if case.startswith("disk full"):
        monkeypatch.setattr(co.os, "replace", lambda *_a: (_ for _ in ()).throw(OSError("disk full")))
    endpoint = _Endpoint(*answers)
    second: list = []
    other = threading.Thread(
        target=lambda: second.append(co.resolve_fresh_claude_access_token(urlopen=endpoint)), daemon=True)

    def answer(req, timeout=10):
        other.start()
        assert lock.waited_for.wait(10)
        if case in _MEANWHILE:
            _put(creds_file, _MEANWHILE[case][0])
        return endpoint(req, timeout)

    first = co.resolve_fresh_claude_access_token(urlopen=answer)
    other.join(10)
    assert [first, *second] == tokens
    assert endpoint.sent == [f"sk-ant-ort01-{name}" for name in sent]


# ── a refresh token is sent once ────────────────────────────────────


@pytest.mark.parametrize("refresh", [{}, {"refresh_token": "sk-ant-ort01-OLD"}], ids=["none", "the same"])
def test_a_refresh_token_that_was_not_replaced_is_sent_again(creds_file, clock, refresh):
    """It is still the good one, and the new access token is soon over."""
    _expired_file(creds_file, clock)
    endpoint = _Endpoint({"access_token": "sk-ant-oat01-SHORT", "expires_in": 200, **refresh}, _NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == "sk-ant-oat01-SHORT"
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert endpoint.sent == ["sk-ant-ort01-OLD", "sk-ant-ort01-OLD"]


_MAYBE_USED = {
    "timeout": TimeoutError("made up"),
    "wrapped timeout": urllib.error.URLError(TimeoutError("made up")),
    "dropped": ConnectionResetError("made up"),
    "400": _http(400),
    "401": _http(401),
    "500": _http(500),
    "no token": {"error": "made up"},
}
_NOT_USED = {
    "404": _http(404),
    "308": _http(308),
    "403": _http(403),
    "503": _http(503),
    "html": b"<!DOCTYPE html><title>made up</title>",
    "no such host": urllib.error.URLError(socket.gaierror(8, "made up")),
    "refused": urllib.error.URLError(ConnectionRefusedError(61, "made up")),
    "certificate": urllib.error.URLError(ssl.SSLCertVerificationError("made up")),
    "bare no such host": socket.gaierror(8, "made up"),
    "bare refused": ConnectionRefusedError(61, "made up"),
}


@pytest.mark.parametrize("failure", _MAYBE_USED)
def test_a_refresh_token_that_may_be_used_up_is_sent_once(creds_file, clock, failure):
    """One request, although one session start resolves twice. A minute later
    it may be tried again: a login that is still good is not given up."""
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(_MAYBE_USED[failure], _NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == ["sk-ant-ort01-OLD"]
    clock["now"] += 59
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert endpoint.sent == ["sk-ant-ort01-OLD"]

    clock["now"] += 2
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert endpoint.sent == ["sk-ant-ort01-OLD"] * 2
    assert json.loads(creds_file.read_text())["claudeAiOauth"]["refreshToken"] == _ROTATED_RT


def test_another_refresh_token_is_sent_at_once(creds_file, clock):
    """The minute is for the token that was sent, not for the next login."""
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(TimeoutError("made up"), _NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    _expired_file(creds_file, clock, refreshToken="sk-ant-ort01-NEXT")
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert endpoint.sent == ["sk-ant-ort01-OLD", "sk-ant-ort01-NEXT"]


@pytest.mark.parametrize("failure", _NOT_USED)
def test_the_second_endpoint_gets_a_token_the_first_did_not_take(creds_file, clock, failure):
    _expired_file(creds_file, clock)
    endpoint = _Endpoint(_NOT_USED[failure])
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert len(endpoint.sent) == 2
    # Neither took it, so the next resolve may try at once.
    endpoint = _Endpoint(_NOT_USED[failure], _NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert len(endpoint.sent) == 2


def test_a_refresh_token_that_was_not_replaced_is_sent_again_at_the_next_expiry(creds_file, clock):
    _expired_file(creds_file, clock)
    endpoint = _Endpoint({"access_token": _FRESH_AT, "expires_in": 28800}, _NEW_PAIR)
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    clock["now"] += 28800
    assert co.resolve_fresh_claude_access_token(urlopen=endpoint) == _FRESH_AT
    assert endpoint.sent == ["sk-ant-ort01-OLD"] * 2


@pytest.mark.parametrize("failure", [*_MAYBE_USED, *_NOT_USED])
def test_a_failed_refresh_does_not_log_a_token(creds_file, clock, caplog, failure):
    _expired_file(creds_file, clock)
    endpoint = _Endpoint({**_MAYBE_USED, **_NOT_USED}[failure])
    with caplog.at_level("DEBUG"):
        for _ in range(2):
            assert co.resolve_fresh_claude_access_token(urlopen=endpoint) is None
    assert caplog.records
    assert "sk-ant" not in caplog.text


def test_a_keychain_login_that_is_not_handed_over_is_not_logged(keychain, caplog):
    keychain(-10)
    with caplog.at_level("DEBUG"):
        assert co.resolve_fresh_claude_access_token(urlopen=_Endpoint(_NEW_PAIR)) is None
    assert caplog.records
    assert "sk-ant" not in caplog.text
