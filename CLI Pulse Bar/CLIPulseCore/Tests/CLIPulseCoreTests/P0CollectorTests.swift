#if os(macOS)
import XCTest
@testable import CLIPulseCore

// MARK: - Warp

final class WarpCollectorTests: XCTestCase {
    func testParseNormalResponse() throws {
        let json = """
        {"data":{"user":{"user":{"requestLimitInfo":{"isUnlimited":false,"nextRefreshTime":"2026-04-15T10:30:00Z","requestLimit":1000,"requestsUsedSinceLastRefresh":250},"bonusGrants":[{"requestCreditsGranted":100,"requestCreditsRemaining":50,"expiration":"2026-05-02T00:00:00Z"}]}}}}
        """.data(using: .utf8)!
        let w = try WarpCollector.parseResponse(json)
        XCTAssertFalse(w.isUnlimited)
        XCTAssertEqual(w.requestLimit, 1000)
        XCTAssertEqual(w.requestsUsed, 250)
        XCTAssertEqual(w.nextRefreshTime, "2026-04-15T10:30:00Z")
        XCTAssertEqual(w.bonusGranted, 100)
        XCTAssertEqual(w.bonusRemaining, 50)
    }

    func testParseUnlimited() throws {
        let json = """
        {"data":{"user":{"user":{"requestLimitInfo":{"isUnlimited":true,"requestLimit":0,"requestsUsedSinceLastRefresh":0},"bonusGrants":[]}}}}
        """.data(using: .utf8)!
        let w = try WarpCollector.parseResponse(json)
        XCTAssertTrue(w.isUnlimited)
    }

    func testParseInvalid() {
        XCTAssertThrowsError(try WarpCollector.parseResponse("bad".data(using: .utf8)!))
    }

    func testAvailability() {
        let c = WarpCollector()
        XCTAssertFalse(c.isAvailable(config: ProviderConfig(kind: .warp)))
        XCTAssertTrue(c.isAvailable(config: ProviderConfig(kind: .warp, apiKey: "wk-test")))
    }
}

// MARK: - z.ai

final class ZaiCollectorTests: XCTestCase {
    /// A plan whose windows come as a percentage only, with the monthly MCP allowance.
    private static let percentPlan = """
    {"code":200,"msg":"Operation successful","success":true,"data":{"level":"pro","limits":[
     {"type":"TIME_LIMIT","unit":5,"number":1,"usage":1000,"currentValue":30,"remaining":970,"percentage":3,"nextResetTime":1767225600000,"usageDetails":[{"modelCode":"search-prime","usage":30}]},
     {"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":40,"nextResetTime":1767225600000},
     {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}]}}
    """
    /// A plan that counts credits.
    private static let creditPlan = """
    {"code":200,"msg":"success","success":true,"data":{"level":"lite","limits":[
     {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":100,"remaining":1900,"percentage":5,"nextResetTime":1767225600000},
     {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,"currentValue":1000,"remaining":9000,"percentage":10,"nextResetTime":1767225600000}]}}
    """

    private func usage(_ json: String) throws -> ProviderUsage {
        ZaiCollector().buildResult(try ZaiCollector.parseResponse(Data(json.utf8))).usage
    }

    private func usage(limits: String) throws -> ProviderUsage {
        try usage(#"{"data":{"limits":[\#(limits)]}}"#)
    }

    func testParseCreditLimits() throws {
        let z = try ZaiCollector.parseResponse(Data(Self.creditPlan.utf8))
        XCTAssertEqual(z.limits.count, 2)
        XCTAssertEqual(z.limits[0].type, "CREDIT_LIMIT")
        XCTAssertEqual(z.limits[0].total, 2000)
        XCTAssertEqual(z.limits[0].used, 100)
        XCTAssertEqual(z.limits[0].remaining, 1900)
        XCTAssertEqual(z.limits[0].nextResetTime, Date(timeIntervalSince1970: 1_767_225_600))
        XCTAssertEqual(z.planName, "Lite")
    }

    func testUsageIsTheTotalAndCurrentValueTheUsedAmount() throws {
        let u = try usage(Self.creditPlan)
        XCTAssertEqual(u.tiers.map(\.quota), [2000, 10000])
        XCTAssertEqual(u.tiers.map(\.remaining), [1900, 9000])
        XCTAssertEqual(u.quota, 2000)
        XCTAssertEqual(u.remaining, 1900)
        XCTAssertEqual(u.today_usage, 100)
        XCTAssertEqual(u.reset_time, "2026-01-01T00:00:00Z")
        XCTAssertEqual(u.status_text, "5h 95% left · Weekly 90% left")
    }

    /// 92.5% used: rounding what is left on its own would say 8 beside a bar that says 7.
    func testTheStatusLineSaysThePercentageTheBarsShow() throws {
        let u = try usage(limits: """
        {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":1850},
        {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,"currentValue":1000}
        """)
        XCTAssertEqual(u.tiers.map { WatchRingMath.remainingPercentInt(quota: $0.quota, remaining: $0.remaining) }, [7, 90])
        XCTAssertEqual(u.status_text, "5h 7% left · Weekly 90% left")
    }

    func testTheUsedAmountMayFollowFromWhatIsLeft() throws {
        let u = try usage(limits: #"{"type":"TOKENS_LIMIT","unit":3,"number":5,"usage":800,"remaining":600}"#)
        XCTAssertEqual(u.quota, 800)
        XCTAssertEqual(u.remaining, 600)
        XCTAssertEqual(u.status_text, "200/800 used")
    }

    func testAPercentOnlyWindowIsAShareOfAHundred() throws {
        let u = try usage(limits: #"{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}"#)
        XCTAssertEqual(u.tiers.map(\.quota), [100])
        XCTAssertEqual(u.tiers.map(\.remaining), [88])
        XCTAssertEqual(u.status_text, "5h 88% left")
    }

    func testTheFiveHourAndTheWeeklyLimitAreNamedAndTimed() throws {
        let u = try usage(Self.percentPlan)
        XCTAssertEqual(u.tiers.map(\.name), ["5h Window", "Weekly", "Time"])
        XCTAssertEqual(u.tiers.map(\.windowMinutes), [300, 10080, nil])
        XCTAssertEqual(WatchRingMath.fiveHourTier(u)?.remaining, 88)
        XCTAssertEqual(WatchRingMath.weeklyTier(u)?.remaining, 60)
        XCTAssertEqual(u.remaining, 88, "the 5-hour window is the headline wherever it stands in the answer")
        XCTAssertNil(u.reset_time)
        XCTAssertEqual(u.plan_type, "Pro")
        XCTAssertEqual(u.status_text, "5h 88% left · Weekly 60% left")
    }

    func testCreditWindowsReplaceTokenWindows() throws {
        let u = try usage(limits: """
        {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":70},
        {"type":"TIME_LIMIT","unit":5,"number":1,"usage":1000,"currentValue":30},
        {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":100},
        {"type":"CREDIT_LIMIT","unit":5,"number":1,"usage":50000,"currentValue":5000}
        """)
        XCTAssertEqual(u.tiers.map(\.name), ["5h Window", "Credits", "Time"])
        XCTAssertEqual(u.tiers.map(\.remaining), [1900, 45000, 970])
        // A credit limit without a figure is no reason to drop the token window.
        let unmeasured = try usage(limits: """
        {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":70},{"type":"CREDIT_LIMIT","unit":3,"number":5}
        """)
        XCTAssertEqual(unmeasured.tiers.map(\.remaining), [30])
    }

    func testALimitWithoutAnyNumberIsLeftOut() throws {
        let u = try usage(limits: """
        {"type":"TOKENS_LIMIT","unit":3,"number":5},{"type":"TIME_LIMIT","unit":5,"number":1,"usage":0,"currentValue":0}
        """)
        XCTAssertEqual(u.tiers, [])
        XCTAssertNil(u.quota)
        XCTAssertNil(u.remaining)
        XCTAssertEqual(u.status_text, "Unknown")
    }

    func testNumbersMayBeDecimalsOrStringsAndAResetMayBeNull() throws {
        let u = try usage(limits: """
        {"type":"CREDIT_LIMIT","unit":"3","number":"5","usage":"2000","currentValue":"99.6","nextResetTime":null},
        {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":null,"currentValue":1e300,"percentage":10.4,"nextResetTime":0},
        {"type":"NEW_LIMIT","percentage":140}
        """)
        XCTAssertEqual(u.tiers.map(\.name), ["5h Window", "Weekly", "NEW_LIMIT"])
        XCTAssertEqual(u.tiers.map(\.quota), [2000, 100, 100])
        XCTAssertEqual(u.tiers.map(\.remaining), [1900, 90, 0])
        XCTAssertEqual(u.tiers.map(\.reset_time), [nil, nil, nil])
    }

    func testParseInvalid() {
        XCTAssertThrowsError(try ZaiCollector.parseResponse("{}".data(using: .utf8)!))
    }

    // MARK: an answer with an error code of z.ai's own (HTTP 200)

    private func failure(_ json: String, file: StaticString = #filePath, line: UInt = #line) -> Error? {
        var thrown: Error?
        XCTAssertThrowsError(try ZaiCollector.parseResponse(Data(json.utf8)), file: file, line: line) { thrown = $0 }
        return thrown
    }

    func testASignInErrorCodeIsARejectedCredential() throws {
        for code in ["1000", "1001", #""1001""#, "1005", "401"] {
            let error = try XCTUnwrap(failure(#"{"code":\#(code),"msg":"invented text","success":false}"#))
            XCTAssertEqual(CollectorFailureCategory.categorize(error), .auth, code)
            XCTAssertEqual(CollectorError.logText(for: error), "credentials rejected by z.ai", code)
        }
    }

    /// The code is shown as a code, not as an HTTP status and without digit
    /// grouping. The message beside it is the provider's: neither shown nor logged.
    func testAnotherErrorCodeIsNamedAndItsMessageIsNot() throws {
        for json in [#"{"code":1113,"msg":"invented text","success":false}"#,
                     #"{"code":"1113","msg":"invented text","data":null}"#] {
            let error = try XCTUnwrap(failure(json) as? CollectorError)
            XCTAssertEqual(CollectorFailureCategory.categorize(error), .http)
            XCTAssertEqual(error.logText, "z.ai returned error 1113")
            XCTAssertTrue(error.localizedDescription.contains("1113"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("HTTP"), error.localizedDescription)
            XCTAssertFalse((error.localizedDescription + error.logText).contains("invented"))
        }
    }

    /// Without a code that says otherwise the shape is what is wrong, and that
    /// is CLI Pulse's to fix.
    func testAnAnswerWithoutAnErrorCodeStaysAParseFailure() throws {
        for json in ["{}", #"{"code":200}"#, #"{"code":0,"data":{}}"#, #"{"code":null}"#, #"{"code":"x"}"#, "[]"] {
            let error = try XCTUnwrap(failure(json))
            XCTAssertEqual(CollectorFailureCategory.categorize(error), .parse, json)
        }
    }

    func testAnAnswerWithLimitsIsReadWhateverItsCode() throws {
        let u = try usage(#"{"code":1001,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}]}}"#)
        XCTAssertEqual(u.remaining, 88)
    }

    func testAvailability() {
        let c = ZaiCollector()
        XCTAssertFalse(c.isAvailable(config: ProviderConfig(kind: .zai)))
        XCTAssertTrue(c.isAvailable(config: ProviderConfig(kind: .zai, apiKey: "test")))
    }
}

// MARK: - Kimi K2

final class KimiK2CollectorTests: XCTestCase {
    func testParseNestedData() throws {
        let json = """
        {"data":{"usage":{"total_credits_consumed":1000.50,"credits_remaining":500.25}}}
        """.data(using: .utf8)!
        let k = try KimiK2Collector.parseResponse(json)
        XCTAssertEqual(k.consumed, 1000.50, accuracy: 0.01)
        XCTAssertEqual(k.remaining, 500.25, accuracy: 0.01)
    }

    func testParseFlatResponse() throws {
        let json = """
        {"consumed":100.0,"remaining":400.0}
        """.data(using: .utf8)!
        let k = try KimiK2Collector.parseResponse(json)
        XCTAssertEqual(k.consumed, 100.0, accuracy: 0.01)
        XCTAssertEqual(k.remaining, 400.0, accuracy: 0.01)
    }

    func testParseNoFields() {
        let json = """
        {"data":{"other":"value"}}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try KimiK2Collector.parseResponse(json))
    }

    func testAvailability() {
        let c = KimiK2Collector()
        XCTAssertFalse(c.isAvailable(config: ProviderConfig(kind: .kimiK2)))
        XCTAssertTrue(c.isAvailable(config: ProviderConfig(kind: .kimiK2, apiKey: "key")))
    }
}

// MARK: - Kilo

final class KiloCollectorTests: XCTestCase {
    func testParseBatchResponse() throws {
        let json = """
        [{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":50000000,"balance_mUsd":25000000}]}}}},{"result":{"data":{"json":{"subscription":{"currentPeriodUsageUsd":25.0,"currentPeriodBaseCreditsUsd":50.0,"currentPeriodBonusCreditsUsd":10.0,"tier":"tier_49","nextBillingAt":"2026-05-02T00:00:00Z"}}}}}]
        """.data(using: .utf8)!
        let k = try KiloCollector.parseResponse(json)
        XCTAssertEqual(k.creditsTotalMuUsd, 50000000)
        XCTAssertEqual(k.creditsRemainingMuUsd, 25000000)
        XCTAssertEqual(k.subscriptionUsageUsd!, 25.0, accuracy: 0.01)
        XCTAssertEqual(k.subscriptionBaseUsd!, 50.0, accuracy: 0.01)
        XCTAssertEqual(k.tier, "tier_49")
        XCTAssertEqual(k.nextBillingAt, "2026-05-02T00:00:00Z")
    }

    func testParseCreditsOnly() throws {
        let json = """
        [{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":10000000,"balance_mUsd":10000000}]}}}}]
        """.data(using: .utf8)!
        let k = try KiloCollector.parseResponse(json)
        XCTAssertEqual(k.creditsTotalMuUsd, 10000000)
        XCTAssertNil(k.subscriptionUsageUsd)
    }

    func testParseInvalid() {
        XCTAssertThrowsError(try KiloCollector.parseResponse("not-array".data(using: .utf8)!))
    }

    func testAvailability() {
        let c = KiloCollector()
        XCTAssertFalse(c.isAvailable(config: ProviderConfig(kind: .kilo)))
        XCTAssertTrue(c.isAvailable(config: ProviderConfig(kind: .kilo, apiKey: "key")))
    }
}
#endif
