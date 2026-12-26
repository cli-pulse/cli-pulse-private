import Foundation
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import UIKit
#endif

// MARK: - Auth Notification Names

public extension Notification.Name {
    /// Posted when the user successfully authenticates. UserInfo contains access_token, refresh_token, email, name.
    static let cliPulseDidAuthenticate = Notification.Name("cliPulseDidAuthenticate")
    /// Posted when the user signs out.
    static let cliPulseDidSignOut = Notification.Name("cliPulseDidSignOut")
    /// Posted by AppState after `refreshAll()` finishes. Listeners (e.g. the
    /// iOS WCSession bridge) can forward the freshly-loaded dashboard state to
    /// the paired Apple Watch. No userInfo — observers pull from AppState.
    static let cliPulseDidRefresh = Notification.Name("cliPulseDidRefresh")
    /// 1.61 (B1): posted after each successful token refresh (a rotation of
    /// the signed-in session), from the API client's actor. UserInfo:
    /// `access_token`, the new one. Never the refresh token. The iPhone
    /// forwards it to the paired Watch.
    static let cliPulseDidRotateAccessToken = Notification.Name("cliPulseDidRotateAccessToken")
}

public struct AuthSessionState {
    public let userId: String
    public let userName: String
    public let userEmail: String
    public let isPaired: Bool
}

public struct OTPFlowState {
    public let otpSent: Bool
    public let otpEmail: String
    public let lastError: String?
}

public enum RestoreSessionResult {
    case demoMode
    case restored(AuthSessionState)
    case unavailable
    /// The server refused the session: the tokens are deleted.
    case failed
    /// The session could not be checked (offline, a timeout, a 5xx, a failed
    /// profile read). The tokens are kept, and the restore is tried again.
    case deferred
    /// 1.61: the user signed in or out, or chose Demo or local mode, while the
    /// restore was out. Its answer is about a session the app has left: the
    /// restore wrote nothing itself, and the app ignores it. (A refresh on the
    /// way still wrote its rotation, unless a sign-out had fenced it: the
    /// Keychain session is then still a good one, and Demo or local mode keep
    /// it for later.)
    /// 1.65: or a sign-in was on its way to our server. Nothing is written then
    /// either, and the restore is tried again if that sign-in fails.
    case superseded
}

@MainActor
public final class AuthManager {
    nonisolated static let refreshTokenKeychainKey = "cli_pulse_refresh_token"

    private let api: APIClient
    private let persistTokens: (String, String?) -> Void

    public init(api: APIClient, persistTokens: @escaping (String, String?) -> Void) {
        self.api = api
        self.persistTokens = persistTokens
    }

    public func sendOTP(email: String) async throws -> String {
        try await api.sendOTP(email: email)
        return email
    }

    public func verifyOTP(email: String, code: String) async throws -> AuthSessionState {
        let response = try await api.verifyOTP(email: email, code: code)
        storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
        return authSessionState(from: response)
    }

    func signInWithApple(identityToken: String, nonce: String?, fullName: String?, email: String?) async throws -> AuthSessionState {
        let response = try await api.signInWithApple(identityToken: identityToken, nonce: nonce, fullName: fullName, email: email)
        storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
        return authSessionState(from: response)
    }

    func signInWithPassword(email: String, password: String) async throws -> AuthSessionState {
        let response = try await api.signInWithPassword(email: email, password: password)
        storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
        return authSessionState(from: response)
    }

    public func resetOTP() -> OTPFlowState {
        OTPFlowState(otpSent: false, otpEmail: "", lastError: nil)
    }

    /// `isCurrent` (1.61): whether the app still wants this answer, asked
    /// after every wait and right before each Keychain write. False once the
    /// user signed in or out, or chose Demo or local mode, while the restore
    /// was out (`AppState.sessionGeneration`): the answer is then about a
    /// session the app has left, and writing its tokens would bring back a
    /// session the user signed out of, or replace the one they signed in to.
    /// 1.65: false too while a sign-in is on its way (`AppState.isSignInOut`).
    public func restoreSession(
        isDemoMode: Bool,
        accessToken: String,
        refreshToken: String?,
        signOutFence: UInt64? = nil,
        isCurrent: () -> Bool = { true }
    ) async -> RestoreSessionResult {
        if isDemoMode {
            return .demoMode
        }

        guard !accessToken.isEmpty else {
            return .unavailable
        }

        // 1.60: never replace a session the client already holds — a refresh a
        // concurrent request completed is newer than this Keychain read, and
        // its predecessor's refresh token is already spent.
        let adoption = await api.adoptStoredSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            fenceAtStart: signOutFence
        )
        // 1.61: a session this restore installed and no longer answers for
        // goes back out of the client, unless a sign-in or sign-out has
        // already replaced or removed it (`takeSession` checks both): a client
        // holding a token the app is not signed in with would send it.
        func letGo() async -> RestoreSessionResult {
            if adoption.installed { _ = await api.takeSession(ifEpoch: adoption.epoch) }
            return .superseded
        }

        do {
            // `me()` refreshes an expired token (Supabase Auth's 403 `bad_jwt`)
            // and retries once. It throws if a sign-in or sign-out replaced
            // the session while it was out.
            let response = try await api.me()
            // 1.61: the answer counts only for the session it is about, still
            // held, with no sign-out since, and only if the app still wants it.
            guard isCurrent(), await api.holdsSession(epoch: adoption.epoch), isCurrent() else {
                return await letGo()
            }
            storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
            return .restored(authSessionState(from: response))
        } catch {
            // Up to 1.60.0 this deleted both tokens on ANY error: an expired
            // access token (which `me()` never refreshed), but also a launch
            // with no network yet, a timeout, a 5xx, a failed profile read.
            // Only the refresh endpoint refusing the session ends it now.
            //
            // Either way the client lets go of the session: the app is not
            // signed in until `me()` succeeds, and a client holding a token
            // while signed out would send it (local mode sends nothing). A
            // session installed while this restore was out (a sign-in) is not
            // this restore's to touch: `takeSession` leaves it alone, and so
            // does a sign-out's (1.61): its tokens are the sign-out's to delete.
            guard isCurrent() else { return await letGo() }
            guard adoption.installed else { return .deferred }
            guard
                let held = await api.takeSession(ifEpoch: adoption.epoch),
                isCurrent()
            else {
                return .superseded
            }
            // A refused refresh leaves no refresh token behind (the client
            // compare-and-clears it), so one that is still held is a newer
            // rotation that another request's refresh brought in. Keep it.
            guard Self.isSessionRefusal(error), held.refreshToken == nil else {
                // Kept where the next try reads it, as rotated on the way.
                if let access = held.accessToken, !access.isEmpty {
                    storeAuthTokens(access: access, refresh: held.refreshToken)
                }
                return .deferred
            }
            storeAuthTokens(access: "", refresh: nil)
            return .failed
        }
    }

    /// Whether a restore failure means the server refused the session, as
    /// opposed to the server not being reached or not answering. `me()` throws
    /// `tokenExpired` only when the refresh endpoint refused the refresh token
    /// (`APIClient.isDefinitiveRefreshRejection`) or there was none to send.
    nonisolated static func isSessionRefusal(_ error: Error) -> Bool {
        (error as? APIError) == .tokenExpired
    }

    /// Ends the session a sign-out leaves: on the server (this session only,
    /// 1.63) and in the Keychain.
    ///
    /// `fence` (1.63, A1): what `APIClient.fenceCurrentSession()` returned for
    /// this sign-out. `snapshot`: the session being left, its access and
    /// refresh token read together at the sign-out, before anything was
    /// deleted. (The Watch begins its revocation itself and finishes it here,
    /// `finishSignOut`.)
    public func signOut(fence: UInt64?, snapshot: RevocationSnapshot) async {
        let revocation = await api.beginRevocation(fence: fence, snapshot: snapshot)
        await finishSignOut(revocation)
    }

    /// 1.63 (A1): the rest of a sign-out whose revocation has begun
    /// (`APIClient.beginRevocation`): the revoke on the server, then the
    /// Keychain.
    public func finishSignOut(_ revocation: RevocationHandle) async {
        // Attempt server-side token revocation
        await api.revoke(revocation)
        // Only clear tokens if they haven't been replaced by a new sign-in.
        // 1.61: the session the client removed is the one signed out of, even
        // when a refresh rotated it (and wrote the new pair) after the app
        // read the snapshot.
        let removed = revocation.removedAccessToken
        let storedToken = AppState.loadStoredAccessToken()
        if storedToken == nil || storedToken?.isEmpty == true || storedToken == revocation.snapshotAccessToken
            || (removed != nil && storedToken == removed) {
            storeAuthTokens(access: "", refresh: nil)
        }
    }

    func deleteAccount() async throws {
        let deleted = try await api.deleteAccount()
        // 1.65: not the tokens of an account signed in while the delete was out.
        let storedToken = AppState.loadStoredAccessToken()
        if storedToken == nil || storedToken?.isEmpty == true || storedToken == deleted {
            storeAuthTokens(access: "", refresh: nil)
        }
    }

    func signInWithGoogle(idToken: String, name: String?, email: String?) async throws -> AuthSessionState {
        let response = try await api.signInWithGoogle(idToken: idToken, name: name, email: email)
        storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
        return authSessionState(from: response)
    }

    func exchangeOAuthCode(code: String, codeVerifier: String) async throws -> AuthSessionState {
        let response = try await api.exchangeOAuthCode(code: code, codeVerifier: codeVerifier)
        storeAuthTokens(access: response.access_token, refresh: response.refresh_token)
        return authSessionState(from: response)
    }

    func storeAuthTokens(access: String, refresh: String?) {
        persistTokens(access, refresh)
    }

    private func authSessionState(from response: AuthResponse) -> AuthSessionState {
        AuthSessionState(
            userId: response.user.id,
            userName: response.user.name,
            userEmail: response.user.email,
            isPaired: response.paired
        )
    }
}

extension AppState {
    public func sendOTP(email: String) async {
        isLoading = true
        lastError = nil
        do {
            otpEmail = try await authManager.sendOTP(email: email)
            otpSent = true
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    public func verifyOTP(code: String) async {
        guard !isBrowserSignInFinishing else { return }
        isLoading = true
        lastError = nil
        do {
            let session = try await emailSignIn { try await authManager.verifyOTP(email: otpEmail, code: code) }
            otpSent = false
            otpEmail = ""
            await completeAuthenticatedSignIn(session)
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    public func signInWithPassword(email: String, password: String) async {
        guard !isBrowserSignInFinishing else { return }
        isLoading = true
        lastError = nil
        do {
            let session = try await emailSignIn { try await authManager.signInWithPassword(email: email, password: password) }
            await completeAuthenticatedSignIn(session)
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    /// 1.65: the request of every sign-in the person asks for on the iPhone and
    /// the Mac (the Watch has `WatchAppState`). It goes before a session
    /// restore: while it is out, the kept session is neither asked about nor
    /// signed in to (`isSignInOut`). The caller applies what it returns at
    /// once, with no wait in between.
    private func requestSignIn(_ request: () async throws -> AuthSessionState) async throws -> AuthSessionState {
        signInsOut += 1
        defer { signInsOut -= 1 }
        return try await request()
    }

    /// How every function that set `isLoading` ends after an await: a sign-in
    /// may have started meanwhile (signed out, and signing in again), and the
    /// flag is then that sign-in's. Cleared, it would enable the buttons under
    /// that one, Try Demo among them. A sign-out ends everything and clears it
    /// itself (`applySignedOutState`).
    private func loadingEnded() {
        if signInsOut == 0 { isLoading = false }
    }

    /// 1.65: an email code or a password on its way to the server. On the Mac
    /// a browser or Apple sign-in that is open meanwhile is taken back first,
    /// so that only one of them can sign in (`MacSignInFlow.emailSignInBegan`).
    private func emailSignIn(_ request: () async throws -> AuthSessionState) async throws -> AuthSessionState {
        #if os(macOS)
        macSignIn.emailSignInBegan()
        defer { macSignIn.emailSignInEnded() }
        #endif
        return try await requestSignIn(request)
    }

    /// 1.65: our server is being asked to sign the person in. On the Mac from
    /// the moment the browser's code or Apple's token is here, which is a turn
    /// of the main thread before the request.
    ///
    /// Without this a deferred restore that came back meanwhile signed in to the
    /// kept account: the Mac's sign-in window announced that one, a failure of
    /// the real sign-in went unsaid, and its success replaced the account, also
    /// after a sign-out of it. Demo is not entered meanwhile either
    /// (`enterDemoMode`).
    var isSignInOut: Bool { signInsOut > 0 || isBrowserSignInFinishing }

    /// 1.65: a sign-in is on its way to our server. The iPhone's Try Demo is off
    /// meanwhile, also when `isLoading` was cleared under it. It rises together
    /// with `isLoading`, and ends with a published change (the account, or what
    /// failed), so a view that reads it is drawn again.
    public var isSignInOnItsWay: Bool { isSignInOut }

    /// Our server is already answering a browser or Apple sign-in, which cannot
    /// be taken back: an email code or a password is not sent beside it. The
    /// sign-in window says "Signing in…" meanwhile.
    private var isBrowserSignInFinishing: Bool {
        #if os(macOS)
        return macSignIn.isFinishing
        #else
        return false
        #endif
    }

    public func resetOTP() {
        let state = authManager.resetOTP()
        otpSent = state.otpSent
        otpEmail = state.otpEmail
        lastError = state.lastError
    }

    public func signInWithApple(identityToken: String, nonce: String? = nil, fullName: String?, email: String?) async {
        isLoading = true
        lastError = nil
        do {
            let session = try await requestSignIn {
                try await authManager.signInWithApple(
                    identityToken: identityToken,
                    nonce: nonce,
                    fullName: fullName,
                    email: email
                )
            }
            await completeAuthenticatedSignIn(session)
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    /// Sign in with a Google ID token (from Google Sign-In SDK or Credential Manager).
    public func signInWithGoogle(idToken: String, name: String?, email: String?) async {
        isLoading = true
        lastError = nil
        do {
            let session = try await requestSignIn {
                try await authManager.signInWithGoogle(idToken: idToken, name: name, email: email)
            }
            await completeAuthenticatedSignIn(session)
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    /// Exchange an OAuth authorization code (from GitHub ASWebAuthenticationSession) for a session.
    public func exchangeOAuthCode(code: String, codeVerifier: String) async {
        isLoading = true
        lastError = nil
        do {
            let authState = try await requestSignIn {
                try await authManager.exchangeOAuthCode(code: code, codeVerifier: codeVerifier)
            }
            await completeAuthenticatedSignIn(authState)
        } catch {
            lastError = error.localizedDescription
        }
        loadingEnded()
    }

    /// Single ordered post-authentication setup helper. All active
    /// sign-in paths (verifyOTP, signInWithPassword, signInWithApple,
    /// signInWithGoogle, exchangeOAuthCode) plus the cold-launch
    /// `restoreSession()` route through here so the order
    ///   applyAuthenticatedState → updateCurrentEntitlements →
    ///   migrateProviderLimitsIfNeeded → startRefreshLoop → refreshAll
    /// is enforced exactly once per flow.
    ///
    /// **Why the explicit `await` on `updateCurrentEntitlements`:**
    /// `SubscriptionManager.shared` is a singleton. Its `init` schedules
    /// `Task { await updateCurrentEntitlements() }` the first time it's
    /// touched, which can race the app's `apiClient` wiring done in
    /// `AppState.init`. If the first tick fires before `apiClient` is
    /// assigned, both the JWS-validation path and the server-tier
    /// fallback bail out without an authoritative answer. Pre-this fix
    /// every active sign-in path skipped this `await` (only
    /// `restoreSession` had it), so `refreshAll()` evaluated
    /// `tierLimitWarning(...)` against the stale default `.free` →
    /// Pro-entitled accounts saw "Over CLI Pulse free plan limits" on
    /// every active login. Routing every flow through this helper
    /// closes the race in one place.
    ///
    /// Also: `migrateProviderLimitsIfNeeded()` runs AFTER the
    /// entitlement refresh because the migration's gate compares
    /// `activeProviderCount` against `subscriptionManager.maxProviders`
    /// — running it on a stale `.free` would prune the user's
    /// providers prematurely.
    @MainActor
    private func completeAuthenticatedSignIn(_ session: AuthSessionState) async {
        #if os(macOS)
        // 1.65: the first-run wizard leaves the screen on a sign-in, and its
        // last page, which records that it is done, is never reached. Before
        // the state below is applied, which saves the provider list and with it
        // makes this Mac look used.
        AgentSetupStateStore(defaults: setupDefaults).finishFirstRunWizardAtSignIn()
        #endif
        applyAuthenticatedState(session)
        // 1.65: the session this has just begun. A sign-out, Demo, local mode or
        // another sign-in while the check below is out ends it, and nothing
        // after the check is for a session that has ended: no refresh loop, no
        // refresh (which the iPhone hands its Watch), no version report.
        let generation = sessionGeneration
        // Tier resolution must complete BEFORE the refresh loop kicks
        // off any tierLimitWarning evaluation. Do not start the loop
        // first — its first tick can race the await below.
        await subscriptionManager.updateCurrentEntitlements()
        guard sessionGeneration == generation else { return }
        migrateProviderLimitsIfNeeded()
        startRefreshLoop()
        await refreshAll()
        #if os(macOS)
        // v1.44 observability (migrate_v0.70): report this app's version for
        // the paired device. Hooked HERE, not on the launch block, because
        // `userId` is only populated by `applyAuthenticatedState` above — a
        // launch-time call races session restore, reads an empty userId, and
        // the cross-account guard then correctly refuses, so it would never
        // report at all. This is the documented single home for post-auth
        // ordering, and it covers both fresh sign-in and session restore.
        //
        // DETACHED, not awaited: the RPC has a 30s timeout, and awaiting it
        // here would let a network stall hold sign-in / session restore in a
        // loading state for a purely diagnostic write (codex review).
        Task { [weak self] in await self?.reportAppVersionIfNeeded() }
        #endif
    }

    /// Build an OAuth URL for a given provider (PKCE flow).
    /// Returns (url, codeVerifier).
    ///
    /// CSRF protection comes from the PKCE `code_verifier` — only the client
    /// that generated the verifier can complete the token exchange. The
    /// `state` query param was removed in the iter8 hotfix because it
    /// conflicted with Supabase's server-side PKCE flow_state management.
    /// See `APIClient.oauthAuthorizeURL` for the full rationale.
    public func oauthURL(provider: String) async -> (URL, String)? {
        let redirectTo = "clipulse://auth/callback"
        return await api.oauthAuthorizeURL(provider: provider, redirectTo: redirectTo)
    }

    // MARK: - Identity Linking

    /// Refresh the list of identities linked to the current user.
    public func refreshLinkedIdentities() async {
        guard isAuthenticated, !isDemoMode else {
            linkedIdentities = []
            return
        }
        linkedIdentitiesRead += 1
        let read = linkedIdentitiesRead
        let owner = userId
        do {
            let identities = try await api.userIdentities()
            guard isAuthenticated, userId == owner, read == linkedIdentitiesRead else { return }
            linkedIdentities = identities
        } catch {
            guard isAuthenticated, userId == owner, read == linkedIdentitiesRead else { return }
            // Non-fatal — just log; UI will show empty list
            linkIdentityError = error.localizedDescription
        }
    }

    /// 1.65: the setup card's read of the same list. Once per account, and
    /// silent: the card has an answer without it (`MacSignInGuide`), and an
    /// error here would stand in Settings › Linked Accounts, which the person
    /// has not opened.
    ///
    /// Silent except for a refused session, which ends here as it does in
    /// `refreshSessionForWatch`: the client has dropped its tokens by then, so
    /// the app would look signed in and every later refresh, "Check Sync
    /// Status" included, would stop silently at the lease.
    public func loadLinkedIdentitiesIfNeeded() async {
        guard isAuthenticated, !isDemoMode, linkedIdentities.isEmpty else { return }
        let owner = userId
        let read = linkedIdentitiesRead
        guard let lease = await api.authorizationLease(expectedUserID: owner) else { return }
        do {
            let identities = try await api.userIdentities()
            // Another account may have signed in meanwhile, or Settings have
            // read a newer list, or asked for one.
            guard isAuthenticated, userId == owner, linkedIdentities.isEmpty,
                  read == linkedIdentitiesRead else { return }
            linkedIdentities = identities
        } catch let error as APIError where error == .tokenExpired {
            if isAuthenticated, await api.consumeTokenExpiry(for: lease) {
                refreshCallbacks().handleTokenExpired(error.localizedDescription)
            }
        } catch {}
    }

    /// Build a link-identity OAuth authorization URL (PKCE) for Google/GitHub.
    /// Returns (url, codeVerifier). Caller opens in ASWebAuthenticationSession,
    /// then calls `completeLinkIdentity(code:codeVerifier:)`. The `code_verifier`
    /// alone provides CSRF protection — see `APIClient.linkIdentityAuthorizeURL`
    /// for the iter8 rationale on dropping client-side `state`.
    public func linkIdentityURL(provider: String) async -> (URL, String)? {
        do {
            let redirectTo = "clipulse://auth/callback"
            return try await api.linkIdentityAuthorizeURL(provider: provider, redirectTo: redirectTo)
        } catch {
            linkIdentityError = error.localizedDescription
            return nil
        }
    }

    /// Complete a link-identity flow by exchanging the returned PKCE code.
    public func completeLinkIdentity(code: String, codeVerifier: String) async {
        isLinkingIdentity = true
        linkIdentityError = nil
        do {
            try await api.exchangeOAuthCodeForLink(code: code, codeVerifier: codeVerifier)
            await refreshLinkedIdentities()
        } catch {
            linkIdentityError = error.localizedDescription
        }
        isLinkingIdentity = false
    }

    /// Link an Apple identity using an Apple identity token.
    public func linkAppleIdentity(identityToken: String, nonce: String?) async {
        isLinkingIdentity = true
        linkIdentityError = nil
        do {
            try await api.linkAppleIdentity(identityToken: identityToken, nonce: nonce)
            await refreshLinkedIdentities()
        } catch {
            linkIdentityError = error.localizedDescription
        }
        isLinkingIdentity = false
    }

    /// Unlink an identity. Supabase refuses to unlink the only remaining identity.
    public func unlinkIdentity(_ identity: UserIdentity) async {
        isLinkingIdentity = true
        linkIdentityError = nil
        do {
            try await api.unlinkIdentity(identityId: identity.id)
            await refreshLinkedIdentities()
        } catch {
            linkIdentityError = error.localizedDescription
        }
        isLinkingIdentity = false
    }

    public func generatePairingCode() async {
        isLoading = true
        pairingError = nil
        do {
            pairingInfo = try await api.pairingCode()
        } catch {
            pairingError = error.localizedDescription
        }
        loadingEnded()
    }

    public func checkPairingStatus() async {
        isLoading = true
        pairingError = nil
        do {
            let response = try await api.me()
            #if os(macOS)
            selectedTab = Self.tabAfterPairingCheck(
                wasPaired: isPaired, isPaired: response.paired, current: selectedTab)
            #endif
            isPaired = response.paired
            if isPaired {
                pairingInfo = nil
                startRefreshLoop()
                await refreshAll()
                #if os(macOS)
                // v1.44 observability (migrate_v0.70): a device that just
                // paired has a brand-new row whose `app_version` is null.
                // Both pairing paths converge here, so reporting from this
                // point means a first-time pair / re-pair populates it now
                // instead of waiting for the next authenticated launch
                // (codex review). Detached + self-gating: never delays the
                // pairing UI, and a no-op if this pair was already reported.
                Task { [weak self] in await self?.reportAppVersionIfNeeded() }
                #endif
            } else {
                pairingError = L10n.onboarding.helperNotConnectedYet
            }
        } catch is CancellationError {
            // 1.61: a sign-in or sign-out replaced the session while it was out.
        } catch {
            pairingError = error.localizedDescription
        }
        loadingEnded()
    }

    /// 1.65 (A3): the pairing that has just succeeded ends on the Overview,
    /// where the figures are, and at the top what is still missing for them. Up
    /// to 1.64 it left the person in Settings, whose pairing section had gone.
    static func tabAfterPairingCheck(wasPaired: Bool, isPaired: Bool, current: Tab) -> Tab {
        !wasPaired && isPaired ? .overview : current
    }

    /// After "Set Up Background Helper" failed: drop a code the server will
    /// never accept (`HelperAPIError.spendsPairingCode`), so Settings goes back
    /// to "Set Up Cloud Sync" — which asks for a new one — with the reason
    /// beside it. Returns false, and keeps the code, for any other failure.
    ///
    /// `pairingInfo` outlives the popover. A code left open for more than ten
    /// minutes, then tried, was refused on every later click ("expired", then
    /// "invalid"), and nothing on that screen replaced it: on a Mac repaired
    /// while its account is paired, "Check Sync Status" is not shown, and where
    /// it is, it keeps the code.
    @discardableResult
    public func discardPairingCodeIfSpent(_ error: Error) -> Bool {
        guard let apiError = error as? HelperAPIError, apiError.spendsPairingCode else {
            return false
        }
        pairingInfo = nil
        pairingError = apiError.localizedDescription
        return true
    }

    /// Re-read whether this Mac has to be paired although the account is (see
    /// `ThisMacPairing`). Two app-group reads, only when the answer depends on
    /// them, and never the Keychain (`HelperConfig.pairedDeviceId`). Called when
    /// Settings appears, after every refresh (the helper's sync posts one), on
    /// sign-in, and right after this Mac pairs.
    public func refreshThisMacPairing() {
        #if os(macOS)
        refreshThisMacPairing(
            helperConfig: HelperConfig.livePersistence(runtimeEnvironment: runtimeEnvironment),
            readHelperStatus: HelperIPC.readStatus
        )
        #endif
    }

    #if os(macOS)
    /// The reads are passed in so a test can run the production runtime's path
    /// without this Mac's app group, and fail if it ever reads the Keychain.
    internal func refreshThisMacPairing(
        helperConfig: HelperConfig.PersistenceAccess,
        readHelperStatus: () -> HelperIPC.Status?
    ) {
        let canPairThisMac = runtimeEnvironment.capabilities.allowsHelperRegistration
            && !isDemoMode
        let needsReads = isAuthenticated && isPaired && canPairThisMac
        let pairedDeviceId = needsReads
            ? HelperConfig.pairedDeviceId(
                authenticatedUserId: userId,
                runtimeEnvironment: runtimeEnvironment,
                persistence: helperConfig
            )
            : nil
        // 1.61 (B5): which of the account's devices this Mac is.
        thisMacPairedDeviceId = pairedDeviceId
        let next = ThisMacPairing.state(
            isAuthenticated: isAuthenticated,
            isPaired: isPaired,
            canPairThisMac: canPairThisMac,
            pairedDeviceId: pairedDeviceId,
            helperStatus: needsReads ? readHelperStatus() : nil
        )
        if authState.thisMacPairing != next {
            authState.thisMacPairing = next
        }
    }

    /// 1.61 (B5): this Mac as "Hide personal information" numbers it: the host
    /// name its own rows carry, and its id in the account's list (from the
    /// last `refreshThisMacPairing`; on the local route, its own row's).
    /// Demo shows no rows of this Mac's.
    func refreshThisMacDevice(hostName: String) {
        let id = thisMacPairedDeviceId ?? (refreshRoute == .localOnly ? "local" : nil)
        let next = isDemoMode ? nil : DeviceNameNumbers.ThisDevice(name: hostName, id: id)
        if thisMacDevice != next { thisMacDevice = next }
    }
    #endif

    public func signOut() {
        signOut(onItsOwn: false)
    }

    /// - Parameter onItsOwn: 1.64 (SEN-1): the server refused the session in a
    ///   refresh; nobody clicked. This runs on the main thread, so its keychain
    ///   calls are quiet then. With a keychain dialog up, the stored pair is
    ///   only held as deleted (`SessionTokenStore`), and goes when that has
    ///   ended, or with the next sign-in. Should the app end before that, the
    ///   next launch finds the pair, and the server refuses it again.
    func signOut(onItsOwn: Bool) {
        // 1.61: before anything else, and before this reaches the API client:
        // a refresh already out (a session restore's, say) may land first, and
        // must neither keep nor write the tokens of the session being left.
        // 1.63 (A1): the fence value names this sign-out, and the session
        // being left is read now, access and refresh token as one pair, for
        // the revoke to use if the client no longer holds that session when
        // the sign-out's work reaches it (a sign-in may have landed first).
        let fence = api.fenceCurrentSession()
        let snapshot = SessionTokenStore.shared.revocationSnapshot(quiet: onItsOwn)
        // 1.63 (A1): and the stored pair goes now, not when the revoke is
        // done: until then a restore (the unlock's, or the one a Watch's
        // question starts) could read it and sign back in. A refresh can no
        // longer write after the fence (`APIClient` writes under its lock);
        // `finishSignOut` still clears what the client held, as before.
        if onItsOwn {
            SessionTokenStore.shared.persist(.init(access: "", refresh: nil), quietly: true)
        } else {
            Self.persistAuthTokens(access: "", refresh: nil)
        }
        stopRefreshLoop()
        dataRefreshManager.cancelInFlightRefresh()
        // Best-effort: drop the user's APNs token from app_push_tokens so
        // their pending requests stop pushing to this device after logout.
        // Server-side ON CONFLICT(token) on the next user's
        // register_app_push_token would transfer ownership anyway, but
        // that only protects same-device-different-user; explicit unregister
        // also handles "user logs out and never logs back in".
        // No-op when registeredPushToken is nil; never blocks logout
        // because the implementation just spawns a Task and swallows errors.
        unregisterPushTokenOnLogout()
        let currentUserID = userId
        Task { await authManager.signOut(fence: fence, snapshot: snapshot) }
        // Clear local state immediately — don't block on network
        // v1.58: Demo's Mac scan is Demo's (`DemoDataProvider.macScan`), not
        // this Mac's; the next local scan replaces it, but until one runs
        // nothing may show its projects.
        if isDemoMode { costUsageScanResult = nil }
        isDemoMode = false
        applySignedOutState()
        // Notify iOS companion to forward logout to watch
        NotificationCenter.default.post(
            name: .cliPulseDidSignOut,
            object: nil,
            userInfo: ["user_id": currentUserID]
        )
    }

    /// Delete the user's account. Returns `true` on confirmed server-side
    /// success, `false` if the API call failed. On failure, the caller
    /// MUST inspect `lastError` and surface it — the previous version of
    /// this method silently swallowed errors and called `signOut()` even
    /// in the catch branch, which made the user think the delete worked
    /// when it hadn't (iter10 user feedback: "delete account 无效").
    ///
    /// iter11 hotfix (2026-04-29): split the failure handling into two
    /// branches via `DeleteAccountFailure.classify`:
    ///   - `.sessionExpired`: the eager pre-RPC refresh failed (or any
    ///     downstream call surfaced `tokenExpired`). The APIClient has
    ///     already nil'd its in-memory tokens at this point, so the UI
    ///     state ("you're signed in") no longer matches the API state
    ///     ("you have no tokens"). We reconcile by signing out, then
    ///     stash a clear "Session expired during account deletion"
    ///     message into `lastError` *after* `signOut` clears it — so
    ///     the login screen explains what happened.
    ///   - `.other`: the server actively refused the delete (HTTP 4xx,
    ///     RLS violation, FK conflict, network failure). Session is
    ///     intact (or recoverable on next refresh). Show the error in
    ///     place; user can retry without re-authenticating.
    @discardableResult
    public func deleteAccount() async -> Bool {
        isLoading = true
        lastError = nil
        // 1.65: the account being deleted. Signed out of it while the delete is
        // out, and maybe into another, the person has left it already: what
        // follows is not done to the next session (`loadingEnded`).
        let generation = sessionGeneration
        do {
            try await authManager.deleteAccount()
            guard sessionGeneration == generation else {
                loadingEnded()
                return true
            }
            // Server confirmed deletion. Now safe to clear local state.
            isLoading = false
            signOut()
            return true
        } catch {
            switch DeleteAccountFailure.classify(error) {
            case .sessionExpired where sessionGeneration != generation:
                loadingEnded()
                return false
            case .sessionExpired:
                // Refresh failed → APIClient tokens already nil. Reconcile
                // UI: sign out (clears in-memory state) and then re-set
                // `lastError` so the login screen surfaces the reason.
                isLoading = false
                signOut()
                lastError = L10n.account.deleteSessionExpired
                return false
            case .cancelled:
                // 1.63 (A1): a sign-out or a new sign-in overtook the
                // up-front refresh. Nothing was deleted; nothing to show.
                loadingEnded()
                return false
            case .other(let message):
                // Server side did NOT confirm. Surface the error and keep
                // the session intact so the user can retry without first
                // having to sign in again. (Pre-iter10 this still fell
                // through to a local signOut, which was misleading: the
                // account row was intact server-side but the user was
                // signed out.)
                lastError = message
                loadingEnded()
                return false
            }
        }
    }

    /// iter17 (2026-04-29): user-driven entry into unauthenticated
    /// local mode (macOS only). Triggered by the "Use local mode"
    /// button in `SettingsTab.loginSection`.
    ///
    /// What it does:
    ///   1. `isLocalMode = true` — flips `MenuBarView`'s routing so the
    ///      popover renders the connected shell (tabs + footer +
    ///      resize) instead of the signed-out SettingsTab + basic
    ///      footer. Also drives `RefreshRouter.decide` to pick
    ///      `.localOnly` so collector results actually get applied.
    ///   2. `serverOnline = true` — suppresses the "Server offline"
    ///      banner; we're not even trying to talk to Supabase.
    ///   3. `selectedTab = .overview` — landing tab for the local-
    ///      mode user. Local-mode-ready empty state explains what to
    ///      do next.
    ///   4. Apply the runtime strategy: production starts the live refresh
    ///      loop, safe QA renders in-memory demo data, and quarantine starts
    ///      neither.
    ///
    /// On non-macOS targets this is a no-op (Watch / iOS have no
    /// local collectors). The L10n strings still exist on those
    /// targets to keep the shared localization bundle honest, but
    /// the call sites are macOS-gated in SettingsTab.
    #if os(macOS)
    public func continueWithoutAccount(
        defaults: UserDefaults = .standard,
        startRefreshing: Bool = true
    ) {
        // v1.44 W1 step 5: remember the choice. `isLocalMode` is a plain
        // `@Published` with no backing store, so before this the mode
        // survived exactly one launch: on the next cold start
        // `restoreSession()` finds no token, takes `.unavailable`, and
        // (pre-W1) set `selectedTab = .settings` — while the wizard stays
        // suppressed by `cli_pulse_onboarding_completed`. A user who chose
        // local mode therefore got a working app once and a signed-out
        // shell every launch after. See `resolveColdLaunchLanding`.
        defaults.set(true, forKey: Self.localModeEnabledKey)
        // 1.61: local mode is a choice of its own; a restore still out is not.
        beginSessionGeneration()
        isLocalMode = true
        // The helper may now read for the app after a yes, and uploads nothing.
        recordAccountForHelper()
        serverOnline = true
        selectedTab = .overview
        switch RuntimeExperiencePolicy.localModeStrategy(
            for: runtimeEnvironment
        ) {
        case .liveCollection:
            // Spin up the same refresh loop the authenticated path uses,
            // so collector data refreshes on the same cadence. Focused tests
            // disable this branch to avoid leaking an unstructured live
            // collector task into the next test case.
            if startRefreshing {
                startRefreshLoop()
                Task { await refreshAll() }
            }
        case .inMemoryDemo:
            enterDemoMode()
        case .disabled:
            break
        }
    }
    #endif

    /// v1.44 W1: persisted marker for "the user chose to use CLI Pulse
    /// without an account". Read on cold launch by `resolveColdLaunchLanding`.
    public static let localModeEnabledKey = "cli_pulse_local_mode_enabled"

    /// Where a cold launch lands when no session could be restored.
    public enum ColdLaunchLanding: Equatable {
        /// Re-enter local mode: the user previously opted out of an account.
        case localMode
        /// Show the Sign-In form (fresh install, or a prior explicit sign-out).
        case signIn
    }

    /// Pure decision for the `.unavailable` restore branch, extracted so it is
    /// reachable from CLIPulseCore's tests — `AppState.restoreSession()` itself
    /// needs Keychain and a live refresh loop.
    ///
    /// Deliberately keyed on the local-mode marker alone and NOT on
    /// `cli_pulse_onboarding_completed`: that flag is also set by users who
    /// completed the wizard by signing in and later signed out, and those users
    /// want the Sign-In form, not a silent drop into local mode.
    public static func resolveColdLaunchLanding(
        localModePreviouslyChosen: Bool
    ) -> ColdLaunchLanding {
        localModePreviouslyChosen ? .localMode : .signIn
    }

    /// Applies a cold-launch landing decision.
    ///
    /// Split out from `restoreSession()` so the decision-to-effect wiring is
    /// reachable from tests. `resolveColdLaunchLanding` alone is a Bool→enum
    /// relabel: pinning it proves nothing about whether anything acts on the
    /// answer, and deleting the call site would leave the whole suite green
    /// while silently restoring the bug this release exists to fix.
    /// `AppState.restoreSession()` itself cannot be called from a test — it
    /// reads live Keychain tokens and starts a real refresh loop (see the
    /// standing note in `SignedOutLandingTests`).
    #if os(macOS)
    func applyColdLaunchLanding(
        _ landing: ColdLaunchLanding,
        startRefreshing: Bool = true
    ) {
        switch landing {
        case .localMode:
            // 1.67: a click on a notification can launch the app, and may have
            // chosen its tab before the restore got here.
            let chosen = selectedTab
            continueWithoutAccount(
                startRefreshing: startRefreshing
            )
            if chosen != .settings { selectedTab = chosen }
        case .signIn:
            selectedTab = .settings
            // No session to restore and no local mode: signed out, whatever
            // the helper's pairing says. Also where a Mac signed out before
            // 1.55, when nothing told the helper, gets this said once.
            recordAccountForHelper()
        }
    }
    #endif

    public func restoreSession() async {
        launchRestorePending = false
        defer { pushWaitsForRestore = false }
        // 1.63 (A1): not while a sign-out is still revoking its session: the
        // session it would find is the one being left.
        guard !api.hasPendingSignOut else { return }
        // 1.65: nor while a sign-in is on its way: that one goes first.
        guard !isSignInOut else { return postponeSessionRestore() }
        sessionRestoresInFlight += 1
        defer { sessionRestoresInFlight -= 1 }
        #if os(iOS)
        // 1.61: a restore that refreshes must also write the new tokens.
        let backgroundTime = BackgroundTime("Session restore")
        defer { backgroundTime.end() }
        #endif
        // 1.61 (B3): when this try went out, for the spacing of the next.
        deferredSessionRestoreLastStartedAt = deferredSessionRestoreClock()
        // 1.61: both tokens read once, together. A locked Keychain is not an
        // empty one: deferred until it can be read
        // (`protectedDataDidBecomeAvailable`), instead of the "never signed in"
        // landing that kept the app signed out until it was killed. And a lock
        // between two reads must not hand the restore a token without its
        // refresh token, which reads as a refused session and signs out.
        let accessRead = storedTokenRead
        let refreshRead = storedRefreshTokenRead
        if !isDemoMode, accessRead == .locked || refreshRead == .locked {
            guard !isAuthenticated, !isLocalMode else { return }
            applyDeferredSessionRestore()
            return
        }
        let storedAccess: String = { if case .value(let token) = accessRead { return token }; return "" }()
        let storedRefresh: String? = { if case .value(let token) = refreshRead { return token }; return nil }()
        // 1.61: the session this try answers for. A sign-in, a sign-out, Demo
        // or local mode while it is out ends it (`sessionGeneration`). 1.65: and
        // nothing is installed under a sign-in that is on its way.
        let generation = sessionGeneration
        let fence = api.signOutFenceValue
        let result = await authManager.restoreSession(
            isDemoMode: isDemoMode,
            accessToken: storedAccess,
            refreshToken: storedRefresh,
            signOutFence: fence,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.sessionGeneration == generation && !self.isSignInOut
            }
        )
        if case .demoMode = result {
            enterDemoMode()
            return
        }
        // 1.60: a restore can now be retried while the sign-in screen is up
        // (`.deferred`). A sign-in that finished while it was out owns the
        // session; this answer is about the one it replaced.
        // The same for Demo or local mode chosen while it was out, and (1.61)
        // for a sign-out: signed out, the app is none of the three, and up to
        // 1.61 a try still out then signed it back in.
        guard sessionGeneration == generation else { return }
        guard !isAuthenticated, !isDemoMode, !isLocalMode else { return }
        // 1.65: under a sign-in that is on its way no answer changes anything:
        // not the account, the tab or what the form says.
        switch isSignInOut ? RestoreSessionResult.superseded : result {
        case .demoMode:
            break
        case .superseded:
            // 1.65: by none of the above, so by a sign-in. It may have failed
            // since; if it succeeds, it cancels this.
            postponeSessionRestore()
        case .restored(let session):
            isLoading = true
            // Reuse the same post-auth helper the active sign-in paths
            // use so the ordering invariant lives in one place. See
            // `completeAuthenticatedSignIn` for the full rationale.
            await completeAuthenticatedSignIn(session)
            // 1.65: signed out and signing in again by now, the flag is that
            // sign-in's. 1.67: this starts the refresh that was skipped behind
            // the restore, which is a push's if one waited for it.
            WidgetRefreshPush.$waitedForRestore.withValue(pushWaitsForRestore) { loadingEnded() }
        case .unavailable:
            // 1.60: no account on this launch, so no "Last cloud upload" of
            // one; the next sign-in may be another account.
            CloudUploadStatusStore.shared.reset()
            // iter19 (2026-04-29): pre-iter19 this was just `break`,
            // which left the AppState init's default
            // `selectedTab = .overview` intact. For a cold launch with
            // no stored token (fresh install, prior delete-account,
            // Keychain wiped, onboarding ✕'d on a pre-iter16 build),
            // the user opened the menu bar to a blank Overview with
            // no clear next step — iter16's signOut→Settings landing
            // only fixes the `.failed` branch and the explicit
            // `signOut()` path, not this one. Mirror iter16 here so
            // the user lands on Settings (Sign-In form + iter17 "Use
            // local mode" escape) instead of Overview empty.
            //
            // This is a single-field assignment rather than a full
            // `applySignedOutState()` call: at this point in cold
            // launch, none of the auth/dashboard/error fields the
            // full reset clears have been populated yet, so the only
            // observable change a fresh user needs is the tab
            // selection.
            //
            // v1.44 W1: iter19's reasoning holds only for users who have
            // never opted out of an account. A local-mode user reaches this
            // exact branch on EVERY launch — they have no token by design —
            // so the unconditional `.settings` landing silently undid their
            // choice and left the app in a signed-out shell with no data
            // and no running refresh loop. Restore the mode instead.
            #if os(macOS)
            applyColdLaunchLanding(
                Self.resolveColdLaunchLanding(
                    localModePreviouslyChosen: UserDefaults.standard.bool(
                        forKey: Self.localModeEnabledKey
                    )
                )
            )
            #else
            // iOS shows its sign-in screen whatever the tab; this is the tab
            // after signing in or Try Demo (`signedOutLandingTab`).
            selectedTab = Self.signedOutLandingTab
            // 1.65: up to 1.64 a sign-out, or leaving Demo, left its figures
            // in the widgets and Siri, and this is where that iPhone starts.
            // Only when the Keychain says there is no session, not when it
            // could not be read: that account's figures are still its own.
            if accessRead == .absent { clearWidgetData() }
            #endif
        case .failed:
            applySignedOutState()
        case .deferred:
            applyDeferredSessionRestore()
        }
    }

    /// 1.60: a cold launch that could not check its session — no network yet,
    /// a timeout, a 5xx. The tokens are kept (`AuthManager.restoreSession`)
    /// and the restore is tried again until the server answers.
    ///
    /// Deliberately NOT signed in: `isAuthenticated` stays false until `me()`
    /// has confirmed the account, because nothing here knows whose account it
    /// is — no user id, no pairing — and every account-scoped path keys on
    /// that. The screen is the sign-in screen with "Server Offline" on it,
    /// and it turns into the dashboard by itself when a retry gets through.
    /// Signing in by hand meanwhile works and ends the retries.
    ///
    /// Deliberately NOT `applySignedOutState()` either: that tells the helper
    /// the account signed out, and the account has not.
    func applyDeferredSessionRestore() {
        serverOnline = false
        lastError = L10n.dashboard.serverOffline
        selectedTab = Self.signedOutLandingTab
        scheduleDeferredSessionRestore()
        startDeferredSessionRestoreTriggers()
    }

    /// 1.65: a restore that was due, or came back, while a sign-in was on its
    /// way. It is a deferred one from here on, but nothing on screen says so: the
    /// sleeping retry asks again after the least time between two tries, and
    /// while the sign-in is still out it only sleeps once more. A sign-in that
    /// succeeds cancels it (`applyAuthenticatedState`). Not a step of the
    /// backoff, which counts tries our server did not answer.
    private func postponeSessionRestore() {
        armDeferredSessionRestore(after: Self.deferredSessionRestoreMinimumSpacing)
        startDeferredSessionRestoreTriggers()
    }

    /// Seconds before deferred restore attempt `attempt` (1-based): 5 s,
    /// doubling, at most a minute. Each try is one `GET /auth/v1/user`, and
    /// the user is looking at the sign-in screen until one gets through.
    nonisolated static func deferredSessionRestoreDelay(attempt: Int) -> TimeInterval {
        let exponent = Double(max(0, min(attempt - 1, 16)))
        return min(60, 5 * pow(2, exponent))
    }

    /// 1.61 (B3): the least time between two tries, however they were set
    /// off: the backoff's first step. A network that keeps dropping and coming
    /// back, or an app brought to the front again and again, costs at most
    /// one `GET /auth/v1/user` per 5 s.
    nonisolated static let deferredSessionRestoreMinimumSpacing: TimeInterval = 5

    /// 1.61 (B3): triggers this close to the try they find out are the same
    /// moment told twice (on a Mac, opening the menu also makes the app
    /// active), not news the try went out too early to see.
    nonisolated static let deferredSessionRestoreSameMomentWindow: TimeInterval = 1

    private func scheduleDeferredSessionRestore() {
        deferredSessionRestoreAttempts += 1
        var delay = Self.deferredSessionRestoreDelay(attempt: deferredSessionRestoreAttempts)
        // 1.61 (B3): the app came to the front, or the network came back,
        // while the try that just failed was out, so it may have gone out too
        // early. Once more as soon as the spacing allows, not at the backoff.
        if deferredSessionRestoreTriggeredInFlight {
            deferredSessionRestoreTriggeredInFlight = false
            delay = min(delay, deferredSessionRestoreSpacingWait())
        }
        armDeferredSessionRestore(after: delay)
    }

    /// The sleeping retry, due `delay` seconds from now, in place of any other.
    private func armDeferredSessionRestore(after delay: TimeInterval) {
        deferredSessionRestoreTask?.cancel()
        deferredSessionRestoreDueAt = deferredSessionRestoreClock() + delay
        deferredSessionRestoreTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Let go of the handle before restoring: a successful restore
            // cancels any pending retry, and cancelling THIS task would cancel
            // the sign-in work (`refreshAll`) that runs inside it.
            self.deferredSessionRestoreTask = nil
            await self.runDeferredSessionRestore()
        }
    }

    /// 1.61 (B3): seconds until the spacing allows another try, 0 if it does.
    private func deferredSessionRestoreSpacingWait() -> TimeInterval {
        guard let last = deferredSessionRestoreLastStartedAt else { return 0 }
        return max(0, Self.deferredSessionRestoreMinimumSpacing - (deferredSessionRestoreClock() - last))
    }

    /// One deferred try, whether the backoff or a trigger set it off.
    private func runDeferredSessionRestore() async {
        deferredSessionRestoreInFlight = true
        defer {
            deferredSessionRestoreInFlight = false
            // 1.67: for a try that ends below without `restoreSession()`. The
            // next one is not what a push waited for.
            pushWaitsForRestore = false
        }
        deferredSessionRestoreDueAt = nil
        // 1.65: before anything is read or cleared under a sign-in.
        guard !isSignInOut else { return postponeSessionRestore() }
        // Something else decided meanwhile: a sign-in, Demo, local mode,
        // or a sign-out that deleted the tokens.
        // 1.61: a Keychain that cannot be read (locked) is not one without a
        // session; the try goes ahead and defers again.
        let read = storedTokenRead
        let mayHaveSession: Bool = { if case .value = read { return true }; return read == .locked }()
        guard !isAuthenticated, !isDemoMode, !isLocalMode, mayHaveSession else {
            #if os(iOS)
            // 1.65: launched locked, and unlocked there is no session: as in
            // `restoreSession`'s `.unavailable`.
            if read == .absent, !isAuthenticated, !isDemoMode, !isLocalMode { clearWidgetData() }
            #endif
            cancelDeferredSessionRestore()
            return
        }
        await restoreSession()
        // Not deferred again (restored, refused, or answered after a sign-in,
        // Demo or local mode): nothing is owed any more, so stop watching.
        if deferredSessionRestoreTask == nil { cancelDeferredSessionRestore() }
    }

    /// 1.61 (B3): the app came to the front (macOS: it became active, or its
    /// menu opened; iOS: its scene became active), or the network came back.
    /// A deferred restore tries now instead of at its next backoff tick, and
    /// does nothing otherwise.
    ///
    /// No storms: while a try is out, any number of triggers make at most one
    /// more, as soon as that one fails (none if they came with it, within
    /// `deferredSessionRestoreSameMomentWindow`); and two tries are never closer than
    /// `deferredSessionRestoreMinimumSpacing`, so a trigger too soon after the
    /// last brings the sleeping retry forward to when the spacing allows.
    /// The backoff counts on: a try a trigger set off that fails schedules the
    /// next one a backoff step further, as any failed try does.
    public func retryDeferredSessionRestoreNow() {
        if deferredSessionRestoreInFlight {
            let sinceItWentOut = deferredSessionRestoreLastStartedAt.map { deferredSessionRestoreClock() - $0 } ?? .infinity
            if sinceItWentOut >= Self.deferredSessionRestoreSameMomentWindow {
                deferredSessionRestoreTriggeredInFlight = true
            }
            return
        }
        guard deferredSessionRestoreTask != nil, let due = deferredSessionRestoreDueAt else { return }
        let wait = deferredSessionRestoreSpacingWait()
        if wait > 0 {
            if deferredSessionRestoreClock() + wait < due { armDeferredSessionRestore(after: wait) }
            return
        }
        deferredSessionRestoreTask?.cancel()
        deferredSessionRestoreTask = nil
        // Claimed now, before the task runs: a second trigger meanwhile is
        // noted, not a second try.
        deferredSessionRestoreInFlight = true
        deferredSessionRestoreRetryTask = Task { [weak self] in
            await self?.runDeferredSessionRestore()
        }
    }

    /// 1.61 (B3): watched only while a restore is deferred. Stopped by
    /// `cancelDeferredSessionRestore()`: a sign-in, a sign-out, or the next try
    /// finding that Demo or local mode was chosen meanwhile.
    private func startDeferredSessionRestoreTriggers() {
        if deferredSessionRestoreNetworkMonitor == nil {
            let monitor = makeNetworkReturnMonitor()
            monitor.start { [weak self] in self?.retryDeferredSessionRestoreNow() }
            deferredSessionRestoreNetworkMonitor = monitor
        }
        #if os(macOS)
        // The menu opening is `notePopoverActivated()`.
        if deferredSessionRestoreActivationObserver == nil {
            deferredSessionRestoreActivationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.retryDeferredSessionRestoreNow() }
            }
        }
        #endif
    }

    private func stopDeferredSessionRestoreTriggers() {
        deferredSessionRestoreNetworkMonitor?.cancel()
        deferredSessionRestoreNetworkMonitor = nil
        #if os(macOS)
        if let observer = deferredSessionRestoreActivationObserver {
            NotificationCenter.default.removeObserver(observer)
            deferredSessionRestoreActivationObserver = nil
        }
        #endif
    }

    func cancelDeferredSessionRestore() {
        deferredSessionRestoreTask?.cancel()
        deferredSessionRestoreTask = nil
        deferredSessionRestoreAttempts = 0
        deferredSessionRestoreDueAt = nil
        deferredSessionRestoreTriggeredInFlight = false
        stopDeferredSessionRestoreTriggers()
    }

    var storedRefreshToken: String? {
        if let unsaved = SessionTokenStore.shared.unsavedPair { return unsaved.refresh }
        return KeychainHelper.load(key: AuthManager.refreshTokenKeychainKey)
    }

    /// What the API client does with each rotation of the signed-in session
    /// (`setTokenRefreshHandler`): keeps it.
    ///
    /// 1.63 (A1): runs under the API client's sign-out fence lock. Only the
    /// write: through `SessionTokenStore` to the Keychain (lock order: fence
    /// → `SessionTokenStore` → Keychain). Never the fence API, never the main
    /// thread; telling the Watch is `announceRotatedAccessToken`, after.
    nonisolated static func persistRotatedTokens(access: String, refresh: String) {
        persistAuthTokens(access: access, refresh: refresh)
    }

    /// 1.63 (A1): what the API client does after each rotation is written
    /// (`setTokenRotationObserver`), outside the fence lock: tells the paired
    /// Watch. 1.61 (B1): the iPhone sends the paired Watch each access token
    /// its refreshes produce; the Watch never refreshes a session it got from
    /// the iPhone itself.
    nonisolated static func announceRotatedAccessToken(_ access: String) {
        NotificationCenter.default.post(
            name: .cliPulseDidRotateAccessToken,
            object: nil,
            userInfo: ["access_token": access]
        )
    }

    /// Every write of the session's tokens. 1.61: a pair the Keychain refuses
    /// (a locked iPhone) is kept in memory, read back in its place, and written
    /// again when it can be (`SessionTokenStore`); up to 1.61 it was dropped,
    /// and the Keychain kept a refresh token the server had already spent.
    nonisolated static func persistAuthTokens(access: String, refresh: String?) {
        SessionTokenStore.shared.persist(.init(access: access, refresh: refresh))
        UserDefaults.standard.removeObject(forKey: "cli_pulse_token")
    }

    /// 1.61: writes a pair the Keychain refused earlier, if there is one.
    /// Called when protected data comes back, when the app comes to the
    /// front, and before each refresh.
    public func saveUnsavedSessionTokens() {
        SessionTokenStore.shared.retryUnsaved()
    }

    #if os(iOS)
    /// 1.61: the iPhone's protected data going and coming back. Registered at
    /// launch (`init`), on the main queue.
    func observeProtectedData() {
        let center = NotificationCenter.default
        protectedDataObservers = [
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.protectedDataDidBecomeAvailable() }
            },
            // The unlock notice is not delivered to a suspended app; coming to
            // the front means the iPhone is unlocked as well.
            center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.protectedDataDidBecomeAvailable() }
            },
        ]
    }
    #endif

    /// 1.61: the iPhone was unlocked, or the app came to the front. Tokens a
    /// refresh could not write are written now; a restore that could not read
    /// the Keychain (or none that ran at all) tries again; and a signed-in app
    /// whose last refresh failed (one postponed while locked, say) refreshes.
    func protectedDataDidBecomeAvailable() {
        saveUnsavedSessionTokens()
        restoreSessionIfIdle()
        let owed = refreshOwedAfterUnlock
        refreshOwedAfterUnlock = false
        if isAuthenticated, !isDemoMode, owed || lastError != nil { requestRefresh() }
    }

    /// 1.61: this iPhone refreshes its own session because the Watch needs a
    /// token (`PhoneSessionManager.credentialAnswer`). Nil when it could not.
    ///
    /// A refusal ends the session here, exactly as a refusal inside a data
    /// refresh does (`consumeTokenExpiry`, then the token-expired sign-out):
    /// up to 1.61 the client dropped its tokens and nothing else noticed, so
    /// the app looked signed in with no token, every later refresh stopped
    /// silently at the lease, and the Watch was told to wait for good.
    public func refreshSessionForWatch() async -> String? {
        guard isAuthenticated, !isDemoMode,
              let lease = await api.authorizationLease(expectedUserID: userId) else { return nil }
        do {
            return try await api.refreshAccessToken().accessToken
        } catch let error as APIError where error == .tokenExpired {
            if isAuthenticated, await api.consumeTokenExpiry(for: lease) {
                refreshCallbacks().handleTokenExpired(error.localizedDescription)
            }
            return nil
        } catch {
            return nil
        }
    }

    /// 1.61: a signed-out app with a session stored and no restore out tries
    /// one now: the deferred one if it is waiting, else a fresh one. The iPhone
    /// calls it when it is unlocked and when the Watch asks for a token it
    /// cannot give.
    public func restoreSessionIfIdle() {
        guard !isAuthenticated, !isDemoMode, !isLocalMode, !api.hasPendingSignOut,
              sessionRestoresInFlight == 0, idleSessionRestoreTask == nil, !launchRestorePending else { return }
        if deferredSessionRestoreTask != nil || deferredSessionRestoreInFlight {
            retryDeferredSessionRestoreNow()
            return
        }
        guard case .value = storedTokenRead else { return }
        idleSessionRestoreTask = Task { [weak self] in
            await self?.restoreSession()
            self?.idleSessionRestoreTask = nil
        }
    }

    // v1.10 P2-3 slice 3: parameter renamed from `authState` to `session` to
    // avoid shadowing `self.authState` (the newly-extracted AuthState child
    // ObservableObject). The LHS assignments below now route through
    // AppState's computed forwarders to the child.
    func applyAuthenticatedState(_ session: AuthSessionState) {
        // 1.61: a session of its own; a restore still out answers for an older one.
        beginSessionGeneration()
        // Signed in, by a restore or by hand: no deferred restore is owed.
        cancelDeferredSessionRestore()
        // Another account without a sign-out in between: the webhook filter
        // on screen is the previous account's (see `applySignedOutState`).
        if userId != session.userId { resetWebhookEventFilter() }
        // 1.60: "Last cloud upload" was the other account's.
        if !userId.isEmpty, userId != session.userId { CloudUploadStatusStore.shared.reset() }
        #if os(macOS)
        // 1.67: and so were the limits.
        if !userId.isEmpty, userId != session.userId { quotaResetNotices.withdrawAll() }
        #endif
        userId = session.userId
        userName = session.userName
        userEmail = session.userEmail
        isPaired = session.isPaired
        isAuthenticated = true
        serverOnline = true
        // The helper uploads only with a pairing made for this user
        // (`HelperIPC.appAccountKey`).
        recordAccountForHelper()
        // v1.44 W1: signing in is a later explicit choice that supersedes
        // "continue without an account", so retire the marker. Without this,
        // a signed-in user who later loses the Keychain entry would silently
        // land in local mode instead of the Sign-In form. Invariant: the
        // marker is true iff the user's most recent explicit choice was to go
        // without an account.
        //
        // Only the MARKER is cleared here — deliberately not the live
        // `isLocalMode` flag. Clearing that too (as the first draft did) is
        // both unnecessary and harmful: `RefreshRoute.decide` ignores
        // `isLocalMode` once authenticated (macOS + !isPaired is already
        // `.localOnly`), and `refreshLocal` re-asserts `isLocalMode: true` in
        // its payload anyway. All it actually changed was `MenuBarView`'s
        // `isLocalMode || isPaired` route — so a local-mode user who signed in
        // to start syncing got bounced out of the dashboard they were looking
        // at into the pairing shell until the next refresh tick put it back.
        // That is the one user taking exactly the action W1 wants, punished
        // for it. The live flag belongs to the refresh payload; leave it there.
        UserDefaults.standard.removeObject(forKey: Self.localModeEnabledKey)

        // Legacy/local-only configs have no cloud owner. The first
        // authenticated CLIPulse user claims them exactly once; a later login
        // cannot silently redirect their account labels or quotas.
        var ownedConfigs = providerConfigs
        if ProviderAccountSyncOwnership.bindUnowned(
            configs: &ownedConfigs,
            to: session.userId
        ) {
            providerConfigs = ownedConfigs
            saveProviderConfigMetadata()
        }

        // iter8 hotfix: replay any APNs push token the iOS app cached
        // before sign-in completed. APNs delivers the token once per
        // launch via didRegister; if the user signed in AFTER that
        // delivery, syncPushToken would otherwise wait for a relaunch
        // before reaching the server. flushPendingPushTokenIfAvailable
        // is idempotent + no-ops when nothing's cached.
        flushPendingPushTokenIfAvailable()

        // A Mac signing in to an account another device already paired lands
        // on a Settings screen that is already open; say at once whether this
        // Mac is paired too, rather than after the first refresh.
        refreshThisMacPairing()
        #if os(macOS)
        // 1.65 (A3): and whether a folder must be granted before it can show
        // anything. Signing in lets the scan run (`LocalCollectionPolicy`).
        updateScannerFolderAccess()
        #endif

        // Notify iOS companion to forward auth to watch. 1.64 (SEN-1): not on
        // the Mac, where nothing listens, and where this read the Keychain
        // twice on the main thread after each restore.
        #if !os(macOS)
        NotificationCenter.default.post(
            name: .cliPulseDidAuthenticate,
            object: nil,
            userInfo: [
                "access_token": storedToken,
                "refresh_token": storedRefreshToken,
                "user_id": session.userId,
                "email": session.userEmail,
                "name": session.userName,
            ]
        )
        #endif
    }

    /// The tab a signed-out app selects (`applySignedOutState`, and a cold
    /// launch with no session to restore).
    ///
    /// On the Mac the Sign-In form is in Settings, so a signed-out Mac lands
    /// there (iter16, iter19). iOS draws its own sign-in screen over every tab
    /// (`iOSMainView` shows `iOSLoginView` until signed in), so there the tab
    /// is only what the user meets after signing in or tapping Try Demo, and
    /// neither path sets it again: Settings was what every iPhone and, since
    /// the iPad's split view follows `selectedTab` (1.55), every iPad opened
    /// on after signing in. Before 1.55 the split view started on the Overview
    /// of its own accord, which hid this on iPad.
    static func signedOutLandingTab(onMacOS: Bool) -> Tab {
        onMacOS ? .settings : .overview
    }

    static var signedOutLandingTab: Tab {
        #if os(macOS)
        signedOutLandingTab(onMacOS: true)
        #else
        signedOutLandingTab(onMacOS: false)
        #endif
    }

    func applySignedOutState() {
        // 1.61: no session; a restore still out answers for the one left.
        beginSessionGeneration()
        cancelDeferredSessionRestore()
        // 1.60: "Last cloud upload" belongs to the account signed out of.
        CloudUploadStatusStore.shared.reset()
        isLoading = false
        isAuthenticated = false
        isPaired = false
        isLocalMode = false
        // The helper keeps its pairing through a sign-out. Told this, it reads
        // and sends nothing until the app signs in or enters local mode
        // (`LocalCollectionPolicy.helperCycle`).
        recordAccountForHelper()
        // v1.44 W1: clear the persisted marker alongside the live flag, or an
        // explicit sign-out would bounce straight back into local mode on the
        // next launch. Signing out is a request for the Sign-In form.
        UserDefaults.standard.removeObject(forKey: Self.localModeEnabledKey)
        // v1.55: "Choose again…" is a signed-in request. Left set, the next
        // sign-in would open on the question instead of the dashboard.
        isChoosingLocalScanAgain = false
        serverOnline = false
        userId = ""
        userName = ""
        userEmail = ""
        dashboardAsRead = nil
        providers = []
        providerAccounts = []
        sessions = []
        devices = []
        alerts = []
        providerDetails = []
        costSummary = CostSummary()
        // v1.57: the account's synced daily rows. The provider cards read
        // them only while signed in, but a different account signing in
        // would otherwise see these until its own fetch lands.
        dailyUsage = []
        costForecast = nil
        tierLimitWarning = nil
        lastRefresh = nil
        // 1.65: the widgets' and Siri's copy is this account's, or Demo's.
        clearWidgetData()
        locallySupplementedProviders = []
        statusOnlyProviders = []
        // The usage-activity archive is account data too (v1.41 added it after
        // this list was written, and it was missed): without this, the next
        // account to sign in saw the previous one's heatmap until the cache aged.
        resetUsageArchive()
        #if os(macOS)
        // 1.66: the session notebook's index of this Mac's logs goes too; the
        // user's notes stay.
        SessionDigestFeed.shared.signedOut()
        // The Sessions tab goes, and what it had open with it.
        selectedManagedSessionID = nil
        // 1.67: the limits were this account's.
        quotaResetNotices.withdrawAll()
        #endif
        // Yield Score is account data as well: the rows and the account's
        // `track_git_activity`. Left set, a sign-out into local mode kept the
        // card up on "No commits attributed yet" until relaunch, because the
        // settings read that would clear the flag needs an account.
        gitTrackingEnabled = false
        yieldScoreDailyRows = []
        yieldScoreCosts = []
        // The webhook event filter is the account's too (1.58 reads it). Left
        // set, the next account would see these chips, and its first change
        // would save them into that account; a save still queued for this
        // account checks the account before it sends.
        resetWebhookEventFilter()
        // iter16 hotfix (2026-04-29): signed-out + onboarding-completed
        // users used to land on `.overview` after a sign-out / delete-
        // account, which renders an empty "No Data Yet" state — a
        // confusing first impression that gives no hint about what to
        // do next. The intended UX is to land on `.settings` so the
        // user sees the Sign-In form, the password / OAuth buttons,
        // and the iter14 "Continue without account" escape. Users who
        // intentionally browse to Overview / Providers / Sessions /
        // Alerts during the same popover session keep that selection
        // — only sign-out / restoreSession-failed paths reset.
        //
        // For signed-IN users this reset doesn't matter at the surface
        // level: by the time they land in `connectedView`, they've
        // already gone through `applyAuthenticatedState`, which leaves
        // `selectedTab` alone (so they keep whatever tab they had,
        // typically the AppState init default of `.overview`).
        //
        // iOS has no Sign-In form in Settings: see `signedOutLandingTab`.
        selectedTab = Self.signedOutLandingTab
        // Clear account-scoped auth/account UI state so a different account
        // signing in on the same device doesn't briefly inherit the previous
        // user's linked identities, pairing artifacts, or stale errors.
        linkedIdentities = []
        isLinkingIdentity = false
        linkIdentityError = nil
        otpSent = false
        otpEmail = ""
        pairingInfo = nil
        pairingError = nil
        authState.thisMacPairing = .notNeeded
        // 1.61 (B5): the next account's devices are not this one's.
        thisMacPairedDeviceId = nil
        thisMacDevice = nil
        lastError = nil
        // Clear tier-migration state so a different account signing in on
        // the same device starts clean — otherwise they'd see the prior
        // user's "Disabled N providers" banner and stale "Limited by free
        // plan" lock badges (Gemini 3.1 Pro review 2026-04-23).
        providerLimitMigrationCount = 0
        UserDefaults.standard.removeObject(forKey: "cli_pulse_providers_disabled_by_tier")
        // NEW-M10: drop any server-granted subscription tier (admin grant /
        // promo / Team membership) so a former Pro/Team user doesn't retain
        // paid gates after signing out into no-account local mode. A real
        // StoreKit (device-bound) entitlement re-resolves and persists.
        subscriptionManager.resetForSignOut()

        // iter20 (2026-04-29): clear Remote Approvals + push-token client
        // state so same-session sign-out → sign-in (account switch without
        // an app relaunch) doesn't leak stale UI or short-circuit the new
        // user's push registration.
        //
        // Specifically:
        //   - `remoteControlEnabled` / `remotePendingApprovals` /
        //     `remoteApprovalsError` / `remoteApprovalsLastRefresh` /
        //     `remoteControlSaving` are per-session UI state. Without this
        //     reset, a brief window between sign-out and the first refresh
        //     of the new session shows the previous user's pending
        //     approvals as actionable, and the connectedView routing
        //     gates on `remoteControlEnabled` so the new user lands in
        //     the wrong shell until the next 120s refresh tick.
        //   - `registeredPushToken` cached the previous user's
        //     server-acknowledged token. iter11's
        //     `unregisterPushTokenOnLogout` already DELETEs the row
        //     server-side, but if `registeredPushToken` stayed populated,
        //     the next user's `syncPushToken` short-circuits because
        //     `registeredPushToken == token` already — the new user's
        //     `app_push_tokens` row never gets created and they receive
        //     no notifications until the app is killed and relaunched
        //     (APNs only redelivers the device token via didRegister at
        //     launch). Clearing here forces a fresh server registration
        //     for the new user.
        //   - `pendingPushTokenRegistration` is the pre-auth replay cache.
        //     If APNs happens to redeliver the token mid-session, this
        //     would be populated for the previous user; clearing avoids
        //     the cached tuple replaying under the new user's JWT (the
        //     replay is actually correct since the token is per-device,
        //     but explicit reset matches the cleanup discipline of the
        //     other auth/account fields above).
        remoteControlEnabled = false
        remoteControlSaving = false
        remotePendingApprovals = []
        remoteApprovalsLastRefresh = nil
        remoteApprovalsError = nil
        // Sessions Input iter 1: drop any cached managed-session list so
        // the next user (or post-relogin) doesn't briefly see the prior
        // session's rows. The server-side gate also returns [] for
        // unauthenticated callers but the optimistic clear is cheap.
        remoteSessions = []
        registeredPushToken = nil
        pendingPushTokenRegistration = nil
    }
}
