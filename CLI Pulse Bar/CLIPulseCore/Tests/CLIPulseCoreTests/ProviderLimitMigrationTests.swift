#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// v1.10.4 free-tier fix — provider-limit migration.
/// `AppState.migrateProviderLimitsIfNeeded()` auto-disables extra providers
/// for free-tier users when active provider count exceeds the plan limit.
///
/// **iter9 hotfix (2026-04-29)** — the gate was changed from raw enabled-toggle
/// count (`providerConfigs.filter(\.isEnabled).count`) to canonical
/// `activeKindsForMigrationBanner` (server-side usage OR enabled+credentialed
/// configs). Previously every fresh user saw "Disabled 23 providers" on first
/// launch because `ProviderConfig.defaults()` enables all 26 ProviderKind
/// cases, and the migration happily disabled the 23 that didn't fit. The new
/// contract: no migration runs (and therefore no scary banner) until actively-
/// used providers genuinely exceed the plan limit.
@MainActor
final class ProviderLimitMigrationTests: XCTestCase {

    private let disabledByTierKey = "cli_pulse_providers_disabled_by_tier"
    private let configsKey = "cli_pulse_provider_configs"
    private var originalOwnerDefaults: UserDefaults!
    private var ownerDefaults: UserDefaults!
    private var ownerSuiteName: String!
    private var originalOwnerMutationLock:
        GeminiCredentialMutationLock!
    private var ownerMutationLockPath: String!
    private var originalOwnerSynchronizeDefaults:
        ((UserDefaults) -> Bool)!

    override func setUp() {
        super.setUp()
        originalOwnerDefaults = ProviderSharedCredentialOwner.defaults
        ownerSuiteName =
            "ProviderLimitMigrationTests-\(UUID().uuidString)"
        ownerDefaults = UserDefaults(suiteName: ownerSuiteName)
        ownerDefaults.removePersistentDomain(forName: ownerSuiteName)
        ProviderSharedCredentialOwner.defaults = ownerDefaults
        originalOwnerSynchronizeDefaults =
            ProviderSharedCredentialOwner
                .synchronizeDefaults
        ProviderSharedCredentialOwner
            .synchronizeDefaults = { _ in true }
        ownerMutationLockPath =
            FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "\(ownerSuiteName!).lock"
                )
                .path
        originalOwnerMutationLock =
            ProviderSharedCredentialOwner.mutationLock
        ProviderSharedCredentialOwner.mutationLock =
            GeminiCredentialMutationLock(
                lockFilePath: ownerMutationLockPath
            )
        // Ensure every test starts with a clean slate.
        UserDefaults.standard.removeObject(forKey: disabledByTierKey)
        UserDefaults.standard.removeObject(forKey: configsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: disabledByTierKey)
        UserDefaults.standard.removeObject(forKey: configsKey)
        ProviderSharedCredentialOwner.mutationLock =
            originalOwnerMutationLock
        ProviderSharedCredentialOwner
            .synchronizeDefaults =
                originalOwnerSynchronizeDefaults
        ProviderSharedCredentialOwner.defaults = originalOwnerDefaults
        ownerDefaults.removePersistentDomain(forName: ownerSuiteName)
        if FileManager.default.fileExists(
            atPath: ownerMutationLockPath
        ) {
            try? FileManager.default.removeItem(
                atPath: ownerMutationLockPath
            )
        }
        ownerDefaults = nil
        ownerSuiteName = nil
        originalOwnerDefaults = nil
        originalOwnerMutationLock = nil
        ownerMutationLockPath = nil
        originalOwnerSynchronizeDefaults = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeUsage(_ provider: String, today: Int = 100, week: Int = 200) -> ProviderUsage {
        ProviderUsage(
            provider: provider,
            today_usage: today, week_usage: week,
            estimated_cost_today: 0.5, estimated_cost_week: 1.5,
            cost_status_today: "Estimated", cost_status_week: "Estimated",
            quota: 1000, remaining: 800,
            tiers: [], status_text: "",
            trend: [], recent_sessions: [], recent_errors: [],
            metadata: nil
        )
    }

    // MARK: - iter9 contract: no banner without active over-limit

    /// Regression for the iter9 user complaint:
    ///   "Kept your 3 most-used providers to fit the free plan. Disabled 23
    ///    — edit in Settings → Providers."
    /// shown when the user actually only had 2 active providers.
    /// Fresh free user with 26 default-enabled toggles and ZERO active
    /// providers (no usage, no credentials) must see no migration, no
    /// banner. All 26 toggles remain enabled.
    func testFreeUserNoActiveProvidersDoesNotMigrate() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping free-tier migration test")
        }
        XCTAssertEqual(state.providerConfigs.filter(\.isEnabled).count, ProviderKind.offered.count,
                       "defaults() should enable every ProviderKind")
        // No usage rows, no credentials → activeCount = 0.

        state.migrateProviderLimitsIfNeeded()

        XCTAssertEqual(state.providerConfigs.filter(\.isEnabled).count, ProviderKind.offered.count,
                       "no active providers → no toggle pruning")
        XCTAssertEqual(state.providerLimitMigrationCount, 0,
                       "no active providers → no banner")
    }

    /// 26 default toggles + 2 active providers (Ollama + Claude with usage)
    /// + free limit 3 → no migration, no banner. Pinned by user spec.
    func testTwoActiveProvidersUnderLimitDoesNotMigrate() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        // Simulate two active providers via server-side usage rows.
        // ProviderKind raw values are lowercase (e.g. "claude", "ollama").
        state.providers = [
            makeUsage(ProviderKind.claude.rawValue),
            makeUsage(ProviderKind.ollama.rawValue),
        ]

        state.migrateProviderLimitsIfNeeded()

        XCTAssertEqual(state.providerConfigs.filter(\.isEnabled).count, ProviderKind.offered.count,
                       "2 active <= 3 limit → no toggle pruning")
        XCTAssertEqual(state.providerLimitMigrationCount, 0,
                       "user must NOT see 'Disabled 23' on a fresh free install")
    }

    /// Exactly at the limit (3 active, limit 3) is a no-op too.
    func testActiveCountEqualToLimitDoesNotMigrate() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        state.providers = [
            makeUsage(ProviderKind.claude.rawValue),
            makeUsage(ProviderKind.codex.rawValue),
            makeUsage(ProviderKind.gemini.rawValue),
        ]

        state.migrateProviderLimitsIfNeeded()

        XCTAssertEqual(state.providerConfigs.filter(\.isEnabled).count, ProviderKind.offered.count,
                       "active == limit → still no prune (only OVER triggers)")
        XCTAssertEqual(state.providerLimitMigrationCount, 0)
    }

    // MARK: - iter9 contract: actively-used over-limit DOES migrate

    /// 6 actively-used providers + free limit 3 → migration fires. Banner
    /// reports the count of *actively-used* providers disabled (3), not the
    /// raw toggle count (which would also include the 20 untouched defaults).
    func testSixActiveProvidersOverLimitTriggersMigrationWithAccurateBanner() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let limit = state.subscriptionManager.maxProviders  // 3 on free
        // 6 active providers via server-side usage rows.
        let activeKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama, .openRouter, .cursor]
        state.providers = activeKinds.map { makeUsage($0.rawValue) }

        state.migrateProviderLimitsIfNeeded()

        let stillEnabled = Set(state.providerConfigs.filter(\.isEnabled).map(\.kind))
        XCTAssertEqual(stillEnabled.count, limit,
                       "should leave exactly maxProviders enabled")
        XCTAssertTrue(stillEnabled.allSatisfy { activeKinds.contains($0) },
                      "kept providers must come from the active set")
        // Banner reports `active_disabled` (6 - 3 = 3), not `total_disabled`
        // which would be 26 - 3 = 23 (all toggles minus kept).
        XCTAssertEqual(state.providerLimitMigrationCount, activeKinds.count - limit,
                       "banner counts only actively-used providers disabled, not default toggles")
    }

    /// Multiple accounts for one provider consume one provider slot. During an
    /// over-limit migration, duplicate account rows must not crowd another
    /// distinct provider out of the retained set.
    func testMultipleAccountsConsumeOneProviderSlotDuringMigration() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let limit = state.subscriptionManager.maxProviders
        let activeKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama]
        state.providers = activeKinds.map { makeUsage($0.rawValue) }
        state.providerConfigs.append(
            ProviderConfig(
                kind: .codex,
                isEnabled: true,
                sortOrder: state.providerConfigs.count,
                accountLabel: "Work"
            )
        )

        state.migrateProviderLimitsIfNeeded()

        let enabledActiveKinds = Set(
            state.providerConfigs
                .filter { $0.isEnabled && activeKinds.contains($0.kind) }
                .map(\.kind)
        )
        XCTAssertEqual(
            enabledActiveKinds.count,
            limit,
            "two Codex accounts must consume one slot, leaving room for two other provider kinds"
        )
        XCTAssertTrue(
            state.providerConfigs
                .filter { $0.kind == .codex }
                .allSatisfy(\.isEnabled),
            "all accounts belonging to a retained provider kind should remain enabled"
        )
        XCTAssertEqual(
            state.providerLimitMigrationCount,
            activeKinds.count - limit,
            "banner counts disabled provider kinds, not disabled account rows"
        )
    }

    /// User spec: "migration still protects downgrade users with many
    /// credentialed/used providers." Simulate a Pro→Free downgrade where
    /// the user had configured credentials for 5 providers. Active count
    /// = 5 (each enabled+credentialed counts as active), 5 > 3 → migration
    /// runs, banner reports 2 (5 - 3) actively-used disabled.
    func testDowngradeWithFiveCredentialedProvidersFiresMigration() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let limit = state.subscriptionManager.maxProviders
        // Mark 5 providers as credentialed in-memory (we don't need the
        // Keychain round-trip — `hasCredentials` reads transient apiKey).
        let credentialedKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama, .openRouter]
        for kind in credentialedKinds {
            if let idx = state.providerConfigs.firstIndex(where: { $0.kind == kind }) {
                state.providerConfigs[idx].apiKey = "test-key-\(kind.rawValue)"
            }
        }
        XCTAssertEqual(
            state.providerConfigs.filter { credentialedKinds.contains($0.kind) }.allSatisfy(\.hasCredentials),
            true,
            "test setup invariant: all 5 marked configs report hasCredentials"
        )

        state.migrateProviderLimitsIfNeeded()

        let stillEnabled = Set(state.providerConfigs.filter(\.isEnabled).map(\.kind))
        XCTAssertEqual(stillEnabled.count, limit)
        XCTAssertEqual(state.providerLimitMigrationCount, credentialedKinds.count - limit,
                       "downgrade scenario: banner reports 5-3=2 active providers disabled")
    }

    /// Paid user (or unlimited tier) — `maxProviders < 0` short-circuits
    /// before the active-count check. Banner stays at 0; the disabled-by-
    /// tier set gets cleared so a previous Free→Pro upgrade un-badges
    /// providers in Settings.
    func testPaidTierClearsBadgesAndExits() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders < 0 else {
            throw XCTSkip("Free tier in test environment — paid path can't run")
        }
        // Pre-seed disabled-by-tier (simulating a prior free-tier session).
        UserDefaults.standard.set(["claude"], forKey: disabledByTierKey)

        state.migrateProviderLimitsIfNeeded()

        XCTAssertNil(UserDefaults.standard.array(forKey: disabledByTierKey),
                     "paid-tier path must clear stale tier-disabled badges")
        XCTAssertEqual(state.providerLimitMigrationCount, 0)
    }

    // MARK: - 1.68: in use by the limit

    /// One tool as its collector reads it: the figures 1.67 wrote into the
    /// fields for tokens, and what is left of each limit.
    private struct Tool {
        let kind: ProviderKind
        let today: Int
        let week: Int
        let tiers: [TierDTO]

        static func percent(_ kind: ProviderKind, session: Int, weekly: Int) -> Tool {
            Tool(kind: kind, today: session, week: weekly, tiers: [
                TierDTO(name: "5h Window", quota: 100, remaining: 100 - session),
                TierDTO(name: "Weekly", quota: 100, remaining: 100 - weekly),
            ])
        }

        /// `cleared`: as the row is since 1.68, without the vendor's figure in
        /// the fields for a day's and a week's tokens.
        func row(cleared: Bool) -> ProviderUsage {
            ProviderUsage(
                provider: kind.rawValue,
                today_usage: cleared ? 0 : today, week_usage: cleared ? 0 : week,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "Unavailable", cost_status_week: "Unavailable",
                quota: tiers.first?.quota, remaining: tiers.first?.remaining,
                tiers: tiers, status_text: "",
                trend: [], recent_sessions: [], recent_errors: [],
                metadata: nil
            )
        }
    }

    /// 50 dollars bought, 19 used, which is 38 %.
    private static let openRouter = openRouter(used: 1_900_000)
    /// In the collector's 100,000 units a dollar: a cent is 1,000.
    private static func openRouter(used: Int) -> Tool {
        Tool(kind: .openRouter, today: used, week: used,
             tiers: [TierDTO(name: "Credits", quota: 5_000_000, remaining: 5_000_000 - used)])
    }
    private static let claude = Tool.percent(.claude, session: 47, weekly: 30)
    private static let codex = Tool.percent(.codex, session: 20, weekly: 40)
    private static let gemini = Tool.percent(.gemini, session: 12, weekly: 12)

    /// The tools of `rows` a free plan leaves on, and how many it says it
    /// switched off.
    private func pruned(
        _ rows: [ProviderUsage],
        credentials: [ProviderKind] = []
    ) throws -> (kept: Set<ProviderKind>, switchedOff: Int) {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        for index in state.providerConfigs.indices where credentials.contains(state.providerConfigs[index].kind) {
            state.providerConfigs[index].apiKey = "test-key"
        }
        state.providers = rows
        state.migrateProviderLimitsIfNeeded()
        let on = Set(state.providerConfigs.filter(\.isEnabled).map(\.kind))
        return (on.intersection(rows.compactMap(\.providerKind)), state.providerLimitMigrationCount)
    }

    /// Who stays was noted from 1.67 with 1.67's rows. Clearing the vendor's
    /// figures must not switch off another tool.
    func testClearingAVendorsTotalSwitchesOffTheSameTool() throws {
        for cleared in [false, true] {
            let tools = [Self.gemini, Self.claude, Self.openRouter, Self.codex]
            let result = try pruned(tools.map { $0.row(cleared: cleared) }, credentials: [.openRouter])
            XCTAssertEqual(result.kept, [.openRouter, .claude, .codex], "cleared: \(cleared)")
            XCTAssertEqual(result.switchedOff, 1, "cleared: \(cleared)")
        }
    }

    /// The window used most counts, by its share. A pool that only says what is
    /// left, and a total without a limit, are no use of a limit.
    func testLimitUsedIsTheLargestShare() {
        XCTAssertEqual(Self.openRouter.row(cleared: true).limitUsed, 0.38)
        XCTAssertEqual(Self.codex.row(cleared: true).limitUsed, 0.4, "the week's window, not the headline's 20 %")
        // The headline and one window.
        func limitUsed(quota: Int?, remaining: Int?, _ window: TierDTO? = nil) -> Double {
            ProviderUsage(
                provider: "OpenRouter", today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "", cost_status_week: "", quota: quota, remaining: remaining,
                tiers: window.map { [$0] } ?? [], status_text: "", trend: [], recent_sessions: [], recent_errors: []
            ).limitUsed
        }
        let cases: [(quota: Int?, remaining: Int?, share: Double)] = [
            (nil, nil, 0), (nil, 40, 0), (100, nil, 0), (100, 100, 0), (100, 40, 0.6),
            // More left than the limit, and more used than it.
            (100, 140, 0), (100, 0, 1), (100, -20, 1),
            // No limit, only what is left of a balance, or owed.
            (0, 0, 0), (0, 500, 0), (0, -5, 0),
        ]
        for (quota, remaining, share) in cases {
            let what = "\(String(describing: remaining)) of \(String(describing: quota))"
            XCTAssertEqual(limitUsed(quota: quota, remaining: remaining), share, what)
            guard let quota, let remaining else { continue }
            let window = TierDTO(name: "Credits", quota: quota, remaining: remaining)
            XCTAssertEqual(limitUsed(quota: nil, remaining: nil, window), share, "window: \(what)")
            XCTAssertEqual(limitUsed(quota: 100, remaining: 99, window), max(share, 0.01), "beside 1 %: \(what)")
        }
        // Days of the month, and voices that are kept.
        let voices = ElevenLabsCollector().buildResult(.init(
            tier: "free", characterCount: 500, characterLimit: 10_000,
            voiceSlotsUsed: 3, professionalVoiceSlotsUsed: 1, voiceLimit: 3, professionalVoiceLimit: 1,
            currentOverage: nil, status: "active", nextCharacterCountResetUnix: nil))
        XCTAssertEqual(voices.usage.tiers.map(\.remaining), [9_500, 0, 0], "control: every slot is full")
        XCTAssertEqual(voices.usage.limitUsed, 0.05)
        XCTAssertEqual(limitUsed(quota: nil, remaining: nil, TierDTO(name: "Billing Cycle", quota: 100, remaining: 20)), 0)
    }

    /// A limit counts by its share, whatever its vendor counts it in. A cent of
    /// 50 dollars, 1,000 units, stood before a percentage of 90, and so did a
    /// dollar of 20 (Cursor counts cents) and 500 of 100,000 characters.
    func testTheShareOfALimitDecidesNotItsUnit() throws {
        let cursor = Tool(kind: .cursor, today: 100, week: 100,
                          tiers: [TierDTO(name: "Plan", quota: 2_000, remaining: 1_900)])
        let elevenLabs = Tool(kind: .elevenLabs, today: 500, week: 500,
                              tiers: [TierDTO(name: "Characters", quota: 100_000, remaining: 99_500)])
        let busy = [Tool.percent(.claude, session: 90, weekly: 30), .percent(.codex, session: 80, weekly: 10),
                    .percent(.gemini, session: 75, weekly: 75)]
        for small in [Self.openRouter(used: 1_000), cursor, elevenLabs] {
            let result = try pruned((busy + [small]).map { $0.row(cleared: true) }, credentials: [small.kind])
            XCTAssertEqual(result.kept, [.claude, .codex, .gemini], small.kind.rawValue)
            XCTAssertEqual(result.switchedOff, 1, small.kind.rawValue)
        }
        // By its share OpenRouter stands where the percentages do: 14 % is more
        // than Gemini's 12, and 10 % is less.
        for (used, stays, goes) in [(700_000, ProviderKind.openRouter, ProviderKind.gemini),
                                    (500_000, .gemini, .openRouter)] {
            let tools = [Self.openRouter(used: used), Self.claude, Self.codex, Self.gemini]
            let result = try pruned(tools.map { $0.row(cleared: true) }, credentials: [.openRouter])
            XCTAssertTrue(result.kept.contains(stays), "\(used) units")
            XCTAssertFalse(result.kept.contains(goes), "\(used) units")
        }
    }

    /// Installed models are no use, so three tools are, and nothing is switched
    /// off. 1.67 counted the models as a fourth tool and switched Ollama off.
    func testInstalledModelsAreNoUse() throws {
        let ollama = Tool(kind: .ollama, today: 2, week: 5, tiers: [])
        let tools = [Self.claude, Self.codex, Self.gemini, ollama]
        let result = try pruned(tools.map { $0.row(cleared: true) })
        XCTAssertEqual(result.kept, [.claude, .codex, .gemini, .ollama])
        XCTAssertEqual(result.switchedOff, 0)
    }

    /// Codex and Gemini beside two tools whose limits are used more, so one of
    /// the two goes. Codex comes first where nothing tells them apart.
    private func keptBesideTwoOthers(
        codex: (limit: Int, tokens: Int), gemini: (limit: Int, tokens: Int)
    ) throws -> Set<ProviderKind> {
        func row(_ kind: ProviderKind, _ used: (limit: Int, tokens: Int)) -> ProviderUsage {
            var row = Tool.percent(kind, session: used.limit, weekly: used.limit).row(cleared: true)
            row.week_usage = used.tokens
            return row
        }
        let result = try pruned(
            [row(.gemini, gemini), Self.claude.row(cleared: true), row(.codex, codex), Self.openRouter.row(cleared: true)],
            credentials: [.openRouter])
        XCTAssertEqual(result.switchedOff, 1)
        return result.kept.subtracting([.openRouter, .claude])
    }

    /// A percentage and a count of tokens are not one scale: 90,000 tokens
    /// under limits that have just started again are not more than 12 %.
    func testAUsedLimitComesBeforeAnyTokenCount() throws {
        for tokens in [0, 500_000] {
            XCTAssertEqual(
                try keptBesideTwoOthers(codex: (0, 90_000), gemini: (12, tokens)), [.gemini], "\(tokens) tokens")
        }
    }

    /// Where the limits say the same, none in use or both as much, the one
    /// with more tokens stays.
    func testTokensDecideWhereTheLimitsSayTheSame() throws {
        for limit in [0, 12] {
            XCTAssertEqual(
                try keptBesideTwoOthers(codex: (limit, 90_000), gemini: (limit, 500_000)), [.gemini], "\(limit) %")
            XCTAssertEqual(
                try keptBesideTwoOthers(codex: (limit, 500_000), gemini: (limit, 90_000)), [.codex], "\(limit) %")
        }
    }

    /// Claude, Codex and Gemini report whole percents. A limit counted finer
    /// says the same as theirs up to half a percent, and does not decide
    /// against a tool with tokens by the rest.
    func testLessThanAPercentIsNoDifference() throws {
        func kept(cursorUsed: Int, geminiPercent: Int) throws -> Set<ProviderKind> {
            let cursor = Tool(kind: .cursor, today: 0, week: 0,
                              tiers: [TierDTO(name: "Plan", quota: 2_000, remaining: 2_000 - cursorUsed)])
            var gemini = Tool.percent(.gemini, session: geminiPercent, weekly: geminiPercent).row(cleared: true)
            gemini.week_usage = 90_000
            return try pruned(
                [cursor.row(cleared: true), gemini, Self.claude.row(cleared: true), Self.codex.row(cleared: true)],
                credentials: [.cursor]).kept.subtracting([.claude, .codex])
        }
        XCTAssertEqual(try kept(cursorUsed: 240, geminiPercent: 12), [.gemini], "12 % both")
        XCTAssertEqual(try kept(cursorUsed: 248, geminiPercent: 12), [.gemini], "12.4 %")
        XCTAssertEqual(try kept(cursorUsed: 8, geminiPercent: 0), [.gemini], "0.4 % beside a limit that has just started again")
        XCTAssertEqual(try kept(cursorUsed: 260, geminiPercent: 12), [.cursor], "13 %")
    }

    /// Unlike 1.67, which switched StepFun off here: its collector never wrote
    /// a figure into the fields for tokens, so it counted by its credentials
    /// alone. A used limit is use, whichever collector read it, so the tool
    /// whose limit is used least goes.
    func testAUsedLimitCountsWhicheverCollectorReadIt() throws {
        let stepFun = Tool(kind: .stepfun, today: 0, week: 0,
                           tiers: [TierDTO(name: "5h Window", quota: 100, remaining: 70)])
        let tools = [Self.claude, Self.codex, Self.gemini, stepFun]
        let result = try pruned(tools.map { $0.row(cleared: true) }, credentials: [.stepfun])
        XCTAssertEqual(result.kept, [.claude, .codex, .stepfun])
        XCTAssertEqual(result.switchedOff, 1)
    }

    /// OpenRouter without bought credits has a total but no limit: its key
    /// alone counts, behind three tools whose limits are in use.
    func testATotalWithoutALimitRanksByItsCredentials() throws {
        let unfunded = Tool(kind: .openRouter, today: 1_900_000, week: 1_900_000,
                            tiers: [TierDTO(name: "Credits", quota: 0, remaining: 0)])
        let tools = [unfunded, Self.claude, Self.codex, Self.gemini]
        let result = try pruned(tools.map { $0.row(cleared: true) }, credentials: [.openRouter])
        XCTAssertEqual(result.kept, [.claude, .codex, .gemini])
        XCTAssertEqual(result.switchedOff, 1)
    }

    func testThreeToolsWithLimitsAndNoFourthCredentialSwitchNothingOff() throws {
        let tools = [Self.claude, Self.codex, Self.gemini]
        let result = try pruned(tools.map { $0.row(cleared: true) })
        XCTAssertEqual(result.kept, [.claude, .codex, .gemini])
        XCTAssertEqual(result.switchedOff, 0)
    }

    // MARK: - Idempotency / dismiss

    /// After a real migration run, calling again is a no-op via the
    /// activeCount guard (active providers got pruned to 3, so 3 ≤ 3).
    func testMigrationIdempotentAfterPrune() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let limit = state.subscriptionManager.maxProviders
        let activeKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama, .openRouter, .cursor]
        state.providers = activeKinds.map { makeUsage($0.rawValue) }

        state.migrateProviderLimitsIfNeeded()
        let firstBanner = state.providerLimitMigrationCount
        XCTAssertEqual(firstBanner, activeKinds.count - limit)
        // Snapshot enabled set after first call.
        let firstEnabled = Set(state.providerConfigs.filter(\.isEnabled).map(\.kind))

        // Reset banner (UI dismiss path) and call again.
        state.dismissProviderLimitMigrationBanner()
        // Second invocation: activeCount is now `limit` (3), not over → no-op.
        // BUT: the providers array still has 6 rows. Active count is computed
        // via `activeKindsForMigrationBanner` which counts usage rows whose
        // kind is recognised — 6 rows → 6. Hmm, that means the gate would
        // still fire on the second call. To test idempotency-after-prune we
        // need to also drop the providers array to reflect what the next
        // refresh cycle would do (server only returns rows for enabled
        // providers). Simulate that by intersecting `providers` with the
        // newly-enabled set:
        state.providers = state.providers.filter { row in
            ProviderKind(rawValue: row.provider).map { firstEnabled.contains($0) } ?? false
        }

        state.migrateProviderLimitsIfNeeded()
        XCTAssertEqual(state.providerLimitMigrationCount, 0,
                       "post-prune state has 3 active <= 3 limit → no second migration")
        XCTAssertEqual(Set(state.providerConfigs.filter(\.isEnabled).map(\.kind)), firstEnabled,
                       "enabled set should be unchanged on the second call")
    }

    /// `dismissProviderLimitMigrationBanner` resets the published count to 0.
    func testDismissBannerResetsCount() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let activeKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama]
        state.providers = activeKinds.map { makeUsage($0.rawValue) }
        state.migrateProviderLimitsIfNeeded()
        XCTAssertGreaterThan(state.providerLimitMigrationCount, 0,
                             "test setup invariant: banner should fire")

        state.dismissProviderLimitMigrationBanner()
        XCTAssertEqual(state.providerLimitMigrationCount, 0)
    }

    // MARK: - activeKindsForMigrationBanner contract

    /// Defensive regression: if the migration's call graph ever changes
    /// to invoke `migrateProviderLimitsIfNeeded` after `state.providers`
    /// has been populated by `refreshAll` (today it only runs at cold
    /// launch with `providers = []`), tier-disabled providers' stale
    /// usage rows MUST NOT re-trigger the banner. The user spec says
    /// the banner-redux scenario is unacceptable.
    ///
    /// Setup: simulate the post-prune state — 3 enabled configs (the
    /// "kept" set), 23 disabled (tier-disabled), and a `providers` array
    /// still carrying rows for 6 kinds (3 kept + 3 stale-disabled).
    /// Calling migrate again must:
    ///   - Compute `activeCount = 3` (the 3 stale-disabled rows are
    ///     filtered out by `enabledKinds.contains` in the helper).
    ///   - Short-circuit at the `activeCount > maxProviders` guard.
    ///   - NOT touch `providerLimitMigrationCount` upward (banner stays 0
    ///     after the user dismissed it).
    func testStaleUsageRowsForDisabledProvidersDoNotReactivateBanner() throws {
        let state = AppState()
        guard state.subscriptionManager.maxProviders > 0 else {
            throw XCTSkip("Paid tier — skipping")
        }
        let limit = state.subscriptionManager.maxProviders  // 3 on free
        let activeKinds: [ProviderKind] = [.claude, .codex, .gemini, .ollama, .openRouter, .cursor]

        // First migration: prunes from 6 active down to 3.
        state.providers = activeKinds.map { makeUsage($0.rawValue) }
        state.migrateProviderLimitsIfNeeded()
        XCTAssertEqual(state.providerLimitMigrationCount, activeKinds.count - limit,
                       "test setup invariant: first migration should fire and report 3 disabled")

        // User dismisses the banner.
        state.dismissProviderLimitMigrationBanner()
        XCTAssertEqual(state.providerLimitMigrationCount, 0)

        // Capture the post-prune kept set to assert second-call no-op.
        let keptAfterFirst = Set(state.providerConfigs.filter(\.isEnabled).map(\.kind))
        XCTAssertEqual(keptAfterFirst.count, limit)

        // Critical: leave `state.providers` UNCHANGED. The 6 server rows
        // are still present, including 3 rows for kinds the migration
        // just disabled. This simulates a hypothetical second-call
        // scenario where the call graph evolves to re-invoke migrate
        // after `refreshAll` has populated providers.
        XCTAssertEqual(state.providers.count, activeKinds.count,
                       "test setup invariant: providers array must NOT have been pruned")

        // Second migration call.
        state.migrateProviderLimitsIfNeeded()

        // The defensive `enabledKinds` filter inside
        // `activeKindsForMigrationBanner` must drop the 3 stale rows for
        // disabled kinds, leaving activeCount = 3 ≤ limit, so the gate
        // short-circuits and the banner stays at 0.
        XCTAssertEqual(state.providerLimitMigrationCount, 0,
                       "stale usage rows for tier-disabled providers must NOT re-fire banner")
        XCTAssertEqual(Set(state.providerConfigs.filter(\.isEnabled).map(\.kind)), keptAfterFirst,
                       "second migration must be a no-op on the toggle set")
    }

    /// Pin the static helper that powers the gate — same criteria as
    /// `DataRefreshManager.activeProviderCount` (usage OR credentials),
    /// PLUS the defensive `isEnabled` requirement on the usage branch.
    /// See helper docstring for the rationale on the asymmetry.
    func testActiveKindsHelperRespectsIsEnabledOnUsageBranch() {
        // Setup: ollama has a fat usage row but its config is disabled
        // (simulating a tier-disabled provider with stale server data).
        let configs: [ProviderConfig] = [
            ProviderConfig(kind: .claude, isEnabled: true),                    // no creds, no usage
            ProviderConfig(kind: .codex, isEnabled: true, apiKey: "k"),         // creds → active
            ProviderConfig(kind: .gemini, isEnabled: false, apiKey: "k"),       // disabled → ignored
            ProviderConfig(kind: .ollama, isEnabled: false),                    // disabled → ignored even with usage row
        ]
        let usage = [
            ProviderUsage(
                provider: ProviderKind.ollama.rawValue,
                today_usage: 9999, week_usage: 9999,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "", cost_status_week: "",
                quota: nil, remaining: nil, tiers: [],
                status_text: "", trend: [], recent_sessions: [], recent_errors: [],
                metadata: nil
            ),
        ]
        let active = AppState.activeKindsForMigrationBanner(
            providers: usage, providerConfigs: configs
        )
        XCTAssertEqual(active, Set([.codex]),
                       "tier-disabled ollama's stale usage row must NOT count as active; only credentialed+enabled codex remains")
    }

    /// Pin the static helper that powers the gate — same criteria as
    /// `DataRefreshManager.activeProviderCount` (usage OR credentials).
    func testActiveKindsHelperCountsUsageAndCredentials() {
        let configs: [ProviderConfig] = [
            ProviderConfig(kind: .claude, isEnabled: true),                     // no creds, no usage
            ProviderConfig(kind: .codex, isEnabled: true, apiKey: "k"),          // creds → active
            ProviderConfig(kind: .gemini, isEnabled: false, apiKey: "k"),        // disabled → not active
            ProviderConfig(kind: .ollama, isEnabled: true),                      // counted via usage row below
        ]
        let usage = [
            ProviderUsage(
                provider: ProviderKind.ollama.rawValue,
                today_usage: 50, week_usage: 100,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "", cost_status_week: "",
                quota: nil, remaining: nil, tiers: [],
                status_text: "", trend: [], recent_sessions: [], recent_errors: [],
                metadata: nil
            ),
            // Unknown raw string — must NOT count.
            ProviderUsage(
                provider: "fictional_provider",
                today_usage: 999, week_usage: 999,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "", cost_status_week: "",
                quota: nil, remaining: nil, tiers: [],
                status_text: "", trend: [], recent_sessions: [], recent_errors: [],
                metadata: nil
            ),
        ]
        let active = AppState.activeKindsForMigrationBanner(
            providers: usage, providerConfigs: configs
        )
        XCTAssertEqual(active, Set([.codex, .ollama]),
                       "credentials → codex; usage row → ollama; gemini disabled; unknown raw skipped")
    }
}
#endif
