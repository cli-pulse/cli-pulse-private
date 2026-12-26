"""Tests for provider quota parsing and collection in system_collector.py."""
from __future__ import annotations
import os
import re
import subprocess
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo
from cli_pulse_helper import SUPPORTED_PROVIDERS
from system_collector import (
    _parse_claude_api_response, _parse_claude_usage_output, _infer_claude_plan,
    _extract_reset_time,
    _parse_gemini_quota_response, _load_gemini_project_id,
    _parse_codex_usage_response, collect_device_snapshot, collect_all,
    _detect_provider, _should_ignore_command, _deduplicate_sessions,
    CollectedSession, PROCESS_PATTERNS,
)


class TestInferClaudePlan(unittest.TestCase):
    def test_max_5x_tier(self):
        self.assertEqual(_infer_claude_plan("max_5x", ""), "Max 5x")

    def test_max_20x_tier(self):
        self.assertEqual(_infer_claude_plan("max_20x", ""), "Max 20x")

    def test_max_20x_space(self):
        self.assertEqual(_infer_claude_plan("max 20x", ""), "Max 20x")

    def test_max_generic(self):
        self.assertEqual(_infer_claude_plan("max", ""), "Max 5x")

    def test_max_case_insensitive(self):
        self.assertEqual(_infer_claude_plan("MAX_20X", ""), "Max 20x")

    def test_max_from_sub_type(self):
        self.assertEqual(_infer_claude_plan("", "max_20x"), "Max 20x")

    def test_ultra_tier(self):
        self.assertEqual(_infer_claude_plan("ultra", ""), "Ultra")

    def test_pro_tier(self):
        self.assertEqual(_infer_claude_plan("pro", ""), "Pro")

    def test_free_sub(self):
        self.assertEqual(_infer_claude_plan("", "free"), "Free")

    def test_sub_type_fallback(self):
        self.assertEqual(_infer_claude_plan("", "team"), "Team")

    def test_unknown(self):
        self.assertEqual(_infer_claude_plan("", ""), "Unknown")


class TestParseClaudeAPIResponse(unittest.TestCase):
    def test_full_response(self):
        data = {
            "five_hour": {"utilization": 45, "resets_at": "2026-04-02T22:00:00Z"},
            "seven_day": {"utilization": 60, "resets_at": "2026-04-09T00:00:00Z"},
            "seven_day_opus": {"utilization": 75, "resets_at": "2026-04-09T00:00:00Z"},
            "seven_day_sonnet": {"utilization": 20, "resets_at": "2026-04-09T00:00:00Z"},
        }
        result = _parse_claude_api_response(data, "Max")
        self.assertIsNotNone(result)
        self.assertEqual(len(result["tiers"]), 4)
        self.assertEqual(result["plan_type"], "Max")

        # 5h Window tier
        t0 = result["tiers"][0]
        self.assertEqual(t0["name"], "5h Window")
        self.assertEqual(t0["quota"], 100)
        self.assertEqual(t0["remaining"], 55)  # 100 - 45
        self.assertEqual(t0["reset_time"], "2026-04-02T22:00:00Z")

        # Weekly tier
        t1 = result["tiers"][1]
        self.assertEqual(t1["name"], "Weekly")
        self.assertEqual(t1["remaining"], 40)  # 100 - 60

        # Opus tier
        t2 = result["tiers"][2]
        self.assertEqual(t2["name"], "Opus (Weekly)")
        self.assertEqual(t2["remaining"], 25)  # 100 - 75

        # Sonnet tier
        t3 = result["tiers"][3]
        self.assertEqual(t3["name"], "Sonnet (Weekly)")
        self.assertEqual(t3["remaining"], 80)  # 100 - 20

        # Top-level quota/remaining from primary tier
        self.assertEqual(result["quota"], 100)
        self.assertEqual(result["remaining"], 55)

    def test_minimal_response(self):
        data = {"five_hour": {"utilization": 10, "resets_at": "2026-04-02T22:00:00Z"}}
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)
        self.assertEqual(len(result["tiers"]), 1)
        self.assertEqual(result["tiers"][0]["remaining"], 90)
        self.assertEqual(result["plan_type"], "Max")  # default

    def test_with_extra_usage(self):
        data = {
            "five_hour": {"utilization": 10, "resets_at": "2026-04-02T22:00:00Z"},
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 5000.0,
                "used_credits": 1234.56,
                "currency": "USD",
            },
        }
        result = _parse_claude_api_response(data, "Max")
        self.assertEqual(len(result["tiers"]), 2)
        extra = result["tiers"][1]
        self.assertEqual(extra["name"], "Extra Usage")
        self.assertEqual(extra["quota"], 500_000_000)  # 5000 * 100000
        expected_remaining = int(max(0, 5000.0 - 1234.56) * 100_000)
        self.assertEqual(extra["remaining"], expected_remaining)

    def test_empty_response(self):
        self.assertIsNone(_parse_claude_api_response({}))

    def test_disabled_extra_usage(self):
        data = {
            "five_hour": {"utilization": 5, "resets_at": "2026-04-02T22:00:00Z"},
            "extra_usage": {"is_enabled": False, "monthly_limit": 0, "used_credits": 0},
        }
        result = _parse_claude_api_response(data)
        self.assertEqual(len(result["tiers"]), 1, "Disabled extra_usage should not produce a tier")

    def test_designs_and_daily_routines_from_api_response(self):
        data = {
            "five_hour": {"utilization": 22, "resets_at": "2026-05-05T08:00:00Z"},
            "seven_day": {"utilization": 18, "resets_at": "2026-05-05T12:00:01Z"},
            "seven_day_sonnet": {"utilization": 2, "resets_at": "2026-05-05T12:00:00Z"},
            "iguana_necktie": {"utilization": 25.0, "resets_at": "2026-05-05T12:00:01Z"},
            "seven_day_omelette": {"utilization": 5.0, "resets_at": None},
        }
        result = _parse_claude_api_response(data, "Max")
        self.assertIsNotNone(result)

        names = [t["name"] for t in result["tiers"]]
        self.assertEqual(
            names,
            ["5h Window", "Weekly", "Sonnet (Weekly)", "Designs", "Daily Routines"],
        )

        by_name = {t["name"]: t for t in result["tiers"]}
        self.assertEqual(by_name["Designs"]["remaining"], 75)
        self.assertEqual(by_name["Designs"]["reset_time"], "2026-05-05T12:00:01Z")
        self.assertEqual(by_name["Daily Routines"]["remaining"], 95)
        self.assertIsNone(by_name["Daily Routines"]["reset_time"])

    def test_designs_null_window_means_unused_bucket(self):
        # Mirrors the real scrubbed API payload where the launch windows are
        # present but null for accounts that haven't used the feature yet.
        data = {
            "five_hour": {"utilization": 0.0, "resets_at": None},
            "seven_day": {"utilization": 18.0, "resets_at": "2026-05-05T12:00:01Z"},
            "iguana_necktie": None,
            "seven_day_omelette": {"utilization": 0.0, "resets_at": None},
        }
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)

        by_name = {t["name"]: t for t in result["tiers"]}
        self.assertIn("Designs", by_name)
        self.assertEqual(by_name["Designs"]["quota"], 100)
        self.assertEqual(by_name["Designs"]["remaining"], 100)
        self.assertIsNone(by_name["Designs"]["reset_time"])

    def test_daily_routines_zero_utilization_means_full_remaining(self):
        data = {
            "five_hour": {"utilization": 10, "resets_at": "2026-05-05T08:00:00Z"},
            "seven_day_omelette": {"utilization": 0.0, "resets_at": None},
        }
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)

        by_name = {t["name"]: t for t in result["tiers"]}
        self.assertIn("Daily Routines", by_name)
        self.assertEqual(by_name["Daily Routines"]["quota"], 100)
        self.assertEqual(by_name["Daily Routines"]["remaining"], 100)
        self.assertIsNone(by_name["Daily Routines"]["reset_time"])

    def test_existing_opus_null_still_skipped(self):
        # Regression guard: the new launch-window null semantics must NOT
        # leak back to the original optional model windows. A null Opus
        # window is still "feature absent for this account", not
        # "enabled-but-unused".
        data = {
            "five_hour": {"utilization": 5, "resets_at": "2026-05-05T08:00:00Z"},
            "seven_day_opus": None,
        }
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)
        names = [t["name"] for t in result["tiers"]]
        self.assertNotIn("Opus (Weekly)", names)

    def test_designs_absent_key_skipped(self):
        # Symmetry check: if the API hasn't started returning the new keys
        # at all yet, we must not synthesize a phantom "Designs" row.
        data = {"five_hour": {"utilization": 10, "resets_at": None}}
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)
        names = [t["name"] for t in result["tiers"]]
        self.assertNotIn("Designs", names)
        self.assertNotIn("Daily Routines", names)

    def test_designs_malformed_utilization_falls_back_to_zero(self):
        # Don't crash on a string utilization value — surface a Designs
        # row with remaining=100 (treated as 0% used) for that one window.
        data = {
            "five_hour": {"utilization": 5, "resets_at": None},
            "iguana_necktie": {"utilization": "garbage", "resets_at": None},
        }
        result = _parse_claude_api_response(data)
        self.assertIsNotNone(result)
        by_name = {t["name"]: t for t in result["tiers"]}
        self.assertEqual(by_name["Designs"]["remaining"], 100)


class TestParseClaudeUsageOutput(unittest.TestCase):
    def test_standard_cli_output(self):
        output = """Settings: Usage

Current session
42% left
Resets in 2 hours

Current week (all models)
75% left
Resets Monday 12:00 AM

Current week (Opus)
60% left
Resets Monday 12:00 AM
"""
        result = _parse_claude_usage_output(output)
        self.assertIsNotNone(result)
        # 42% left → 58% used → remaining=42
        self.assertEqual(result["tiers"][0]["name"], "5h Window")
        self.assertEqual(result["tiers"][0]["remaining"], 42)
        # 75% left → 25% used → remaining=75
        self.assertEqual(result["tiers"][1]["name"], "Weekly")
        self.assertEqual(result["tiers"][1]["remaining"], 75)
        # Opus 60% left → 40% used → remaining=60
        self.assertEqual(result["tiers"][2]["name"], "Opus (Weekly)")
        self.assertEqual(result["tiers"][2]["remaining"], 60)

    def test_no_usage_data(self):
        self.assertIsNone(_parse_claude_usage_output("Loading...\nPlease wait"))

    def test_used_semantics(self):
        output = """Current session
58% used

Current week (all models)
25% used
"""
        result = _parse_claude_usage_output(output)
        self.assertIsNotNone(result)
        # 58% used → remaining=42
        self.assertEqual(result["tiers"][0]["remaining"], 42)
        # 25% used → remaining=75
        self.assertEqual(result["tiers"][1]["remaining"], 75)


    def test_only_the_two_plan_limits_carry_a_length(self):
        result = _parse_claude_usage_output("""Current session
58% used

Current week (all models)
25% used

Current week (Opus)
10% used

Current week (Sonnet only)
5% used
""")
        self.assertEqual(
            {t["name"]: t.get("windowMinutes") for t in result["tiers"]},
            {"5h Window": 300, "Weekly": 10080, "Opus (Weekly)": None, "Sonnet (Weekly)": None})
        api = _parse_claude_api_response({
            "five_hour": {"utilization": 45}, "seven_day": {"utilization": 60},
            "seven_day_opus": {"utilization": 75}, "seven_day_sonnet": {"utilization": 20},
            "iguana_necktie": None, "seven_day_omelette": None,
            "extra_usage": {"is_enabled": True, "monthly_limit": 10, "used_credits": 1},
        })
        self.assertEqual(
            {t["name"]: t["windowMinutes"] for t in api["tiers"] if "windowMinutes" in t},
            {"5h Window": 300, "Weekly": 10080})
        self.assertEqual(len(api["tiers"]), 7)


SESSION, WEEK = timedelta(hours=5), timedelta(days=7)


class TestExtractResetTime(unittest.TestCase):
    def _reads(self, cases, now: str):
        for line, window, reset in cases:
            with self.subTest(line):
                self.assertEqual(
                    _extract_reset_time(
                        line, window, now=datetime.fromisoformat(now), zone=ZoneInfo("Europe/Berlin")),
                    reset)

    def test_a_reset_line_of_the_usage_screen_becomes_a_timestamp(self):
        """The table of the app's own reader, so that both send the same
        (ClaudeStrategyTests.testAResetLineOfTheUsageScreenBecomesATimestamp)."""
        self._reads([
            ("Resets Dec 29 at 9pm (Asia/Tokyo) · day 3 of 7", WEEK, "2026-12-29T12:00:00+00:00"),
            ("Resets Dec 29, 9pm (Asia/Tokyo)", WEEK, "2026-12-29T12:00:00+00:00"),
            ("ResetsDec29at9pm(Asia/Tokyo)", WEEK, "2026-12-29T12:00:00+00:00"),
            ("Resets Jan 1 at 8:59am (Asia/Tokyo)", WEEK, "2026-12-31T23:59:00+00:00"),
            ("Resets Jan 1, 2027 at 9am (Asia/Tokyo)", WEEK, "2027-01-01T00:00:00+00:00"),
            ("Resets 1am (America/New_York)", SESSION, "2026-12-25T06:00:00+00:00"),
            ("Resets 12am (Asia/Tokyo)", WEEK, "2026-12-25T15:00:00+00:00"),
            ("42% used · Resets 2:30pm (Asia/Tokyo)", SESSION, "2026-12-25T05:30:00+00:00"),
            ("Resets 5:45pm (Asia/Tokyo)", SESSION, "2026-12-25T08:45:00+00:00"),
            # Without a zone it knows, the Mac's own (04:45 in Berlin).
            ("Resets 9am", SESSION, "2026-12-25T08:00:00+00:00"),
            ("Resets 9am (Nowhere/Land)", SESSION, "2026-12-25T08:00:00+00:00"),
            # It has passed: not tomorrow's, nor next year's.
            ("Resets 12:44pm (Asia/Tokyo)", SESSION, None),
            ("Resets 12pm (Asia/Tokyo)", SESSION, None),
            ("Resets Dec 25 at 12:44pm (Asia/Tokyo)", WEEK, None),
            # Further away than the limit is long.
            ("Resets 6:30pm (Asia/Tokyo)", SESSION, None),
            ("Resets Mar 3 at 9pm (Asia/Tokyo)", WEEK, None),
            ("Resets Dec 29 at 13pm (Asia/Tokyo)", WEEK, None),
            ("Resets Foo 29 at 9pm (Asia/Tokyo)", WEEK, None),
            ("Resets Monday 12:00 AM", WEEK, None),
            ("Resets in 2 hours", SESSION, None),
            ("run /limit-reset at a limit to use it", SESSION, None),
        ], now="2026-12-25T03:45:00+00:00")  # 12:45 in Tokyo

    def test_what_the_app_reader_has_no_case_for(self):
        self._reads([
            # Was read as 45 hours.
            ("resets in 45m", SESSION, None),
            ("Resets 5:45\u202fpm (Asia/Tokyo)", SESSION, "2026-12-25T08:45:00+00:00"),
            ("Resets 5:75pm (Asia/Tokyo)", SESSION, None),
            ("Resets Feb 30 at 9am (Asia/Tokyo)", WEEK, None),
            ("Resets Dec 29, 9999 at 9pm (Asia/Tokyo)", WEEK, None),
            ("Resets Dec 29, 2025 at 9pm (Asia/Tokyo)", WEEK, None),
            # Not a zone but a path, or a folder of zones: the Mac's own.
            ("Resets 9am (../../etc/passwd)", SESSION, "2026-12-25T08:00:00+00:00"),
            ("Resets 9am (/etc/passwd)", SESSION, "2026-12-25T08:00:00+00:00"),
            ("Resets 9am (America)", SESSION, "2026-12-25T08:00:00+00:00"),
        ], now="2026-12-25T03:45:00+00:00")
        # Within ten minutes of the limit's length is still this one's.
        self._reads([
            ("Resets 5:55pm (Asia/Tokyo)", SESSION, "2026-12-25T08:55:00+00:00"),
            ("Resets 5:56pm (Asia/Tokyo)", SESSION, None),
        ], now="2026-12-25T03:45:00+00:00")

    def test_a_leap_day_is_looked_for_in_the_right_year(self):
        line = "Resets Feb 29 at 9am (Asia/Tokyo)"
        self._reads([(line, WEEK, "2028-02-29T00:00:00+00:00")], now="2028-02-25T03:45:00+00:00")
        self._reads([(line, WEEK, None)], now="2026-02-25T03:45:00+00:00")

    def test_daylight_saving(self):
        line = "Resets 1:30am (America/New_York)"
        # That night New York has 1:30 twice: at 05:30 and at 06:30 UTC.
        self._reads([(line, SESSION, "2026-11-01T05:30:00+00:00")], now="2026-11-01T04:00:00+00:00")
        self._reads([(line, SESSION, "2026-11-01T06:30:00+00:00")], now="2026-11-01T05:45:00+00:00")
        # The clocks go forward between now and then: 9am is 13:00 UTC, not 14:00.
        self._reads([("Resets 9am (America/New_York)", WEEK, "2026-03-08T13:00:00+00:00")],
                    now="2026-03-08T04:00:00+00:00")

    def test_without_a_zone_argument_it_is_the_macs_own(self):
        code = (
            "import datetime as d, system_collector as s; "
            "print(s._extract_reset_time('Resets 9am', d.timedelta(hours=5), "
            "now=d.datetime(2026, 12, 25, 3, 45, tzinfo=d.timezone.utc)))"
        )
        self.assertEqual(self._python(code, TZ="Europe/Berlin"), "2026-12-25T08:00:00+00:00")

    def test_zones_are_found_where_macos_keeps_them(self):
        """The packaged helper's Python looks in a folder of the Mac that built
        it. The path is checked, not a zone: there, and wherever Python's
        `tzdata` is installed, every zone is found without it."""
        paths = self._python("import system_collector, zoneinfo; print(zoneinfo.TZPATH)",
                             PYTHONTZPATH="/nonexistent")
        self.assertIn("'/nonexistent'", paths)
        self.assertIn("'/usr/share/zoneinfo'", paths)

    def _python(self, code: str, **env: str) -> str:
        return subprocess.run(
            [sys.executable, "-c", code], cwd=Path(__file__).resolve().parent,
            env={**os.environ, **env}, capture_output=True, text=True, check=True, timeout=60,
        ).stdout.strip()


class TestParseGeminiQuotaResponse(unittest.TestCase):
    def test_prefers_pro_order_and_primary(self):
        data = {
            "buckets": [
                {"modelId": "gemini-2.5-flash", "remainingFraction": 1.0, "resetTime": "2026-04-03T09:08:42Z", "tokenType": "REQUESTS"},
                {"modelId": "gemini-2.5-flash-lite", "remainingFraction": 1.0, "resetTime": "2026-04-03T09:08:42Z", "tokenType": "REQUESTS"},
                {"modelId": "gemini-2.5-pro", "remainingFraction": 0.81, "resetTime": "2026-04-03T04:39:00Z", "tokenType": "REQUESTS"},
            ]
        }
        result = _parse_gemini_quota_response(data)
        self.assertIsNotNone(result)
        self.assertEqual([tier["name"] for tier in result["tiers"]], ["Pro", "Flash", "Flash Lite"])
        self.assertEqual(result["remaining"], 81)
        self.assertEqual(result["reset_time"], "2026-04-03T04:39:00Z")


class TestGeminiLoadCodeAssist(unittest.TestCase):
    def test_load_project_id_from_string(self):
        import system_collector as sc
        original = sc.urllib.request.urlopen
        class Resp:
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def read(self): return b'{"cloudaicompanionProject":"centering-invention-98n20"}'
        try:
            sc.urllib.request.urlopen = lambda *args, **kwargs: Resp()
            self.assertEqual(_load_gemini_project_id("token"), "centering-invention-98n20")
        finally:
            sc.urllib.request.urlopen = original


class TestParseCodexUsageResponse(unittest.TestCase):
    def test_full_response(self):
        data = {
            "plan_type": "plus",
            "rate_limit": {
                "primary_window": {
                    "used_percent": 23,
                    "reset_after_seconds": 2391,
                    "reset_at": 1775054266,
                },
                "secondary_window": {
                    "used_percent": 10,
                    "reset_after_seconds": 100000,
                    "reset_at": 1775200000,
                },
            },
        }
        result = _parse_codex_usage_response(data)
        self.assertIsNotNone(result)
        self.assertEqual(result["plan_type"], "Plus")
        self.assertEqual(len(result["tiers"]), 2)
        self.assertEqual(result["tiers"][0]["name"], "Session")
        self.assertEqual(result["tiers"][0]["remaining"], 77)
        self.assertEqual(result["tiers"][1]["name"], "Weekly")
        self.assertEqual(result["tiers"][1]["remaining"], 90)

    def test_primary_only(self):
        data = {
            "plan_type": "pro",
            "rate_limit": {
                "primary_window": {"used_percent": 50, "reset_at": 1775054266},
            },
        }
        result = _parse_codex_usage_response(data)
        self.assertIsNotNone(result)
        self.assertEqual(result["remaining"], 50)
        self.assertEqual(len(result["tiers"]), 1)

    def test_windows_carry_length_and_role(self):
        # The keys the app's TierDTO reads from provider_quotas.tiers. The app
        # needs both to place the 5-hour pace marker and to know which window
        # binds; the helper shares the row with the app's own upload, so if
        # this writer drops them the row loses them whenever it writes last.
        data = {
            "rate_limit": {
                "primary_window": {"used_percent": 40, "reset_at": 1775054266,
                                   "limit_window_seconds": 18000},
                "secondary_window": {"used_percent": 100, "reset_at": 1775200000,
                                     "limit_window_seconds": 604800},
            },
        }
        tiers = _parse_codex_usage_response(data)["tiers"]
        self.assertEqual(
            [(t["name"], t["windowMinutes"], t["role"]) for t in tiers],
            [("Session", 300, "primary"), ("Weekly", 10080, "secondary")],
        )

    def test_lone_weekly_window_in_primary_slot_is_weekly(self):
        # A weekly-only account gets its one window in primary_window. It used
        # to be stored as "Session", and so read as a 5-hour window.
        data = {
            "rate_limit": {
                "primary_window": {"used_percent": 70, "reset_at": 1775200000,
                                   "limit_window_seconds": 604800},
            },
        }
        result = _parse_codex_usage_response(data)
        self.assertEqual(len(result["tiers"]), 1)
        tier = result["tiers"][0]
        self.assertEqual((tier["name"], tier["windowMinutes"], tier["role"]),
                         ("Weekly", 10080, "secondary"))
        self.assertEqual(result["remaining"], 30)

    def test_reversed_slots_are_put_back_by_length(self):
        data = {
            "rate_limit": {
                "primary_window": {"used_percent": 43, "limit_window_seconds": 604800},
                "secondary_window": {"used_percent": 17, "limit_window_seconds": 18000},
            },
        }
        result = _parse_codex_usage_response(data)
        self.assertEqual([t["name"] for t in result["tiers"]], ["Session", "Weekly"])
        self.assertEqual([t["remaining"] for t in result["tiers"]], [83, 57])
        self.assertEqual(result["remaining"], 83, "headline is the session window")

    def test_unknown_length_keeps_slot_and_omits_minutes(self):
        data = {
            "rate_limit": {
                "primary_window": {"used_percent": 10},
                "secondary_window": {"used_percent": 20},
            },
        }
        tiers = _parse_codex_usage_response(data)["tiers"]
        self.assertEqual([(t["name"], t["role"]) for t in tiers],
                         [("Session", "primary"), ("Weekly", "secondary")])
        self.assertTrue(all("windowMinutes" not in t for t in tiers))

    @staticmethod
    def _codex_windows(*lengths_seconds):
        slots = ("primary_window", "secondary_window")
        return {
            "rate_limit": {
                slot: {"used_percent": 10, "limit_window_seconds": seconds}
                for slot, seconds in zip(slots, lengths_seconds)
            },
        }

    def test_windows_are_named_by_length_like_the_app(self):
        # The app's collector names a window by its length; this writer shares
        # the row with it, so a lane name here would flip the bar's label
        # (Monthly <-> Weekly) with whichever wrote last.
        cases = [
            ((18000, 2592000), [("Session", 300), ("Monthly", 43200)]),
            ((86400,), [("Daily", 1440)]),
            ((2592000,), [("Monthly", 43200)]),
            ((32400,), [("Window", 540)]),
            ((18000, 32400), [("Session", 300), ("Window", 540)]),
        ]
        for lengths, expected in cases:
            tiers = _parse_codex_usage_response(self._codex_windows(*lengths))["tiers"]
            self.assertEqual([(t["name"], t["windowMinutes"]) for t in tiers], expected, lengths)

    def test_two_windows_never_share_a_name(self):
        # The app keys a card's bars by name; two bars under one name cannot
        # be told apart either.
        cases = [
            ((604800, 604800), ["Weekly", "Window"]),
            ((18000, 18000), ["Session", "Window"]),
            ((32400, 43200), ["Window", "Weekly"]),
        ]
        for lengths, expected in cases:
            tiers = _parse_codex_usage_response(self._codex_windows(*lengths))["tiers"]
            self.assertEqual([t["name"] for t in tiers], expected, lengths)

    def test_empty_rate_limit(self):
        self.assertIsNone(_parse_codex_usage_response({"plan_type": "free", "rate_limit": {}}))

    def test_no_rate_limit(self):
        self.assertIsNone(_parse_codex_usage_response({}))


class TestCollectDeviceSnapshot(unittest.TestCase):
    def test_returns_valid_snapshot(self):
        snapshot = collect_device_snapshot()
        self.assertGreaterEqual(snapshot.cpu_usage, 0)
        self.assertLessEqual(snapshot.cpu_usage, 100)
        self.assertGreaterEqual(snapshot.memory_usage, 0)
        self.assertLessEqual(snapshot.memory_usage, 100)


class TestCollectAll(unittest.TestCase):
    def test_returns_result_with_no_crash(self):
        result = collect_all()
        self.assertIsNotNone(result.device)
        self.assertIsInstance(result.sessions, list)
        self.assertIsInstance(result.alerts, list)
        self.assertIsInstance(result.provider_remaining, dict)
        self.assertIsInstance(result.collection_errors, list)


class TestDetectProviderClassification(unittest.TestCase):
    """Pin the executable-token-only matching that
    `_detect_provider` does, so plugin / arg paths can't influence
    provider classification.

    The shapes here come from Jason's actual `ps -axo command` output
    on a Mac running Claude Code 2.x — verbatim except for trimming
    repeated arg whitespace for readability.
    """

    # Scenario 1: Claude Code 2.x process whose argv contains an
    # `openai-codex` plugin path. Pre-fix this matched Codex first
    # (Codex's `\bcodex\b` pattern is checked before Claude's, and
    # the substring search ran over the whole command string).
    CLAUDE_CODE_2X_WITH_CODEX_PLUGIN = (
        "/Users/jason/Library/Application Support/Claude/claude-code/2.1.121/claude.app/Contents/MacOS/claude "
        "--output-format stream-json --verbose --input-format stream-json "
        "--plugin-dir /Users/jason/.claude/plugins/cache/openai-codex/codex/1.0.1 "
        "--model claude-opus-4-7"
    )

    # Scenario 2: /Applications/Claude.app's pre-launch wrapper.
    # Has the actual claude CLI as its first argv. The wrapper
    # process should be IGNORED by `_should_ignore_command`, so the
    # row never reaches `_detect_provider` in production.
    DISCLAIMER_WRAPPER = (
        "/Applications/Claude.app/Contents/Helpers/disclaimer "
        "/Users/jason/Library/Application Support/Claude/claude-code/2.1.121/claude.app/Contents/MacOS/claude "
        "--output-format stream-json --plugin-dir /Users/jason/.claude/plugins/..."
    )

    # Scenario 3: real Codex CLI invocations.
    REAL_CODEX_BREW = "/usr/local/bin/codex --some-flag"
    REAL_CODEX_BARE = "codex"

    def test_claude_code_2x_with_codex_plugin_classifies_as_claude(self):
        match = _detect_provider(self.CLAUDE_CODE_2X_WITH_CODEX_PLUGIN)
        self.assertIsNotNone(match)
        provider, confidence = match
        self.assertEqual(provider, "Claude")
        self.assertEqual(confidence, "high")

    def test_disclaimer_wrapper_is_ignored(self):
        # The dedicated guard: even before reaching _detect_provider,
        # the wrapper is filtered out as noise. This prevents it from
        # winning the dedup primary slot and surfacing a name that
        # the macOS Sessions panel then hides as artifact.
        self.assertTrue(_should_ignore_command(self.DISCLAIMER_WRAPPER))

    def test_codex_computer_use_app_is_ignored(self):
        # Codex Computer Use.app is a long-running MCP server, not a
        # user CLI session. Pre-fix it surfaced as a green "running"
        # Codex row in the Sessions panel.
        commands = [
            "/Users/jason/.codex/installations/Codex Computer Use.app/Contents/MacOS/SkyComputerUseClient",
            "./Codex Computer Use.app/Contents/SharedSupport/...",
            "/Applications/Codex.app/Contents/Resources/.../Codex Computer Use.app/...",
        ]
        for cmd in commands:
            self.assertTrue(
                _should_ignore_command(cmd),
                f"must drop Codex Computer Use support process: {cmd}",
            )

    def test_app_server_broker_is_ignored(self):
        # Codex app-server runs as node-based broker / launcher.
        # Both are infrastructure, not user sessions.
        commands = [
            "/opt/homebrew/Cellar/node/25.9.0_2/bin/node /Applications/Codex.app/Contents/Resources/app-server-broker.mjs --some-flag",
            "node /path/to/app-server-launcher.mjs",
        ]
        for cmd in commands:
            self.assertTrue(
                _should_ignore_command(cmd),
                f"must drop Codex app-server: {cmd}",
            )

    def test_real_codex_cli_still_surfaces(self):
        # Defensive: don't over-filter the user's actual codex CLI.
        for cmd in ["codex", "/usr/local/bin/codex --some-flag", "/Users/jason/.local/bin/codex"]:
            self.assertFalse(
                _should_ignore_command(cmd),
                f"must NOT drop real codex CLI: {cmd}",
            )

    def test_disclaimer_wrapper_classification_when_not_ignored_is_still_claude(self):
        # Defensive: even if the ignore guard ever regresses, the
        # executable-only matcher must NOT classify the disclaimer
        # path as Codex (its argv contains openai-codex paths).
        match = _detect_provider(self.DISCLAIMER_WRAPPER)
        self.assertIsNotNone(match)
        provider, _confidence = match
        self.assertEqual(provider, "Claude")

    def test_real_codex_brew_path_classifies_as_codex(self):
        match = _detect_provider(self.REAL_CODEX_BREW)
        self.assertIsNotNone(match)
        provider, _confidence = match
        self.assertEqual(provider, "Codex")

    def test_real_codex_bare_command_classifies_as_codex(self):
        match = _detect_provider(self.REAL_CODEX_BARE)
        self.assertIsNotNone(match)
        provider, _confidence = match
        self.assertEqual(provider, "Codex")

    def test_empty_command_returns_none(self):
        self.assertIsNone(_detect_provider(""))
        self.assertIsNone(_detect_provider("   "))

    def test_args_only_codex_substring_does_not_classify_as_codex(self):
        # A node process whose argv mentions codex (e.g. running a
        # Codex unit test). Pre-fix would classify as Codex; post-fix
        # the executable token is `node` so no provider matches.
        match = _detect_provider("node --no-warnings /opt/codex/cli.js")
        # Note: this row is also caught by IGNORED_COMMAND_PATTERNS
        # (`node ` prefix + ` --no-warnings`), so in production it
        # wouldn't even reach detect_provider. We assert detection
        # alone here so a future ignore-pattern tweak doesn't silently
        # reintroduce the classification false positive.
        self.assertIsNone(match)


class TestSessionDedupClaudeCode2x(unittest.TestCase):
    """Mixed-input dedup must produce a clean Claude row even when the
    process tree includes the disclaimer wrapper alongside the real
    Claude Code child.
    """

    def _make(self, *, pid: str, name: str, provider: str, confidence: str,
              project: str = "Documents-cli-pulse",
              cpu_usage: float = 1.0) -> CollectedSession:
        ts = datetime.now(timezone.utc).isoformat()
        return CollectedSession(
            session_id=f"proc-{pid}",
            name=name,
            provider=provider,
            project=project,
            status="Running",
            total_usage=1000,
            requests=1,
            error_count=0,
            started_at=ts,
            last_active_at=ts,
            exact_cost=None,
            cpu_usage=cpu_usage,
            command="",
            collection_confidence=confidence,
            project_hash=None,
            project_root=None,
            _child_pids=[pid],
        )

    def test_dedup_picks_claude_child_not_disclaimer(self):
        # In production, the disclaimer row would be filtered before
        # entering dedup (test_disclaimer_wrapper_is_ignored above).
        # This test simulates a regression where it slipped through:
        # dedup must STILL produce a clean Claude row in that case.
        # The actual Claude child (high-conf, real binary path) wins
        # over the disclaimer wrapper because we deliberately give the
        # wrapper a lower-confidence label downstream of any helper-
        # side regressions.
        disclaimer = self._make(
            pid="6167",
            name="/Applications/Claude.app/Contents/Helpers/disclaim...",
            provider="Claude",
            confidence="medium",  # if the ignore guard ever lets this through, it should rank below the real child
        )
        real_child = self._make(
            pid="6168",
            name="/Users/jason/Library/Application Support/Cl...",
            provider="Claude",
            confidence="high",
        )
        merged = _deduplicate_sessions([disclaimer, real_child])
        self.assertEqual(len(merged), 1, "Same provider+project must dedup to one row")
        self.assertTrue(
            "/Library/" in merged[0].name or merged[0].name.startswith("/Users/"),
            f"Primary should be the real child, got name={merged[0].name}",
        )

    def test_dedup_keeps_codex_separate_from_claude(self):
        codex = self._make(
            pid="9001",
            name="/usr/local/bin/codex",
            provider="Codex",
            confidence="high",
            project="Documents-cli-pulse",
        )
        claude = self._make(
            pid="9002",
            name="/Users/jason/Library/.../claude",
            provider="Claude",
            confidence="high",
            project="Documents-cli-pulse",
        )
        merged = _deduplicate_sessions([codex, claude])
        # Different providers → both survive even with same project.
        providers = sorted(s.provider for s in merged)
        self.assertEqual(providers, ["Claude", "Codex"])



REPO_ROOT = Path(__file__).resolve().parent.parent
SESSION_DETECTOR_SOURCE = (
    REPO_ROOT / "HelperSwift" / "Sources" / "HelperKit" / "SystemCollection"
    / "SessionDetector.swift"
)
LOCAL_SCANNER_SOURCE = (
    REPO_ROOT / "CLI Pulse Bar" / "CLIPulseCore" / "Sources" / "CLIPulseCore"
    / "LocalScanner.swift"
)
# Providers the app retired in 1.57 (ProviderRoster.swift). No process may be
# labelled with one: the app no longer shows them.
RETIRED_PROVIDERS = {"Kimi K2", "Crof", "CrossModel"}
KIMI_K2_PATTERN = r"\bkimi[\s_-]*k2\b"
KIMI_PATTERN = r"\bkimi\b"


def _swift_pattern_table(source: Path, name: str) -> list[tuple[str, str, str]]:
    """The rows of the Swift array `name` in `source`, as (provider, pattern,
    confidence). Rows are written `("Provider", #"regex"#, "confidence"),`;
    commented-out rows are skipped."""
    text = source.read_text(encoding="utf-8")
    start = text.index(f"static let {name}")
    body = text[start:text.index("\n    ]", start)]
    rows = []
    for line in body.splitlines():
        if line.strip().startswith("//"):
            continue
        match = re.search(r'\("([^"]+)",\s*#"(.*?)"#,\s*"(high|medium|low)"\)', line)
        if match:
            rows.append((match.group(1), match.group(2), match.group(3)))
    return rows


class TestKimiK2ProcessIsKimi(unittest.TestCase):
    """1.57: Kimi K2 is Moonshot's model, so a process that names it is Kimi,
    in every spelling (the app's retired "Kimi K2" provider was a relay)."""

    def test_every_spelling_of_kimi_k2_is_kimi(self):
        for name in ("kimi k2", "kimi-k2", "kimi_k2", "kimik2", "Kimi-K2"):
            with self.subTest(name=name):
                self.assertEqual(
                    _detect_provider(f"/opt/homebrew/bin/{name} --model x"),
                    ("Kimi", "high"),
                )

    def test_bare_kimi_is_still_kimi(self):
        self.assertEqual(_detect_provider("/usr/local/bin/kimi"), ("Kimi", "medium"))

    def test_every_provider_a_process_can_be_is_uploaded(self):
        # cli_pulse_helper drops a session whose provider is not supported.
        named = {provider for provider, _, _ in PROCESS_PATTERNS}
        self.assertEqual(named - SUPPORTED_PROVIDERS, set())
        self.assertEqual(SUPPORTED_PROVIDERS & RETIRED_PROVIDERS, set())


class TestProcessPatternTables(unittest.TestCase):
    """The same `ps` row must get the same provider from the Companion, the
    Swift helper port and the app's own scan."""

    def test_matches_session_detector_row_for_row(self):
        swift = _swift_pattern_table(SESSION_DETECTOR_SOURCE, "providerPatterns")
        self.assertGreater(len(swift), 20, f"read {len(swift)} rows from {SESSION_DETECTOR_SOURCE}")
        self.assertEqual(swift, list(PROCESS_PATTERNS))

    def test_no_table_labels_a_process_with_a_retired_provider(self):
        tables = {
            "system_collector.py": list(PROCESS_PATTERNS),
            "SessionDetector.swift": _swift_pattern_table(SESSION_DETECTOR_SOURCE, "providerPatterns"),
            "LocalScanner.swift": _swift_pattern_table(LOCAL_SCANNER_SOURCE, "processPatterns"),
        }
        for table, rows in tables.items():
            with self.subTest(table=table):
                self.assertGreater(len(rows), 20, f"read {len(rows)} rows")
                self.assertEqual({p for p, _, _ in rows} & RETIRED_PROVIDERS, set())
                patterns = [pattern for _, pattern, _ in rows]
                self.assertIn(KIMI_K2_PATTERN, patterns)
                k2 = patterns.index(KIMI_K2_PATTERN)
                self.assertEqual(rows[k2][0], "Kimi")
                # First match wins: the Kimi K2 row must come before bare kimi.
                self.assertLess(k2, patterns.index(KIMI_PATTERN))


if __name__ == "__main__":
    unittest.main()
