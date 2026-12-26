import Foundation
import CryptoKit
import os

private let apiLogger = Logger(subsystem: "com.clipulse", category: "APIClient")

struct RuntimeCloudConfiguration: Equatable, Sendable {
    static let productionURL =
        "https://gkjwsxotmwrgqsvfijzs.supabase.co"
    static let localInvalidURL = "http://127.0.0.1:0"
    static let localInvalidAnonKey = "qa-local-invalid-anon-key"

    let url: String
    let anonKey: String

    static func resolve(
        runtimeEnvironment: CLIPulseRuntimeEnvironment,
        explicitURL: String?,
        explicitAnonKey: String?,
        infoDictionary: [String: Any],
        environment: [String: String]
    ) -> RuntimeCloudConfiguration {
        let resolvedURL: String
        let resolvedAnonKey: String

        if runtimeEnvironment.allowsProductionCloudEndpoints {
            resolvedURL =
                infoDictionary["SUPABASE_URL"] as? String
                ?? environment["CLI_PULSE_SUPABASE_URL"]
                ?? Self.productionURL
            resolvedAnonKey =
                infoDictionary["SUPABASE_ANON_KEY"] as? String
                ?? environment["CLI_PULSE_SUPABASE_ANON_KEY"]
                ?? ""
        } else {
            resolvedURL = Self.localInvalidURL
            resolvedAnonKey = Self.localInvalidAnonKey
        }

        return RuntimeCloudConfiguration(
            url: runtimeEnvironment.allowsProductionCloudEndpoints
                ? (explicitURL ?? resolvedURL)
                : resolvedURL,
            anonKey: runtimeEnvironment.allowsProductionCloudEndpoints
                ? (explicitAnonKey ?? resolvedAnonKey)
                : resolvedAnonKey
        )
    }
}

public struct ProviderAccountFeatureFlags: Equatable, Sendable {
    public static let readDefaultsKey = "provider_accounts_v2_read"
    public static let writeDefaultsKey = "provider_accounts_v2_write"

    public let readV2: Bool
    public let writeV2: Bool

    public init(readV2: Bool, writeV2: Bool) {
        self.readV2 = readV2
        self.writeV2 = writeV2
    }

    public static func load(
        from defaults: UserDefaults = .standard
    ) -> ProviderAccountFeatureFlags {
        ProviderAccountFeatureFlags(
            readV2: defaults.bool(forKey: readDefaultsKey),
            writeV2: defaults.bool(forKey: writeDefaultsKey)
        )
    }
}

public struct ProviderAccountStatusUpdate: Equatable, Sendable {
    public let accountID: UUID
    public let provider: ProviderKind
    public let isEnabled: Bool

    public init(
        accountID: UUID,
        provider: ProviderKind,
        isEnabled: Bool
    ) {
        self.accountID = accountID
        self.provider = provider
        self.isEnabled = isEnabled
    }
}

public struct ProviderAccountSummaryResult: Sendable {
    public let providers: [ProviderUsage]
    public let providerAccounts: [ProviderAccountUsage]
    public let usedLegacyFallback: Bool

    public init(
        providers: [ProviderUsage],
        providerAccounts: [ProviderAccountUsage],
        usedLegacyFallback: Bool
    ) {
        self.providers = providers
        self.providerAccounts = providerAccounts
        self.usedLegacyFallback = usedLegacyFallback
    }
}

/// Opaque snapshot of the authenticated API session that authorized a
/// background refresh. Callers cannot inspect or construct it; `APIClient`
/// rejects stale writes and UI commits if sign-out/account-switch changes the
/// generation or resolved user.
public struct APIAuthorizationLease: Equatable, Sendable {
    fileprivate let generation: UInt64
    fileprivate let userID: String?
}

/// 1.61: a refresh not attempted because its new tokens could not be written
/// now (a locked iPhone; 1.64, SEN-1: a Mac whose last renewal waits for a
/// keychain dialog). Not a refusal: the session is kept.
public struct SessionRefreshPostponed: Error, Equatable {
    public init() {}
}

#if os(macOS)
/// 1.64 (SEN-1): what the Mac shows when something the user asked for needs the
/// session renewed: they can answer the dialog. Nobody reads it on a locked
/// iPhone (`AppState.shownError`).
extension SessionRefreshPostponed: LocalizedError {
    public var errorDescription: String? { L10n.auth.errorKeychainDialogOpen }
}
#endif

/// 1.61: a count of the app's sign-outs that any thread can read and advance
/// without waiting for the API client's actor (`fenceCurrentSession()`).
///
/// 1.63 (A1): each value it advances to names one sign-out, pending until
/// that sign-out's revocation is done (`complete`). While any is pending, a
/// refresh of a session that was left keeps its new pair for it
/// (`APIClient.parkRotation`).
///
/// Lock order: this lock → `SessionTokenStore`'s lock → the Keychain (the
/// Watch: this lock → `WatchRotationPersistence`'s lock → the Keychain).
/// `ifNotAdvanced` runs the token handler's persist step
/// (`APIClient.setTokenRefreshHandler`) under this lock, and that writes
/// through `SessionTokenStore`, which writes the Keychain under its own
/// lock. Nothing takes them in the other order: `SessionTokenStore` and the
/// Keychain never call the fence, and the persist step never calls the
/// fence API or waits for the main thread.
final class SignOutFence: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    private var pending: Set<UInt64> = []
    var value: UInt64 { lock.lock(); defer { lock.unlock() }; return count }
    /// 1.63 (A1): returns the value it advanced to, which names this sign-out.
    @discardableResult
    func advance() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        count &+= 1
        pending.insert(count)
        return count
    }
    /// 1.63 (A1): whether a sign-out's revocation is still to be done.
    var hasPending: Bool { lock.lock(); defer { lock.unlock() }; return !pending.isEmpty }
    /// 1.63 (A1): sign-out `value`'s revocation is done.
    func complete(_ value: UInt64) { lock.lock(); pending.remove(value); lock.unlock() }
    /// 1.63 (A1): runs `body` only if no sign-out has come since `mark`,
    /// holding the lock `advance` takes, so no sign-out can come between the
    /// check and `body`: a sign-out either comes after `body` (and reads what
    /// it wrote) or before it (and `body` does not run). True if it ran.
    func ifNotAdvanced(since mark: UInt64, _ body: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard count == mark else { return false }
        body()
        return true
    }
}

/// 1.63 (A1): the session a sign-out leaves, as the caller read it at the
/// moment of the sign-out: the app's stored pair, or the Watch's. Both tokens
/// come from one read, so the pair is never an access token of one session
/// with the refresh token of another. `APIClient.beginRevocation` revokes
/// with it when the client no longer holds that session itself. Empty strings
/// read as nil.
public struct RevocationSnapshot: Equatable, Sendable {
    public let accessToken: String?
    public let refreshToken: String?

    public init(accessToken: String?, refreshToken: String?) {
        self.accessToken = accessToken.flatMap { $0.isEmpty ? nil : $0 }
        self.refreshToken = refreshToken.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// 1.63 (A1): one sign-out's revocation, bound to the session it leaves.
/// `APIClient.beginRevocation` makes it (and takes that session out of the
/// client); `APIClient.revoke` finishes it. Opaque outside CLIPulseCore.
/// 1.64 (A1b): `APIClient.beginLinkRevocation` makes one too, for the server
/// session an identity link left, with no fence and nothing removed from the
/// client. 1.65: and for the session of a sign-in whose profile could not be
/// read (`signInProfile`).
public struct RevocationHandle: Sendable {
    /// The access token of the session taken out of the client, as the client
    /// held it; nil when the client did not hold the session being left.
    public let removedAccessToken: String?
    /// What the caller read at the sign-out (`AuthManager` compares the
    /// Keychain with it).
    let snapshotAccessToken: String?
    /// The sign-out's fence value; nil for account deletion, which does not fence.
    let fence: UInt64?
    /// The session's epoch, when the client held it.
    let epoch: UInt64?
    /// The pair to revoke with, from exactly one source.
    let accessToken: String?
    let refreshToken: String?
    /// The refresh of that session still out when the revocation began.
    let flightID: UInt64?
}

/// 1.63 (A1): one waiter on a refresh flight (a sign-out's bounded wait),
/// woken once by whichever comes first: the flight finishing, the deadline,
/// or the waiter's task being cancelled. Removed from the flight afterwards,
/// so nothing keeps observing a flight past its deadline.
private final class FlightObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func fire() {
        lock.lock()
        fired = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

public actor APIClient {
    private enum AuthorizationLeaseError: LocalizedError {
        case changed

        var errorDescription: String? {
            "Authorization session changed; write cancelled"
        }
    }

    private let supabaseURL: String
    private let supabaseAnonKey: String
    private let runtimeEnvironment: CLIPulseRuntimeEnvironment

    private var accessToken: String?
    private var refreshToken: String?
    public private(set) var userId: String?

    /// Internal for `CredentialedRequestsNoStoreTests`, which pins what it keeps.
    let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var providerAccountFlags: ProviderAccountFeatureFlags
    /// Serializes user-controlled status writes so an older, slower request
    /// cannot land after a newer toggle and overwrite the final cloud state.
    private var providerAccountStatusWriteTail: Task<Bool, Never>?
    /// Logical order assigned synchronously by AppState. Unstructured Tasks
    /// may reach this actor out of creation order, so network invocation order
    /// alone is not sufficient to preserve the user's latest toggle.
    private var highestProviderAccountStatusRevision: UInt64 = 0
    private var authorizationGeneration: UInt64 = 0
    /// Changes when a session is installed or removed (sign-in, restore,
    /// sign-out, `updateToken` with a different token), never on a refresh
    /// rotation of the same session. See `takeSession(ifEpoch:)`.
    private var sessionEpoch: UInt64 = 0
    /// 1.61: the app's sign-outs, counted the moment each happens
    /// (`fenceCurrentSession()`, from the main thread, before the sign-out's
    /// own work reaches this actor). A session installed before the latest
    /// sign-out is fenced: its refreshes are neither installed nor persisted,
    /// and `signOutServer` removes it whatever token it was handed (1.63: the
    /// sign-out it was installed before, `sessionFenceMark < fence`).
    private nonisolated let signOutFence = SignOutFence()
    /// `signOutFence` when the current session epoch began.
    private var sessionFenceMark: UInt64 = 0
    private var externalAuthorizationTransitionGeneration: UInt64 = 0
    /// The exact lease whose refresh token was rejected and compare-cleared.
    /// Kept only until DataRefreshManager consumes the expiry or a different
    /// authorization session supersedes it.
    private var pendingExpiredAuthorizationLease:
        APIAuthorizationLease?
    /// Until when `syncDailyUsage` skips `replace_daily_usage`, which last
    /// answered 404 (migrate_v0.84 not on the server), and sends to
    /// `upsert_daily_usage` instead. Nil: ask the new RPC.
    private var replaceDailyUsageUnavailableUntil: Date?

    /// Called after a successful token refresh with (newAccessToken, newRefreshToken).
    /// Set by AppState, and on the Watch by `WatchAppState`
    /// (`WatchRotationPersistence`), to persist rotated tokens to Keychain.
    /// 1.63 (A1): runs under the sign-out fence's lock (`setTokenRefreshHandler`).
    public var onTokenRefreshed: (@Sendable (String, String) -> Void)?
    /// 1.63 (A1): `setTokenRotationObserver`.
    private var onTokenRotated: (@Sendable (String) -> Void)?

    /// 1.61 (B1): who renews a session this client does not own. Returns a new
    /// access token, or throws (and the session is kept: the renewer decides
    /// whether its answer ends the session).
    public typealias SessionRenewer = @Sendable () async throws -> String

    /// Set for the Watch's session that came from the iPhone: the iPhone owns
    /// its refresh token, so a refresh asks the iPhone instead of the server
    /// (`WatchCredentialRelay`). Belongs to one session: installing or
    /// removing a session clears it.
    private var sessionRenewer: SessionRenewer?

    /// 1.61: whether a refresh's new tokens could be written now. Refreshing
    /// spends the refresh token on the server; on a locked iPhone the new pair
    /// could not reach the Keychain, which would keep the spent one for the
    /// next launch. Nil: always.
    private var rotationPersistenceCheck: (@Sendable () async -> Bool)?

    public func setRotationPersistenceCheck(_ check: (@Sendable () async -> Bool)?) {
        rotationPersistenceCheck = check
    }

    /// 1.61: asks the system for time to finish a refresh (iOS: a background
    /// task), returning what ends it. A refresh the server has rotated must
    /// also be written before the app is suspended.
    public typealias BackgroundTimeRequest = @Sendable () async -> (@Sendable () -> Void)
    private var refreshBackgroundTime: BackgroundTimeRequest?

    public func setRefreshBackgroundTime(_ request: BackgroundTimeRequest?) {
        refreshBackgroundTime = request
    }

    /// Whether an expired or refused access token can be renewed at all.
    private var canRenewSession: Bool { refreshToken != nil || sessionRenewer != nil }

    public init(
        token: String? = nil,
        supabaseURL: String? = nil,
        supabaseAnonKey: String? = nil,
        session: URLSession? = nil,
        providerAccountFlags: ProviderAccountFeatureFlags? = nil,
        runtimeEnvironment: CLIPulseRuntimeEnvironment = .current
    ) {
        let cloudConfiguration = RuntimeCloudConfiguration.resolve(
            runtimeEnvironment: runtimeEnvironment,
            explicitURL: supabaseURL,
            explicitAnonKey: supabaseAnonKey,
            infoDictionary: Bundle.main.infoDictionary ?? [:],
            environment: ProcessInfo.processInfo.environment
        )
        self.accessToken = token
        self.providerAccountFlags =
            providerAccountFlags ?? ProviderAccountFeatureFlags.load()
        self.supabaseURL = cloudConfiguration.url
        self.supabaseAnonKey = cloudConfiguration.anonKey
        self.runtimeEnvironment = runtimeEnvironment
        // `session` injectable for tests (URLProtocol stub). Production makes
        // its own from the configuration that keeps nothing on disk
        // (`CredentialedURLSession`): every request here carries the account's
        // token, and the sign-in POSTs carry a password or a refresh token and
        // get the new tokens back. Up to 1.56 this was
        // `URLSessionConfiguration.default`, whose cache stored all of that in
        // the app's Cache.db.
        if let session {
            self.session = session
        } else {
            let config = CredentialedURLSession.makeConfiguration()
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.waitsForConnectivity = true
            self.session = URLSession(configuration: config)
        }
    }

    /// The Supabase endpoint this client actually resolved, after channel
    /// policy has been applied. `supabaseURL` / `supabaseAnonKey` are private,
    /// so this is the only public window onto the resolved pair.
    ///
    /// It exists for the **QA isolation contract**: a QA build must ignore
    /// explicit cloud overrides and stay pinned to the local invalid endpoint,
    /// never production (`RuntimeCloudConfigurationTests`). `realtimeConfiguration()`
    /// used to serve that role incidentally — it was the remote terminal's
    /// config factory that happened to expose the same two values — and it went
    /// with the session plane in v1.52.1. Naming the accessor for the contract
    /// it actually serves means the next deletion cannot take it by accident.
    public var resolvedCloudEndpoint: (url: String, anonKey: String) {
        (supabaseURL, supabaseAnonKey)
    }

    /// A new session epoch: a session installed or removed. It is not fenced
    /// by any sign-out that came before it.
    private func beginSessionEpoch() {
        sessionEpoch &+= 1
        sessionFenceMark = signOutFence.value
        retireSupersededFlights()
    }

    /// Whether the app signed out after the session held now was installed.
    private var isSessionFenced: Bool { signOutFence.value != sessionFenceMark }

    /// 1.61: the app is signing out (`AppState.signOut()`), callable from any
    /// thread and effective at once. The sign-out itself reaches this actor
    /// later (`signOutServer`), and until then a refresh that was already out,
    /// a session restore's among them, could land: it would rotate the
    /// session the user just left, write the new pair to the Keychain, and
    /// leave `signOutServer` holding a token that no longer matches, so the
    /// tokens survived the sign-out and the next restore signed back in.
    ///
    /// 1.63 (A1): returns the fence value it advanced to. The caller hands it
    /// to `beginRevocation(fence:snapshot:)`: the session the client holds
    /// then is the one this sign-out leaves only if it was installed before it.
    /// The Watch fences each of its sign-outs too, and each sign-in that
    /// replaces its stored session (`WatchSignOut.clearForNewSession`).
    public nonisolated func fenceCurrentSession() -> UInt64 {
        signOutFence.advance()
    }

    /// 1.63 (A1): a fenced sign-out that revokes nothing (the Watch's, of a
    /// session the iPhone relayed or of none) is done at once, and so is a
    /// Watch sign-in's clear of the session it replaces, which revokes
    /// nothing either (1.64, P2-7).
    public nonisolated func releaseFence(_ fence: UInt64) {
        signOutFence.complete(fence)
    }

    /// 1.63 (A1): whether a sign-out's revocation is still to be done. No
    /// session restore runs meanwhile (`AppState.restoreSession`): it could
    /// read the session being left and sign back in to it.
    public nonisolated var hasPendingSignOut: Bool { signOutFence.hasPending }

    /// 1.61: the sign-outs so far, read at once from any thread. A restore
    /// reads it when it starts (`adoptStoredSession(…, fenceAtStart:)`), so a
    /// sign-out before the restore reached this actor still fences the
    /// session it installs.
    public nonisolated var signOutFenceValue: UInt64 { signOutFence.value }

    /// 1.61: whether the session `epoch` names is still the one held, and no
    /// sign-out has come since. A restore answers for that session only.
    public func holdsSession(epoch: UInt64) -> Bool {
        sessionEpoch == epoch && !isSessionFenced
    }

    public func updateToken(_ token: String?) {
        if accessToken != token {
            authorizationGeneration &+= 1
            beginSessionEpoch()
            pendingExpiredAuthorizationLease = nil
        }
        self.accessToken = token
    }

    public func updateRefreshToken(_ token: String?) {
        self.refreshToken = token
    }

    /// The persist step for each new pair of the held session: a refresh's
    /// rotation, an identity link's new pair.
    ///
    /// 1.63 (A1): it runs under the sign-out fence's lock (see
    /// `SignOutFence`), so that no sign-out can come between the decision to
    /// keep the pair and its write. It must only write the pair (AppState:
    /// `persistRotatedTokens`, which goes through `SessionTokenStore`; the
    /// Watch, 1.64 (P2-7): `WatchRotationPersistence.persist`): never call
    /// the fence API (`fenceCurrentSession`, `signOutFenceValue`,
    /// `hasPendingSignOut`, `releaseFence`), and never hop to or wait for the
    /// main thread. Anything else goes in `setTokenRotationObserver`.
    /// `persistHeldPairAgain` calls it too, under the same lock, for a pair
    /// the Watch's Keychain refused.
    public func setTokenRefreshHandler(_ handler: @escaping @Sendable (String, String) -> Void) {
        self.onTokenRefreshed = handler
    }

    /// 1.63 (A1): called with the new access token after each pair the
    /// handler above wrote, outside the fence's lock and still on this actor,
    /// so rotations are announced in the order they were written (AppState:
    /// `announceRotatedAccessToken`, which tells the paired Watch).
    public func setTokenRotationObserver(_ observer: (@Sendable (String) -> Void)?) {
        self.onTokenRotated = observer
    }

    /// 1.64 (P2-7): hands the held session's pair to the token handler again,
    /// for a write the Keychain refused (the Watch's `WatchRotationPersistence`).
    /// It runs under the sign-out fence's lock, as a refresh's install and
    /// write do (`refreshAccessToken`), so nothing is written once a sign-out
    /// or a new sign-in has fenced the session. The pair is the client's
    /// newest, and this and every install run on this actor, so it never puts
    /// back a pair older than one already written. Nothing for a session
    /// renewed elsewhere or none held. Not announced: nothing rotated. True
    /// when the handler ran, whatever its write did.
    @discardableResult
    func persistHeldPairAgain() -> Bool {
        guard sessionRenewer == nil,
              let access = accessToken, !access.isEmpty,
              let refresh = refreshToken, !refresh.isEmpty,
              let handler = onTokenRefreshed
        else { return false }
        return signOutFence.ifNotAdvanced(since: sessionFenceMark) { handler(access, refresh) }
    }

    public func getToken() -> String? {
        return accessToken
    }

    public func getRefreshToken() -> String? {
        return refreshToken
    }

    public func authorizationLease(
        expectedUserID: String? = nil
    ) -> APIAuthorizationLease? {
        guard accessToken != nil else { return nil }
        if let expectedUserID {
            guard
                !expectedUserID.isEmpty,
                userId == expectedUserID
            else {
                return nil
            }
        }
        return APIAuthorizationLease(
            generation: authorizationGeneration,
            userID: userId
        )
    }

    /// Returns whether a previously captured authorization snapshot still
    /// represents the active signed-in session. Refresh pipelines use this
    /// immediately before committing read results to UI/notification state,
    /// not only before uploading writes.
    func isAuthorizationLeaseCurrent(
        _ lease: APIAuthorizationLease
    ) -> Bool {
        do {
            try ensureAuthorizationLeaseIsCurrent(lease)
            return true
        } catch {
            return false
        }
    }

    /// Returns true exactly when a token-expired result still belongs to the
    /// refresh that captured `lease`. A rejected refresh token invalidates the
    /// generation before the error reaches DataRefreshManager, so ordinary
    /// lease equality is insufficient; the compare-and-clear path records the
    /// originating lease here. A subsequent sign-in clears that record.
    func consumeTokenExpiry(
        for lease: APIAuthorizationLease
    ) -> Bool {
        if isAuthorizationLeaseCurrent(lease) {
            return true
        }
        guard
            pendingExpiredAuthorizationLease == lease,
            accessToken == nil,
            refreshToken == nil
        else {
            return false
        }
        pendingExpiredAuthorizationLease = nil
        return true
    }

    public func updateProviderAccountFeatureFlags(
        _ flags: ProviderAccountFeatureFlags
    ) {
        providerAccountFlags = flags
    }

    /// Begin a newest-wins externally coordinated auth transition (used by
    /// watchOS). A later generation permanently invalidates installs from
    /// earlier OTP/restore/phone-auth tasks.
    @discardableResult
    public func beginExternalAuthorizationTransition(
        generation: UInt64
    ) -> Bool {
        guard generation > externalAuthorizationTransitionGeneration else {
            return false
        }
        externalAuthorizationTransitionGeneration = generation
        if accessToken != nil || refreshToken != nil || userId != nil {
            authorizationGeneration &+= 1
        }
        beginSessionEpoch()
        pendingExpiredAuthorizationLease = nil
        accessToken = nil
        refreshToken = nil
        sessionRenewer = nil
        userId = nil
        return true
    }

    /// Atomically install an externally authenticated session only when its
    /// transition is still current.
    ///
    /// `renewer` (1.61, B1): a session someone else renews (the Watch's from
    /// the iPhone) is installed with its renewer and without a refresh token.
    @discardableResult
    public func installExternalAuthenticatedSession(
        accessToken: String,
        refreshToken: String?,
        userID: String,
        transitionGeneration: UInt64,
        renewer: SessionRenewer? = nil
    ) -> Bool {
        guard
            transitionGeneration
                == externalAuthorizationTransitionGeneration,
            !accessToken.isEmpty,
            !userID.isEmpty
        else {
            return false
        }
        installAuthenticatedSession(
            accessToken: accessToken,
            userID: userID
        )
        if let renewer {
            self.refreshToken = nil
            self.sessionRenewer = renewer
        } else {
            self.refreshToken = refreshToken
        }
        return true
    }

    /// 1.61 (B1): a session that a renewer renews, for a client that checks it
    /// before it is installed (the Watch's restore). Clears the refresh token.
    public func setSessionRenewer(_ renewer: SessionRenewer?) {
        sessionRenewer = renewer
        if renewer != nil { refreshToken = nil }
    }

    /// 1.61 (B1): a new access token for the session this client holds,
    /// renewed elsewhere (the iPhone's refresh, sent to the Watch). The same
    /// session, as after a refresh: no new authorization generation. Ignored
    /// when the client holds no session or is not renewed elsewhere, and for
    /// a token that expires no later than the one held: queued transfers can
    /// arrive after a newer token came by reply.
    @discardableResult
    public func adoptRenewedAccessToken(_ token: String) -> Bool {
        guard sessionRenewer != nil, let held = accessToken, !token.isEmpty, token != held else { return false }
        if let newExpiry = Self.jwtExpiry(token), let heldExpiry = Self.jwtExpiry(held), newExpiry <= heldExpiry {
            return false
        }
        accessToken = token
        pendingExpiredAuthorizationLease = nil
        return true
    }

    private func installAuthenticatedSession(
        accessToken: String,
        userID: String?
    ) {
        // A successful sign-in is a new authorization session even when a
        // test/stub happens to return the same token text.
        authorizationGeneration &+= 1
        beginSessionEpoch()
        pendingExpiredAuthorizationLease = nil
        sessionRenewer = nil
        self.accessToken = accessToken
        self.userId = userID
    }

    private func updateResolvedUserID(_ userID: String) {
        if self.userId != userID {
            authorizationGeneration &+= 1
            pendingExpiredAuthorizationLease = nil
            self.userId = userID
        }
    }

    private func ensureAuthorizationLeaseIsCurrent(
        _ lease: APIAuthorizationLease?
    ) throws {
        guard let lease else { return }
        guard
            accessToken != nil,
            lease.generation == authorizationGeneration,
            lease.userID == userId
        else {
            throw AuthorizationLeaseError.changed
        }
    }

    // MARK: - Token Refresh

    /// Attempt to refresh the access token using the stored refresh token.
    /// Returns the new access token and refresh token, or throws on failure.
    /// In-flight refresh, so concurrent 401s coalesce onto ONE network refresh.
    /// NEW-H5: Supabase rotates the refresh token one-time per use. APIClient is
    /// an actor, but `refreshAccessToken` suspends at the network `await`, so
    /// re-entrancy let multiple concurrent 401s each refresh with the SAME
    /// captured token; the server rotated it on the first and rejected the rest,
    /// which then wiped the freshly-set tokens → spurious forced logout.
    ///
    /// 1.63 (A1): a flight is bound to the session it refreshes, captured when
    /// it is created and handed to `performRefresh`: the session's epoch and
    /// the refresh token it spends (or the renewer, for a session renewed
    /// elsewhere). Up to 1.62 the task read the refresh token only when it
    /// started, so a session change queued in between made a flight labelled
    /// for one session refresh another.
    private struct RefreshIdentity: Sendable {
        let id: UInt64
        let epoch: UInt64
        /// The refresh token it spends; nil for a renewal.
        let refreshToken: String?
        let renewer: SessionRenewer?
    }
    private struct RefreshFlight {
        let identity: RefreshIdentity
        let task: Task<(accessToken: String, refreshToken: String), Error>
        /// Sign-outs waiting for it (`waitForFlight`), each removed by its
        /// waiter once it wakes.
        var observers: [UInt64: FlightObserver] = [:]
    }
    /// Every flight still out, by id. Usually one; one per session at most
    /// joins (`joinableFlightID`).
    private var refreshFlights: [UInt64: RefreshFlight] = [:]
    private var joinableFlightID: UInt64?
    private var lastRefreshID: UInt64 = 0
    private var lastObserverID: UInt64 = 0

    /// 1.63 (A1): a flight's new pair that came back for a session the app
    /// had signed out of (`fenceCurrentSession`), or that this client no
    /// longer held, while a revocation was pending. Never installed, never
    /// persisted, never returned to the flight's callers: the server spent
    /// `spentRefreshToken` for it, so it is the only pair that session still
    /// has. Only the revocation of that same session takes it out
    /// (`takeParkedRotation`, matching the refresh token it was minted from
    /// and the epoch); kept at most `parkedRotationLimit`, and cleared once no
    /// revocation is pending.
    private struct ParkedRotation {
        let epoch: UInt64
        let spentRefreshToken: String
        let accessToken: String
        let refreshToken: String
    }
    private var parkedRotations: [ParkedRotation] = []
    private static let parkedRotationLimit = 4

    /// 1.63 (A1): revocations begun and not finished (`beginRevocation`;
    /// 1.64 (A1b): and `beginLinkRevocation`).
    private var activeRevocations = 0

    /// Tests only: right before each step whose decision a sign-out's fence
    /// can change (each is atomic with the fence): a refresh's install, its
    /// refusal's clear, the classification of its failure (the decision is
    /// made; the waiter checks again), an identity link's install.
    enum FenceCheckSite: Sendable { case refreshInstall, refreshRefusal, refreshFailureDecided, linkInstall }
    private var fenceCheckHookForTesting: (@Sendable (FenceCheckSite) -> Void)?

    func setFenceCheckHookForTesting(_ hook: (@Sendable (FenceCheckSite) -> Void)?) {
        fenceCheckHookForTesting = hook
    }

    /// Tests only: where a flight is.
    enum RefreshStage: Sendable { case willStart, didFinish }
    typealias RefreshStageHook = @Sendable (RefreshStage) async -> Void
    private var refreshStageHookForTesting: RefreshStageHook?

    func setRefreshStageHookForTesting(_ hook: RefreshStageHook?) {
        refreshStageHookForTesting = hook
    }

    public func refreshAccessToken() async throws -> (accessToken: String, refreshToken: String) {
        let identity: RefreshIdentity
        let task: Task<(accessToken: String, refreshToken: String), Error>
        // Single-flight: if a refresh is already running, await its result
        // instead of starting a second one with the same (one-time) token.
        // 1.63 (A1): only one for this same session. One started for a
        // session that has since been replaced or removed is that session's.
        if let id = joinableFlightID, let flight = refreshFlights[id], flight.identity.epoch == sessionEpoch {
            identity = flight.identity
            task = flight.task
        } else {
            let renewer = sessionRenewer
            guard renewer != nil || refreshToken != nil else { throw APIError.tokenExpired }
            lastRefreshID &+= 1
            let flightIdentity = RefreshIdentity(
                id: lastRefreshID,
                epoch: sessionEpoch,
                refreshToken: renewer == nil ? refreshToken : nil,
                renewer: renewer
            )
            let flightTask = Task { () async throws -> (accessToken: String, refreshToken: String) in
                let result: Result<(accessToken: String, refreshToken: String), Error>
                do {
                    result = .success(try await self.performRefresh(flightIdentity))
                } catch {
                    result = .failure(error)
                }
                await self.flightDidFinish(flightIdentity.id)
                return try result.get()
            }
            refreshFlights[flightIdentity.id] = RefreshFlight(identity: flightIdentity, task: flightTask)
            joinableFlightID = flightIdentity.id
            identity = flightIdentity
            task = flightTask
        }
        let pair: (accessToken: String, refreshToken: String)
        do {
            pair = try await task.value
        } catch {
            // 1.63 (A1): a failure, too, is for a caller of the session still
            // held and not signed out of. For one left meanwhile it is a
            // cancellation: no expiry to act on, no error to show.
            if identity.renewer == nil, sessionEpoch != identity.epoch || isSessionFenced {
                throw CancellationError()
            }
            throw error
        }
        // 1.63 (A1): the session may have changed between the flight's end
        // and this caller resuming: its pair goes to a caller of that same
        // session only. (A renewal's answer is returned as before, 1.61.)
        if identity.renewer == nil, sessionEpoch != identity.epoch || isSessionFenced {
            throw CancellationError()
        }
        return pair
    }

    /// 1.63 (A1): a flight is over: it no longer joins, and every sign-out
    /// waiting for it wakes.
    private func flightDidFinish(_ id: UInt64) {
        guard let flight = refreshFlights.removeValue(forKey: id) else { return }
        if joinableFlightID == id { joinableFlightID = nil }
        for observer in flight.observers.values { observer.fire() }
    }

    /// 1.63 (A1): flights a revocation is bound to (`bindRevocationFlight`;
    /// 1.64 (A1b): a link's cleanup too), by id, with how many revocations
    /// are: kept when their session is gone.
    private var revocationFlightReferences: [UInt64: Int] = [:]

    private func releaseFlightReference(_ id: UInt64) {
        guard let count = revocationFlightReferences[id] else { return }
        revocationFlightReferences[id] = count > 1 ? count - 1 : nil
    }

    /// 1.63 (A1): binds a revocation to the refresh still out that spends
    /// `refreshToken`, if any: `revoke` waits for it, and it is kept when its
    /// session is gone (`retireSupersededFlights`).
    private func bindRevocationFlight(spending refreshToken: String?) -> UInt64? {
        let flightID = refreshToken.flatMap { spending in
            refreshFlights.values.first { $0.identity.refreshToken == spending }?.identity.id
        }
        if let flightID { revocationFlightReferences[flightID, default: 0] += 1 }
        return flightID
    }

    /// 1.63 (A1): a flight of a session that is gone, and that no revocation
    /// is bound to, is retired when the session changes: no longer tracked,
    /// and a refresh-token flight is cancelled (its answer could only be
    /// dropped). Without this, every replaced session's flight stayed here
    /// until its request ended. A renewal (the Watch's, from the iPhone) is
    /// only let go: its answer is still returned to its caller (1.61).
    private func retireSupersededFlights() {
        for (id, flight) in refreshFlights
        where flight.identity.epoch != sessionEpoch && revocationFlightReferences[id] == nil {
            refreshFlights[id] = nil
            if joinableFlightID == id { joinableFlightID = nil }
            for observer in flight.observers.values { observer.fire() }
            if flight.identity.renewer == nil { flight.task.cancel() }
        }
    }

    /// 1.63 (A1): whether the session `flight` is for is still the one held,
    /// with the refresh token it spends, and no sign-out has fenced it.
    private func isCurrent(_ flight: RefreshIdentity) -> Bool {
        sessionEpoch == flight.epoch && refreshToken == flight.refreshToken && !isSessionFenced
    }

    private func performRefresh(_ flight: RefreshIdentity) async throws -> (accessToken: String, refreshToken: String) {
        if let hook = refreshStageHookForTesting { await hook(.willStart) }
        if let renewer = flight.renewer {
            return try await performRenewal(flight, with: renewer)
        }
        guard let spending = flight.refreshToken else {
            throw APIError.tokenExpired
        }
        // 1.63 (A1): the session may have changed before this task started.
        guard isCurrent(flight) else { throw CancellationError() }
        // 1.61: no answer for now, never a refusal: the session is kept, and
        // the refresh happens once the device is unlocked.
        if let check = rotationPersistenceCheck {
            let canPersist = await check()
            guard isCurrent(flight) else { throw CancellationError() }
            if !canPersist { throw SessionRefreshPostponed() }
        }
        let endBackgroundTime = await refreshBackgroundTime?()
        defer { endBackgroundTime?() }
        // 1.61: the waits above let a sign-out or another refresh in.
        guard isCurrent(flight) else { throw CancellationError() }
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=refresh_token") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.httpBody = try encoder.encode(RefreshTokenRequest(refresh_token: spending))

        // 1.63 (A1): whatever comes back, it is acted on only for the session
        // this flight is for, still held, with no sign-out since. A failure
        // for a session that was left (a network error, a refusal, a body
        // that does not decode) is a cancellation: no compare-and-clear, no
        // expiry handed to the app, no error for anyone to show.
        let answer: (Data, URLResponse)
        do {
            answer = try await session.data(for: request)
        } catch {
            guard isCurrent(flight) else { throw CancellationError() }
            fenceCheckHookForTesting?(.refreshFailureDecided)
            throw error
        }
        let (data, response) = answer
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard isCurrent(flight) else {
            // Success-side stale guard (Codex review of NEW-H5; 1.61 for a
            // fenced session). Up to 1.62 the pair was returned to the
            // callers; it belongs to the session that was left, and is parked
            // for that session's revocation instead: the server spent the old
            // refresh token, so it is the only pair the session still has.
            if (200...299).contains(status), let auth = try? decode(SupabaseAuthResponse.self, from: data) {
                parkRotation(
                    ParkedRotation(epoch: flight.epoch, spentRefreshToken: spending,
                                   accessToken: auth.access_token, refreshToken: auth.refresh_token ?? spending)
                )
            }
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse else {
            fenceCheckHookForTesting?(.refreshFailureDecided)
            throw APIError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            // 1.60: only a refusal ends the session. Up to 1.60.0 every non-2xx
            // here cleared the tokens, so a 5xx or a 429 from the auth server
            // signed the user out exactly as a dead refresh token does. Those
            // are "no answer": keep the session and report the status.
            guard Self.isDefinitiveRefreshRejection(status: http.statusCode, body: body) else {
                fenceCheckHookForTesting?(.refreshFailureDecided)
                throw Self.httpFailure(status: http.statusCode, body: body)
            }
            // Refused, for the session still held: its tokens go, and the
            // expiry is recorded for the lease that saw it. 1.63 (A1): under
            // the fence's lock, as the success side installs: a sign-out that
            // came after the check above makes it a cancellation, with nothing
            // cleared and no expiry recorded.
            fenceCheckHookForTesting?(.refreshRefusal)
            let cleared = signOutFence.ifNotAdvanced(since: sessionFenceMark) {
                let expiredLease = APIAuthorizationLease(
                    generation: self.authorizationGeneration,
                    userID: self.userId
                )
                self.authorizationGeneration &+= 1
                self.accessToken = nil
                self.refreshToken = nil
                self.pendingExpiredAuthorizationLease = expiredLease
            }
            guard cleared else { throw CancellationError() }
            throw APIError.tokenExpired
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let newAccess = auth.access_token
        let newRefresh = auth.refresh_token ?? spending

        // 1.63 (A1): installed and handed to `onTokenRefreshed` (the Keychain
        // write) under the sign-out fence's own lock: a sign-out either comes
        // after the write, and reads the pair it wrote, or before it, and the
        // pair is parked for its revocation instead. Nothing is written back
        // after a sign-out has read and deleted the stored session (the Watch
        // fences before it reads and deletes, and, 1.64 (P2-7), before a
        // sign-in that replaces the stored session deletes it). Only the
        // install and the write run under that lock; the Watch is told after
        // (`onTokenRotated`).
        fenceCheckHookForTesting?(.refreshInstall)
        let installed = signOutFence.ifNotAdvanced(since: sessionFenceMark) {
            self.accessToken = newAccess
            self.refreshToken = newRefresh
            self.pendingExpiredAuthorizationLease = nil
            // Notify so caller can persist to Keychain
            self.onTokenRefreshed?(newAccess, newRefresh)
        }
        guard installed else {
            parkRotation(
                ParkedRotation(epoch: flight.epoch, spentRefreshToken: spending,
                               accessToken: newAccess, refreshToken: newRefresh)
            )
            throw CancellationError()
        }
        onTokenRotated?(newAccess)

        if let hook = refreshStageHookForTesting { await hook(.didFinish) }
        return (newAccess, newRefresh)
    }

    /// 1.63 (A1): keeps a left session's new pair for its revocation, when
    /// one is pending; otherwise nobody could use it, and it is dropped.
    private func parkRotation(_ rotation: ParkedRotation) {
        guard activeRevocations > 0 || signOutFence.hasPending else { return }
        parkedRotations.removeAll { $0.spentRefreshToken == rotation.spentRefreshToken }
        parkedRotations.append(rotation)
        if parkedRotations.count > Self.parkedRotationLimit {
            parkedRotations.removeFirst(parkedRotations.count - Self.parkedRotationLimit)
        }
    }

    /// 1.63 (A1): takes out the rotation minted from `spentRefreshToken`, and
    /// of session `epoch` when the revocation knows it; leaves every other.
    private func takeParkedRotation(spentRefreshToken: String, epoch: UInt64?) -> ParkedRotation? {
        guard let index = parkedRotations.firstIndex(where: {
            $0.spentRefreshToken == spentRefreshToken && (epoch == nil || $0.epoch == epoch)
        }) else {
            return nil
        }
        return parkedRotations.remove(at: index)
    }

    /// 1.61 (B1): a session renewed elsewhere. No request to the auth server:
    /// the renewer's answer is the new access token. Its errors are passed on
    /// and the session is kept as it is, so a renewer that cannot be reached
    /// never signs anyone out. A result that arrives after the session changed
    /// is returned to its caller and installed nowhere.
    ///
    /// Not fenced (1.61): a renewal's answer is an access token from the
    /// iPhone, not a rotation this client could revoke with. The Watch's
    /// sign-out lets the client go of such a session, and revokes nothing.
    private func performRenewal(
        _ flight: RefreshIdentity,
        with renewer: SessionRenewer
    ) async throws -> (accessToken: String, refreshToken: String) {
        let newAccess = try await renewer()
        guard !newAccess.isEmpty else { throw APIError.invalidResponse }
        guard sessionEpoch == flight.epoch, sessionRenewer != nil, accessToken != nil else {
            return (newAccess, "")
        }
        accessToken = newAccess
        pendingExpiredAuthorizationLease = nil
        return (newAccess, "")
    }

    // MARK: - Rejected access tokens (1.60)

    /// Whether a response says the access token it carried is no longer
    /// accepted, so a refresh and one retry can succeed.
    ///
    /// PostgREST answers an expired token with 401. Supabase Auth does not: on
    /// `/auth/v1/user` it answers **403** `bad_jwt` ("token has invalid claims:
    /// token is expired"), and every expired token it was sent in the logs got
    /// exactly that. Up to 1.60.0 `me()` refreshed on 401 only, so a cold launch
    /// whose stored token had expired (any relaunch more than an hour after the
    /// last refresh) could never refresh, and the restore signed the user out.
    /// Any other 403 is a real refusal (a permission, a policy) and is not
    /// retried: refreshing would only rotate the refresh token for nothing.
    ///
    /// Also a rejection: 403 `session_not_found` / `user_not_found`, which
    /// GoTrue sends for an unexpired token whose session or user is gone (a
    /// sign-out everywhere, a deleted account). The refresh then gets the
    /// definitive refusal that ends the session; without it, that token would
    /// read as "no answer" and the app would retry it until it expired.
    static func isRejectedAccessToken(status: Int, body: String) -> Bool {
        if status == 401 { return true }
        guard status == 403, let code = ServerErrorReason.serverCode(in: body) else { return false }
        return ["bad_jwt", "session_not_found", "user_not_found"].contains(code)
    }

    /// Whether the refresh endpoint refused the session itself, so no later
    /// attempt can succeed and the tokens should go.
    ///
    /// A refusal is the auth server answering a 4xx in JSON: GoTrue's session
    /// codes (`refresh_token_not_found`, `refresh_token_already_used`,
    /// `session_not_found` — what `ServerErrorReason` reads as
    /// `.sessionExpired`), a deleted or banned user, the older
    /// `{"error":"invalid_grant"}` body, or any other JSON 4xx it sends for a
    /// token it will not take. Not a refusal: a 5xx, a 429 or 408, and a
    /// non-JSON page (a proxy's or a firewall's, not GoTrue's) — the server
    /// failing to answer, which up to 1.60.0 signed the user out as well.
    static func isDefinitiveRefreshRejection(status: Int, body: String) -> Bool {
        guard (400...499).contains(status), status != 408, status != 429 else { return false }
        guard let data = body.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// The `exp` claim of a JWT, read WITHOUT checking its signature. Used for
    /// one decision only: whether sending the token is pointless because it
    /// has already expired. Nil for anything that is not a readable JWT.
    static func jwtExpiry(_ token: String) -> Date? {
        guard let exp = (jwtClaims(token)?["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// 1.61 (B1): the `sub` claim (the user id) of a JWT, read WITHOUT checking
    /// its signature, to keep a token from being handed to the wrong account.
    /// Nil for anything that is not a readable JWT.
    static func jwtSubject(_ token: String) -> String? {
        jwtClaims(token)?["sub"] as? String
    }

    /// 1.64 (A1b): the `session_id` claim of an access token, read WITHOUT
    /// checking its signature: which server session it belongs to. Nil for
    /// anything that is not a readable JWT or names no session.
    static func jwtSessionID(_ token: String) -> String? {
        (jwtClaims(token)?["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 1.64 (A1b): the two tokens of an identity link's 2xx answer, read on
    /// their own. Up to 1.63 the whole answer was decoded, `user` included, so
    /// a `user` this client could not decode lost a pair the server had
    /// issued: nothing installed it and nothing could end its session. Empty
    /// strings and non-strings read as nil.
    static func linkAnswerPair(_ data: Data) -> RevocationSnapshot {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return RevocationSnapshot(accessToken: object?["access_token"] as? String,
                                  refreshToken: object?["refresh_token"] as? String)
    }

    /// 1.64 (A1b): after a link installed its pair, the session it replaced,
    /// when nothing on this device can use or end it any more: the link
    /// brought its own refresh token (so no token of the replaced session is
    /// held), and both access tokens name their server sessions and the two
    /// differ. Unknown is not different: ending a session that may be the one
    /// in use would sign this iPhone out.
    static func sessionLeftByLink(replaced: RevocationSnapshot, installed: RevocationSnapshot) -> RevocationSnapshot? {
        guard let replacedAccess = replaced.accessToken, let installedAccess = installed.accessToken,
              let installedRefresh = installed.refreshToken, installedRefresh != replaced.refreshToken,
              let replacedSession = jwtSessionID(replacedAccess),
              let installedSession = jwtSessionID(installedAccess),
              replacedSession != installedSession
        else { return nil }
        return replaced
    }

    /// 1.64 (A1b): a link's pair that was not installed: a server session
    /// nothing here holds, ended unless it is known to be the session held now
    /// (which would mean the link made no session of its own; unverified for
    /// the Apple grant).
    static func sessionDroppedByLink(_ pair: RevocationSnapshot, heldAccessToken: String?) -> RevocationSnapshot? {
        guard let access = pair.accessToken else { return nil }
        if let held = heldAccessToken {
            if held == access { return nil }
            if let heldSession = jwtSessionID(held), heldSession == jwtSessionID(access) { return nil }
        }
        return pair
    }

    private static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Send a request authorized by the user's access token to Supabase Auth
    /// (`/auth/v1/user…`), refreshing once if the token is rejected.
    /// 1.64 (A1b): also the Apple link's `id_token` grant with
    /// `link_identity`, which the user's token authorizes.
    ///
    /// - A token whose `exp` has already passed is refreshed before it is sent,
    ///   saving the server a 403 on every cold launch.
    /// - A rejected token (`isRejectedAccessToken`) is refreshed once and the
    ///   request is sent once more. If another request's refresh replaced the
    ///   token while this one was out, the new token is used without a second
    ///   refresh: Supabase rotates the refresh token on each use, so refreshing
    ///   again would only spend it.
    ///
    /// `makeRequest` receives the token to send (nil when there is none).
    private func sendAuthorizedAuthRequest(
        _ makeRequest: (String?) throws -> URLRequest
    ) async throws -> (Data, HTTPURLResponse?) {
        // 1.61: the session this request is for (a rotation keeps the epoch).
        let epoch = sessionEpoch
        if canRenewSession,
           let token = accessToken,
           let expiry = Self.jwtExpiry(token),
           expiry <= Date() {
            _ = try await refreshAccessToken()
            // 1.61: signed out (or replaced) while it was out; its rotation
            // was dropped, and the session it was for is gone.
            if isSessionFenced || sessionEpoch != epoch { throw CancellationError() }
        }
        let sentToken = accessToken
        let (data, response) = try await session.data(for: makeRequest(sentToken))
        let http = response as? HTTPURLResponse
        guard
            let status = http?.statusCode,
            Self.isRejectedAccessToken(status: status, body: String(data: data, encoding: .utf8) ?? "")
        else {
            return (data, http)
        }
        if accessToken == sentToken {
            _ = try await refreshAccessToken()
        }
        if isSessionFenced || sessionEpoch != epoch { throw CancellationError() }
        let (retryData, retryResponse) = try await session.data(for: makeRequest(accessToken))
        return (retryData, retryResponse as? HTTPURLResponse)
    }

    /// Install the session read from the Keychain at launch, unless this client
    /// already holds one. The client is the Keychain's only writer during a
    /// session (`onTokenRefreshed` persists every rotation), so a session it
    /// holds is at least as new as anything read before it — a refresh that a
    /// concurrent request completed, or a sign-in still finishing — and must
    /// not be replaced by an older read whose refresh token may be spent.
    ///
    /// Returns the epoch of the session the caller now checks, for
    /// `holdsSession(epoch:)`, and whether this call installed it. Only an
    /// installed one may be taken out again (`takeSession(ifEpoch:)`): a
    /// session the client already held belongs to whoever installed it.
    ///
    /// `fenceAtStart` (1.61): `signOutFenceValue` when the caller read the
    /// stored tokens. A sign-out after that read fences what is installed here.
    @discardableResult
    public func adoptStoredSession(
        accessToken storedAccess: String,
        refreshToken storedRefresh: String?,
        fenceAtStart: UInt64? = nil
    ) -> (epoch: UInt64, installed: Bool) {
        guard accessToken == nil else { return (sessionEpoch, false) }
        updateToken(storedAccess)
        refreshToken = storedRefresh
        if let fenceAtStart { sessionFenceMark = fenceAtStart }
        return (sessionEpoch, true)
    }

    /// Remove the session from this client and return its tokens as they are
    /// now (rotated, if a refresh succeeded on the way) — but only if it is
    /// still the session `epoch` named. Nil when a different session has been
    /// installed or removed since (a sign-in, a sign-out), which the caller
    /// must leave alone. Refresh rotations do not change the epoch.
    ///
    /// A refresh still out (another request's) is waited for first: taken out
    /// from under it, its new tokens would be dropped by the stale guard in
    /// `performRefresh` and the spent refresh token handed back instead.
    public func takeSession(
        ifEpoch epoch: UInt64
    ) async -> (accessToken: String?, refreshToken: String?)? {
        if let id = joinableFlightID, let refresh = refreshFlights[id] {
            _ = try? await refresh.task.value
        }
        // 1.61: nor one the app has signed out of; the sign-out removes it.
        guard sessionEpoch == epoch, !isSessionFenced else { return nil }
        let held = (accessToken: accessToken, refreshToken: refreshToken)
        if accessToken != nil || refreshToken != nil || userId != nil {
            authorizationGeneration &+= 1
        }
        pendingExpiredAuthorizationLease = nil
        accessToken = nil
        refreshToken = nil
        sessionRenewer = nil
        userId = nil
        beginSessionEpoch()
        return held
    }

    // MARK: - Sign Out (server-side token revocation)

    /// 1.63 (A1): how long a revocation waits for a refresh of the session it
    /// leaves before it revokes that session without the refresh's answer.
    static let signOutRefreshWaitNanoseconds: UInt64 = 10_000_000_000
    /// 1.63 (A1): the most a revocation spends on the network in all (its
    /// refresh, the logout, the one retry).
    static let revocationBudgetNanoseconds: UInt64 = 20_000_000_000

    /// 1.63 (A1): starts a timer that calls `fire` after the given nanoseconds
    /// and returns what stops it. Tests inject one they fire by hand.
    typealias DeadlineTrigger = @Sendable (UInt64, @escaping @Sendable () -> Void) -> @Sendable () -> Void
    static let sleepingDeadline: DeadlineTrigger = { nanoseconds, fire in
        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            fire()
        }
        return { timer.cancel() }
    }
    private var deadlineTrigger: DeadlineTrigger = APIClient.sleepingDeadline

    func setDeadlineTriggerForTesting(_ trigger: @escaping DeadlineTrigger) {
        deadlineTrigger = trigger
    }

    /// Tests only: called when a revocation starts waiting for a refresh of
    /// the session it leaves.
    private var signOutWaitHookForTesting: (@Sendable () -> Void)?

    func setSignOutWaitHookForTesting(_ hook: (@Sendable () -> Void)?) {
        signOutWaitHookForTesting = hook
    }

    /// Tests only.
    var refreshObserverCountForTesting: Int { refreshFlights.values.reduce(0) { $0 + $1.observers.count } }
    var parkedRotationCountForTesting: Int { parkedRotations.count }
    /// Tests only (1.64, A1b): revocations begun and not finished, and the
    /// flight references held for them; both 0 once every cleanup is done.
    var activeRevocationCountForTesting: Int { activeRevocations }
    var revocationFlightReferenceCountForTesting: Int { revocationFlightReferences.values.reduce(0, +) }
    var refreshFlightCountForTesting: Int { refreshFlights.count }

    /// Ends the session a sign-out leaves (`beginRevocation`, then `revoke`).
    /// Returns the access token of the session it removed from this client,
    /// as the client held it, nil when it removed none.
    @discardableResult
    public func signOutServer(
        fence: UInt64?,
        snapshot: RevocationSnapshot
    ) async -> String? {
        let handle = beginRevocation(fence: fence, snapshot: snapshot)
        await revoke(handle)
        return handle.removedAccessToken
    }

    /// 1.63 (A1): the first half of a sign-out, at once and without waiting:
    /// decides which session is left, takes it out of this client, and binds
    /// the revocation to it. The Watch calls it before its client lets go of
    /// the session (`beginExternalAuthorizationTransition`).
    ///
    /// Which session is left:
    /// - `fence` given (what `fenceCurrentSession()` returned for this
    ///   sign-out): the session the client holds, if it was installed before
    ///   this sign-out (`sessionFenceMark < fence`). One installed since, a
    ///   sign-in after it, is never touched here, whatever later sign-outs
    ///   say: those are its own.
    /// - nil (account deletion, which does not fence): the session the client
    ///   holds, if it carries `snapshot.accessToken`, or whatever it holds
    ///   when that is nil.
    /// - Never a session renewed elsewhere (the Watch's from the iPhone): that
    ///   is the iPhone's to revoke.
    ///
    /// The pair revoked comes from exactly one place: the held session when it
    /// is the one left (its newest state: after the fence nothing persists
    /// its rotations), else `snapshot`, the caller's read at the sign-out. A
    /// refresh of that pair still out (found by the refresh token it spends)
    /// is kept for `revoke` to wait for, even once the session is gone.
    public func beginRevocation(fence: UInt64?, snapshot: RevocationSnapshot) -> RevocationHandle {
        let heldIsLeft: Bool
        if sessionRenewer != nil {
            heldIsLeft = false
        } else if let fence {
            heldIsLeft = accessToken != nil && sessionFenceMark < fence
        } else {
            heldIsLeft = snapshot.accessToken == nil || accessToken == snapshot.accessToken
        }
        let pair: (accessToken: String?, refreshToken: String?)
        if heldIsLeft {
            pair = (accessToken, refreshToken)
        } else {
            pair = (snapshot.accessToken, snapshot.refreshToken)
        }
        let flightID = bindRevocationFlight(spending: pair.refreshToken)
        let removed: String?
        let epoch: UInt64?
        if heldIsLeft {
            removed = accessToken
            epoch = sessionEpoch
            if accessToken != nil || refreshToken != nil || userId != nil {
                authorizationGeneration &+= 1
            }
            beginSessionEpoch()
            pendingExpiredAuthorizationLease = nil
            self.accessToken = nil
            self.refreshToken = nil
            self.sessionRenewer = nil
            self.userId = nil
        } else {
            removed = nil
            epoch = nil
        }
        activeRevocations += 1
        return RevocationHandle(
            removedAccessToken: removed,
            snapshotAccessToken: snapshot.accessToken,
            fence: fence,
            epoch: epoch,
            accessToken: pair.accessToken,
            refreshToken: pair.refreshToken,
            flightID: flightID
        )
    }

    /// 1.64 (A1b): the first half of ending a session an identity link left
    /// (`settleLinkAnswer`), or (1.65) that a sign-in could not keep
    /// (`signInProfile`): no sign-out, so no fence to complete, and nothing
    /// taken out of the client. Bound to a refresh of that session still out,
    /// and counted in `activeRevocations`, in the same actor step as the
    /// link's install, so that refresh's answer, which can no longer be
    /// installed, is parked for this revocation instead of dropped.
    ///
    /// Not `beginRevocation(fence: nil, …)`: that is account deletion's, which
    /// takes the held session out whenever the snapshot is nil or matches it,
    /// so a single comparison would stand between a link and a sign-out.
    private func beginLinkRevocation(_ left: RevocationSnapshot) -> RevocationHandle {
        let flightID = bindRevocationFlight(spending: left.refreshToken)
        activeRevocations += 1
        // epoch nil: the parked pair is found by the refresh token it was
        // minted from, which names one server session.
        return RevocationHandle(
            removedAccessToken: nil,
            snapshotAccessToken: nil,
            fence: nil,
            epoch: nil,
            accessToken: left.accessToken,
            refreshToken: left.refreshToken,
            flightID: flightID
        )
    }

    /// 1.63 (A1): the second half: revokes the session `handle` is bound to
    /// on the server, `scope=local` (that session only; up to 1.62 no scope
    /// was sent, and Supabase Auth's default `global` ended every session of
    /// the account on every device).
    ///
    /// - A refresh of that session still out is waited for, at most
    ///   `signOutRefreshWaitNanoseconds`; the pair it brings back is parked
    ///   for this revocation and used instead (`takeParkedRotation`).
    /// - Otherwise an access token at or within a minute of its `exp` is
    ///   refreshed first with the pair's own refresh token
    ///   (`refreshForRevoke`, which installs and persists nothing), and a
    ///   logout answered 401, or 403 `bad_jwt`, gets one refresh and one
    ///   retry. At most one refresh: if it is refused or fails, the logout
    ///   goes out once with the access token as it is, and that is all.
    ///   `revocationBudgetNanoseconds` on the network in all.
    ///
    /// Best effort throughout: the sign-out has already happened here.
    ///
    /// 1.64 (A1b): a handle can also come from `beginLinkRevocation`, for the
    /// server session an identity link left, or (1.65) that a sign-in could not
    /// keep: no fence, and nothing was taken out of the client by it.
    public func revoke(_ handle: RevocationHandle) async {
        if let flightID = handle.flightID {
            await waitForFlight(flightID)
            releaseFlightReference(flightID)
        }
        var revokeAccess = handle.accessToken
        var revokeRefresh = handle.refreshToken
        if let spent = revokeRefresh,
           let rotation = takeParkedRotation(spentRefreshToken: spent, epoch: handle.epoch) {
            revokeAccess = rotation.accessToken
            revokeRefresh = rotation.refreshToken
        }
        // The refresh token may already be spent: by a refresh whose answer
        // never came, or by one still out when the wait above ran out. Sending
        // it again is harmless for a session that is being revoked. Based on
        // GoTrue's documented refresh-token reuse interval and reuse
        // detection: within the reuse interval GoTrue answers a reused token
        // with the session's current pair; after it, reuse detection revokes
        // that session's refresh-token family, which is what this sign-out is
        // for, and touches no other session (the same as `scope=local`).
        // Either way the logout goes out once.
        if let access = revokeAccess, !access.isEmpty {
            await revokeWithinBudget(accessToken: access, refreshToken: revokeRefresh)
        }
        activeRevocations = max(0, activeRevocations - 1)
        if let fence = handle.fence { signOutFence.complete(fence) }
        if activeRevocations == 0, !signOutFence.hasPending {
            parkedRotations.removeAll()
        }
        retireSupersededFlights()
    }

    /// 1.63 (A1): waits for flight `id` to finish, at most
    /// `signOutRefreshWaitNanoseconds`, or until this task is cancelled. The
    /// observer is registered on the flight and removed when it wakes,
    /// whatever woke it, and the deadline is stopped.
    private func waitForFlight(_ id: UInt64) async {
        guard refreshFlights[id] != nil else { return }
        lastObserverID &+= 1
        let observerID = lastObserverID
        let observer = FlightObserver()
        refreshFlights[id]?.observers[observerID] = observer
        let stopDeadline = deadlineTrigger(Self.signOutRefreshWaitNanoseconds) { observer.fire() }
        signOutWaitHookForTesting?()
        await withTaskCancellationHandler {
            await observer.wait()
        } onCancel: {
            observer.fire()
        }
        stopDeadline()
        refreshFlights[id]?.observers[observerID] = nil
    }

    /// 1.63 (A1): where a revoke's requests go. The functions that send them
    /// are static, so they cannot read or change the client's session: the
    /// session being revoked is no longer this client's, and its refresh must
    /// land neither in it nor in the Keychain.
    private struct RevokeEndpoint {
        let supabaseURL: String
        let anonKey: String
        let session: URLSession
    }

    /// 1.63 (A1): the revoke's requests, cancelled when the budget runs out
    /// or when the caller's task is cancelled.
    private func revokeWithinBudget(accessToken: String, refreshToken: String?) async {
        let endpoint = RevokeEndpoint(supabaseURL: supabaseURL, anonKey: supabaseAnonKey, session: session)
        let work = Task {
            await Self.revokeSession(accessToken: accessToken, refreshToken: refreshToken, at: endpoint)
        }
        let stopDeadline = deadlineTrigger(Self.revocationBudgetNanoseconds) { work.cancel() }
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        stopDeadline()
    }

    /// 1.63 (A1): `POST /auth/v1/logout?scope=local` for one session, with at
    /// most one refresh of its access token (`didAttemptRevokeRefresh`), spent
    /// either before the first request (a token at or near its `exp`) or after
    /// a rejected one. `leftRefresh` nil: no refresh at all.
    private static func revokeSession(
        accessToken leftAccess: String,
        refreshToken leftRefresh: String?,
        at endpoint: RevokeEndpoint
    ) async {
        var didAttemptRevokeRefresh = false
        var bearer = leftAccess
        if let leftRefresh, expiresWithinAMinute(bearer) {
            didAttemptRevokeRefresh = true
            if let fresh = await refreshForRevoke(refreshToken: leftRefresh, at: endpoint) {
                bearer = fresh
            }
        }
        let answer = await sendLogout(bearer: bearer, to: endpoint)
        guard answer == .tokenRejected, !didAttemptRevokeRefresh, let leftRefresh else { return }
        didAttemptRevokeRefresh = true
        guard let fresh = await refreshForRevoke(refreshToken: leftRefresh, at: endpoint) else { return }
        _ = await sendLogout(bearer: fresh, to: endpoint)
    }

    /// 1.63 (A1): what a logout's answer means for the one retry.
    enum LogoutAnswer: Equatable {
        /// 2xx: the session is ended.
        case revoked
        /// The access token it carried was not accepted: 401, or 403
        /// `bad_jwt` (a clock running behind makes an expired token look
        /// valid here). One refresh and one retry can still end the session.
        case tokenRejected
        /// Anything else, not retried: `session_not_found` (already gone),
        /// any other refusal, no answer.
        case other
    }

    static func logoutAnswer(status: Int, body: String) -> LogoutAnswer {
        if (200...299).contains(status) { return .revoked }
        let code = ServerErrorReason.serverCode(in: body)
        if code == "session_not_found" { return .other }
        if status == 401 { return .tokenRejected }
        if status == 403, code == "bad_jwt" { return .tokenRejected }
        return .other
    }

    /// 1.63 (A1): whether a token is past, or within a minute of, its `exp`,
    /// so a logout sent with it would be refused. False for a token whose
    /// `exp` cannot be read.
    static func expiresWithinAMinute(_ token: String, now: Date = Date()) -> Bool {
        guard let expiry = jwtExpiry(token) else { return false }
        return expiry <= now.addingTimeInterval(60)
    }

    /// 1.63 (A1): one logout request, for the session `bearer` belongs to only.
    private static func sendLogout(bearer: String, to endpoint: RevokeEndpoint) async -> LogoutAnswer {
        guard var components = URLComponents(string: "\(endpoint.supabaseURL)/auth/v1/logout") else { return .other }
        // This session only. With no scope Supabase Auth ends every session of
        // the account (`global`); a value it does not know is answered 400.
        components.queryItems = [URLQueryItem(name: "scope", value: "local")]
        guard let url = components.url else { return .other }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(endpoint.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await endpoint.session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let answer = logoutAnswer(status: status, body: String(data: data, encoding: .utf8) ?? "")
            if answer != .revoked {
                // v1.20 A4: surface revocation failures so we don't silently
                // leave stale tokens valid server-side. Local state has
                // already been cleared, so this is informational only —
                // sign-out still completes from the user's perspective.
                apiLogger.warning("supabase logout returned HTTP \(status)")
            }
            return answer
        } catch {
            apiLogger.warning("supabase logout failed: \(error.localizedDescription, privacy: .public)")
            return .other
        }
    }

    /// 1.63 (A1): a refresh for the revoke alone: `POST /auth/v1/token` with
    /// the refresh token of the session being revoked, returning the new
    /// access token, or nil for any failure (no answer, a refusal such as
    /// `refresh_token_already_used`). Static: it installs nothing in this
    /// client, never calls `onTokenRefreshed` (the Keychain write), and does
    /// not go through `refreshAccessToken`, whose single flight and stale
    /// guards are about the client's own session. Logs the status only.
    private static func refreshForRevoke(refreshToken: String, at endpoint: RevokeEndpoint) async -> String? {
        guard
            let url = URL(string: "\(endpoint.supabaseURL)/auth/v1/token?grant_type=refresh_token"),
            let body = try? JSONEncoder().encode(RefreshTokenRequest(refresh_token: refreshToken))
        else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(endpoint.anonKey, forHTTPHeaderField: "apikey")
        request.httpBody = body
        do {
            let (data, response) = try await endpoint.session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status) else {
                apiLogger.warning("sign-out refresh returned HTTP \(status)")
                return nil
            }
            guard
                let auth = try? JSONDecoder().decode(SupabaseAuthResponse.self, from: data),
                !auth.access_token.isEmpty
            else {
                return nil
            }
            return auth.access_token
        } catch {
            apiLogger.warning("sign-out refresh failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - UUID Validation

    private static func isValidUUID(_ string: String) -> Bool {
        UUID(uuidString: string) != nil
    }

    private static func sanitizeParam(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    /// The percent-encoded signed-in user id, or a thrown error.
    ///
    /// v1.50 W-A. Every user-scoped REST path below interpolates the caller's
    /// user id into a PostgREST filter, and each of them used to spell that
    /// `userId ?? ""`. With no session that produces `user_id=eq.` — a request
    /// that cannot match anything, and that PostgREST answers with HTTP 400.
    ///
    /// It is not hypothetical and it is not confined to the cloud path.
    /// `refreshLocal` ends by calling `completeRefresh()`, which starts
    /// `refreshYieldScore()`, which calls `settings()`. So an unauthenticated
    /// Mac in local mode reaches this code on its refresh cadence. Production
    /// edge logs for 2026-08-24 show a v1.49.0 install issuing
    /// `GET /rest/v1/user_settings?user_id=eq.&select=*` → 400 about every two
    /// minutes — a machine talking to our backend while the app tells its owner
    /// it is running locally.
    ///
    /// Refusing before the request keeps "local" honest and costs nothing: the
    /// callers are all user-scoped, so an empty id had no useful answer anyway.
    private func requireUserID() throws -> String {
        guard let userId, !userId.isEmpty else {
            throw APIError.notAuthenticated
        }
        return Self.sanitizeParam(userId)
    }

    private struct EmptyBody: Codable {}

    private struct RefreshTokenRequest: Encodable {
        let refresh_token: String
    }

    private struct AppleSignInRequest: Encodable {
        let provider: String
        let id_token: String
        let nonce: String?
        let name: String?
    }

    private struct SendOTPRequest: Encodable {
        let email: String
        let create_user: Bool
    }

    private struct VerifyOTPRequest: Encodable {
        let email: String
        let token: String
        let type: String
    }

    private struct PasswordSignInRequest: Encodable {
        let email: String
        let password: String
    }

    private struct PairingCodeRequest: Encodable {
        let code: String
        let user_id: String
        let created_at: String
        let expires_at: String
    }

    private struct AcknowledgeAlertRequest: Encodable {
        let acknowledged_at: String
        let is_read: Bool
    }

    private struct ResolveAlertRequest: Encodable {
        let is_resolved: Bool
    }

    private struct SnoozeAlertRequest: Encodable {
        let snoozed_until: String
    }

    private struct SupabaseUserMetadata: Decodable {
        let name: String?
    }

    private struct SupabaseUser: Decodable {
        let id: String
        let email: String?
        let user_metadata: SupabaseUserMetadata?
    }

    private struct SupabaseAuthResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let user: SupabaseUser?
    }

    private struct SupabaseProfileRecord: Decodable {
        let paired: Bool?
        let name: String?
        let email: String?
    }

    /// `today_usage` and the providers' `today_usage` / `total_usage` below
    /// are tokens summed over `daily_usage_metrics`: each token once since
    /// migrate_v0.86 (`ArchiveTokenBasis`: Codex input + output, others
    /// input + cached + output). A server without v0.86 adds input + cached +
    /// output for every provider, which counts Codex's cached input twice.
    /// Nothing in the answer says which, so no label may claim a basis.
    struct DashboardSummaryPayload: Decodable {
        let today_usage: Int?
        let today_cost: Double?
        let active_sessions: Int?
        let online_devices: Int?
        let unresolved_alerts: Int?
        let today_sessions: Int?
    }

    /// v0.42: shared param shape for dashboard_summary / provider_summary.
    /// Encoded as `{"p_user_today": "YYYY-MM-DD"}` per PostgREST RPC contract.
    struct UserTodayParams: Encodable {
        let p_user_today: String
    }

    /// Today as `YYYY-MM-DD`, with the day boundary in `calendar`'s time zone.
    /// Matches `CostUsageScanner.DayRange.dayKey`, which writes `metric_date`,
    /// so the server's date comparison aligns with the writer's intent.
    ///
    /// Only the calendar's time zone is used. The numbering is always
    /// Gregorian (`DayKey`): the server compares this against a SQL `date`, and
    /// the device's own calendar would send the year 0008 under Japanese
    /// numbering.
    static func localTodayKey(now: Date = Date(), calendar: Calendar = .current) -> String {
        DayKey.string(from: now, in: calendar.timeZone)
    }

    private struct ProviderSummaryPayload: Decodable {
        let provider: String?
        let today_usage: Int64?
        let total_usage: Int64?
        let estimated_cost: Double?         // 7-day cost (historical name kept for backward compat)
        let estimated_cost_today: Double?   // v1.10.6+ today cost from daily_usage_metrics
        let estimated_cost_30_day: Double?  // v1.10.6+ 30-day cost from daily_usage_metrics
        let quota: Int64?
        let remaining: Int64?
        let plan_type: String?
        let reset_time: String?
        let tiers: [TierDTO]?
    }

    private struct ProviderAccountPlanEvidencePayload: Decodable {
        let raw_value: String?
        let display_value: String?
        let source: String?
        let confidence: String?
        let observed_at: String?
    }

    private struct ProviderAccountPayload: Decodable {
        let id: UUID?
        let provider: String?
        let account_label: String?
        let plan_evidence: ProviderAccountPlanEvidencePayload?
        let quota: Int64?
        let remaining: Int64?
        let tiers: [TierDTO]?
        let reset_time: String?
        let observed_at: String?
        let source_device_id: UUID?
        let status_text: String?
        let status: String?
        let updated_at: String?
    }

    private struct ProviderAccountSummaryPayload: Decodable {
        let provider: String?
        let today_usage: Int64?
        let total_usage: Int64?
        let estimated_cost: Double?
        let estimated_cost_today: Double?
        let estimated_cost_30_day: Double?
        let accounts: [ProviderAccountPayload]?
    }

    private struct ProviderAccountUpsertParams: Encodable {
        let p_rows: [ProviderAccountUpsertRow]
    }

    private struct ProviderAccountUpsertRow: Encodable {
        let account_id: String
        let provider: String
        let account_label: String?
        let plan_type: String?
        let plan_source: String
        let plan_confidence: String
        let plan_observed_at: String?
        let remaining: Int?
        let quota: Int?
        let reset_time: String?
        let tiers: [TierDTO]
        let observed_at: String
        let source_device_id: String?

        /// Not a plan alone, nor 100 of 100 that nobody measured. 1.65: the
        /// legacy upload's rule too (`ProviderUsage.hasMeasuredQuota`), so
        /// both uploads count the same rows.
        var isMeasuredQuota: Bool {
            ProviderUsage.isMeasuredQuota(
                quota: quota, remaining: remaining,
                resetTime: reset_time, hasTiers: !tiers.isEmpty
            )
        }
    }

    private struct ProviderAccountStatusParams: Encodable {
        let p_rows: [ProviderAccountStatusRow]
    }

    private struct ProviderAccountStatusRow: Encodable {
        let account_id: String
        let provider: String
        let status: String
    }

    private struct ProviderAccountStatusResponse: Decodable {
        let accounts_updated: Int
    }

    private struct ProviderAccountDeleteParams: Encodable {
        let p_account_id: String
        let p_provider: String
    }

    private struct ProviderAccountDeleteResponse: Decodable {
        let accounts_deleted: Int
        let tombstones_persisted: Int
    }

    private struct ProviderAccountSyncResponse: Decodable {
        let accounts_synced: Int
    }

    private struct PostgRESTErrorPayload: Decodable {
        let code: String?
        let message: String?
        let details: String?
        let hint: String?
    }

    private struct SessionDevicePayload: Decodable {
        let name: String?
    }

    private struct SessionRecordPayload: Decodable {
        let id: String?
        let name: String?
        let provider: String?
        let project: String?
        let device_id: String?
        let devices: SessionDevicePayload?
        let started_at: String?
        let last_active_at: String?
        let status: String?
        let total_usage: Int?
        let estimated_cost: Double?
        let requests: Int?
        let error_count: Int?
        let collection_confidence: String?
    }

    private struct DeviceRecordPayload: Decodable {
        let id: String?
        let name: String?
        let type: String?
        let system: String?
        let status: String?
        let last_seen_at: String?
        let helper_version: String?
        let cpu_usage: Int?
        let memory_usage: Int?
        let provider_plan_status: [String: String]?  // v0.60
        // v0.63 machine-health sensors (all nullable).
        let cpu_temp_c: Double?
        let gpu_temp_c: Double?
        let cpu_power_w: Double?
        let system_power_w: Double?
        let fan_rpm: Int?
        let fan_max_rpm: Int?
        let thermal_state: Int?
        let battery_charge_pct: Int?
        let battery_state: String?
        let battery_cycle_count: Int?
        let battery_health_pct: Double?
        let adapter_watts: Double?
        let sensors_capability: [String: Bool]?
        let sensors_updated_at: String?
        // v0.66 Mobile Machine: system block + LPM + fan-boost state + remote-control map.
        let uptime_seconds: Int?
        let load_avg_1m: Double?
        let load_avg_5m: Double?
        let load_avg_15m: Double?
        let memory_pressure: String?
        let swap_used_bytes: Int?
        let swap_total_bytes: Int?
        let disk_free_bytes: Int?
        let disk_total_bytes: Int?
        let lpm_on: Bool?
        let fan_boost_active: Bool?
        let fan_boost_target_rpm: Int?
        let machine_controls: [String: Bool]?
    }

    private struct AlertRecordPayload: Decodable {
        let id: String?
        let type: String?
        let severity: String?
        let title: String?
        let message: String?
        let created_at: String?
        let is_read: Bool?
        let is_resolved: Bool?
        let acknowledged_at: String?
        let snoozed_until: String?
        let related_project_id: String?
        let related_project_name: String?
        let related_session_id: String?
        let related_session_name: String?
        let related_provider: String?
        let related_device_name: String?
        let source_kind: String?
        let source_id: String?
        let grouping_key: String?
        let suppression_key: String?
    }

    private struct SettingsPayload: Decodable {
        let notifications_enabled: Bool?
        let push_policy: String?
        let digest_notifications_enabled: Bool?
        let digest_interval_minutes: Int?
        let usage_spike_threshold: Int?
        let project_budget_threshold_usd: Double?
        let session_too_long_threshold_minutes: Int?
        let offline_grace_period_minutes: Int?
        let repeated_failure_threshold: Int?
        let alert_cooldown_minutes: Int?
        let data_retention_days: Int?
        let track_git_activity: Bool?
        let remote_control_enabled: Bool?
        /// Absent or `null` when the account has no filter saved.
        let webhook_event_filter: SavedWebhookEventFilter?
    }

    /// `user_settings.webhook_event_filter` as it was read. Decoding it never
    /// fails: a value this build cannot read becomes `filter == nil` instead
    /// of failing the read of every other setting, and stays apart from "no
    /// filter saved", which an empty filter would look like and the next
    /// save would then overwrite.
    private struct SavedWebhookEventFilter: Decodable {
        let filter: WebhookEventFilter?

        init(from decoder: Decoder) throws {
            filter = try? WebhookEventFilter(from: decoder)
        }
    }

    private struct UserTierPayload: Decodable {
        let tier: String?
    }

    private struct ValidateReceiptRequest: Encodable {
        // v1.52.1 — sent explicitly. The server reads
        // `body.platform ?? "apple"`, so omitting it worked purely by virtue of
        // that default: the Apple client was relying on a server-side fallback
        // it never declared. If the default ever changes — or a second Apple
        // platform needs distinguishing — the omission becomes a silent
        // misroute rather than a compile error.
        let platform: String = "apple"
        let transactionJWS: String
        let productId: String
    }

    private struct ValidateReceiptResponse: Decodable {
        let verified: Bool
        let tier: String?
        let error: String?
    }

    private func decode<Response: Decodable>(_ type: Response.Type, from data: Data) throws -> Response {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw APIError.invalidResponse
        }
    }

    private func fetchProfile(select: String, mayRenew: Bool = true) async throws -> SupabaseProfileRecord? {
        let safeUserId = try requireUserID()
        let profiles: [SupabaseProfileRecord] = try await restGet(
            "/rest/v1/profiles?id=eq.\(safeUserId)&select=\(select)", retried: !mayRenew
        )
        return profiles.first
    }

    /// 1.65: the profile of the session a sign-in has just installed. Without it
    /// the sign-in has failed, and its session leaves the client again: up to
    /// then a signed-out app went on holding it, and the next restore of a kept
    /// session ran with its tokens and wrote them over the kept ones. Nobody can
    /// use that session any more, so it is ended on the server too, as the one a
    /// link leaves, and the sign-in does not wait for that to say that it failed.
    ///
    /// A session installed meanwhile stays, and one that was signed out of
    /// meanwhile is the sign-out's to end (`takeSession`). The read renews
    /// nothing: the token is new, and a renewal writes to the Keychain
    /// (`onTokenRefreshed`), where a kept session still is.
    private func signInProfile(select: String) async throws -> SupabaseProfileRecord? {
        let epoch = sessionEpoch
        do {
            return try await fetchProfile(select: select, mayRenew: false)
        } catch {
            if let left = await takeSession(ifEpoch: epoch) {
                let revocation = beginLinkRevocation(
                    RevocationSnapshot(accessToken: left.accessToken, refreshToken: left.refreshToken))
                Task { await self.revoke(revocation) }
            }
            throw error
        }
    }

    // MARK: - Auth (Sign in with Apple via Supabase)

    public func signInWithApple(identityToken: String, nonce: String? = nil, fullName: String?, email: String?) async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=id_token") else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        request.httpBody = try encoder.encode(
            AppleSignInRequest(
                provider: "apple",
                id_token: identityToken,
                nonce: nonce,
                name: fullName
            )
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let token = auth.access_token
        let refresh = auth.refresh_token
        let user = auth.user

        installAuthenticatedSession(
            accessToken: token,
            userID: user?.id
        )
        self.refreshToken = refresh

        let profile = try await signInProfile(select: "paired")
        let paired = profile?.paired ?? false

        let name = fullName ?? user?.user_metadata?.name ?? ""
        let userEmail = email ?? user?.email ?? ""

        return AuthResponse(
            access_token: token,
            refresh_token: refresh,
            user: UserDTO(id: user?.id ?? "", name: name, email: userEmail),
            paired: paired
        )
    }

    /// Send an OTP code to the user's email
    public func sendOTP(email: String) async throws {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/otp") else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        request.httpBody = try encoder.encode(SendOTPRequest(email: email, create_user: true))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        }
    }

    /// Verify the OTP code and sign the user in
    public func verifyOTP(email: String, code: String) async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/verify") else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        // Every sign-in code path (macOS, iPhone, Watch) ends here, so the
        // full-width digits a CJK input source can type are folded once.
        request.httpBody = try encoder.encode(
            VerifyOTPRequest(email: email, token: UserInputNormalization.otpCode(code), type: "email")
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let errorBody = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: errorBody)
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let token = auth.access_token
        let refresh = auth.refresh_token
        let user = auth.user

        installAuthenticatedSession(
            accessToken: token,
            userID: user?.id
        )
        self.refreshToken = refresh

        let profile = try await signInProfile(select: "paired,name,email")
        let paired = profile?.paired ?? false
        let profileName = profile?.name ?? ""
        let profileEmail = profile?.email ?? email

        return AuthResponse(
            access_token: token,
            refresh_token: refresh,
            user: UserDTO(id: user?.id ?? "", name: profileName, email: profileEmail),
            paired: paired
        )
    }

    /// Password-based sign in (for demo / review account)
    public func signInWithPassword(email: String, password: String) async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=password") else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        request.httpBody = try encoder.encode(PasswordSignInRequest(email: email, password: password))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let errorBody = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: errorBody)
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let token = auth.access_token
        let refresh = auth.refresh_token
        let user = auth.user

        installAuthenticatedSession(
            accessToken: token,
            userID: user?.id
        )
        self.refreshToken = refresh

        let profile = try await signInProfile(select: "paired,name,email")
        let paired = profile?.paired ?? false
        let profileName = profile?.name ?? ""
        let profileEmail = profile?.email ?? email

        return AuthResponse(
            access_token: token,
            refresh_token: refresh,
            user: UserDTO(id: user?.id ?? "", name: profileName, email: profileEmail),
            paired: paired
        )
    }

    public func me() async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/user") else { throw APIError.invalidResponse }
        let anonKey = supabaseAnonKey
        // 1.61: the session this answer is about. A sign-in or sign-out while
        // it is out installs or removes a session (a refresh rotation does
        // not); the answer is then about one that is gone, and taking its user
        // id would give a newer session another account's id.
        let epoch = sessionEpoch
        // Refreshes once on a rejected token — 401, or Supabase Auth's 403
        // `bad_jwt` for an expired one (see `isRejectedAccessToken`).
        let (data, http) = try await sendAuthorizedAuthRequest { token in
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(anonKey, forHTTPHeaderField: "apikey")
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            return request
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }

        let user = try decode(SupabaseUser.self, from: data)
        guard sessionEpoch == epoch else { throw CancellationError() }
        updateResolvedUserID(user.id)

        let profile = try await fetchProfile(select: "paired,name,email")
        guard sessionEpoch == epoch else { throw CancellationError() }
        let paired = profile?.paired ?? false
        let name = profile?.name ?? user.user_metadata?.name ?? ""
        let email = profile?.email ?? user.email ?? ""

        return AuthResponse(
            access_token: accessToken ?? "",
            refresh_token: refreshToken,
            user: UserDTO(id: user.id, name: name, email: email),
            paired: paired
        )
    }

    // MARK: - Dashboard

    public func dashboard() async throws -> DashboardSummary {
        // v0.42 (2026-05-08): pass the device's local-TZ today so the server
        // computes today/30-day windows against the user's wall clock instead
        // of UTC. Server falls back to current_date if param absent (default
        // NULL via PostgREST), so callers on older servers still work.
        // See migrate_v0.42_user_tz_today.sql.
        let summary: DashboardSummaryPayload = try await rpc(
            "dashboard_summary",
            params: UserTodayParams(p_user_today: Self.localTodayKey())
        )
        return Self.dashboardSummary(from: summary)
    }

    /// The cloud dashboard, from `dashboard_summary`'s row. The RPC has no
    /// project or risk column, so both optional Overview cards stay hidden on
    /// this path (OverviewOptionalCards).
    static func dashboardSummary(from summary: DashboardSummaryPayload) -> DashboardSummary {
        let todayUsage = summary.today_usage ?? 0
        let todayCost = summary.today_cost ?? 0
        let activeSessions = summary.active_sessions ?? 0
        let onlineDevices = summary.online_devices ?? 0
        let unresolvedAlerts = summary.unresolved_alerts ?? 0

        // Codex review on PR #17 manual verify: the previous code
        // mapped `summary.today_sessions` (server-side count of
        // sessions started today) into `total_requests_today`,
        // which the Overview UI labels "Requests". With Jason's
        // 2 sessions today the card showed "Requests=2" — the
        // number was a session count masquerading as a request
        // count. Stop the misleading mapping: the local refresh
        // path computes request counts from session records
        // (`DataRefreshManager` line ~511, sums each session's
        // `requests` field) and is the authoritative source. When
        // the server-only path runs without local data, leave the
        // metric at 0 rather than misrepresenting sessions as
        // requests.
        let totalRequestsToday = 0

        return DashboardSummary(
            total_usage_today: todayUsage,
            total_estimated_cost_today: todayCost,
            cost_status: "Estimated",
            total_requests_today: totalRequestsToday,
            active_sessions: activeSessions,
            online_devices: onlineDevices,
            unresolved_alerts: unresolvedAlerts,
            provider_breakdown: [],
            top_projects: [],
            trend: [],
            recent_activity: [],
            risk_signals: [],
            alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: unresolvedAlerts)
        )
    }

    // MARK: - Providers

    public func providers() async throws -> [ProviderUsage] {
        // v0.42: same local-TZ today fix as dashboard().
        let providers: [ProviderSummaryPayload] = try await rpc(
            "provider_summary",
            params: UserTodayParams(p_user_today: Self.localTodayKey())
        )
        let now = Date()
        return providers.map { provider in
            let name = provider.provider ?? ""
            // v1.9.4: attach a minimal metadata so cloud-only rows (provider
            // present on server but not locally collected) still render as
            // quota providers: without it a card whose quota is missing does
            // not say so (`ProviderCardUsage.warnsOfMissingQuota`).
            // `supports_quota: true` is a safe default because the server's
            // `provider_summary` RPC only emits providers that have a quota
            // or credit model.
            let meta = ProviderMetadata(
                display_name: name,
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )
            let row = ProviderUsage(
                provider: name,
                today_usage: Self.clampedInt(provider.today_usage) ?? 0,
                week_usage: Self.clampedInt(provider.total_usage) ?? 0,
                estimated_cost_today: provider.estimated_cost_today ?? 0,
                estimated_cost_week: provider.estimated_cost ?? 0,
                estimated_cost_30_day: provider.estimated_cost_30_day ?? 0,
                cost_status_today: "Estimated",
                cost_status_week: "Estimated",
                quota: Self.clampedInt(provider.quota),
                remaining: Self.clampedInt(provider.remaining),
                plan_type: provider.plan_type,
                reset_time: provider.reset_time,
                tiers: provider.tiers ?? [],
                status_text: "Operational",
                trend: [],
                recent_sessions: [],
                recent_errors: [],
                metadata: meta
            )
            // 1.67: Antigravity's limits are no longer read at each refresh,
            // so the account can keep one for long after it has reset. Every
            // Apple device with this version reads the account here. Only for
            // these: another provider's row is written again at its Mac's next
            // refresh.
            guard row.tiers.contains(where: AntigravityLimits.isOne) else { return row }
            return row.withoutPastLimits(now: now, resetStatus: row.status_text)
        }
    }

    /// Account-aware provider summary. The v2 read flag and missing-RPC
    /// fallback are deliberately contained here so every client surface uses
    /// the same rollback behavior.
    public func providerAccountSummary() async throws
        -> ProviderAccountSummaryResult
    {
        guard providerAccountFlags.readV2 else {
            return ProviderAccountSummaryResult(
                providers: try await providers(),
                providerAccounts: [],
                usedLegacyFallback: true
            )
        }

        do {
            let rows: [ProviderAccountSummaryPayload] = try await rpc(
                "provider_account_summary",
                params: UserTodayParams(p_user_today: Self.localTodayKey())
            )
            return Self.mapProviderAccountSummary(rows)
        } catch let error as APIError
            where Self.isProviderAccountRPCUnavailable(error)
        {
            return ProviderAccountSummaryResult(
                providers: try await providers(),
                providerAccounts: [],
                usedLegacyFallback: true
            )
        }
    }

    private static func mapProviderAccountSummary(
        _ rows: [ProviderAccountSummaryPayload]
    ) -> ProviderAccountSummaryResult {
        let now = Date()
        var providers: [ProviderUsage] = []
        var providerAccounts: [ProviderAccountUsage] = []

        for row in rows {
            let providerName = row.provider ?? ""
            let mappedAccounts: [
                (payload: ProviderAccountPayload, usage: ProviderAccountUsage)
            ] = (row.accounts ?? []).compactMap { account in
                guard
                    let id = account.id,
                    let kind = ProviderKind(
                        rawValue: account.provider ?? providerName
                    )
                else {
                    return nil
                }

                let evidencePayload = account.plan_evidence
                let evidence = ProviderPlanEvidence(
                    rawValue: evidencePayload?.raw_value,
                    displayValue: evidencePayload?.display_value,
                    source: PlanEvidenceSource(
                        rawValue: evidencePayload?.source ?? ""
                    ) ?? .unknown,
                    confidence: DetectionConfidence(
                        rawValue: evidencePayload?.confidence ?? ""
                    ) ?? .unavailable,
                    observedAt: evidencePayload?.observed_at.flatMap(
                        sharedISO8601Parse
                    )
                )
                func statusText(_ sent: String?) -> String {
                    let explicit = sent?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let explicit, !explicit.isEmpty { return explicit }
                    return account.status == "disabled"
                        ? "Disabled"
                        : "Operational"
                }

                let usage = ProviderAccountUsage(
                    id: id,
                    provider: kind,
                    accountLabel: account.account_label,
                    planEvidence: evidence,
                    quota: clampedInt(account.quota),
                    remaining: clampedInt(account.remaining),
                    tiers: account.tiers ?? [],
                    resetTime: account.reset_time,
                    observedAt: account.observed_at,
                    sourceDeviceID: account.source_device_id,
                    statusText: statusText(account.status_text)
                )
                // As in `providers()`.
                guard usage.tiers.contains(where: AntigravityLimits.isOne) else { return (account, usage) }
                return (account, usage.withoutPastLimits(now: now, resetStatus: statusText(nil)))
            }

            providerAccounts.append(
                contentsOf: mappedAccounts.map(\.usage)
            )

            let activeAccounts = mappedAccounts.filter {
                $0.payload.status != "disabled"
            }
            let selected = activeAccounts
                .filter { $0.usage.remaining != nil }
                .sorted(by: accountIsMoreConstrained)
                .first
            let planType: String? = {
                guard let selected else { return nil }
                if activeAccounts.count > 1 { return "Multiple accounts" }
                return selected.usage.planEvidence.displayValue
                    ?? selected.usage.planEvidence.rawValue
            }()
            let metadata = ProviderMetadata(
                display_name: providerName,
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )

            providers.append(
                ProviderUsage(
                    provider: providerName,
                    today_usage: clampedInt(row.today_usage) ?? 0,
                    week_usage: clampedInt(row.total_usage) ?? 0,
                    estimated_cost_today: row.estimated_cost_today ?? 0,
                    estimated_cost_week: row.estimated_cost ?? 0,
                    estimated_cost_30_day: row.estimated_cost_30_day ?? 0,
                    cost_status_today: "Estimated",
                    cost_status_week: "Estimated",
                    quota: selected?.usage.quota,
                    remaining: selected?.usage.remaining,
                    plan_type: planType,
                    reset_time: selected?.usage.resetTime,
                    tiers: selected?.usage.tiers ?? [],
                    status_text: "Operational",
                    trend: [],
                    recent_sessions: [],
                    recent_errors: [],
                    metadata: metadata
                )
            )
        }

        return ProviderAccountSummaryResult(
            providers: providers,
            providerAccounts: providerAccounts,
            usedLegacyFallback: false
        )
    }

    private static func accountIsMoreConstrained(
        _ lhs: (
            payload: ProviderAccountPayload,
            usage: ProviderAccountUsage
        ),
        _ rhs: (
            payload: ProviderAccountPayload,
            usage: ProviderAccountUsage
        )
    ) -> Bool {
        let lhsRatio = quotaRatio(lhs.usage)
        let rhsRatio = quotaRatio(rhs.usage)
        switch (lhsRatio, rhsRatio) {
        case let (left?, right?) where left != right:
            return left < right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }

        let lhsRemaining = lhs.usage.remaining ?? Int.max
        let rhsRemaining = rhs.usage.remaining ?? Int.max
        if lhsRemaining != rhsRemaining {
            return lhsRemaining < rhsRemaining
        }

        let lhsObserved = lhs.usage.observedAt
            .flatMap(sharedISO8601Parse)?.timeIntervalSince1970
            ?? -Double.greatestFiniteMagnitude
        let rhsObserved = rhs.usage.observedAt
            .flatMap(sharedISO8601Parse)?.timeIntervalSince1970
            ?? -Double.greatestFiniteMagnitude
        if lhsObserved != rhsObserved {
            return lhsObserved > rhsObserved
        }
        return lhs.usage.id.uuidString < rhs.usage.id.uuidString
    }

    private static func quotaRatio(
        _ account: ProviderAccountUsage
    ) -> Double? {
        guard
            let quota = account.quota, quota > 0,
            let remaining = account.remaining
        else {
            return nil
        }
        return Double(remaining) / Double(quota)
    }

    private static func clampedInt(_ value: Int64?) -> Int? {
        value.map(SaturatingInt.clamp)
    }

    private static func isProviderAccountRPCUnavailable(
        _ error: APIError
    ) -> Bool {
        guard case let .httpError(status, body) = error else {
            return false
        }
        guard
            status == 404,
            let data = body.data(using: .utf8),
            let payload = try? JSONDecoder().decode(
                PostgRESTErrorPayload.self,
                from: data
            ),
            payload.code == "PGRST202"
        else {
            return false
        }
        let diagnostic = [
            payload.message,
            payload.details,
            payload.hint,
        ]
            .compactMap { $0 }
            .joined(separator: " ")
        return diagnostic.contains("provider_account_summary")
    }

    // MARK: - Sessions

    public func sessions() async throws -> [SessionRecord] {
        let safeUserId = try requireUserID()
        let rows: [SessionRecordPayload] = try await restGet(
            "/rest/v1/sessions?user_id=eq.\(safeUserId)&select=*,devices(name)&order=last_active_at.desc&limit=50"
        )
        return Self.withoutCompanionDoubles(rows.map { row in
            (device: row.device_id ?? "", record: SessionRecord(
                id: row.id ?? "",
                name: row.name ?? "",
                provider: row.provider ?? "",
                project: row.project ?? "",
                device_name: row.devices?.name ?? "",
                started_at: row.started_at ?? "",
                last_active_at: row.last_active_at ?? "",
                status: row.status ?? "Running",
                total_usage: row.total_usage ?? 0,
                estimated_cost: row.estimated_cost ?? 0,
                cost_status: "Estimated",
                requests: row.requests ?? 0,
                error_count: row.error_count ?? 0,
                collection_confidence: row.collection_confidence
            ))
        }, now: Date())
    }

    /// 1.68: `rows` without a Companion's, on a Mac whose app also uploads its
    /// sessions. The two are paired apart, so they are two devices and each has
    /// a row for the same process. They are one Mac when both still write, and
    /// a row of each has one pid, one tool and one start (within 3 s). The
    /// app's rows stay: it lists every session, the Companion one for each tool
    /// and project.
    ///
    /// Only an app row whose id has the start (`local-<pid>-<start>`) counts.
    /// Until 1.67 the app wrote `local-<pid>` and listed only the newest
    /// processes, so a session open for hours has the Companion's row alone.
    ///
    /// By `device`, the row's `device_id`, not its name: every Companion paired
    /// without a name is called "CLI Pulse Helper".
    static func withoutCompanionDoubles(
        _ rows: [(device: String, record: SessionRecord)], now: Date
    ) -> [SessionRecord] {
        let live = rows.filter { row in
            guard !row.device.isEmpty, let seen = row.record.lastActiveDate else { return false }
            return now.timeIntervalSince(seen) <= SessionFreshnessTierClassifier.processFreshnessWindow
        }
        let doubled = Set(live.filter { theirs in
            guard let process = theirs.record.scanProcess, process.byCompanion,
                  let start = theirs.record.startedDate else { return false }
            return live.contains { ours in
                guard let own = ours.record.scanProcess, !own.byCompanion,
                      let ownStart = ours.record.startedDate else { return false }
                return ours.record.id.split(separator: "-").count > 2
                    && ours.device != theirs.device && own.pid == process.pid
                    && ours.record.provider == theirs.record.provider
                    && abs(ownStart.timeIntervalSince(start)) <= 3
            }
        }.map(\.device))
        return rows.filter { !($0.record.scanProcess?.byCompanion == true && doubled.contains($0.device)) }
            .map(\.record)
    }

    // MARK: - Devices

    public func devices() async throws -> [DeviceRecord] {
        let safeUserId = try requireUserID()
        let rows: [DeviceRecordPayload] = try await restGet(
            "/rest/v1/devices?user_id=eq.\(safeUserId)&select=*&order=last_seen_at.desc"
        )
        return rows.map { row in
            DeviceRecord(
                id: row.id ?? "",
                name: row.name ?? "",
                type: row.type ?? "macOS",
                system: row.system ?? "",
                status: row.status ?? "Offline",
                last_sync_at: row.last_seen_at,
                helper_version: row.helper_version ?? "",
                current_session_count: 0,
                cpu_usage: row.cpu_usage,
                memory_usage: row.memory_usage,
                providerPlanStatus: row.provider_plan_status ?? [:],
                cpu_temp_c: row.cpu_temp_c,
                gpu_temp_c: row.gpu_temp_c,
                cpu_power_w: row.cpu_power_w,
                system_power_w: row.system_power_w,
                fan_rpm: row.fan_rpm,
                fan_max_rpm: row.fan_max_rpm,
                thermal_state: row.thermal_state,
                battery_charge_pct: row.battery_charge_pct,
                battery_state: row.battery_state,
                battery_cycle_count: row.battery_cycle_count,
                battery_health_pct: row.battery_health_pct,
                adapter_watts: row.adapter_watts,
                sensors_capability: row.sensors_capability ?? [:],
                sensors_updated_at: row.sensors_updated_at,
                uptime_seconds: row.uptime_seconds,
                load_avg_1m: row.load_avg_1m,
                load_avg_5m: row.load_avg_5m,
                load_avg_15m: row.load_avg_15m,
                memory_pressure: row.memory_pressure,
                swap_used_bytes: row.swap_used_bytes,
                swap_total_bytes: row.swap_total_bytes,
                disk_free_bytes: row.disk_free_bytes,
                disk_total_bytes: row.disk_total_bytes,
                lpm_on: row.lpm_on,
                fan_boost_active: row.fan_boost_active,
                fan_boost_target_rpm: row.fan_boost_target_rpm,
                machine_controls: row.machine_controls ?? [:]
            )
        }
    }

    // MARK: - Alerts

    public func alerts() async throws -> [AlertRecord] {
        let safeUserId = try requireUserID()
        let rows: [AlertRecordPayload] = try await restGet(
            "/rest/v1/alerts?user_id=eq.\(safeUserId)&select=*&order=created_at.desc&limit=50"
        )
        return rows.map { row in
            AlertRecord(
                id: row.id ?? "",
                type: row.type ?? "",
                severity: row.severity ?? "Info",
                title: row.title ?? "",
                message: row.message ?? "",
                created_at: row.created_at ?? "",
                is_read: row.is_read ?? false,
                is_resolved: row.is_resolved ?? false,
                acknowledged_at: row.acknowledged_at,
                snoozed_until: row.snoozed_until,
                related_project_id: row.related_project_id,
                related_project_name: row.related_project_name,
                related_session_id: row.related_session_id,
                related_session_name: row.related_session_name,
                related_provider: row.related_provider,
                related_device_name: row.related_device_name,
                source_kind: row.source_kind,
                source_id: row.source_id,
                grouping_key: row.grouping_key,
                suppression_key: row.suppression_key
            )
        }
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public func acknowledgeAlert(id: String) async throws -> SuccessResponse {
        let safeId = Self.sanitizeParam(id)
        let safeUserId = try requireUserID()
        try await restPatch(
            "/rest/v1/alerts?id=eq.\(safeId)&user_id=eq.\(safeUserId)",
            body: AcknowledgeAlertRequest(
                acknowledged_at: Self.isoFormatter.string(from: Date()),
                is_read: true
            )
        )
        return SuccessResponse(ok: true)
    }

    public func resolveAlert(id: String) async throws -> SuccessResponse {
        let safeId = Self.sanitizeParam(id)
        let safeUserId = try requireUserID()
        try await restPatch(
            "/rest/v1/alerts?id=eq.\(safeId)&user_id=eq.\(safeUserId)",
            body: ResolveAlertRequest(is_resolved: true)
        )
        return SuccessResponse(ok: true)
    }

    public func snoozeAlert(id: String, minutes: Int) async throws -> SuccessResponse {
        let safeId = Self.sanitizeParam(id)
        let safeUserId = try requireUserID()
        let snoozeUntil = Self.isoFormatter.string(from: Date().addingTimeInterval(Double(minutes) * 60))
        try await restPatch(
            "/rest/v1/alerts?id=eq.\(safeId)&user_id=eq.\(safeUserId)",
            body: SnoozeAlertRequest(snoozed_until: snoozeUntil)
        )
        return SuccessResponse(ok: true)
    }

    // MARK: - Settings

    public func settings() async throws -> SettingsSnapshot {
        let safeUserId = try requireUserID()
        let rows: [SettingsPayload] = try await restGet("/rest/v1/user_settings?user_id=eq.\(safeUserId)&select=*")
        let settings = rows.first
        return SettingsSnapshot(
            notifications_enabled: settings?.notifications_enabled ?? true,
            push_policy: settings?.push_policy ?? "Warnings + Critical",
            digest_enabled: settings?.digest_notifications_enabled ?? true,
            digest_interval_hours: max(1, (settings?.digest_interval_minutes ?? 60) / 60),
            usage_spike_threshold: settings?.usage_spike_threshold ?? 500,
            project_budget_threshold_usd: settings?.project_budget_threshold_usd ?? 0.25,
            session_too_long_threshold_minutes: settings?.session_too_long_threshold_minutes ?? 180,
            offline_grace_period_minutes: settings?.offline_grace_period_minutes ?? 5,
            repeated_failure_threshold: settings?.repeated_failure_threshold ?? 3,
            alert_cooldown_minutes: settings?.alert_cooldown_minutes ?? 30,
            data_retention_days: settings?.data_retention_days ?? 7,
            track_git_activity: settings?.track_git_activity ?? false,
            remote_control_enabled: settings?.remote_control_enabled ?? false,
            // No row yet, or a `null` column: no filter saved.
            webhook_event_filter: settings?.webhook_event_filter.map(\.filter) ?? WebhookEventFilter()
        )
    }

    /// Update user settings on the server.
    ///
    /// Uses PostgREST upsert (POST + `Prefer: resolution=merge-duplicates`)
    /// rather than PATCH so that first-time togglers — whose `user_settings`
    /// row doesn't yet exist — get an INSERT on the same code path. The old
    /// `PATCH ?user_id=eq.<uid>` form returned HTTP 2xx with an empty body
    /// when zero rows matched, which the UI mis-read as a successful toggle
    /// while the server retained the default. The conflict target is the
    /// `user_settings.user_id` PRIMARY KEY (no race on concurrent toggles).
    public func updateSettings(_ patch: SettingsPatch) async throws {
        try await upsertSettings(patch)
    }

    /// Save the account's webhook event filter, and nothing else.
    ///
    /// An empty filter is sent as `null`, the column's "no filter"
    /// (migrate_v0.13): what Android writes when its chips are cleared, and
    /// what send-webhook reads as "send every alert". It used to go through
    /// `SettingsPatch`, whose optional fields are left out when `nil`, and
    /// the Mac passed `nil` for an empty filter: clearing every chip sent
    /// nothing, and the server kept the old filter.
    ///
    /// `account` is the account the filter was set for. When this client is
    /// signed into another one by the time the write is built, nothing is
    /// sent and the result is `false`: the write is addressed to this
    /// client's account, and would put the filter into the wrong row.
    @discardableResult
    public func updateWebhookEventFilter(_ filter: WebhookEventFilter, forUser account: String) async throws -> Bool {
        try await upsertSettings(WebhookEventFilterPatch(filter: filter), onlyFor: account)
    }

    /// The body of `updateWebhookEventFilter`: `{"webhook_event_filter": …}`,
    /// with `null` for an empty filter.
    struct WebhookEventFilterPatch: Encodable {
        let filter: WebhookEventFilter

        private enum CodingKeys: String, CodingKey {
            case webhook_event_filter
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if filter.isEmpty {
                try container.encodeNil(forKey: .webhook_event_filter)
            } else {
                try container.encode(filter, forKey: .webhook_event_filter)
            }
        }
    }

    /// With `account`, the write is sent only while this client is signed
    /// into that account (checked as the body is built, with no suspension
    /// in between); otherwise nothing is sent and the result is `false`.
    @discardableResult
    private func upsertSettings<Patch: Encodable>(_ patch: Patch, onlyFor account: String? = nil) async throws -> Bool {
        if let account, userId != account { return false }
        guard let uid = userId, Self.isValidUUID(uid) else { throw APIError.invalidResponse }
        let envelope = SettingsUpsertEnvelope(user_id: uid, patch: patch)
        _ = try await restPost(
            "/rest/v1/user_settings",
            body: envelope,
            extraHeaders: ["Prefer": "resolution=merge-duplicates"]
        )
        return true
    }

    /// Wraps a `SettingsPatch` together with its `user_id` so the upsert
    /// request body carries the conflict-target column. Custom `encode`
    /// flattens the patch fields into the same JSON object as `user_id`,
    /// matching what PostgREST expects (`{"user_id": "...", "<field>": ...}`).
    private struct SettingsUpsertEnvelope<Patch: Encodable>: Encodable {
        let user_id: String
        let patch: Patch

        private enum EnvelopeCodingKey: String, CodingKey {
            case user_id
        }

        func encode(to encoder: Encoder) throws {
            try patch.encode(to: encoder)
            var container = encoder.container(keyedBy: EnvelopeCodingKey.self)
            try container.encode(user_id, forKey: .user_id)
        }
    }

    /// Encodable patch for user settings — only include fields you want to change.
    ///
    /// A `nil` field is left out, so a patch cannot clear a column. The webhook
    /// event filter is therefore not here: `updateWebhookEventFilter` saves it,
    /// clearing included, and a patch sent for the other webhook settings (the
    /// iPhone's toggle and URL among them) leaves it alone.
    public struct SettingsPatch: Encodable {
        public var notifications_enabled: Bool?
        public var push_policy: String?
        public var usage_spike_threshold: Int?
        public var project_budget_threshold_usd: Double?
        public var session_too_long_threshold_minutes: Int?
        public var offline_grace_period_minutes: Int?
        public var data_retention_days: Int?
        public var webhook_url: String?
        public var webhook_enabled: Bool?
        public var track_git_activity: Bool?
        public var remote_control_enabled: Bool?

        public init(
            notifications_enabled: Bool? = nil,
            push_policy: String? = nil,
            usage_spike_threshold: Int? = nil,
            project_budget_threshold_usd: Double? = nil,
            session_too_long_threshold_minutes: Int? = nil,
            offline_grace_period_minutes: Int? = nil,
            data_retention_days: Int? = nil,
            webhook_url: String? = nil,
            webhook_enabled: Bool? = nil,
            track_git_activity: Bool? = nil,
            remote_control_enabled: Bool? = nil
        ) {
            self.notifications_enabled = notifications_enabled
            self.push_policy = push_policy
            self.usage_spike_threshold = usage_spike_threshold
            self.project_budget_threshold_usd = project_budget_threshold_usd
            self.session_too_long_threshold_minutes = session_too_long_threshold_minutes
            self.offline_grace_period_minutes = offline_grace_period_minutes
            self.data_retention_days = data_retention_days
            self.webhook_url = webhook_url
            self.webhook_enabled = webhook_enabled
            self.track_git_activity = track_git_activity
            self.remote_control_enabled = remote_control_enabled
        }
    }

    // MARK: - Webhook

    /// Invoke the send-webhook Edge Function for a given alert.
    public func sendWebhook(alert: AlertRecord) async throws {
        guard let uid = userId else { return }
        guard let url = URL(string: "\(supabaseURL)/functions/v1/send-webhook") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        let body: [String: Any] = [
            "user_id": uid,
            "alert": [
                "type": alert.type,
                "severity": alert.severity,
                "title": alert.title,
                "message": alert.message,
                "related_provider": alert.related_provider ?? "",
                "grouping_key": alert.grouping_key ?? "",
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await dataWithRetry(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw APIError.invalidResponse
        }
    }

    // MARK: - Pairing

    public func pairingCode() async throws -> PairingInfo {
        let code = "PULSE-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).uppercased())"
        let now = Self.isoFormatter.string(from: Date())
        let expires = Self.isoFormatter.string(from: Date().addingTimeInterval(600))

        guard let uid = userId, Self.isValidUUID(uid) else { throw APIError.invalidResponse }
        guard let url = URL(string: "\(supabaseURL)/rest/v1/pairing_codes") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        request.httpBody = try encoder.encode(
            PairingCodeRequest(
                code: code,
                user_id: uid,
                created_at: now,
                expires_at: expires
            )
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        // The native Swift Login Item (CLIPulseHelper) is the primary helper.
        // Provide the pairing code for the app to pass to the embedded helper.
        // Legacy Python install command kept as fallback for non-App-Store builds.
        #if os(macOS)
        return PairingInfo(
            code: code,
            install_command: "open -a 'CLI Pulse Bar' --args --pair \(code)"
        )
        #else
        return PairingInfo(
            code: code,
            install_command: code
        )
        #endif
    }

    // MARK: - Account Deletion

    /// Delete the authenticated user's account.
    ///
    /// Calls the `delete_user_account` RPC (SECURITY DEFINER, owner postgres,
    /// authenticated via `auth.uid()`), which deletes the row from
    /// `public.profiles` (cascading to ~20 child tables: alerts, sessions,
    /// devices, app_push_tokens, subscriptions, remote_sessions, …) and then
    /// from `auth.users`. Both rows are gone after a successful call.
    ///
    /// iter10 hotfix (2026-04-29): the previous version of this method
    /// uncritically sent whatever access token happened to be in
    /// `self.accessToken`. On real device, if the user had been idle long
    /// enough for the JWT to expire (Supabase default: 1 hour), `auth.uid()`
    /// inside the RPC returned NULL → "Not authenticated" exception → HTTP
    /// 4xx → client throw → AppState.deleteAccount swallowed the error
    /// without surfacing it (iOSSettingsTab didn't bind to lastError) → the
    /// user thought delete worked but the account still existed server-side.
    /// The eager refresh below rules out the stale-JWT failure mode; the
    /// AppState/UI layer adds the missing error surfacing.
    ///
    /// iter11 hotfix (2026-04-29): the iter10 version of the eager refresh
    /// used `try?`, swallowing tokenExpired failures. `refreshAccessToken`
    /// nils both `accessToken` and `refreshToken` when the server refuses the
    /// refresh (intentional — session is dead), so swallowing meant the RPC then ran without
    /// Authorization, the server returned 4xx, AppState reported failure
    /// and "preserved the session" — but the in-memory tokens were already
    /// nil. The user ended up with a UI that looked signed in while the
    /// API client had no auth: every subsequent call would fail.
    /// The fix: on refresh failure, propagate `tokenExpired`. AppState's
    /// catch arm signs the user out cleanly (via `signOut()`) and stashes
    /// a "Session expired" message into `lastError` after `signOut`, so
    /// the login screen explains what happened.
    /// Returns the access token the delete was sent with (1.65).
    @discardableResult
    public func deleteAccount() async throws -> String? {
        // Eagerly refresh the access token if we have a refresh token. The
        // happy path replaces the access token with a fresh one before the
        // delete RPC runs, ruling out the stale-JWT silent-failure mode.
        if refreshToken != nil {
            // Any failure stops the delete: the RPC is never pushed through
            // without a fresh token. Only a refusal (`tokenExpired`, after
            // which `refreshAccessToken` has nil'd both tokens) means the
            // session is dead and the caller signs out. 1.60: a refresh that
            // got no answer (offline, 5xx) keeps the session now, so it
            // propagates as itself and the user can retry signed in — before,
            // every failure was rethrown as `tokenExpired` and signed them out.
            _ = try await refreshAccessToken()
        }

        guard let url = URL(string: "\(supabaseURL)/rest/v1/rpc/delete_user_account") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        request.httpBody = try encoder.encode(EmptyBody())
        // 1.65: the session the delete is sent with. Up to 1.64 the session
        // held when the answer came was revoked, and after a sign-out and a
        // sign-in meanwhile that was the next account's.
        let deleted = RevocationSnapshot(accessToken: accessToken, refreshToken: refreshToken)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        // Revoke server-side token after account deletion. No fence: the
        // session left is the one the delete was sent with, taken out of this
        // client if it still holds it.
        await signOutServer(fence: nil, snapshot: deleted)
        return deleted.accessToken
    }

    // MARK: - Server Tier

    /// Result type for `serverTier()`. Distinguishes "server returned
    /// `free`" from "the RPC failed and we don't actually know" so the
    /// caller can mark its tier resolution state correctly.
    public struct ServerTierResult: Sendable {
        public let tier: String
        public let error: TierRefreshErrorCategory?
    }

    public func serverTier() async -> ServerTierResult {
        do {
            let response: UserTierPayload = try await rpc("get_user_tier")
            return ServerTierResult(tier: response.tier ?? "free", error: nil)
        } catch {
            // We log the type only — never the localized description
            // (which can include URLs, response bodies, JWT claims).
            return ServerTierResult(tier: "free", error: .serverTierError)
        }
    }

    /// Evaluate budget alerts server-side. Returns number of new alerts created.
    /// Refresh callers must provide the authorization lease captured before
    /// their reads so an old refresh can never execute this user-scoped write
    /// with credentials from a newly signed-in account.
    public func evaluateBudgetAlerts(
        authorizationLease: APIAuthorizationLease
    ) async throws -> Int {
        struct BudgetResult: Decodable { let alerts_created: Int? }
        let result: BudgetResult = try await rpc(
            "evaluate_budget_alerts",
            params: EmptyBody(),
            authorizationLease: authorizationLease
        )
        return result.alerts_created ?? 0
    }

    // MARK: - Remote Agent Sessions / Approvals (v0.26)



    /// Register or transfer-ownership of an APNs push token to the
    /// authenticated user. Idempotent: same user re-registering the same
    /// token just refreshes `last_seen_at`. Different user registering
    /// the same token (e.g. user B logs into the same iPhone after user A
    /// logged out) atomically transfers the row to user B — by design,
    /// this stops user A's pending approvals from pushing to that device.
    /// See `app_push_tokens` schema (v0.32) for the unique(token) invariant.
    public func registerAppPushToken(
        token: String,
        platform: String,
        bundleId: String
    ) async throws {
        struct Params: Encodable {
            let p_platform: String
            let p_bundle_id: String
            let p_token: String
        }
        let _: [String: String] = try await rpc(
            "register_app_push_token",
            params: Params(p_platform: platform, p_bundle_id: bundleId, p_token: token)
        )
    }

    /// Delete an APNs push token. Server-side enforces "only the calling
    /// user can delete their own row". Called by the app on logout.
    public func unregisterAppPushToken(token: String) async throws {
        struct Params: Encodable { let p_token: String }
        let _: [String: String] = try await rpc(
            "unregister_app_push_token",
            params: Params(p_token: token)
        )
    }


    /// v1.41 "Mobile Machine": enqueue a remote fan/LPM control REQUEST for a
    /// paired Mac. `kind` ∈ set_fan_target | revert_fan_auto | set_low_power_mode.
    /// The server validates + clamps the payload (rpm 0..30000, ttl 60..3600) and
    /// rate-limits to 6/min; the Mac executor honors it only if the owner opted in.
    /// Returns the new command id. Throws (RC disabled / not owner / rate limit).
    public func remoteSendMachineCommand(
        deviceId: String,
        kind: String,
        rpm: Int? = nil,
        ttlSeconds: Int? = nil,
        on: Bool? = nil,
        preventLidSleep: Bool? = nil
    ) async throws -> String {
        struct Payload: Encodable {
            let rpm: Int?
            let ttl_seconds: Int?
            let on: Bool?
            let prevent_lid_sleep: Bool?
        }
        struct Params: Encodable {
            let p_device_id: String
            let p_kind: String
            let p_payload: Payload
        }
        struct Result: Decodable { let command_id: String }
        // Build the jsonb payload separately so the RPC-contract checker sees only
        // the three top-level params (p_device_id/p_kind/p_payload), not the nested
        // payload keys. Encodable omits nil optionals, so {} / {"rpm":…,"ttl_seconds":…}
        // / {"on":…} are produced per kind.
        let payload = Payload(rpm: rpm, ttl_seconds: ttlSeconds, on: on,
                              prevent_lid_sleep: preventLidSleep)
        let result: Result = try await rpc(
            "remote_app_send_machine_command",
            params: Params(p_device_id: deviceId, p_kind: kind, p_payload: payload)
        )
        return result.command_id
    }





    // MARK: - OAuth (Google / GitHub via Supabase)

    /// Build the Supabase OAuth authorization URL for a given provider with PKCE.
    /// Returns (authorizationURL, codeVerifier).
    ///
    /// iter8 hotfix (2026-04-29): we deliberately do NOT pass a client-generated
    /// `state` query parameter. Supabase GoTrue's PKCE flow manages OAuth state
    /// internally — it stores a server-generated `flow_state.auth_code` token
    /// and uses *that* as the OAuth state with the upstream provider (Google /
    /// GitHub). Passing our own `state=...` collides with that internal state
    /// management and causes Supabase to bounce the callback back with
    /// `error_description=OAuth state parameter is invalid` (the user observed
    /// this on real device). PKCE's `code_verifier` already provides full CSRF
    /// protection: the verifier is generated and stored only on the originating
    /// device, so even if an attacker intercepts the auth code, they cannot
    /// complete the token exchange. supabase-js / supabase-swift behave the same
    /// way — neither adds a custom state parameter to the authorize URL.
    public func oauthAuthorizeURL(provider: String, redirectTo: String) -> (URL, String)? {
        // Generate PKCE code verifier + challenge
        guard let verifier = generateCodeVerifier(),
              let challenge = sha256Base64URL(verifier) else { return nil }

        var components = URLComponents(string: "\(supabaseURL)/auth/v1/authorize")
        components?.queryItems = [
            URLQueryItem(name: "provider", value: provider),
            URLQueryItem(name: "redirect_to", value: redirectTo),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = components?.url else { return nil }
        return (url, verifier)
    }

    /// Exchange an OAuth authorization code for a Supabase session (PKCE flow).
    public func exchangeOAuthCode(code: String, codeVerifier: String) async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=pkce") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        struct PKCEExchange: Encodable {
            let auth_code: String
            let code_verifier: String
        }
        request.httpBody = try encoder.encode(PKCEExchange(auth_code: code, code_verifier: codeVerifier))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let token = auth.access_token
        let refresh = auth.refresh_token
        let user = auth.user

        installAuthenticatedSession(
            accessToken: token,
            userID: user?.id
        )
        self.refreshToken = refresh

        let profile = try await signInProfile(select: "paired,name,email")
        let paired = profile?.paired ?? false
        let name = profile?.name ?? user?.user_metadata?.name ?? ""
        let userEmail = profile?.email ?? user?.email ?? ""

        return AuthResponse(
            access_token: token,
            refresh_token: refresh,
            user: UserDTO(id: user?.id ?? "", name: name, email: userEmail),
            paired: paired
        )
    }

    /// Exchange a Google ID token for a Supabase session (same as Apple flow).
    public func signInWithGoogle(idToken: String, nonce: String? = nil, name: String?, email: String?) async throws -> AuthResponse {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=id_token") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")

        struct GoogleSignInRequest: Encodable {
            let provider: String
            let id_token: String
            let nonce: String?
            let name: String?
        }
        request.httpBody = try encoder.encode(GoogleSignInRequest(provider: "google", id_token: idToken, nonce: nonce, name: name))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        }

        let auth = try decode(SupabaseAuthResponse.self, from: data)
        let token = auth.access_token
        let refresh = auth.refresh_token
        let user = auth.user

        installAuthenticatedSession(
            accessToken: token,
            userID: user?.id
        )
        self.refreshToken = refresh

        let profile = try await signInProfile(select: "paired,name,email")
        let paired = profile?.paired ?? false
        let userName = name ?? profile?.name ?? user?.user_metadata?.name ?? ""
        let userEmail = email ?? profile?.email ?? user?.email ?? ""

        return AuthResponse(
            access_token: token,
            refresh_token: refresh,
            user: UserDTO(id: user?.id ?? "", name: userName, email: userEmail),
            paired: paired
        )
    }

    // MARK: - Identity Linking

    private struct SupabaseIdentityRecord: Decodable {
        let identity_id: String?
        let id: String?
        let provider: String
        let email: String?
        let created_at: String?
        let identity_data: SupabaseIdentityData?
    }

    private struct SupabaseIdentityData: Decodable {
        let email: String?
    }

    private struct SupabaseUserWithIdentities: Decodable {
        let identities: [SupabaseIdentityRecord]?
    }

    /// Fetch the current user's linked identities (provider, email, identity_id).
    public func userIdentities() async throws -> [UserIdentity] {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/user") else { throw APIError.invalidResponse }
        guard accessToken != nil else { throw APIError.tokenExpired }
        let anonKey = supabaseAnonKey
        let (data, response) = try await sendAuthorizedAuthRequest { token in
            guard let token else { throw APIError.tokenExpired }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(anonKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
        guard let http = response, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: response?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        let user = try decode(SupabaseUserWithIdentities.self, from: data)
        return (user.identities ?? []).compactMap { raw in
            let identityID = raw.identity_id ?? raw.id
            guard let identityID else { return nil }
            return UserIdentity(
                id: identityID,
                provider: raw.provider,
                email: raw.identity_data?.email ?? raw.email,
                createdAt: raw.created_at
            )
        }
    }

    /// Build a Supabase link-identity authorization URL for an OAuth provider (Google, GitHub).
    /// Requires a valid current session. Returns (authorizationURL, codeVerifier).
    ///
    /// iter8 hotfix (2026-04-29): mirroring `oauthAuthorizeURL`, we no longer
    /// pass a client-generated `state` query parameter. Supabase manages PKCE
    /// state server-side via the `flow_state` table; PKCE's `code_verifier`
    /// already provides CSRF protection. See `oauthAuthorizeURL` for details.
    public func linkIdentityAuthorizeURL(provider: String, redirectTo: String) async throws -> (URL, String) {
        guard let verifier = generateCodeVerifier(),
              let challenge = sha256Base64URL(verifier) else {
            throw APIError.invalidResponse
        }
        var components = URLComponents(string: "\(supabaseURL)/auth/v1/user/identities/authorize")
        components?.queryItems = [
            URLQueryItem(name: "provider", value: provider),
            URLQueryItem(name: "redirect_to", value: redirectTo),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "skip_http_redirect", value: "true"),
        ]
        guard let url = components?.url else { throw APIError.invalidResponse }
        guard accessToken != nil else { throw APIError.tokenExpired }
        let anonKey = supabaseAnonKey
        let (data, response) = try await sendAuthorizedAuthRequest { token in
            guard let token else { throw APIError.tokenExpired }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(anonKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
        guard let http = response, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: response?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        struct AuthorizeResponse: Decodable { let url: String }
        let payload = try decode(AuthorizeResponse.self, from: data)
        guard let authURL = URL(string: payload.url) else { throw APIError.invalidResponse }
        return (authURL, verifier)
    }

    /// 1.64 (A1b): an identity link's 2xx answer, for the session held when it
    /// was sent (`epoch`). GoTrue issues a new server session for a link (its
    /// PKCE grant does, per Android #765; the Apple id_token grant is assumed
    /// to), and since 1.63 Sign Out ends this device's session only
    /// (`scope=local`), so the session a link leaves would stay on the server
    /// with nothing on this iPhone to use or end it.
    /// - Installed (still that session, no sign-out since): written under the
    ///   fence's lock, as a refresh's rotation is. The replaced pair is read in
    ///   that same locked step, so it is the newest the client had, a rotation
    ///   that landed while the link was out included; it is ended when
    ///   `sessionLeftByLink` says so.
    /// - Dropped (a sign-out, or another session installed meanwhile): the
    ///   link's own new session is ended instead, unless it is the session
    ///   held now (`sessionDroppedByLink`).
    /// Not async, so nothing comes between reading the replaced pair, the
    /// install and `beginLinkRevocation`: a refresh of the replaced session
    /// that lands afterwards finds the revocation counted and parks its pair
    /// for it.
    private func settleLinkAnswer(
        access: String,
        refresh: String?,
        epoch: UInt64
    ) -> (installed: Bool, leftover: RevocationHandle?) {
        var replaced = RevocationSnapshot(accessToken: nil, refreshToken: nil)
        var installed = false
        if sessionEpoch == epoch {
            fenceCheckHookForTesting?(.linkInstall)
            installed = signOutFence.ifNotAdvanced(since: sessionFenceMark) {
                // The fence's lock is held: nothing here reads the fence.
                replaced = RevocationSnapshot(accessToken: self.accessToken, refreshToken: self.refreshToken)
                self.accessToken = access
                if let refresh {
                    self.refreshToken = refresh
                }
                self.onTokenRefreshed?(access, refresh ?? self.refreshToken ?? "")
            }
        }
        let linked = RevocationSnapshot(accessToken: access, refreshToken: refresh)
        let left: RevocationSnapshot?
        if installed {
            // The Watch has the new token before the old session ends.
            onTokenRotated?(access)
            left = Self.sessionLeftByLink(replaced: replaced, installed: linked)
        } else {
            left = Self.sessionDroppedByLink(linked, heldAccessToken: accessToken)
        }
        if let left {
            return (installed, beginLinkRevocation(left))
        }
        return (installed, nil)
    }

    /// 1.64 (A1b): settles a link's answer (`settleLinkAnswer`) and ends the
    /// session it left; then throws `CancellationError` if the pair was
    /// dropped, as up to 1.63. The revocation runs in a task of its own,
    /// which the caller's cancellation does not reach: `revoke` stops when the
    /// task running it is cancelled (`waitForFlight`, `revokeWithinBudget`),
    /// and the session must not stay on the server because the caller went
    /// away. The caller still waits; `revoke` bounds it
    /// (`signOutRefreshWaitNanoseconds`, then `revocationBudgetNanoseconds`).
    private func adoptLinkAnswer(access: String, refresh: String?, epoch: UInt64) async throws {
        let (installed, leftover) = settleLinkAnswer(access: access, refresh: refresh, epoch: epoch)
        if let leftover {
            await Task { await self.revoke(leftover) }.value
        }
        guard installed else { throw CancellationError() }
    }

    /// Exchange a link-identity PKCE code. Updates the session to reflect the newly linked identity.
    /// Unlike exchangeOAuthCode, this does not fetch the profile or return an AuthResponse —
    /// identity linking preserves the current user, so the caller just needs updated tokens.
    ///
    /// 1.64 (A1b): and ends the server session the link replaced
    /// (`adoptLinkAnswer`).
    public func exchangeOAuthCodeForLink(code: String, codeVerifier: String) async throws {
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=pkce") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        struct PKCEExchange: Encodable { let auth_code: String; let code_verifier: String }
        request.httpBody = try encoder.encode(PKCEExchange(auth_code: code, code_verifier: codeVerifier))

        // 1.61: the session this link is for. A sign-in or sign-out while the
        // exchange is out must not get these tokens.
        let epoch = sessionEpoch
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        // 1.64 (A1b): the tokens only (`linkAnswerPair`). Installed under the
        // sign-out fence's lock, as a refresh's rotation is (1.63, A1), and the
        // session it replaced or the one it brought is ended (`adoptLinkAnswer`).
        let pair = Self.linkAnswerPair(data)
        guard let access = pair.accessToken else { throw APIError.invalidResponse }
        try await adoptLinkAnswer(access: access, refresh: pair.refreshToken, epoch: epoch)
    }

    /// Link an Apple identity to the current user using an Apple identity token.
    /// Requires a valid current session.
    ///
    /// 1.64 (A1b): and ends the server session the link replaced
    /// (`adoptLinkAnswer`).
    public func linkAppleIdentity(identityToken: String, nonce: String?) async throws {
        guard accessToken != nil else { throw APIError.tokenExpired }
        guard let url = URL(string: "\(supabaseURL)/auth/v1/token?grant_type=id_token") else {
            throw APIError.invalidResponse
        }
        struct LinkAppleRequest: Encodable {
            let provider: String
            let id_token: String
            let nonce: String?
            let link_identity: Bool
        }
        let body = try encoder.encode(LinkAppleRequest(
            provider: "apple",
            id_token: identityToken,
            nonce: nonce,
            link_identity: true
        ))
        let anonKey = supabaseAnonKey
        // 1.61: the session this link is for (a rotation keeps the epoch).
        let epoch = sessionEpoch
        // 1.64 (A1b): sent as the other identity calls are. Up to 1.63 the
        // held token was read once and sent as it was, so a token that expired
        // while the screen stayed open failed the link. The one retry sends
        // the same identity token and nonce again: right only if GoTrue
        // refuses the bearer before it uses them (unverified; iPhone smoke).
        let (data, response) = try await sendAuthorizedAuthRequest { token in
            guard let token else { throw APIError.tokenExpired }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(anonKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = body
            return request
        }
        guard let http = response, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: response?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        // 1.64 (A1b): the tokens only (`linkAnswerPair`).
        let pair = Self.linkAnswerPair(data)
        guard let access = pair.accessToken else {
            // As up to 1.63: linked on the server; nothing to install, and no
            // token to end a session with.
            guard sessionEpoch == epoch, !isSessionFenced else { throw CancellationError() }
            apiLogger.warning("identity link answered without an access token")
            return
        }
        try await adoptLinkAnswer(access: access, refresh: pair.refreshToken, epoch: epoch)
    }

    /// Unlink a given identity from the current user.
    public func unlinkIdentity(identityId: String) async throws {
        guard accessToken != nil else { throw APIError.tokenExpired }
        let encodedID = Self.sanitizeParam(identityId)
        guard let url = URL(string: "\(supabaseURL)/auth/v1/user/identities/\(encodedID)") else {
            throw APIError.invalidResponse
        }
        let anonKey = supabaseAnonKey
        let (data, response) = try await sendAuthorizedAuthRequest { token in
            guard let token else { throw APIError.tokenExpired }
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue(anonKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
        guard let http = response, (200...299).contains(http.statusCode) else {
            throw Self.httpFailure(status: response?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
    }

    // PKCE helpers
    /// Returns nil if `SecRandomCopyBytes` fails — callers must treat that as a
    /// hard failure rather than fall back to the all-zero buffer, which would
    /// produce a deterministic, attacker-known verifier/state.
    private func generateCodeVerifier() -> String? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
        guard status == errSecSuccess else { return nil }
        return Data(buffer).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func sha256Base64URL(_ input: String) -> String? {
        guard let data = input.data(using: .utf8) else { return nil }
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Receipt Validation

    /// Validate a StoreKit 2 JWS signed transaction server-side.
    /// Returns whether the server verified the receipt + the tier
    /// it reported. The optional `error` field carries an internal
    /// category string when the round-trip failed (network / decode /
    /// non-2xx response). The caller uses it to distinguish "server
    /// said this is a free account" (error == nil, verified == false,
    /// tier == "free") from "we couldn't reach the server" (error != nil).
    public struct ValidateReceiptResult: Sendable {
        public let verified: Bool
        public let tier: String
        public let error: TierRefreshErrorCategory?
        /// v1.52.1 — the HTTP status when there was one, for diagnostics only.
        /// `nil` for transport failures, where no response ever arrived. Never
        /// used to decide entitlement; `error` carries that.
        public let httpStatus: Int?

        public init(
            verified: Bool,
            tier: String,
            error: TierRefreshErrorCategory?,
            httpStatus: Int? = nil
        ) {
            self.verified = verified
            self.tier = tier
            self.error = error
            self.httpStatus = httpStatus
        }
    }

    public func validateReceipt(transactionJWS: String, productId: String) async -> ValidateReceiptResult {
        do {
            guard let url = URL(string: "\(supabaseURL)/functions/v1/validate-receipt") else {
                return ValidateReceiptResult(verified: false, tier: "free", error: .receiptValidatorError)
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            applyHeaders(&request)
            request.httpBody = try encoder.encode(
                ValidateReceiptRequest(transactionJWS: transactionJWS, productId: productId)
            )
            let (data, response) = try await dataWithRetry(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ValidateReceiptResult(verified: false, tier: "free", error: .receiptValidatorError)
            }
            guard (200...299).contains(http.statusCode) else {
                // v1.52.1 — classify instead of collapsing.
                //
                // Every non-2xx used to become `.receiptValidatorError`, the
                // same value a network failure produces. So when
                // validate-receipt returned 500 on EVERY receipt for three
                // months (PR #476), it was indistinguishable from a flaky
                // connection — and since the local StoreKit tier is kept in
                // both cases, nothing visible changed and nobody looked.
                let category: TierRefreshErrorCategory
                switch http.statusCode {
                case 401, 403:
                    category = .receiptValidatorUnauthorized
                case 500...599:
                    category = .receiptValidatorServerError
                default:
                    // 4xx other than auth: the server looked at the receipt and
                    // refused it. Distinct from "we never got an answer".
                    category = .receiptValidatorRejected
                }
                apiLogger.error(
                    "validate-receipt HTTP \(http.statusCode, privacy: .public) -> \(category.rawValue, privacy: .public)"
                )
                return ValidateReceiptResult(
                    verified: false, tier: "free", error: category, httpStatus: http.statusCode
                )
            }
            let result = try decode(ValidateReceiptResponse.self, from: data)
            return ValidateReceiptResult(
                verified: result.verified,
                tier: result.tier ?? "free",
                error: nil
            )
        } catch {
            return ValidateReceiptResult(verified: false, tier: "free", error: .receiptValidatorError)
        }
    }

    // MARK: - Provider Quota Sync

    /// Persist user-controlled account enablement separately from quota
    /// observations. Keeping this out of the quota upsert prevents an older
    /// in-flight collector result from reactivating an account the user just
    /// disabled.
    @discardableResult
    public func syncProviderAccountStatuses(
        _ updates: [ProviderAccountStatusUpdate],
        mutationRevision: UInt64? = nil,
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        if let mutationRevision {
            guard
                mutationRevision
                    >= highestProviderAccountStatusRevision
            else {
                return false
            }
            highestProviderAccountStatusRevision = mutationRevision
        }
        let previousWrite = providerAccountStatusWriteTail
        let write = Task { [weak self] in
            _ = await previousWrite?.value
            guard let self else { return false }
            return await self.performProviderAccountStatusSync(
                updates,
                authorizationLease: authorizationLease
            )
        }
        providerAccountStatusWriteTail = write
        return await write.value
    }

    private func performProviderAccountStatusSync(
        _ updates: [ProviderAccountStatusUpdate],
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        guard providerAccountFlags.writeV2 else { return false }
        do {
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
        } catch {
            apiLogger.info(
                "[syncProviderAccountStatuses] cancelled after authorization changed"
            )
            return false
        }

        var latestByAccountID:
            [UUID: ProviderAccountStatusUpdate] = [:]
        for update in updates {
            latestByAccountID[update.accountID] = update
        }
        let rows = latestByAccountID
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map {
                ProviderAccountStatusRow(
                    account_id: $0.key.uuidString.lowercased(),
                    provider: $0.value.provider.rawValue,
                    status:
                        $0.value.isEnabled ? "active" : "disabled"
                )
            }
        guard !rows.isEmpty else { return true }

        do {
            let _: ProviderAccountStatusResponse = try await rpc(
                "set_provider_account_statuses",
                params: ProviderAccountStatusParams(p_rows: rows),
                authorizationLease: authorizationLease
            )
            return true
        } catch {
            apiLogger.warning(
                "[syncProviderAccountStatuses] failed; response details omitted"
            )
            return false
        }
    }

    /// Delete one exact account row owned by the authenticated user. The
    /// server wrapper derives ownership from auth.uid(); a UUID from another
    /// user is an idempotent no-op.
    @discardableResult
    public func deleteProviderAccount(
        _ accountID: UUID,
        provider: ProviderKind,
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        guard providerAccountFlags.writeV2 else { return false }
        do {
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
        } catch {
            apiLogger.info(
                "[deleteProviderAccount] cancelled after authorization changed"
            )
            return false
        }

        do {
            let response: ProviderAccountDeleteResponse = try await rpc(
                "delete_provider_account",
                params: ProviderAccountDeleteParams(
                    p_account_id: accountID.uuidString.lowercased(),
                    p_provider: provider.rawValue
                ),
                authorizationLease: authorizationLease
            )
            return response.tombstones_persisted == 1
        } catch {
            apiLogger.warning(
                "[deleteProviderAccount] failed; response details omitted"
            )
            return false
        }
    }

    #if os(macOS)
    /// Push account-scoped quota snapshots through the v2 RPC. Provider
    /// credentials are structurally absent from `ProviderAccountUsage`; this
    /// encoder sends only identity, plan evidence, quota and freshness fields.
    /// Non-throwing to preserve the existing best-effort refresh behavior.
    ///
    /// 1.65: returns whether the server took an account's quota. A row nobody
    /// measured is sent as before and does not count, as in `syncProviderQuotas`.
    @discardableResult
    public func syncProviderAccountQuotas(
        _ accounts: [ProviderAccountUsage],
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        guard providerAccountFlags.writeV2 else { return false }
        do {
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
        } catch {
            apiLogger.info(
                "[syncProviderAccountQuotas] cancelled after authorization changed"
            )
            return false
        }

        let rows: [ProviderAccountUpsertRow] = accounts.compactMap { account in
            guard
                let rawObservedAt = account.observedAt,
                ProviderAccountCloudPrivacy.reviewedTimestamp(
                    rawObservedAt
                ) != nil,
                let observedAtDate =
                    sharedISO8601Parse(rawObservedAt)
            else {
                apiLogger.warning(
                    "[syncProviderAccountQuotas] skipped \(account.provider.rawValue, privacy: .public)/\(account.id.uuidString, privacy: .private) without a valid observed_at"
                )
                return nil
            }
            let reviewedPlanType =
                ProviderAccountCloudPrivacy.reviewedPlanType(
                    account.planEvidence.rawValue
                )
                ?? ProviderAccountCloudPrivacy.reviewedPlanType(
                    account.planEvidence.displayValue
                )
            let hasReviewedPlan = reviewedPlanType != nil
            let rawPlanWasExplicitlyEmpty =
                [
                    account.planEvidence.rawValue,
                    account.planEvidence.displayValue,
                ].allSatisfy { value in
                    guard let value else { return true }
                    return value.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty
                }
            let hasExplicitPlanClear =
                reviewedPlanType == nil
                && rawPlanWasExplicitlyEmpty
                && account.planEvidence.source == .userConfirmed
                && account.planEvidence.confidence == .high
                && account.planEvidence.observedAt != nil
            let hasPlanEvidence =
                hasReviewedPlan || hasExplicitPlanClear
            return ProviderAccountUpsertRow(
                account_id: account.id.uuidString.lowercased(),
                provider: account.provider.rawValue,
                account_label:
                    ProviderAccountCloudPrivacy
                        .reviewedAccountLabel(
                            account.accountLabel
                        ),
                plan_type: reviewedPlanType,
                plan_source: hasPlanEvidence
                    ? account.planEvidence.source.rawValue
                    : PlanEvidenceSource.unknown.rawValue,
                plan_confidence: hasPlanEvidence
                    ? account.planEvidence.confidence.rawValue
                    : DetectionConfidence.unavailable.rawValue,
                plan_observed_at: hasPlanEvidence
                    ? account.planEvidence.observedAt.map {
                        sharedISO8601FractionalString(
                            from: $0
                        )
                    }
                    : nil,
                remaining:
                    ProviderAccountCloudPrivacy
                        .reviewedNonNegativeValue(
                            account.remaining
                        ),
                quota:
                    ProviderAccountCloudPrivacy
                        .reviewedNonNegativeValue(
                            account.quota
                        ),
                reset_time:
                    ProviderAccountCloudPrivacy
                        .reviewedTimestamp(
                            account.resetTime
                        ),
                tiers:
                    ProviderAccountCloudPrivacy
                        .reviewedTiers(account.tiers),
                observed_at:
                    sharedISO8601FractionalString(
                        from: observedAtDate
                    ),
                source_device_id: account.sourceDeviceID?
                    .uuidString.lowercased()
            )
        }
        guard !rows.isEmpty else { return false }

        do {
            let response: ProviderAccountSyncResponse = try await rpc(
                "upsert_provider_account_quotas",
                params: ProviderAccountUpsertParams(p_rows: rows),
                authorizationLease: authorizationLease
            )
            // 1.65: `accounts_synced` counts every row the server kept,
            // measured or not. It skips an account deleted on another device
            // and does not say which one. So a measured row surely arrived
            // only when it kept more rows than were unmeasured. A batch that
            // lost a row may then not count though a measured one arrived:
            // better than "Synced" for a plan alone.
            let unmeasured = rows.filter { !$0.isMeasuredQuota }.count
            return response.accounts_synced > unmeasured
        } catch {
            apiLogger.warning(
                "[syncProviderAccountQuotas] failed; response details omitted"
            )
            return false
        }
    }

    /// Push locally collected provider quotas to Supabase (upsert into provider_quotas table).
    /// Non-throwing — sync failures are logged but not propagated.
    ///
    /// 1.65: returns whether the server took a quota. A row without one
    /// (`ProviderUsage.hasMeasuredQuota`: a plan alone, or 100 of 100 nobody
    /// measured) is sent as before and does not count. 1.67: a reading of
    /// Antigravity's limits (`readAt`) counts also when none of them could be
    /// sent (`ProviderUsage.withoutUndatedLimits`): the empty row is what the
    /// account is to have of it, and is not sent again.
    @discardableResult
    public func syncProviderQuotas(
        _ results: [CollectorResult],
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        await upsertProviderQuotas(results, authorizationLease: authorizationLease)
            .contains { $0.usage.hasMeasuredQuota || $0.readAt != nil }
    }

    /// 1.67: what became of the account's Antigravity limits.
    enum AntigravityRowAnswer: Sendable, Equatable {
        /// The server took the empty row.
        case emptied
        /// The account's Gemini row holds none.
        case noneThere
        /// Not read or not written: to be tried again.
        case failed
    }

    /// 1.67: empties the account's Gemini row while it still holds the limits of
    /// Antigravity that an earlier version sent: no Mac sends new ones at each
    /// refresh now, and a device without 1.67 would show them for good. They
    /// came with a plan, always; a reading by this version has none
    /// (`GeminiCollector.buildAntigravityResult`) and stays. The row is read
    /// first, as the server has it: any other Gemini row is somebody's current
    /// reading. One that another Mac sends between that read and the write is emptied
    /// with it, and is back when that Mac sends its next: Antigravity's limits
    /// only after the next click there (`AntigravityReadingUpload`).
    func emptyAntigravityLimits(authorizationLease: APIAuthorizationLease) async -> AntigravityRowAnswer {
        // The write below would not be sent (`upsertProviderQuotas`).
        guard !providerAccountFlags.writeV2 else { return .failed }
        let gemini = ProviderKind.gemini.rawValue
        do {
            let rows: [ProviderSummaryPayload] = try await rpc(
                "provider_summary",
                params: UserTodayParams(p_user_today: Self.localTodayKey()),
                authorizationLease: authorizationLease
            )
            guard rows.contains(where: {
                $0.provider == gemini && $0.plan_type != nil
                    && ($0.tiers ?? []).contains(where: AntigravityLimits.isOne)
            }) else { return .noneThere }
        } catch {
            return .failed
        }
        let empty = ProviderUsage(
            provider: gemini, today_usage: 0, week_usage: 0,
            estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: nil, remaining: nil, tiers: [], status_text: "",
            trend: [],
            recent_sessions: [], recent_errors: []
        )
        let taken = await upsertProviderQuotas(
            [CollectorResult(usage: empty, dataKind: .quota)], authorizationLease: authorizationLease)
        return taken.isEmpty ? .failed : .emptied
    }

    /// The rows the server took: none without a 2xx.
    private func upsertProviderQuotas(
        _ results: [CollectorResult],
        authorizationLease: APIAuthorizationLease
    ) async -> [CollectorResult] {
        // Once v2 is enabled, the account RPC is the sole owner of the
        // provider-level compatibility projection. A later legacy POST would
        // otherwise overwrite a deletion or a multi-account projection.
        guard !providerAccountFlags.writeV2 else { return [] }
        do {
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
        } catch {
            apiLogger.info(
                "[syncProviderQuotas] cancelled after authorization changed"
            )
            return []
        }
        guard let userId else { return [] }
        let rawQuotaResults = results.filter { $0.dataKind == .quota || $0.dataKind == .credits }
        guard !rawQuotaResults.isEmpty else { return [] }

        // v1.9.4: de-duplicate by `provider` key. The upstream scan path
        // sometimes returns the same provider twice (e.g. main-app Claude
        // result + helper-bridged Claude result land in the merged list).
        // Postgres' `ON CONFLICT DO UPDATE` errors out (SQLSTATE 21000 —
        // "cannot affect row a second time") if a single bulk upsert contains
        // two rows with the same conflict target. Keep the last occurrence
        // for each provider since it's typically the freshest merged result.
        var seen: Set<String> = []
        var quotaResults: [CollectorResult] = []
        // The condition MUTATES `seen`. A `where` clause reads as a predicate;
        // burying an insert in one hides the side effect from anyone scanning
        // the loop header. `for_where` reports at the `if`, not the `for`, so
        // the directive has to sit directly above the `if`.
        for r in rawQuotaResults.reversed() {
            // swiftlint:disable:next for_where
            if seen.insert(r.usage.provider).inserted {
                quotaResults.append(r)
            }
        }
        quotaResults.reverse()

        guard let url = URL(string: "\(supabaseURL)/rest/v1/provider_quotas") else { return [] }

        // v1.15.1 hotfix: PostgREST `PGRST102 — All object keys must
        // match` rejects a bulk POST when rows have non-uniform keys.
        // Pre-fix, optional fields (`quota`, `plan_type`, `reset_time`)
        // were only added when non-nil — so a batch with both Claude
        // (reset_time=nil) and Codex (reset_time set) failed and
        // neither row landed. Always include every key, using
        // NSNull() for missing optionals so PostgREST sees a uniform
        // shape and routes the per-row null cleanly to the column.
        var rows: [[String: Any]] = []
        for r in quotaResults {
            let u = r.usage
            let tiersArr: [[String: Any]] = u.tiers.map { t in
                // Tier entries also need uniform keys across rows
                // (the column is `jsonb` so inner shape mismatches
                // don't trigger 102, but consistency is still
                // hygienic), so every optional is sent, as null when unset.
                //
                // `windowMinutes` and `role` are the keys the helper path
                // already writes (`HelperAPIClient.tierDictionary`). This
                // upload used to drop them. Without a helper they never
                // reached the cloud at all; with one, both write the same row
                // and the last writer wins, so they came and went with each
                // upload. iPhone and Watch read their windows from this row.
                [
                    "name": t.name,
                    "quota": t.quota,
                    "remaining": t.remaining,
                    "reset_time": t.reset_time as Any? ?? NSNull(),
                    "windowMinutes": t.windowMinutes as Any? ?? NSNull(),
                    "role": t.role?.rawValue as Any? ?? NSNull(),
                ]
            }
            let row: [String: Any] = [
                "user_id": userId,
                "provider": u.provider,
                "remaining": u.remaining ?? 0,
                "quota": u.quota as Any? ?? NSNull(),
                "plan_type":
                    ProviderAccountCloudPrivacy.reviewedPlanType(
                        u.plan_type
                    ) as Any? ?? NSNull(),
                // A timestamp column: one value it cannot read and the server
                // refuses the whole batch, every provider's row.
                "reset_time": ProviderAccountCloudPrivacy.reviewedTimestamp(u.reset_time) as Any? ?? NSNull(),
                "tiers": tiersArr,
                "updated_at": sharedISO8601Formatter.string(from: Date()),
            ]
            rows.append(row)
        }

        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: rows)
        } catch {
            // v1.20 A4: previously we silently dropped the whole batch on
            // serialization failure (`guard let body = try? ... else
            // { return }`). Log so we can spot recurring failures (typically
            // an unexpected NSNull in the row dict).
            apiLogger.warning(
                "syncProviderQuotas serialization failed (\(rows.count) rows dropped): \(error.localizedDescription, privacy: .public)"
            )
            return []
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("resolution=merge-duplicates", forHTTPHeaderField: "Prefer")
        if let token = accessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !(200...299).contains(status) {
                // v1.9.4: log response body (truncated) + provider list so
                // transient 500s don't leave us guessing. Body typically
                // carries a Postgres error message from PostgREST.
                let bodyStr = String(data: data.prefix(512), encoding: .utf8) ?? "<non-utf8>"
                let providers = quotaResults.map { $0.usage.provider }.joined(separator: ",")
                apiLogger.warning("[syncProviderQuotas] failed: HTTP \(status), providers=[\(providers)], body=\(bodyStr, privacy: .public)")
                return []
            }
            return quotaResults
        } catch {
            apiLogger.warning("[syncProviderQuotas] error: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Daily Usage Sync

    /// The rows of a routine scan that `syncDailyUsage` sends.
    ///
    /// Leaves out the synthetic `__claude_msg__` model bucket — it carries raw
    /// message-event counts, not real model usage, and would pollute the
    /// server-side per-model analytics with a fake model row.
    ///
    /// Also leaves out Claude's rows for the day Claude Code's cleanup is
    /// working through (`DailyUsageArchive.claudeCleanupReach`) and any earlier
    /// one: usually the scan's oldest day. Transcripts last active before
    /// `now − 720 hours` may be deleted by now, so the scan counts only part of
    /// that day, and the upload overwrites each (device, day, provider, model)
    /// row with what it is sent: the iPhone's copy of the day would drop.
    /// Every earlier upload of that day was made before cleanup could reach it.
    ///
    /// v1.56: whatever this leaves out, it leaves out a whole (day, provider),
    /// apart from the message bucket, which is not a model.
    /// `replace_daily_usage` relies on that: it makes this device's rows for
    /// each (day, provider) sent exactly the set sent, so a group sent in part
    /// would lose the models left out. A group left out whole is not touched.
    static func dailyUsageRowsToUpload(
        _ entries: [CostUsageScanResult.DailyEntry],
        now: Date
    ) -> [CostUsageScanResult.DailyEntry] {
        let cleanupReach = DailyUsageArchive.claudeCleanupReach(now: now)
        return entries.filter { entry in
            guard entry.model != ScanEntry.messageBucketModel else { return false }
            let partlyDeleted = DailyUsageArchive.providersThatDeleteOldLogs.contains(entry.provider)
                && entry.date <= cleanupReach
            return !partlyDeleted
        }
    }

    /// Push precise daily usage data from CostUsageScanner to Supabase.
    ///
    /// v1.10.5: previously excluded today's date to avoid "incomplete" data,
    /// but after the Mac App Store sandbox broke `LocalScanner` process
    /// enumeration, `sessions` became empty — and the iPhone/Watch/Android
    /// dashboards were sourcing "Usage Today" from sessions. Including today
    /// in the upsert (keyed on user_id + metric_date + provider + model) lets
    /// the server-side dashboard_summary read today's real cost from this
    /// table instead. Every refresh overwrites the row with the latest scan,
    /// so partial-day values auto-correct as the day progresses.
    ///
    /// v1.56: the rows go to `replace_daily_usage` (migrate_v0.84), which also
    /// deletes this device's rows of each (day, provider) sent whose model is
    /// not in the upload (for an unpaired Mac, migrate_v0.85: only a dated
    /// spelling of a model sent; see the comment below). A model renamed
    /// between versions of the app
    /// (`normalizeClaudeModel` drops a date suffix once the model has a price
    /// row) otherwise kept its old row next to the new one, and the iPhone
    /// counted the day's usage of it twice. While the server answers 404 for
    /// it (migration not applied yet, or rolled back), the same body goes to
    /// `upsert_daily_usage`, the RPC apps up to 1.55 call, and the new one is
    /// asked again after `replaceDailyUsageRetryInterval`.
    ///
    /// `now` places Claude Code's cleanup (`dailyUsageRowsToUpload`) and that
    /// retry; it is a seam for tests.
    ///
    /// v1.59 (59-01): returns what happened, which `DataRefreshManager` logs
    /// once per refresh (`UploadOutcome`). A 401 gets one token refresh and
    /// one retry (59-01a), as every read does (`rpc`, `restGet`).
    @discardableResult
    public func syncDailyUsage(
        _ scanResult: CostUsageScanResult,
        authorizationLease: APIAuthorizationLease,
        now: Date = Date()
    ) async -> UploadOutcome {
        await syncDailyUsage(
            scanResult,
            authorizationLease: authorizationLease,
            now: now,
            device: { self.dailyUsageDevice(userId: $0) }
        )
    }

    /// `syncDailyUsage(_:authorizationLease:now:)` with the device decided by
    /// `device` (given the signed-in user's id): a seam for tests, which
    /// cannot pair a helper.
    @discardableResult
    func syncDailyUsage(
        _ scanResult: CostUsageScanResult,
        authorizationLease: APIAuthorizationLease,
        now: Date,
        device resolveDevice: (String) -> DailyUsageDevice
    ) async -> UploadOutcome {
        do {
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
        } catch {
            apiLogger.info(
                "[syncDailyUsage] cancelled after authorization changed"
            )
            return .authorizationChanged
        }
        guard let userId else { return .authorizationChanged }
        guard !scanResult.entries.isEmpty else { return .scanEmpty }

        let completedEntries = Self.dailyUsageRowsToUpload(scanResult.entries, now: now)
        guard !completedEntries.isEmpty else { return .nothingToUpload }

        let metrics: [[String: Any]] = completedEntries.map { entry in
            [
                "metric_date": entry.date,
                "provider": entry.provider,
                "model": entry.model,
                "input_tokens": entry.inputTokens,
                "cached_tokens": entry.cachedTokens,
                "output_tokens": entry.outputTokens,
                "cost": entry.costUSD ?? 0.0,
            ]
        }

        // v0.3.1: send our paired device_id so the row lands under
        // (user_id, device_id, ...) and doesn't race-clobber rows from
        // a Win/Linux Tauri client running on the same account.
        //
        // 2026-05-08: switched `load()` → `loadIfMatches(authenticatedUserId:)`.
        // Background: when the user signs into a different Supabase account
        // while the app-group still holds a paired-helper config from the
        // previous account, the stale `deviceId` was being sent to the
        // server. The server's ownership check
        // (`devices.user_id == auth.uid()` for the supplied id) fails →
        // raises errcode 42501 → HTTP 403 → every syncDailyUsage upload
        // bounces and the iPhone sees stale cloud data forever. The
        // guarded loader returns nil on mismatch so we fall through to
        // the no-`p_device_id` path (server sentinel UUID; no ownership
        // check). Re-pairing the helper with the new account refreshes
        // the config to the matching pair.
        //
        // v1.56: a Mac paired with this account sends its device id even
        // while the helper's secret cannot be read (`.undetermined`). The
        // upload never sends the secret, and the server checks only that the
        // device is the caller's. Before, `loadIfMatches` said nothing then,
        // because it reads the secret too, so a paired Mac whose login
        // keychain was locked (it can be while the screen is, and
        // `refreshAll` keeps running) sent its whole window under the
        // unpaired stand-in as well, and `get_daily_usage` added that copy to
        // the paired one on the iPhone for good. Skipping the upload instead
        // would have stopped it for good on a Mac whose secret is really
        // gone, which looks the same (`HelperConfig.pairedDeviceId`).
        var body: [String: Any] = ["metrics": metrics]
        switch resolveDevice(userId) {
        case .paired(let deviceId), .undetermined(let deviceId):
            body["p_device_id"] = deviceId
        case .unpaired:
            break
        }
        // Both RPCs take the same two arguments.
        //
        // v1.56: without `p_device_id` the rows land under the nil UUID, which
        // every unpaired Mac on the account shares. There `replace_daily_usage`
        // (migrate_v0.85, the owner's "targeted cleanup only") deletes only a
        // `-YYYYMMDD` spelling of a model this upload sends for the same day
        // and provider, never another unpaired Mac's different model. A paired
        // device's rows are replaced whole (migrate_v0.84).
        let httpBody = try? JSONSerialization.data(withJSONObject: body)

        var refreshedToken = false
        if replaceDailyUsageUnavailableUntil.map({ now >= $0 }) ?? true {
            let post = await postDailyUsage(
                rpc: "\(supabaseURL)/rest/v1/rpc/replace_daily_usage",
                body: httpBody,
                authorizationLease: authorizationLease
            )
            guard case .answered(404, let refreshed) = post else {
                if case .answered(let status, _) = post {
                    if (200...299).contains(status) {
                        replaceDailyUsageUnavailableUntil = nil
                    } else {
                        apiLogger.warning("[syncDailyUsage] failed: HTTP \(status) from replace_daily_usage")
                    }
                }
                return post.outcome(rows: completedEntries.count)
            }
            refreshedToken = refreshed
            replaceDailyUsageUnavailableUntil = now.addingTimeInterval(
                Self.replaceDailyUsageRetryInterval
            )
            apiLogger.info(
                "[syncDailyUsage] replace_daily_usage unavailable (HTTP 404); sending to upsert_daily_usage"
            )
        }
        let post = await postDailyUsage(
            rpc: "\(supabaseURL)/rest/v1/rpc/upsert_daily_usage",
            body: httpBody,
            authorizationLease: authorizationLease
        )
        if case .answered(let status, _) = post, !(200...299).contains(status) {
            apiLogger.warning("[syncDailyUsage] failed: HTTP \(status) from upsert_daily_usage")
        }
        return post.outcome(rows: completedEntries.count, refreshedEarlier: refreshedToken)
    }

    /// How long `syncDailyUsage` sends to `upsert_daily_usage` after
    /// `replace_daily_usage` answered 404, before it asks again.
    static let replaceDailyUsageRetryInterval: TimeInterval = 60 * 60

    /// What one daily-usage POST came back with.
    private enum DailyUsagePost {
        /// The server answered `status`; `afterTokenRefresh` when that is the
        /// retry after a 401.
        case answered(status: Int, afterTokenRefresh: Bool)
        /// No answer to report as a status: the outcome says why.
        case notAnswered(UploadOutcome)

        /// `refreshedEarlier`: the token was refreshed by the POST before this
        /// one (the 404 fallback follows a `replace_daily_usage` retry).
        func outcome(rows: Int, refreshedEarlier: Bool = false) -> UploadOutcome {
            switch self {
            case .answered(let status, let afterTokenRefresh):
                if (200...299).contains(status) {
                    return .uploaded(
                        rows: rows,
                        status: status,
                        afterTokenRefresh: afterTokenRefresh || refreshedEarlier
                    )
                }
                if status == 401 { return .unauthorized(afterRetry: afterTokenRefresh) }
                return .rejected(status: status)
            case .notAnswered(let outcome):
                return outcome
            }
        }
    }

    /// One daily-usage POST.
    ///
    /// v1.59 (59-01a): a 401 refreshes the token and sends once more, the way
    /// `rpc` does. Up to 1.58 this POST was the one request of a refresh that
    /// did not, so a token that expired between the reads and the upload lost
    /// that refresh's rows (the next refresh's reads renewed it). A refresh
    /// token the server rejects is `.sessionExpired`: the caller signs out, as
    /// a read that finds it does.
    private func postDailyUsage(
        rpc: String,
        body: Data?,
        authorizationLease: APIAuthorizationLease
    ) async -> DailyUsagePost {
        guard let url = URL(string: rpc) else { return .notAnswered(.networkFailed) }
        // Built per attempt: the retry must carry the refreshed token.
        func request() -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
            if let token = accessToken {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = body
            return request
        }

        do {
            let (_, response) = try await dataWithRetry(
                for: request(),
                authorizationLease: authorizationLease
            )
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 401 else {
                return .answered(status: status, afterTokenRefresh: false)
            }

            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
            do {
                _ = try await refreshAccessToken()
            } catch let error as APIError where error == .tokenExpired {
                return .notAnswered(.sessionExpired)
            } catch is CancellationError {
                // 1.63 (A1): a refresh whose session was replaced while it was
                // out throws this now (it used to hand back the old session's
                // pair, and the lease check below said the account changed).
                // Still an account change when that is what happened.
                return .notAnswered(isAuthorizationLeaseCurrent(authorizationLease) ? .cancelled : .authorizationChanged)
            } catch {
                // No usable answer from the auth server (network, decoding):
                // there is no new token to retry with.
                apiLogger.warning("[syncDailyUsage] token refresh after a 401 failed: \(error.localizedDescription)")
                return .answered(status: 401, afterTokenRefresh: false)
            }
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)

            let (_, retried) = try await dataWithRetry(
                for: request(),
                authorizationLease: authorizationLease
            )
            return .answered(
                status: (retried as? HTTPURLResponse)?.statusCode ?? 0,
                afterTokenRefresh: true
            )
        } catch is AuthorizationLeaseError {
            return .notAnswered(.authorizationChanged)
        } catch is CancellationError {
            return .notAnswered(.cancelled)
        } catch let error as URLError where error.code == .cancelled {
            return .notAnswered(.cancelled)
        } catch {
            apiLogger.warning("[syncDailyUsage] error: \(error.localizedDescription)")
            return .notAnswered(UploadOutcome.networkOutcome(error) ?? .networkFailed)
        }
    }
    #endif

    // MARK: - Daily Usage Fetch (cross-platform — iOS/Android pull history from Supabase)

    /// Fetch daily usage data from Supabase (for iOS/Android display).
    public func fetchDailyUsage(days: Int = 30) async -> [DailyUsage] {
        await fetchDailyUsageRows(days: days) ?? []
    }

    /// `get_daily_usage`, telling a failed read from an account with no rows.
    ///
    /// Signed out, the account has no rows: `[]`. A request that fails (no
    /// network, an HTTP error, a body that is not rows) is `nil`, so a caller
    /// that keeps the rows on screen can keep the last good ones instead of
    /// showing an empty account until the next refresh. v1.57: the Mac's
    /// provider cards and Cost Summary read these rows (`AppState.dailyUsage`).
    public func fetchDailyUsageRows(days: Int = 30) async -> [DailyUsage]? {
        guard userId != nil else { return [] }
        guard let url = URL(string: "\(supabaseURL)/rest/v1/rpc/get_daily_usage") else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        if let token = accessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["days": days])

        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status) else { return nil }

            guard let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
            return Self.dailyUsageRows(from: items)
        } catch {
            return nil
        }
    }

    /// Decodes `get_daily_usage` rows, skipping any whose `metric_date` names
    /// no plausible Gregorian day.
    ///
    /// A Mac set to another calendar uploaded its rows dated in that
    /// calendar's numbering until day keys were pinned to Gregorian
    /// (0008-09-17 for 2026-09-17 under Japanese, 2569-09-17 under Buddhist).
    /// Those rows stay on the server until someone deletes them. They name no
    /// real day, and the Buddhist ones sort after every real day, so kept they
    /// would fill the heatmap archive and the pet ledger with keys nothing
    /// ever looks up.
    static func dailyUsageRows(from items: [[String: Any]]) -> [DailyUsage] {
        items.compactMap { item -> DailyUsage? in
            guard let date = item["metric_date"] as? String,
                  DayKey.isPlausible(date),
                  let provider = item["provider"] as? String,
                  let model = item["model"] as? String else { return nil }
            return DailyUsage(
                date: date,
                provider: provider,
                model: model,
                inputTokens: (item["input_tokens"] as? Int) ?? 0,
                cachedTokens: (item["cached_tokens"] as? Int) ?? 0,
                outputTokens: (item["output_tokens"] as? Int) ?? 0,
                cost: (item["cost"] as? Double) ?? 0
            )
        }
    }

    #if os(macOS)
    // MARK: - v1.56: the Codex history rebuild's cloud side

    /// Which device this Mac's daily usage rows are stored under, for the
    /// signed-in account.
    enum DailyUsageDevice: Equatable, Sendable {
        /// Paired with this account: the device id `syncDailyUsage` sends.
        case paired(String)
        /// Not paired with this account: the server's stand-in for an
        /// unpaired Mac (`unpairedDailyUsageDeviceId`), by sending no id.
        case unpaired
        /// The app group says this Mac is paired with this account as the
        /// device given, but the helper's secret cannot be read, so
        /// `HelperConfig.loadIfMatchesQuietly` says nothing. The login keychain
        /// is locked (it can be while the screen is, and `refreshAll` keeps
        /// running then), the secret is gone, macOS would have to ask, or
        /// (1.64) a keychain dialog is up; they are not told apart
        /// (`HelperConfig.pairedDeviceId`). `syncDailyUsage` sends this
        /// device id, as for `.paired`: the upload needs no secret. So does
        /// the rebuild's cloud part.
        case undetermined(String)
    }

    /// This Mac's `DailyUsageDevice` for `userId`, which also decides the
    /// device id `syncDailyUsage` sends (see the comment there): the paired
    /// device's when the app group's pairing record belongs to the signed-in
    /// account, whether or not the helper's secret can be read.
    ///
    /// 1.64 (SEN-1): quiet, because it runs on this actor: waiting for a
    /// keychain dialog here would stop every other request of the app.
    private func dailyUsageDevice(userId: String) -> DailyUsageDevice {
        Self.dailyUsageDevice(
            config: HelperConfig.loadIfMatchesQuietly(
                authenticatedUserId: userId,
                runtimeEnvironment: runtimeEnvironment
            ),
            pairedDeviceId: {
                HelperConfig.pairedDeviceId(
                    authenticatedUserId: userId,
                    runtimeEnvironment: runtimeEnvironment
                )
            })
    }

    /// The decision, from `HelperConfig.loadIfMatchesQuietly` (which needs the
    /// helper's secret from the keychain) and, only when that says nothing,
    /// `HelperConfig.pairedDeviceId` (the app group's record alone).
    static func dailyUsageDevice(config: HelperConfig?, pairedDeviceId: () -> String?) -> DailyUsageDevice {
        if let deviceId = config?.deviceId, !deviceId.isEmpty { return .paired(deviceId) }
        guard let recorded = pairedDeviceId(), !recorded.isEmpty else { return .unpaired }
        return .undetermined(recorded)
    }

    /// The device id `upsert_daily_usage` stores a row under when it is sent
    /// none (`migrate_v0.37_daily_usage_device_id.sql`).
    static let unpairedDailyUsageDeviceId = "00000000-0000-0000-0000-000000000000"

    /// One `upsert_daily_usage` call for `entries`, under `deviceId` (nil:
    /// the unpaired stand-in, by sending none).
    private func dailyUsageUpsertRequest(
        _ entries: [CostUsageScanResult.DailyEntry],
        deviceId: String?
    ) -> URLRequest? {
        // The rows first, then the URL: `ci_check_rpc_contract.py` reads the
        // quoted keys in the lines after an RPC's URL as that RPC's
        // parameters, and these are fields of each row, not parameters.
        let metrics: [[String: Any]] = entries.map { entry in
            [
                "metric_date": entry.date,
                "provider": entry.provider,
                "model": entry.model,
                "input_tokens": entry.inputTokens,
                "cached_tokens": entry.cachedTokens,
                "output_tokens": entry.outputTokens,
                "cost": entry.costUSD ?? 0.0,
            ]
        }
        guard let url = URL(string: "\(supabaseURL)/rest/v1/rpc/upsert_daily_usage") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        var body: [String: Any] = ["metrics": metrics]
        if let deviceId { body["p_device_id"] = deviceId }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// The signed-in account's side of the Codex history rebuild
    /// (`CodexHistoryRebuild`), or nil when `authorizationLease` is no longer
    /// current or nobody is signed in.
    ///
    /// The device id is decided here, once: the rows the rebuild reads as this
    /// Mac's and the rows it writes are then the same device's, even if this
    /// Mac is paired while the rebuild reads its logs. Both closures check the
    /// lease, so a sign-out or an account switch stops them.
    public func codexHistoryCloud(authorizationLease: APIAuthorizationLease) -> CodexHistoryCloud? {
        codexHistoryCloud(authorizationLease: authorizationLease, device: { self.dailyUsageDevice(userId: $0) })
    }

    /// `codexHistoryCloud(authorizationLease:)` with the device decided by
    /// `device` (given the signed-in user's id): a seam for tests, which
    /// cannot pair a helper.
    func codexHistoryCloud(
        authorizationLease: APIAuthorizationLease,
        device resolveDevice: (String) -> DailyUsageDevice
    ) -> CodexHistoryCloud? {
        guard (try? ensureAuthorizationLeaseIsCurrent(authorizationLease)) != nil,
              let userId else { return nil }
        let deviceId: String?
        switch resolveDevice(userId) {
        case .paired(let id), .undetermined(let id): deviceId = id
        case .unpaired: deviceId = nil
        }
        return CodexHistoryCloud(
            account: userId,
            isUnpairedStandIn: deviceId == nil,
            thisMacsCodexRows: { [weak self] days in
                await self?.codexDailyUsageRows(
                    days: days, deviceId: deviceId, authorizationLease: authorizationLease)
            },
            acceptsUploads: { [weak self] in
                await self?.dailyUsageUpsertBatch(
                    [], deviceId: deviceId, authorizationLease: authorizationLease) ?? false
            },
            upload: { [weak self] rows in
                await self?.upsertDailyUsageRows(
                    rows, deviceId: deviceId, authorizationLease: authorizationLease) ?? false
            })
    }

    /// This Mac's Codex rows (day and model) over the last `days` days, read
    /// from `get_daily_usage_by_device`; nil when they could not be read.
    /// `deviceId` nil is the unpaired stand-in.
    func codexDailyUsageRows(
        days: Int,
        deviceId: String?,
        authorizationLease: APIAuthorizationLease
    ) async -> [CodexHistoryCloud.Row]? {
        guard (try? ensureAuthorizationLeaseIsCurrent(authorizationLease)) != nil,
              userId != nil,
              let url = URL(string: "\(supabaseURL)/rest/v1/rpc/get_daily_usage_by_device") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["days": days])
        do {
            let (data, response) = try await dataWithRetry(
                for: request,
                authorizationLease: authorizationLease
            )
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status),
                  let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                apiLogger.warning("[codexHistoryRebuild] reading this Mac's rows failed: HTTP \(status)")
                return nil
            }
            return Self.codexRows(from: items, deviceId: deviceId ?? Self.unpairedDailyUsageDeviceId)
        } catch {
            apiLogger.warning("[codexHistoryRebuild] reading this Mac's rows: \(error.localizedDescription)")
            return nil
        }
    }

    /// The Codex rows of `get_daily_usage_by_device` stored under `deviceId`.
    /// A row whose date names no plausible Gregorian day is skipped, as in
    /// `dailyUsageRows(from:)`.
    static func codexRows(from items: [[String: Any]], deviceId: String) -> [CodexHistoryCloud.Row] {
        let device = deviceId.lowercased()
        return items.compactMap { item -> CodexHistoryCloud.Row? in
            guard (item["device_id"] as? String)?.lowercased() == device,
                  item["provider"] as? String == ProviderKind.codex.rawValue,
                  let date = item["metric_date"] as? String, DayKey.isPlausible(date),
                  let model = item["model"] as? String else { return nil }
            return CodexHistoryCloud.Row(date: date, model: model)
        }
    }

    /// The most rows one `upsert_daily_usage` call carries. A year of Codex
    /// history is a few hundred rows a model; the server upserts them one by
    /// one, so a call stays short.
    static let dailyUsageUpsertBatchSize = 200

    /// Upserts `rows` under `deviceId`, in batches; true when every batch was
    /// accepted. Unlike the routine `syncDailyUsage`, the caller needs to know:
    /// the rebuild is recorded as done only when it was.
    func upsertDailyUsageRows(
        _ rows: [CostUsageScanResult.DailyEntry],
        deviceId: String?,
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        let rows = rows.filter { $0.model != ScanEntry.messageBucketModel }
        var start = 0
        while start < rows.count {
            let batch = Array(rows[start..<min(start + Self.dailyUsageUpsertBatchSize, rows.count)])
            start += batch.count
            guard await dailyUsageUpsertBatch(
                batch, deviceId: deviceId, authorizationLease: authorizationLease) else { return false }
        }
        return true
    }

    /// One `upsert_daily_usage` call; true when the server accepted it. With
    /// no rows it writes nothing, and it is still refused for a device id
    /// that is not the caller's: the server checks the device before it looks
    /// at a row (`migrate_v0.37`). That is `CodexHistoryCloud.acceptsUploads`.
    func dailyUsageUpsertBatch(
        _ batch: [CostUsageScanResult.DailyEntry],
        deviceId: String?,
        authorizationLease: APIAuthorizationLease
    ) async -> Bool {
        guard (try? ensureAuthorizationLeaseIsCurrent(authorizationLease)) != nil,
              userId != nil,
              let request = dailyUsageUpsertRequest(batch, deviceId: deviceId) else { return false }
        do {
            let (_, response) = try await dataWithRetry(
                for: request,
                authorizationLease: authorizationLease
            )
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status) else {
                apiLogger.warning("[codexHistoryRebuild] upload failed: HTTP \(status)")
                return false
            }
            return true
        } catch {
            apiLogger.warning("[codexHistoryRebuild] upload: \(error.localizedDescription)")
            return false
        }
    }
    #endif

    // MARK: - Yield Score

    /// Fetch raw daily yield rows from Supabase (rollup table `yield_score_daily`).
    /// Caller aggregates with `YieldScoreAggregator.summarize` over the desired range.
    /// Returns an empty array on failure (network, auth, parse) — yield is non-essential.
    public func fetchYieldScoreDaily(days: Int = 90) async -> [YieldScoreRow] {
        guard let userId else { return [] }
        let safeUserId = Self.sanitizeParam(userId)
        let calendar = Calendar(identifier: .gregorian)
        guard let cutoff = calendar.date(byAdding: .day, value: -days, to: Date()) else { return [] }
        let cutoffStr = DayKey.string(from: cutoff, in: DayKey.utc)
        let path = "/rest/v1/yield_score_daily?user_id=eq.\(safeUserId)&day=gte.\(cutoffStr)&select=provider,day,weighted_commit_count,raw_commit_count,ambiguous_commit_count&order=day.desc"
        do {
            let rows: [YieldScoreRow] = try await restGet(path)
            return rows
        } catch {
            return []
        }
    }

    // MARK: - Health

    public func health() async throws -> Bool {
        // Use the auth health endpoint which doesn't require authentication
        guard let url = URL(string: "\(supabaseURL)/auth/v1/health") else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        let (_, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (200...299).contains(status)
    }

    // MARK: - Supabase REST Helpers

    private func restGet<Response: Decodable>(_ path: String, retried: Bool = false) async throws -> Response {
        guard let url = URL(string: supabaseURL + path) else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(&request)
        // 1.61: no second refresh when another request's refresh already
        // rotated this session's token while it was out (as
        // `sendAuthorizedAuthRequest` does): a renewal on the Watch asks the
        // iPhone, and each extra one could wake it. A different session
        // (a sign-in or sign-out meanwhile): no retry at all (1.63).
        let sentToken = accessToken
        let sentEpoch = sessionEpoch
        let (data, response) = try await dataWithRetry(for: request)
        let http = response as? HTTPURLResponse
        // Auto-retry on 401 with token refresh
        if http?.statusCode == 401, !retried {
            // 1.63 (A1): a request sent for a session that has since been
            // signed out of or replaced is not retried with the next one's.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            if accessToken == sentToken { _ = try await refreshAccessToken() }
            // And after that wait, right before the retry is built.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            return try await restGet(path, retried: true)
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        return try decode(Response.self, from: data)
    }

    @discardableResult
    private func restPatch<Body: Encodable>(_ path: String, body: Body, retried: Bool = false) async throws -> Data {
        guard let url = URL(string: supabaseURL + path) else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        applyHeaders(&request)
        request.httpBody = try encoder.encode(body)
        // 1.61: no second refresh when another request's refresh already
        // rotated this session's token while it was out (as
        // `sendAuthorizedAuthRequest` does): a renewal on the Watch asks the
        // iPhone, and each extra one could wake it. A different session
        // (a sign-in or sign-out meanwhile): no retry at all (1.63).
        let sentToken = accessToken
        let sentEpoch = sessionEpoch
        let (data, response) = try await dataWithRetry(for: request)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 401, !retried {
            // 1.63 (A1): a request sent for a session that has since been
            // signed out of or replaced is not retried with the next one's.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            if accessToken == sentToken { _ = try await refreshAccessToken() }
            // And after that wait, right before the retry is built.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            return try await restPatch(path, body: body, retried: true)
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func restPatch<Response: Decodable, Body: Encodable>(
        _ path: String,
        body: Body,
        responseType: Response.Type,
        retried: Bool = false
    ) async throws -> Response {
        let data = try await restPatch(path, body: body, retried: retried)
        return try decode(responseType, from: data)
    }

    /// POST to a PostgREST endpoint. `extraHeaders` lets callers attach
    /// per-request headers like `Prefer: resolution=merge-duplicates` for
    /// upsert. The default header set (`Content-Type`, `apikey`, `Authorization`)
    /// is applied first via `applyHeaders`, then `extraHeaders` overlay so
    /// callers can also override defaults if a future endpoint demands it.
    @discardableResult
    private func restPost<Body: Encodable>(
        _ path: String,
        body: Body,
        extraHeaders: [String: String] = [:],
        retried: Bool = false
    ) async throws -> Data {
        guard let url = URL(string: supabaseURL + path) else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try encoder.encode(body)
        // 1.61: no second refresh when another request's refresh already
        // rotated this session's token while it was out (as
        // `sendAuthorizedAuthRequest` does): a renewal on the Watch asks the
        // iPhone, and each extra one could wake it. A different session
        // (a sign-in or sign-out meanwhile): no retry at all (1.63).
        let sentToken = accessToken
        let sentEpoch = sessionEpoch
        let (data, response) = try await dataWithRetry(for: request)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 401, !retried {
            // 1.63 (A1): a request sent for a session that has since been
            // signed out of or replaced is not retried with the next one's.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            if accessToken == sentToken { _ = try await refreshAccessToken() }
            // And after that wait, right before the retry is built.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            return try await restPost(path, body: body, extraHeaders: extraHeaders, retried: true)
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func rpc<Response: Decodable>(_ function: String, retried: Bool = false) async throws -> Response {
        try await rpc(function, params: EmptyBody(), retried: retried)
    }

    /// RPC that returns raw Data (useful for jsonb-returning functions).
    private func rpcRaw(_ function: String, retried: Bool = false) async throws -> Data {
        guard let url = URL(string: "\(supabaseURL)/rest/v1/rpc/\(function)") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        request.httpBody = try encoder.encode(EmptyBody())
        // 1.61: no second refresh when another request's refresh already
        // rotated this session's token while it was out (as
        // `sendAuthorizedAuthRequest` does): a renewal on the Watch asks the
        // iPhone, and each extra one could wake it. A different session
        // (a sign-in or sign-out meanwhile): no retry at all (1.63).
        let sentToken = accessToken
        let sentEpoch = sessionEpoch
        let (data, response) = try await dataWithRetry(for: request)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 401, !retried {
            // 1.63 (A1): a request sent for a session that has since been
            // signed out of or replaced is not retried with the next one's.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            if accessToken == sentToken { _ = try await refreshAccessToken() }
            // And after that wait, right before the retry is built.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            return try await rpcRaw(function, retried: true)
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func rpc<Response: Decodable, Params: Encodable>(
        _ function: String,
        params: Params,
        retried: Bool = false
    ) async throws -> Response {
        try await rpc(
            function,
            params: params,
            requiredAuthorizationLease: nil,
            retried: retried
        )
    }

    private func rpc<Response: Decodable, Params: Encodable>(
        _ function: String,
        params: Params,
        authorizationLease: APIAuthorizationLease,
        retried: Bool = false
    ) async throws -> Response {
        try await rpc(
            function,
            params: params,
            requiredAuthorizationLease: authorizationLease,
            retried: retried
        )
    }

    private func rpc<Response: Decodable, Params: Encodable>(
        _ function: String,
        params: Params,
        requiredAuthorizationLease: APIAuthorizationLease?,
        retried: Bool
    ) async throws -> Response {
        try ensureAuthorizationLeaseIsCurrent(requiredAuthorizationLease)
        guard let url = URL(string: "\(supabaseURL)/rest/v1/rpc/\(function)") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request)
        request.httpBody = try encoder.encode(params)
        // 1.61: no second refresh when another request's refresh already
        // rotated this session's token while it was out (as
        // `sendAuthorizedAuthRequest` does): a renewal on the Watch asks the
        // iPhone, and each extra one could wake it. A different session
        // (a sign-in or sign-out meanwhile): no retry at all (1.63).
        let sentToken = accessToken
        let sentEpoch = sessionEpoch
        let (data, response) = try await dataWithRetry(
            for: request,
            authorizationLease: requiredAuthorizationLease
        )
        let http = response as? HTTPURLResponse
        if http?.statusCode == 401, !retried {
            try ensureAuthorizationLeaseIsCurrent(
                requiredAuthorizationLease
            )
            // 1.63 (A1): a request sent for a session that has since been
            // signed out of or replaced is not retried with the next one's.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            if accessToken == sentToken { _ = try await refreshAccessToken() }
            // And after that wait, right before the retry is built.
            if sessionEpoch != sentEpoch || isSessionFenced { throw CancellationError() }
            try ensureAuthorizationLeaseIsCurrent(
                requiredAuthorizationLease
            )
            return try await rpc(
                function,
                params: params,
                requiredAuthorizationLease: requiredAuthorizationLease,
                retried: true
            )
        }
        guard let httpOK = http, (200...299).contains(httpOK.statusCode) else {
            throw Self.httpFailure(status: http?.statusCode ?? 0, body: String(data: data, encoding: .utf8) ?? "")
        }
        return try decode(Response.self, from: data)
    }

    /// Execute a URLRequest with automatic retry on transient network errors.
    private func dataWithRetry(
        for request: URLRequest,
        maxRetries: Int = 2,
        authorizationLease: APIAuthorizationLease? = nil
    ) async throws -> (Data, URLResponse) {
        var lastError: Error?
        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            try ensureAuthorizationLeaseIsCurrent(authorizationLease)
            do {
                return try await session.data(for: request)
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
                lastError = error
                if attempt < maxRetries {
                    try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                    try ensureAuthorizationLeaseIsCurrent(
                        authorizationLease
                    )
                }
            }
        }
        throw lastError ?? APIError.invalidResponse
    }

    /// Every non-2xx Supabase response is thrown through here, so it reaches the
    /// log once and the screen never: `APIError.errorDescription` shows a
    /// localized `ServerErrorReason` instead.
    ///
    /// Only the status and the machine code are public. The body is `.private`:
    /// PostgREST echoes a rejected row back ("Failing row contains (…)"), and the
    /// provider-account callers promise "response details omitted" because those
    /// rows carry labels that are often email addresses.
    private static func httpFailure(status: Int, body: String) -> APIError {
        let code = ServerErrorReason.serverCode(in: body) ?? "none"
        apiLogger.warning(
            "Supabase HTTP \(status, privacy: .public) [\(code, privacy: .public)]: \(String(body.prefix(512)), privacy: .private)"
        )
        return .httpError(status: status, body: body)
    }

    private func applyHeaders(_ request: inout URLRequest) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(supabaseAnonKey, forHTTPHeaderField: "apikey")
        if let token = accessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}

extension ProviderUsage {
    /// 1.65: whether the legacy quota upload counts this row as a quota that
    /// reached the account. That is what the Mac's "Synced" badge and its
    /// "Nothing to upload" line read. A tier counts, and so do a quota and a
    /// balance. A plan alone does not: Claude sends quota and remaining nil,
    /// and no tier, when its usage call returned no window. Nor does 100 of
    /// 100 with no reset time and no tier, which nobody measured
    /// (`isPlaceholderQuota`).
    ///
    /// Usage figures do not count: this upload does not send them. Days of
    /// usage have their own upload, which records its own success.
    var hasMeasuredQuota: Bool {
        Self.isMeasuredQuota(
            quota: quota, remaining: remaining,
            resetTime: reset_time, hasTiers: !tiers.isEmpty
        )
    }

    /// 1.65: the one rule for both quota uploads, this row's and each
    /// account's in `APIClient.syncProviderAccountQuotas`, so the badge
    /// means the same with v2 on or off.
    static func isMeasuredQuota(quota: Int?, remaining: Int?, resetTime: String?, hasTiers: Bool) -> Bool {
        if hasTiers { return true }
        if quota == nil && remaining == nil { return false }
        return !(quota == 100 && remaining == 100 && resetTime == nil)
    }
}

public enum APIError: LocalizedError, Equatable {
    case invalidResponse
    case httpError(status: Int, body: String)
    case tokenExpired
    /// v1.50 W-A: a user-scoped request was attempted with no signed-in user.
    /// Raised by `requireUserID()` *before* any network call, so an
    /// unauthenticated local-mode Mac never reaches the wire. Distinct from
    /// `.tokenExpired`, which means we had a session and the server rejected it.
    case notAuthenticated

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return L10n.auth.errorInvalidResponse
        case .httpError(let status, let body):
            // Never the body: it is English server JSON in every language. The
            // payload stays on the case for code that parses it.
            return ServerErrorReason.classify(status: status, body: body).localizedText(status: status)
        case .tokenExpired:
            return L10n.auth.errorSessionExpired
        case .notAuthenticated:
            return L10n.auth.errorNotSignedIn
        }
    }
}
