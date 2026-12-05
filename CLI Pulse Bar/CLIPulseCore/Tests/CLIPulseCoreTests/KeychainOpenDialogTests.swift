#if os(macOS)
import AppKit
import Foundation
import Security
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
        SessionTokenStore.dialogLookInterval = 1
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
            await state.reportCollectorStatusIfNeeded([:], scan: nil)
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
        finishes("the reports") { await state.reportCollectorStatusIfNeeded([:], scan: nil) }
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: KeychainHelper.service, account: HelperConfig.secretKeychainKey).map(\.dialogsAllowed), [false])
        XCTAssertEqual(SessionRestoreStub.requests().count, 0)
    }

    /// The provider list's look for a Gemini sign-in. Nil: what is shown stays.
    @MainActor
    func test_theLookForAGeminiSignIn_isNotMadeDuringADialog() {
        let found = LockedValue<[Bool?]>([])
        func look(_ name: String) {
            finishes(name) {
                let signedIn = await GeminiOAuthManager.shared.isConnectedOffMain(
                    accountID: UUID(), allowLegacyFallback: false)
                found.mutate { $0.append(signedIn) }
            }
        }
        let dialog = openDialog(clock: clock)
        look("the look during the dialog")
        XCTAssertEqual(found.value, [nil])
        XCTAssertEqual(fake.stalls, [])
        XCTAssertEqual(fake.calls(to: KeychainHelper.service).count, 0)
        answer(dialog)
        look("the look after it")
        XCTAssertEqual(found.value, [nil, false], "control: it looks again")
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

        // No refresh runs in a signed-out app, so none of them can do it.
        answer(dialog)
        eventually("the stored session is deleted") { SessionTokenStore.shared.unsavedPair == nil }
        XCTAssertNil(own(AppState.tokenKeychainKey))
        XCTAssertNil(own(AuthManager.refreshTokenKeychainKey))
    }

    /// macOS has to ask about one of the two: the other goes all the same.
    func test_aSignOutNobodyClicked_deletesWhatItCanWithoutAsking() {
        putOwn(AppState.tokenKeychainKey, "access-1")
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1", trusted: false)
        XCTAssertFalse(SessionTokenStore.shared.persist(.init(access: "", refresh: nil), quietly: true))
        XCTAssertNil(own(AppState.tokenKeychainKey))
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-1", "control")
        XCTAssertEqual(fake.dialogs, [])
    }

    // MARK: - Signing in during a dialog

    /// The app is signed in at once and waits for nothing. The Keychain holds
    /// no session meanwhile, or the one before it, and the next refresh can be
    /// half an hour away: the new one is saved when the dialog has ended.
    private func signInDuringADialog(over before: String?) {
        SessionTokenStore.dialogLookInterval = 0.05
        if let before {
            putOwn(AppState.tokenKeychainKey, "access-\(before)")
            putOwn(AuthManager.refreshTokenKeychainKey, "refresh-\(before)")
        }
        let dialog = openDialog(clock: clock)
        AppState.persistAuthTokens(access: "access-b", refresh: "refresh-b")
        XCTAssertEqual(AppState.loadStoredAccessToken(), "access-b", "the app is signed in")
        // Each try is turned away after two looks at the clock, and nothing else
        // reads it here: three tries.
        let clock = self.clock, reads = clock.reads
        eventually("it is tried again for as long as the dialog is up") { clock.reads >= reads + 6 }
        XCTAssertEqual(own(AppState.tokenKeychainKey), before.map { "access-\($0)" }, "control: not saved yet")
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), before.map { "refresh-\($0)" })

        answer(dialog)
        eventually("the sign-in is saved") { SessionTokenStore.shared.unsavedPair == nil }
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-b")
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-b")
        XCTAssertFalse(fake.calls(to: KeychainHelper.service).contains(where: \.dialogsAllowed), "macOS could have asked")
        XCTAssertEqual(fake.stalls, [])
    }

    func test_aSignInDuringADialog_isSavedWhenItHasEnded() {
        signInDuringADialog(over: nil)
    }

    func test_aSignInDuringADialog_replacesTheSessionBefore_whenItHasEnded() {
        signInDuringADialog(over: "a")
    }

    /// What every test of this class relies on: a try the last one left to come
    /// is gone, and does not stand in the way of the next pair's.
    func test_aReset_endsTheTriesOfTheLastPair() {
        SessionTokenStore.dialogLookInterval = Self.noLimit
        let dialog = openDialog(clock: clock)
        AppState.persistAuthTokens(access: "access-a", refresh: "refresh-a")
        SessionTokenStore.shared.resetForTesting()
        SessionTokenStore.dialogLookInterval = 0.05
        AppState.persistAuthTokens(access: "access-b", refresh: "refresh-b")
        answer(dialog)
        eventually("the next pair is saved") { SessionTokenStore.shared.unsavedPair == nil }
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-b")
    }

    // MARK: - The app ends

    /// Held for another reason than a dialog, so only the notification can be
    /// what saves it.
    func test_aPairStillHeld_isTriedOnceMore_asTheAppEnds() {
        let takesIt = LockedValue(false)
        let store = SessionTokenStore(defaults: defaults("store"), tracksUnsavedPairs: false) { _ in
            takesIt.value ? .saved : .needsApproval
        }
        let center = NotificationCenter()
        store.trySavingAsTheAppEnds(center: center)
        XCTAssertFalse(store.persist(.init(access: "access-2", refresh: "refresh-2")))
        takesIt.value = true
        XCTAssertNotNil(store.unsavedPair, "control: still held")
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertNil(store.unsavedPair)
    }

    /// Quitting waits for no dialog: not for another item's, and not for one
    /// about the tokens, whose write has the store's lock until it is answered.
    /// Nor does it raise that one itself.
    func test_quitting_waitsForNoDialog() {
        putOwn(AppState.tokenKeychainKey, "access-1", trusted: false)
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1", trusted: false)
        let store = SessionTokenStore.shared
        let other = openDialog(clock: clock)
        store.persist(.init(access: "access-2", refresh: "refresh-2"))
        XCTAssertNotNil(onWorker("the app ends during another item's dialog") { store.appWillTerminate() })
        XCTAssertEqual(fake.stalls, [])
        answer(other)
        XCTAssertNotNil(onWorker("the app ends with a pair macOS has to ask about") { store.appWillTerminate() })
        XCTAssertEqual(fake.dialogs, ["another app's item"], "quitting asked about the tokens")
        XCTAssertEqual(store.unsavedPair, .init(access: "access-2", refresh: "refresh-2"))

        let about = fake.holdDialogs(for: KeychainHelper.service)
        let write = spawn("a renewal's write") { store.persist(.init(access: "access-3", refresh: "refresh-3")) }
        XCTAssertTrue(about.waitForCall())
        XCTAssertNotNil(onWorker("the app ends during the tokens' own") { store.appWillTerminate() })
        XCTAssertNil(write.result.value, "control: macOS was still asking")
        about.open()
        XCTAssertEqual(join(write), true)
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

    /// The pair kept during another item's dialog is one macOS has to ask
    /// about. Nothing asks on its own, until the session is to be renewed again:
    /// the next pair in its place would leave the Keychain two renewals behind,
    /// should the app end at that pair's dialog.
    @MainActor
    func test_aKeptPairMacOSHasToAskAbout_isAskedAbout_beforeTheNextRenewal() {
        putOwn(AppState.tokenKeychainKey, "access-1", trusted: false)
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1", trusted: false)
        let state = signedInApp()
        let dialog = openDialog(clock: clock)
        AppState.persistAuthTokens(access: "access-2", refresh: "refresh-2")
        XCTAssertEqual(fake.stalls, [])
        answer(dialog)

        state.saveUnsavedSessionTokens()
        XCTAssertEqual(SessionTokenStore.shared.unsavedPair, .init(access: "access-2", refresh: "refresh-2"))
        XCTAssertEqual(fake.dialogs, ["another app's item"], "a refresh asked on the main thread")

        XCTAssertEqual(onWorker("may the session be renewed") { SessionTokenStore.shared.mayRotateNow() }, true)
        XCTAssertNil(SessionTokenStore.shared.unsavedPair, "renewed again with the first pair unsaved")
        XCTAssertEqual(own(AuthManager.refreshTokenKeychainKey), "refresh-2")
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-2")
        XCTAssertEqual(fake.dialogs, ["another app's item", KeychainHelper.service, KeychainHelper.service])
    }

    /// A restore finds tokens another build of CLI Pulse wrote: it asks, once
    /// the quiet read has said that macOS has to.
    @MainActor
    func test_aRestore_asksAboutTokensMacOSHasToAskAbout() {
        putOwn(AppState.tokenKeychainKey, "access-1", trusted: false)
        let state = signedInApp()
        XCTAssertEqual(state.storedTokenRead, .value("access-1"))
        XCTAssertEqual(fake.dialogs, [KeychainHelper.service])
        XCTAssertEqual(fake.calls(to: KeychainHelper.service, account: AppState.tokenKeychainKey).map(\.dialogsAllowed), [false, true])
    }

    /// A quiet call can be turned away with no dialog up: by a row of short open
    /// calls. A pair without a refresh token begins with a delete; turned away,
    /// it is kept like any other, not written with macOS free to ask, and saved
    /// soon after, not at the next refresh.
    func test_aWriteThatWasOnlyTurnedAway_isNotMadeOpenly_andIsTriedAgain() {
        SessionTokenStore.dialogLookInterval = 0.05
        limits(quietWait: 1, clock: clock)
        fake.put(service: "busy", value: "x", trusted: true)
        putOwn(AuthManager.refreshTokenKeychainKey, "refresh-1")
        let inside = fake.stopCalls(to: "busy")
        let keychain = self.keychain, clock = self.clock, store = SessionTokenStore.shared
        let busy = spawn("an open call") { () -> OSStatus in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "busy",
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            return keychain.copyMatching(query as CFDictionary, &item, mode: .open)
        }
        XCTAssertTrue(inside.waitForCall())
        let write = spawn("the write") { store.persist(.init(access: "access-2", refresh: nil)) }
        eventually("it is turned away") {
            clock.advance(2)
            return write.result.value != nil
        }
        XCTAssertEqual(join(write), false)
        XCTAssertFalse(keychain.isDialogUp, "control")
        XCTAssertEqual(fake.calls(to: KeychainHelper.service).count, 0)
        // Not a word to the store before this: with the clock standing still
        // again, its next try waits for the open call, and has its lock.
        inside.open()
        XCTAssertEqual(join(busy), errSecSuccess)
        eventually("it is saved") { store.unsavedPair == nil }
        XCTAssertEqual(own(AppState.tokenKeychainKey), "access-2")
        XCTAssertNil(own(AuthManager.refreshTokenKeychainKey))
        XCTAssertFalse(fake.calls(to: KeychainHelper.service).contains(where: \.dialogsAllowed), "macOS could have asked")
    }

    /// A Keychain that refuses every write does not stop renewals, as before.
    func test_onlyADialogHoldsTheNextRenewalBack() {
        let store = SessionTokenStore(defaults: defaults("store"), tracksUnsavedPairs: false) { _ in .failed }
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
