#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 2026-12-08: the Gemini card made from Antigravity's limits
/// (`GeminiAntigravityQuota.swift`). Every figure here is invented.
final class GeminiAntigravityQuotaTests: XCTestCase {

    private static let buckets: [GeminiCollector.AntigravityQuota.Bucket] = [
        .init(group: .gemini, window: .fiveHour, remainingFraction: 1, resetTime: "2030-01-01T05:00:00Z"),
        .init(group: .gemini, window: .weekly, remainingFraction: 0.61, resetTime: "2030-01-06T00:00:00Z"),
        .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 0.25, resetTime: nil),
        .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0.9, resetTime: nil),
    ]

    // MARK: - The card

    func test_result_rowsNamesAndHeadline() {
        let usage = GeminiCollector.buildAntigravityResult(.init(buckets: Self.buckets)).usage
        XCTAssertEqual(usage.tiers.map(\.name), ["Gemini (5h)", "Gemini (Weekly)", "Claude & GPT (5h)", "Claude & GPT (Weekly)"])
        XCTAssertEqual(usage.tiers.map(\.remaining), [100, 61, 25, 90])
        XCTAssertNil(usage.plan_type, "the limits name no plan")
        // The card is Gemini's: its headline is the tightest Gemini limit,
        // not the tighter Claude & GPT one.
        XCTAssertEqual(usage.remaining, 61)
        XCTAssertEqual(usage.reset_time, "2030-01-06T00:00:00Z")
        XCTAssertEqual(usage.provider, ProviderKind.gemini.rawValue)
    }

    func test_result_withoutGeminiLimits_headlinesTheTightestOfAll() {
        let quota = GeminiCollector.AntigravityQuota(
            buckets: [
                .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 0.5, resetTime: nil),
                .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0.2, resetTime: "r"),
            ]
        )
        let usage = GeminiCollector.buildAntigravityResult(quota).usage
        XCTAssertEqual(usage.remaining, 20)
        XCTAssertEqual(usage.reset_time, "r")
    }

    /// Stored in English, shown translated, and the weekly rows still contain
    /// "week" for `WatchRingMath.weeklyTier`.
    func test_tierNames_areTranslatedForDisplay() {
        for row in GeminiCollector.antigravityRows {
            XCTAssertNotEqual(L10n.quotaTier.localized(row.name.uppercased()), row.name.uppercased(), row.name)
        }
        XCTAssertEqual(GeminiCollector.antigravityRows.filter { $0.name.lowercased().contains("week") }.map(\.window),
                       [.weekly, .weekly])
        // The names every device knows them by.
        XCTAssertEqual(GeminiCollector.antigravityRows.map(\.name), AntigravityLimits.tierNames)
        XCTAssertEqual(GeminiCollector.antigravityRows.filter { $0.group == .gemini }.map(\.name),
                       AntigravityLimits.geminiNames)
    }

    // MARK: - The login

    func test_tokenCache_handsBackARenewedToken_onlyForTheLoginItRenewed() {
        let cache = RenewedGeminiTokenCache()
        var login = GeminiCollector.GeminiCreds(source: .file)
        login.accessToken = "old"
        login.refreshToken = "refresh-a"
        login.expiryDate = Date(timeIntervalSince1970: 1_000)
        var renewed = login
        renewed.accessToken = "new"
        renewed.expiryDate = Date(timeIntervalSince1970: 5_000)

        XCTAssertEqual(cache.newest(login).accessToken, "old", "nothing kept yet")
        cache.keep(renewed, renewing: login)
        XCTAssertEqual(cache.newest(login).accessToken, "new")
        XCTAssertEqual(cache.newest(login).expiryDate, renewed.expiryDate)

        var fresherFile = login
        fresherFile.accessToken = "cli-renewed"
        fresherFile.expiryDate = Date(timeIntervalSince1970: 9_000)
        XCTAssertEqual(cache.newest(fresherFile).accessToken, "cli-renewed", "the CLI renewed it later")

        var otherLogin = login
        otherLogin.refreshToken = "refresh-b"
        XCTAssertEqual(cache.newest(otherLogin).accessToken, "old", "a login the CLI replaced")
    }
}
#endif
