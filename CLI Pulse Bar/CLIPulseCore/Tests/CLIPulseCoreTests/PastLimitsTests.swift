import XCTest
@testable import CLIPulseCore

/// 1.67: a provider this Mac waits for shows the limits of its last good read
/// that have not reset since, and none that have (`withoutPastLimits`), and
/// how old that read is (`CodexLimitsReading`).
final class PastLimitsTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func time(_ hoursFromNow: Double) -> String {
        sharedISO8601Formatter.string(from: now.addingTimeInterval(hoursFromNow * 3600))
    }

    private static func row(
        quota: Int? = 100, remaining: Int? = 35, resets: String?, tiers: [TierDTO]
    ) -> ProviderUsage {
        ProviderUsage(
            provider: "Codex", today_usage: 65, week_usage: 20,
            estimated_cost_today: 1.5, estimated_cost_week: 7.5,
            cost_status_today: "Estimated", cost_status_week: "Estimated",
            quota: quota, remaining: remaining, plan_type: "Plus", reset_time: resets, tiers: tiers,
            status_text: "65% used", trend: [], recent_sessions: ["demo"], recent_errors: [])
    }

    private static func fiveHour(_ hours: Double) -> TierDTO {
        TierDTO(name: "5h Window", quota: 100, remaining: 35, reset_time: time(hours), windowMinutes: 300)
    }

    private static func weekly(_ hours: Double, remaining: Int = 80) -> TierDTO {
        TierDTO(name: "Weekly", quota: 100, remaining: remaining, reset_time: time(hours), windowMinutes: 10_080)
    }

    func testAPastLimitGoesAndAFutureOneStays() {
        // Each limit in turn has reset; the one that has not is left as it was read.
        let weeklyReset = Self.row(resets: Self.time(1), tiers: [Self.fiveHour(1), Self.weekly(-1)])
            .withoutPastLimits(now: Self.now)
        XCTAssertEqual(weeklyReset.tiers, [Self.fiveHour(1)])
        XCTAssertEqual(weeklyReset.remaining, 35, "the row's own limit has not reset")
        XCTAssertEqual(weeklyReset.reset_time, Self.time(1))
        XCTAssertEqual(weeklyReset.status_text, "65% used")

        let both = Self.row(resets: Self.time(1), tiers: [Self.fiveHour(1), Self.weekly(30)])
            .withoutPastLimits(now: Self.now)
        XCTAssertEqual(both.tiers.count, 2, "a limit that has not reset was dropped")

        // At its reset time a limit has reset.
        XCTAssertTrue(Self.row(resets: Self.time(0), tiers: [Self.fiveHour(0)])
            .withoutPastLimits(now: Self.now).tiers.isEmpty)
    }

    func testCreditsWithoutADateStay() {
        let credits = CodexCreditsBalance.tier(balance: 12)
        let row = Self.row(resets: Self.time(-3), tiers: [Self.fiveHour(-3), Self.weekly(-1), credits])
            .withoutPastLimits(now: Self.now)
        XCTAssertEqual(row.tiers, [credits])
        XCTAssertNil(row.quota, "a balance became the row's quota")
    }

    func testThePastHeadlineIsReplacedByTheTightestLeft() {
        let other = TierDTO(name: "Other", quota: 200, remaining: 60, reset_time: Self.time(40))
        let row = Self.row(resets: Self.time(-3), tiers: [Self.fiveHour(-3), Self.weekly(30), other])
            .withoutPastLimits(now: Self.now)
        XCTAssertEqual(row.quota, 200)
        XCTAssertEqual(row.remaining, 60, "30% left is tighter than 80%")
        XCTAssertEqual(row.reset_time, Self.time(40))
        XCTAssertEqual(row.status_text, "", "the text is still about the limit that has reset")
    }

    func testNothingLeftIsNoQuota() {
        let tiers = [Self.fiveHour(-30), Self.weekly(-1)]
        for resets in [Self.time(-30), nil] {
            let row = Self.row(resets: resets, tiers: tiers).withoutPastLimits(now: Self.now)
            XCTAssertTrue(row.tiers.isEmpty)
            XCTAssertNil(row.quota)
            XCTAssertNil(row.remaining)
            XCTAssertNil(row.reset_time)
            XCTAssertEqual(row.status_text, "")
            // What is not a limit stays.
            XCTAssertEqual(row.plan_type, "Plus")
            XCTAssertEqual(row.estimated_cost_week, 7.5)
            XCTAssertEqual(row.recent_sessions, ["demo"])
        }
        // A row without tiers has its own quota only.
        XCTAssertNil(Self.row(resets: Self.time(-1), tiers: []).withoutPastLimits(now: Self.now).quota)
        XCTAssertEqual(Self.row(resets: nil, tiers: []).withoutPastLimits(now: Self.now).quota, 100,
                       "nothing says that this one has reset")
    }

    /// Only the provider that waits for its tool.
    func testOtherProvidersKeepTheirRows() throws {
        let rows = [Self.row(resets: Self.time(-1), tiers: [Self.weekly(-1)])]
        for outcome in [CollectorOutcome.producedData, .failed(.network), .notReady(.missingCredentials)] {
            XCTAssertEqual(
                DataRefreshManager.withoutPastLimits(rows, outcomes: [.codex: outcome], now: Self.now).first?.tiers.count,
                1, "\(outcome)")
        }
        XCTAssertEqual(
            DataRefreshManager.withoutPastLimits(
                rows, outcomes: [.gemini: .notReady(.loginExpired)], now: Self.now).first?.tiers.count, 1)
        let waiting = DataRefreshManager.withoutPastLimits(
            rows, outcomes: [.codex: .notReady(.loginExpired)], now: Self.now)
        XCTAssertEqual(try XCTUnwrap(waiting.first).tiers, [])
    }

    // MARK: - An account's row

    private static func account(
        _ id: UUID = UUID(), provider: ProviderKind = .codex, quota: Int? = 100, remaining: Int?, resets: String?,
        tiers: [TierDTO], status: String = "Operational"
    ) -> ProviderAccountUsage {
        ProviderAccountUsage(
            id: id, provider: provider, accountLabel: "Demo",
            planEvidence: ProviderPlanEvidence(
                rawValue: "plus", displayValue: "Plus", source: .unknown, confidence: .low, observedAt: now),
            quota: quota, remaining: remaining, tiers: tiers, resetTime: resets,
            observedAt: time(-6), sourceDeviceID: id, statusText: status)
    }

    private static func shown(
        _ accounts: [ProviderAccountUsage], _ outcome: CollectorOutcome = .notReady(.loginExpired)
    ) -> [ProviderAccountUsage] {
        DataRefreshManager.withoutPastLimits(accounts, outcomes: [.codex: outcome], now: now)
    }

    func testTheRowOfAWaitingAccountFollowsTheSameRule() {
        let id = UUID()
        let half = Self.account(id, remaining: 2, resets: Self.time(-1), tiers: [Self.fiveHour(-1), Self.weekly(30)])
        XCTAssertEqual(
            Self.shown([half]),
            [Self.account(id, remaining: 80, resets: Self.time(30), tiers: [Self.weekly(30)], status: "")],
            "only the limits change")
        let past = Self.account(id, remaining: 2, resets: Self.time(-1), tiers: [Self.fiveHour(-3), Self.weekly(-1)])
        XCTAssertEqual(
            Self.shown([past]),
            [Self.account(id, quota: nil, remaining: nil, resets: nil, tiers: [], status: "")],
            "the row itself stays: it has the plan")

        // Limits still ahead, another provider, or a sign-in that works.
        let ahead = Self.account(id, remaining: 35, resets: Self.time(1), tiers: [Self.fiveHour(1), Self.weekly(30)])
        XCTAssertEqual(Self.shown([ahead]), [ahead])
        let claude = Self.account(id, provider: .claude, remaining: 2, resets: Self.time(-1), tiers: [Self.weekly(-1)])
        XCTAssertEqual(Self.shown([claude]), [claude])
        for outcome in [CollectorOutcome.producedData, .failed(.network), .notReady(.missingCredentials)] {
            XCTAssertEqual(Self.shown([past], outcome), [past], "\(outcome)")
        }
    }

    /// "Most constrained" is not an account whose tight limit has reset.
    func testALimitThatHasResetDoesNotMakeAnAccountTheMostConstrained() {
        let reset = Self.account(remaining: 2, resets: Self.time(-1), tiers: [Self.weekly(-1, remaining: 2)])
        let tight = Self.account(remaining: 40, resets: Self.time(30), tiers: [Self.weekly(30, remaining: 40)])
        XCTAssertEqual(ProviderState.mostConstrainedAccount(in: [reset, tight])?.id, reset.id, "control")
        XCTAssertEqual(ProviderState.mostConstrainedAccount(in: Self.shown([reset, tight]))?.id, tight.id)
        XCTAssertNil(ProviderState.mostConstrainedAccount(in: Self.shown([reset])))
    }

    // MARK: - When the limits were last read

    func testOnlyAReadThatWorkedIsRemembered() throws {
        let name = "PastLimitsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertNil(CodexLimitsReading.lastRead(defaults: defaults), "an age was made up")
        CodexLimitsReading.note([.codex: .notReady(.loginExpired), .claude: .producedData], now: Self.now, defaults: defaults)
        XCTAssertNil(CodexLimitsReading.lastRead(defaults: defaults))
        CodexLimitsReading.note([.codex: .producedData], now: Self.now, defaults: defaults)
        XCTAssertEqual(CodexLimitsReading.lastRead(defaults: defaults), Self.now)
        CodexLimitsReading.note([.codex: .failed(.network)], now: Self.now.addingTimeInterval(60), defaults: defaults)
        XCTAssertEqual(CodexLimitsReading.lastRead(defaults: defaults), Self.now, "a failed read moved the date")
    }
}
