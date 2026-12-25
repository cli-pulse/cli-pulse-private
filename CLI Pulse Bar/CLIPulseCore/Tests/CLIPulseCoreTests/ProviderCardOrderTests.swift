import XCTest
@testable import CLIPulseCore

/// 1.67: a provider card is moved with all its accounts.
final class ProviderCardOrderTests: XCTestCase {
    private func list(_ kinds: [ProviderKind]) -> [ProviderConfig] {
        kinds.enumerated().map { ProviderConfig(kind: $1, sortOrder: $0) }
    }
    private func move(_ configs: [ProviderConfig], _ kind: ProviderKind, _ place: ProviderCardPlace) -> [ProviderConfig]? {
        AppState.providerConfigs(configs, moving: kind, to: place)
    }

    func testAllAccountsMoveAsOneBlockInTheirOrder() throws {
        let before = list([.claude, .codex, .gemini, .claude])
        let after = try XCTUnwrap(move(before, .claude, .below(.codex)))
        XCTAssertEqual(after.map(\.accountID), [1, 0, 3, 2].map { before[$0].accountID })
        XCTAssertEqual(after.map(\.sortOrder), [0, 1, 2, 3])
    }

    func testAboveLandsDirectlyAboveWithAHiddenKindBetween() throws {
        // Gemini has no card; Cursor goes above Codex, and Gemini stays below Codex.
        let after = try XCTUnwrap(move(list([.codex, .gemini, .cursor]), .cursor, .above(.codex)))
        XCTAssertEqual(after.map(\.kind), [.cursor, .codex, .gemini])
    }

    func testBelowIsTheNextCardEvenWhenTheTargetsAccountsAreSpread() throws {
        // Cards: Claude, Codex, Kiro. After Claude's last account Kiro would still be third.
        let after = try XCTUnwrap(move(list([.claude, .codex, .claude, .kiro]), .kiro, .below(.claude)))
        XCTAssertEqual(after.map(\.kind), [.claude, .kiro, .codex, .claude])
    }

    func testBelowTheLastCardAndTop() {
        XCTAssertEqual(move(list([.codex, .claude, .kiro]), .codex, .below(.kiro))?.map(\.kind), [.claude, .kiro, .codex])
        // Top is above a hidden first kind too.
        XCTAssertEqual(move(list([.gemini, .codex, .claude]), .claude, .top)?.map(\.kind), [.claude, .gemini, .codex])
    }

    func testNothingToMoveIsNil() {
        let configs = list([.codex, .claude, .kiro])
        XCTAssertNil(move(configs, .codex, .top))
        XCTAssertNil(move(configs, .codex, .above(.claude)), "already there")
        XCTAssertNil(move(configs, .claude, .below(.codex)), "already there")
        XCTAssertNil(move(configs, .claude, .above(.claude)), "next to itself")
        XCTAssertNil(move(configs, .claude, .below(.gemini)), "the target is gone")
        XCTAssertNil(move(configs, .gemini, .top), "no account of it")
    }

    func testTheStoredOrderCountsNotTheArrays() throws {
        var configs = list([.codex, .gemini, .claude])
        configs[0].sortOrder = 10; configs[1].sortOrder = 5; configs[2].sortOrder = 1 // cards: Claude, Gemini, Codex
        let after = try XCTUnwrap(move(configs, .codex, .above(.gemini)))
        XCTAssertEqual(after.map(\.kind), [.claude, .codex, .gemini])
        XCTAssertEqual(after.map(\.sortOrder), [0, 1, 2])
    }

    /// The rule everything outside the cards relies on.
    func testOnlyTheMovedKindMovesAndNoKindsAccountsChangePlaces() {
        let kinds: [ProviderKind] = [.claude, .codex, .gemini, .claude, .cursor, .codex, .kiro]
        let before = list(kinds)
        for kind in Set(kinds) {
            for target in Set(kinds) {
                for place in [ProviderCardPlace.top, .above(target), .below(target)] {
                    guard let after = move(before, kind, place) else { continue }
                    for one in Set(kinds) {
                        XCTAssertEqual(after.filter { $0.kind == one }.map(\.accountID),
                                       before.filter { $0.kind == one }.map(\.accountID), "\(kind) \(place)")
                    }
                    XCTAssertEqual(after.filter { $0.kind != kind }.map(\.accountID),
                                   before.filter { $0.kind != kind }.map(\.accountID), "\(kind) \(place)")
                    let places = after.indices.filter { after[$0].kind == kind }
                    XCTAssertEqual(places, Array(places[0]..<(places[0] + places.count)), "one block")
                }
            }
        }
    }

    func testUpAndDownGoPastTheNeighbourOnScreen() {
        let shown: [ProviderKind] = [.codex, .claude, .kiro]
        XCTAssertEqual(ProviderCardPlace.up(.claude, in: shown), .above(.codex))
        XCTAssertEqual(ProviderCardPlace.down(.claude, in: shown), .below(.kiro))
        XCTAssertNil(ProviderCardPlace.up(.codex, in: shown))
        XCTAssertNil(ProviderCardPlace.down(.kiro, in: shown))
        XCTAssertNil(ProviderCardPlace.up(.gemini, in: shown), "not on screen")
    }

    func testADropAtItsOwnPlaceIsNoMove() {
        let shown: [ProviderKind] = [.codex, .claude, .kiro]
        XCTAssertNil(ProviderCardPlace.drop(.claude, at: 1, in: shown))
        XCTAssertNil(ProviderCardPlace.drop(.claude, at: 2, in: shown))
        XCTAssertEqual(ProviderCardPlace.drop(.claude, at: 0, in: shown), .above(.codex))
        XCTAssertEqual(ProviderCardPlace.drop(.claude, at: 3, in: shown), .below(.kiro))
        XCTAssertNil(ProviderCardPlace.drop(.gemini, at: 0, in: shown), "not on screen")
        // Why the cards are asked: Gemini has no card, and the stored list would change.
        XCTAssertEqual(move(list([.codex, .gemini, .claude]), .claude, .below(.codex))?.map(\.kind),
                       [.codex, .claude, .gemini], "control")
    }

    // MARK: State

    #if os(macOS)
    /// Saved for the app and for the helper, with no secret touched, and the
    /// shared login stays with its account.
    @MainActor
    func testAMoveIsSavedMirroredAndLeavesTheSharedLoginAlone() throws {
        try isolateSharedCredentialOwner()
        let defaults = UploadOutcomeTests.freshDefaults()
        let helper = UploadOutcomeTests.freshDefaults()
        let secrets = CountingSecretStore()
        let state = AppState(
            runtimeEnvironment: HelperRegisteringTestRuntime.runtime, defaults: defaults,
            helperDefaults: helper, providerSecretStore: secrets, performLaunchSetup: false)
        state.providerConfigs = list([.codex, .claude, .gemini, .claude])
        state.saveProviderConfigMetadata()
        let owner = ProviderSharedCredentialOwner.owner(kind: .claude)
        XCTAssertEqual(owner, state.providerConfigs[1].accountID, "control")
        state.providers = [ProviderKind.codex, .claude, .gemini].map {
            ProviderUsage(
                provider: $0.rawValue, today_usage: 0, week_usage: 0,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "Unavailable", cost_status_week: "Unavailable",
                quota: 100, remaining: 50, tiers: [], status_text: "", trend: [],
                recent_sessions: [], recent_errors: [])
        }
        let touched = secrets.calls

        XCTAssertTrue(state.moveProviderCard(.claude, to: .top))

        XCTAssertEqual(state.providerDetails.map(\.config.kind), [.claude, .codex, .gemini], "the cards on screen")
        let want: [ProviderKind] = [.claude, .claude, .codex, .gemini]
        XCTAssertEqual(state.providerConfigs.map(\.kind), want)
        for data in [defaults.data(forKey: ProviderAccountMigration.configsKey),
                     helper.data(forKey: HelperIPC.providerConfigsKey)] {
            let saved = try JSONDecoder().decode([ProviderConfig].self, from: XCTUnwrap(data))
            XCTAssertEqual(saved.map(\.kind), want)
        }
        XCTAssertEqual(ProviderSharedCredentialOwner.owner(kind: .claude), owner)
        XCTAssertEqual(secrets.calls, touched, "a move reads and writes no secret")

        XCTAssertFalse(state.moveProviderCard(.claude, to: .top), "already there")
    }

    /// The provider's row comes from its first account, before and after a card
    /// move. Control: the list in Settings, which moves one account, changes it.
    @MainActor
    func testTheProvidersQuotaStaysThatOfItsFirstAccount() throws {
        try isolateSharedCredentialOwner()
        let state = AppState(
            runtimeEnvironment: HelperRegisteringTestRuntime.runtime,
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.providerConfigs = list([.codex, .claude, .claude])
        let first = state.providerConfigs[1].accountID
        func claudeRemaining() -> Int? {
            DataRefreshManager.providerCompatibilityResults(from: state.providerConfigs
                .filter { $0.kind == .claude }
                .map { config in
                    AccountScopedCollectorResult(
                        accountID: config.accountID, config: config,
                        result: CollectorResult(
                            usage: ProviderUsage(
                                provider: "Claude", today_usage: 0, week_usage: 0,
                                estimated_cost_today: 0, estimated_cost_week: 0,
                                cost_status_today: "Unavailable", cost_status_week: "Unavailable",
                                quota: 100, remaining: config.accountID == first ? 80 : 40, tiers: [],
                                status_text: "", trend: [], recent_sessions: [], recent_errors: []),
                            dataKind: .quota))
                }).first?.usage.remaining
        }
        XCTAssertEqual(claudeRemaining(), 80)
        state.moveProviderCard(.claude, to: .top)
        XCTAssertEqual(claudeRemaining(), 80)
        state.moveProvider(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(claudeRemaining(), 40, "control")
    }
    #endif
}

private final class CountingSecretStore: ProviderSecretStoring {
    private(set) var calls = 0
    func save(key: String, value: String, accessGroup: String?) -> Bool { calls += 1; return true }
    func load(key: String, accessGroup: String?) -> String? { calls += 1; return nil }
    func delete(key: String, accessGroup: String?) -> Bool { calls += 1; return true }
}
