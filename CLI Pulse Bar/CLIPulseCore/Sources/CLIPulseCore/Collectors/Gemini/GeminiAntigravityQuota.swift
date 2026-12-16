#if os(macOS)
import Foundation

// 2026-12-08: Gemini's limits read through Antigravity's login.
//
// Google stopped serving the Gemini CLI to personal Google accounts in June
// 2026 and moved them to Antigravity (`agy`). With the Gemini CLI's login such
// an account only hears "no longer offered", and the Gemini card said so while
// the user was working in Antigravity every day. The limits that account works
// under are Antigravity's, which its own Model Quota screen shows in two
// groups, Gemini models and Claude and GPT models, each with a five-hour and a
// weekly limit. `retrieveUserQuotaSummary` returns those. `retrieveUserQuota`
// with an Antigravity token returns every model at 100%: a list of what may
// be used, not a measurement.
//
// Endpoints, client metadata and User-Agent as in CodexBar's
// `AntigravityRemoteUsageFetcher` (docs/antigravity.md, CodexBar 0.85).
extension GeminiCollector {

    /// What `retrieveUserQuotaSummary` measured, and the account's plan.
    struct AntigravityQuota: Sendable, Equatable {
        enum Group: Sendable, Equatable { case gemini, claudeAndGPT }
        enum Window: Sendable, Equatable { case fiveHour, weekly }

        struct Bucket: Sendable, Equatable {
            let group: Group
            let window: Window
            let remainingFraction: Double
            let resetTime: String?
        }

        let buckets: [Bucket]
        /// `paidTier.name` ("Google AI Pro"), else nil.
        let paidTierName: String?
        /// `currentTier.id` ("free-tier", …).
        let currentTierId: String?

        /// The plan as the card names it; nil when Google named none.
        var planName: String? {
            if let paidTierName, !paidTierName.isEmpty { return paidTierName }
            switch currentTierId {
            case "standard-tier": return "Paid"
            case "free-tier": return "Free"
            case "legacy-tier": return "Legacy"
            default: return nil
            }
        }
    }

    static let antigravityClientMetadata: [String: String] = [
        "ideType": "ANTIGRAVITY",
        "platform": "PLATFORM_UNSPECIFIED",
        "pluginType": "GEMINI",
    ]

    /// The product and version Google's own Antigravity Hub launcher sends.
    static var antigravityUserAgent: String {
        #if arch(arm64)
        return "antigravity/hub/2.38.0 darwin/arm64"
        #else
        return "antigravity/hub/2.38.0 darwin/amd64"
        #endif
    }

    /// `loadCodeAssist` (plan and project), then `retrieveUserQuotaSummary`,
    /// for one Antigravity access token. Static and loader-injected, like
    /// `fetchQuota`, so recorded responses run through exactly this code.
    static func fetchAntigravityQuota(token: String, load: DataLoader) async throws -> AntigravityQuota {
        let assist = try await antigravityPost(
            "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
            body: ["metadata": antigravityClientMetadata],
            token: token,
            load: load
        )
        let project = parseTierInfo(assist, hostedDomain: nil).projectId
        let summary = try await antigravityPost(
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            body: project.map { ["project": $0] } ?? [:],
            token: token,
            load: load
        )
        return AntigravityQuota(
            buckets: parseAntigravitySummary(summary),
            paidTierName: (assist["paidTier"] as? [String: Any])?["name"] as? String,
            currentTierId: (assist["currentTier"] as? [String: Any])?["id"] as? String
        )
    }

    private static func antigravityPost(
        _ endpoint: String,
        body: [String: Any],
        token: String,
        load: DataLoader
    ) async throws -> [String: Any] {
        guard let url = URL(string: endpoint) else { throw CollectorError.invalidURL(endpoint) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(antigravityUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await load(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CollectorError.httpError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, provider: "Gemini")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CollectorError.parseFailed("Antigravity: invalid JSON")
        }
        return json
    }

    /// The summary's buckets that carry a measurement, one per group and
    /// window (the lowest, should a group repeat one). A bucket is placed by
    /// its id (`gemini-5h`, `3p-weekly`, …), else by its group's and its own
    /// display names. Disabled buckets, buckets without a remaining fraction,
    /// and windows or groups this does not know are left out.
    static func parseAntigravitySummary(_ json: [String: Any]) -> [AntigravityQuota.Bucket] {
        let root = (json["response"] as? [String: Any]) ?? (json["summary"] as? [String: Any]) ?? json
        var lowest: [String: AntigravityQuota.Bucket] = [:]
        for group in root["groups"] as? [[String: Any]] ?? [] {
            let groupName = ((group["displayName"] ?? group["name"]) as? String ?? "").lowercased()
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                if bucket["disabled"] as? Bool == true { continue }
                let fraction = (bucket["remainingFraction"] as? NSNumber)
                    ?? ((bucket["remaining"] as? [String: Any])?["remainingFraction"] as? NSNumber)
                guard let fraction else { continue }
                let id = ((bucket["bucketId"] ?? bucket["id"]) as? String ?? "").lowercased()
                let windowName = (bucket["window"] as? String ?? "").lowercased()
                let window: AntigravityQuota.Window
                if windowName == "5h" || id.hasSuffix("-5h") {
                    window = .fiveHour
                } else if windowName == "weekly" || id.hasSuffix("-weekly") {
                    window = .weekly
                } else {
                    continue
                }
                let place: AntigravityQuota.Group
                if id.hasPrefix("gemini-") {
                    place = .gemini
                } else if id.hasPrefix("3p-") {
                    place = .claudeAndGPT
                } else if groupName.contains("gemini") {
                    place = .gemini
                } else if groupName.contains("claude") || groupName.contains("gpt") {
                    place = .claudeAndGPT
                } else {
                    continue
                }
                let found = AntigravityQuota.Bucket(
                    group: place,
                    window: window,
                    remainingFraction: min(max(fraction.doubleValue, 0), 1),
                    resetTime: bucket["resetTime"] as? String
                )
                let key = "\(place)-\(window)"
                if let kept = lowest[key], kept.remainingFraction <= found.remainingFraction { continue }
                lowest[key] = found
            }
        }
        return antigravityRows.compactMap { lowest["\($0.group)-\($0.window)"] }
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
            plan_type: quota.planName ?? "Unknown",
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

/// An access token CLI Pulse renewed for Antigravity's login, kept in this
/// process's memory. Until 2026-12-08 it was written into `agy`'s own token
/// file; CLI Pulse no longer writes there. Kept under the refresh token it was
/// renewed with, so a login `agy` replaces is never paired with it.
final class AntigravityTokenCache: @unchecked Sendable {
    static let shared = AntigravityTokenCache()

    private let lock = NSLock()
    private var renewedFrom: String?
    private var renewed: GeminiCollector.GeminiCreds?

    func keep(_ refreshed: GeminiCollector.GeminiCreds, renewing login: GeminiCollector.GeminiCreds) {
        guard let refreshToken = login.refreshToken, refreshed.accessToken != nil else { return }
        lock.withLock {
            renewedFrom = refreshToken
            renewed = refreshed
        }
    }

    /// `login`, or the token kept for it when that one expires later.
    func newest(_ login: GeminiCollector.GeminiCreds) -> GeminiCollector.GeminiCreds {
        lock.withLock {
            guard let renewed, let refreshToken = login.refreshToken, refreshToken == renewedFrom,
                  let keptExpiry = renewed.expiryDate,
                  keptExpiry > (login.expiryDate ?? .distantPast)
            else { return login }
            var newer = login
            newer.accessToken = renewed.accessToken
            newer.expiryDate = keptExpiry
            return newer
        }
    }
}
#endif
