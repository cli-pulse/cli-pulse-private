// 1.63 (A1): Sign Out ends this device's session only.
//
// Up to 1.62 `APIClient.signOutServer` sent `POST /auth/v1/logout` with no
// `scope`, and Supabase Auth's default is `global`: one device's Sign Out
// revoked every session of the account. It also sent the access token as it
// was, so one that had expired (a Mac asleep, an iPhone not opened for an
// hour) was refused and nothing was revoked at all.
//
// These tests drive the real `APIClient` (and `AuthManager` where the Keychain
// matters) against `SessionRestoreStub`, which can hold an answer until the
// test releases it and can refuse a refresh. The fake tokens are made up here;
// `jwt(_:expiresIn:)` builds an unsigned JWT whose `exp` is all that is read.

import Foundation
import XCTest
@testable import CLIPulseCore

@MainActor
final class SignOutThisSessionOnlyTests: XCTestCase {

    private static let base = "https://stub.cli-pulse.test"
    private static let tokenPath = "/auth/v1/token"
    private static let logoutPath = "/auth/v1/logout"
    private static let tierPath = "/rest/v1/rpc/get_user_tier"
    /// 1.64 (A1b): the query of each kind of `/auth/v1/token` request.
    private static let refreshGrant = "grant_type=refresh_token"
    private static let pkceGrant = "grant_type=pkce"
    private static let idTokenGrant = "grant_type=id_token"

    private static let badJWT = #"{"code":403,"error_code":"bad_jwt","msg":"invalid JWT: token has invalid claims: token is expired"}"#
    private static let sessionNotFound = #"{"code":403,"error_code":"session_not_found","msg":"Session from session_id claim in JWT does not exist"}"#
    private static let notAdmin = #"{"code":403,"error_code":"not_admin","msg":"User not allowed"}"#
    private static let unauthorized = #"{"code":401,"error_code":"no_authorization","msg":"This endpoint requires a valid Bearer token"}"#
    private static let alreadyUsed = #"{"code":400,"error_code":"refresh_token_already_used","msg":"Invalid Refresh Token: Already Used"}"#

    override func setUp() {
        super.setUp()
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
    }

    override func tearDown() {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
        super.tearDown()
    }

    // MARK: - scope=local, and an expired token refreshed for the revoke

    /// The stored access token has expired. The sign-out refreshes it with the
    /// session's own refresh token and revokes with the new access token. The
    /// refresh is the revoke's alone: nothing is installed in the client and
    /// nothing reaches `onTokenRefreshed` (the Keychain write).
    func test_an_expired_token_is_refreshed_with_its_own_refresh_token_and_revoked_with_the_new_one() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(200, Self.rotated("access-revoke", "refresh-revoke"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
        AppState.persistAuthTokens(access: expired, refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)

        let fence = api.fenceCurrentSession()
        await auth.signOut(fence: fence, snapshot: SessionTokenStore.shared.revocationSnapshot())

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.tokenPath, Self.logoutPath], "one refresh, then the logout")
        XCTAssertEqual(SessionRestoreStub.requests().first?.url?.query, "grant_type=refresh_token")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"], "the session's own refresh token")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-revoke"])
        SessionRestoreStub.assertEveryLogoutIsLocal()
        XCTAssertEqual(rotations.count, 0, "the revoke's refresh never reaches onTokenRefreshed (the Keychain write)")
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertNil(access, "nothing installed")
        XCTAssertNil(refresh)
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey), "nothing left in the Keychain")
        XCTAssertNil(KeychainHelper.load(key: AuthManager.refreshTokenKeychainKey))
    }

    /// A token well inside its `exp` is sent as it is, and a 2xx ends it.
    func test_a_fresh_token_is_revoked_without_a_refresh() async throws {
        let fresh = Self.jwt("a", expiresIn: 3_600)
        SessionRestoreStub.respond { request in
            request.url?.path == Self.logoutPath ? .status(204, "") : .status(500)
        }
        let (api, _) = await Self.makeClient(access: fresh, refresh: "refresh-a")

        let removed = await api.signOutServer(fence: api.fenceCurrentSession(),
                                              snapshot: RevocationSnapshot(accessToken: fresh, refreshToken: "refresh-a"))

        XCTAssertEqual(removed, fresh)
        XCTAssertEqual(SessionRestoreStub.paths(), [Self.logoutPath], "no refresh for a token that is not expiring")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [fresh])
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// Within a minute of its `exp` counts as expiring: the logout would most
    /// likely arrive after it.
    func test_a_token_within_a_minute_of_its_exp_is_refreshed_first() async throws {
        let closeToExpiry = Self.jwt("a", expiresIn: 30)
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(200, Self.rotated("access-revoke", "refresh-revoke"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: closeToExpiry, refresh: "refresh-a")

        await api.signOutServer(fence: api.fenceCurrentSession(),
                                snapshot: RevocationSnapshot(accessToken: closeToExpiry, refreshToken: "refresh-a"))

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.tokenPath, Self.logoutPath])
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-revoke"])
        XCTAssertTrue(APIClient.expiresWithinAMinute(closeToExpiry))
        XCTAssertFalse(APIClient.expiresWithinAMinute(Self.jwt("a", expiresIn: 3_600)))
        XCTAssertFalse(APIClient.expiresWithinAMinute("not-a-jwt"), "no readable exp: sent as it is")
    }

    // MARK: - The sign-out revokes the session it left, and only that one

    /// A signs out; B signs in before A's sign-out reaches the client. B is
    /// untouched (tokens, Keychain), B's refresh token goes nowhere, and A is
    /// revoked with the pair the app read at A's sign-out.
    func test_a_sign_out_that_reaches_the_client_after_a_new_sign_in_revokes_only_its_own_session() async throws {
        let expiredA = Self.jwt("a", expiresIn: -3_600)
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(200, Self.rotated("access-a2", "refresh-a2"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expiredA, refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)
        AppState.persistAuthTokens(access: expiredA, refresh: "refresh-a")

        // The app signs out of A: the fence and the snapshot now, the rest later.
        let fenceA = api.fenceCurrentSession()
        let snapshotA = SessionTokenStore.shared.revocationSnapshot()
        // B signs in before A's sign-out reaches the client.
        await api.updateToken("access-b")
        await api.updateRefreshToken("refresh-b")
        AppState.persistAuthTokens(access: "access-b", refresh: "refresh-b")

        await auth.signOut(fence: fenceA, snapshot: snapshotA)

        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertEqual(access, "access-b", "B's session is untouched")
        XCTAssertEqual(refresh, "refresh-b")
        XCTAssertEqual(KeychainHelper.load(key: AppState.tokenKeychainKey), "access-b")
        XCTAssertEqual(KeychainHelper.load(key: AuthManager.refreshTokenKeychainKey), "refresh-b")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"], "A's captured refresh token, never B's")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a2"])
        XCTAssertFalse(SessionRestoreStub.requests().contains { Self.bearer($0) == "access-b" }, "B's token is sent nowhere")
        XCTAssertEqual(rotations.count, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// The same, and B is then signed out too before A's sign-out arrives. B
    /// is fenced by both sign-outs, but it was installed after A's: only B's
    /// own sign-out removes it (up to 1.62 any fenced session was taken by
    /// whichever sign-out came first).
    func test_a_session_signed_in_after_a_sign_out_is_removed_only_by_its_own_sign_out() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.logoutPath ? .status(204, "") : .status(500)
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        let fenceA = api.fenceCurrentSession()
        let snapshotA = SessionTokenStore.shared.revocationSnapshot()
        await api.updateToken("access-b")
        await api.updateRefreshToken("refresh-b")
        AppState.persistAuthTokens(access: "access-b", refresh: "refresh-b")
        let fenceB = api.fenceCurrentSession()
        let snapshotB = SessionTokenStore.shared.revocationSnapshot()

        await auth.signOut(fence: fenceA, snapshot: snapshotA)

        let afterA = await api.getToken()
        XCTAssertEqual(afterA, "access-b", "A's sign-out does not take B, though B is fenced too")
        XCTAssertEqual(KeychainHelper.load(key: AppState.tokenKeychainKey), "access-b")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a"], "A is revoked with A's pair")

        await auth.signOut(fence: fenceB, snapshot: snapshotB)

        let afterB = await api.getToken()
        XCTAssertNil(afterB, "B's own sign-out removes it")
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey))
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a", "access-b"])
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    // MARK: - No answer, or a refused refresh: the sign-out still happens here

    func test_offline_the_session_is_still_removed_and_one_logout_is_attempted() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        SessionRestoreStub.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")

        let removed = await api.signOutServer(fence: api.fenceCurrentSession(),
                                              snapshot: RevocationSnapshot(accessToken: expired, refreshToken: "refresh-a"))

        XCTAssertEqual(removed, expired, "removed from the client, and said so")
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertNil(access)
        XCTAssertNil(refresh)
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "one refresh attempt")
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 1, "exactly one logout attempt")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [expired], "the original token, as it is")
        XCTAssertEqual(rotations.count, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// The refresh token was already spent (another device of the same
    /// session, a refresh whose answer was lost): the refresh is refused, the
    /// logout goes out once with the original token, and that is all.
    func test_a_refresh_token_already_used_is_refused_and_the_original_token_is_sent_once() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(400, Self.alreadyUsed)
            case Self.logoutPath: return .status(403, Self.badJWT)
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
        AppState.persistAuthTokens(access: expired, refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)

        await auth.signOut(fence: api.fenceCurrentSession(), snapshot: SessionTokenStore.shared.revocationSnapshot())

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.tokenPath, Self.logoutPath],
                       "one refresh (refused), one logout, no second refresh after its bad_jwt")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [expired])
        let access = await api.getToken()
        XCTAssertNil(access)
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey), "signed out here all the same")
        XCTAssertNil(KeychainHelper.load(key: AuthManager.refreshTokenKeychainKey))
        XCTAssertEqual(rotations.count, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    // MARK: - A refresh of the session being left, still out

    /// The order where the sign-out reaches the client while the session's
    /// ordinary refresh is still out: it waits, the refresh's pair is parked
    /// (never installed, persisted or returned), and the revoke uses it. No
    /// second refresh: the sign-out does not join the ordinary one or start
    /// its own with the spent refresh token.
    func test_a_refresh_still_out_when_the_sign_out_arrives_is_waited_for_and_its_pair_revoked() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        let refreshOut = expectation(description: "the ordinary refresh is out")
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath:
                if SessionRestoreStub.count(Self.tokenPath) == 1 { refreshOut.fulfill() }
                return .held(200, Self.rotated("access-new", "refresh-new"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
        AppState.persistAuthTokens(access: expired, refresh: "refresh-a")
        let writes = Writes()
        let auth = AuthManager(api: api) { writes.record($0, $1); AppState.persistAuthTokens(access: $0, refresh: $1) }
        let waiting = expectation(description: "the sign-out waits for the refresh")
        await api.setSignOutWaitHookForTesting { waiting.fulfill() }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let fence = api.fenceCurrentSession()
        let snapshot = SessionTokenStore.shared.revocationSnapshot()
        let signOut = Task { await auth.signOut(fence: fence, snapshot: snapshot) }
        await fulfillment(of: [waiting], timeout: 5)
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await signOut.value

        do {
            _ = try await refresh.value
            XCTFail("the ordinary refresh's caller must not get the pair of a session the app left")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "the sign-out used that refresh's pair; no second refresh")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-new"])
        XCTAssertEqual(rotations.count, 0, "never installed: onTokenRefreshed never ran")
        XCTAssertFalse(writes.accessTokens.contains("access-new"), "never persisted")
        let access = await api.getToken()
        XCTAssertNil(access)
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey))
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// The other order: the refresh comes back after the sign-out's fence but
    /// before its work reaches the client. Its pair is parked, its caller gets
    /// `CancellationError`, and the sign-out revokes with the parked pair.
    func test_a_refresh_that_came_back_after_the_fence_is_parked_for_the_sign_out() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        let refreshOut = expectation(description: "the ordinary refresh is out")
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath:
                if SessionRestoreStub.count(Self.tokenPath) == 1 { refreshOut.fulfill() }
                return .held(200, Self.rotated("access-new", "refresh-new"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
        AppState.persistAuthTokens(access: expired, refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let fence = api.fenceCurrentSession()
        let snapshot = SessionTokenStore.shared.revocationSnapshot()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        do {
            _ = try await refresh.value
            XCTFail("the ordinary refresh's caller must not get the pair of a session the app left")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let held = await api.getToken()
        XCTAssertEqual(held, expired, "control: the rotation was not installed")
        XCTAssertEqual(KeychainHelper.load(key: AppState.tokenKeychainKey), expired, "nor persisted")
        XCTAssertEqual(rotations.count, 0)

        await auth.signOut(fence: fence, snapshot: snapshot)

        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "the spent refresh-a is not sent again")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-new"])
        let access = await api.getToken()
        XCTAssertNil(access)
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey))
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// A refresh started for session A is not joined by a caller of session B,
    /// installed while it was out: B's caller gets B's own refresh, A's caller
    /// gets nothing, and only B's rotation is written and sent.
    func test_a_caller_of_a_newer_session_never_receives_the_older_sessions_pair() async throws {
        let refreshAOut = expectation(description: "A's refresh is out")
        let refreshBOut = expectation(description: "B's own refresh went out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.refreshToken(in: request)) {
            case (Self.tokenPath, "refresh-a"):
                refreshAOut.fulfill()
                return .held(200, Self.rotated("access-a2", "refresh-a2"))
            case (Self.tokenPath, "refresh-b"):
                refreshBOut.fulfill()
                return .status(200, Self.rotated("access-b2", "refresh-b2"))
            case (Self.tierPath, _):
                return .status(200, #"{"tier":"free"}"#)
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        let refreshA = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshAOut], timeout: 5)
        // B signs in while A's refresh is out.
        await api.updateToken("access-b")
        await api.updateRefreshToken("refresh-b")
        let refreshB = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshBOut], timeout: 5)
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)

        let resultB = try await refreshB.value
        do {
            _ = try await refreshA.value
            XCTFail("A's caller gets no pair for a session that is gone")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(resultB.accessToken, "access-b2", "B's caller gets B's own refresh, not A's pair")
        XCTAssertEqual(rotations.accessTokens, ["access-b2"], "only B's rotation reaches onTokenRefreshed (the Keychain write)")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a", "refresh-b"])
        let held = await api.getToken()
        XCTAssertEqual(held, "access-b2")
        _ = await api.serverTier()
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.tierPath), ["access-b2"], "the next request carries B's token")
    }

    // MARK: - One refresh, one retry

    func test_a_logout_answered_401_gets_one_refresh_and_one_retry() async throws {
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.bearer(request)) {
            case (Self.logoutPath, "access-a"): return .status(401, Self.unauthorized)
            case (Self.logoutPath, "access-new"): return .status(204, "")
            case (Self.tokenPath, _): return .status(200, Self.rotated("access-new", "refresh-new"))
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        await api.signOutServer(fence: api.fenceCurrentSession(),
                                snapshot: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"))

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.logoutPath, Self.tokenPath, Self.logoutPath],
                       "401: one refresh, then one retry")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a", "access-new"])
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"])
        XCTAssertEqual(rotations.count, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// A clock running behind lets a token past its `exp` look valid here; the
    /// server answers 403 `bad_jwt`.
    func test_a_logout_answered_403_bad_jwt_gets_one_refresh_and_one_retry() async throws {
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.bearer(request)) {
            case (Self.logoutPath, "access-a"): return .status(403, Self.badJWT)
            case (Self.logoutPath, "access-new"): return .status(204, "")
            case (Self.tokenPath, _): return .status(200, Self.rotated("access-new", "refresh-new"))
            default: return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        await api.signOutServer(fence: api.fenceCurrentSession(),
                                snapshot: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"))

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.logoutPath, Self.tokenPath, Self.logoutPath],
                       "403 bad_jwt: one refresh, then one retry")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a", "access-new"])
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    func test_a_repeated_401_is_retried_once_only() async throws {
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.logoutPath: return .status(401, Self.unauthorized)
            case Self.tokenPath: return .status(200, Self.rotated("access-new", "refresh-new"))
            default: return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        await api.signOutServer(fence: api.fenceCurrentSession(),
                                snapshot: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"))

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.logoutPath, Self.tokenPath, Self.logoutPath],
                       "one retry only, and one refresh")
    }

    /// The pre-flight refresh (an expired token) is the sign-out's one: when
    /// it fails and the logout is then answered 401, there is no second.
    func test_a_failed_up_front_refresh_spends_the_budget() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(503, "{}")
            case Self.logoutPath: return .status(401, Self.unauthorized)
            default: return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: expired, refresh: "refresh-a")

        await api.signOutServer(fence: api.fenceCurrentSession(),
                                snapshot: RevocationSnapshot(accessToken: expired, refreshToken: "refresh-a"))

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.tokenPath, Self.logoutPath],
                       "no second refresh after the up-front one")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [expired])
    }

    func test_session_not_found_and_other_refusals_are_not_retried() async throws {
        for body in [Self.sessionNotFound, Self.notAdmin] {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { request in
                switch request.url?.path {
                case Self.logoutPath: return .status(403, body)
                case Self.tokenPath: return .status(200, Self.rotated("access-new", "refresh-new"))
                default: return .status(500)
                }
            }
            let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

            await api.signOutServer(fence: api.fenceCurrentSession(),
                                    snapshot: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"))

            XCTAssertEqual(SessionRestoreStub.paths(), [Self.logoutPath], "no refresh, no retry: \(body)")
        }
    }

    func test_which_logout_answers_get_one_refresh_and_one_retry() {
        XCTAssertEqual(APIClient.logoutAnswer(status: 204, body: ""), .revoked)
        XCTAssertEqual(APIClient.logoutAnswer(status: 200, body: "{}"), .revoked)
        XCTAssertEqual(APIClient.logoutAnswer(status: 401, body: Self.unauthorized), .tokenRejected,
                       "401: one refresh, then one retry")
        XCTAssertEqual(APIClient.logoutAnswer(status: 401, body: ""), .tokenRejected, "401: one refresh, then one retry")
        XCTAssertEqual(APIClient.logoutAnswer(status: 403, body: Self.badJWT), .tokenRejected)
        XCTAssertEqual(APIClient.logoutAnswer(status: 403, body: Self.sessionNotFound), .other, "already gone")
        XCTAssertEqual(APIClient.logoutAnswer(status: 401, body: #"{"error_code":"session_not_found"}"#), .other,
                       "session_not_found is read before the status")
        XCTAssertEqual(APIClient.logoutAnswer(status: 403, body: Self.notAdmin), .other)
        XCTAssertEqual(APIClient.logoutAnswer(status: 403, body: "<html>forbidden</html>"), .other)
        XCTAssertEqual(APIClient.logoutAnswer(status: 500, body: "{}"), .other)
        XCTAssertEqual(APIClient.logoutAnswer(status: 0, body: ""), .other)
    }

    // MARK: - Nothing to revoke

    /// A sign-out with no session anywhere (leaving Demo) sends nothing. Up to
    /// 1.62 it sent a logout with an empty bearer.
    func test_a_sign_out_with_no_session_sends_nothing() async throws {
        SessionRestoreStub.respond { _ in .status(204, "") }
        let api = APIClient(supabaseURL: Self.base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())

        let removed = await api.signOutServer(fence: api.fenceCurrentSession(),
                                              snapshot: SessionTokenStore.shared.revocationSnapshot())

        XCTAssertNil(removed)
        XCTAssertTrue(SessionRestoreStub.requests().isEmpty)
    }

    func test_a_snapshot_reads_empty_as_none() {
        let snapshot = RevocationSnapshot(accessToken: "", refreshToken: "refresh-a")
        XCTAssertNil(snapshot.accessToken)
        XCTAssertEqual(snapshot.refreshToken, "refresh-a")
        XCTAssertNil(RevocationSnapshot(accessToken: nil, refreshToken: "").refreshToken)
    }

    // MARK: - Parked rotations belong to one session each (review MUST 1)

    /// A is fenced; B is installed; B refreshes, is fenced by its own sign-out,
    /// and its refresh comes back parked. A's delayed sign-out arrives first:
    /// it must leave B's rotation alone, or B's sign-out (whose access token
    /// has expired and whose old refresh token the server now refuses) could
    /// not revoke B. Up to the first 1.63 draft a single slot was taken and
    /// cleared by whichever sign-out came first.
    func test_a_delayed_sign_out_never_takes_another_sessions_parked_rotation() async throws {
        let expiredB = Self.jwt("b", expiresIn: -3_600)
        let refreshBOut = expectation(description: "B's refresh is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.refreshToken(in: request)) {
            case (Self.tokenPath, "refresh-b"):
                // The server takes a refresh token once.
                guard SessionRestoreStub.refreshTokensSent().filter({ $0 == "refresh-b" }).count == 1 else {
                    return .status(400, Self.alreadyUsed)
                }
                refreshBOut.fulfill()
                return .held(200, Self.rotated("access-b2", "refresh-b2"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")

        // 1. A is fenced; its sign-out has not reached the client yet.
        let fenceA = api.fenceCurrentSession()
        let snapshotA = SessionTokenStore.shared.revocationSnapshot()
        // 2. B is installed.
        await api.updateToken(expiredB)
        await api.updateRefreshToken("refresh-b")
        AppState.persistAuthTokens(access: expiredB, refresh: "refresh-b")
        // 3. B refreshes.
        let refreshB = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshBOut], timeout: 5)
        // 4. B is fenced by its own sign-out.
        let fenceB = api.fenceCurrentSession()
        let snapshotB = SessionTokenStore.shared.revocationSnapshot()
        // 5. B's refresh comes back: parked for B's revocation.
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        do {
            _ = try await refreshB.value
            XCTFail("B's refresh caller gets no pair of a session signed out of")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 1, "control: B's rotation is parked")
        // 6. A's delayed sign-out arrives first.
        await auth.signOut(fence: fenceA, snapshot: snapshotA)
        // 7. Then B's.
        await auth.signOut(fence: fenceB, snapshot: snapshotB)

        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a", "access-b2"],
                       "B's sign-out revokes with B's parked rotation")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-b"], "B's spent refresh token is not sent again")
        XCTAssertEqual(rotations.count, 0)
        let held = await api.getToken()
        XCTAssertNil(held)
        let left = await api.parkedRotationCountForTesting
        XCTAssertEqual(left, 0, "nothing parked once no revocation is pending")
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    // MARK: - A flight is bound to its session (review MUST 2)

    /// A's flight is created; B is installed before the flight's task starts.
    /// The flight was captured with A's refresh token, finds A gone, and sends
    /// nothing. (Up to the first 1.63 draft the task read the refresh token
    /// when it started, and refreshed B under A's label.)
    func test_a_session_change_before_a_flight_starts_never_lets_it_spend_the_new_sessions_token() async throws {
        let started = expectation(description: "A's flight is about to start")
        let gate = Gate()
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-x", "refresh-x")) : .status(500)
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setRefreshStageHookForTesting { stage in
            guard stage == .willStart else { return }
            started.fulfill()
            await gate.wait()
        }

        let refreshA = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [started], timeout: 5)
        await api.updateToken("access-b")
        await api.updateRefreshToken("refresh-b")
        gate.open()

        do {
            _ = try await refreshA.value
            XCTFail("A's caller gets no pair once A is gone")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(SessionRestoreStub.refreshTokensSent().contains("refresh-b"),
                       "an A-labelled flight never spends B's refresh token")
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 0, "nothing sent for a session that is gone")
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertEqual(access, "access-b")
        XCTAssertEqual(refresh, "refresh-b")
        XCTAssertEqual(rotations.count, 0)
    }

    /// A's refresh finishes (installed and written while A was held); B signs
    /// in before A's caller resumes. That caller is not handed A's pair.
    func test_a_session_change_after_a_refresh_finished_keeps_its_pair_from_the_waiting_caller() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-a2", "refresh-a2")) : .status(500)
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setRefreshStageHookForTesting { stage in
            guard stage == .didFinish else { return }
            await api.updateToken("access-b")
            await api.updateRefreshToken("refresh-b")
        }

        do {
            _ = try await api.refreshAccessToken()
            XCTFail("a waiter never receives the pair of a session that changed after the refresh")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(rotations.accessTokens, ["access-a2"], "control: A's refresh was written while A was held")
        let access = await api.getToken()
        XCTAssertEqual(access, "access-b")
    }

    // MARK: - The wait's deadline, cancellation, the network budget (review SHOULD)

    /// The refresh of the session being left does not come back in time. The
    /// revocation stops waiting at the (injected) deadline and stops observing
    /// the flight; its own refresh resends the spent token, the server refuses
    /// it, and the logout goes out once with the access token as it is. The
    /// flight, now superseded, is retired and its answer lands nowhere.
    func test_a_wait_that_times_out_stops_observing_and_revokes_once() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        let refreshOut = expectation(description: "the ordinary refresh is out")
        let waiting = expectation(description: "the revocation waits for it")
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath:
                guard SessionRestoreStub.count(Self.tokenPath) == 1 else { return .status(400, Self.alreadyUsed) }
                refreshOut.fulfill()
                return .held(200, Self.rotated("access-new", "refresh-new"))
            case Self.logoutPath:
                return .status(403, Self.badJWT)
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)
        await api.setSignOutWaitHookForTesting { waiting.fulfill() }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let fence = api.fenceCurrentSession()
        let signOut = Task {
            await api.signOutServer(fence: fence, snapshot: RevocationSnapshot(accessToken: expired, refreshToken: "refresh-a"))
        }
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertEqual(deadlines.fire(APIClient.signOutRefreshWaitNanoseconds), 1, "control: the wait's deadline was armed")
        let removed = await signOut.value

        XCTAssertEqual(removed, expired)
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [expired], "one logout, the token as it was")
        let observers = await api.refreshObserverCountForTesting
        XCTAssertEqual(observers, 0, "the timed-out wait no longer observes the refresh")
        let flights = await api.refreshFlightCountForTesting
        XCTAssertEqual(flights, 0, "the flight of the session left is retired once nothing waits for it")

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        do {
            _ = try await refresh.value
            XCTFail("the late refresh hands its pair to nobody")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 0, "a late rotation with no revocation pending is not kept")
        XCTAssertEqual(rotations.count, 0)
        let held = await api.getToken()
        XCTAssertNil(held)
    }

    /// The task running the sign-out is cancelled while it waits: it stops
    /// observing the flight at once, and stops every deadline it armed.
    func test_a_cancelled_sign_out_stops_observing_the_refresh() async throws {
        let expired = Self.jwt("a", expiresIn: -3_600)
        let refreshOut = expectation(description: "the ordinary refresh is out")
        let waiting = expectation(description: "the revocation waits for it")
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath:
                guard SessionRestoreStub.count(Self.tokenPath) == 1 else { return .status(400, Self.alreadyUsed) }
                refreshOut.fulfill()
                return .held(200, Self.rotated("access-new", "refresh-new"))
            case Self.logoutPath:
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: expired, refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)
        await api.setSignOutWaitHookForTesting { waiting.fulfill() }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let fence = api.fenceCurrentSession()
        let signOut = Task {
            await api.signOutServer(fence: fence, snapshot: RevocationSnapshot(accessToken: expired, refreshToken: "refresh-a"))
        }
        await fulfillment(of: [waiting], timeout: 5)
        signOut.cancel()
        _ = await signOut.value

        let observers = await api.refreshObserverCountForTesting
        XCTAssertEqual(observers, 0, "a cancelled wait no longer observes the refresh")
        XCTAssertEqual(deadlines.armedCount, 0, "every deadline it armed is stopped")
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        _ = try? await refresh.value
    }

    /// A logout that never answers: the revocation ends at its network budget
    /// (an injected deadline), and the sign-out returns.
    func test_the_revocation_stops_at_its_network_budget() async throws {
        let logoutOut = expectation(description: "the logout is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.logoutPath else { return .status(500) }
            logoutOut.fulfill()
            return .held(204, "")
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)

        let signOut = Task {
            await api.signOutServer(fence: api.fenceCurrentSession(),
                                    snapshot: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"))
        }
        await fulfillment(of: [logoutOut], timeout: 5)
        await Self.until { deadlines.armed(APIClient.revocationBudgetNanoseconds) == 1 }
        XCTAssertEqual(deadlines.fire(APIClient.revocationBudgetNanoseconds), 1, "control: the budget was armed")
        let removed = await signOut.value

        XCTAssertEqual(removed, "access-a", "the sign-out ends when the budget runs out")
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 1)
        XCTAssertEqual(deadlines.armedCount, 0)
    }

    // MARK: - Callers of a refresh a sign-out overtook (review SHOULD)

    /// The Watch asks the iPhone for a token; the iPhone signs out while the
    /// refresh is out. The Watch is handed nothing, the iPhone shows no error,
    /// and the cancelled refresh is not read as a refused session.
    func test_a_sign_out_overtaking_the_Watchs_refresh_hands_the_Watch_nothing_and_shows_no_error() async throws {
        let refreshOut = expectation(description: "the refresh for the Watch is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.tokenPath else { return .status(500) }
            refreshOut.fulfill()
            return .held(200, Self.rotated("access-a2", "refresh-a2"))
        }
        let (api, rotations) = await Self.makeAccountClient()
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: api,
            performLaunchSetup: false)
        state.isAuthenticated = true
        state.userId = Self.userA

        let answer = Task { await state.refreshSessionForWatch() }
        await fulfillment(of: [refreshOut], timeout: 5)
        _ = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        let token = await answer.value

        XCTAssertNil(token, "the Watch is handed no token of the session being left")
        XCTAssertNil(state.lastError, "no error shown")
        XCTAssertTrue(state.isAuthenticated, "a cancelled refresh is not a refused session: nothing signs out here")
        XCTAssertEqual(rotations.count, 0)
    }

    /// A cloud refresh (the lease-backed reads the dashboard shows) gets 401s,
    /// and their token refresh is overtaken by a sign-out. The reads end in
    /// `CancellationError`, which shows nothing.
    func test_a_cloud_refresh_whose_token_refresh_a_sign_out_overtakes_shows_no_error() async throws {
        let refreshOut = expectation(description: "the reads' token refresh is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.bearer(request)) {
            case ("/auth/v1/health", _):
                return .status(200, "{}")
            case (Self.tokenPath, _):
                if SessionRestoreStub.count(Self.tokenPath) == 1 { refreshOut.fulfill() }
                return .held(200, Self.rotated("access-a2", "refresh-a2"))
            case (_, "access-a"):
                return .status(401, #"{"code":"PGRST301","message":"JWT expired"}"#)
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeAccountClient()
        let state = AppState(
            runtimeEnvironment: RefreshAfterSessionRestoreTests.refreshOnlyRuntime,
            defaults: UploadOutcomeTests.freshDefaults(),
            api: api,
            performLaunchSetup: false)
        state.isAuthenticated = true
        state.isPaired = true
        state.userId = Self.userA
        XCTAssertEqual(state.refreshRoute, .cloud)

        let refresh = Task {
            await state.dataRefreshManager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        }
        await fulfillment(of: [refreshOut], timeout: 5)
        _ = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await refresh.value

        XCTAssertNil(state.lastError, "no error shown for a read the sign-out overtook")
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "one refresh, shared, and none after the fence")
        XCTAssertFalse(SessionRestoreStub.requests().contains { Self.bearer($0) == "access-a2" },
                       "the left session's new token is sent nowhere")
    }

    // MARK: - Round 3: a resent refresh token, failures for a session left, the 401 paths

    /// The session's refresh token may already be spent: an earlier refresh
    /// with it got no answer. The revocation sends it again. Based on GoTrue's
    /// documented reuse interval and reuse detection, the reuse is answered
    /// with the current pair or refused; either way the sign-out completes
    /// with one logout, and nothing is installed or written.
    func test_a_resent_spent_refresh_token_is_harmless() async throws {
        for reuseAnswersWithTheCurrentPair in [true, false] {
            SessionRestoreStub.reset()
            KeychainHelper.inMemoryStoreForTesting = [:]
            SessionTokenStore.shared.resetForTesting()
            let expired = Self.jwt("a", expiresIn: -3_600)
            SessionRestoreStub.respond { request in
                switch request.url?.path {
                case Self.tokenPath:
                    // The first use reaches the server; its answer never arrives.
                    if SessionRestoreStub.count(Self.tokenPath) == 1 { return .fail(URLError(.networkConnectionLost)) }
                    return reuseAnswersWithTheCurrentPair
                        ? .status(200, Self.rotated("access-current", "refresh-current"))
                        : .status(400, Self.alreadyUsed)
                case Self.logoutPath:
                    return .status(204, "")
                default:
                    return .status(500)
                }
            }
            let (api, rotations) = await Self.makeClient(access: expired, refresh: "refresh-a")
            AppState.persistAuthTokens(access: expired, refresh: "refresh-a")
            let auth = AuthManager(api: api, persistTokens: AppState.persistAuthTokens)
            do {
                _ = try await api.refreshAccessToken()
                XCTFail("control: the first refresh gets no answer")
            } catch {
                XCTAssertTrue(error is URLError, "\(error)")
            }

            await auth.signOut(fence: api.fenceCurrentSession(), snapshot: SessionTokenStore.shared.revocationSnapshot())

            let label = reuseAnswersWithTheCurrentPair ? "reuse answered with the current pair" : "reuse refused"
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a", "refresh-a"],
                           "\(label): the spent token is sent again, once")
            XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 1, "\(label): one logout")
            XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath),
                           [reuseAnswersWithTheCurrentPair ? "access-current" : expired], label)
            XCTAssertEqual(rotations.count, 0, "\(label): nothing handed to onTokenRefreshed")
            let access = await api.getToken()
            XCTAssertNil(access, "\(label): nothing installed")
            XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey), "\(label): nothing written")
            XCTAssertNil(KeychainHelper.load(key: AuthManager.refreshTokenKeychainKey))
        }
    }

    /// The session's refresh is out when the app signs out of it, and the
    /// server refuses it. The session is fenced but not yet removed: the
    /// refusal is a cancellation for the caller, not a session expiry (no
    /// compare-and-clear, nothing for the app to sign out on).
    func test_a_refusal_for_a_fenced_session_is_a_cancellation_not_an_expiry() async throws {
        let refreshOut = expectation(description: "the refresh is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.tokenPath else { return .status(500) }
            refreshOut.fulfill()
            return .held(400, #"{"code":400,"error_code":"refresh_token_not_found","msg":"Invalid Refresh Token"}"#)
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        _ = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)

        do {
            _ = try await refresh.value
            XCTFail("a refused refresh hands nothing back")
        } catch {
            XCTAssertTrue(error is CancellationError,
                          "a fenced session's refused refresh is a cancellation, not an expiry: \(error)")
        }
        let access = await api.getToken()
        XCTAssertEqual(access, "access-a", "the session is left for its sign-out to remove")
    }

    /// The same for a network error that comes back after the sign-out.
    func test_a_network_error_for_a_session_left_meanwhile_is_a_cancellation() async throws {
        let refreshOut = expectation(description: "the refresh is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.tokenPath else { return .status(500) }
            refreshOut.fulfill()
            return .heldFail(URLError(.networkConnectionLost))
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        _ = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)

        do {
            _ = try await refresh.value
            XCTFail("a failed refresh hands nothing back")
        } catch {
            XCTAssertTrue(error is CancellationError,
                          "a network error for a session that was left is a cancellation: \(error)")
        }
    }

    /// A flight is created with refresh-a; before its task starts, the
    /// session's refresh token changes within the same session (an identity
    /// link brings a new pair). The flight spends only what it was created
    /// with: it finds the session changed and sends nothing.
    func test_a_flight_spends_only_the_refresh_token_it_was_created_with() async throws {
        let started = expectation(description: "the flight is about to start")
        let gate = Gate()
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-x", "refresh-x")) : .status(500)
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setRefreshStageHookForTesting { stage in
            guard stage == .willStart else { return }
            started.fulfill()
            await gate.wait()
        }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [started], timeout: 5)
        await api.updateRefreshToken("refresh-linked")
        gate.open()

        do {
            _ = try await refresh.value
            XCTFail("the caller gets no pair once the session's refresh token changed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(SessionRestoreStub.refreshTokensSent().contains("refresh-linked"),
                       "a flight spends only the refresh token it was created with")
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 0)
        let refreshToken = await api.getRefreshToken()
        XCTAssertEqual(refreshToken, "refresh-linked")
        XCTAssertEqual(rotations.count, 0)
    }

    /// A read sent for A gets its 401 after A was signed out of and B signed
    /// in. It is not refreshed and retried with B's token: it ends.
    func test_a_read_for_a_session_left_meanwhile_is_not_retried_with_the_next_ones_token() async throws {
        let readOut = expectation(description: "A's read is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.bearer(request)) {
            case ("/rest/v1/sessions", "access-a"):
                readOut.fulfill()
                return .held(401, #"{"code":"PGRST301","message":"JWT expired"}"#)
            case (Self.tokenPath, _):
                return .status(200, Self.rotated("access-b2", "refresh-b2"))
            default:
                return .status(200, "[]")
            }
        }
        let (api, _) = await Self.makeAccountClient()

        let read = Task { try await api.sessions() }
        await fulfillment(of: [readOut], timeout: 5)
        _ = api.fenceCurrentSession()
        await api.updateToken("access-b")
        await api.updateRefreshToken("refresh-b")
        SessionRestoreStub.releaseHeld(path: "/rest/v1/sessions")

        do {
            _ = try await read.value
            XCTFail("a read for A is never answered with B's data")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 0, "B's refresh token is not spent for A's read")
        XCTAssertFalse(SessionRestoreStub.requests().contains { ["access-b", "access-b2"].contains(Self.bearer($0) ?? "") },
                       "a read for A is never retried with B's token")
    }

    /// Five sessions in a row each start a refresh that never answers, and
    /// each is replaced while it is out. The flight of a session that is gone
    /// is retired (its request cancelled), not kept.
    func test_flights_of_replaced_sessions_are_retired() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .held(200, Self.rotated("access-x", "refresh-x")) : .status(500)
        }
        let (api, _) = await Self.makeClient(access: "access-0", refresh: "refresh-0")

        var callers: [Task<(accessToken: String, refreshToken: String), Error>] = []
        for index in 1...5 {
            callers.append(Task { try await api.refreshAccessToken() })
            await Self.until { SessionRestoreStub.count(Self.tokenPath) == index }
            await api.updateToken("access-\(index)")
            await api.updateRefreshToken("refresh-\(index)")
        }
        let flights = await api.refreshFlightCountForTesting
        XCTAssertEqual(flights, 0, "no flight of a session that is gone is kept")

        // Whatever is still held answers now (a retired request gets nothing).
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        for caller in callers {
            do {
                _ = try await caller.value
                XCTFail("a replaced session's refresh hands its caller nothing")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        let held = await api.getToken()
        XCTAssertEqual(held, "access-5")
    }

    // MARK: - Round 3: nothing restores the session being signed out of

    /// Signing out clears the stored pair at once, while the revoke is still
    /// out: nothing is left for a restore to find.
    func test_signing_out_clears_the_stored_pair_before_the_revoke_answers() async throws {
        let logoutOut = expectation(description: "the logout is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.logoutPath else { return .status(500) }
            logoutOut.fulfill()
            return .held(204, "")
        }
        let (api, _) = await Self.makeAccountClient()
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        let state = Self.signedInState(api: api)

        state.signOut()

        XCTAssertEqual(state.storedToken, "", "the stored pair goes at the sign-out")
        XCTAssertNil(state.storedRefreshToken)
        await fulfillment(of: [logoutOut], timeout: 5)
        SessionRestoreStub.releaseHeld(path: Self.logoutPath)
        await Self.until { !api.hasPendingSignOut }
        XCTAssertFalse(api.hasPendingSignOut)
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-a"])
    }

    /// While the sign-out's revoke is out, no restore runs, even with a pair
    /// stored again meanwhile (written here by hand): the session it would
    /// find is the one being left.
    func test_no_restore_runs_while_a_sign_out_is_still_revoking() async throws {
        let logoutOut = expectation(description: "the logout is out")
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.logoutPath:
                logoutOut.fulfill()
                return .held(204, "")
            case "/auth/v1/user":
                return .status(200, #"{"id":"\#(Self.userA)","email":"a@example.test"}"#)
            case "/rest/v1/profiles":
                return .status(200, #"[{"paired":false,"name":"A","email":"a@example.test"}]"#)
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeAccountClient()
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        let state = Self.signedInState(api: api)
        state.signOut()
        await fulfillment(of: [logoutOut], timeout: 5)

        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        state.restoreSessionIfIdle()
        XCTAssertNil(state.idleSessionRestoreTask, "no restore while a sign-out is still revoking")
        await state.restoreSession()

        XCTAssertEqual(SessionRestoreStub.count("/auth/v1/user"), 0, "nothing restored")
        XCTAssertFalse(state.isAuthenticated)
        SessionRestoreStub.releaseHeld(path: Self.logoutPath)
        await Self.until { !api.hasPendingSignOut }
        state.stopRefreshLoop()
    }

    // MARK: - Round 4: each fence-guarded step is atomic with the fence

    /// The server refuses the refresh; a sign-out comes after the check that
    /// the session is still held and before its tokens would be cleared.
    /// Nothing is cleared and no expiry is recorded: the refusal and the
    /// clear are one step under the fence's lock.
    func test_a_sign_out_between_a_refusal_and_its_clear_clears_nothing() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath
                ? .status(400, #"{"code":400,"error_code":"refresh_token_not_found","msg":"Invalid Refresh Token"}"#)
                : .status(500)
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            if site == .refreshRefusal { _ = api.fenceCurrentSession() }
        }

        do {
            _ = try await api.refreshAccessToken()
            XCTFail("a refused refresh hands nothing back")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertEqual(access, "access-a",
                       "nothing is cleared for a session a sign-out fenced between the check and the clear")
        XCTAssertEqual(refresh, "refresh-a")
    }

    /// A refresh fails for the session still held (no answer), and a sign-out
    /// comes before its caller resumes. The caller gets a cancellation, not
    /// the error, which would be shown.
    func test_a_failure_whose_session_was_signed_out_of_before_its_caller_resumed_is_a_cancellation() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .fail(URLError(.networkConnectionLost)) : .status(500)
        }
        let (api, _) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            if site == .refreshFailureDecided { _ = api.fenceCurrentSession() }
        }

        do {
            _ = try await api.refreshAccessToken()
            XCTFail("a failed refresh hands nothing back")
        } catch {
            XCTAssertTrue(error is CancellationError,
                          "a failure for a session signed out of before its caller resumed is a cancellation: \(error)")
        }
    }

    /// A sign-out comes between a refresh's check and its write. The pair is
    /// not installed or written; it is parked for the revocation.
    func test_a_sign_out_between_a_refreshs_check_and_its_write_writes_nothing() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-new", "refresh-new")) : .status(500)
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            if site == .refreshInstall { _ = api.fenceCurrentSession() }
        }

        do {
            _ = try await api.refreshAccessToken()
            XCTFail("the caller gets no pair of a session signed out of")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(rotations.count, 0, "a sign-out between a refresh's check and its write: nothing is written")
        let access = await api.getToken()
        XCTAssertEqual(access, "access-a", "nothing installed")
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 1, "the pair is kept for the revocation")
    }

    /// An identity link's new pair arrives; a sign-out comes between its check
    /// and its write. Nothing is installed or written. 1.64 (A1b): the server
    /// session the link brought is ended with that pair (nothing here holds
    /// it, and it is not the session held now); the held one is the
    /// sign-out's to end.
    func test_an_identity_link_answered_across_a_sign_out_writes_nothing() async throws {
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.tokenPath: return .status(200, Self.rotated("access-linked", "refresh-linked"))
            case Self.logoutPath: return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: "access-a", refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            if site == .linkInstall { _ = api.fenceCurrentSession() }
        }

        do {
            try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier")
            XCTFail("a link answered across a sign-out is dropped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(rotations.count, 0, "an identity link's pair is never written after a sign-out")
        let access = await api.getToken()
        XCTAssertEqual(access, "access-a")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-linked"],
                       "the link's own new session is ended, never the held one")
        SessionRestoreStub.assertEveryLogoutIsLocal()
        XCTAssertTrue(SessionRestoreStub.refreshTokensSent().isEmpty, "no refresh to end it")
        await Self.assertNoRevocationLeft(api)
    }

    /// A read for a session the iPhone renews gets a 401. While the iPhone is
    /// asked, another session is installed. The renewal's answer still goes
    /// to its caller (1.61), but the read is checked again after that wait,
    /// right before its retry: it is not retried with the new session's token.
    func test_a_read_whose_session_changed_during_its_refresh_is_not_retried() async throws {
        SessionRestoreStub.respond { request in
            switch (request.url?.path, Self.bearer(request)) {
            case ("/rest/v1/sessions", "phone-access"):
                return .status(401, #"{"code":"PGRST301","message":"JWT expired"}"#)
            default:
                return .status(200, "[]")
            }
        }
        let api = APIClient(supabaseURL: Self.base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        _ = await api.beginExternalAuthorizationTransition(generation: 1)
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "phone-access", refreshToken: nil, userID: Self.userA, transitionGeneration: 1,
            renewer: {
                // Another session is installed while the iPhone is asked.
                _ = await api.beginExternalAuthorizationTransition(generation: 2)
                _ = await api.installExternalAuthenticatedSession(
                    accessToken: "other-access", refreshToken: "other-refresh", userID: Self.userA,
                    transitionGeneration: 2)
                return "phone-access-2"
            }
        )

        do {
            _ = try await api.sessions()
            XCTFail("a read for the session that changed is not answered")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(SessionRestoreStub.requests().contains { Self.bearer($0) == "other-access" },
                       "a read is never retried with the token of a session installed during its refresh")
    }

    /// Each rotation is written (under the fence's lock) and then announced
    /// to the Watch (outside it), in that order.
    func test_a_rotation_is_written_and_then_announced() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-new", "refresh-new")) : .status(500)
        }
        let api = APIClient(supabaseURL: Self.base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        await api.updateToken("access-a")
        await api.updateRefreshToken("refresh-a")
        let log = EventLog()
        await api.setTokenRefreshHandler { access, _ in log.add("write \(access)") }
        await api.setTokenRotationObserver { access in log.add("announce \(access)") }

        _ = try await api.refreshAccessToken()

        XCTAssertEqual(log.entries, ["write access-new", "announce access-new"])
    }

    /// The rotation observer runs outside the sign-out fence's lock, so it may
    /// use the fence API (read it, fence, release) on the same thread. The
    /// fence's lock is a non-recursive NSLock: if a later change moved the
    /// announce under it, this observer would deadlock. Bounded, so that
    /// regression fails here in 5 s instead of hanging CI (A1 review note).
    /// The observer's own fence is a sign-out, so the refresh's caller then
    /// gets a cancellation, not the pair: that is asserted too.
    func test_a_rotation_observer_may_use_the_fence_api_without_deadlocking() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.tokenPath ? .status(200, Self.rotated("access-new", "refresh-new")) : .status(500)
        }
        let api = APIClient(supabaseURL: Self.base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        await api.updateToken("access-a")
        await api.updateRefreshToken("refresh-a")
        let log = EventLog()
        await api.setTokenRefreshHandler { access, _ in log.add("write \(access)") }
        await api.setTokenRotationObserver { access in
            let before = api.signOutFenceValue
            let pendingBefore = api.hasPendingSignOut
            let fence = api.fenceCurrentSession()
            let pendingDuring = api.hasPendingSignOut
            api.releaseFence(fence)
            log.add("announce \(access) fence \(before)->\(fence) pending \(pendingBefore)/\(pendingDuring)/\(api.hasPendingSignOut)")
        }

        let finished = expectation(description: "the refresh returns")
        let refresh = Task {
            do {
                _ = try await api.refreshAccessToken()
                log.add("refresh returned the pair")
            } catch {
                log.add("refresh threw \(type(of: error))")
            }
            finished.fulfill()
        }
        defer { refresh.cancel() }
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertEqual(log.entries, [
            "write access-new",
            "announce access-new fence 0->1 pending false/true/false",
            "refresh threw CancellationError",
        ])
    }

    /// A request a sign-out or a new sign-in overtook shows nothing; any other
    /// failure shows its message.
    func test_a_cancelled_request_shows_no_error() {
        XCTAssertNil(AppState.shownError(for: CancellationError(), "Swift.CancellationError error 1."),
                     "a cancellation is never shown")
        XCTAssertEqual(AppState.shownError(for: URLError(.timedOut), "could not save"), "could not save")
    }

    #if os(macOS)
    /// 1.64 (SEN-1): a change refused because the session cannot be renewed
    /// while a keychain dialog is up. It is lost, so the user is told.
    func test_aChangeRefusedBecauseOfAKeychainDialog_saysSo() {
        let error = SessionRefreshPostponed()
        XCTAssertEqual(AppState.shownError(for: error, L10n.advanced.trackGitSaveFailed(error.localizedDescription)),
                       L10n.advanced.trackGitSaveFailed(L10n.auth.errorKeychainDialogOpen))
    }
    #endif

    // MARK: - 1.64 (A1b): an identity link ends the server session it replaced
    //
    // A link (Google or GitHub through the PKCE grant, Apple through the
    // id_token grant) answers with the pair of a new server session. Up to
    // 1.63 the client installed it and nothing ended the session it replaced;
    // since Sign Out ends this device's session only, that one stayed on the
    // server. Tokens here: A (session s-a), A2 (a rotation of A, same session),
    // L (the link's new session, s-l).

    /// Every link cleanup finished and let go of what it held: no revocation
    /// still counted, no flight still referenced. A leaked count would keep
    /// every later stale refresh answer parked.
    private static func assertNoRevocationLeft(_ api: APIClient, file: StaticString = #filePath, line: UInt = #line) async {
        let revocations = await api.activeRevocationCountForTesting
        let references = await api.revocationFlightReferenceCountForTesting
        XCTAssertEqual(revocations, 0, "a revocation is still counted", file: file, line: line)
        XCTAssertEqual(references, 0, "a flight is still referenced", file: file, line: line)
    }

    /// The new pair is written, then announced, and only then is the session
    /// it replaced ended, with that session's own token.
    func test_a_PKCE_link_ends_the_session_it_replaced_after_writing_and_announcing_the_new_one() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        let log = EventLog()
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _):
                log.add("logout \(Self.bearer(request) ?? "")")
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a", log: log)

        try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier")

        XCTAssertEqual(SessionRestoreStub.paths(), [Self.tokenPath, Self.logoutPath])
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA], "the replaced session, never the new one")
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertEqual(access, accessL)
        XCTAssertEqual(refresh, "refresh-l")
        XCTAssertEqual(log.entries, ["write \(accessL)", "announce \(accessL)", "logout \(accessA)"],
                       "the new pair is written and announced before the old session ends")
        XCTAssertEqual(rotations.accessTokens, [accessL])
        XCTAssertTrue(SessionRestoreStub.refreshTokensSent().isEmpty, "a fresh token is ended without a refresh")
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    func test_an_Apple_link_ends_the_session_it_replaced() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.idTokenGrant): return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _): return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")

        try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")

        let linkRequests = SessionRestoreStub.requests().filter { $0.url?.query == Self.idTokenGrant }
        XCTAssertEqual(linkRequests.count, 1)
        XCTAssertEqual(linkRequests.first.flatMap { Self.bearer($0) }, accessA, "sent with the held token")
        let body = linkRequests.first.flatMap { Self.jsonBody($0) }
        XCTAssertEqual(body?["provider"] as? String, "apple")
        XCTAssertEqual(body?["id_token"] as? String, "apple-identity-token")
        XCTAssertEqual(body?["nonce"] as? String, "nonce")
        XCTAssertEqual(body?["link_identity"] as? Bool, true)
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA])
        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// Nothing is ended when the link kept the session, or when either
    /// session cannot be named (unknown is not different), or when the answer
    /// brought no refresh token (the replaced one is still held and used).
    func test_a_link_that_keeps_its_session_or_cannot_name_it_ends_nothing() async throws {
        struct Case {
            let label: String
            let held: String
            let answerAccess: String
            let answerRefresh: String?
        }
        let (accessA, _, accessL) = Self.linkTokens()
        let cases = [
            Case(label: "the answer names the same session", held: accessA,
                 answerAccess: Self.jwt("a", expiresIn: 5_400, session: "s-a"), answerRefresh: "refresh-l"),
            Case(label: "the answer names no session", held: accessA,
                 answerAccess: Self.jwt("a", expiresIn: 3_600), answerRefresh: "refresh-l"),
            Case(label: "the held token is not a JWT", held: "access-a",
                 answerAccess: accessL, answerRefresh: "refresh-l"),
            Case(label: "the answer has no refresh token", held: accessA,
                 answerAccess: accessL, answerRefresh: nil),
        ]
        for testCase in cases {
            SessionRestoreStub.reset()
            let body: String
            if let answerRefresh = testCase.answerRefresh {
                body = Self.rotated(testCase.answerAccess, answerRefresh)
            } else {
                body = "{\"access_token\":\"\(testCase.answerAccess)\"}"
            }
            SessionRestoreStub.respond { request in
                switch (request.url?.path, request.url?.query) {
                case (Self.tokenPath, Self.pkceGrant): return .status(200, body)
                case (Self.logoutPath, _): return .status(204, "")
                default: return .status(500)
                }
            }
            let (api, _) = await Self.makeClient(access: testCase.held, refresh: "refresh-a")

            try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier")

            let access = await api.getToken()
            let refresh = await api.getRefreshToken()
            XCTAssertEqual(access, testCase.answerAccess, "\(testCase.label): installed")
            XCTAssertEqual(refresh, testCase.answerRefresh ?? "refresh-a", testCase.label)
            XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0, "\(testCase.label): nothing ended")
        }
    }

    func test_which_link_answers_leave_a_session_to_end() {
        let (accessA, _, accessL) = Self.linkTokens()
        let noSession = Self.jwt("a", expiresIn: 3_600)

        XCTAssertEqual(APIClient.jwtSessionID(accessA), "s-a")
        XCTAssertNil(APIClient.jwtSessionID("access-a"), "not a JWT")
        XCTAssertNil(APIClient.jwtSessionID(noSession), "no session_id claim")
        XCTAssertNil(APIClient.jwtSessionID(Self.jwt("a", expiresIn: 3_600, session: "")), "an empty session_id")

        func pair(_ json: String) -> RevocationSnapshot { APIClient.linkAnswerPair(Data(json.utf8)) }
        let none = RevocationSnapshot(accessToken: nil, refreshToken: nil)
        XCTAssertEqual(pair(#"{"access_token":"x","refresh_token":"r"}"#), RevocationSnapshot(accessToken: "x", refreshToken: "r"))
        XCTAssertEqual(pair("{}"), none)
        XCTAssertEqual(pair(#"{"access_token":"","refresh_token":""}"#), none, "empty reads as none")
        XCTAssertEqual(pair(#"{"access_token":42,"refresh_token":"r"}"#), RevocationSnapshot(accessToken: nil, refreshToken: "r"),
                       "a field that is not a string reads as none, and the other is still read")
        XCTAssertEqual(pair("not json"), none)
        XCTAssertEqual(pair(#"{"access_token":"x","refresh_token":"r","user":{"email":"x"}}"#),
                       RevocationSnapshot(accessToken: "x", refreshToken: "r"), "a user this client cannot decode is not read")

        let replaced = RevocationSnapshot(accessToken: accessA, refreshToken: "refresh-a")
        let installed = RevocationSnapshot(accessToken: accessL, refreshToken: "refresh-l")
        XCTAssertEqual(APIClient.sessionLeftByLink(replaced: replaced, installed: installed), replaced, "control: ended")
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: RevocationSnapshot(accessToken: nil, refreshToken: "refresh-a"),
                                                 installed: installed), "no access token was held")
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: replaced,
                                                 installed: RevocationSnapshot(accessToken: nil, refreshToken: "refresh-l")))
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: replaced,
                                                 installed: RevocationSnapshot(accessToken: accessL, refreshToken: nil)),
                     "no refresh token in the answer: the replaced one is still held")
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: replaced,
                                                 installed: RevocationSnapshot(accessToken: accessL, refreshToken: "refresh-a")),
                     "the replaced refresh token is still held")
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: RevocationSnapshot(accessToken: "access-a", refreshToken: "refresh-a"),
                                                 installed: installed), "the replaced session cannot be named")
        XCTAssertNil(APIClient.sessionLeftByLink(replaced: replaced,
                                                 installed: RevocationSnapshot(accessToken: noSession, refreshToken: "refresh-l")),
                     "the new session cannot be named")
        XCTAssertNil(APIClient.sessionLeftByLink(
            replaced: replaced,
            installed: RevocationSnapshot(accessToken: Self.jwt("a", expiresIn: 5_400, session: "s-a"), refreshToken: "refresh-l")),
                     "the same session")
        let noRefresh = RevocationSnapshot(accessToken: accessA, refreshToken: nil)
        XCTAssertEqual(APIClient.sessionLeftByLink(replaced: noRefresh, installed: installed), noRefresh,
                       "a replaced session with no refresh token is ended with its access token")

        let dropped = RevocationSnapshot(accessToken: accessL, refreshToken: "refresh-l")
        XCTAssertEqual(APIClient.sessionDroppedByLink(dropped, heldAccessToken: nil), dropped, "nothing held: ended")
        XCTAssertNil(APIClient.sessionDroppedByLink(dropped, heldAccessToken: accessL), "the token held now")
        XCTAssertNil(APIClient.sessionDroppedByLink(dropped, heldAccessToken: Self.jwt("a", expiresIn: 7_200, session: "s-l")),
                     "the session held now")
        XCTAssertEqual(APIClient.sessionDroppedByLink(dropped, heldAccessToken: accessA), dropped, "another session held: ended")
        XCTAssertEqual(APIClient.sessionDroppedByLink(dropped, heldAccessToken: "access-b"), dropped,
                       "the held session cannot be named: ended")
        let unnamed = RevocationSnapshot(accessToken: "access-linked", refreshToken: "refresh-linked")
        XCTAssertEqual(APIClient.sessionDroppedByLink(unnamed, heldAccessToken: accessA), unnamed,
                       "the dropped session cannot be named: ended")
        XCTAssertNil(APIClient.sessionDroppedByLink(RevocationSnapshot(accessToken: nil, refreshToken: "refresh-l"),
                                                    heldAccessToken: accessA), "no access token to end it with")
    }

    /// The Apple path, with a sign-out between its check and its write: the
    /// link's own new session is ended; the held one is the sign-out's.
    func test_an_Apple_link_answered_across_a_sign_out_ends_its_own_new_session() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.idTokenGrant): return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _): return .status(204, "")
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            if site == .linkInstall { _ = api.fenceCurrentSession() }
        }

        do {
            try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")
            XCTFail("a link answered across a sign-out is dropped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessL])
        let access = await api.getToken()
        XCTAssertEqual(access, accessA, "nothing installed")
        XCTAssertEqual(rotations.count, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    /// Another session (B) is installed while the link is out. The link's
    /// pair is dropped and its own new session ended; B is never touched.
    func test_a_link_answered_after_another_sign_in_ends_only_its_own_new_session() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        let accessB = Self.jwt("b", expiresIn: 3_600, session: "s-b")
        let linkOut = expectation(description: "the link's exchange is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                linkOut.fulfill()
                return .held(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")

        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        await fulfillment(of: [linkOut], timeout: 5)
        await api.updateToken(accessB)
        await api.updateRefreshToken("refresh-b")
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)

        do {
            try await link.value
            XCTFail("a link answered for a session that was replaced is dropped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessL], "the link's own session only")
        let access = await api.getToken()
        let refresh = await api.getRefreshToken()
        XCTAssertEqual(access, accessB, "B is untouched")
        XCTAssertEqual(refresh, "refresh-b")
        XCTAssertEqual(rotations.count, 0)
        XCTAssertFalse(SessionRestoreStub.requests().contains { Self.bearer($0) == accessB }, "B's token is sent nowhere")
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    /// A dropped pair that belongs to the session held now (the link made no
    /// session of its own) is not ended: that would sign this device out.
    func test_a_dropped_link_pair_of_the_session_held_now_is_not_ended() async throws {
        let (accessA, _, _) = Self.linkTokens()
        let accessB = Self.jwt("b", expiresIn: 3_600, session: "s-b")
        let answeredB = Self.jwt("b", expiresIn: 7_200, session: "s-b")
        let linkOut = expectation(description: "the link's exchange is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                linkOut.fulfill()
                return .held(200, Self.rotated(answeredB, "refresh-b2"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")

        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        await fulfillment(of: [linkOut], timeout: 5)
        await api.updateToken(accessB)
        await api.updateRefreshToken("refresh-b")
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)

        do {
            try await link.value
            XCTFail("a link answered for a session that was replaced is dropped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0, "the session held now is not ended")
        let access = await api.getToken()
        XCTAssertEqual(access, accessB)
    }

    /// The session's refresh lands while the link is out. The pair ended is
    /// the rotated one, read when the link installs, not the one held when
    /// the link was sent (whose refresh token is spent).
    func test_a_rotation_while_the_link_is_out_is_the_pair_ended() async throws {
        let (accessA, accessA2, accessL) = Self.linkTokens()
        let linkOut = expectation(description: "the link's exchange is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                linkOut.fulfill()
                return .held(200, Self.rotated(accessL, "refresh-l"))
            case (Self.tokenPath, Self.refreshGrant):
                return .status(200, Self.rotated(accessA2, "refresh-a2"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")

        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        await fulfillment(of: [linkOut], timeout: 5)
        _ = try await api.refreshAccessToken()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        try await link.value

        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA2], "the rotated pair, not A")
        XCTAssertEqual(rotations.accessTokens, [accessA2, accessL])
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"], "no second refresh")
        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// A refresh of the replaced session is out when the link installs. The
    /// cleanup is bound to it and counted in the same step, so its answer,
    /// which can no longer be installed, is parked for the cleanup and used
    /// to end that session; its caller gets nothing.
    func test_a_refresh_still_out_when_a_link_installs_is_waited_for_and_its_pair_ended() async throws {
        let (accessA, accessA2, accessL) = Self.linkTokens()
        let refreshOut = expectation(description: "the refresh of the session being replaced is out")
        let waiting = expectation(description: "the link's cleanup waits for it")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.refreshGrant):
                refreshOut.fulfill()
                return .held(200, Self.rotated(accessA2, "refresh-a2"))
            case (Self.tokenPath, Self.pkceGrant):
                return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)
        await api.setSignOutWaitHookForTesting { waiting.fulfill() }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0, "nothing is ended while that refresh is out")
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        try await link.value

        do {
            _ = try await refresh.value
            XCTFail("the refresh's caller gets no pair of the session the link replaced")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA2], "ended with the refresh's pair")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"], "its spent refresh token is not sent again")
        XCTAssertEqual(rotations.accessTokens, [accessL], "the refresh's pair is never written")
        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        let parked = await api.parkedRotationCountForTesting
        let flights = await api.refreshFlightCountForTesting
        let observers = await api.refreshObserverCountForTesting
        XCTAssertEqual(parked, 0)
        XCTAssertEqual(flights, 0)
        XCTAssertEqual(observers, 0)
        XCTAssertEqual(deadlines.armedCount, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    /// As above, and a sign-out of the link's session reaches the client while
    /// the cleanup waits. The sign-out's new epoch does not retire the refresh
    /// the cleanup is bound to, and does not clear the pair it parks: each
    /// session is ended once, with its own pair.
    func test_a_sign_out_while_a_link_cleanup_waits_ends_both_sessions_once() async throws {
        let (accessA, accessA2, accessL) = Self.linkTokens()
        let refreshOut = expectation(description: "the refresh of the session being replaced is out")
        let waiting = expectation(description: "the link's cleanup waits for it")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.refreshGrant):
                refreshOut.fulfill()
                return .held(200, Self.rotated(accessA2, "refresh-a2"))
            case (Self.tokenPath, Self.pkceGrant):
                return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)
        await api.setSignOutWaitHookForTesting { waiting.fulfill() }

        let refresh = Task { try await api.refreshAccessToken() }
        await fulfillment(of: [refreshOut], timeout: 5)
        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        await fulfillment(of: [waiting], timeout: 5)
        let removed = await api.signOutServer(fence: api.fenceCurrentSession(),
                                              snapshot: RevocationSnapshot(accessToken: accessL, refreshToken: "refresh-l"))
        XCTAssertEqual(removed, accessL, "control: the sign-out took the link's session")
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        try await link.value

        do {
            _ = try await refresh.value
            XCTFail("the refresh's caller gets no pair of a session that is gone")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessL, accessA2],
                       "the sign-out ends L; the link's cleanup ends A with the refresh's pair")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"])
        let access = await api.getToken()
        XCTAssertNil(access)
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    /// The link's caller is cancelled once the answer is in. The new pair is
    /// still installed, and the cleanup runs in a task of its own: its logout
    /// is answered 401 and still gets its one refresh and one retry.
    func test_a_link_ends_the_replaced_session_even_when_its_caller_is_cancelled() async throws {
        let (accessA, accessA2, accessL) = Self.linkTokens()
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.tokenPath, Self.refreshGrant):
                return .status(200, Self.rotated(accessA2, "refresh-a2"))
            case (Self.logoutPath, _):
                return Self.bearer(request) == accessA ? .status(401, Self.unauthorized) : .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        await api.setFenceCheckHookForTesting { site in
            // The link's own task: its caller goes away once the answer is in.
            if site == .linkInstall { _ = withUnsafeCurrentTask { $0?.cancel() } }
        }

        let link = Task { try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier") }
        try await link.value

        XCTAssertTrue(link.isCancelled, "control: the caller was cancelled")
        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA, accessA2],
                       "the caller's cancellation does not reach the cleanup")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"])
        SessionRestoreStub.assertEveryLogoutIsLocal()
        await Self.assertNoRevocationLeft(api)
    }

    /// A logout that never answers: the cleanup ends at the revocation's
    /// network budget, and the link returns.
    func test_a_link_cleanup_without_an_answer_ends_at_the_revocation_budget() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        let logoutOut = expectation(description: "the logout of the replaced session is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.pkceGrant):
                return .status(200, Self.rotated(accessL, "refresh-l"))
            case (Self.logoutPath, _):
                logoutOut.fulfill()
                return .held(204, "")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        let deadlines = ManualDeadlines()
        await api.setDeadlineTriggerForTesting(deadlines.trigger)
        let finished = expectation(description: "the link returns")

        let outcome = EventLog()
        let link = Task {
            defer { finished.fulfill() }
            do {
                try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier")
                outcome.add("linked")
            } catch {
                outcome.add("threw \(type(of: error))")
            }
        }
        defer { link.cancel() }
        await fulfillment(of: [logoutOut], timeout: 5)
        await Self.until { deadlines.armed(APIClient.revocationBudgetNanoseconds) == 1 }
        XCTAssertEqual(deadlines.fire(APIClient.revocationBudgetNanoseconds), 1, "control: the budget was armed")
        // Through the expectation only: if the cleanup ignored its budget, the
        // link would never return, and a bare await would hang the run.
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(outcome.entries, ["linked"])

        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 1)
        XCTAssertEqual(deadlines.armedCount, 0)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// The Apple link goes through `sendAuthorizedAuthRequest`: an expired
    /// token is refreshed before it is sent. Up to 1.63 it was sent as it was
    /// and refused.
    func test_an_Apple_link_with_an_expired_token_refreshes_first() async throws {
        let (_, accessA2, accessL) = Self.linkTokens()
        let expiredA = Self.jwt("a", expiresIn: -3_600, session: "s-a")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.refreshGrant):
                return .status(200, Self.rotated(accessA2, "refresh-a2"))
            case (Self.tokenPath, Self.idTokenGrant):
                return Self.bearer(request) == accessA2
                    ? .status(200, Self.rotated(accessL, "refresh-l"))
                    : .status(403, Self.badJWT)
            case (Self.logoutPath, _):
                return .status(204, "")
            default:
                return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: expiredA, refresh: "refresh-a")

        try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")

        XCTAssertEqual(Self.grantTypes(), [Self.refreshGrant, Self.idTokenGrant], "the refresh goes first")
        XCTAssertEqual(Self.bearers(Self.idTokenGrant), [accessA2])
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA2], "the replaced session, as rotated")
        XCTAssertEqual(rotations.accessTokens, [accessA2, accessL])
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"])
        let access = await api.getToken()
        XCTAssertEqual(access, accessL)
        SessionRestoreStub.assertEveryLogoutIsLocal()
    }

    /// A refused bearer (403 `bad_jwt`, or 401) gets one refresh and the same
    /// request once more, with the same identity token and nonce.
    func test_an_Apple_link_whose_token_is_refused_is_refreshed_once_and_sent_once_more() async throws {
        let (accessA, accessA2, accessL) = Self.linkTokens()
        for (status, refusal) in [(403, Self.badJWT), (401, Self.unauthorized)] {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { request in
                switch (request.url?.path, request.url?.query) {
                case (Self.tokenPath, Self.refreshGrant):
                    return .status(200, Self.rotated(accessA2, "refresh-a2"))
                case (Self.tokenPath, Self.idTokenGrant):
                    return Self.bearer(request) == accessA2
                        ? .status(200, Self.rotated(accessL, "refresh-l"))
                        : .status(status, refusal)
                case (Self.logoutPath, _):
                    return .status(204, "")
                default:
                    return .status(500)
                }
            }
            let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")

            try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")

            let linkRequests = SessionRestoreStub.requests().filter { $0.url?.query == Self.idTokenGrant }
            XCTAssertEqual(linkRequests.compactMap { Self.bearer($0) }, [accessA, accessA2], "\(status): one resend")
            XCTAssertEqual(linkRequests.count, 2, "\(status)")
            if linkRequests.count == 2 {
                XCTAssertNotNil(Self.jsonBody(linkRequests[0]), "\(status)")
                XCTAssertEqual(Self.jsonBody(linkRequests[0]), Self.jsonBody(linkRequests[1]),
                               "\(status): the same identity token and nonce")
            }
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-a"], "\(status): one refresh")
            XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA2], "\(status)")
            let access = await api.getToken()
            XCTAssertEqual(access, accessL, "\(status)")
            SessionRestoreStub.assertEveryLogoutIsLocal()
        }
    }

    func test_an_Apple_link_refused_for_another_reason_is_neither_retried_nor_followed_by_a_logout() async throws {
        let (accessA, _, _) = Self.linkTokens()
        let refusal = #"{"code":422,"error_code":"identity_already_exists","msg":"Identity is already linked to another user"}"#
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.idTokenGrant): return .status(422, refusal)
            default: return .status(500)
            }
        }
        let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")

        do {
            try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")
            XCTFail("a refused link throws")
        } catch {
            XCTAssertEqual(error as? APIError, .httpError(status: 422, body: refusal))
        }
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "no refresh, no resend")
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0)
        let access = await api.getToken()
        XCTAssertEqual(access, accessA)
        XCTAssertEqual(rotations.count, 0)
    }

    /// Only the tokens are read. Up to 1.63 the whole answer was decoded, so a
    /// `user` this client could not decode lost the pair: the PKCE path threw,
    /// the Apple path skipped it, and the session the server had issued
    /// stayed with nothing to end it.
    func test_a_link_answer_whose_user_does_not_decode_still_installs_and_ends_the_replaced_session() async throws {
        let (accessA, _, accessL) = Self.linkTokens()
        let answer = "{\"access_token\":\"\(accessL)\",\"refresh_token\":\"refresh-l\",\"user\":{\"email\":\"x\"}}"
        for path in LinkPath.allCases {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { request in
                switch (request.url?.path, request.url?.query) {
                case (Self.tokenPath, Self.pkceGrant), (Self.tokenPath, Self.idTokenGrant): return .status(200, answer)
                case (Self.logoutPath, _): return .status(204, "")
                default: return .status(500)
                }
            }
            let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")

            try await Self.link(api, via: path)

            let access = await api.getToken()
            XCTAssertEqual(access, accessL, "\(path): installed")
            XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), [accessA], "\(path)")
            SessionRestoreStub.assertEveryLogoutIsLocal()
        }
    }

    /// A 2xx without an access token installs and ends nothing: the PKCE path
    /// throws, as up to 1.63; the Apple path returns (linked on the server),
    /// unless the session changed while it was out.
    func test_a_link_answer_without_an_access_token_installs_and_ends_nothing() async throws {
        let (accessA, _, _) = Self.linkTokens()
        for body in ["{}", #"{"access_token":""}"#, "not json", #"{"refresh_token":"r"}"#] {
            for path in LinkPath.allCases {
                SessionRestoreStub.reset()
                SessionRestoreStub.respond { request in
                    switch (request.url?.path, request.url?.query) {
                    case (Self.tokenPath, Self.pkceGrant), (Self.tokenPath, Self.idTokenGrant): return .status(200, body)
                    case (Self.logoutPath, _): return .status(204, "")
                    default: return .status(500)
                    }
                }
                let (api, rotations) = await Self.makeClient(access: accessA, refresh: "refresh-a")

                do {
                    try await Self.link(api, via: path)
                    XCTAssertEqual(path, .apple, "\(body): the PKCE path has nothing to install")
                } catch {
                    XCTAssertEqual(path, .pkce, "\(body): \(error)")
                    XCTAssertEqual(error as? APIError, .invalidResponse, "\(body)")
                }
                XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0, "\(path) \(body)")
                let access = await api.getToken()
                XCTAssertEqual(access, accessA, "\(path) \(body)")
                XCTAssertEqual(rotations.count, 0, "\(path) \(body)")
            }
        }

        // The Apple path, signed out of while its answer was out.
        SessionRestoreStub.reset()
        let linkOut = expectation(description: "the Apple link is out")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, request.url?.query) {
            case (Self.tokenPath, Self.idTokenGrant):
                linkOut.fulfill()
                return .held(200, "{}")
            default:
                return .status(500)
            }
        }
        let (api, _) = await Self.makeClient(access: accessA, refresh: "refresh-a")
        let link = Task { try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce") }
        await fulfillment(of: [linkOut], timeout: 5)
        _ = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        do {
            try await link.value
            XCTFail("an answer for a session signed out of is dropped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0)
    }

    // MARK: - Helpers

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func add(_ event: String) { lock.lock(); events.append(event); lock.unlock() }
        var entries: [String] { lock.lock(); defer { lock.unlock() }; return events }
    }


    /// An app signed in to account A over `api`, launch setup off.
    private static func signedInState(api: APIClient) -> AppState {
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: api,
            performLaunchSetup: false)
        state.isAuthenticated = true
        state.userId = userA
        return state
    }


    private static let userA = "00000000-0000-0000-0000-0000000000a1"

    /// A client holding account A's session as a sign-in leaves it (user id
    /// set), with each rotation it would persist recorded.
    private static func makeAccountClient() async -> (APIClient, Rotations) {
        let api = APIClient(supabaseURL: base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "access-a", refreshToken: "refresh-a", userID: userA, transitionGeneration: 0)
        let rotations = Rotations()
        await api.setTokenRefreshHandler { rotations.record($0, $1) }
        return (api, rotations)
    }

    /// Deadlines the test fires by hand instead of waiting for them.
    final class ManualDeadlines: @unchecked Sendable {
        private struct Armed {
            let id: Int
            let nanoseconds: UInt64
            let fire: @Sendable () -> Void
        }
        private let lock = NSLock()
        private var armedDeadlines: [Armed] = []
        private var lastID = 0

        var trigger: APIClient.DeadlineTrigger {
            { [self] nanoseconds, fire in
                lock.lock()
                lastID += 1
                let id = lastID
                armedDeadlines.append(Armed(id: id, nanoseconds: nanoseconds, fire: fire))
                lock.unlock()
                return { [self] in
                    lock.lock()
                    armedDeadlines.removeAll { $0.id == id }
                    lock.unlock()
                }
            }
        }

        var armedCount: Int { lock.lock(); defer { lock.unlock() }; return armedDeadlines.count }

        func armed(_ nanoseconds: UInt64) -> Int {
            lock.lock(); defer { lock.unlock() }
            return armedDeadlines.filter { $0.nanoseconds == nanoseconds }.count
        }

        /// Fires every armed deadline of that length; returns how many.
        @discardableResult
        func fire(_ nanoseconds: UInt64) -> Int {
            lock.lock()
            let due = armedDeadlines.filter { $0.nanoseconds == nanoseconds }
            armedDeadlines.removeAll { $0.nanoseconds == nanoseconds }
            lock.unlock()
            due.forEach { $0.fire() }
            return due.count
        }
    }

    /// Holds whoever waits until the test opens it.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func open() {
            lock.lock()
            isOpen = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private static func until(seconds: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }


    final class Rotations: @unchecked Sendable {
        private let lock = NSLock()
        private var pairs: [(access: String, refresh: String)] = []
        func record(_ access: String, _ refresh: String) { lock.lock(); pairs.append((access, refresh)); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return pairs.count }
        var accessTokens: [String] { lock.lock(); defer { lock.unlock() }; return pairs.map { $0.access } }
    }

    final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [(access: String, refresh: String?)] = []
        func record(_ access: String, _ refresh: String?) { lock.lock(); writes.append((access, refresh)); lock.unlock() }
        var accessTokens: [String] { lock.lock(); defer { lock.unlock() }; return writes.map { $0.access } }
    }

    /// A client holding the session `access`/`refresh`, installed before any
    /// sign-out, with each rotation it would persist recorded. 1.64 (A1b):
    /// with a `log`, each write is logged (`write X`) and so is each
    /// announcement to the Watch (`announce X`).
    private static func makeClient(access: String, refresh: String?, log: EventLog? = nil) async -> (APIClient, Rotations) {
        let api = APIClient(supabaseURL: base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        await api.updateToken(access)
        await api.updateRefreshToken(refresh)
        let rotations = Rotations()
        await api.setTokenRefreshHandler { newAccess, newRefresh in
            rotations.record(newAccess, newRefresh)
            log?.add("write \(newAccess)")
        }
        if let log {
            await api.setTokenRotationObserver { log.add("announce \($0)") }
        }
        return (api, rotations)
    }

    /// 1.64 (A1b): session A's access token, a rotation of it (same session,
    /// a later `exp`), and the access token of the new session a link brings.
    private static func linkTokens() -> (a: String, a2: String, l: String) {
        (jwt("a", expiresIn: 3_600, session: "s-a"),
         jwt("a", expiresIn: 7_200, session: "s-a"),
         jwt("a", expiresIn: 3_600, session: "s-l"))
    }

    /// 1.64 (A1b): the two ways an identity is linked on the iPhone.
    private enum LinkPath: CaseIterable { case pkce, apple }

    private static func link(_ api: APIClient, via path: LinkPath) async throws {
        switch path {
        case .pkce: try await api.exchangeOAuthCodeForLink(code: "code", codeVerifier: "verifier")
        case .apple: try await api.linkAppleIdentity(identityToken: "apple-identity-token", nonce: "nonce")
        }
    }

    /// 1.64 (A1b): the query (`grant_type=…`) of each `/auth/v1/token`
    /// request, in order.
    private static func grantTypes() -> [String] {
        SessionRestoreStub.requests()
            .filter { $0.url?.path == tokenPath }
            .map { $0.url?.query ?? "" }
    }

    /// 1.64 (A1b): the bearer of each `/auth/v1/token` request with that query.
    private static func bearers(_ grant: String) -> [String] {
        SessionRestoreStub.requests()
            .filter { $0.url?.path == tokenPath && $0.url?.query == grant }
            .compactMap { bearer($0) }
    }

    /// 1.64 (A1b): a request's JSON body.
    private static func jsonBody(_ request: URLRequest) -> NSDictionary? {
        guard let body = request.httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? NSDictionary
    }

    private static func rotated(_ access: String, _ refresh: String) -> String {
        "{\"access_token\":\"\(access)\",\"refresh_token\":\"\(refresh)\"}"
    }

    private static func bearer(_ request: URLRequest) -> String? {
        request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
    }

    private static func refreshToken(in request: URLRequest) -> String? {
        guard
            let body = request.httpBody,
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { return nil }
        return object["refresh_token"] as? String
    }

    /// An unsigned, made-up JWT whose `exp` is `seconds` from now. 1.64 (A1b):
    /// with `session`, it also names that server session (`session_id`).
    private static func jwt(_ subject: String, expiresIn seconds: TimeInterval, session: String? = nil) -> String {
        func b64(_ json: String) -> String {
            Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let exp = Int(Date().addingTimeInterval(seconds).timeIntervalSince1970)
        let sessionClaim = session.map { ",\"session_id\":\"\($0)\"" } ?? ""
        let payload = "{\"sub\":\"\(subject)\",\"exp\":\(exp)\(sessionClaim)}"
        return "\(b64(#"{"alg":"ES256","typ":"JWT"}"#)).\(b64(payload)).signature"
    }
}
