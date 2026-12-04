// 1.65: the iPhone's setup card reads which sign-in methods the account has,
// the same list Settings › Linked Accounts shows
// (`AppState.loadLinkedIdentitiesIfNeeded`). The real `AppState` and
// `APIClient` run against `SessionRestoreStub`; the Keychain is the in-memory
// one tests get.

import XCTest
@testable import CLIPulseCore

@MainActor
final class LinkedIdentitiesForSetupTests: XCTestCase {

    private static let userPath = "/auth/v1/user"
    private static let tokenPath = "/auth/v1/token"
    private static let profilesPath = "/rest/v1/profiles"

    private static let user = #"{"id":"00000000-0000-0000-0000-00000000000a","email":"a@example.test"}"#
    private static let userWithGoogle = """
        {"id":"00000000-0000-0000-0000-00000000000a","email":"a@example.test",
         "identities":[{"identity_id":"1","provider":"google","identity_data":{"email":"a@example.test"}}]}
        """
    private static let userWithEmailOnly = """
        {"id":"00000000-0000-0000-0000-00000000000a","email":"a@example.test",
         "identities":[{"identity_id":"2","provider":"email","identity_data":{"email":"a@example.test"}}]}
        """
    private static let profiles = #"[{"paired":false,"name":"Someone","email":"a@example.test"}]"#

    override func setUp() {
        super.setUp()
        Self.resetAll()
    }

    override func tearDown() {
        Self.resetAll()
        super.tearDown()
    }

    private static func resetAll() {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
    }

    /// Signed in through a restore, its first refresh over, the request log
    /// empty.
    private func signedInState() async throws -> AppState {
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.userPath: return .status(200, Self.user)
            case Self.profilesPath: return .status(200, Self.profiles)
            default: return .status(500)
            }
        }
        let api = APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                            session: SessionRestoreStub.session())
        await api.setTokenRefreshHandler { AppState.persistRotatedTokens(access: $0, refresh: $1) }
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: api,
            performLaunchSetup: false)
        AppState.persistAuthTokens(access: "access-old", refresh: "refresh-1")
        await state.restoreSession()
        state.stopRefreshLoop()
        await state.dataRefreshManager.refreshTask?.value
        XCTAssertTrue(state.isAuthenticated, "control: signed in")
        XCTAssertEqual(state.linkedIdentities, [], "control: the list is not read yet")
        SessionRestoreStub.reset()
        return state
    }

    func testTheListIsReadOncePerAccount() async throws {
        let state = try await signedInState()
        SessionRestoreStub.respond { $0.url?.path == Self.userPath ? .status(200, Self.userWithGoogle) : .status(500) }

        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(state.linkedIdentities.map(\.provider), ["google"])
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1)

        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1, "every look at the card asks the server again")
    }

    /// The card has an answer without the list, and the error would stand in
    /// Settings, which the person has not opened.
    func testAFailureIsSilentAndKeepsTheSession() async throws {
        let state = try await signedInState()
        for answer in [SessionRestoreStub.Answer.status(500), .fail(URLError(.notConnectedToInternet))] {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { _ in answer }
            await state.loadLinkedIdentitiesIfNeeded()
            XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1, "control: it asked")
            XCTAssertEqual(state.linkedIdentities, [])
            XCTAssertNil(state.linkIdentityError)
            XCTAssertTrue(state.isAuthenticated, "no answer is not a refusal")
        }
        // The card asks again after the next refresh.
        SessionRestoreStub.reset()
        SessionRestoreStub.respond { _ in .status(200, Self.userWithGoogle) }
        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(state.linkedIdentities.map(\.provider), ["google"], "one failure and the list is never read")
    }

    /// A session ended elsewhere, found by the card's read. The client drops
    /// its tokens on the refusal; the app signs out with it, or it looks signed
    /// in and "Check Sync Status" does nothing until a relaunch.
    func testARefusedSessionSignsOut() async throws {
        let state = try await signedInState()
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.userPath: return .status(401)
            case Self.tokenPath: return .status(400, #"{"error_code":"refresh_token_not_found"}"#)
            default: return .status(500)
            }
        }

        await state.loadLinkedIdentitiesIfNeeded()

        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "control: the renewal was refused")
        let held = await state.api.getToken()
        XCTAssertNil(held, "control: the client has no token left")
        XCTAssertFalse(state.isAuthenticated, "the app looks signed in with no token")
        // The sign-out's own task still logs out and clears the (in-memory)
        // Keychain; let it end inside this test.
        let deadline = Date().addingTimeInterval(5)
        while !state.storedToken.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(state.storedToken, "")
    }

    /// Signed out and in as someone else while the answer is out: it names the
    /// previous account's methods.
    func testAnAnswerForTheAccountLeftIsDropped() async throws {
        let state = try await signedInState()
        try await whileTheAnswerIsOut(state) {
            state.applyAuthenticatedState(
                AuthSessionState(userId: "someone-else", userName: "n", userEmail: "b@example.test", isPaired: false))
        }
        XCTAssertEqual(state.linkedIdentities, [], "another account is shown the previous one's sign-in methods")
    }

    /// Settings reads the list too, after linking for one. An older answer does
    /// not replace its.
    func testAnOlderAnswerDoesNotReplaceANewerList() async throws {
        let state = try await signedInState()
        let newer = [UserIdentity(id: "2", provider: "github", email: nil, createdAt: nil)]
        try await whileTheAnswerIsOut(state) { state.linkedIdentities = newer }
        XCTAssertEqual(state.linkedIdentities, newer)
    }

    /// Settings' first read is slow; meanwhile a method is unlinked and the list
    /// read again. The slow answer must not bring the method back: the card
    /// would tell the person to sign in on the Mac with it.
    func testASlowReadDoesNotBringBackAnUnlinkedMethod() async throws {
        let state = try await signedInState()
        let sent = expectation(description: "the first read is out")
        let reads = LockedCounter()
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.userPath else { return .status(200, "{}") }
            guard reads.next() == 1 else { return .status(200, Self.userWithEmailOnly) }
            sent.fulfill()
            return .held(200, Self.userWithGoogle)
        }
        let first = Task { await state.refreshLinkedIdentities() }
        await fulfillment(of: [sent], timeout: 5)

        await state.unlinkIdentity(UserIdentity(id: "1", provider: "google", email: nil, createdAt: nil))
        XCTAssertEqual(state.linkedIdentities.map(\.provider), ["email"], "control: the list without Google")
        SessionRestoreStub.releaseHeld(path: Self.userPath)
        await first.value

        XCTAssertEqual(state.linkedIdentities.map(\.provider), ["email"], "Google is back although it was unlinked")
    }

    /// The client still holds a session in both, so only the app's own state
    /// keeps the request back.
    func testNothingIsSentInDemoOrSignedOut() async throws {
        let state = try await signedInState()
        state.isDemoMode = true
        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(SessionRestoreStub.paths(), [], "Demo")
        state.isDemoMode = false
        state.isAuthenticated = false
        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(SessionRestoreStub.paths(), [], "signed out")
        state.isAuthenticated = true
        await state.loadLinkedIdentitiesIfNeeded()
        XCTAssertEqual(SessionRestoreStub.paths(), [Self.userPath], "control: signed in, it asks")
    }

    // MARK: - Helpers

    private func whileTheAnswerIsOut(_ state: AppState, _ change: () -> Void) async throws {
        let sent = expectation(description: "the read is out")
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.userPath else { return .status(500) }
            sent.fulfill()
            return .held(200, Self.userWithGoogle)
        }
        let read = Task { await state.loadLinkedIdentitiesIfNeeded() }
        await fulfillment(of: [sent], timeout: 5)
        change()
        SessionRestoreStub.releaseHeld(path: Self.userPath)
        await read.value
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1, "control: the answer arrived")
    }
}
