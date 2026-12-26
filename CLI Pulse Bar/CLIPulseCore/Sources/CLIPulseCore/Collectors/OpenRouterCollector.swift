#if os(macOS)
import Foundation

/// Fetches real credit balance and usage from OpenRouter's API.
///
/// Endpoints:
///   GET https://openrouter.ai/api/v1/credits  → { data: { total_credits, total_usage } }
///   GET https://openrouter.ai/api/v1/key      → { data: { limit, usage, rate_limit } }
///
/// Requires: `config.apiKey` set to a valid OpenRouter API key.
public struct OpenRouterCollector: ProviderCollector, Sendable {
    public let kind = ProviderKind.openRouter

    public func isAvailable(config: ProviderConfig) -> Bool {
        guard let key = config.apiKey, !key.isEmpty else { return false }
        return true
    }

    public func collect(config: ProviderConfig) async throws -> CollectorResult {
        guard let apiKey = config.apiKey, !apiKey.isEmpty else {
            throw CollectorError.missingCredentials(CredentialProblem(nil, .apiKeyNotConfigured("OpenRouter")))
        }

        let baseURL = ProcessInfo.processInfo.environment["OPENROUTER_API_URL"]
            ?? "https://openrouter.ai/api/v1"

        // Fetch credits (primary)
        let credits = try await fetchCredits(baseURL: baseURL, apiKey: apiKey)

        // Fetch key info (optional — short timeout, non-fatal)
        let keyInfo = try? await fetchKeyInfo(baseURL: baseURL, apiKey: apiKey)

        return buildResult(credits: credits, keyInfo: keyInfo)
    }

    // MARK: - API calls

    private func fetchCredits(baseURL: String, apiKey: String) async throws -> CreditsResponse {
        guard let url = URL(string: "\(baseURL)/credits") else {
            throw CollectorError.invalidURL("\(baseURL)/credits")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15

        let (data, response) = try await CredentialedURLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CollectorError.httpError(status: status, provider: "OpenRouter")
        }
        return try OpenRouterCollector.parseCredits(data)
    }

    private func fetchKeyInfo(baseURL: String, apiKey: String) async throws -> KeyResponse {
        guard let url = URL(string: "\(baseURL)/key") else {
            throw CollectorError.invalidURL("\(baseURL)/key")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 3

        let (data, response) = try await CredentialedURLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CollectorError.httpError(status: status, provider: "OpenRouter")
        }
        return try OpenRouterCollector.parseKeyInfo(data)
    }

    // MARK: - Parsing (internal for testing)

    struct CreditsResponse: Sendable {
        let totalCredits: Double
        let totalUsage: Double
        var balance: Double { max(0, totalCredits - totalUsage) }
    }

    struct KeyResponse: Sendable {
        let limit: Double?
        let usage: Double?
        let rateLimitRequests: Int?
        let rateLimitInterval: String?
    }

    static func parseCredits(_ data: Data) throws -> CreditsResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["data"] as? [String: Any] else {
            throw CollectorError.parseFailed("OpenRouter credits: unexpected JSON structure")
        }
        let totalCredits = (inner["total_credits"] as? NSNumber)?.doubleValue ?? 0
        let totalUsage = (inner["total_usage"] as? NSNumber)?.doubleValue ?? 0
        return CreditsResponse(totalCredits: totalCredits, totalUsage: totalUsage)
    }

    static func parseKeyInfo(_ data: Data) throws -> KeyResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["data"] as? [String: Any] else {
            throw CollectorError.parseFailed("OpenRouter key: unexpected JSON structure")
        }
        let limit = (inner["limit"] as? NSNumber)?.doubleValue
        let usage = (inner["usage"] as? NSNumber)?.doubleValue
        let rateLimit = inner["rate_limit"] as? [String: Any]
        return KeyResponse(
            limit: limit,
            usage: usage,
            rateLimitRequests: rateLimit?["requests"] as? Int,
            rateLimitInterval: rateLimit?["interval"] as? String
        )
    }

    // MARK: - Result building

    func buildResult(credits: CreditsResponse, keyInfo: KeyResponse?) -> CollectorResult {
        // Convert dollar credits to integer "token equivalent" for display compatibility.
        // Multiply by 100_000 so $1.00 = 100,000 units — matches the scale of token counts
        // shown for other providers in the UI.
        let scale = 100_000.0
        let quotaUnits = Int(credits.totalCredits * scale)
        let remainingUnits = Int(credits.balance * scale)
        let usedUnits = Int(credits.totalUsage * scale)

        func usd(_ value: Double) -> String { String(format: "$%.2f", value) }
        var statusText = CollectorStatusText.usedOf(usd(credits.totalUsage), usd(credits.totalCredits))

        var tiers: [TierDTO] = []
        tiers.append(TierDTO(
            name: "Credits",
            quota: quotaUnits,
            remaining: remainingUnits,
            reset_time: nil  // OpenRouter credits don't reset on a schedule
        ))

        // If key-level limit exists, add as a separate tier
        if let keyLimit = keyInfo?.limit, keyLimit > 0 {
            let keyUsage = keyInfo?.usage ?? 0
            let keyRemaining = max(0, keyLimit - keyUsage)
            tiers.append(TierDTO(
                name: "Key Limit",
                quota: Int(keyLimit * scale),
                remaining: Int(keyRemaining * scale),
                reset_time: nil
            ))
            // A key's limit without bought credits: the limit is what is used.
            if credits.totalCredits <= 0 { statusText = CollectorStatusText.usedOf(usd(keyUsage), usd(keyLimit)) }
        }

        let usage = ProviderUsage(
            provider: ProviderKind.openRouter.rawValue,
            today_usage: usedUnits,
            week_usage: usedUnits,
            estimated_cost_today: credits.totalUsage,
            estimated_cost_week: credits.totalUsage,
            cost_status_today: "Exact",
            cost_status_week: "Exact",
            quota: quotaUnits,
            remaining: remainingUnits,
            plan_type: "Credits",
            reset_time: nil,
            tiers: tiers,
            status_text: statusText,
            trend: [],
            recent_sessions: [],
            recent_errors: [],
            metadata: ProviderMetadata(
                display_name: "OpenRouter",
                category: "aggregator",
                supports_exact_cost: true,
                supports_quota: true
            )
        )

        return CollectorResult(usage: usage, dataKind: .credits)
    }
}

// MARK: - Collector errors

public enum CollectorError: LocalizedError, Sendable {
    case missingCredentials(CredentialProblem)
    case invalidURL(String)
    case httpError(status: Int, provider: String)
    /// The provider answered with an error code of its own, which is no HTTP
    /// status and must not be shown as one.
    case errorCode(Int, provider: String)
    case parseFailed(String)
    /// The credential resolved but the upstream rejected it as unauthenticated
    /// (HTTP 401/403) — e.g. an expired browser session cookie. Distinct from
    /// `missingCredentials` (nothing to send) and `httpError` (generic) so the
    /// UI can tell the user to sign in again rather than showing a raw status.
    case notSignedIn(CredentialProblem)
    /// v1.16 §2.2: error that should be skipped silently by the
    /// collector dispatcher (no error log) — used for repeated OAuth
    /// refresh failures that fire every collector tick once a refresh
    /// token has expired. The first failure logs normally; subsequent
    /// failures within the backoff window (1h) throw this case so the
    /// dispatcher knows not to spam.
    case silentBackoff(CredentialProblem)
    /// The request worked and the account has nothing to measure — a setup
    /// problem the user can fix. These used to be `parseFailed` with an English
    /// sentence as the payload, so Test Connection called a configuration
    /// problem a parse failure, in two languages at once.
    case noData(provider: String, reason: NoDataReason)
    /// The provider stopped serving this kind of account through the client
    /// we read it with. Not an authentication failure: signing in again gets
    /// the same answer, so it must not be reported as one.
    case retired(RetiredReason)

    public enum NoDataReason: Sendable {
        case noProjectsForKey
        case noQuotaForProject
    }

    public enum RetiredReason: Sendable {
        /// Google's June 2026 shutdown of Gemini CLI for personal Google
        /// accounts (`GeminiConsumerTierShutdown`).
        case geminiCLIPersonalAccounts
    }

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let problem): return problem.localizedText
        case .invalidURL(let url): return L10n.collectorError.invalidURL(url)
        case .httpError(let status, let provider): return L10n.collectorError.httpStatus(provider, status)
        case .errorCode(let code, let provider): return L10n.collectorError.errorCode(provider, code)
        case .parseFailed(let msg): return L10n.collectorError.parseFailed(msg)
        case .notSignedIn(let problem): return problem.localizedText
        case .silentBackoff(let problem): return problem.localizedText
        case .noData(let provider, let reason): return Self.noDataText(provider, reason, english: false)
        case .retired(let reason): return Self.retiredText(reason, english: false)
        }
    }

    /// English, for log lines. `localizedDescription` follows the UI language, and a
    /// log written in Chinese on one Mac cannot be grepped against one written in
    /// English on another.
    public var logText: String {
        switch self {
        case .missingCredentials(let problem), .notSignedIn(let problem), .silentBackoff(let problem):
            return problem.englishText
        case .invalidURL(let url): return L10n.collectorError.invalidURL(url, english: true)
        case .httpError(let status, let provider): return L10n.collectorError.httpStatus(provider, status, english: true)
        case .errorCode(let code, let provider): return L10n.collectorError.errorCode(provider, code, english: true)
        case .parseFailed(let msg): return L10n.collectorError.parseFailed(msg, english: true)
        case .noData(let provider, let reason): return Self.noDataText(provider, reason, english: true)
        case .retired(let reason): return Self.retiredText(reason, english: true)
        }
    }

    private static func noDataText(_ provider: String, _ reason: NoDataReason, english: Bool) -> String {
        switch reason {
        case .noProjectsForKey: return L10n.collectorError.noProjectsForKey(provider, english: english)
        case .noQuotaForProject: return L10n.collectorError.noQuotaForProject(provider, english: english)
        }
    }

    private static func retiredText(_ reason: RetiredReason, english: Bool) -> String {
        switch reason {
        case .geminiCLIPersonalAccounts:
            return L10n.collectorError.geminiCLIPersonalAccountsRetired(english: english)
        }
    }

    /// English text for any error bound for a log: a `CollectorError`'s own
    /// `logText`, otherwise the error's description.
    public static func logText(for error: Error) -> String {
        if let notReady = error as? CollectorNotReadyFailure {
            // The reason, and the failure the run actually ended with: the
            // user-facing sentence alone would drop the HTTP status or the CLI
            // error from the log.
            return "not ready (\(notReady.reason.rawValue)): \(logText(for: notReady.underlying))"
        }
        return (error as? CollectorError)?.logText ?? error.localizedDescription
    }

    /// True if this error indicates "skip silently this tick".
    public var isSilent: Bool {
        if case .silentBackoff = self { return true }
        return false
    }
}
#endif
