#if os(macOS)
import XCTest
@testable import CLIPulseCore

final class ClaudeStrategyTests: XCTestCase {

    // MARK: - ClaudeSnapshot → CollectorResult

    func testResultBuilderFullSnapshot() {
        let snapshot = ClaudeSnapshot(
            sessionUsed: 45, weeklyUsed: 60, opusUsed: 75, sonnetUsed: 55,
            sessionReset: "2026-04-02T22:00:00Z", weeklyReset: "2026-04-09T00:00:00Z",
            rateLimitTier: "pro", sourceLabel: "oauth"
        )
        let result = ClaudeResultBuilder.build(from: snapshot)
        XCTAssertEqual(result.usage.provider, "Claude")
        XCTAssertEqual(result.usage.quota, 100)
        XCTAssertEqual(result.usage.remaining, 55) // 100 - 45
        XCTAssertEqual(result.usage.plan_type, "Pro")
        XCTAssertEqual(result.usage.tiers.count, 3) // 5h + weekly + sonnet only
        XCTAssertEqual(result.usage.tiers[0].name, "5h Window")
        XCTAssertEqual(result.usage.tiers[0].remaining, 55)
        XCTAssertEqual(result.usage.tiers[1].name, "Weekly")
        XCTAssertEqual(result.usage.tiers[1].remaining, 40)
        XCTAssertEqual(result.usage.tiers[2].name, "Sonnet only")
        XCTAssertEqual(result.usage.tiers[2].remaining, 45)
        XCTAssertEqual(result.dataKind, .quota)
    }

    // Daily Routines appends after the existing Sonnet/Opus row in the order
    // [5h, Weekly, Sonnet only, Daily Routines]. 1.59 dropped the Designs
    // row. One per-model bar from the flat keys: "Sonnet only", or "Opus
    // only" when only Opus carried a value (`ClaudePlanWindowsTests`).
    func testResultBuilderAppendsDailyRoutines() {
        let snapshot = ClaudeSnapshot(
            sessionUsed: 22,
            weeklyUsed: 18,
            sonnetUsed: 2,
            dailyRoutinesUsed: 5,
            sessionReset: "2026-05-05T08:00:00Z",
            weeklyReset: "2026-05-05T12:00:01Z",
            dailyRoutinesReset: nil,
            rateLimitTier: "max_20x",
            sourceLabel: "oauth"
        )
        let result = ClaudeResultBuilder.build(from: snapshot)
        XCTAssertEqual(result.usage.tiers.map(\.name),
                       ["5h Window", "Weekly", "Sonnet only", "Daily Routines"])
        let byName = Dictionary(uniqueKeysWithValues: result.usage.tiers.map { ($0.name, $0) })
        XCTAssertEqual(byName["Daily Routines"]?.remaining, 95)
        XCTAssertNil(byName["Daily Routines"]?.reset_time)
    }

    // Regression guard: snapshots WITHOUT the new launch-window fields
    // must still produce exactly the legacy three-row layout. Locks the
    // additive contract so old helper builds keep rendering unchanged.
    func testResultBuilderLegacySnapshotKeepsThreeRows() {
        let snapshot = ClaudeSnapshot(
            sessionUsed: 45, weeklyUsed: 60, sonnetUsed: 55,
            sessionReset: "2026-04-02T22:00:00Z",
            weeklyReset: "2026-04-09T00:00:00Z",
            rateLimitTier: "pro", sourceLabel: "oauth"
        )
        let result = ClaudeResultBuilder.build(from: snapshot)
        XCTAssertEqual(result.usage.tiers.map(\.name),
                       ["5h Window", "Weekly", "Sonnet only"])
    }

    // hasAnyUsage must consider the launch window so a Daily-Routines-only
    // payload still emits a real quota envelope (otherwise it would be
    // mis-classified as "unavailable" and the new bar would never show).
    func testHasAnyUsageIncludesLaunchWindows() {
        let onlyDailyRoutines = ClaudeSnapshot(dailyRoutinesUsed: 5, sourceLabel: "oauth")
        XCTAssertTrue(onlyDailyRoutines.hasAnyUsage)
    }

    func testResultBuilderMinimalSnapshot() {
        let snapshot = ClaudeSnapshot(sessionUsed: 10, sourceLabel: "cli-pty")
        let result = ClaudeResultBuilder.build(from: snapshot)
        XCTAssertEqual(result.usage.remaining, 90)
        XCTAssertEqual(result.usage.tiers.count, 1)
        XCTAssertEqual(result.usage.plan_type, "Unknown")
    }

    func testResultBuilderExtraUsage() {
        let extra = ClaudeExtraUsage(isEnabled: true, monthlyLimit: 5000.0, usedCredits: 1234.56, currency: "USD")
        let snapshot = ClaudeSnapshot(sessionUsed: 20, extraUsage: extra, sourceLabel: "oauth")
        let result = ClaudeResultBuilder.build(from: snapshot)
        XCTAssertEqual(result.usage.tiers.count, 1)
        XCTAssertEqual(result.usage.tiers.first?.name, "5h Window")
    }

    func testResultBuilderPlanTypes() {
        for (tier, expected) in [("max", "Max 5x"), ("default_claude_max_20x", "Max 20x"), ("max_5x", "Max 5x"), ("pro", "Pro"), ("team", "Team"), ("enterprise", "Enterprise"), (nil, "Unknown")] {
            let snapshot = ClaudeSnapshot(sessionUsed: 0, rateLimitTier: tier, sourceLabel: "test")
            let result = ClaudeResultBuilder.build(from: snapshot)
            XCTAssertEqual(result.usage.plan_type, expected, "tier '\(tier ?? "nil")' should map to '\(expected)'")
        }
    }

    func testResetFormattingRoundsUpLikeCodexBar() {
        let future = Date().addingTimeInterval((3 * 3600) + (34 * 60) + 5)
        let iso = ISO8601DateFormatter().string(from: future)
        XCTAssertEqual(RelativeTime.formatReset(iso), "in 3h 35m")
    }

    func testCanonicalWeeklyResetMatchesClaudeFriday11PM() throws {
        let formatter = ISO8601DateFormatter()
        let reference = try XCTUnwrap(formatter.date(from: "2026-04-02T08:34:00Z")) // Thu 5:34 PM JST

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!

        let reset = try XCTUnwrap(ClaudeHelperContract.canonicalWeeklyReset(after: reference, calendar: calendar))
        XCTAssertEqual(formatter.string(from: reset), "2026-04-03T14:00:00Z") // Fri 11:00 PM JST
    }

    func testNormalizeWeeklyResetPrefersCanonicalWhenSnapshotLooksBogus() {
        let formatter = ISO8601DateFormatter()
        let reference = formatter.date(from: "2026-04-02T08:34:00Z")!
        // More than a week after the fetch, or before it: not a weekly reset.
        for bogus in ["2026-04-20T00:00:00Z", "2026-04-01T00:00:00Z"] {
            XCTAssertEqual(ClaudeHelperContract.normalizeWeeklyReset(bogus, reference: reference),
                           "2026-04-03T14:00:00Z", bogus)
        }
    }

    /// Each account's week rolls from its own start now; a reset within the
    /// week after the fetch is kept, not moved to Friday (2026-11-22).
    func testNormalizeWeeklyResetKeepsAnAccountsOwnWeek() {
        let formatter = ISO8601DateFormatter()
        let reference = formatter.date(from: "2026-04-02T08:34:00Z")!
        XCTAssertEqual(ClaudeHelperContract.normalizeWeeklyReset("2026-04-09T00:00:00Z", reference: reference),
                       "2026-04-09T00:00:00Z")
        XCTAssertEqual(ClaudeHelperContract.normalizeWeeklyReset("2026-04-06T09:30:00.123456+00:00", reference: reference),
                       "2026-04-06T09:30:00Z")
    }

    func testNormalizeSessionResetDropsPastReset() {
        let formatter = ISO8601DateFormatter()
        let reference = formatter.date(from: "2026-04-02T08:38:58Z")!
        XCTAssertNil(
            ClaudeHelperContract.normalizeSessionReset(
                "2026-04-02T08:00:00Z",
                reference: reference
            )
        )
    }

    /// The reset lines of Claude Code's `/usage`, which name no year and
    /// sometimes no day.
    func testAResetLineOfTheUsageScreenBecomesATimestamp() throws {
        let formatter = ISO8601DateFormatter()
        let now = try XCTUnwrap(formatter.date(from: "2026-12-25T03:45:00Z")) // 12:45 in Tokyo
        let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let session: TimeInterval = 5 * 3600, week: TimeInterval = 7 * 24 * 3600
        let cases: [(line: String, window: TimeInterval, reset: String?)] = [
            ("Resets Dec 29 at 9pm (Asia/Tokyo) · day 3 of 7", week, "2026-12-29T12:00:00Z"),
            ("Resets Dec 29, 9pm (Asia/Tokyo)", week, "2026-12-29T12:00:00Z"),
            ("ResetsDec29at9pm(Asia/Tokyo)", week, "2026-12-29T12:00:00Z"),
            ("Resets Jan 1 at 8:59am (Asia/Tokyo)", week, "2026-12-31T23:59:00Z"),
            ("Resets Jan 1, 2027 at 9am (Asia/Tokyo)", week, "2027-01-01T00:00:00Z"),
            ("Resets 1am (America/New_York)", session, "2026-12-25T06:00:00Z"),
            ("Resets 12am (Asia/Tokyo)", week, "2026-12-25T15:00:00Z"),
            ("42% used · Resets 2:30pm (Asia/Tokyo)", session, "2026-12-25T05:30:00Z"),
            ("Resets 5:45pm (Asia/Tokyo)", session, "2026-12-25T08:45:00Z"),
            // Without a zone it knows, the Mac's own (04:45 in Berlin).
            ("Resets 9am", session, "2026-12-25T08:00:00Z"),
            ("Resets 9am (Nowhere/Land)", session, "2026-12-25T08:00:00Z"),
            // It has passed: not tomorrow's, nor next year's.
            ("Resets 12:44pm (Asia/Tokyo)", session, nil),
            ("Resets 12pm (Asia/Tokyo)", session, nil),
            ("Resets Dec 25 at 12:44pm (Asia/Tokyo)", week, nil),
            // Further away than the limit is long.
            ("Resets 6:30pm (Asia/Tokyo)", session, nil),
            ("Resets Mar 3 at 9pm (Asia/Tokyo)", week, nil),
            ("Resets Dec 29 at 13pm (Asia/Tokyo)", week, nil),
            ("Resets Foo 29 at 9pm (Asia/Tokyo)", week, nil),
            ("Resets Monday 12:00 AM", week, nil),
            ("Resets in 2 hours", session, nil),
            ("run /limit-reset at a limit to use it", session, nil),
        ]
        for (line, window, reset) in cases {
            XCTAssertEqual(
                ClaudeCLIPTYStrategy.resetTimestamp(line, window: window, now: now, timeZone: berlin), reset, line)
        }
    }

    /// The bar's marker for an even pace: half of the five hours are left, so
    /// half of the limit is. Without the row's length it stood at 1.5%.
    func testTheSessionRowCarriesItsLengthForThePaceMarker() throws {
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(2.5 * 3600))
        let usage = ClaudeResultBuilder.build(
            from: ClaudeSnapshot(sessionUsed: 50, weeklyUsed: 10, sessionReset: reset, sourceLabel: "test")).usage
        let row = try XCTUnwrap(usage.tiers.first { $0.name == "5h Window" })
        XCTAssertEqual(row.windowMinutes, 300)
        XCTAssertEqual(try XCTUnwrap(QuotaBarMarkers.expectedPaceFraction(tier: row, now: now)), 0.5, accuracy: 0.01)
    }

    // MARK: - ClaudeCredentials

    func testParseCredentialsSnakeCase() {
        let json = """
        {"claude_ai_oauth":{"access_token":"sk-ant-oat01-test","rate_limit_tier":"pro"}}
        """.data(using: .utf8)!
        let creds = ClaudeCredentials.parseCredentialsJSON(json)
        XCTAssertEqual(creds?.accessToken, "sk-ant-oat01-test")
        XCTAssertEqual(creds?.rateLimitTier, "pro")
    }

    func testParseCredentialsCamelCase() {
        let json = """
        {"claudeAiOauth":{"accessToken":"sk-ant-oat01-cc","rateLimitTier":"max"}}
        """.data(using: .utf8)!
        let creds = ClaudeCredentials.parseCredentialsJSON(json)
        XCTAssertEqual(creds?.accessToken, "sk-ant-oat01-cc")
        XCTAssertEqual(creds?.rateLimitTier, "max")
    }

    func testParseCredentialsEmpty() {
        XCTAssertNil(ClaudeCredentials.parseCredentialsJSON("{}".data(using: .utf8)!))
    }

    func testStripANSI() {
        XCTAssertEqual(ClaudeCredentials.stripANSI("\u{001B}[32m42% left\u{001B}[0m"), "42% left")
    }

    // MARK: - ClaudeWebStrategy session key extraction

    func testExtractSessionKeyFromCookieHeader() {
        XCTAssertEqual(
            ClaudeWebStrategy.extractSessionKey(from: "sessionKey=abc123; other=xyz"),
            "abc123"
        )
        XCTAssertEqual(
            ClaudeWebStrategy.extractSessionKey(from: "sessionKey=abc123"),
            "abc123"
        )
        XCTAssertNil(ClaudeWebStrategy.extractSessionKey(from: "other=xyz"))
        XCTAssertNil(ClaudeWebStrategy.extractSessionKey(from: "sessionKey="))
    }

    // MARK: - ClaudeCLIPTYStrategy parsing

    func testPTYParseCLIOutput() throws {
        let text = """
        Settings: Usage

        Current session
        42% left
        Resets in 2 hours

        Current week (all models)
        75% left
        Resets Monday 12:00 AM

        Current week (Opus)
        60% left
        """
        let snapshot = try ClaudeCLIPTYStrategy.parseCLIOutput(text)
        XCTAssertEqual(snapshot.sessionPercentLeft, 42)
        XCTAssertEqual(snapshot.weeklyPercentLeft, 75)
        XCTAssertEqual(snapshot.opusPercentLeft, 60)
    }

    func testPTYPercentUsedFromLine() {
        XCTAssertEqual(ClaudeCLIPTYStrategy.percentUsedFromLine("42% left"), 58)
        XCTAssertEqual(ClaudeCLIPTYStrategy.percentUsedFromLine("75% used"), 75)
        XCTAssertEqual(ClaudeCLIPTYStrategy.percentUsedFromLine("30% remaining"), 70)
        XCTAssertNil(ClaudeCLIPTYStrategy.percentUsedFromLine("no percentage here"))
    }

    // MARK: - ClaudeOAuthStrategy parsing

    func testOAuthParseUsage() throws {
        let json = """
        {
            "five_hour": { "utilization": 45, "resets_at": "2026-04-02T22:00:00Z" },
            "seven_day": { "utilization": 60, "resets_at": "2026-04-09T00:00:00Z" },
            "seven_day_opus": { "utilization": 75 }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertEqual(usage.fiveHour?.utilization, 45)
        XCTAssertEqual(usage.sevenDay?.utilization, 60)
        XCTAssertEqual(usage.sevenDayOpus?.utilization, 75)
        XCTAssertNil(usage.sevenDaySonnet)
    }

    func testOAuthParseUsageWithExtraUsage() throws {
        // v1.24 Phase 1 Item #7 (CodexBar 11f92065): values are in cents
        // (minor units); parseUsage now divides by 100 so downstream
        // display sees dollars. 5000 cents → $50.00, 1234.56 cents → $12.3456.
        let json = """
        {
            "five_hour": { "utilization": 10 },
            "extra_usage": { "is_enabled": true, "monthly_limit": 5000.0, "used_credits": 1234.56, "currency": "USD" }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertNotNil(usage.extraUsage)
        XCTAssertTrue(usage.extraUsage!.isEnabled)
        XCTAssertEqual(usage.extraUsage!.monthlyLimit!, 50.0, accuracy: 0.01)
        XCTAssertEqual(usage.extraUsage!.usedCredits!, 12.3456, accuracy: 0.0001)
    }

    /// v1.24 Phase 1 Item #7 (CodexBar 11f92065) regression: pin the
    /// cents → dollars conversion explicitly. Anthropic's
    /// `/api/oauth/usage` extra_usage block delivers `monthly_limit` and
    /// `used_credits` in MINOR units (cents) — same convention as
    /// `/api/organizations/.../overage_spend_limit` (Web API, already
    /// divides by 100 in `ClaudeWebStrategy.fetchOverageSpendLimit`).
    /// Pre-fix this path returned raw cents, producing 100× values on
    /// the dashboard.
    func testOAuthParseUsageExtraUsageMinorUnits() throws {
        let json = """
        {
            "extra_usage": { "is_enabled": true, "monthly_limit": 10000, "used_credits": 7500, "currency": "USD" }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        // 10000 cents → $100.00, 7500 cents → $75.00 (NOT 10000.0 / 7500.0).
        XCTAssertEqual(usage.extraUsage!.monthlyLimit!, 100.0, accuracy: 0.001)
        XCTAssertEqual(usage.extraUsage!.usedCredits!, 75.0, accuracy: 0.001)
    }

    /// Regression: Anthropic's /api/oauth/usage returns `utilization` as a
    /// JSON number that Foundation decodes to `Double` (e.g. `9.0`).
    /// A bare `as? Int` cast on `NSNumber(Double)` returns nil — which, prior
    /// to the v1.10.4 fix, collapsed every window's utilization to the
    /// `?? 0` fallback, producing the "Quota data unavailable" symptom on
    /// macOS even though the endpoint was returning valid data.
    /// This test fails if the Int-coercion regresses.
    func testOAuthParseUsageDoubleUtilization() throws {
        let json = """
        {
            "five_hour":        { "utilization": 9.0,  "resets_at": "2026-04-23T09:00:01Z" },
            "seven_day":        { "utilization": 81.0, "resets_at": "2026-04-23T20:00:01Z" },
            "seven_day_opus":   null,
            "seven_day_sonnet": { "utilization": 66.0, "resets_at": "2026-04-23T20:00:01Z" },
            "extra_usage":      { "is_enabled": false, "monthly_limit": null, "used_credits": null, "utilization": null, "currency": null }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertEqual(usage.fiveHour?.utilization, 9, "Double 9.0 must coerce to Int 9, not 0")
        XCTAssertEqual(usage.sevenDay?.utilization, 81)
        XCTAssertNil(usage.sevenDayOpus, "null should decode as nil window")
        XCTAssertEqual(usage.sevenDaySonnet?.utilization, 66)
    }

    /// Edge cases for the `intFromJSON` helper: rounds halves, handles Int
    /// literals unchanged, returns nil for non-numbers.
    func testIntFromJSONHelper() {
        XCTAssertEqual(ClaudeOAuthStrategy.intFromJSON(9.0), 9)
        XCTAssertEqual(ClaudeOAuthStrategy.intFromJSON(9.4), 9)
        XCTAssertEqual(ClaudeOAuthStrategy.intFromJSON(9.6), 10)
        XCTAssertEqual(ClaudeOAuthStrategy.intFromJSON(9), 9)
        XCTAssertEqual(ClaudeOAuthStrategy.intFromJSON(0), 0)
        XCTAssertNil(ClaudeOAuthStrategy.intFromJSON(nil))
        XCTAssertNil(ClaudeOAuthStrategy.intFromJSON("9"))
    }

    // The OAuth parser reads Daily Routines from the routines keys only
    // (`ClaudeRoutinesWindow`; the full matrix is in `ClaudeLaneKeysTests`).
    // `seven_day_opus: null` keeps the existing optional-window behavior and
    // parses as nil (NOT a 0-bucket).
    func testOAuthParseRoutinesAndOpusNullDistinct() throws {
        let json = """
        {
            "five_hour": { "utilization": 0.0, "resets_at": null },
            "seven_day": { "utilization": 18.0, "resets_at": "2026-05-05T12:00:01Z" },
            "seven_day_opus": null,
            "seven_day_sonnet": { "utilization": 2.0, "resets_at": "2026-05-05T12:00:00Z" },
            "seven_day_routines": { "utilization": 5.0, "resets_at": null }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertEqual(usage.routines?.utilization, 5)
        XCTAssertNil(usage.routines?.resetsAt)
        XCTAssertNil(usage.sevenDayOpus,
                     "Existing optional model windows must keep parseWindow's nil-on-null behavior")
    }

    // Absent routines keys skip: no window is fabricated.
    func testOAuthParseRoutinesAbsentSkipped() throws {
        let json = """
        {
            "five_hour": { "utilization": 10.0, "resets_at": null }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertNil(usage.routines)
    }

    // A malformed utilization is no row for that window (1.58 showed it as
    // 100% left), and it does not poison the sibling windows.
    func testOAuthParseRoutinesMalformedUtilizationIsNoRow() throws {
        let json = """
        {
            "five_hour": { "utilization": 5, "resets_at": null },
            "seven_day_routines": { "utilization": "garbage", "resets_at": null }
        }
        """.data(using: .utf8)!
        let usage = try ClaudeOAuthStrategy.parseUsage(json)
        XCTAssertNil(usage.routines)
        XCTAssertEqual(usage.fiveHour?.utilization, 5,
                       "A single bad launch-window value must not poison sibling parses")
    }

    // MARK: - Weekly-only plans

    /// A plan with no 5-hour window (OAuth `five_hour: null`) is headlined by
    /// its week, not by a made-up 100% (2026-11-22).
    func testWeeklyOnlyPlanIsHeadlinedByTheWeek() {
        let result = ClaudeResultBuilder.build(from: ClaudeSnapshot(weeklyUsed: 40, sourceLabel: "oauth"))
        XCTAssertEqual(result.usage.quota, 100)
        XCTAssertEqual(result.usage.remaining, 60)
        XCTAssertEqual(result.usage.status_text, "40% used")
        XCTAssertEqual(result.usage.tiers.map(\.name), ["Weekly"])
    }

    /// With a 5-hour window the headline stays the 5-hour window.
    func testSessionWindowStillHeadlinesWhenPresent() {
        let result = ClaudeResultBuilder.build(from: ClaudeSnapshot(sessionUsed: 10, weeklyUsed: 40, sourceLabel: "oauth"))
        XCTAssertEqual(result.usage.remaining, 90)
        XCTAssertEqual(result.usage.status_text, "10% used")
    }

    // MARK: - ClaudeSourceResolver

    func testResolverDefaultOrder() {
        // Verify default strategy order: OAuth → CLI PTY → Web (CodexBar app-runtime order)
        let strategies = ClaudeSourceResolver.defaultStrategies
        XCTAssertEqual(strategies.count, 3)
        XCTAssertEqual(strategies[0].sourceLabel, "oauth")
        XCTAssertEqual(strategies[1].sourceLabel, "cli-pty")
        XCTAssertEqual(strategies[2].sourceLabel, "web")
    }

    /// Reads this Mac's real Claude sources. Where `~/.claude/.credentials.json`
    /// has expired, that now includes Claude Code's keychain item, whose
    /// authorization dialog would hold an unattended run, so it runs only with
    /// the live tests.
    func testResolverAvailability() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RUN_LIVE_TESTS"] == "1",
            "Reads this Mac's Claude login, keychain included; set RUN_LIVE_TESTS=1 to run it")
        let resolver = ClaudeSourceResolver()
        let config = ProviderConfig(kind: .claude)
        _ = resolver.isAvailable(config: config)
    }

    // MARK: - Helper contract

    func testHelperContractPaths() {
        let home = ClaudeCredentials.realHomeDir
        XCTAssertTrue(ClaudeHelperContract.snapshotPath.hasPrefix(home))
        XCTAssertTrue(ClaudeHelperContract.snapshotPath.hasSuffix("claude_snapshot.json"))
        XCTAssertTrue(ClaudeHelperContract.sessionKeyPath.hasSuffix("claude_session.json"))
    }

    func testHelperSnapshotRoundTrip() throws {
        // Save any existing production snapshot so we can restore it after the test.
        let prodPath = ClaudeHelperContract.snapshotPath
        let hadExisting = FileManager.default.fileExists(atPath: prodPath)
        let existingData = hadExisting ? FileManager.default.contents(atPath: prodPath) : nil

        let snapshot = ClaudeSnapshot(
            sessionUsed: 45, weeklyUsed: 60, opusUsed: 75,
            sessionReset: "2026-04-02T22:00:00Z", weeklyReset: "2026-04-09T00:00:00Z",
            rateLimitTier: "pro", accountEmail: "test@example.com",
            sourceLabel: "web"
        )
        try ClaudeHelperContract.writeSnapshot(snapshot)
        defer {
            // Restore the original snapshot if one existed; otherwise remove test artifact
            if let data = existingData {
                try? data.write(to: URL(fileURLWithPath: prodPath), options: .atomic)
            } else {
                try? FileManager.default.removeItem(atPath: prodPath)
            }
        }

        let read = ClaudeWebStrategy.readHelperSnapshot()
        XCTAssertNotNil(read)
        XCTAssertEqual(read?.sessionUsed, 45)
        XCTAssertEqual(read?.weeklyUsed, 60)
        XCTAssertEqual(read?.opusUsed, 75)
        XCTAssertEqual(read?.rateLimitTier, "pro")
        XCTAssertEqual(read?.accountEmail, "test@example.com")
        XCTAssertEqual(read?.sourceLabel, "helper-web")
        // Legacy snapshots carry no extra_tiers — new launch-window fields
        // must round-trip as nil for back-compat.
        XCTAssertNil(read?.dailyRoutinesUsed)
        XCTAssertNil(read?.dailyRoutinesReset)
    }

    // extra_tiers round-trip. A snapshot carrying Daily Routines must
    // serialize to disk and re-emerge with the same values through
    // ClaudeWebStrategy.readHelperSnapshot, including a null reset (mirrors
    // the live "enabled-but-unused" payload). The writer's
    // `extra_tiers_schema: 2` is what lets the reader accept it.
    func testHelperSnapshotRoundTripCarriesExtraTiers() throws {
        let prodPath = ClaudeHelperContract.snapshotPath
        let hadExisting = FileManager.default.fileExists(atPath: prodPath)
        let existingData = hadExisting ? FileManager.default.contents(atPath: prodPath) : nil

        let snapshot = ClaudeSnapshot(
            sessionUsed: 22, weeklyUsed: 18, sonnetUsed: 2,
            dailyRoutinesUsed: 5,
            sessionReset: "2026-05-05T08:00:00Z",
            weeklyReset: "2026-05-05T12:00:01Z",
            dailyRoutinesReset: nil,
            rateLimitTier: "max_20x",
            accountEmail: "test@example.com",
            sourceLabel: "web"
        )
        try ClaudeHelperContract.writeSnapshot(snapshot)
        defer {
            if let data = existingData {
                try? data.write(to: URL(fileURLWithPath: prodPath), options: .atomic)
            } else {
                try? FileManager.default.removeItem(atPath: prodPath)
            }
        }

        let read = ClaudeWebStrategy.readHelperSnapshot()
        XCTAssertNotNil(read)
        XCTAssertEqual(read?.dailyRoutinesUsed, 5)
        XCTAssertNil(read?.dailyRoutinesReset)
        // Legacy fields still survive on the same round-trip
        XCTAssertEqual(read?.sessionUsed, 22)
        XCTAssertEqual(read?.weeklyUsed, 18)
        XCTAssertEqual(read?.sonnetUsed, 2)
    }

    // MARK: - Strategy error fallback logic

    func testStrategyErrorShouldFallback() {
        XCTAssertTrue(ClaudeStrategyError.noToken.shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.noBinary.shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.httpError(status: 429, provider: "Claude").shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.httpError(status: 401, provider: "Claude").shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.httpError(status: 403, provider: "Claude").shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.noSessionKey.shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.unauthorized.shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.timedOut.shouldFallback)
        XCTAssertTrue(ClaudeStrategyError.parseFailed("test").shouldFallback)
    }
}
#endif
