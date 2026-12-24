#if os(macOS)
import CryptoKit
import Foundation

/// Fetches real quota/rate-limit data from Codex (OpenAI) via the local OAuth
/// credentials stored in `~/.codex/auth.json`.
///
/// Data source: `GET https://chatgpt.com/backend-api/wham/usage`
/// Auth: Bearer token from the local auth file. Only Codex renews it.
///
/// Returns up to three tiers:
///   - "5h Window"  — primary rate limit (used_percent + reset_at)
///   - "Weekly"     — secondary rate limit
///   - "Credits"    — the credits balance, in Codex credits (`CodexCreditsBalance`),
///                    for an account that has or has had credits
public struct CodexCollector: ProviderCollector, Sendable {
    public let kind = ProviderKind.codex

    /// Reads the account's limit reset credits after each quota read
    /// (`CodexResetCreditsReporter`). nil for the registry's instance, which
    /// the helper login item runs: only the main app's pass, which builds its
    /// collector with `mainApp`, reads them, and only it has a card to show
    /// them on.
    let resetCredits: CodexResetCreditsReporter?

    /// The `/wham/usage` request. nil, as everywhere outside tests, runs the
    /// live one (`fetchUsage`); a test gives a stub so that what each read is
    /// given, and in what order, can be pinned without the network.
    typealias UsageFetch = @Sendable (_ accessToken: String, _ accountId: String?) async throws -> UsageResponse
    let usageFetch: UsageFetch?

    /// The clock the access token's expiry is held against.
    let now: @Sendable () -> Date

    public init() {
        self.init(resetCredits: nil)
    }

    init(
        resetCredits: CodexResetCreditsReporter?,
        usageFetch: UsageFetch? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.resetCredits = resetCredits
        self.usageFetch = usageFetch
        self.now = now
    }

    /// The collector the main app's refresh runs (`LocalRefreshRuntime.live`).
    static let mainApp = CodexCollector(resetCredits: .live)

    /// 1.67: Codex keeps one login at a time, so one account entry reads it;
    /// two showed the same limits as if they were two accounts'. Asks who has
    /// the login and never claims it: when that cannot be read, Codex is read
    /// as before.
    private func conflict(_ config: ProviderConfig) -> CollectorReadiness? {
        CollectorReadinessProbe.sharedCredentialConflict(kind: .codex, accountID: config.accountID)
    }

    /// Available when `~/.codex/auth.json` contains an access token.
    public func isAvailable(config: ProviderConfig) -> Bool {
        guard conflict(config) == nil else { return false }
        let auth = readAuthFile()
        return auth?.accessToken != nil
    }

    /// v1.44 W3: `isAvailable` above is false both when Codex was never
    /// installed and when it is installed but signed out — two problems with
    /// completely different fixes ("install Codex" vs "run `codex login`").
    /// The presence of `~/.codex` (or `$CODEX_HOME`) separates them. 1.65: the
    /// App Store build cannot see either before the folder is granted, and
    /// then says that (`folderAccess`).
    public func readiness(config: ProviderConfig) -> CollectorReadiness {
        if isAvailable(config: config) { return .ready }
        if let conflict = conflict(config) { return conflict }
        return CollectorReadinessProbe.fromConfigDirectory(path: codexHomePath())
    }

    public func collect(config: ProviderConfig) async throws -> CollectorResult {
        guard conflict(config) == nil else {
            resetCredits?.clear(account: config.accountID)
            throw CollectorNotReadyFailure(
                reason: .sharedCredentialTaken, providerName: "Codex",
                underlying: CollectorError.missingCredentials(CredentialProblem("Codex", .noCredentials)))
        }
        guard let auth = readAuthFile(), let accessToken = auth.accessToken else {
            resetCredits?.clear(account: config.accountID)
            throw CollectorError.missingCredentials(CredentialProblem(nil, .authFileMissingAccessToken("Codex")))
        }

        // An expired token is not sent: the answer could only be a refusal.
        if !auth.isAPIKey, let expiry = Self.jwtExpiry(accessToken), expiry <= now() {
            resetCredits?.clear(account: config.accountID)
            throw waitingForCodex(
                CollectorError.missingCredentials(CredentialProblem("Codex", .sessionExpiredOrUnauthorized)))
        }

        let usageData: UsageResponse
        do {
            if let usageFetch {
                usageData = try await usageFetch(accessToken, auth.accountId)
            } else {
                usageData = try await fetchUsage(accessToken: accessToken, accountId: auth.accountId)
            }
        } catch {
            resetCredits?.clear(account: config.accountID)
            // A refused sign-in is renewed by Codex, a refused API key by nobody.
            if !auth.isAPIKey, case CollectorError.httpError(status: 401, _) = error {
                throw waitingForCodex(error)
            }
            throw error
        }
        // Limit reset credits, with the credential that just read the quota:
        // never a second read of auth.json, where a `codex login` in between
        // could put another account's credits beside this one's quota. Started
        // here and not awaited, so the quota below is returned without waiting
        // for an undocumented endpoint, whatever it does.
        resetCredits?.refresh(
            account: config.accountID,
            accessToken: accessToken,
            chatGPTAccountID: auth.accountId
        )
        // The pass goes through the memory, or a spent balance loses its row.
        // Only the reset-credits tests call `collect()`, with a stubbed usage
        // read and a response without credits; the overload below is covered
        // by CodexCreditsBalanceTests' `testTheRowOutlivesTheLastCreditAcrossPasses`.
        return buildResult(
            usage: usageData,
            accountId: auth.accountId,
            memory: .production
        )
    }

    // MARK: - Auth file

    struct CodexAuth {
        var accessToken: String?
        var accountId: String?
        /// The token is an `OPENAI_API_KEY`, which does not expire.
        var isAPIKey = false
    }

    /// 1.67: CLI Pulse only reads Codex's sign-in, and Codex renews it whenever
    /// it runs. Up to 1.66 this renewed it and wrote `~/.codex/auth.json`,
    /// Codex's own file, which a Codex running at that moment does not expect:
    /// the refresh token works once, so one of the two could be left signed out.
    private func waitingForCodex(_ underlying: Error) -> CollectorNotReadyFailure {
        CollectorNotReadyFailure(reason: .loginExpired, providerName: "Codex", underlying: underlying)
    }

    /// The `exp` claim of a JWT access token, or nil for anything that is not a
    /// readable JWT (an `OPENAI_API_KEY`, an opaque token, a malformed one).
    /// Signature is deliberately NOT verified: this only decides whether a
    /// request with the token is worth sending, never whether to trust it.
    static func jwtExpiry(_ token: String?) -> Date? {
        guard let token else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // base64url drops the padding that Foundation's decoder requires.
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (json["exp"] as? NSNumber)?.doubleValue
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    private func codexHomePath() -> String {
        if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty {
            return env
        }
        return (realUserHome() as NSString).appendingPathComponent(".codex")
    }

    func readAuthFile() -> CodexAuth? {
        let path = (codexHomePath() as NSString).appendingPathComponent("auth.json")

        // Try sandbox-aware read first, then bridged credentials
        guard let data = SandboxFileAccess.read(path: path)
                ?? readFromBridgedCredentials(),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let tokens = json["tokens"] as? [String: Any] ?? [:]
        var auth = CodexAuth()
        auth.accessToken = tokens["access_token"] as? String
        auth.accountId = tokens["account_id"] as? String

        // Fallback: check for direct API key
        if auth.accessToken == nil, let apiKey = json["OPENAI_API_KEY"] as? String, !apiKey.isEmpty {
            auth.accessToken = apiKey
            auth.isAPIKey = true
        }

        return auth
    }

    /// Read Codex tokens from bridged credentials (app group) as fallback
    private func readFromBridgedCredentials() -> Data? {
        guard let creds = CredentialBridge.readBridgedCredentials(provider: "Codex"),
              let accessToken = creds["access_token"] as? String, !accessToken.isEmpty else {
            return nil
        }
        // Reconstruct the auth.json format so the existing parser works
        let reconstructed: [String: Any] = [
            "tokens": [
                "access_token": accessToken,
                "account_id": creds["account_id"] as? String ?? "",
            ],
        ]
        return try? JSONSerialization.data(withJSONObject: reconstructed)
    }

    // MARK: - Usage API

    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    /// The usage GET. Its own function so `CredentialedRequestsLocalCheckTests`
    /// can send the same request through a caching session as its control.
    static func usageRequest(accessToken: String, accountId: String?) -> URLRequest {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("CLIPulseBar", forHTTPHeaderField: "User-Agent")
        if let aid = accountId, !aid.isEmpty {
            request.setValue(aid, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.timeoutInterval = 30
        return request
    }

    /// Internal for `CredentialedRequestsLocalCheckTests`.
    func fetchUsage(accessToken: String, accountId: String?) async throws -> UsageResponse {
        let request = Self.usageRequest(accessToken: accessToken, accountId: accountId)
        let (data, response) = try await CredentialedURLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CollectorError.httpError(status: status, provider: "Codex")
        }

        return try CodexCollector.parseUsage(data)
    }

    // MARK: - Parsing (internal for testing)

    struct RateWindow: Sendable {
        let usedPercent: Int
        let resetAt: Date?
        let limitWindowSeconds: Int
    }

    struct Credits: Sendable {
        let hasCredits: Bool
        let unlimited: Bool
        let balance: Double?
    }

    struct UsageResponse: Sendable {
        let planType: String
        let primaryWindow: RateWindow?
        let secondaryWindow: RateWindow?
        let credits: Credits?
    }

    static func parseUsage(_ data: Data) throws -> UsageResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CollectorError.parseFailed("Codex usage: invalid JSON")
        }

        let planType = json["plan_type"] as? String ?? "unknown"
        let rateLimit = json["rate_limit"] as? [String: Any]

        let primaryWindow = parseWindow(rateLimit?["primary_window"] as? [String: Any])
        let secondaryWindow = parseWindow(rateLimit?["secondary_window"] as? [String: Any])

        var credits: Credits? = nil
        if let c = json["credits"] as? [String: Any] {
            credits = Credits(
                hasCredits: c["has_credits"] as? Bool ?? false,
                unlimited: c["unlimited"] as? Bool ?? false,
                balance: parseBalance(c["balance"])
            )
        }

        return UsageResponse(
            planType: planType,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            credits: credits
        )
    }

    /// `/wham/usage` sends the balance as a JSON string ("0", "125.5"); a number
    /// is accepted too. Reading only numbers, as this did, meant the live string
    /// never parsed and the Credits row was never built at all.
    static func parseBalance(_ raw: Any?) -> Double? {
        let value: Double?
        if let string = raw as? String {
            value = Double(string.trimmingCharacters(in: .whitespaces))
        } else if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.doubleValue
        } else {
            value = nil
        }
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func parseWindow(_ dict: [String: Any]?) -> RateWindow? {
        guard let d = dict else { return nil }
        // API may return used_percent as Int or Double
        let usedPercent: Int
        if let intVal = d["used_percent"] as? Int {
            usedPercent = intVal
        } else if let numVal = (d["used_percent"] as? NSNumber)?.doubleValue {
            usedPercent = Int(numVal.rounded())
        } else {
            usedPercent = 0
        }
        var resetDate: Date? = nil
        if let resetAt = (d["reset_at"] as? NSNumber)?.doubleValue {
            resetDate = Date(timeIntervalSince1970: resetAt)
        } else if let resetAtStr = d["reset_at"] as? String {
            // ISO 8601 string format
            resetDate = sharedISO8601Parse(resetAtStr)
        }
        let windowSecs: Int
        if let intSecs = d["limit_window_seconds"] as? Int {
            windowSecs = intSecs
        } else if let numSecs = (d["limit_window_seconds"] as? NSNumber)?.intValue {
            windowSecs = numSecs
        } else {
            windowSecs = 0
        }
        return RateWindow(usedPercent: usedPercent, resetAt: resetDate, limitWindowSeconds: windowSecs)
    }

    // MARK: - Result building

    /// The API window as the shared `RateWindow` the normalizer reads. A
    /// missing or zero `limit_window_seconds` is an unknown length, not a
    /// zero-minute window.
    static func laneWindow(_ window: RateWindow) -> CLIPulseCore.RateWindow {
        let minutes = window.limitWindowSeconds / 60
        return CLIPulseCore.RateWindow(
            usedPercent: Double(window.usedPercent),
            windowMinutes: minutes > 0 ? minutes : nil,
            resetsAt: window.resetAt,
            resetDescription: nil
        )
    }

    /// Whether this response says the account has credits: `has_credits`, or a
    /// balance above 0.
    static func hasCreditsNow(_ credits: Credits) -> Bool {
        credits.hasCredits || (credits.balance ?? 0) > 0
    }

    /// Whether the Credits row is built for this response.
    ///
    /// `/wham/usage` reports a balance for every account, "0" for one that
    /// never bought credits, so building the row whenever a balance arrived
    /// put "0 credits left" on every Codex card. The row is for accounts that
    /// have credits now (`hasCreditsNow`) or had them on an earlier pass
    /// (`accountHadCredits`, from `CodexCreditsMemory`). For those, a balance
    /// of 0 stays: it is spent, which is when it matters most. `has_credits`
    /// goes false once nothing is left, so it alone cannot keep that 0 up.
    ///
    /// No row for an unlimited account, which has no balance to count down, or
    /// for a response without a balance.
    static func showsCreditsBalance(_ credits: Credits, accountHadCredits: Bool) -> Bool {
        guard !credits.unlimited, credits.balance != nil else { return false }
        return hasCreditsNow(credits) || accountHadCredits
    }

    /// A pass as `collect` runs it: asks `memory` whether this account had
    /// credits before, builds the result, then remembers the account if this
    /// response says it has credits. In that order, so the answer comes from
    /// earlier passes; this one decides the row through `hasCreditsNow`.
    func buildResult(
        usage: UsageResponse,
        accountId: String?,
        memory: CodexCreditsMemory
    ) -> CollectorResult {
        let hadCredits = memory.hasHadCredits(account: accountId)
        if let credits = usage.credits, Self.hasCreditsNow(credits) {
            memory.remember(account: accountId)
        }
        return buildResult(usage: usage, accountHadCredits: hadCredits)
    }

    /// `accountHadCredits`: this account had credits on an earlier pass
    /// (`CodexCreditsMemory`). A parameter, not a read, so tests and fixtures
    /// never touch the app group's defaults. No default value: a caller that
    /// forgot the memory would silently drop every spent balance's row.
    func buildResult(usage: UsageResponse, accountHadCredits: Bool) -> CollectorResult {
        var tiers: [TierDTO] = []
        let isoFormatter = sharedISO8601Formatter

        // Rate limit windows use percentage: quota=100, remaining=100-used.
        // Each window goes in the lane its LENGTH (`limit_window_seconds`)
        // says, not the API slot it arrived in — a weekly-only account gets
        // its weekly window in `primary_window`, which used to be shown as
        // "5h Window". Each tier carries its length and role, so the pace
        // marker on a 5-hour bar is placed for 5 hours, and the display can
        // tell which window binds (`QuotaBindingCap`). The two never share a
        // name (`besides`): the card keys its bars by name.
        let lanes = CodexRateWindowNormalizer.normalize(
            primary: usage.primaryWindow.map(Self.laneWindow),
            secondary: usage.secondaryWindow.map(Self.laneWindow)
        )
        for (window, lane) in [
            (lanes.primary, CodexQuotaWindows.Lane.session),
            (lanes.secondary, CodexQuotaWindows.Lane.weekly),
        ] {
            guard let window else { continue }
            tiers.append(TierDTO(
                name: CodexQuotaWindows.tierName(
                    windowMinutes: window.windowMinutes,
                    lane: lane,
                    besides: tiers.first?.name
                ),
                quota: 100,
                remaining: max(0, 100 - Int(window.usedPercent)),
                reset_time: window.resetsAt.map { isoFormatter.string(from: $0) },
                windowMinutes: window.windowMinutes,
                role: CodexQuotaWindows.role(for: lane)
            ))
        }

        // Credits: a balance in Codex credits, not dollars and not a window
        // (`CodexCreditsBalance` has the unit and the scale). Only for an
        // account that has or had credits (`showsCreditsBalance`); for those a
        // spent balance reads "0 credits left" instead of the row disappearing.
        if let c = usage.credits, let balance = c.balance,
           Self.showsCreditsBalance(c, accountHadCredits: accountHadCredits) {
            tiers.append(CodexCreditsBalance.tier(balance: balance))
        }

        // Overall quota from the session window (percentage-based); from the
        // weekly one when the account has no session window. It used to be
        // the primary SLOT, which for a weekly-only account is the weekly
        // window under the session's name.
        let headline = lanes.primary ?? lanes.secondary
        let headlineUsed = headline.map { Int($0.usedPercent) }
        let overallQuota = 100
        let overallRemaining = headlineUsed.map { max(0, 100 - $0) } ?? 100
        let resetTime = headline?.resetsAt.map { isoFormatter.string(from: $0) }

        // Status text
        let statusText: String
        if let headlineUsed {
            statusText = "\(headlineUsed)% used"
        } else {
            statusText = "Operational"
        }

        let providerUsage = ProviderUsage(
            provider: ProviderKind.codex.rawValue,
            today_usage: headlineUsed ?? 0,
            week_usage: lanes.secondary.map { Int($0.usedPercent) } ?? 0,
            estimated_cost_today: 0,
            estimated_cost_week: 0,
            cost_status_today: "Unavailable",
            cost_status_week: "Unavailable",
            quota: overallQuota,
            remaining: overallRemaining,
            plan_type: usage.planType.capitalized,
            reset_time: resetTime,
            tiers: tiers,
            status_text: statusText,
            trend: [],
            recent_sessions: [],
            recent_errors: [],
            metadata: ProviderMetadata(
                display_name: "Codex",
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )
        )

        return CollectorResult(usage: providerUsage, dataKind: .quota)
    }
}

/// Which Codex accounts have had credits, so a balance spent to 0 keeps its
/// row after `has_credits` turns false (`CodexCollector.showsCreditsBalance`).
///
/// Keyed by a digest of the ChatGPT account ID from `auth.json`, not the ID
/// itself: the question is only "seen this account with credits before", and
/// a digest answers it. Kept in the app group, like the Claude Keychain
/// cooldown, because the main app and the helper login item both run the
/// collector. The `cli_pulse_` prefix keeps the `.standard` fallback inside
/// `UnsandboxedDataMigration.appOwnedKeyPrefixes`.
///
/// Remembered, never forgotten: an account that bought credits once and has
/// none left still reads "0 credits left", which is the point. The list is
/// capped so a Mac cycling through many accounts cannot grow it without end.
struct CodexCreditsMemory {
    static let key = "cli_pulse_codex_accounts_with_credits"
    static let maxAccounts = 32

    let defaults: UserDefaults

    static var production: CodexCreditsMemory {
        CodexCreditsMemory(defaults: UserDefaults(suiteName: HelperIPC.suiteName) ?? .standard)
    }

    /// A signed-in Codex CLI always writes an account ID; an API-key login has
    /// none and shares one entry, which is all such a Mac can have.
    static func accountDigest(_ accountId: String?) -> String {
        let id = (accountId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data(id.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private var remembered: [String] {
        defaults.stringArray(forKey: Self.key) ?? []
    }

    func hasHadCredits(account accountId: String?) -> Bool {
        remembered.contains(Self.accountDigest(accountId))
    }

    func remember(account accountId: String?) {
        let digest = Self.accountDigest(accountId)
        var list = remembered
        guard !list.contains(digest) else { return }
        list.append(digest)
        defaults.set(Array(list.suffix(Self.maxAccounts)), forKey: Self.key)
    }
}
#endif
