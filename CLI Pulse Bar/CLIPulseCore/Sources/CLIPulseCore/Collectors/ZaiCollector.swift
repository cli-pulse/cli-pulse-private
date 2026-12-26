#if os(macOS)
import Foundation

/// Fetches quota/limit data from z.ai via REST API.
///
/// Endpoint: `GET https://api.z.ai/api/monitor/usage/quota/limit`
/// Auth: Bearer token from `Z_AI_API_KEY` env var or `config.apiKey`.
/// Regional: supports `Z_AI_API_HOST` override for BigModel CN.
public struct ZaiCollector: ProviderCollector, Sendable {
    public let kind = ProviderKind.zai

    public func isAvailable(config: ProviderConfig) -> Bool {
        resolveToken(config: config) != nil
    }

    public func collect(config: ProviderConfig) async throws -> CollectorResult {
        guard let token = resolveToken(config: config) else {
            throw CollectorError.missingCredentials(CredentialProblem("z.ai", .noAPIKey))
        }
        let data = try await fetchQuota(token: token)
        let parsed = try ZaiCollector.parseResponse(data)
        return buildResult(parsed)
    }

    private func resolveToken(config: ProviderConfig) -> String? {
        if let k = config.apiKey, !k.isEmpty { return k }
        if let k = ProcessInfo.processInfo.environment["Z_AI_API_KEY"], !k.isEmpty { return k }
        return nil
    }

    private func fetchQuota(token: String) async throws -> Data {
        let fullURL: String
        if let override = ProcessInfo.processInfo.environment["Z_AI_QUOTA_URL"], !override.isEmpty {
            fullURL = override
        } else {
            let host = ProcessInfo.processInfo.environment["Z_AI_API_HOST"] ?? "api.z.ai"
            fullURL = "https://\(host)/api/monitor/usage/quota/limit"
        }
        guard let url = URL(string: fullURL) else { throw CollectorError.invalidURL(fullURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await CredentialedURLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CollectorError.httpError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, provider: "z.ai")
        }
        return data
    }

    // MARK: - Parsing

    /// One limit of the answer. The endpoint is not documented; the fields mean what
    /// z.ai's own usage plugin (`zai-org/zai-coding-plugins`, glm-plan-usage) and its
    /// plan page take them for. Any of the numbers may be missing.
    struct ZaiLimit: Sendable {
        let type: String            // TOKENS_LIMIT, CREDIT_LIMIT, TIME_LIMIT
        let unit: Int?              // 3 = hours, 6 = weeks; TIME_LIMIT's 5 is the month
        let number: Int?            // how many of them
        let total: Double?          // `usage`: the whole allowance
        let used: Double?           // `currentValue`
        let remaining: Double?
        let percentage: Double?     // used, 0...100
        let nextResetTime: Date?
    }

    struct ZaiUsage: Sendable {
        let limits: [ZaiLimit]
        let planName: String?
    }

    static func parseResponse(_ data: Data) throws -> ZaiUsage {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let inner = json?["data"] as? [String: Any],
              let limitsArr = inner["limits"] as? [[String: Any]] else {
            throw refusal(code: json?["code"])
                ?? CollectorError.parseFailed("z.ai: unexpected response structure")
        }

        let planName = inner["planName"] as? String
            ?? inner["plan"] as? String
            ?? inner["plan_type"] as? String
            ?? (inner["level"] as? String)?.capitalized

        let limits = limitsArr.compactMap { l -> ZaiLimit? in
            guard let type = l["type"] as? String else { return nil }
            var resetDate: Date? = nil
            if let ms = number(l["nextResetTime"]), ms > 0 {
                resetDate = Date(timeIntervalSince1970: ms / 1000.0)
            }
            return ZaiLimit(type: type,
                            unit: number(l["unit"]).map { Int($0) },
                            number: number(l["number"]).map { Int($0) },
                            total: number(l["usage"]),
                            used: number(l["currentValue"]),
                            remaining: number(l["remaining"]),
                            percentage: number(l["percentage"]),
                            nextResetTime: resetDate)
        }

        return ZaiUsage(limits: limits, planName: planName)
    }

    /// 1.68: z.ai can answer HTTP 200 and still refuse, with a code of its own
    /// where the limits would be. 1000 to 1005 are its sign-in errors; 401 is
    /// the HTTP status repeated in the answer. The message beside the code is
    /// neither shown nor logged: it may repeat part of the request.
    private static func refusal(code: Any?) -> CollectorError? {
        guard let code = number(code).map({ Int($0) }), code != 0, code != 200 else { return nil }
        if code == 401 || (1000...1005).contains(code) {
            return .notSignedIn(CredentialProblem(nil, .credentialsRejectedBy("z.ai")))
        }
        return .errorCode(code, provider: "z.ai")
    }

    /// A JSON number, or a string that holds one. Anything too large to be a real
    /// figure is no figure, so the conversions to `Int` here cannot trap.
    private static func number(_ value: Any?) -> Double? {
        let parsed = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let parsed, abs(parsed) < 1e15 else { return nil }
        return parsed
    }

    /// A limit as one bar.
    private struct Window {
        let type: String
        let name: String
        let minutes: Int?
        let rank: Int               // order on the card; the first is the headline
        let quota: Int
        let remaining: Int
        let isPercent: Bool         // z.ai sent a share only, so `quota` is 100
        let reset: Date?

        var used: Int { quota - remaining }
        /// The rule of the bars and the quota alert, so the status line says the same.
        var percentLeft: Int { QuotaPercent.usedAndLeft(quota: quota, remaining: remaining)?.left ?? 0 }

        /// nil when z.ai sent neither counts nor a percentage: nobody measured it.
        init?(_ limit: ZaiLimit) {
            if let total = limit.total, total >= 1,
               let used = limit.used ?? limit.remaining.map({ total - $0 }) {
                quota = Int(total.rounded())
                remaining = min(max(Int((total - used).rounded()), 0), quota)
                isPercent = false
            } else if let percentage = limit.percentage {
                quota = 100
                remaining = min(max(Int((100 - percentage).rounded()), 0), 100)
                isPercent = true
            } else {
                return nil
            }
            // Plain assignments: scripts/check_quota_tier_names.py reads the names here.
            switch (limit.type, limit.unit, limit.number) {
            case ("TOKENS_LIMIT", 3, 5), ("CREDIT_LIMIT", 3, 5):
                name = "5h Window"; minutes = 300; rank = 0
            case ("TOKENS_LIMIT", 6, 1), ("CREDIT_LIMIT", 6, 1):
                name = "Weekly"; minutes = 10080; rank = 1
            case ("TOKENS_LIMIT", _, _):
                name = "Tokens"; minutes = nil; rank = 2
            case ("CREDIT_LIMIT", _, _):
                name = "Credits"; minutes = nil; rank = 2
            case ("TIME_LIMIT", _, _):
                name = "Time"; minutes = nil; rank = 3
            default:
                name = limit.type; minutes = nil; rank = 4
            }
            type = limit.type
            reset = limit.nextResetTime
        }
    }

    func buildResult(_ z: ZaiUsage) -> CollectorResult {
        let iso = sharedISO8601Formatter
        var windows = z.limits.compactMap(Window.init)
        // A plan that counts credits is limited by them alone, as on z.ai's plan page.
        if windows.contains(where: { $0.type == "CREDIT_LIMIT" }) {
            windows.removeAll { $0.type == "TOKENS_LIMIT" }
        }
        windows = (0...4).flatMap { rank in windows.filter { $0.rank == rank } }

        let tiers = windows.map {
            TierDTO(name: $0.name, quota: $0.quota, remaining: $0.remaining,
                    reset_time: $0.reset.map { iso.string(from: $0) },
                    windowMinutes: $0.minutes, role: nil)
        }
        let primary = windows.first
        let usage = ProviderUsage(
            provider: ProviderKind.zai.rawValue,
            today_usage: primary?.used ?? 0, week_usage: primary?.used ?? 0,
            estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: primary?.quota, remaining: primary?.remaining,
            plan_type: z.planName, reset_time: primary?.reset.map { iso.string(from: $0) },
            tiers: tiers,
            status_text: primary.map { Self.statusText($0, in: windows) } ?? "Unknown",
            trend: [], recent_sessions: [], recent_errors: [],
            metadata: ProviderMetadata(display_name: "z.ai", category: "cloud",
                                       supports_exact_cost: false, supports_quota: true))
        return CollectorResult(usage: usage, dataKind: .quota)
    }

    private static func statusText(_ first: Window, in windows: [Window]) -> String {
        if first.minutes == 300, let weekly = windows.first(where: { $0.minutes == 10080 }) {
            return CollectorStatusText.join([
                CollectorStatusText.windowPercentLeft(.fiveHour, first.percentLeft),
                CollectorStatusText.windowPercentLeft(.weekly, weekly.percentLeft),
            ])
        }
        guard first.isPercent else { return CollectorStatusText.usedOf("\(first.used)", "\(first.quota)") }
        switch first.minutes {
        case 300: return CollectorStatusText.windowPercentLeft(.fiveHour, first.percentLeft)
        case 10080: return CollectorStatusText.windowPercentLeft(.weekly, first.percentLeft)
        default: return CollectorStatusText.percentLeft(first.percentLeft)
        }
    }
}
#endif
