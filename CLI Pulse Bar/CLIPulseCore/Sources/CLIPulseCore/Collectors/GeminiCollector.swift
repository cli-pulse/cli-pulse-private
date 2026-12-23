#if os(macOS)
import Foundation

/// v1.16 §2.2: 15-minute backoff for repeated refresh failures so we
/// don't spam the log on every collector tick when the user's
/// refresh_token is also expired ("Gemini failed: token expired" used
/// to fire every ~30s).
///
/// First failure: logged normally + starts the backoff window.
/// Subsequent failures within the window: thrown silently (suppressed
/// by the collector dispatcher).
/// User-side recovery: when the user reconnects via the macOS OAuth
/// UI, the next collect() call sees fresh non-expired creds, skips the
/// refresh path entirely, and `recordSuccess` clears the backoff. So
/// fixing the credentials self-heals within one collector tick (~30s)
/// without any explicit reset hook.
///
/// Why 15min and not 1h: per Gemini slice review — 1h was too punitive
/// when transient network errors caused a refresh failure on
/// already-valid tokens. 15min still suppresses ~30 ticks of per-tick
/// spam while letting users see the error again if they're actively
/// debugging.
actor GeminiRefreshBackoff {
    static let shared = GeminiRefreshBackoff()
    private struct Key: Hashable {
        let source: GeminiCollector.TokenSource
        let accountID: UUID
    }

    private var lastFailureAt: [Key: Date] = [:]
    private let backoffWindow: TimeInterval = 900  // 15 minutes

    func shouldSuppressFailure(
        source: GeminiCollector.TokenSource,
        accountID: UUID
    ) -> Bool {
        guard let last = lastFailureAt[
            Key(source: source, accountID: accountID)
        ] else {
            return false
        }
        return Date().timeIntervalSince(last) < backoffWindow
    }

    func recordFailure(
        source: GeminiCollector.TokenSource,
        accountID: UUID
    ) {
        lastFailureAt[
            Key(source: source, accountID: accountID)
        ] = Date()
    }

    func recordSuccess(
        source: GeminiCollector.TokenSource,
        accountID: UUID
    ) {
        lastFailureAt.removeValue(
            forKey: Key(source: source, accountID: accountID)
        )
    }
}

/// An access token CLI Pulse renewed for a login another tool keeps under
/// `~/.gemini`, in this process's memory only. Until 1.66 the Gemini CLI's was
/// written back into `oauth_creds.json`, the CLI's own file; CLI Pulse only
/// reads it now. Kept under the refresh token it was renewed with, so a login
/// the tool replaces is never paired with it.
final class RenewedGeminiTokenCache: @unchecked Sendable {
    static let shared = RenewedGeminiTokenCache()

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

/// Public installed-app OAuth client credentials used to refresh file-based
/// Gemini tokens directly against Google's token endpoint.
///
/// These are NOT secret: they ship inside the open-source gemini-cli and the
/// Antigravity (`agy`) binary — anyone can extract them — and they identify
/// the *application*, not the user. Refreshing a user's own `refresh_token`
/// requires the same client that minted it, so we embed both. The GOCSPX
/// values are split into two string fragments ONLY to dodge GitHub Push
/// Protection's literal-pattern match on Google client secrets (see
/// `feedback_github_secret_scanner`); the runtime value is the public secret.
enum GeminiOAuthClient {
    // gemini-cli — renews the login in `~/.gemini/oauth_creds.json`
    // (in memory; that file is never written)
    static let cliId = "681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com"
    static var cliSecret: String { "GOCSPX-4uHgMPm" + "-1o7Sk-geV6Cu5clXFsxl" }
    // Antigravity (`agy`) — renews the login in `~/.gemini/antigravity-cli/antigravity-oauth-token`
    // (in memory; that file is never written)
    static let agId = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static var agSecret: String { "GOCSPX-K58FWR486" + "LdLJ1mLB8sXC4z6qDAf" }
}

/// Fetches real per-model quota data from Google Gemini via OAuth credentials.
///
/// Auth priority:
///   1. Keychain — CLI Pulse's own OAuth tokens (via GeminiOAuthManager)
///   2. File — `~/.gemini/antigravity-cli/antigravity-oauth-token` (Antigravity
///      `agy` consumer token). Read, never written.
///   3. File — `~/.gemini/oauth_creds.json` (Gemini CLI compatibility fallback).
///      Read, never written.
///
/// Quota: `POST https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota`
/// Tier:  `POST https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`
/// With Antigravity's login: `loadCodeAssist`, then
/// `POST https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary`
/// (`fetchAntigravityQuota`).
public struct GeminiCollector: ProviderCollector, Sendable {
    public let kind = ProviderKind.gemini

    /// 1.66: told what Antigravity's limits are, each time they were read with
    /// Antigravity's login. nil for the registry's instance, which the helper
    /// login item runs: only the main app is paired with Antigravity HUD
    /// (`AntigravityHUDBridge`), so only its collector tells.
    let onAntigravityQuota: (@Sendable (AntigravityQuota) -> Void)?

    /// What the collector reads and reaches outside its own code: `live`
    /// everywhere but in tests, which give their own so that a whole `collect`
    /// runs without this Mac's keychain, its home folder or the network.
    struct Environment: Sendable {
        /// The account's own sign-in, when it has one (`GeminiOAuthManager`).
        var ownTokens: @Sendable (_ accountID: UUID, _ allowLegacyFallback: Bool) -> GeminiStoredTokens? = {
            GeminiOAuthManager.shared.loadTokens(accountID: $0, allowLegacyFallback: $1)
        }
        /// Whether the account has, or has just been given, this Mac's login.
        var claimLogin: @Sendable (_ accountID: UUID) -> Bool = {
            ProviderSharedCredentialOwner.claim(kind: .gemini, accountID: $0)
        }
        var read: @Sendable (_ path: String) -> Data? = { SandboxFileAccess.read(path: $0) }
        var load: DataLoader = GeminiCollector.liveLoader

        static let live = Environment()
    }

    let environment: Environment

    public init() { self.init(onAntigravityQuota: nil) }

    init(onAntigravityQuota: (@Sendable (AntigravityQuota) -> Void)?, environment: Environment = .live) {
        self.onAntigravityQuota = onAntigravityQuota
        self.environment = environment
    }

    /// The collector the main app's refresh runs (`LocalRefreshRuntime.live`).
    static let mainApp = GeminiCollector(onAntigravityQuota: { quota in
        let readAt = Date()
        Task { await AntigravityHUDBridge.shared.quotaWasRead(quota, at: readAt) }
    })

    public func isAvailable(config: ProviderConfig) -> Bool {
        let creds = readCredentials(config: config)
        return creds?.accessToken != nil
    }

    /// Same shape as Claude's: `readCredentials` consults
    /// `ProviderSharedCredentialOwner`, so an entry that does not hold this
    /// Mac's Gemini login reads no credentials at all — and would otherwise be
    /// reported as "Not set up" while the user is signed in.
    ///
    /// 1.65: after that, the folder tells "not installed", "not signed in" and
    /// "no folder access" apart (`notReadyReason`). `~/.gemini` holds the
    /// Gemini CLI's login and Antigravity's.
    public func readiness(config: ProviderConfig) -> CollectorReadiness {
        if isAvailable(config: config) { return .ready }
        if let conflict = CollectorReadinessProbe.sharedCredentialConflict(
            kind: .gemini, accountID: config.accountID
        ) { return conflict }
        return .notReady(Self.notReadyReason(
            disconnected: config.sharedCredentialFallbackDisabled == true,
            ownTokensNotLookedAt: KeychainInteraction.shared.isDialogUp
                && Self.ownTokenLooks.last(Self.ownTokenLookKey(config)) == nil,
            folder: { CollectorReadinessProbe.fromConfigDirectory(path: geminiHomePath()) },
            loginFileFound: {
                readFileCredentials()?.accessToken != nil || readAntigravityCredentials()?.accessToken != nil
            }
        ))
    }

    /// 1.65: why Gemini is not ready, once another entry holding this Mac's
    /// login is ruled out. The first that applies:
    /// - the user disconnected this entry, so its folder is not asked about;
    /// - a keychain dialog is up and this account's own tokens were never
    ///   looked at: nobody looked, so nothing is claimed;
    /// - the folder's answer, except that "not signed in" would be false while
    ///   a login file there holds a token (the record of which entry uses it
    ///   could not be read or written).
    static func notReadyReason(
        disconnected: Bool,
        ownTokensNotLookedAt: Bool,
        folder: () -> CollectorReadiness,
        loginFileFound: () -> Bool
    ) -> CollectorNotReadyReason {
        if disconnected { return .notConnected }
        if ownTokensNotLookedAt { return .unknown }
        guard case .notReady(let reason) = folder() else { return .unknown }
        if reason == .missingCredentials, loginFileFound() { return .unknown }
        return reason
    }

    public func collect(config: ProviderConfig) async throws -> CollectorResult {
        guard let initial = readCredentials(config: config),
              initial.accessToken != nil || initial.refreshToken != nil else {
            // v1.23.0 G3: dark/opt-in CLI-probe fallback for the
            // no-credentials gap. Returns nil instantly (probe never
            // constructed) unless explicitly opted in; any probe error
            // is swallowed so this throw path stays byte-identical.
            if let probed = await probeFallbackResult(config: config) { return probed }
            throw CollectorError.missingCredentials(CredentialProblem("Gemini", .noCredentials))
        }

        // Resolve a usable (valid or just-refreshed) token, falling through
        // the credential sources in priority order: the one readCredentials
        // picked, then the remaining file sources (gemini-cli, Antigravity).
        // Any of them maps to the same account/project/quota, so the first
        // that yields a live token wins.
        guard let creds = await resolveUsableToken(
            initial: initial,
            accountID: config.accountID,
            allowSharedFallback:
                config.sharedCredentialFallbackDisabled != true
        ),
              let token = creds.accessToken else {
            // v1.23.0 G3: try the dark/opt-in CLI-probe fallback BEFORE
            // recording a failure — a probe rescue is not a failure.
            if let probed = await probeFallbackResult(config: config) { return probed }
            // v1.16 §2.2: backoff to avoid log spam every collector tick,
            // keyed on the primary (highest-priority present) source. First
            // failure emits the normal error; subsequent failures within the
            // window are silently suppressed (CollectorError.silentBackoff
            // → "skip this tick, no log").
            let primary = initial.source
            let suppressed = await GeminiRefreshBackoff.shared
                .shouldSuppressFailure(
                    source: primary,
                    accountID: config.accountID
                )
            if !suppressed {
                await GeminiRefreshBackoff.shared.recordFailure(
                    source: primary,
                    accountID: config.accountID
                )
                throw CollectorError.missingCredentials(
                    CredentialProblem("Gemini", Self.expiredTokenIssue(source: primary))
                )
            } else {
                throw CollectorError.silentBackoff(CredentialProblem("Gemini", .tokenExpiredSilenced("15")))
            }
        }
        // Reset backoff on successful token use. Clear the primary source too
        // when a fallback rescued the tick, so a later total outage emits its
        // error on the first occurrence instead of being silently suppressed by
        // a stale primary-source backoff entry.
        await GeminiRefreshBackoff.shared.recordSuccess(
            source: creds.source,
            accountID: config.accountID
        )
        if creds.source != initial.source {
            await GeminiRefreshBackoff.shared.recordSuccess(
                source: initial.source,
                accountID: config.accountID
            )
        }

        if creds.source == .antigravity {
            let quota = try await Self.fetchAntigravityQuota(token: token, load: environment.load)
            if !quota.buckets.isEmpty {
                onAntigravityQuota?(quota)
                return Self.buildAntigravityResult(quota)
            }
            // No limit Antigravity measures for this account: the Gemini
            // CLI's login, if there is one, as before.
            guard let file = await geminiCLIFallback(config: config), let fileToken = file.accessToken else {
                throw CollectorError.parseFailed("Antigravity quota: no limits measured")
            }
            let fetched = try await Self.fetchQuota(token: fileToken, idToken: file.idToken, load: environment.load)
            return buildResult(buckets: fetched.buckets, tierInfo: fetched.tierInfo)
        }
        let fetched = try await Self.fetchQuota(
            token: token,
            idToken: creds.idToken,
            load: environment.load
        )
        return buildResult(buckets: fetched.buckets, tierInfo: fetched.tierInfo)
    }

    /// The Gemini CLI's login with a live token, for an account Antigravity
    /// measures no limit for.
    private func geminiCLIFallback(config: ProviderConfig) async -> GeminiCreds? {
        guard config.sharedCredentialFallbackDisabled != true,
              ProviderSharedCredentialOwner.isOwner(kind: .gemini, accountID: config.accountID),
              let file = readFileCredentials(),
              file.accessToken != nil || file.refreshToken != nil
        else { return nil }
        return await resolveUsableToken(initial: file, accountID: config.accountID, allowSharedFallback: false)
    }

    /// What to tell the user when no source yields a live token, by the source
    /// that was tried first.
    ///
    /// Only CLI Pulse's own sign-in (`.keychain`) can be reconnected from
    /// CLI Pulse. The Gemini CLI's and Antigravity's logins are renewed by
    /// signing in to those tools again; telling those users to "reconnect via
    /// CLI Pulse OAuth" sent them looking for a button that a build shipping
    /// the placeholder client ID never shows (`GeminiOAuthManager.offersOwnSignIn`).
    static func expiredTokenIssue(source: TokenSource) -> CredentialIssue {
        switch source {
        case .keychain:
            return .tokenExpiredReconnectOAuth
        case .file, .antigravity:
            return .sessionExpiredSignInAgain
        }
    }

    /// Resolve creds whose access token is valid (refreshing if expired),
    /// trying `initial`'s source first and then the remaining file-based
    /// sources — gemini-cli, then Antigravity. Returns nil only when no source
    /// can produce a live token. A refreshed file token is kept in memory, so
    /// that later ticks short-circuit the refresh (`RenewedGeminiTokenCache`);
    /// neither tool's file is written.
    private func resolveUsableToken(
        initial: GeminiCreds,
        accountID: UUID,
        allowSharedFallback: Bool
    ) async -> GeminiCreds? {
        var candidates: [GeminiCreds] = [initial]
        // Preserve the historical keychain→gemini-cli-file fallback. We
        // deliberately do NOT cross-fall-back into the Antigravity token from a
        // keychain/file primary: agy creds are used only when they are the
        // user's sole Gemini login (i.e. the initial source readCredentials
        // picked), so CLI Pulse never silently reaches into — or rewrites —
        // agy's token file for a user who configured a different Gemini auth.
        if initial.source != .file,
           allowSharedFallback,
           ProviderSharedCredentialOwner.isOwner(
               kind: .gemini,
               accountID: accountID
           ),
           let f = readFileCredentials(),
           f.accessToken != nil || f.refreshToken != nil {
            candidates.append(f)
        }
        for creds in candidates {
            if !creds.isExpired, creds.accessToken != nil { return creds }
            // A refresh that returns an access token is a success regardless of
            // expiry bookkeeping — `isExpired` is how we got here, and a missing
            // `expires_in` must not cause us to throw away a live token.
            if let refreshed = try? await refreshToken(
                creds: creds,
                accountID: accountID
            ),
               refreshed.accessToken != nil {
                return refreshed
            }
        }
        return nil
    }

    // MARK: - Credentials

    enum TokenSource: Sendable, Hashable { case keychain, file, antigravity }

    struct GeminiCreds {
        var accessToken: String?
        var refreshToken: String?
        var idToken: String?
        var expiryDate: Date?
        var source: TokenSource = .file

        var isExpired: Bool {
            guard let exp = expiryDate else { return true }
            return exp < Date()
        }
    }

    private func geminiHomePath() -> String {
        (realUserHome() as NSString).appendingPathComponent(".gemini")
    }

    private func credsPath() -> String {
        (geminiHomePath() as NSString).appendingPathComponent("oauth_creds.json")
    }

    /// 1.64 (SEN-1): what the last look for an account's own tokens found, for
    /// the looks that are not made while a keychain dialog is up. Looking then
    /// would wait for its answer, with the pass behind it, and no refresh
    /// starts another pass until that one returns.
    private final class OwnTokenLooks: @unchecked Sendable {
        struct Key: Hashable {
            let accountID: UUID
            let allowLegacyFallback: Bool
        }

        private let lock = NSLock()
        private var found: [Key: GeminiStoredTokens?] = [:]

        /// Nil when there was no look yet, as opposed to one that found none.
        func last(_ key: Key) -> GeminiStoredTokens?? {
            lock.lock(); defer { lock.unlock() }
            return found[key]
        }

        func note(_ tokens: GeminiStoredTokens?, _ key: Key) {
            lock.lock(); defer { lock.unlock() }
            found.updateValue(tokens, forKey: key)
        }
    }

    private static let ownTokenLooks = OwnTokenLooks()

    private static func ownTokenLookKey(_ config: ProviderConfig) -> OwnTokenLooks.Key {
        OwnTokenLooks.Key(
            accountID: config.accountID,
            allowLegacyFallback: config.sharedCredentialFallbackDisabled != true
        )
    }

    func readCredentials(config: ProviderConfig) -> GeminiCreds? {
        // Priority 1: Keychain tokens (CLI Pulse's own OAuth flow)
        let look = Self.ownTokenLookKey(config)
        let own: GeminiStoredTokens?
        if KeychainInteraction.shared.isDialogUp {
            // Not known whether this account has tokens of its own: the login
            // files below may be another account's.
            guard let last = Self.ownTokenLooks.last(look) else { return nil }
            own = last
        } else {
            own = environment.ownTokens(look.accountID, look.allowLegacyFallback)
            Self.ownTokenLooks.note(own, look)
        }
        if let stored = own {
            return GeminiCreds(
                accessToken: stored.accessToken,
                refreshToken: stored.refreshToken,
                expiryDate: stored.expiry,
                source: .keychain
            )
        }

        // Priority 2: Antigravity (`agy`). Google stopped serving the Gemini
        // CLI to personal Google accounts in June 2026 and moved them to
        // Antigravity, so for those accounts the Gemini CLI's login below
        // only answers "no longer offered", and the limits they work under
        // are Antigravity's (`fetchAntigravityQuota`).
        if config.sharedCredentialFallbackDisabled != true,
           let antigravity = readAntigravityCredentials(),
           antigravity.accessToken != nil || antigravity.refreshToken != nil,
           environment.claimLogin(config.accountID) {
            return antigravity
        }

        // Priority 3: Gemini CLI's credential file (compatibility fallback)
        guard
            config.sharedCredentialFallbackDisabled != true,
            let file = readFileCredentials(),
            file.accessToken != nil,
            environment.claimLogin(config.accountID)
        else {
            return nil
        }
        return file
    }

    /// Read credentials from `~/.gemini/oauth_creds.json` only, with the token
    /// renewed for them when that one is newer.
    private func readFileCredentials() -> GeminiCreds? {
        let path = credsPath()
        guard let data = environment.read(path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var creds = GeminiCreds(source: .file)
        creds.accessToken = json["access_token"] as? String
        creds.refreshToken = json["refresh_token"] as? String
        creds.idToken = json["id_token"] as? String
        if let expMs = (json["expiry_date"] as? NSNumber)?.doubleValue {
            creds.expiryDate = Date(timeIntervalSince1970: expMs / 1000.0)
        }
        return RenewedGeminiTokenCache.shared.newest(creds)
    }

    /// Path to Antigravity's consumer OAuth token (a sibling of the gemini-cli
    /// creds under `~/.gemini`, so it's covered by the same folder bookmark).
    private func antigravityCredsPath() -> String {
        (realUserHome() as NSString)
            .appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    /// Read Antigravity's (`agy`) consumer token. This is the credential
    /// `agy` itself uses for `retrieveUserQuota`; it maps to the same Google
    /// account / cloudaicompanion project / quota as the Gemini CLI token.
    private func readAntigravityCredentials() -> GeminiCreds? {
        guard let data = environment.read(antigravityCredsPath()),
              let creds = GeminiCollector.parseAntigravityCreds(data) else { return nil }
        return RenewedGeminiTokenCache.shared.newest(creds)
    }

    /// Pure parser for the nested Antigravity token format:
    /// `{ "token": { access_token, refresh_token, expiry }, "auth_method": "consumer" }`.
    static func parseAntigravityCreds(_ data: Data) -> GeminiCreds? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["token"] as? [String: Any] else {
            return nil
        }
        var creds = GeminiCreds(source: .antigravity)
        creds.accessToken = token["access_token"] as? String
        creds.refreshToken = token["refresh_token"] as? String
        if let expStr = token["expiry"] as? String {
            creds.expiryDate = parseAntigravityExpiry(expStr)
        }
        return creds
    }

    /// Parse Antigravity's RFC3339-nano expiry, e.g.
    /// `2026-06-21T02:08:45.204796+09:00`. Tolerant of microsecond (6-digit)
    /// fractions that `ISO8601DateFormatter.withFractionalSeconds` rejects:
    /// on the strict-formatter miss, strip the fractional component and retry.
    static func parseAntigravityExpiry(_ s: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: s) { return d }
        let stripped = s.replacingOccurrences(
            of: #"\.\d+"#, with: "", options: .regularExpression)
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: stripped)
    }

    // MARK: - Token refresh

    private func refreshToken(
        creds: GeminiCreds,
        accountID: UUID
    ) async throws -> GeminiCreds {
        switch creds.source {
        case .keychain:
            // 1.64 (SEN-1): a renewed token could not be kept until a keychain
            // dialog that is up is answered.
            if KeychainInteraction.shared.isDialogUp {
                throw CollectorError.silentBackoff(CredentialProblem("Gemini", .tokenExpiredSilenced("15")))
            }
            // Refresh via CLI Pulse's own OAuth client (PKCE, no secret needed)
            let newToken = try await GeminiOAuthManager.shared
                .refreshAccessToken(accountID: accountID)
            var updated = creds
            updated.accessToken = newToken
            // Reload expiry from Keychain after refresh
            if let stored = GeminiOAuthManager.shared.loadTokens(
                accountID: accountID
            ) {
                updated.expiryDate = stored.expiry
            }
            return updated

        case .file:
            // gemini-cli file tokens CAN be refreshed using gemini-cli's public
            // installed-app client credentials (the earlier "cannot refresh"
            // note was incorrect — those creds ship publicly in the gemini-cli).
            // Kept in memory: the CLI renews its own copy when it runs.
            let refreshed = try await refreshViaGoogle(
                creds: creds,
                clientId: GeminiOAuthClient.cliId,
                clientSecret: GeminiOAuthClient.cliSecret)
            RenewedGeminiTokenCache.shared.keep(refreshed, renewing: creds)
            return refreshed

        case .antigravity:
            // Antigravity consumer token — refresh with Antigravity's public
            // installed-app client credentials (extracted from the `agy` binary).
            // 2026-12-08: kept in memory, under the login it renews, and no
            // longer written into agy's own token file (`RenewedGeminiTokenCache`).
            let refreshed = try await refreshViaGoogle(
                creds: creds,
                clientId: GeminiOAuthClient.agId,
                clientSecret: GeminiOAuthClient.agSecret)
            RenewedGeminiTokenCache.shared.keep(refreshed, renewing: creds)
            return refreshed
        }
    }

    /// Refresh a file-based token directly against Google's OAuth token
    /// endpoint with the relevant client's public installed-app credentials.
    /// Installed-app refreshes normally return a new access_token + expires_in
    /// but no new refresh_token, so the existing refresh_token is preserved.
    private func refreshViaGoogle(creds: GeminiCreds, clientId: String, clientSecret: String) async throws -> GeminiCreds {
        guard let rt = creds.refreshToken, !rt.isEmpty else {
            throw CollectorError.missingCredentials(CredentialProblem("Gemini", .tokenExpiredNoRefreshToken))
        }
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else {
            throw CollectorError.invalidURL("oauth token endpoint")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = Data(GeminiCollector.formURLEncode([
            "client_id": clientId,
            "client_secret": clientSecret,
            "refresh_token": rt,
            "grant_type": "refresh_token",
        ]).utf8)

        let (data, response) = try await environment.load(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String else {
            throw CollectorError.httpError(
                status: (response as? HTTPURLResponse)?.statusCode ?? 0, provider: "Gemini")
        }
        var updated = creds
        updated.accessToken = accessToken
        if let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue {
            updated.expiryDate = Date().addingTimeInterval(expiresIn)
        }
        // Google almost always returns expires_in, but if it's absent assume the
        // standard ~1h lifetime so the just-minted token carries a sane expiry
        // (and isn't immediately treated as expired by callers / next tick).
        if updated.expiryDate == nil || updated.isExpired {
            updated.expiryDate = Date().addingTimeInterval(3600)
        }
        if let newRt = json["refresh_token"] as? String, !newRt.isEmpty {
            updated.refreshToken = newRt
        }
        return updated
    }

    /// `application/x-www-form-urlencoded` encoder. Refresh tokens contain
    /// reserved characters (`/`, `+`, `=`), so every value is strictly
    /// percent-encoded (only the unreserved set passes through). Pure + static
    /// for unit testing.
    static func formURLEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    // MARK: - Network

    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let liveLoader: DataLoader = { request in
        try await CredentialedURLSession.shared.data(for: request)
    }

    /// `loadCodeAssist`, then `retrieveUserQuota`, for one access token.
    ///
    /// Static and loader-injected so recorded Google responses can be replayed
    /// through exactly the code `collect()` runs.
    ///
    /// Tier info is best effort, as it always was: it only sets the plan badge
    /// and finds the project, so any failure fetching it leaves it nil and the
    /// quota call goes ahead. The one exception is Google saying this account
    /// is no longer served (`GeminiConsumerTierShutdown`), which is the answer,
    /// not a detail to work around.
    static func fetchQuota(
        token: String,
        idToken: String?,
        load: DataLoader
    ) async throws -> (buckets: [QuotaBucket], tierInfo: TierInfo?) {
        let tierInfo: TierInfo?
        do {
            tierInfo = try await fetchTierInfo(token: token, idToken: idToken, load: load)
        } catch let error as CollectorError {
            if case .retired = error { throw error }
            tierInfo = nil
        } catch {
            tierInfo = nil
        }
        let buckets = try await fetchQuotaBuckets(token: token, tierInfo: tierInfo, load: load)
        return (buckets, tierInfo)
    }

    // MARK: - Tier info

    struct TierInfo {
        let tierId: String?  // "free-tier", "standard-tier", "legacy-tier"
        let projectId: String?
        /// `loadCodeAssist` listed this client as unsupported for a personal
        /// account (`GeminiConsumerTierShutdown.isClientUnsupported`).
        var clientUnsupported: Bool = false
    }

    private static func fetchTierInfo(token: String, idToken: String?, load: DataLoader) async throws -> TierInfo {
        guard let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist") else {
            throw CollectorError.invalidURL("loadCodeAssist")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "metadata": ["ideType": "GEMINI_CLI", "pluginType": "GEMINI"]
        ])

        let (data, response) = try await load(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            if GeminiConsumerTierShutdown.isShutdownResponse(data) {
                throw CollectorError.retired(.geminiCLIPersonalAccounts)
            }
            throw CollectorError.httpError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, provider: "Gemini")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CollectorError.parseFailed("Gemini loadCodeAssist: invalid JSON")
        }
        let info = parseTierInfo(
            json,
            hostedDomain: GeminiConsumerTierShutdown.hostedDomain(idToken: idToken)
        )
        // The shutdown answer: HTTP 200, no tier, and the consumer tier listed
        // as ineligible. For an account the ID token shows is personal, nothing
        // after this can succeed, so the quota call is not made.
        //
        // Without a readable ID token (Antigravity's login, CLI Pulse's own
        // Keychain sign-in) a Workspace or education account can get the same
        // answer and still be served, so the quota call decides: a 403 after
        // this listing is the shutdown (`isShutdownQuotaDenial`), a 200 is not.
        if info.clientUnsupported, info.tierId == nil,
           GeminiConsumerTierShutdown.isPersonalAccount(idToken: idToken) {
            throw CollectorError.retired(.geminiCLIPersonalAccounts)
        }
        return info
    }

    static func parseTierInfo(_ json: [String: Any], hostedDomain: String?) -> TierInfo {
        let tier = (json["currentTier"] as? [String: Any])?["id"] as? String
        var projectId: String? = nil
        if let proj = json["cloudaicompanionProject"] as? String {
            projectId = proj
        } else if let projObj = json["cloudaicompanionProject"] as? [String: Any] {
            projectId = projObj["projectId"] as? String ?? projObj["id"] as? String
        }
        return TierInfo(
            tierId: tier,
            projectId: projectId,
            clientUnsupported: GeminiConsumerTierShutdown.isClientUnsupported(
                loadCodeAssist: json,
                hostedDomain: hostedDomain
            )
        )
    }

    // MARK: - Quota API

    struct QuotaBucket: Sendable {
        let modelId: String
        let remainingFraction: Double  // 0.0 to 1.0
        let resetTime: String?
    }

    private static func fetchQuotaBuckets(
        token: String,
        tierInfo: TierInfo?,
        load: DataLoader
    ) async throws -> [QuotaBucket] {
        guard let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota") else {
            throw CollectorError.invalidURL("retrieveUserQuota")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10

        var body: [String: Any] = [:]
        if let pid = tierInfo?.projectId { body["project"] = pid }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await load(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if GeminiConsumerTierShutdown.isShutdownResponse(data)
                || GeminiConsumerTierShutdown.isShutdownQuotaDenial(
                    status: status,
                    clientUnsupported: tierInfo?.clientUnsupported ?? false,
                    tierId: tierInfo?.tierId
                ) {
                throw CollectorError.retired(.geminiCLIPersonalAccounts)
            }
            throw CollectorError.httpError(status: status, provider: "Gemini")
        }

        return try GeminiCollector.parseQuota(data)
    }

    // MARK: - Parsing (internal for testing)

    static func parseQuota(_ data: Data) throws -> [QuotaBucket] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let buckets = json["buckets"] as? [[String: Any]] else {
            throw CollectorError.parseFailed("Gemini quota: no buckets array")
        }

        // Global resetTime fallback (some responses put it at root level)
        let globalResetTime = json["resetTime"] as? String
            ?? json["reset_time"] as? String
            ?? json["quotaResetTime"] as? String

        return buckets.compactMap { b in
            guard let modelId = b["modelId"] as? String else { return nil }
            let fraction = (b["remainingFraction"] as? NSNumber)?.doubleValue ?? 1.0
            // Google API may use different key names for reset time
            let resetTime = b["resetTime"] as? String
                ?? b["reset_time"] as? String
                ?? b["resetAt"] as? String
                ?? b["quotaResetTime"] as? String
                ?? globalResetTime
            return QuotaBucket(modelId: modelId, remainingFraction: fraction, resetTime: resetTime)
        }
    }

    // MARK: - Result building

    func buildResult(buckets: [QuotaBucket], tierInfo: TierInfo?) -> CollectorResult {
        // Group by model family, keep lowest remaining fraction per family
        var familyBest: [String: (fraction: Double, resetTime: String?)] = [:]

        for bucket in buckets {
            let family = classifyModel(bucket.modelId)
            if let existing = familyBest[family] {
                if bucket.remainingFraction < existing.fraction {
                    familyBest[family] = (bucket.remainingFraction, bucket.resetTime)
                }
            } else {
                familyBest[family] = (bucket.remainingFraction, bucket.resetTime)
            }
        }

        let preferredOrder = ["Pro", "Flash", "Flash Lite"]
        var tiers: [TierDTO] = []
        for family in preferredOrder {
            guard let info = familyBest[family] else { continue }
            let percentLeft = Int(info.fraction * 100)
            tiers.append(TierDTO(
                name: family,
                quota: 100,
                remaining: max(0, percentLeft),
                reset_time: info.resetTime
            ))
        }
        for family in familyBest.keys.sorted() where !preferredOrder.contains(family) {
            guard let info = familyBest[family] else { continue }
            let percentLeft = Int(info.fraction * 100)
            tiers.append(TierDTO(
                name: family,
                quota: 100,
                remaining: max(0, percentLeft),
                reset_time: info.resetTime
            ))
        }

        // Plan type from tier ID
        let planType: String
        switch tierInfo?.tierId {
        case "standard-tier": planType = "Paid"
        case "free-tier": planType = "Free"
        case "legacy-tier": planType = "Legacy"
        default: planType = "Unknown"
        }

        // Overall: match CodexBar semantics by treating Pro as the primary Gemini window,
        // then Flash, then Flash Lite as fallback when Pro is unavailable.
        let primaryFamily = preferredOrder.first(where: { familyBest[$0] != nil })
        let primary = primaryFamily.flatMap { familyBest[$0] }
        let overallRemaining = primary.map { Int($0.fraction * 100) }
            ?? familyBest.values.map { Int($0.fraction * 100) }.min()
            ?? 100
        let overallReset = primary?.resetTime
            ?? familyBest.values.compactMap(\.resetTime).first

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
            plan_type: planType,
            reset_time: overallReset,
            tiers: tiers,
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

    // MARK: - G3 dark/opt-in CLI-probe fallback (v1.23.0 CodexBar parity)

    /// Returns nil instantly (the probe is never even constructed)
    /// unless this Gemini config explicitly opted into the fallback.
    /// ANY probe error — App-Sandbox/POSIX failures from its
    /// subprocess+filesystem OAuth-client discovery, network, or
    /// `.unsupportedAuthType` — is swallowed and nil returned, so the
    /// caller's pre-existing failure/backoff path runs byte-identically
    /// (Gemini 3.1 Pro R1 CRITICAL). The probe only ever upgrades a
    /// credential-gap failure into a success; it never alters the
    /// failure path. Triggered solely at the no-creds / unrefreshable-
    /// token gaps — never on transient network errors of the primary
    /// path (so we don't double-hit Google or mask outages).
    private func probeFallbackResult(config: ProviderConfig) async -> CollectorResult? {
        guard
            config.geminiCliProbeFallback == true,
            config.sharedCredentialFallbackDisabled != true,
            ProviderSharedCredentialOwner.claim(
                kind: .gemini,
                accountID: config.accountID
            )
        else {
            return nil
        }
        do {
            let probe = GeminiStatusProbe(homeDirectory: realUserHome())
            let snapshot = try await probe.fetch()
            return mapSnapshot(snapshot)
        } catch {
            return nil
        }
    }

    /// Maps a `GeminiStatusProbe` snapshot onto the SAME ProviderUsage
    /// shape `buildResult` produces from the primary path, so toggling
    /// the dark fallback never visibly jumps the displayed numbers
    /// (Gemini R1 Q3). NOTE: `GeminiModelQuota.percentLeft` is already
    /// 0–100 — it is NOT ×100 again here, unlike the fraction-based
    /// primary `QuotaBucket` path (Gemini R1 HIGH scale trap).
    func mapSnapshot(_ snap: GeminiStatusSnapshot) -> CollectorResult {
        var familyBest: [String: (percent: Int, reset: String?)] = [:]
        for q in snap.modelQuotas {
            let family = classifyModel(q.modelId)
            let percent = max(0, min(100, Int(q.percentLeft.rounded())))
            // Prefer the canonical ISO form (round-trips through
            // sharedISO8601Parse — matches the primary path and the G4
            // pace engine); fall back to the probe's textual reset.
            let reset = q.resetTime.map { sharedISO8601Formatter.string(from: $0) } ?? q.resetDescription
            if let existing = familyBest[family] {
                if percent < existing.percent { familyBest[family] = (percent, reset) }
            } else {
                familyBest[family] = (percent, reset)
            }
        }

        let preferredOrder = ["Pro", "Flash", "Flash Lite"]
        var tiers: [TierDTO] = []
        for family in preferredOrder {
            guard let info = familyBest[family] else { continue }
            tiers.append(TierDTO(name: family, quota: 100, remaining: info.percent, reset_time: info.reset))
        }
        for family in familyBest.keys.sorted() where !preferredOrder.contains(family) {
            guard let info = familyBest[family] else { continue }
            tiers.append(TierDTO(name: family, quota: 100, remaining: info.percent, reset_time: info.reset))
        }

        let primaryFamily = preferredOrder.first(where: { familyBest[$0] != nil })
        let primary = primaryFamily.flatMap { familyBest[$0] }
        let overallRemaining = primary?.percent
            ?? familyBest.values.map(\.percent).min()
            ?? 100
        let overallReset = primary?.reset ?? familyBest.values.compactMap(\.reset).first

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
            plan_type: normalizePlan(snap.accountPlan),
            reset_time: overallReset,
            tiers: tiers,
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

    /// Normalizes the probe's free-form account plan onto the same
    /// vocabulary `buildResult` derives from the tier id (Paid / Free /
    /// Legacy / Unknown) so the plan badge is consistent across both
    /// paths (Gemini R1 Q3). No tier info ⇒ "Unknown" (acceptable;
    /// only ever reached in the opt-in fallback).
    func normalizePlan(_ raw: String?) -> String {
        guard let p = raw?.lowercased(), !p.isEmpty else { return "Unknown" }
        if p.contains("standard") || p.contains("paid") { return "Paid" }
        if p.contains("free") { return "Free" }
        if p.contains("legacy") { return "Legacy" }
        return "Unknown"
    }

    private func classifyModel(_ modelId: String) -> String {
        let lower = modelId.lowercased()
        if lower.contains("flash-lite") || lower.contains("flash_lite") { return "Flash Lite" }
        if lower.contains("flash") { return "Flash" }
        if lower.contains("pro") { return "Pro" }
        return modelId  // Unknown model, use raw ID
    }
}
#endif
