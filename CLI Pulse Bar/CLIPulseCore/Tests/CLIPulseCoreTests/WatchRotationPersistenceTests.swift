// 1.64 (P2-7): the Watch writes each rotation of its own session.
//
// Up to 1.63 the Watch set no token handler on its API client. A refresh of a
// session the Watch signed in to on its own (a code sent by email) rotated the
// refresh token on the server and in the client's memory only. The Keychain
// kept the spent one, the next launch's restore sent it, the server refused
// it, and the Watch was signed out. `WatchRotationPersistence` is the handler
// `WatchAppState` sets now.
//
// These tests drive it with the real `APIClient` over `SessionRestoreStub` and
// the in-memory Keychain, against a server that takes each refresh token once
// (`OneSession`). The Watch target has no test target, so its wiring is pinned
// by reading its source (`WatchRotationPersistenceWiringTests`). The fake
// tokens and the user id are made up here.

import Foundation
import XCTest
@testable import CLIPulseCore

/// What every test here shares. Not isolated to the main actor, so the stub's
/// responders and the detached tasks read it too.
private enum WatchRotationFixture {
    static let userID = "00000000-0000-0000-0000-0000000000a1"
    static let base = "https://stub.cli-pulse.test"
    static let tokenPath = "/auth/v1/token"
    static let logoutPath = "/auth/v1/logout"
    static let alertsPath = "/rest/v1/alerts"
    static let accessKey = WatchSignOut.accessTokenKey
    static let refreshKey = WatchSignOut.refreshTokenKey
    static let recordKey = WatchSessionRecord.keychainKey
    static let record = WatchSessionRecord(source: .watch, userID: userID).encoded
    static let phoneRecord = WatchSessionRecord(source: .phone, userID: userID).encoded

    static let alreadyUsed = #"{"code":400,"error_code":"refresh_token_already_used","msg":"Invalid Refresh Token: Already Used"}"#
    static let badJWT = #"{"code":403,"error_code":"bad_jwt","msg":"invalid JWT: token has invalid claims: token is expired"}"#
    static let jwtExpired = #"{"code":"PGRST301","message":"JWT expired"}"#

    static func reset() {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        KeychainHelper.lockedForTesting = false
        KeychainHelper.lockedKeysForTesting = []
        SessionTokenStore.shared.resetForTesting()
    }

    static func bearer(_ request: URLRequest) -> String? {
        request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
    }

    static func refreshToken(in request: URLRequest) -> String? {
        guard
            let body = request.httpBody,
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { return nil }
        return object["refresh_token"] as? String
    }
}

@MainActor
final class WatchRotationPersistenceTests: XCTestCase {

    private typealias Fixture = WatchRotationFixture

    override func setUp() {
        super.setUp()
        WatchRotationFixture.reset()
    }

    override func tearDown() {
        WatchRotationFixture.reset()
        super.tearDown()
    }

    // MARK: - The persist step

    /// The refresh token first, then the access token, and nothing else: the
    /// session record is the sign-in's.
    func test_a_rotation_writes_the_refresh_token_then_the_access_token_and_nothing_else() {
        let log = SaveLog()
        let persistence = WatchRotationPersistence(save: log.save)

        persistence.handler("a1", "r1")

        XCTAssertEqual(log.entries, ["\(Fixture.refreshKey)=r1", "\(Fixture.accessKey)=a1"])
        XCTAssertFalse(persistence.hasUnsavedRotation)
    }

    /// A pair without both tokens is not the Watch's own session's rotation.
    func test_a_pair_missing_either_token_is_never_written() {
        let log = SaveLog()
        let persistence = WatchRotationPersistence(save: log.save)

        persistence.persist(access: "a", refresh: "")
        persistence.persist(access: "", refresh: "r")

        XCTAssertEqual(log.entries, [], "nothing is written")
        XCTAssertFalse(persistence.hasUnsavedRotation)
    }

    /// A refused refresh-token write stops there, so the older pair stays
    /// whole; a refused access-token write leaves the new refresh token with
    /// the older access token. Either is flagged, and only a write that goes
    /// through clears the flag.
    func test_a_refused_write_keeps_the_older_pair_whole_and_is_flagged() {
        let log = SaveLog()
        let persistence = WatchRotationPersistence(save: log.save)

        log.refuse([Fixture.refreshKey])
        persistence.persist(access: "a1", refresh: "r1")
        XCTAssertEqual(log.entries, ["\(Fixture.refreshKey)=r1"], "no access-token write after a refused refresh token")
        XCTAssertTrue(persistence.hasUnsavedRotation)

        log.clear()
        log.refuse([Fixture.accessKey])
        persistence.persist(access: "a2", refresh: "r2")
        XCTAssertEqual(log.entries, ["\(Fixture.refreshKey)=r2", "\(Fixture.accessKey)=a2"])
        XCTAssertTrue(persistence.hasUnsavedRotation)

        log.clear()
        log.refuse([])
        persistence.persist(access: "a3", refresh: "r3")
        XCTAssertEqual(log.entries, ["\(Fixture.refreshKey)=r3", "\(Fixture.accessKey)=a3"])
        XCTAssertFalse(persistence.hasUnsavedRotation, "a write that goes through clears the flag")
    }

    // MARK: - Through the client

    /// Three rotations, each by a request's 401 and one refresh, are each
    /// written; the next launch restores with the last. Control: a launch with
    /// the first pair, which is what 1.63 kept, is refused and signs out.
    func test_each_rotation_by_a_401_retry_is_written_and_the_next_launch_restores_with_it() async throws {
        let server = OneSession()
        SessionRestoreStub.respond { server.answer($0) }
        Self.seed()
        let persistence = WatchRotationPersistence()
        let (api, _) = await Self.ownClient(persistence)

        server.expireAccess()
        _ = try? await api.dashboard()
        assertStored("watch-a1", "watch-r1", note: "round 1 (an RPC)")
        XCTAssertFalse(persistence.hasUnsavedRotation)
        for round in 2...3 {
            server.expireAccess()
            _ = try await api.alerts()
            assertStored("watch-a\(round)", "watch-r\(round)", note: "round \(round) (a table read)")
            XCTAssertFalse(persistence.hasUnsavedRotation)
        }
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["watch-r0", "watch-r1", "watch-r2"])

        do {
            try await Self.restore(access: "watch-a0", refresh: "watch-r0")
            XCTFail("control: a launch with the pair 1.63 kept is refused")
        } catch {
            XCTAssertEqual(WatchCredentialRelay.restoreFailureAction(source: .watch, error: error), .deleteCredentials,
                           "control: and the Watch is signed out (\(error))")
        }

        // The next launch, once the access token has expired.
        server.expireAccess()
        try await Self.relaunch()
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent().last, "watch-r3", "restored with the last refresh token")
    }

    /// A rotation whose write the Keychain refused (the refresh token's, or
    /// the access token's) is written again from the pair the client holds,
    /// once the Keychain takes it, without spending anything.
    func test_a_refused_rotation_is_written_again_through_the_client() async throws {
        for lockedKey in [Fixture.refreshKey, Fixture.accessKey] {
            WatchRotationFixture.reset()
            let refreshLocked = lockedKey == Fixture.refreshKey
            let note = refreshLocked ? "the refresh token's write refused" : "the access token's write refused"
            let server = OneSession()
            SessionRestoreStub.respond { server.answer($0) }
            Self.seed()
            let persistence = WatchRotationPersistence()
            let (api, _) = await Self.ownClient(persistence)

            KeychainHelper.lockedKeysForTesting = [lockedKey]
            server.expireAccess()
            _ = try await api.alerts()
            XCTAssertTrue(persistence.hasUnsavedRotation, note)
            await persistence.retryUnsaved(through: api)
            XCTAssertTrue(persistence.hasUnsavedRotation, "refused again: still flagged (\(note))")
            KeychainHelper.lockedKeysForTesting = []
            assertStored("watch-a0", refreshLocked ? "watch-r0" : "watch-r1", note: note)

            await persistence.retryUnsaved(through: api)

            assertStored("watch-a1", "watch-r1", note: "written again (\(note))")
            XCTAssertFalse(persistence.hasUnsavedRotation, note)
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["watch-r0"], "the retry spends nothing (\(note))")
            server.expireAccess()
            try await Self.relaunch()
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent().last, "watch-r1", note)
        }
    }

    /// A refused rotation is not written again once a Watch sign-out (a) or a
    /// new sign-in (b) has fenced the session and deleted it. The sign-out
    /// still revokes with the client's newest pair.
    func test_a_refused_rotation_is_never_written_after_a_sign_out_or_a_new_sign_in() async throws {
        do {
            let (api, auth, persistence) = try await refusedRotation()
            let revocation = WatchSignOut.captureAndClear(.keychain, lastPhoneUserID: nil, currentSource: .watch,
                                                          fence: { api.fenceCurrentSession() })
            XCTAssertEqual(revocation, .own(RevocationSnapshot(accessToken: "watch-a0", refreshToken: "watch-r0"),
                                            fence: 1))

            await persistence.retryUnsaved(through: api)

            // Before `finish`: its compare-and-delete would hide a write-back.
            assertStored(nil, nil, record: nil, note: "(a) nothing written back after the sign-out")
            let wrote = await api.persistHeldPairAgain()
            XCTAssertFalse(wrote, "(a)")
            await WatchSignOut.finish(revocation, transitionGeneration: 2, api: api, authManager: auth)
            XCTAssertEqual(SessionRestoreStub.authorizations(Fixture.logoutPath), ["watch-a1"],
                           "(a) the client's newest pair is revoked, not lost")
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["watch-r0"], "(a)")
            SessionRestoreStub.assertEveryLogoutIsLocal()
        }

        WatchRotationFixture.reset()
        do {
            let (api, _, persistence) = try await refusedRotation()
            WatchSignOut.clearForNewSession(.keychain, api: api)

            await persistence.retryUnsaved(through: api)

            assertStored(nil, nil, record: nil, note: "(b) nothing written back after a new sign-in's clear")
            let wrote = await api.persistHeldPairAgain()
            XCTAssertFalse(wrote, "(b)")
            XCTAssertFalse(api.hasPendingSignOut, "(b)")
            let began = await api.beginExternalAuthorizationTransition(generation: 2)
            XCTAssertTrue(began, "(b) the sign-in goes on")

            // The next session (design I9): the retry, still flagged from the
            // refused rotation, writes the NEW session's pair once it is
            // installed and its record saved, and then clears the flag.
            XCTAssertTrue(persistence.hasUnsavedRotation, "(b) still flagged: nothing was written")
            let installed = await api.installExternalAuthenticatedSession(
                accessToken: "watch-a1", refreshToken: "watch-r1", userID: Fixture.userID, transitionGeneration: 2
            )
            XCTAssertTrue(installed, "(b) control: the new session is installed")
            KeychainHelper.save(key: Fixture.recordKey, value: Fixture.record)
            await persistence.retryUnsaved(through: api)
            assertStored("watch-a1", "watch-r1", note: "(b) the next session's pair is written by the retry")
            XCTAssertFalse(persistence.hasUnsavedRotation, "(b) and the flag clears")
        }
    }

    /// A new sign-in's clear fences the session, deletes the three items while
    /// the fence is pending, and releases it after.
    func test_a_new_sign_ins_clear_fences_before_the_deletes_and_releases_after() async {
        let (api, _) = await WatchSignOutTests.watchClient(access: "watch-a0", refresh: "watch-r0")
        let deletes = DeleteLog()
        let store = WatchSignOut.CredentialStore(
            load: { _ in nil },
            delete: { key in deletes.add(key, fence: api.signOutFenceValue, pending: api.hasPendingSignOut) }
        )

        WatchSignOut.clearForNewSession(store, api: api)

        XCTAssertEqual(deletes.keys, [Fixture.accessKey, Fixture.refreshKey, Fixture.recordKey])
        XCTAssertEqual(deletes.fences, [1, 1, 1], "each delete comes after the fence")
        XCTAssertEqual(deletes.pending, [true, true, true], "and before its release")
        XCTAssertFalse(api.hasPendingSignOut, "released: nothing is revoked")
    }

    enum Landing: CaseIterable {
        /// In the clear, after its fence, before its first delete.
        case beforeTheDeletes
        /// In the clear, after its last delete, before its release.
        case afterTheDeletes
        /// After the clear, before the client lets go of the session.
        case afterTheRelease
    }

    /// The replaced session's refresh is out while a new sign-in clears the
    /// stored session, and comes back at one of three points. It is never
    /// installed or written, and the sign-in goes on.
    func test_a_refresh_landing_while_a_new_sign_in_clears_the_stored_session_writes_nothing_back() async throws {
        for landing in Landing.allCases {
            WatchRotationFixture.reset()
            let server = OneSession()
            let refreshOut = expectation(description: "the refresh is out (\(landing))")
            server.holdNextRefresh { refreshOut.fulfill() }
            SessionRestoreStub.respond { server.answer($0) }
            Self.seed()
            let persistence = WatchRotationPersistence()
            let (api, _) = await Self.ownClient(persistence)
            let landed = WatchSignOutTests.Flag()
            let refresh = Task.detached { () -> Bool in
                do {
                    _ = try await api.refreshAccessToken()
                    landed.set()
                    return true
                } catch {
                    landed.set()
                    return false
                }
            }
            await fulfillment(of: [refreshOut], timeout: 5)

            var landedInTime = false
            let land = {
                SessionRestoreStub.releaseHeld(path: Fixture.tokenPath)
                landedInTime = landed.wait(seconds: 5)
            }
            let keychain = HookedKeychain()
            switch landing {
            case .beforeTheDeletes: keychain.beforeFirstDelete = land
            case .afterTheDeletes: keychain.afterLastDelete = land
            case .afterTheRelease: break
            }
            WatchSignOut.clearForNewSession(keychain.credentials, api: api)
            if landing == .afterTheRelease { land() }
            let gotPair = await refresh.value

            XCTAssertTrue(landedInTime, "control: the refresh came back (\(landing))")
            XCTAssertFalse(gotPair, "its caller gets no pair of the session replaced (\(landing))")
            let held = await api.getToken()
            XCTAssertEqual(held, "watch-a0", "not installed (\(landing))")
            assertStored(nil, nil, record: nil, note: "nothing written back (\(landing))")
            XCTAssertFalse(api.hasPendingSignOut, "\(landing)")
            XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["watch-r0"], "\(landing)")
            XCTAssertFalse(persistence.hasUnsavedRotation, "\(landing)")
            if landing == .afterTheRelease {
                let parked = await api.parkedRotationCountForTesting
                XCTAssertEqual(parked, 0, "no revocation is pending to keep it for")
            }
            let began = await api.beginExternalAuthorizationTransition(generation: 2)
            XCTAssertTrue(began, "the sign-in goes on (\(landing))")
        }
    }

    /// The Watch's own refresh comes back after its sign-out read and deleted
    /// the stored session. It writes nothing back, and its new pair goes to
    /// the revocation.
    func test_a_rotation_landing_after_a_Watch_sign_out_cleared_the_Keychain_writes_nothing_back() async throws {
        let server = OneSession()
        let refreshOut = expectation(description: "the refresh is out")
        server.holdNextRefresh { refreshOut.fulfill() }
        SessionRestoreStub.respond { server.answer($0) }
        Self.seed()
        let persistence = WatchRotationPersistence()
        let (api, auth) = await Self.ownClient(persistence)
        let refresh = Task.detached { () -> Bool in
            do {
                _ = try await api.refreshAccessToken()
                return true
            } catch {
                return false
            }
        }
        await fulfillment(of: [refreshOut], timeout: 5)

        let revocation = WatchSignOut.captureAndClear(.keychain, lastPhoneUserID: nil, currentSource: .watch,
                                                      fence: { api.fenceCurrentSession() })
        XCTAssertEqual(revocation, .own(RevocationSnapshot(accessToken: "watch-a0", refreshToken: "watch-r0"),
                                        fence: 1))
        SessionRestoreStub.releaseHeld(path: Fixture.tokenPath)
        let gotPair = await refresh.value

        XCTAssertFalse(gotPair, "its caller gets no pair of the session signed out of")
        assertStored(nil, nil, record: nil, note: "nothing written back after the sign-out")
        XCTAssertFalse(persistence.hasUnsavedRotation)

        await WatchSignOut.finish(revocation, transitionGeneration: 2, api: api, authManager: auth)

        XCTAssertEqual(SessionRestoreStub.authorizations(Fixture.logoutPath), ["watch-a1"],
                       "the refresh's new pair goes to the revocation")
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["watch-r0"])
        SessionRestoreStub.assertEveryLogoutIsLocal()
        let parked = await api.parkedRotationCountForTesting
        XCTAssertEqual(parked, 0)
    }

    /// A session the iPhone relayed is renewed through the iPhone. Nothing of
    /// it reaches the handler, and nothing is written again for it.
    func test_a_relayed_session_is_never_written() async throws {
        KeychainHelper.save(key: Fixture.recordKey, value: Fixture.phoneRecord)
        KeychainHelper.save(key: Fixture.accessKey, value: "phone-a0")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, WatchRotationFixture.bearer(request)) {
            case (WatchRotationFixture.alertsPath, "phone-a0"): return .status(401, WatchRotationFixture.jwtExpired)
            case (WatchRotationFixture.alertsPath, "phone-a1"): return .status(200, "[]")
            default: return .status(500)
            }
        }
        let api = APIClient(supabaseURL: Fixture.base, supabaseAnonKey: "anon", session: SessionRestoreStub.session())
        _ = await api.beginExternalAuthorizationTransition(generation: 1)
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "phone-a0", refreshToken: nil, userID: Fixture.userID, transitionGeneration: 1,
            renewer: { "phone-a1" }
        )
        let persistence = WatchRotationPersistence()
        let calls = WatchSignOutTests.Written()
        let persist = persistence.handler
        await api.setTokenRefreshHandler { access, refresh in
            calls.record(access)
            persist(access, refresh)
        }

        _ = try await api.alerts()

        let held = await api.getToken()
        XCTAssertEqual(held, "phone-a1", "control: the iPhone's renewal is installed")
        XCTAssertEqual(calls.count, 0, "a renewal never reaches the handler")
        XCTAssertEqual(KeychainHelper.load(key: Fixture.accessKey), "phone-a0")
        XCTAssertNil(KeychainHelper.load(key: Fixture.refreshKey))
        XCTAssertEqual(KeychainHelper.load(key: Fixture.recordKey), Fixture.phoneRecord)
        XCTAssertEqual(SessionRestoreStub.count(Fixture.tokenPath), 0, "the auth server is never asked")
        let wrote = await api.persistHeldPairAgain()
        XCTAssertFalse(wrote, "nothing is written again for a session renewed elsewhere")
        XCTAssertEqual(calls.count, 0)
        XCTAssertFalse(persistence.hasUnsavedRotation)

        // The refresh-token guard alone would also stop the call above. With a
        // refresh token held as well, only the renewer guard can.
        await api.updateRefreshToken("phone-r-stale")
        let wroteHoldingRefresh = await api.persistHeldPairAgain()
        XCTAssertFalse(wroteHoldingRefresh, "a session the iPhone renews is never written, even holding a refresh token")
        XCTAssertEqual(calls.count, 0)
    }

    // MARK: - Helpers

    /// The Watch's Keychain as a code sign-in leaves it.
    private static func seed() {
        KeychainHelper.save(key: Fixture.recordKey, value: Fixture.record)
        KeychainHelper.save(key: Fixture.accessKey, value: "watch-a0")
        KeychainHelper.save(key: Fixture.refreshKey, value: "watch-r0")
    }

    /// The Watch's client holding its own session watch-a0/watch-r0, with the
    /// handler `WatchAppState` sets.
    private static func ownClient(_ persistence: WatchRotationPersistence) async -> (APIClient, AuthManager) {
        let (api, auth) = await WatchSignOutTests.watchClient(access: "watch-a0", refresh: "watch-r0")
        await api.setTokenRefreshHandler(persistence.handler)
        return (api, auth)
    }

    /// A launch's restore of the Watch's own session, as
    /// `WatchAppState.restoreSession` does it: a separate client holding the
    /// pair, then `me()`.
    private static func restore(access: String, refresh: String?) async throws {
        let api = APIClient(token: access, supabaseURL: Fixture.base, supabaseAnonKey: "anon",
                            session: SessionRestoreStub.session())
        await api.updateRefreshToken(refresh)
        _ = try await api.me()
    }

    /// The next launch's restore, with the pair the Keychain holds.
    private static func relaunch() async throws {
        try await restore(access: KeychainHelper.load(key: Fixture.accessKey) ?? "",
                          refresh: KeychainHelper.load(key: Fixture.refreshKey))
    }

    /// A rotation the Keychain refused: the client holds watch-a1/watch-r1,
    /// the Keychain still watch-a0/watch-r0, and the step is flagged.
    private func refusedRotation() async throws -> (APIClient, AuthManager, WatchRotationPersistence) {
        let server = OneSession()
        SessionRestoreStub.respond { server.answer($0) }
        Self.seed()
        let persistence = WatchRotationPersistence()
        let (api, auth) = await Self.ownClient(persistence)
        KeychainHelper.lockedKeysForTesting = [Fixture.refreshKey]
        server.expireAccess()
        _ = try await api.alerts()
        KeychainHelper.lockedKeysForTesting = []
        let held = await api.getToken()
        XCTAssertEqual(held, "watch-a1", "control: the client holds the rotated pair")
        assertStored("watch-a0", "watch-r0", note: "control: the rotation was not written")
        XCTAssertTrue(persistence.hasUnsavedRotation, "control: and is flagged")
        return (api, auth, persistence)
    }

    private func assertStored(
        _ access: String?, _ refresh: String?, record: String? = WatchRotationFixture.record, note: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(KeychainHelper.load(key: Fixture.accessKey), access, "access token: \(note)", file: file, line: line)
        XCTAssertEqual(KeychainHelper.load(key: Fixture.refreshKey), refresh, "refresh token: \(note)", file: file, line: line)
        XCTAssertEqual(KeychainHelper.load(key: Fixture.recordKey), record, "record: \(note)", file: file, line: line)
    }

    /// The auth server for the Watch's own session: each refresh token is
    /// taken once (no reuse interval), and the access token is taken until
    /// the test expires it or a refresh replaces it. Answers from the stub's
    /// `startLoading` without waiting; a held answer waits for the test.
    final class OneSession: @unchecked Sendable {
        private let lock = NSLock()
        private var generation = 0
        private var accepted = true
        private var onNextRefreshHeld: (() -> Void)?

        /// The access token the server takes now is no longer taken.
        func expireAccess() { lock.lock(); accepted = false; lock.unlock() }

        /// The next refresh's answer is held until the test releases it
        /// (`SessionRestoreStub.releaseHeld`); `held` runs when it is held.
        func holdNextRefresh(_ held: @escaping () -> Void) { lock.lock(); onNextRefreshHeld = held; lock.unlock() }

        func answer(_ request: URLRequest) -> SessionRestoreStub.Answer {
            var held: (() -> Void)?
            let reply = decide(request, held: &held)
            held?()
            return reply
        }

        private func decide(_ request: URLRequest, held: inout (() -> Void)?) -> SessionRestoreStub.Answer {
            lock.lock(); defer { lock.unlock() }
            let path = request.url?.path ?? ""
            if path == WatchRotationFixture.tokenPath {
                guard WatchRotationFixture.refreshToken(in: request) == "watch-r\(generation)" else {
                    return .status(400, WatchRotationFixture.alreadyUsed)
                }
                generation += 1
                accepted = true
                let body = "{\"access_token\":\"watch-a\(generation)\",\"refresh_token\":\"watch-r\(generation)\"}"
                guard let onHeld = onNextRefreshHeld else { return .status(200, body) }
                onNextRefreshHeld = nil
                held = onHeld
                return .held(200, body)
            }
            if path == WatchRotationFixture.logoutPath { return .status(204, "") }
            let taken = accepted && WatchRotationFixture.bearer(request) == "watch-a\(generation)"
            if path == "/auth/v1/user" {
                guard taken else { return .status(403, WatchRotationFixture.badJWT) }
                return .status(200, "{\"id\":\"\(WatchRotationFixture.userID)\",\"email\":\"watch@example.test\"}")
            }
            if path.hasPrefix("/rest/v1/") {
                guard taken else { return .status(401, WatchRotationFixture.jwtExpired) }
                if path == "/rest/v1/profiles" {
                    return .status(200, #"[{"paired":true,"name":"","email":"watch@example.test"}]"#)
                }
                return .status(200, path.hasPrefix("/rest/v1/rpc/") ? "{}" : "[]")
            }
            return .status(500)
        }
    }

    /// Each `save` the persist step makes, as "key=value", refusing the keys
    /// named.
    final class SaveLog: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        private var refusing: Set<String> = []

        func refuse(_ keys: Set<String>) { lock.lock(); refusing = keys; lock.unlock() }
        func clear() { lock.lock(); calls = []; lock.unlock() }
        var entries: [String] { lock.lock(); defer { lock.unlock() }; return calls }

        var save: WatchRotationPersistence.Save {
            { [self] key, value in
                self.lock.lock(); defer { self.lock.unlock() }
                self.calls.append("\(key)=\(value)")
                return !self.refusing.contains(key)
            }
        }
    }

    /// Each delete, with the fence as it stood then.
    final class DeleteLog {
        private(set) var keys: [String] = []
        private(set) var fences: [UInt64] = []
        private(set) var pending: [Bool] = []

        func add(_ key: String, fence: UInt64, pending isPending: Bool) {
            keys.append(key)
            fences.append(fence)
            pending.append(isPending)
        }
    }

    /// The in-memory Keychain, with one hook before the first delete and one
    /// after the last (the record's).
    final class HookedKeychain {
        var beforeFirstDelete: (() -> Void)?
        var afterLastDelete: (() -> Void)?

        var credentials: WatchSignOut.CredentialStore {
            WatchSignOut.CredentialStore(
                load: { KeychainHelper.load(key: $0) },
                delete: { key in
                    if let hook = self.beforeFirstDelete {
                        self.beforeFirstDelete = nil
                        hook()
                    }
                    _ = KeychainHelper.delete(key: key)
                    if key == WatchSessionRecord.keychainKey, let hook = self.afterLastDelete {
                        self.afterLastDelete = nil
                        hook()
                    }
                }
            )
        }
    }
}

// MARK: - The wiring (the Watch target has no tests)

final class WatchRotationPersistenceWiringTests: XCTestCase {

    /// The handler is set in the restore's own task, before the restore, on
    /// the Watch's client only, and captures the persist step only.
    func test_the_Watch_sets_its_rotation_handler_before_the_restore_starts() throws {
        let watch = try Self.code("CLI Pulse Bar Watch/WatchAppState.swift")
        let initBody = try Self.section(watch, from: "self.api = APIClient()", to: "// Listen for iPhone auth")
        let task = try XCTUnwrap(initBody.range(
            of: #"Task \{\s*await api\.setTokenRefreshHandler\(rotationPersistence\.handler\)\s*await restoreSession\(\)\s*\}"#,
            options: .regularExpression), "the handler is set in the restore's task, before the restore")
        let capture = try XCTUnwrap(initBody.range(of: "applyScreenshotDemo(WatchScreenshotLaunch.demoSnapshot())"))
        XCTAssertLessThan(capture.lowerBound, task.lowerBound, "a screenshot capture still returns first")
        XCTAssertEqual(watch.components(separatedBy: "setTokenRefreshHandler(").count - 1, 1,
                       "set once, on the Watch's own client")
        XCTAssertFalse(watch.contains("candidateAPI.setTokenRefreshHandler"))
        XCTAssertTrue(watch.contains("private let rotationPersistence = WatchRotationPersistence()"))
    }

    /// A sign-in that replaces the stored session clears it under a fence.
    func test_a_new_sign_in_clears_the_stored_session_under_a_fence() throws {
        let watch = try Self.code("CLI Pulse Bar Watch/WatchAppState.swift")
        let transition = try Self.section(watch, from: "private func beginAuthTransition(", to: "let began = await api")
        XCTAssertNotNil(transition.range(
            of: #"if kind\.clearsPersistedCredentials \{\s*deliveredPhoneToken\.clear\(\)\s*(//[^\n]*\s*)*WatchSignOut\.clearForNewSession\(\.keychain, api: api\)\s*\}"#,
            options: .regularExpression))
        XCTAssertFalse(transition.contains("KeychainHelper.delete("), "no unfenced delete")
    }

    /// A refused rotation is written again before each data refresh, once the
    /// refresh is the current one, and before anything is fetched.
    func test_the_Watch_writes_a_refused_rotation_again_before_each_refresh() throws {
        let watch = try Self.code("CLI Pulse Bar Watch/WatchAppState.swift")
        let refresh = try Self.section(watch, from: "func refreshAll() async {", to: "func startRefreshLoop()")
        let gate = try XCTUnwrap(refresh.range(of: "refreshGate.beginRefresh("))
        let retry = try XCTUnwrap(refresh.range(of: "await rotationPersistence.retryUnsaved(through: api)"))
        let phone = try XCTUnwrap(refresh.range(of: "if sessionSource == .phone {"))
        let fetch = try XCTUnwrap(refresh.range(of: "async let dashTask"))
        XCTAssertLessThan(gate.lowerBound, retry.lowerBound, "after the refresh gate")
        XCTAssertLessThan(retry.lowerBound, phone.lowerBound)
        XCTAssertLessThan(phone.lowerBound, fetch.lowerBound, "before anything is fetched")
        // The retry hops off the main actor: the gate is checked again right after it.
        XCTAssertNotNil(refresh.range(
            of: #"await rotationPersistence\.retryUnsaved\(through: api\)\s*guard refreshGate\.canCommit\(lease, isAuthenticated: isAuthenticated\) else \{ return \}"#,
            options: .regularExpression
        ), "a sign-out or sign-in during the retry ends the refresh before it sends anything")
    }

    /// The persist step runs under the API client's fence lock: it only
    /// writes the two token items, refresh token first.
    func test_the_rotation_handler_only_writes() throws {
        let source = try Self.code("CLIPulseCore/Sources/CLIPulseCore/WatchRotationPersistence.swift")
        let persist = try Self.section(source, from: "func persist(access:", to: "var hasUnsavedRotation")
        for forbidden in ["fenceCurrentSession", "releaseFence", "signOutFenceValue", "hasPendingSignOut", "MainActor",
                          "DispatchQueue", "Task {", "NotificationCenter", ".delete(", "WatchSessionRecord"] {
            XCTAssertFalse(persist.contains(forbidden), forbidden)
        }
        let refresh = try XCTUnwrap(persist.range(of: "WatchSignOut.refreshTokenKey"))
        let access = try XCTUnwrap(persist.range(of: "WatchSignOut.accessTokenKey"))
        XCTAssertLessThan(refresh.lowerBound, access.lowerBound, "the refresh token is written first")
    }

    private static func code(_ relativePath: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }   // -> "CLI Pulse Bar"
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private static func section(_ source: String, from start: String, to end: String) throws -> Substring {
        let startRange = try XCTUnwrap(source.range(of: start), start)
        let endRange = try XCTUnwrap(source.range(of: end, range: startRange.upperBound..<source.endIndex), end)
        return source[startRange.lowerBound..<endRange.lowerBound]
    }
}

// MARK: - A write while the main thread waits

/// Not on the main actor: the test holds the main thread itself, as the
/// Watch's does while a sign-out waits for the fence's lock.
final class WatchRotationMainThreadTests: XCTestCase {

    override func setUp() {
        super.setUp()
        WatchRotationFixture.reset()
    }

    override func tearDown() {
        WatchRotationFixture.reset()
        super.tearDown()
    }

    /// A rotation is installed and written while the main thread is blocked.
    /// A persist step that waited for the main thread, or took the fence's
    /// lock again, would never finish: the wait below would run out.
    func test_a_rotation_is_written_while_the_main_thread_waits() {
        XCTAssertTrue(Thread.isMainThread, "control: the test holds the main thread")
        SessionRestoreStub.respond { request in
            switch (request.url?.path, WatchRotationFixture.bearer(request)) {
            case (WatchRotationFixture.tokenPath, _):
                return .status(200, #"{"access_token":"watch-a1","refresh_token":"watch-r1"}"#)
            case (WatchRotationFixture.alertsPath, "watch-a1"):
                return .status(200, "[]")
            case (WatchRotationFixture.alertsPath, _):
                return .status(401, WatchRotationFixture.jwtExpired)
            default:
                return .status(500)
            }
        }
        let persistence = WatchRotationPersistence()
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let api = APIClient(supabaseURL: WatchRotationFixture.base, supabaseAnonKey: "anon",
                                session: SessionRestoreStub.session())
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "watch-a0", refreshToken: "watch-r0", userID: WatchRotationFixture.userID,
                transitionGeneration: 1
            )
            await api.setTokenRefreshHandler(persistence.handler)
            do {
                _ = try await api.alerts()
                outcome.set("success")
            } catch {
                outcome.set("\(error)")
            }
            done.signal()
        }

        let finished = done.wait(timeout: .now() + 10) == .success

        XCTAssertTrue(finished, "the rotation's write waited for the main thread")
        XCTAssertEqual(outcome.value, "success")
        XCTAssertEqual(KeychainHelper.load(key: WatchRotationFixture.refreshKey), "watch-r1")
        XCTAssertEqual(KeychainHelper.load(key: WatchRotationFixture.accessKey), "watch-a1")
    }

    final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        func set(_ value: String) { lock.lock(); text = value; lock.unlock() }
        var value: String? { lock.lock(); defer { lock.unlock() }; return text }
    }
}
