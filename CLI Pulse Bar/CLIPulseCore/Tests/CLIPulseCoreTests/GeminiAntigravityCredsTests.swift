#if os(macOS)
import XCTest
@testable import CLIPulseCore
import Foundation

/// v1.32.x — file-based gemini-cli tokens were declared "un-refreshable"
/// (false — the public installed-app client refreshes them). These tests cover
/// the pure pieces of that: the form encoder, the shape of the embedded public
/// client secret, and the quota parsing. 1.67: Antigravity's token is no longer
/// read, so its parser and its client are gone (`GeminiWithAntigravityTests`).
final class GeminiAntigravityCredsTests: XCTestCase {

    // MARK: - Form URL encoding (refresh body)

    func test_formURLEncode_escapesReservedTokenChars() {
        // A real refresh_token contains '/', '+', '='. In the value they must
        // all be percent-encoded; the only literal '=' is the key/value join.
        let encoded = GeminiCollector.formURLEncode(["refresh_token": "1//0e+ab=cd/ef"])
        XCTAssertEqual(encoded, "refresh_token=1%2F%2F0e%2Bab%3Dcd%2Fef")
    }

    func test_formURLEncode_joinsPairsWithAmpersand() {
        let encoded = GeminiCollector.formURLEncode(["grant_type": "refresh_token"])
        XCTAssertEqual(encoded, "grant_type=refresh_token")
    }

    // MARK: - Embedded public client secret (split-literal reassembly)

    func test_publicClientSecret_reassemblesToValidShape() {
        // Guards against a typo in the split string literals. This is a public
        // installed-app secret (GOCSPX-, 35 chars) — assert shape only, never
        // embed the full literal here (keeps the scanner quiet too).
        let secret = GeminiOAuthClient.cliSecret
        XCTAssertTrue(secret.hasPrefix("GOCSPX-"))
        XCTAssertEqual(secret.count, 35)
        XCTAssertFalse(secret.contains(" "))
        XCTAssertTrue(GeminiOAuthClient.cliId.hasSuffix(".apps.googleusercontent.com"))
    }

    // MARK: - Quota bucket parsing (the 3.1 Pro models agy reports)

    // MARK: - buildResult mapping (family grouping + lowest-fraction + display math)

    func test_buildResult_groupsFamiliesKeepsLowestAndMapsPlan() {
        let collector = GeminiCollector()
        let r = "2026-06-22T15:00:00Z"
        let buckets = [
            GeminiCollector.QuotaBucket(modelId: "gemini-3.1-pro-preview",  remainingFraction: 0.30, resetTime: r),
            GeminiCollector.QuotaBucket(modelId: "gemini-3-pro-preview",    remainingFraction: 0.55, resetTime: r),  // same family, higher
            GeminiCollector.QuotaBucket(modelId: "gemini-3-flash-preview",  remainingFraction: 0.80, resetTime: r),
            GeminiCollector.QuotaBucket(modelId: "gemini-3.1-flash-lite",   remainingFraction: 0.95, resetTime: r),
        ]
        let tier = GeminiCollector.TierInfo(tierId: "standard-tier", projectId: "p")
        let u = collector.buildResult(buckets: buckets, tierInfo: tier).usage

        XCTAssertEqual(u.plan_type, "Paid")  // standard-tier → Paid
        // Pro family keeps the LOWEST of its two buckets (0.30 → 30%).
        XCTAssertEqual(u.tiers.first { $0.name == "Pro" }?.remaining, 30)
        XCTAssertEqual(u.tiers.first { $0.name == "Flash" }?.remaining, 80)
        XCTAssertEqual(u.tiers.first { $0.name == "Flash Lite" }?.remaining, 95)
        // Tier order: Pro, Flash, Flash Lite (the preferred order).
        XCTAssertEqual(u.tiers.map(\.name), ["Pro", "Flash", "Flash Lite"])
        // Overall = the primary (Pro) family.
        XCTAssertEqual(u.remaining, 30)
        XCTAssertEqual(u.status_text, "70% used")
    }

    func test_buildResult_freeTierAndEmptyBuckets() {
        let collector = GeminiCollector()
        let free = collector.buildResult(
            buckets: [GeminiCollector.QuotaBucket(modelId: "gemini-2.5-flash", remainingFraction: 1.0, resetTime: nil)],
            tierInfo: GeminiCollector.TierInfo(tierId: "free-tier", projectId: "p")).usage
        XCTAssertEqual(free.plan_type, "Free")
        XCTAssertEqual(free.tiers.first { $0.name == "Flash" }?.remaining, 100)

        // No buckets → no tiers, defaults to 100% remaining (not a crash).
        let empty = collector.buildResult(buckets: [], tierInfo: nil).usage
        XCTAssertTrue(empty.tiers.isEmpty)
        XCTAssertEqual(empty.remaining, 100)
        XCTAssertEqual(empty.plan_type, "Unknown")
    }

    func test_parseQuota_handlesGemini31PreviewModels() throws {
        let json = """
        {"buckets":[
          {"modelId":"gemini-3.1-pro-preview","tokenType":"REQUESTS","remainingFraction":0.42,"resetTime":"2026-06-22T15:07:33Z"},
          {"modelId":"gemini-3-flash-preview","tokenType":"REQUESTS","remainingFraction":1.0,"resetTime":"2026-06-22T15:07:33Z"},
          {"modelId":"gemini-3.1-flash-lite","tokenType":"REQUESTS","remainingFraction":0.9,"resetTime":"2026-06-22T15:07:33Z"}
        ]}
        """
        let buckets = try GeminiCollector.parseQuota(Data(json.utf8))
        XCTAssertEqual(buckets.count, 3)
        let pro = try XCTUnwrap(buckets.first { $0.modelId == "gemini-3.1-pro-preview" })
        XCTAssertEqual(pro.remainingFraction, 0.42, accuracy: 0.001)
    }
}
#endif
