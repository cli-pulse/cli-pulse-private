#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 2026-12-08: the Gemini card reads Antigravity's limits with Antigravity's
/// login (`GeminiAntigravityQuota.swift`). All responses here are synthetic,
/// shaped like `loadCodeAssist` and `retrieveUserQuotaSummary` answers.
final class GeminiAntigravityQuotaTests: XCTestCase {

    private static let assist: [String: Any] = [
        "currentTier": ["id": "free-tier", "name": "Antigravity"],
        "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
        "cloudaicompanionProject": "synthetic-project-1",
    ]

    private static let summary: [String: Any] = [
        "description": "synthetic",
        "groups": [
            [
                "displayName": "Gemini Models",
                "buckets": [
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.61,
                     "resetTime": "2030-01-06T00:00:00Z"],
                    ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 1,
                     "resetTime": "2030-01-01T05:00:00Z"],
                ],
            ],
            [
                "displayName": "Claude and GPT models",
                "buckets": [
                    ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.9],
                    ["bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.25],
                ],
            ],
        ],
    ]

    private func json(_ object: Any) -> Data {
        // swiftlint:disable:next force_try
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func response(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - The two requests

    func test_fetch_asksAsAntigravity_andForTheProjectItWasGiven() async throws {
        let seen = Recorder()
        let quota = try await GeminiCollector.fetchAntigravityQuota(token: "synthetic-token") { request in
            seen.add(request)
            let path = request.url?.absoluteString ?? ""
            if path.hasSuffix("v1internal:loadCodeAssist") { return (self.json(Self.assist), self.response(request, 200)) }
            return (self.json(Self.summary), self.response(request, 200))
        }
        let requests = seen.all
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [
            "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        ])
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
            XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("antigravity/hub/") == true)
        }
        let assistBody = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[0].httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual((assistBody["metadata"] as? [String: String])?["ideType"], "ANTIGRAVITY")
        let summaryBody = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[1].httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(summaryBody["project"] as? String, "synthetic-project-1")

        XCTAssertEqual(quota.paidTierName, "Google AI Pro")
        XCTAssertEqual(quota.currentTierId, "free-tier")
        XCTAssertEqual(quota.buckets.count, 4)
    }

    func test_fetch_aRefusedTokenIsAnHTTPError() async {
        do {
            _ = try await GeminiCollector.fetchAntigravityQuota(token: "t") { request in
                (Data(), self.response(request, 401))
            }
            XCTFail("expected an error")
        } catch let CollectorError.httpError(status, _) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Reading the summary

    func test_parse_placesEachBucketByGroupAndWindow_inCardOrder() {
        let buckets = GeminiCollector.parseAntigravitySummary(Self.summary)
        XCTAssertEqual(buckets.map(\.group), [.gemini, .gemini, .claudeAndGPT, .claudeAndGPT])
        XCTAssertEqual(buckets.map(\.window), [.fiveHour, .weekly, .fiveHour, .weekly])
        XCTAssertEqual(buckets.map(\.remainingFraction), [1, 0.61, 0.25, 0.9])
        XCTAssertEqual(buckets[1].resetTime, "2030-01-06T00:00:00Z")
        XCTAssertNil(buckets[2].resetTime)
    }

    func test_parse_leavesOutWhatItCannotPlaceOrThatWasNotMeasured() {
        let buckets = GeminiCollector.parseAntigravitySummary([
            "response": [
                "groups": [
                    [
                        "displayName": "Gemini Models",
                        "buckets": [
                            ["bucketId": "x-weekly", "window": "weekly", "disabled": true, "remainingFraction": 0.1],
                            ["bucketId": "gemini-5h", "window": "5h"],
                            ["bucketId": "gemini-daily", "window": "daily", "remainingFraction": 0.2],
                            // Placed by its group's name, measured in the nested form.
                            ["bucketId": "other", "window": "weekly", "remaining": ["remainingFraction": 0.4]],
                            // The same group and window twice: the lower one stays.
                            ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.7],
                        ],
                    ],
                    [
                        "displayName": "Something else",
                        "buckets": [["bucketId": "y-5h", "window": "5h", "remainingFraction": 0.3]],
                    ],
                ],
            ],
        ])
        XCTAssertEqual(buckets, [
            GeminiCollector.AntigravityQuota.Bucket(group: .gemini, window: .weekly, remainingFraction: 0.4, resetTime: nil),
        ])
    }

    func test_parse_emptyOrUnknownShape_isNoBuckets() {
        XCTAssertEqual(GeminiCollector.parseAntigravitySummary([:]), [])
        XCTAssertEqual(GeminiCollector.parseAntigravitySummary(["groups": "nope"]), [])
    }

    // MARK: - The card

    func test_result_rowsNamesPlanAndHeadline() throws {
        let quota = GeminiCollector.AntigravityQuota(
            buckets: GeminiCollector.parseAntigravitySummary(Self.summary),
            paidTierName: "Google AI Pro",
            currentTierId: "free-tier"
        )
        let usage = try XCTUnwrap(GeminiCollector.buildAntigravityResult(quota).usage)
        XCTAssertEqual(usage.tiers.map(\.name), ["Gemini (5h)", "Gemini (Weekly)", "Claude & GPT (5h)", "Claude & GPT (Weekly)"])
        XCTAssertEqual(usage.tiers.map(\.remaining), [100, 61, 25, 90])
        XCTAssertEqual(usage.plan_type, "Google AI Pro")
        // The card is Gemini's: its headline is the tightest Gemini limit,
        // not the tighter Claude & GPT one.
        XCTAssertEqual(usage.remaining, 61)
        XCTAssertEqual(usage.reset_time, "2030-01-06T00:00:00Z")
        XCTAssertEqual(usage.provider, ProviderKind.gemini.rawValue)
    }

    func test_result_withoutGeminiLimits_headlinesTheTightestOfAll_andNamesTheFreeTier() throws {
        let quota = GeminiCollector.AntigravityQuota(
            buckets: [
                .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 0.5, resetTime: nil),
                .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0.2, resetTime: "r"),
            ],
            paidTierName: nil,
            currentTierId: "free-tier"
        )
        let usage = try XCTUnwrap(GeminiCollector.buildAntigravityResult(quota).usage)
        XCTAssertEqual(usage.remaining, 20)
        XCTAssertEqual(usage.reset_time, "r")
        XCTAssertEqual(usage.plan_type, "Free")
    }

    /// Stored in English, shown translated, and the weekly rows still contain
    /// "week" for `WatchRingMath.weeklyTier`.
    func test_tierNames_areTranslatedForDisplay() {
        for row in GeminiCollector.antigravityRows {
            XCTAssertNotEqual(L10n.quotaTier.localized(row.name.uppercased()), row.name.uppercased(), row.name)
        }
        XCTAssertEqual(GeminiCollector.antigravityRows.filter { $0.name.lowercased().contains("week") }.map(\.window),
                       [.weekly, .weekly])
    }

    // MARK: - The login

    func test_tokenCache_handsBackARenewedToken_onlyForTheLoginItRenewed() {
        let cache = AntigravityTokenCache()
        var login = GeminiCollector.GeminiCreds(source: .antigravity)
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
        fresherFile.accessToken = "agy-renewed"
        fresherFile.expiryDate = Date(timeIntervalSince1970: 9_000)
        XCTAssertEqual(cache.newest(fresherFile).accessToken, "agy-renewed", "agy renewed it later")

        var otherLogin = login
        otherLogin.refreshToken = "refresh-b"
        XCTAssertEqual(cache.newest(otherLogin).accessToken, "old", "a login agy replaced")
    }

    /// Antigravity's login comes before the Gemini CLI's, and CLI Pulse never
    /// writes into agy's token file.
    func test_collectorSource_prefersAntigravity_andNeverWritesItsFile() throws {
        let text = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/Collectors/GeminiCollector.swift"), encoding: .utf8)
        let readCredentials = try XCTUnwrap(text.range(of: "func readCredentials(config: ProviderConfig)"))
        let antigravity = try XCTUnwrap(text.range(of: "let antigravity = readAntigravityCredentials()",
                                                   range: readCredentials.upperBound..<text.endIndex))
        let geminiCLI = try XCTUnwrap(text.range(of: "let file = readFileCredentials()",
                                                 range: readCredentials.upperBound..<text.endIndex))
        XCTAssertLessThan(antigravity.lowerBound, geminiCLI.lowerBound)
        XCTAssertEqual(text.components(separatedBy: "SandboxFileAccess.write(").count - 1, 1,
                       "the Gemini CLI's file only")
        XCTAssertTrue(text.contains("if creds.source == .antigravity {"))
        XCTAssertTrue(text.contains("try await Self.fetchAntigravityQuota(token: token, load: Self.liveLoader)"))
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func add(_ request: URLRequest) { lock.withLock { requests.append(request) } }
    var all: [URLRequest] { lock.withLock { requests } }
}
#endif
