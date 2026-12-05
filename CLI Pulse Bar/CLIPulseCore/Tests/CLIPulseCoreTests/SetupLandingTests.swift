#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): where a sign-in and the first pairing leave the person.
///
/// The real `AppState` against a stubbed server: no keychain, no app group, and
/// each test's own defaults.
@MainActor
final class SetupLandingTests: XCTestCase {
    nonisolated private static let user = #"{"id":"00000000-0000-0000-0000-000000000001","email":"someone@example.test"}"#

    override func setUp() async throws {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
    }

    override func tearDown() async throws {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
    }

    private func respond(paired: Bool) {
        SessionRestoreStub.respond { request in
            switch request.url?.path {
            case "/auth/v1/user":
                return .status(200, Self.user)
            case "/auth/v1/token":
                return .status(200, #"{"access_token":"access","refresh_token":"refresh","user":\#(Self.user)}"#)
            case "/rest/v1/profiles":
                return .status(200, #"[{"paired":\#(paired),"name":"Someone","email":"someone@example.test"}]"#)
            default:
                return .fail(URLError(.notConnectedToInternet))
            }
        }
    }

    private func state(_ defaults: UserDefaults) -> AppState {
        AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: defaults,
            api: APIClient(
                token: "access", supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                session: SessionRestoreStub.session()),
            performLaunchSetup: false)
    }

    // MARK: - Pairing

    /// The tab after "Check Sync Status" or the one-click setup, which ends in
    /// the same check.
    private func tabAfterCheck(wasPaired: Bool, answers paired: Bool) async -> AppState.Tab {
        respond(paired: paired)
        let state = self.state(UploadOutcomeTests.freshDefaults())
        state.isAuthenticated = true
        state.isPaired = wasPaired
        state.selectedTab = .settings
        let asked = SessionRestoreStub.count("/rest/v1/profiles")
        await state.checkPairingStatus()
        XCTAssertEqual(SessionRestoreStub.count("/rest/v1/profiles"), asked + 1, "control: the server was asked")
        XCTAssertEqual(state.isPaired, paired, "control: and its answer taken")
        return state.selectedTab
    }

    func testTheFirstPairingEndsOnTheOverview() async {
        let tab = await tabAfterCheck(wasPaired: false, answers: true)
        XCTAssertEqual(tab, .overview)
    }

    /// A Mac repaired in an account that is paired, and a check that found no
    /// helper yet, leave the person where the steps are.
    func testAnyOtherCheckStaysInSettings() async {
        let repaired = await tabAfterCheck(wasPaired: true, answers: true)
        XCTAssertEqual(repaired, .settings)
        let notYet = await tabAfterCheck(wasPaired: false, answers: false)
        XCTAssertEqual(notYet, .settings)
    }

    // MARK: - The first-run wizard

    private func route(_ defaults: UserDefaults) -> AgentSetupRoute {
        AgentSetupState(
            storedState: AgentSetupStateStore(defaults: defaults).load(),
            featureFlags: AgentSetupFeatureFlags.load(from: defaults)
        ).route
    }

    private func signIn(_ defaults: UserDefaults) async {
        respond(paired: false)
        let state = self.state(defaults)
        await state.signInWithPassword(email: "someone@example.test", password: "pw")
        XCTAssertTrue(state.isAuthenticated, "control: signed in (\(state.lastError ?? "no error"))")
    }

    /// The popover reads its route again when this flag changes. Never set by a
    /// sign-in, the wizard came back after a sign-out.
    func testASignInEndsTheFirstRunWizard() async {
        let defaults = UploadOutcomeTests.freshDefaults()
        XCTAssertEqual(route(defaults), .legacyOnboarding, "control: a new install")
        await signIn(defaults)
        XCTAssertTrue(defaults.bool(forKey: AgentSetupStateStore.legacyCompletedKey))
        XCTAssertEqual(route(defaults), .mainApp)
    }

    /// Setup v2 asks for the sign-in on its last page but one, and applies the
    /// chosen accounts after it. The flag would end it there.
    func testASignInInsideSetupV2LeavesItOpen() async {
        let defaults = UploadOutcomeTests.freshDefaults()
        defaults.set(true, forKey: AgentSetupFeatureFlags.newUsersDefaultsKey)
        // As the wizard marks the provider list it has written itself.
        defaults.set(true, forKey: AgentSetupStateStore.wizardSeededConfigsKey)
        let store = AgentSetupStateStore(defaults: defaults)
        var setup = AgentSetupState(storedState: store.load(), featureFlags: AgentSetupFeatureFlags.load(from: defaults))
        setup.move(to: .syncMode)
        store.save(setup)
        XCTAssertEqual(route(defaults), .v2Onboarding(.syncMode), "control")

        await signIn(defaults)
        XCTAssertEqual(route(defaults), .v2Onboarding(.syncMode))
    }
}
#endif
