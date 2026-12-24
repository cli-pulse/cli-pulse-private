import XCTest
@testable import CLIPulseCore

/// 1.67: a Mac no longer sends Antigravity's limits at each refresh, so the
/// account can hold one for long after it has reset. No device shows such a
/// limit; every other row reads as it did. The figures are invented.
final class AntigravityLimitsTests: XCTestCase {

    /// Hours from now: `providers()` reads the clock itself.
    private static func time(_ hours: Double) -> String {
        sharedISO8601Formatter.string(from: Date().addingTimeInterval(hours * 3600))
    }

    /// The four limits as 1.66 sent them. A full five-hour limit has no date.
    private static func antigravity(
        fiveHour: Double?, weekly: Double?, otherFiveHour: Double? = nil, otherWeekly: Double? = nil
    ) -> [TierDTO] {
        let resets = [fiveHour, weekly, otherFiveHour, otherWeekly]
        return zip(zip(AntigravityLimits.tierNames, [70, 40, 10, 90]), resets).map { limit, reset in
            TierDTO(name: limit.0, quota: 100, remaining: limit.1, reset_time: reset.map(time))
        }
    }

    private static func gemini(_ tiers: [TierDTO], remaining: Int, resets: Double?) -> ProviderUsage {
        ProviderUsage(
            provider: "Gemini", today_usage: 5, week_usage: 60,
            estimated_cost_today: 0.5, estimated_cost_week: 3,
            cost_status_today: "Estimated", cost_status_week: "Estimated",
            quota: 100, remaining: remaining, plan_type: "Demo plan", reset_time: resets.map(time),
            tiers: tiers, status_text: "60% used", trend: [], recent_sessions: [], recent_errors: [])
    }

    // MARK: - The rule

    func testUndatedAntigravityLimitsGoWithThePastOne() {
        let row = Self.gemini(Self.antigravity(fiveHour: nil, weekly: 40, otherFiveHour: -1, otherWeekly: 60),
                              remaining: 40, resets: 40)
        let shown = row.withoutPastLimits(now: Date())
        XCTAssertEqual(shown.tiers.map(\.name), ["Gemini (Weekly)", "Claude & GPT (Weekly)"],
                       "\"full, no date\" is as old as the limit beside it that has reset")
        XCTAssertEqual(shown.remaining, 40, "the row's own limit has not reset")

        // While none has reset, the reading is as good as it was.
        let fresh = Self.gemini(Self.antigravity(fiveHour: nil, weekly: 40), remaining: 40, resets: 40)
        XCTAssertEqual(fresh.withoutPastLimits(now: Date()).tiers.count, 4)

        // A balance without a date is not part of Antigravity's reading.
        let credits = TierDTO(name: "Credits", quota: 5, remaining: 5)
        let mixed = Self.gemini(Self.antigravity(fiveHour: -1, weekly: -1) + [credits], remaining: 40, resets: -1)
        XCTAssertEqual(mixed.withoutPastLimits(now: Date()).tiers, [credits])
    }

    /// The headline is Gemini's, not the tighter limit of the other models.
    func testTheNextHeadlineIsGeminis() {
        let row = Self.gemini(Self.antigravity(fiveHour: -1, weekly: 40, otherFiveHour: 2, otherWeekly: 60),
                              remaining: 70, resets: -1)
        let shown = row.withoutPastLimits(now: Date())
        XCTAssertEqual(shown.remaining, 40)
        XCTAssertEqual(shown.reset_time, row.tiers[1].reset_time)

        let onlyOthers = Self.gemini(Self.antigravity(fiveHour: -1, weekly: -1, otherFiveHour: 2, otherWeekly: 60),
                                     remaining: 40, resets: -1)
        XCTAssertEqual(onlyOthers.withoutPastLimits(now: Date()).remaining, 10)
    }

    /// What of a reading goes to the account: another device cannot tell when a
    /// limit without a date ends.
    func testOnlyLimitsWithADateGoToTheAccount() {
        // The four limits' dates, the row's own quota before, and what is sent.
        let cases: [(resets: [Double?], headline: (Int, Double?), names: [String], remaining: Int?, reset: Int?)] = [
            ([nil, 40, 2, 60], (40, 40), ["Gemini (Weekly)", "Claude & GPT (5h)", "Claude & GPT (Weekly)"], 40, 1),
            // Gemini's tightest has no date: the tightest that has one.
            ([2, nil, nil, 60], (40, nil), ["Gemini (5h)", "Claude & GPT (Weekly)"], 70, 0),
            ([nil, nil, 2, 60], (40, nil), ["Claude & GPT (5h)", "Claude & GPT (Weekly)"], 10, 2),
            ([2, 40, 2, 60], (40, 40), AntigravityLimits.tierNames, 40, 1),
            ([nil, nil, nil, nil], (40, nil), [], nil, nil),
        ]
        for (resets, headline, names, remaining, reset) in cases {
            let row = Self.gemini(
                Self.antigravity(fiveHour: resets[0], weekly: resets[1], otherFiveHour: resets[2], otherWeekly: resets[3]),
                remaining: headline.0, resets: headline.1)
            let sent = row.withoutUndatedLimits()
            XCTAssertEqual(sent.tiers.map(\.name), names, "\(resets)")
            XCTAssertEqual(sent.remaining, remaining, "\(resets)")
            XCTAssertEqual(sent.quota, remaining == nil ? nil : 100, "\(resets)")
            XCTAssertEqual(sent.reset_time, reset.flatMap { row.tiers[$0].reset_time }, "\(resets)")
        }
    }

    func testARowWithoutAntigravitysLimits() {
        let row = Self.gemini(Self.antigravity(fiveHour: 2, weekly: 40), remaining: 40, resets: 40)
        let shown = row.withoutAntigravityLimits()
        XCTAssertEqual(shown.tiers, [])
        XCTAssertNil(shown.quota)
        XCTAssertNil(shown.remaining)
        XCTAssertNil(shown.reset_time)
        XCTAssertNil(shown.plan_type, "the plan came with the limits")
        // The usage is the logs', not the limits'.
        XCTAssertEqual(shown.week_usage, 60)
        XCTAssertEqual(shown.estimated_cost_week, 3)

        let own = Self.gemini([TierDTO(name: "Pro", quota: 100, remaining: 30, reset_time: Self.time(3))],
                              remaining: 30, resets: 3)
        XCTAssertEqual(own.withoutAntigravityLimits().tiers, own.tiers)
        XCTAssertEqual(own.withoutAntigravityLimits().remaining, 30)
        XCTAssertEqual(own.withoutAntigravityLimits().plan_type, "Demo plan")
    }

    // MARK: - From the account, on every device

    private func api(readV2: Bool, answer: @escaping @Sendable (String) -> Any) -> APIClient {
        AccountStub.answer = answer
        addTeardownBlock { AccountStub.answer = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountStub.self]
        return APIClient(
            token: "access-token", supabaseURL: "https://account.test", supabaseAnonKey: "anon",
            session: URLSession(configuration: config),
            providerAccountFlags: .init(readV2: readV2, writeV2: false))
    }

    private static func json(_ tiers: [TierDTO]) -> [[String: Any]] {
        tiers.map { ["name": $0.name, "quota": $0.quota, "remaining": $0.remaining, "reset_time": $0.reset_time ?? NSNull()] }
    }

    func testAPastAntigravityLimitIsNotShownOnAnyDevice() async throws {
        let past = Self.antigravity(fiveHour: -3, weekly: -1)
        let half = Self.antigravity(fiveHour: -3, weekly: 40, otherFiveHour: -2, otherWeekly: 60)
        for (tiers, names, remaining) in [
            (past, [], nil), (half, ["Gemini (Weekly)", "Claude & GPT (Weekly)"], 40),
        ] as [([TierDTO], [String], Int?)] {
            let api = api(readV2: false) { _ in [[
                "provider": "Gemini", "quota": 100, "remaining": 70, "plan_type": "Demo plan",
                "reset_time": tiers[0].reset_time as Any, "tiers": Self.json(tiers), "total_usage": 60,
            ]] }
            let row = try await api.providers()
            let gemini = try XCTUnwrap(row.first)
            XCTAssertEqual(gemini.tiers.map(\.name), names)
            XCTAssertEqual(gemini.remaining, remaining)
            XCTAssertEqual(gemini.quota, remaining == nil ? nil : 100)
            XCTAssertEqual(gemini.week_usage, 60, "the usage is not a limit")
            XCTAssertEqual(gemini.status_text, "Operational", "a blank line where the status is")
        }
    }

    /// Another provider's row, and a Gemini CLI account's own, are written
    /// again at their Mac's next refresh: they read as before.
    func testOtherRowsAreLeftAloneAfterTheirReset() async throws {
        let rows: [(provider: String, tier: String)] = [("Gemini", "Pro"), ("Codex", "Weekly"), ("Claude", "5h Window")]
        let time = Self.time(-2)
        let api = api(readV2: false) { _ in rows.map { row in [
            "provider": row.provider, "quota": 100, "remaining": 25, "reset_time": time,
            "tiers": [["name": row.tier, "quota": 100, "remaining": 25, "reset_time": time]],
        ] } }
        let shown = try await api.providers()
        XCTAssertEqual(shown.map(\.provider), rows.map(\.provider))
        XCTAssertEqual(shown.map(\.remaining), [25, 25, 25])
        XCTAssertEqual(shown.map { $0.tiers.map(\.name) }, rows.map { [$0.tier] })
    }

    /// The same where the account is read entry by entry.
    func testAnAccountsRowFollowsTheSameRule() async throws {
        let tiers = Self.antigravity(fiveHour: -3, weekly: -1)
        let api = api(readV2: true) { path in
            guard path.hasSuffix("provider_account_summary") else { return [] }
            return [[
                "provider": "Gemini",
                "accounts": [
                    ["id": "11111111-1111-4111-8111-111111111111", "provider": "Gemini", "status": "active",
                     "quota": 100, "remaining": 70, "reset_time": tiers[0].reset_time as Any, "tiers": Self.json(tiers)],
                    ["id": "22222222-2222-4222-8222-222222222222", "provider": "Gemini", "status": "active",
                     "quota": 100, "remaining": 25, "reset_time": Self.time(-2),
                     "tiers": [["name": "Pro", "quota": 100, "remaining": 25, "reset_time": Self.time(-2)]]],
                ],
            ]]
        }
        let summary = try await api.providerAccountSummary()
        XCTAssertFalse(summary.usedLegacyFallback)
        XCTAssertEqual(summary.providerAccounts.map(\.remaining), [nil, 25])
        XCTAssertEqual(summary.providerAccounts.map { $0.tiers.count }, [0, 1])
        XCTAssertEqual(summary.providerAccounts.map(\.statusText), ["Operational", "Operational"])
        XCTAssertEqual(summary.providers.map(\.remaining), [25], "the row took the past limit for its own")
    }
}

/// Answers every request with the JSON its test gives for the path.
private final class AccountStub: URLProtocol {
    nonisolated(unsafe) static var answer: (@Sendable (String) -> Any)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let answer = Self.answer,
              let body = try? JSONSerialization.data(withJSONObject: answer(url.path)),
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
