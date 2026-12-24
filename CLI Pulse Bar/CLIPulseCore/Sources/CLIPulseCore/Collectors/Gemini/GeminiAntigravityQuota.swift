#if os(macOS)
import Foundation

// 2026-12-08: Antigravity's limits, on the Gemini card.
//
// Google stopped serving the Gemini CLI to personal Google accounts in June
// 2026 and moved them to Antigravity (`agy`). The limits such an account works
// under are Antigravity's, which its own Model Quota screen shows in two
// groups, Gemini models and Claude and GPT models, each with a five-hour and a
// weekly limit.
//
// 1.65.1 and 1.66 asked Google for them with Antigravity's own sign-in. 1.67
// does not use that sign-in: Antigravity's own command gives them, when the
// user asks (`AntigravityUsageReader`). This is what they are, and the card
// made from them.
extension GeminiCollector {

    /// Antigravity's limits, as one reading found them.
    struct AntigravityQuota: Sendable, Equatable {
        // Kept by name (`AntigravityReading`): do not rename.
        enum Group: String, Codable, Sendable { case gemini, claudeAndGPT }
        enum Window: String, Codable, Sendable {
            case fiveHour, weekly

            var length: TimeInterval { self == .fiveHour ? 5 * 3600 : 7 * 24 * 3600 }
        }

        struct Bucket: Codable, Sendable, Equatable {
            let group: Group
            let window: Window
            let remainingFraction: Double
            let resetTime: String?
        }

        let buckets: [Bucket]
    }

    /// The card's rows, in this order, and the English tier name each is
    /// stored under (`L10n.quotaTier.localized` shows it).
    static let antigravityRows: [(group: AntigravityQuota.Group, window: AntigravityQuota.Window, name: String)] = [
        (.gemini, .fiveHour, "Gemini (5h)"),
        (.gemini, .weekly, "Gemini (Weekly)"),
        (.claudeAndGPT, .fiveHour, "Claude & GPT (5h)"),
        (.claudeAndGPT, .weekly, "Claude & GPT (Weekly)"),
    ]

    /// The Gemini card from Antigravity's limits. Its headline is the
    /// tightest Gemini limit (the card is Gemini's), else the tightest of all.
    /// No plan: Antigravity's limits do not name one.
    static func buildAntigravityResult(_ quota: AntigravityQuota) -> CollectorResult {
        let rows: [(bucket: AntigravityQuota.Bucket, tier: TierDTO)] = quota.buckets.compactMap { bucket in
            guard let row = antigravityRows.first(where: { $0.group == bucket.group && $0.window == bucket.window })
            else { return nil }
            return (bucket, TierDTO(
                name: row.name,
                quota: 100,
                remaining: max(0, Int(bucket.remainingFraction * 100)),
                reset_time: bucket.resetTime
            ))
        }
        let gemini = rows.filter { $0.bucket.group == .gemini }
        let headline = (gemini.isEmpty ? rows : gemini).min { $0.tier.remaining < $1.tier.remaining }
        let overallRemaining = headline?.tier.remaining ?? 100
        let usage = ProviderUsage(
            provider: ProviderKind.gemini.rawValue,
            today_usage: 100 - overallRemaining,
            week_usage: 100 - overallRemaining,
            estimated_cost_today: 0,
            estimated_cost_week: 0,
            cost_status_today: "Unavailable",
            cost_status_week: "Unavailable",
            quota: 100,
            remaining: overallRemaining,
            plan_type: nil,
            reset_time: headline?.tier.reset_time,
            tiers: rows.map(\.tier),
            status_text: "\(100 - overallRemaining)% used",
            trend: [],
            recent_sessions: [],
            recent_errors: [],
            metadata: ProviderMetadata(
                display_name: "Gemini",
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )
        )
        return CollectorResult(usage: usage, dataKind: .quota)
    }
}
#endif
