#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): the app while one of its keychain dialogs is up and nobody
/// answers it.
///
/// Measured on macOS 27.2.1: every other keychain call of the process then
/// waits for the answer, also for an item it made itself. Up to 1.63.4 the end
/// of every refresh read the helper's secret on the main thread, and the
/// Developer ID build's menu and the Sessions tab did on every redraw: once a
/// refresh no longer stops at the dialog, the app would have. `FakeKeychain`
/// makes calls wait the same way and counts them (`stalls`).
final class KeychainOpenDialogTests: FakeKeychainTestCase {
    private static let user = "00000000-0000-0000-0000-00000000000a"
    private static let device = "00000000-0000-0000-0000-0000000000d1"
    private static let tokenPath = "/auth/v1/token"

    private var clock = ManualClock()
    private var suites: [String] = []

    override var installsItInTheApp: Bool { true }

    override func setUp() {
        super.setUp()
        clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        suites = []
        SessionRestoreStub.reset()
        SessionTokenStore.shared.resetForTesting()
        HelperConfig.recordDefaultsForTesting = defaults("record")
    }

    override func tearDown() {
        releaseAndJoinWorkers()
        HelperConfig.recordDefaultsForTesting = nil
        SessionTokenStore.shared.resetForTesting()
        SessionRestoreStub.reset()
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func defaults(_ name: String) -> UserDefaults {
        let suite = "test.keychain-open-dialog.\(name).\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// The pairing record as the app writes it, without the secret.
    private func pairThisMac() throws {
        struct Record: Codable { let deviceId, userId, deviceName, helperVersion: String }
        let record = Record(deviceId: Self.device, userId: Self.user, deviceName: "Mac", helperVersion: "1.0.0")
        HelperConfig.recordDefaultsForTesting?.set(try JSONEncoder().encode(record), forKey: "helper_config")
    }

    private func putOwn(_ key: String, _ value: String, trusted: Bool = true) {
        fake.put(service: KeychainHelper.service, account: key, value: value, trusted: trusted)
    }

    private func own(_ key: String) -> String? { fake.value(service: KeychainHelper.service, account: key) }

    /// Runs `body` on the main actor and fails, instead of hanging, when it
    /// does not finish.
    @MainActor
    private func finishes(_ name: String, _ body: @escaping @MainActor () async -> Void) {
        let done = expectation(description: name)
        Task { @MainActor in
            await body()
            done.fulfill()
        }
        wait(for: [done], timeout: Self.deadline)
    }

    @MainActor
    private func signedInApp() -> AppState {
        let state = AppState(
            runtimeEnvironment: TestRuntimeFixtures.productionApp,
            defaults: defaults("app"),
            api: APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                           session: SessionRestoreStub.session()),
            performLaunchSetup: false)
        state.isAuthenticated = true
        state.userId = Self.user
        return state
    }

    // MARK: - What the app does on its own

    @MainActor
    func test_whatARefreshAndTheViewsDo_neverWaitsForTheDialog() throws {
        try pairThisMac()
        putOwn(HelperConfig.secretKeychainKey, "secret")
        putOwn(AppState.tokenKeychainKey, "access-1")
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1")
        let state = signedInApp()
        let dialog = openDialog(clock: clock)

        // The end of a pass, and what a sign-in or a launch sends.
        finishes("the reports") {
            await state.reportCollectorStatusIfNeeded([:])
            await state.reportAppVersionIfNeeded()
        }
        // The start of every refresh.
        state.saveUnsavedSessionTokens()
        // Drawn by the menu and the Sessions tab.
        XCTAssertEqual(state.selfDeviceId, Self.device, "the pairing record is enough")
        _ = state.canStartLocalManagedSession
        // A deferred restore's timer.
        XCTAssertEqual(state.storedTokenRead, .locked, "a session that cannot be read now is not a missing one")
        XCTAssertEqual(state.storedRefreshTokenRead, .locked)
        XCTAssertFalse(state.storedSessionIsAbsent)
        // The daily upload's device.
        XCTAssertNil(HelperConfig.loadIfMatchesQuietly(
            authenticatedUserId: Self.user, runtimeEnvironment: TestRuntimeFixtures.productionApp))
        XCTAssertEqual(HelperConfig.pairedDeviceId(
            authenticatedUserId: Self.user, runtimeEnvironment: TestRuntimeFixtures.productionApp), Self.device)

        XCTAssertEqual(fake.stalls, [], "a call waited for the dialog")
        XCTAssertEqual(SessionRestoreStub.requests().count, 0)

        answer(dialog)
        XCTAssertEqual(state.storedTokenRead, .value("access-1"), "control: readable once it is answered")
        XCTAssertEqual(HelperConfig.loadIfMatchesQuietly(
            authenticatedUserId: Self.user, runtimeEnvironment: TestRuntimeFixtures.productionApp)?.helperSecret, "secret")
    }

    /// Nor does macOS ask about the secret itself: these reads run on their own.
    @MainActor
    func test_aSecretMacOSWouldAskAbout_isNotReadForAReport() throws {
        try pairThisMac()
        putOwn(HelperConfig.secretKeychainKey, "secret", trusted: false)
        let state = signedInApp()
        finishes("the reports") { await state.reportCollectorStatusIfNeeded([:]) }
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: KeychainHelper.service, account: HelperConfig.secretKeychainKey).map(\.dialogsAllowed), [false])
        XCTAssertEqual(SessionRestoreStub.requests().count, 0)
    }

    /// Control: a call that does not go quietly waits, and on the main thread
    /// the fake says so instead of hanging.
    @MainActor
    func test_control_anOpenCallOnTheMainThread_isSeenToStall() {
        putOwn(AppState.tokenKeychainKey, "access-1")
        let dialog = openDialog(clock: clock)
        XCTAssertNil(KeychainHelper.load(key: AppState.tokenKeychainKey))
        XCTAssertEqual(fake.stalls, [FakeKeychain.Stall(service: KeychainHelper.service, onMainThread: true)])
        answer(dialog)
    }

    // MARK: - Renewing the session

    /// The new pair is in use at once, and kept; nothing waits. The session is
    /// not renewed again before the first pair is saved, so the Keychain is
    /// never more than one renewal behind.
    @MainActor
    func test_aRenewal_isNotLost_andWaitsForNothing() {
        putOwn(AppState.tokenKeychainKey, "access-1")
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1")
        let renewals = LockedValue(1)
        SessionRestoreStub.respond { _ in
            renewals.mutate { $0 += 1 }
            return .status(200, #"{"access_token":"access-\#(renewals.value)","refresh_token":"refresh-\#(renewals.value)"}"#)
        }
        let api = APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                            session: SessionRestoreStub.session())
        let renewed = LockedValue<[String]>([])
        func renew(_ name: String) {
            finishes(name) {
                do {
                    let pair = try await api.refreshAccessToken()
                    renewed.mutate { $0.append(pair.accessToken) }
                } catch {
                    renewed.mutate { $0.append(error is SessionRefreshPostponed ? "postponed" : "\(error)") }
                }
            }
        }
        finishes("setup") {
            await api.setTokenRefreshHandler { AppState.persistRotatedTokens(access: $0, refresh: $1) }
            await api.setRotationPersistenceCheck { SessionTokenStore.shared.mayRotateNow() }
            await api.updateToken("access-1")
            await api.updateRefreshToken("refresh-1")
        }

        let dialog = openDialog(clock: clock)
        renew("the first renewal")
        XCTAssertEqual(renewed.value, ["access-2"])
        XCTAssertEqual(SessionTokenStore.shared.unsavedPair, .init(access: "access-2", refresh: "refresh-2"))
        XCTAssertEqual(AppState.loadStoredAccessToken(), "access-2", "the app reads the new token")
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-1")
        renew("the second renewal")
        XCTAssertEqual(renewed.value, ["access-2", "postponed"])
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-1"], "a second refresh token was spent")
        XCTAssertEqual(fake.stalls, [], "a renewal waited for the dialog")

        answer(dialog)
        renew("the renewal after the answer")
        XCTAssertEqual(renewed.value, ["access-2", "postponed", "access-3"])
        XCTAssertEqual(SessionRestoreStub.refreshTokensSent(), ["refresh-1", "refresh-2"])
        XCTAssertNil(SessionTokenStore.shared.unsavedPair)
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-3")
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-3")
        XCTAssertEqual(fake.dialogs, ["another app's item"])
    }

    /// The next refresh saves a pair kept during a dialog, without a renewal.
    @MainActor
    func test_theNextRefresh_savesThePairThatWaited() {
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1")
        let state = signedInApp()
        let dialog = openDialog(clock: clock)
        AppState.persistAuthTokens(access: "access-2", refresh: "refresh-2")
        state.saveUnsavedSessionTokens()
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-1")
        XCTAssertEqual(fake.stalls, [])

        answer(dialog)
        state.saveUnsavedSessionTokens()
        XCTAssertNil(SessionTokenStore.shared.unsavedPair)
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-2")
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-2")
        XCTAssertFalse(fake.calls(to: KeychainHelper.service).contains(where: \.dialogsAllowed))
    }

    /// The server refuses the session while a dialog is up: signed out at once,
    /// nothing waits, also not off the main thread under the store's lock, and
    /// the stored pair goes when the Keychain can be written again.
    @MainActor
    func test_aSignOutNobodyClicked_waitsForNothing_andStillDeletesTheSession() {
        putOwn(AppState.tokenKeychainKey, "access-1")
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1")
        SessionRestoreStub.respond { _ in .status(204) }
        let state = signedInApp()
        let dialog = openDialog(clock: clock)

        state.refreshCallbacks().handleTokenExpired("expired")
        XCTAssertFalse(state.isAuthenticated)
        finishes("the rest of the sign-out") {
            while state.api.hasPendingSignOut { try? await Task.sleep(nanoseconds: 5_000_000) }
            await state.authManager.finishSignOut(state.api.beginRevocation(
                fence: nil, snapshot: RevocationSnapshot(accessToken: nil, refreshToken: nil)))
        }
        XCTAssertNil(AppState.loadStoredAccessToken(), "a restore would find the session")
        XCTAssertEqual(fake.stalls, [], "the sign-out waited for the dialog")
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-1", "control: it could not be deleted yet")

        answer(dialog)
        state.saveUnsavedSessionTokens()
        XCTAssertNil(own(AppState.tokenKeychainKey))
        XCTAssertNil(own(AuthManager.refreshTokenKeychainKey))
        XCTAssertNil(SessionTokenStore.shared.unsavedPair)
    }

    /// Tokens another build of CLI Pulse wrote: macOS asks, as it did before.
    func test_tokensMacOSHasToAskAbout_areAskedAbout_andSaved() {
        putOwn(AppState.tokenKeychainKey, "access-1", trusted: false)
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1", trusted: false)
        _ = onWorker("a renewal's write") { AppState.persistAuthTokens(access: "access-2", refresh: "refresh-2") }
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-2")
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-2")
        XCTAssertEqual(fake.dialogs.count, 2)
        XCTAssertNil(SessionTokenStore.shared.unsavedPair)
    }

    /// A Keychain that refuses every write does not stop renewals, as before.
    func test_onlyADialogHoldsTheNextRenewalBack() {
        let store = SessionTokenStore(defaults: defaults("store"), tracksUnsavedPairs: false) { _ in false }
        XCTAssertTrue(store.mayRotateNow())
        XCTAssertFalse(store.persist(.init(access: "access-2", refresh: "refresh-2")))
        XCTAssertTrue(store.mayRotateNow(), "no dialog is up")
        let dialog = openDialog(clock: clock)
        XCTAssertFalse(store.mayRotateNow())
        answer(dialog)
        XCTAssertTrue(store.mayRotateNow())
    }
}
#endif
