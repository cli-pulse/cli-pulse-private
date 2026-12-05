// 1.65: signing in on the Mac with Apple, Google or GitHub (`MacSignInFlow`).
//
// The real `AppState`, `AuthManager` and `APIClient` against a URLProtocol stub,
// with fakes where the flow meets the system: no browser, no Apple request, no
// window, no Keychain. Texts are asserted in zh-Hans, where a broken lookup or a
// system sentence cannot pass for the app's own line.

#if os(macOS)
import AppKit
import AuthenticationServices
import Combine
import XCTest
@testable import CLIPulseCore

@MainActor
final class MacSignInFlowTests: XCTestCase {

    private static let tokenPath = "/auth/v1/token"
    private nonisolated static let verifyPath = "/auth/v1/verify"
    private nonisolated static let statusesPath = "/rest/v1/rpc/set_provider_account_statuses"
    private static let generic = "登录失败，请重试。"

    private nonisolated static let session =
        #"{"access_token":"access-1","refresh_token":"refresh-1","user":{"id":"00000000-0000-0000-0000-000000000001","email":"someone@example.test"}}"#
    private nonisolated static let profile = #"[{"paired":true,"name":"Someone","email":"someone@example.test"}]"#

    // Two accounts: A's session is kept from before, the person signs in to B.
    private nonisolated static let userPath = "/auth/v1/user"
    private nonisolated static let idA = "00000000-0000-0000-0000-00000000000a"
    private nonisolated static let idB = "00000000-0000-0000-0000-00000000000b"
    private nonisolated static let userA = #"{"id":"\#(idA)","email":"a@example.test"}"#
    private nonisolated static let sessionB =
        #"{"access_token":"access-b","refresh_token":"refresh-b","user":{"id":"\#(idB)","email":"b@example.test"}}"#
    private nonisolated static let tooMany = #"{"error_code":"over_request_rate_limit"}"#
    private nonisolated static let profilesPath = "/rest/v1/profiles"
    private nonisolated static let logoutPath = "/auth/v1/logout"

    private var savedLanguage: String?
    private var states: [AppState] = []

    override func setUp() async throws {
        savedLanguage = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("zh-Hans")
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionRestoreStub.reset()
        SessionRestoreStub.respond { Self.signsIn($0) }
    }

    override func tearDown() async throws {
        states.forEach {
            $0.stopRefreshLoop()
            $0.cancelDeferredSessionRestore()
        }
        states = []
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        LocaleOverrideStore.shared.set(savedLanguage)
    }

    // MARK: - Google and GitHub, to the end

    func test_google_opens_its_page_from_the_sign_in_window() async throws {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }

        let opened = try XCTUnwrap(rig.browser.opened.first)
        XCTAssertEqual(opened.url.path, "/auth/v1/authorize")
        XCTAssertEqual(query("provider", opened.url), "google")
        XCTAssertEqual(query("redirect_to", opened.url), "clipulse://auth/callback")
        XCTAssertEqual(query("code_challenge_method", opened.url), "S256")
        XCTAssertEqual(query("prompt", opened.url), "select_account", "Google asks which account")
        XCTAssertEqual(opened.scheme, "clipulse")
        XCTAssertTrue(opened.anchor === rig.window.anchor, "the anchor is our own window")
        XCTAssertEqual(rig.flow.phase, .waiting(.google))
        XCTAssertEqual(rig.window.presented, 1)
    }

    func test_github_is_asked_for_nothing_extra() async throws {
        let rig = makeRig()
        rig.flow.start(.github)
        await until { rig.browser.opened.count == 1 }
        let opened = try XCTUnwrap(rig.browser.opened.first)
        XCTAssertEqual(query("provider", opened.url), "github")
        XCTAssertNil(query("prompt", opened.url))
    }

    /// The code goes out with the verifier whose hash was in that page's URL.
    func test_the_code_is_exchanged_with_its_own_verifier_and_signs_in() async throws {
        let rig = makeRig()
        rig.state.lastError = "from before"
        rig.flow.start(.google)
        XCTAssertNil(rig.state.lastError)
        await until { rig.browser.opened.count == 1 }
        let opened = try XCTUnwrap(rig.browser.opened.first)

        opened.answer("clipulse://auth/callback?code=code-1")
        XCTAssertEqual(rig.flow.phase, .finishing(.google))
        await until { rig.flow.phase == .signedIn }

        XCTAssertEqual(rig.flow.phase, .signedIn)
        XCTAssertTrue(rig.state.isAuthenticated)
        XCTAssertEqual(rig.state.userEmail, "someone@example.test")
        XCTAssertNil(rig.state.lastError)
        let exchange = try XCTUnwrap(exchanges().first)
        XCTAssertEqual(exchange["auth_code"], "code-1")
        let challenge = CryptoHelpers.sha256HexUtf8(try XCTUnwrap(exchange["code_verifier"]))
        XCTAssertEqual(challenge, hexOfBase64URL(try XCTUnwrap(query("code_challenge", opened.url))))
        XCTAssertEqual(rig.window.closed, 0, "the window stays and says so")
    }

    /// What the sign-in still waits for after the account is current must not
    /// keep "Signing in…" on screen: here the account's provider list, held on
    /// its way to the server.
    func test_success_is_shown_while_the_rest_of_the_sign_in_is_still_out() async throws {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.statusesPath ? .held(200, "{}") : Self.signsIn(request)
        }
        let rig = makeRig(collects: true, flags: .init(readV2: false, writeV2: true))
        rig.state.providerConfigs = [ProviderConfig(kind: .claude)]
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await until { SessionRestoreStub.count(Self.statusesPath) == 1 }

        XCTAssertEqual(SessionRestoreStub.count(Self.statusesPath), 1, "control: it is out, and held")
        XCTAssertTrue(rig.state.isLoading, "control: the sign-in has not returned")
        XCTAssertEqual(rig.flow.phase, .signedIn)

        rig.state.stopRefreshLoop()
        SessionRestoreStub.releaseHeld(path: Self.statusesPath)
        await until { !rig.state.isLoading }
        XCTAssertEqual(rig.flow.phase, .signedIn, "its end changes nothing")
    }

    func test_a_code_our_server_refuses_is_a_failure_with_its_text() async {
        SessionRestoreStub.respond { _ in .status(429, #"{"error_code":"over_request_rate_limit"}"#) }
        let rig = makeRig()
        rig.flow.start(.github)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await until { !rig.flow.phase.isBusy }

        XCTAssertEqual(rig.state.lastError, L10n.serverError.rateLimited)
        XCTAssertEqual(rig.flow.phase, .failed(L10n.serverError.rateLimited))
        XCTAssertFalse(rig.state.isAuthenticated)
    }

    // MARK: - One at a time

    func test_a_second_click_brings_the_window_forward_and_opens_nothing() async {
        let rig = makeRig()
        rig.flow.start(.google)
        rig.flow.start(.google)
        rig.flow.start(.github)
        await until { !rig.browser.opened.isEmpty }
        await settle()
        XCTAssertEqual(rig.browser.opened.count, 1)
        XCTAssertEqual(rig.window.presented, 1)
        XCTAssertEqual(rig.window.broughtForward, 2)
    }

    /// The system holds the session's context provider weakly, and that is its owner.
    func test_the_session_is_kept_until_it_answers_and_not_longer() async throws {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        let opened = try XCTUnwrap(rig.browser.opened.first)
        await settle()
        XCTAssertNotNil(opened.session)

        opened.answer("clipulse://auth/callback?error=access_denied")
        await settle()
        XCTAssertNil(opened.session)
    }

    func test_the_same_callback_twice_is_one_exchange() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await until { rig.flow.phase == .signedIn }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await settle()
        XCTAssertEqual(exchanges().count, 1)
        XCTAssertEqual(rig.flow.phase, .signedIn)
    }

    // MARK: - Cancel

    func test_a_callback_after_cancel_is_dropped() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.flow.cancel()
        XCTAssertEqual(rig.browser.cancelled, 1)
        XCTAssertEqual(rig.window.closed, 1)

        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await settle()
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertNil(rig.state.lastError)
        XCTAssertEqual(SessionRestoreStub.requests().count, 0)
    }

    func test_only_the_session_that_is_out_can_answer() async throws {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.flow.cancel()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 2 }

        rig.browser.opened.first?.answer("clipulse://auth/callback?code=old")
        await settle()
        XCTAssertEqual(rig.flow.phase, .waiting(.google), "the old one is not this one's answer")
        rig.browser.opened.last?.answer("clipulse://auth/callback?code=new")
        await until { rig.flow.phase == .signedIn }
        XCTAssertEqual(exchanges().compactMap { $0["auth_code"] }, ["new"])
    }

    func test_a_cancel_before_the_page_is_ready_opens_no_browser() async {
        let rig = makeRig()
        rig.flow.start(.google)
        rig.flow.cancel()
        await settle()
        XCTAssertEqual(rig.browser.opened.count, 0)
        XCTAssertEqual(rig.flow.phase, .idle)
    }

    func test_closing_the_window_cancels_only_while_waiting() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.window.close()
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertEqual(rig.browser.cancelled, 1)

        rig.flow.start(.google)
        await until { rig.browser.opened.count == 2 }
        rig.browser.opened.last?.answer("clipulse://auth/callback?code=code-1")
        rig.window.close()
        XCTAssertEqual(rig.flow.phase, .finishing(.google), "our server has the code")
        await until { rig.flow.phase == .signedIn }
        XCTAssertEqual(rig.flow.phase, .signedIn)
        XCTAssertTrue(rig.state.isAuthenticated)
        XCTAssertEqual(rig.window.presented, 2, "a closed window is not opened again")
        XCTAssertFalse(rig.window.isOpen)
    }

    func test_closing_the_browser_is_not_an_error() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answered(nil, ASWebAuthenticationSessionError(.canceledLogin))
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertNil(rig.state.lastError)
        XCTAssertFalse(rig.window.isOpen)
    }

    // MARK: - Failures

    func test_a_failure_is_said_in_the_window_and_in_the_form() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?error=access_denied")
        XCTAssertEqual(rig.flow.phase, .failed("已取消登录"))
        XCTAssertEqual(rig.state.lastError, "已取消登录")
        XCTAssertTrue(rig.window.isOpen)

        rig.window.close()
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertEqual(rig.state.lastError, "已取消登录", "the form still says it")
        rig.flow.start(.google)
        XCTAssertNil(rig.state.lastError, "until the next try")
    }

    func test_a_browser_that_does_not_open_is_a_failure() async {
        let rig = makeRig()
        rig.browser.starts = false
        rig.flow.start(.google)
        await until { !rig.flow.phase.isBusy }
        XCTAssertEqual(rig.flow.phase, .failed(Self.generic))
    }

    func test_without_a_window_nothing_is_anchored_anywhere_else() async {
        let rig = makeRig()
        rig.window.anchor = nil
        rig.flow.start(.google)
        await until { !rig.flow.phase.isBusy }
        XCTAssertEqual(rig.flow.phase, .failed(Self.generic))
        rig.flow.start(.apple)
        XCTAssertEqual(rig.flow.phase, .failed(Self.generic))
        XCTAssertEqual(rig.browser.opened.count + rig.apple.asked.count, 0)
    }

    /// QA and a quarantined copy.
    func test_a_runtime_without_our_server_opens_nothing() async {
        let rig = makeRig(cloud: false)
        for method in MacSignInMethod.allCases {
            rig.flow.start(method)
            await settle()
            XCTAssertEqual(rig.flow.phase, .failed(Self.generic), "\(method)")
        }
        XCTAssertEqual(rig.browser.opened.count + rig.apple.asked.count, 0)
    }

    /// Wrong addresses, tokens and doubled codes: `WebSignInAnswerTests` has the
    /// table. Here, that such an answer sends nothing and shows nothing from
    /// its URL.
    func test_a_callback_this_app_did_not_ask_for_sends_nothing() async {
        for callback in WebSignInAnswerTests.refused {
            let rig = makeRig()
            rig.flow.start(.google)
            await until { rig.browser.opened.count == 1 }
            rig.browser.opened.first?.answer(callback)
            XCTAssertEqual(rig.flow.phase, .failed(Self.generic), callback)
            await settle()
            XCTAssertEqual(SessionRestoreStub.requests().count, 0, callback)
        }
    }

    // MARK: - Another way in meanwhile

    func test_a_sign_in_by_another_path_takes_the_browser_back() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.state.isAuthenticated = true
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertEqual(rig.browser.cancelled, 1)
        XCTAssertFalse(rig.window.isOpen)
        rig.flow.start(.google)
        XCTAssertEqual(rig.flow.phase, .idle, "signed in: nothing to start")
    }

    /// Two sign-ins out at once can leave the API client with one account and
    /// the app with the other.
    func test_an_email_code_on_its_way_takes_the_browser_back() async {
        SessionRestoreStub.respond { request in
            request.url?.path == Self.verifyPath ? .held(200, Self.session) : Self.signsIn(request)
        }
        let rig = makeRig()
        rig.state.otpEmail = "someone@example.test"
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }

        let email = Task { await rig.state.verifyOTP(code: "123456") }
        await until { SessionRestoreStub.count(Self.verifyPath) == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await settle()
        XCTAssertEqual(exchanges().count, 0)
        XCTAssertEqual(rig.browser.cancelled, 1)
        XCTAssertEqual(rig.flow.phase, .idle)

        // Nor the other way round: none starts while the code is out.
        rig.flow.start(.github)
        await settle()
        XCTAssertEqual(rig.browser.opened.count, 1)

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await email.value
        XCTAssertTrue(rig.state.isAuthenticated)
        XCTAssertEqual(exchanges().count, 0)
    }

    func test_a_password_takes_the_browser_back_and_a_refused_one_leaves_the_way_free() async {
        SessionRestoreStub.respond { _ in .status(400, #"{"error_code":"invalid_credentials"}"#) }
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        await rig.state.signInWithPassword(email: "someone@example.test", password: "wrong")
        XCTAssertEqual(rig.browser.cancelled, 1)
        XCTAssertEqual(rig.state.lastError, L10n.serverError.invalidCredentials)

        rig.flow.start(.google)
        await until { rig.browser.opened.count == 2 }
        XCTAssertEqual(rig.flow.phase, .waiting(.google))
    }

    /// The form's buttons go out with the request and come back with its answer,
    /// also in a form that was made in between.
    func test_the_form_hears_that_an_email_sign_in_is_out_and_that_it_is_over() async {
        SessionRestoreStub.respond { _ in .held(400, #"{"error_code":"invalid_credentials"}"#) }
        let rig = makeRig()
        XCTAssertFalse(rig.flow.emailSignInIsOut, "control: nothing is out yet")
        var changes = 0
        let watch = rig.flow.objectWillChange.sink { _ in changes += 1 }
        defer { watch.cancel() }

        let password = Task { await rig.state.signInWithPassword(email: "someone@example.test", password: "wrong") }
        await until { SessionRestoreStub.count(Self.tokenPath) == 1 }
        XCTAssertTrue(rig.flow.emailSignInIsOut)
        XCTAssertEqual(changes, 1)

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await password.value
        XCTAssertFalse(rig.flow.emailSignInIsOut)
        XCTAssertEqual(changes, 2)
    }

    /// Our server already has the browser's code, which cannot be taken back.
    /// The form is locked by `isLoading`, and a local refresh that ends while
    /// the exchange is out clears that.
    func test_no_email_code_or_password_goes_out_while_our_server_has_the_browsers_code() async {
        SessionRestoreStub.respond { request in
            request.url?.path == "/auth/v1/token" ? .held(200, Self.session) : Self.signsIn(request)
        }
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await until { SessionRestoreStub.count(Self.tokenPath) == 1 }
        XCTAssertEqual(rig.flow.phase, .finishing(.google), "control: the exchange is out, and held")

        rig.state.isLoading = false
        rig.state.otpEmail = "someone@example.test"
        // Not awaited: without the guard the password's answer is held too.
        let code = Task { await rig.state.verifyOTP(code: "123456") }
        let password = Task { await rig.state.signInWithPassword(email: "someone@example.test", password: "x") }
        await settle()
        XCTAssertEqual(SessionRestoreStub.count(Self.verifyPath), 0)
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "the browser's code only")
        XCTAssertEqual(rig.flow.phase, .finishing(.google))
        XCTAssertEqual(rig.state.otpEmail, "someone@example.test", "the form keeps where it was")

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await until { rig.flow.phase == .signedIn }
        XCTAssertEqual(rig.flow.phase, .signedIn)
        await code.value
        await password.value
    }

    // MARK: - Another account's restore meanwhile
    //
    // A launch without a network keeps account A's session and tries to restore
    // it again later. The person has begun to sign in to account B by then.

    func test_the_window_does_not_announce_a_kept_account_that_comes_back_first() async {
        let kept = await keptAccountAnswers(whileOut: Self.tokenPath, .held(200, Self.sessionB), signIn: browserAnswers)
        XCTAssertEqual(kept.rig.flow.phase, .finishing(.google), "A's answer is not the browser's")

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await until { kept.rig.flow.phase == .signedIn }
        XCTAssertEqual(kept.rig.flow.phase, .signedIn)
        await assertSignedInToB(kept)
    }

    func test_a_failure_is_said_although_a_kept_account_came_back_and_that_one_comes_afterwards() async {
        let kept = await keptAccountAnswers(whileOut: Self.tokenPath, .held(429, Self.tooMany), signIn: browserAnswers)

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await until { !kept.rig.flow.phase.isBusy }
        XCTAssertEqual(kept.rig.flow.phase, .failed(L10n.serverError.rateLimited))
        await assertTheKeptAccountComesBack(kept)
        XCTAssertEqual(kept.rig.flow.phase, .failed(L10n.serverError.rateLimited), "what became of B")
    }

    func test_an_email_code_goes_before_a_kept_account_that_comes_back_first() async {
        let kept = await keptAccountAnswers(whileOut: Self.verifyPath, .held(200, Self.sessionB), signIn: sendCode)

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await until { kept.rig.state.isAuthenticated }
        await assertSignedInToB(kept)
    }

    func test_a_refused_email_code_is_said_and_the_kept_account_comes_afterwards() async {
        let kept = await keptAccountAnswers(whileOut: Self.verifyPath, .held(429, Self.tooMany), signIn: sendCode)

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await until { !kept.rig.state.isLoading }
        XCTAssertEqual(kept.rig.state.lastError, L10n.serverError.rateLimited)
        await assertTheKeptAccountComesBack(kept)
    }

    /// A's restore is due only now: the iPhone was unlocked, its Watch asked for
    /// a token, the network came back.
    func test_a_restore_that_is_due_while_a_sign_in_is_out_waits() async {
        let kept = makeRigWithTriggers()
        let state = kept.rig.state
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        serve(kept: .status(200, Self.userA), Self.verifyPath, .held(429, Self.tooMany))
        await sendCode(kept.rig)
        await until { SessionRestoreStub.count(Self.verifyPath) == 1 }

        state.restoreSessionIfIdle()
        await state.idleSessionRestoreTask?.value
        XCTAssertNotNil(state.deferredSessionRestoreTask, "it waits")
        kept.tryNow()
        await state.deferredSessionRestoreRetryTask?.value
        XCTAssertNotNil(state.deferredSessionRestoreTask, "as long as the sign-in is out")
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 0, "our server is not asked about A")
        XCTAssertFalse(state.isAuthenticated)
        XCTAssertNil(state.lastError, "nothing is said about it")
        XCTAssertEqual(state.selectedTab, .overview, "nor is the screen changed")

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await until { !state.isLoading }
        await assertTheKeptAccountComesBack(kept)
    }

    /// A's session is refused. That signs the app out, and with it goes the form
    /// the person is in: not while their code is on its way.
    func test_a_kept_account_that_is_refused_clears_nothing_under_a_sign_in() async {
        let kept = await makeRigWithKeptAccount()
        let state = kept.rig.state
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.userPath: return .held(403, #"{"code":403,"error_code":"bad_jwt","msg":"token is expired"}"#)
            case "/auth/v1/token": return .status(400, #"{"error_code":"refresh_token_not_found"}"#)
            case Self.verifyPath: return .held(429, Self.tooMany)
            default: return .fail(URLError(.notConnectedToInternet))
            }
        }
        kept.tryNow()
        await until { SessionRestoreStub.count(Self.userPath) == 2 }
        state.otpSent = true
        await sendCode(kept.rig)
        await until { SessionRestoreStub.count(Self.verifyPath) == 1 }

        SessionRestoreStub.releaseHeld(path: Self.userPath)
        await state.deferredSessionRestoreRetryTask?.value
        XCTAssertEqual(SessionRestoreStub.count(Self.tokenPath), 1, "control: the refresh was refused")
        XCTAssertTrue(state.otpSent)
        XCTAssertEqual(state.otpEmail, "b@example.test")
        XCTAssertEqual(state.storedToken, "access-a", "asked about again if the sign-in fails")
        XCTAssertNotNil(state.deferredSessionRestoreTask)

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await until { !state.isLoading }
        XCTAssertTrue(state.otpSent, "the code can be typed again")
    }

    /// The browser's code is here and the task that sends it has not started:
    /// A's try, due at the same moment, runs before it.
    func test_a_restore_that_is_due_as_the_browser_answers_waits_too() async {
        let kept = await makeRigWithKeptAccount()
        serve(kept: .status(200, Self.userA), Self.tokenPath, .held(200, Self.sessionB))
        kept.rig.flow.start(.google)
        await until { kept.rig.browser.opened.count == 1 }
        // No wait between the two.
        kept.tryNow()
        kept.rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-b")

        await kept.rig.state.deferredSessionRestoreRetryTask?.value
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1, "the launch's try only")
        await until { SessionRestoreStub.count(Self.tokenPath) == 1 }
        XCTAssertEqual(kept.rig.flow.phase, .finishing(.google))

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await until { kept.rig.flow.phase == .signedIn }
        await assertSignedInToB(kept)
    }

    /// Called as the iPhone calls them: it has no `MacSignInFlow`, and only the
    /// request itself says that a sign-in is out.
    private static let ways: [(String, @MainActor (AppState) async -> Void)] = [
        ("an email code", { await $0.verifyOTP(code: "123456") }),
        ("a password", { await $0.signInWithPassword(email: "b@example.test", password: "x") }),
        ("Apple", { await $0.signInWithApple(identityToken: "token", nonce: "nonce", fullName: nil, email: nil) }),
        ("a Google token", { await $0.signInWithGoogle(idToken: "token", name: nil, email: nil) }),
        ("a browser's code", { await $0.exchangeOAuthCode(code: "code", codeVerifier: "verifier") }),
    ]

    func test_a_restore_waits_for_every_way_to_sign_in() async {
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        for (way, signIn) in Self.ways {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { _ in .held(429, Self.tooMany) }
            let state = makeRigWithTriggers().rig.state
            let out = Task { await signIn(state) }
            await until { !SessionRestoreStub.requests().isEmpty }

            state.restoreSessionIfIdle()
            await settle()
            XCTAssertEqual(SessionRestoreStub.requests().count, 1, "\(way): A is asked about beside it")
            XCTAssertNotNil(state.deferredSessionRestoreTask, way)

            SessionRestoreStub.releaseHeld()
            await out.value
            XCTAssertEqual(state.signInsOut, 0, way)
            XCTAssertEqual(state.lastError, L10n.serverError.rateLimited, way)
            // Its retry must not be counted for the next one.
            state.cancelDeferredSessionRestore()
        }
    }

    // MARK: - The flag and Demo under a sign-in
    //
    // On the iPhone `isLoading` keeps the buttons off, Try Demo among them, and a
    // sign-in's answer signs in over Demo without leaving it.

    /// A's restore is still finishing (its provider list held on its way to our
    /// server) when the person signs out and sends a code for B. A's end leaves
    /// the flag to B's sign-in.
    func test_a_restore_that_ends_under_the_next_sign_in_leaves_it_the_flag() async {
        let state = makeRig(collects: true, flags: .init(readV2: false, writeV2: true)).state
        state.providerConfigs = [ProviderConfig(kind: .claude)]
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.userPath: return .status(200, Self.userA)
            case Self.profilesPath: return .status(200, #"[{"paired":true,"name":"A","email":"a@example.test"}]"#)
            case Self.statusesPath: return .held(200, "{}")
            case Self.verifyPath: return .held(429, Self.tooMany)
            case Self.logoutPath: return .status(204, "")
            default: return .fail(URLError(.notConnectedToInternet))
            }
        }
        var refreshes = 0
        let refreshed = NotificationCenter.default.publisher(for: .cliPulseDidRefresh, object: state)
            .sink { _ in refreshes += 1 }
        defer { refreshed.cancel() }
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        let restore = Task { await state.restoreSession() }
        await until { SessionRestoreStub.count(Self.statusesPath) == 1 }
        XCTAssertEqual(state.userId, Self.idA, "control: A is restored, and the rest of it is held")
        XCTAssertTrue(state.isLoading)

        state.signOut()
        state.otpEmail = "b@example.test"
        let b = Task { await state.verifyOTP(code: "123456") }
        await until { SessionRestoreStub.count(Self.verifyPath) == 1 }
        XCTAssertTrue(state.isSignInOnItsWay, "control: B's code is out")
        XCTAssertEqual(refreshes, 0, "control: A's restore is still out")

        SessionRestoreStub.releaseHeld(path: Self.statusesPath)
        await restore.value
        XCTAssertEqual(refreshes, 1, "control: A's restore has ended")
        XCTAssertTrue(state.isLoading, "B's, so the buttons stay off")

        SessionRestoreStub.releaseHeld(path: Self.verifyPath)
        await b.value
        XCTAssertFalse(state.isSignInOnItsWay)
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.lastError, L10n.serverError.rateLimited)
        await until { !state.api.hasPendingSignOut }
    }

    /// Whatever asks for Demo while a sign-in is out, Demo is not entered.
    func test_demo_is_not_entered_while_a_sign_in_is_out() async {
        for (way, signIn) in Self.ways {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { _ in .held(429, Self.tooMany) }
            let state = makeRig().state
            let out = Task { await signIn(state) }
            await until { !SessionRestoreStub.requests().isEmpty }
            XCTAssertTrue(state.isSignInOnItsWay, way)

            state.enterDemoMode()
            XCTAssertFalse(state.isDemoMode, way)
            XCTAssertFalse(state.isAuthenticated, way)

            SessionRestoreStub.releaseHeld()
            await out.value
            XCTAssertFalse(state.isSignInOnItsWay, way)
            XCTAssertEqual(state.lastError, L10n.serverError.rateLimited, way)
            state.enterDemoMode()
            XCTAssertTrue(state.isDemoMode, "\(way): once it has ended, Demo can be entered")
        }
    }

    /// Signed out while the restore's entitlement check is out: nothing after
    /// the check runs for the session left, and no refresh tells the iPhone's
    /// Watch about it. The check does not wait in a test (no StoreKit), so the
    /// sign-out comes with its first change.
    func test_a_sign_out_during_the_entitlement_check_ends_the_rest_of_the_restore() async {
        let state = makeRig(collects: true).state
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case Self.userPath: return .status(200, Self.userA)
            case Self.profilesPath: return .status(200, #"[{"paired":true,"name":"A","email":"a@example.test"}]"#)
            case Self.logoutPath: return .status(204, "")
            default: return .fail(URLError(.notConnectedToInternet))
            }
        }
        var refreshes = 0
        let refreshed = NotificationCenter.default.publisher(for: .cliPulseDidRefresh, object: state)
            .sink { _ in refreshes += 1 }
        defer { refreshed.cancel() }
        var signedOut = false
        let checked = state.subscriptionManager.objectWillChange.sink { _ in
            // Once, and only after A is in: the sign-out's own reset of the
            // tier comes through here too.
            guard !signedOut, state.isAuthenticated else { return }
            signedOut = true
            state.signOut()
        }
        defer { checked.cancel() }
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")

        await state.restoreSession()
        XCTAssertTrue(signedOut, "control: signed out during the check")
        XCTAssertFalse(state.isAuthenticated)
        XCTAssertFalse(state.isLoading)
        await settle()
        XCTAssertEqual(refreshes, 0, "no refresh for the session left")
        XCTAssertNil(state.dataRefreshManager.refreshTask, "nor one owed")
        await until { !state.api.hasPendingSignOut }
    }

    // MARK: - Accepted, and then no profile
    //
    // Our server has accepted the sign-in and started a session for it, and the
    // profile, read right after it, does not come. That sign-in has failed.

    func test_a_sign_in_without_its_profile_fails_and_the_kept_account_has_its_own_tokens() async {
        let kept = await keptAccountAnswers(
            whileOut: Self.tokenPath, .held(200, Self.sessionB), profileOfB: .status(500), signIn: browserAnswers)
        let state = kept.rig.state

        SessionRestoreStub.releaseHeld(path: Self.tokenPath)
        await until { !kept.rig.flow.phase.isBusy }
        let said = state.lastError ?? ""
        XCTAssertFalse(said.isEmpty)
        XCTAssertEqual(kept.rig.flow.phase, .failed(said))
        let held = await state.api.getToken()
        XCTAssertNil(held, "the client does not go on holding B")
        XCTAssertEqual(state.storedToken, "access-a")

        await assertTheKeptAccountComesBack(kept)
        XCTAssertEqual(state.storedRefreshToken, "refresh-a")
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.userPath).last, "access-a", "asked with its own token")
    }

    /// Every way in, with no other account kept: the client ends up with nothing,
    /// and the session nobody can use is ended on our server.
    func test_a_sign_in_without_its_profile_leaves_no_session_anywhere() async {
        for (way, signIn) in Self.ways {
            SessionRestoreStub.reset()
            SessionRestoreStub.respond { request in
                switch request.url?.path {
                case Self.logoutPath: return .status(204, "")
                case Self.profilesPath: return .status(500)
                default: return .status(200, Self.sessionB)
                }
            }
            let state = makeRig().state
            await signIn(state)
            XCTAssertFalse(state.isAuthenticated, way)
            XCTAssertNotNil(state.lastError, way)
            let access = await state.api.getToken()
            let refresh = await state.api.getRefreshToken()
            XCTAssertNil(access, way)
            XCTAssertNil(refresh, way)
            XCTAssertEqual(state.storedToken, "", way)

            await until { SessionRestoreStub.count(Self.logoutPath) == 1 }
            XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-b"], way)
            SessionRestoreStub.assertEveryLogoutIsLocal()
        }
    }

    /// A renewal would write B's new pair over A's, before B is signed in.
    func test_the_profile_read_renews_nothing() async {
        let state = makeRig().state
        await state.api.setTokenRefreshHandler { AppState.persistRotatedTokens(access: $0, refresh: $1) }
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        serve(kept: .status(500), Self.verifyPath, .status(200, Self.sessionB), profileOfB: .status(401))
        state.otpEmail = "b@example.test"
        await state.verifyOTP(code: "123456")

        XCTAssertFalse(state.isAuthenticated)
        XCTAssertEqual(SessionRestoreStub.count(Self.profilesPath), 1)
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), [])
        XCTAssertEqual(state.storedToken, "access-a")
        XCTAssertEqual(state.storedRefreshToken, "refresh-a")
    }

    /// What the client holds by the time the read fails may be another sign-in's
    /// session, or one that is being signed out of. Neither is this one's to take.
    func test_a_failed_profile_read_takes_only_its_own_session() async {
        let api = makeRig().state.api
        serve(kept: .status(500), Self.tokenPath, .status(200, Self.sessionB), profileOfB: .held(500, "{}"))
        let b = Task { _ = try? await api.signInWithPassword(email: "b@example.test", password: "x") }
        await until { SessionRestoreStub.count(Self.profilesPath) == 1 }
        await api.installExternalAuthenticatedSession(
            accessToken: "access-c", refreshToken: "refresh-c", userID: Self.idA, transitionGeneration: 0)
        SessionRestoreStub.releaseHeld(path: Self.profilesPath)
        await b.value
        let newer = await api.getToken()
        XCTAssertEqual(newer, "access-c")
        XCTAssertEqual(SessionRestoreStub.count(Self.logoutPath), 0)

        // Signed out of while its profile is out: the sign-out ends it, once.
        let again = Task { _ = try? await api.signInWithPassword(email: "b@example.test", password: "x") }
        await until { SessionRestoreStub.count(Self.profilesPath) == 2 }
        let fence = api.fenceCurrentSession()
        SessionRestoreStub.releaseHeld(path: Self.profilesPath)
        await again.value
        let removed = await api.signOutServer(fence: fence, snapshot: .init(accessToken: nil, refreshToken: nil))
        XCTAssertEqual(removed, "access-b", "still there for the sign-out")
        await settle()
        XCTAssertEqual(SessionRestoreStub.authorizations(Self.logoutPath), ["access-b"])
    }

    /// The window may still be open when the person signs out in Settings.
    func test_signing_out_takes_back_youre_signed_in() async {
        let rig = makeRig()
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-1")
        await until { rig.flow.phase == .signedIn }
        await settle()
        XCTAssertEqual(rig.flow.phase, .signedIn, "control: the sign-in itself does not close it")
        XCTAssertTrue(rig.window.isOpen)

        rig.state.isAuthenticated = false
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertFalse(rig.window.isOpen)

        rig.flow.start(.github)
        await until { rig.browser.opened.count == 2 }
        XCTAssertEqual(rig.flow.phase, .waiting(.github), "and the way in is free again")
    }

    // MARK: - Apple

    /// Apple gets the hash and signs it into the token; our server gets the
    /// value and hashes it itself.
    func test_apple_gets_the_hash_of_the_nonce_and_our_server_the_nonce() async throws {
        let rig = makeRig()
        rig.flow.start(.apple)
        let asked = try XCTUnwrap(rig.apple.asked.first)
        XCTAssertEqual(asked.nonceHash, CryptoHelpers.sha256HexUtf8("raw-nonce"))
        XCTAssertTrue(asked.anchor === rig.window.anchor)
        XCTAssertNotNil(asked.session, "kept while it is out")
        XCTAssertEqual(rig.flow.phase, .waiting(.apple))

        asked.answered(.success(.init(identityToken: "apple-token", fullName: "Some One", email: "relay@example.test")))
        XCTAssertEqual(rig.flow.phase, .finishing(.apple))
        await until { rig.flow.phase == .signedIn }
        XCTAssertEqual(rig.flow.phase, .signedIn)
        XCTAssertEqual(rig.state.userName, "Some One")
        XCTAssertEqual(rig.state.userEmail, "relay@example.test")
        let sent = try XCTUnwrap(bodies(grant: "id_token").first)
        XCTAssertEqual(sent["provider"], "apple")
        XCTAssertEqual(sent["id_token"], "apple-token")
        XCTAssertEqual(sent["nonce"], "raw-nonce")
    }

    func test_apple_endings_each_have_their_own_text() async {
        let rig = makeRig()
        rig.flow.start(.apple)
        rig.apple.asked.last?.answered(.failure(ASAuthorizationError(.canceled)))
        XCTAssertEqual(rig.flow.phase, .idle)
        XCTAssertNil(rig.state.lastError)

        rig.flow.start(.apple)
        rig.apple.asked.last?.answered(.failure(ASAuthorizationError(.unknown)))
        XCTAssertEqual(rig.flow.phase, .failed(Self.generic))

        for token in [nil, ""] as [String?] {
            rig.flow.start(.apple)
            rig.apple.asked.last?.answered(.success(.init(identityToken: token, fullName: nil, email: nil)))
            XCTAssertEqual(rig.flow.phase, .failed("Apple 授权未返回身份令牌"))
        }
        await settle()
        XCTAssertEqual(SessionRestoreStub.requests().count, 0)
    }

    func test_without_random_bytes_apple_is_not_asked() {
        let rig = makeRig(nonce: { throw AuthNonceError.randomFailed(-1) })
        rig.flow.start(.apple)
        XCTAssertEqual(rig.flow.phase, .failed("无法生成安全的登录随机数，请重试。"))
        XCTAssertEqual(rig.apple.asked.count, 0)
    }

    func test_cancel_takes_apples_sheet_back() {
        let rig = makeRig()
        rig.flow.start(.apple)
        rig.flow.cancel()
        XCTAssertEqual(rig.apple.cancelled, 1)
        rig.apple.asked.first?.answered(.success(.init(identityToken: "late", fullName: nil, email: nil)))
        XCTAssertEqual(rig.flow.phase, .idle)
    }

    /// The real seams: a Developer ID build has no Apple code to call.
    func test_the_live_seams_have_an_apple_request_only_where_apple_is_offered() {
        XCTAssertEqual(MacSignInFlow.Seams.live.appleRequest != nil, MacSignInMethod.offersApple)
    }

    // MARK: - Helpers

    private struct Rig {
        let state: AppState
        let flow: MacSignInFlow
        let window: FakeSignInWindow
        let browser: FakeBrowser
        let apple: FakeApple
    }

    /// `collects` lets a refresh run (it reads nothing of this Mac's here: see
    /// `RefreshAfterSessionRestoreTests`); everything else is off, and only the
    /// stub answers.
    private func makeRig(
        cloud: Bool = true, collects: Bool = false,
        flags: ProviderAccountFeatureFlags = .init(readV2: false, writeV2: false),
        nonce: @escaping () throws -> String = { "raw-nonce" }
    ) -> Rig {
        let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
            session: SessionRestoreStub.session(), providerAccountFlags: flags)
        let state = AppState(
            runtimeEnvironment: Self.runtime(cloud: cloud, collects: collects),
            defaults: UploadOutcomeTests.freshDefaults(), api: api, performLaunchSetup: false)
        states.append(state)
        let window = FakeSignInWindow(), browser = FakeBrowser(), apple = FakeApple()
        let flow = MacSignInFlow(state: state, seams: .init(
            window: window, webSession: browser.open, appleRequest: apple.ask, nonce: nonce))
        state.macSignIn = flow
        return Rig(state: state, flow: flow, window: window, browser: browser, apple: apple)
    }

    /// A rig whose deferred restore is driven by the test.
    private struct Kept {
        let rig: Rig
        let network: DeferredSessionRestoreTriggerTests.FakeNetwork
        let clock: DeferredSessionRestoreTriggerTests.Clock

        /// A's next try, at once and not in the backoff's real seconds.
        @MainActor func tryNow() {
            clock.now += 6
            network.comeBack()
        }
    }

    private func makeRigWithTriggers() -> Kept {
        let rig = makeRig()
        let network = DeferredSessionRestoreTriggerTests.FakeNetwork()
        let clock = DeferredSessionRestoreTriggerTests.Clock()
        rig.state.makeNetworkReturnMonitor = { network }
        rig.state.deferredSessionRestoreClock = { clock.now }
        return Kept(rig: rig, network: network, clock: clock)
    }

    /// A launch that found no network: A's session is kept, its restore deferred.
    private func makeRigWithKeptAccount() async -> Kept {
        let kept = makeRigWithTriggers()
        SessionRestoreStub.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        await kept.rig.state.restoreSession()
        XCTAssertNotNil(kept.rig.state.deferredSessionRestoreTask, "control: deferred")
        XCTAssertEqual(SessionRestoreStub.count(Self.userPath), 1, "control: the launch's try")
        return kept
    }

    /// Our server: what it says about A's kept session, and to B's sign-in at `path`.
    private func serve(
        kept: SessionRestoreStub.Answer, _ path: String, _ signIn: SessionRestoreStub.Answer,
        profileOfB: SessionRestoreStub.Answer = .status(200, #"[{"paired":false,"name":"B","email":"b@example.test"}]"#)
    ) {
        SessionRestoreStub.respond { request in
            guard let url = request.url else { return .status(500) }
            if url.path == Self.userPath { return kept }
            if url.path == path { return signIn }
            if url.path == Self.logoutPath { return .status(204, "") }
            guard url.path == Self.profilesPath else { return .fail(URLError(.notConnectedToInternet)) }
            return url.absoluteString.contains(Self.idA)
                ? .status(200, #"[{"paired":false,"name":"A","email":"a@example.test"}]"#) : profileOfB
        }
    }

    /// A's restore is out again when the person signs in to B, and is answered
    /// while B's request is out, and held.
    private func keptAccountAnswers(
        whileOut path: String, _ answer: SessionRestoreStub.Answer,
        profileOfB: SessionRestoreStub.Answer = .status(200, #"[{"paired":false,"name":"B","email":"b@example.test"}]"#),
        signIn: @MainActor (Rig) async -> Void
    ) async -> Kept {
        let kept = await makeRigWithKeptAccount()
        let state = kept.rig.state
        serve(kept: .held(200, Self.userA), path, answer, profileOfB: profileOfB)
        kept.tryNow()
        await until { SessionRestoreStub.count(Self.userPath) == 2 }
        await signIn(kept.rig)
        await until { SessionRestoreStub.count(path) == 1 }
        XCTAssertEqual(SessionRestoreStub.count(path), 1, "control: B's sign-in is out")

        SessionRestoreStub.releaseHeld(path: Self.userPath)
        await state.deferredSessionRestoreRetryTask?.value
        XCTAssertEqual(SessionRestoreStub.count(Self.profilesPath), 1, "control: A was answered")
        XCTAssertFalse(state.isAuthenticated, "A does not come in under B's sign-in")
        let held = await state.api.getToken()
        XCTAssertNil(held, "nor stay in the API client")
        XCTAssertEqual(state.storedToken, "access-a", "A is kept")
        XCTAssertNotNil(state.deferredSessionRestoreTask, "and still owed")
        return kept
    }

    private func browserAnswers(_ rig: Rig) async {
        rig.flow.start(.google)
        await until { rig.browser.opened.count == 1 }
        rig.browser.opened.first?.answer("clipulse://auth/callback?code=code-b")
    }

    private func sendCode(_ rig: Rig) async {
        rig.state.otpEmail = "b@example.test"
        Task { await rig.state.verifyOTP(code: "123456") }
    }

    /// The app, the API client and the Keychain hold B; nothing is owed to A.
    private func assertSignedInToB(_ kept: Kept) async {
        let state = kept.rig.state
        XCTAssertTrue(state.isAuthenticated)
        XCTAssertEqual(state.userId, Self.idB)
        XCTAssertEqual(state.userEmail, "b@example.test", "the address the window shows")
        let held = await state.api.getToken()
        XCTAssertEqual(held, "access-b")
        XCTAssertEqual(state.storedToken, "access-b")
        XCTAssertNil(state.deferredSessionRestoreTask)
        XCTAssertFalse(kept.network.isWatching)
    }

    /// B's sign-in has failed, and A's restore is tried again.
    private func assertTheKeptAccountComesBack(_ kept: Kept) async {
        let state = kept.rig.state
        XCTAssertFalse(state.isAuthenticated, "control: B failed")
        XCTAssertNotNil(state.deferredSessionRestoreTask, "A's restore is owed")
        serve(kept: .status(200, Self.userA), Self.verifyPath, .status(500))
        kept.tryNow()
        await until { state.isAuthenticated }
        XCTAssertTrue(state.isAuthenticated)
        XCTAssertEqual(state.userId, Self.idA)
        let held = await state.api.getToken()
        XCTAssertEqual(held, "access-a")
        XCTAssertEqual(state.storedToken, "access-a")
    }

    private static func runtime(cloud: Bool, collects: Bool) -> CLIPulseRuntimeEnvironment {
        CLIPulseRuntimeEnvironment(
            channel: .production, bundleIdentifier: "test.mac-sign-in",
            fixedUserHome: nil, resolvedFixedUserHome: nil,
            capabilities: .init(
                allowsTelemetry: false, allowsUnsandboxedMigration: false, allowsHelperRegistration: false,
                allowsPermissionSnapshot: false, allowsStoreKitBootstrap: false, allowsLiveCollection: collects,
                allowsWidgetPublishing: false, allowsProductionCloudEndpoints: cloud, allowsPassiveDiscovery: false,
                allowsInMemoryDemoRendering: false, allowsBookmarkRestoration: false, allowsPetRestoration: false,
                allowsHelperManifestRefresh: false, allowsAppUpdateRefresh: false,
                allowsCurrencyNetworkRefresh: false, allowsCloudSessionRestore: false,
                allowsBackgroundActivityAssertion: false),
            allowsProductionCloudEndpoints: cloud, shouldResetQAExperience: false)
    }

    private nonisolated static func signsIn(_ request: URLRequest) -> SessionRestoreStub.Answer {
        switch request.url?.path {
        case "/auth/v1/token", "/auth/v1/verify": return .status(200, session)
        case "/rest/v1/profiles": return .status(200, profile)
        default: return .fail(URLError(.notConnectedToInternet))
        }
    }

    private func exchanges() -> [[String: String]] { bodies(grant: "pkce") }

    private func bodies(grant: String) -> [[String: String]] {
        SessionRestoreStub.requests().compactMap { request in
            guard let url = request.url, url.path == Self.tokenPath, query("grant_type", url) == grant,
                  let body = request.httpBody else { return nil }
            return (try? JSONSerialization.jsonObject(with: body)) as? [String: String]
        }
    }

    private func query(_ name: String, _ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    private func hexOfBase64URL(_ text: String) -> String? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)?.map { String(format: "%02x", $0) }.joined()
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        for _ in 0..<20 { await Task.yield() }
    }

    private func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

// MARK: - Which answers count

final class WebSignInAnswerTests: XCTestCase {

    /// None of these is the answer this app asked for.
    static let refused = [
        "clipulse://pair?code=x",
        "clipulse://other/callback?code=x",
        "clipulse://auth/other?code=x",
        "clipulse://auth/callback/more?code=x",
        "clipulse://auth?code=x",
        "clipulse:/auth/callback?code=x",
        "https://auth/callback?code=x",
        "clipulse://someone@auth/callback?code=x",
        "clipulse://someone:secret@auth/callback?code=x",
        "clipulse://auth:1234/callback?code=x",
        "clipulse://other/callback?error=server_error&error_description=Call+this+number",
        "clipulse://auth/callback",
        "clipulse://auth/callback?code=",
        "clipulse://auth/callback?code=x&code=y",
        "clipulse://auth/callback?code=x#code=y",
        "clipulse://auth/callback#code=x",
        "clipulse://auth/callback?code=x&access_token=t",
        "clipulse://auth/callback?code=x&refresh_token=t",
        "clipulse://auth/callback?code=x&id_token=t",
        "clipulse://auth/callback?code=x#access_token=t&refresh_token=u",
        "clipulse://auth/callback#access_token=t&refresh_token=u&token_type=bearer",
        "clipulse://auth/callback?error=access_denied&access_token=t",
    ]

    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("zh-Hans")
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedLanguage)
        super.tearDown()
    }

    private func read(_ callback: String) throws -> WebSignInAnswer {
        WebSignInAnswer.read(callbackURL: try XCTUnwrap(URL(string: callback), callback), error: nil)
    }

    func test_anything_but_the_answer_we_asked_for_is_refused_without_a_detail() throws {
        for callback in Self.refused {
            XCTAssertEqual(try read(callback), .failed("登录失败，请重试。"), callback)
        }
        XCTAssertEqual(WebSignInAnswer.read(callbackURL: nil, error: nil), .failed("登录失败，请重试。"))
    }

    func test_the_answer_we_asked_for() throws {
        XCTAssertEqual(try read("clipulse://auth/callback?code=abc-1"), .code("abc-1"))
        XCTAssertEqual(try read("clipulse://auth/callback?code=abc-1&state=s#"), .code("abc-1"))
    }

    /// Supabase repeats an error in the query and in the fragment.
    func test_an_error_wins_over_a_code_wherever_it_is() throws {
        let denied = WebSignInAnswer.failed("已取消登录")
        XCTAssertEqual(try read("clipulse://auth/callback?error=access_denied&code=x"), denied)
        XCTAssertEqual(try read("clipulse://auth/callback?code=x#error=access_denied"), denied)
        XCTAssertEqual(
            try read("clipulse://auth/callback?error=server_error&error_description=Database+error%20here"
                + "#error=server_error&error_description=Database+error%20here&sb="),
            .failed("登录失败，请重试。 (Database error here)"))
    }

    func test_a_long_description_is_cut_off() throws {
        let long = String(repeating: "a", count: 5_000)
        guard case .failed(let text) = try read("clipulse://auth/callback?error=x&error_description=\(long)") else {
            return XCTFail("not a failure")
        }
        XCTAssertLessThan(text.count, 250)
    }

    func test_the_systems_own_errors() {
        XCTAssertEqual(
            WebSignInAnswer.read(callbackURL: nil, error: ASWebAuthenticationSessionError(.canceledLogin)), .dismissed)
        XCTAssertEqual(
            WebSignInAnswer.read(
                callbackURL: URL(string: "clipulse://auth/callback?code=x"),
                error: ASWebAuthenticationSessionError(.presentationContextInvalid)),
            .failed("登录失败，请重试。"))
    }
}

// MARK: - Which ways in there are

final class MacSignInMethodTests: XCTestCase {
    /// CI runs the suite both ways.
    func test_apple_is_offered_in_the_app_store_build_only() {
        #if DEVID_BUILD
        XCTAssertFalse(MacSignInMethod.offersApple)
        XCTAssertEqual(MacSignInMethod.offered(), [.google, .github])
        #else
        XCTAssertTrue(MacSignInMethod.offersApple)
        XCTAssertEqual(MacSignInMethod.offered(), [.apple, .google, .github])
        #endif
    }

    func test_apple_comes_first_where_it_is_offered() {
        XCTAssertEqual(MacSignInMethod.offered(apple: true), [.apple, .google, .github])
        XCTAssertEqual(MacSignInMethod.offered(apple: false), [.google, .github])
    }

    /// The raw value is what Supabase is asked for.
    func test_the_names_supabase_knows() {
        XCTAssertEqual(MacSignInMethod.allCases.map(\.rawValue), ["apple", "google", "github"])
        XCTAssertEqual(MacSignInMethod.allCases.map(\.brand), ["Apple", "Google", "GitHub"])
    }
}

// MARK: - Fakes

@MainActor
final class FakeSignInWindow: MacSignInWindowing {
    var anchor: NSWindow? = NSWindow()
    private(set) var isOpen = false
    private(set) var presented = 0
    private(set) var broughtForward = 0
    private(set) var closed = 0
    private weak var flow: MacSignInFlow?

    func present(_ flow: MacSignInFlow) {
        self.flow = flow
        isOpen = true
        presented += 1
    }

    func bringForward() { if isOpen { broughtForward += 1 } }

    /// Also the person's own close button.
    func close() {
        guard isOpen else { return }
        isOpen = false
        closed += 1
        flow?.windowClosed()
    }
}

@MainActor
private final class FakeSession: MacSignInSession {
    let starts: Bool
    let onCancel: () -> Void
    init(starts: Bool, onCancel: @escaping () -> Void) { self.starts = starts; self.onCancel = onCancel }
    func start() -> Bool { starts }
    func cancel() { onCancel() }
}

@MainActor
private final class FakeBrowser {
    /// Holds the session weakly, as the system does.
    final class Opened {
        let url: URL
        let scheme: String
        let anchor: NSWindow
        let answered: @MainActor (URL?, Error?) -> Void
        weak var session: FakeSession?
        init(_ url: URL, _ scheme: String, _ anchor: NSWindow, _ answered: @escaping @MainActor (URL?, Error?) -> Void) {
            self.url = url; self.scheme = scheme; self.anchor = anchor; self.answered = answered
        }
        @MainActor func answer(_ callback: String) { answered(URL(string: callback), nil) }
    }

    var starts = true
    private(set) var opened: [Opened] = []
    private(set) var cancelled = 0

    func open(
        _ url: URL, _ scheme: String, _ anchor: NSWindow, _ answered: @escaping @MainActor (URL?, Error?) -> Void
    ) -> MacSignInSession {
        let session = FakeSession(starts: starts) { [weak self] in self?.cancelled += 1 }
        let entry = Opened(url, scheme, anchor, answered)
        entry.session = session
        opened.append(entry)
        return session
    }
}

@MainActor
private final class FakeApple {
    final class Asked {
        let nonceHash: String
        let anchor: NSWindow
        let answered: @MainActor (Result<AppleIDAnswer, Error>) -> Void
        weak var session: FakeSession?
        init(_ nonceHash: String, _ anchor: NSWindow, _ answered: @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void) {
            self.nonceHash = nonceHash; self.anchor = anchor; self.answered = answered
        }
    }

    private(set) var asked: [Asked] = []
    private(set) var cancelled = 0

    func ask(
        _ nonceHash: String, _ anchor: NSWindow, _ answered: @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void
    ) -> MacSignInSession {
        let session = FakeSession(starts: true) { [weak self] in self?.cancelled += 1 }
        let entry = Asked(nonceHash, anchor, answered)
        entry.session = session
        asked.append(entry)
        return session
    }
}
#endif
