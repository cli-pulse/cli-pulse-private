#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.68: what a provider's vendor counts for a month, a billing cycle or all
/// time was added to today's and this week's usage, because every collector
/// writes the figure it has into those fields. Rows come from the real
/// `buildResult`s; the routes run with a stubbed network and an injected scan.
@MainActor
final class VendorTotalsTests: XCTestCase {

    override func tearDown() {
        UploadOutcomeStubProtocol.reset()
        super.tearDown()
    }

    // MARK: - Fixtures

    private nonisolated static let openRouter = OpenRouterCollector().buildResult(
        credits: .init(totalCredits: 50, totalUsage: 19),
        keyInfo: .init(limit: 20, usage: 5, rateLimitRequests: nil, rateLimitInterval: nil))
    private nonisolated static let mistral = MistralCollector.buildResult(.init(
        totalCost: 1.2345, currency: "EUR", currencySymbol: "€", totalTokens: 1_234, startDate: nil, endDate: nil))
    private nonisolated static let bedrock = BedrockCollector.buildResult(spend: 8.5, region: "us-east-1", budget: 100)
    private nonisolated static let ollama = OllamaCollector().buildResult(
        models: [.init(name: "a", size: 1), .init(name: "b", size: 1)], running: ["a"])

    /// One result of every collector that writes a total of its vendor's.
    private nonisolated static let vendors: [CollectorResult] = [
        openRouter,
        KiloCollector().buildResult(.init(
            creditsTotalMuUsd: 20_000_000, creditsRemainingMuUsd: 13_000_000, subscriptionUsageUsd: 4,
            subscriptionBaseUsd: 19, subscriptionBonusUsd: 0, tier: "tier_19", nextBillingAt: nil)),
        PerplexityCollector().buildResult(.init(
            response: .init(
                balanceCents: 1_500, renewalDateTs: 1_800_000_000, currentPeriodPurchasedCents: 0,
                creditGrants: [.init(type: "recurring", amountCents: 2_000, expiresAtTs: nil)], totalUsageCents: 500),
            now: Date(timeIntervalSince1970: 1_790_000_000))),
        CursorCollector().buildResult(.init(
            membershipType: "pro", planUsedCents: 1_100, planLimitCents: 2_000, planRemainingCents: 900,
            onDemandUsedCents: 1_234, onDemandLimitCents: 5_000, billingCycleEnd: nil, totalPercentUsed: 55)),
        CommandCodeCollector.buildResult(
            credits: .init(monthly: 12, purchased: 3, premium: 0, opensource: 0),
            plan: CommandCodeCollector.planForID("individual-pro"), periodEnd: nil),
        bedrock,
        mistral,
        OpenAIAdminCollector.buildResult(total: 6.25, currency: "USD"),
        LLMProxyCollector.buildResult(.init(
            providerCount: 2, totalKeys: 3, activeKeys: 2, totalRequests: 1_500, totalTokens: 90_000,
            approxCostUSD: 2, minRemainingPercent: 40, nextResetAt: nil)),
        ollama,
    ]

    /// Claude as its collector and an older helper report it: a percentage.
    private nonisolated static func claude(used: Int = 47) -> CollectorResult {
        CollectorResult(
            usage: ProviderUsage(
                provider: "Claude", today_usage: used, week_usage: used, estimated_cost_today: 0,
                estimated_cost_week: 0, cost_status_today: "Unavailable", cost_status_week: "Unavailable",
                quota: 100, remaining: 100 - used, tiers: [TierDTO(name: "5h Window", quota: 100, remaining: 100 - used)],
                status_text: "\(used)% used", trend: [], recent_sessions: [], recent_errors: [],
                metadata: ProviderMetadata(display_name: "Claude", category: "cloud")),
            dataKind: .quota)
    }

    private nonisolated static func scoped(_ result: CollectorResult) -> AccountScopedCollectorResult {
        let config = ProviderConfig(kind: ProviderKind(rawValue: result.usage.provider)!)
        return AccountScopedCollectorResult(accountID: config.accountID, config: config, result: result)
    }

    private nonisolated static func pass(_ results: [CollectorResult]) -> AccountCollectorPass {
        AccountCollectorPass(runs: results.map {
            let scoped = scoped($0)
            return AccountCollectorRun(config: scoped.config, outcome: .producedData, scopedResult: scoped)
        })
    }

    private nonisolated static func entry(
        _ provider: String = "Claude", input: Int = 3_000, cached: Int = 0, output: Int = 200, cost: Double = 1.5
    ) -> CostUsageScanResult.DailyEntry {
        .init(date: DateRange.ymd(Date()), provider: provider, model: "claude-sonnet-4-5",
              inputTokens: input, cachedTokens: cached, outputTokens: output, costUSD: cost)
    }

    /// One refresh whose collectors answered `results`, and what it published.
    private func refresh(
        signedIn: Bool, results: [CollectorResult], log: [CostUsageScanResult.DailyEntry] = [],
        account: String = "[]"
    ) async throws -> DataRefreshManager.RefreshPayload {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadOutcomeStubProtocol.self]
        let api = APIClient(
            supabaseURL: "https://vendor-totals.test", supabaseAnonKey: "anon",
            session: URLSession(configuration: config), providerAccountFlags: .init(readV2: false, writeV2: false))
        if signedIn {
            RefreshUploadOutcomeTests.answerCloudReads(providerSummary: account)
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "token", refreshToken: "refresh", userID: "user-a", transitionGeneration: 1)
        }
        let manager = DataRefreshManager(
            api: api, localRuntime: .outcomeTest(costEntries: log, pass: Self.pass(results)),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        var payloads: [DataRefreshManager.RefreshPayload] = []
        await manager.refreshAll(
            context: RefreshUploadOutcomeTests.context(isAuthenticated: signedIn, isPaired: signedIn),
            callbacks: DataRefreshManager.Callbacks(
                isAuthenticated: { signedIn }, setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { payloads.append($0) }, sendNotification: { _ in }, afterRefresh: {},
                handleTokenExpired: { _ in }, activeSuppressedAlertIDs: { [] }, setNeedsFolderAccess: { _ in },
                setScanVerdict: { _ in }, publishScanFirst: { _ in }, setCollectorOutcomes: { _ in }))
        return try XCTUnwrap(payloads.last, "the refresh published nothing")
    }

    /// The Overview and the cards as `AppState` makes them from a refresh. The
    /// runtime is quarantined: no widget data, no network.
    private func screen(_ payload: DataRefreshManager.RefreshPayload, signedIn: Bool) -> AppState {
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.isAuthenticated = signedIn
        state.providers = payload.providers
        state.dashboard = payload.dashboard
        state.costUsageScanResult = payload.costUsageScanResult
        state.updateCostSummary()
        state.applyCostSummaryToDashboard()
        return state
    }

    // MARK: - The entrance

    func testNoCollectorsFigureIsTodaysOrThisWeeks() throws {
        // Control: each of them, Ollama apart, has a total in these fields.
        for result in Self.vendors where result.usage.provider != "Ollama" {
            let usage = result.usage
            XCTAssertTrue(
                usage.today_usage > 0 || usage.week_usage > 0 || usage.estimated_cost_today > 0
                    || usage.estimated_cost_week > 0, usage.provider)
        }
        let read = Date(timeIntervalSince1970: 1_790_000_000)
        let helper = CollectorResult(usage: Self.claude().usage, dataKind: .quota, readAt: read)
        let combined = DataRefreshManager.combineCollectorSources(
            mainAccountResults: Self.vendors.map(Self.scoped),
            helperSnapshot: HelperCollectorSnapshot(accountResults: [], providerResults: [helper]))

        let before = Dictionary(uniqueKeysWithValues: (Self.vendors + [helper]).map { ($0.usage.provider, $0) })
        XCTAssertEqual(Set(combined.providerResults.map(\.usage.provider)), Set(before.keys))
        XCTAssertEqual(combined.providerResults.count, 11)
        for result in combined.providerResults {
            let (new, name) = (result.usage, result.usage.provider)
            let old = try XCTUnwrap(before[name])
            XCTAssertEqual(new.today_usage, 0, name)
            XCTAssertEqual(new.week_usage, 0, name)
            XCTAssertEqual(new.estimated_cost_today, 0, name)
            XCTAssertEqual(new.estimated_cost_week, 0, name)
            XCTAssertEqual(new.estimated_cost_30_day, 0, name)
            XCTAssertEqual(new.cost_status_today, "Unavailable", name)
            XCTAssertEqual(new.cost_status_week, "Unavailable", name)
            // All else as the collector left it.
            XCTAssertEqual(new.quota, old.usage.quota, name)
            XCTAssertEqual(new.remaining, old.usage.remaining, name)
            XCTAssertEqual(new.tiers, old.usage.tiers, name)
            XCTAssertEqual(new.plan_type, old.usage.plan_type, name)
            XCTAssertEqual(new.reset_time, old.usage.reset_time, name)
            XCTAssertEqual(new.status_text, old.usage.status_text, name)
            XCTAssertEqual(new.metadata?.supports_quota, old.usage.metadata?.supports_quota, name)
            XCTAssertEqual(new.metadata?.supports_exact_cost, old.usage.metadata?.supports_exact_cost, name)
            XCTAssertEqual(result.dataKind, old.dataKind, name)
            XCTAssertEqual(result.readAt, old.readAt, name)
        }
        // The account results, which an upload is made of, are not touched.
        XCTAssertEqual(combined.accountResults.first?.result.usage.today_usage, Self.openRouter.usage.today_usage)
    }

    /// Neither route may read a collector's rows from anywhere else.
    func testBothRoutesReadTheCombinedRows() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8)
        let lines = source.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines.filter { $0.contains(".providerResults") }, [
            "let localResults = collectorSources.providerResults",
            "let collectorResults = collectorSources.providerResults",
            "+ helperSnapshot.providerResults).map(\\.withoutVendorTotals)",
            // `readHelperCollectorResults`, which neither route calls.
            "readHelperCollectorSnapshot(providerConfigs: []).providerResults",
        ])
        XCTAssertEqual(lines.filter { $0.contains("readHelperCollectorResults()") }.count, 1)
        XCTAssertEqual(lines.filter { $0.contains("mainPass.accountResults") }, Array(
            repeating: "mainAccountResults: mainPass.accountResults,", count: 2))
    }

    // MARK: - Signed out

    func testInLocalModeTheTotalsAreTheLogs() async throws {
        let payload = try await refresh(
            signedIn: false, results: [Self.openRouter, Self.mistral, Self.bedrock, Self.claude()], log: [Self.entry()])
        XCTAssertEqual(payload.dashboard.total_usage_today, 3_200)
        XCTAssertEqual(payload.dashboard.total_estimated_cost_today, 1.5, accuracy: 1e-9)
        // Sorted by today's use, which the log's tokens are part of.
        XCTAssertEqual(payload.providers.map(\.provider), ["Claude", "AWS Bedrock", "Mistral", "OpenRouter"])

        let state = screen(payload, signedIn: false)
        XCTAssertEqual(state.costSummary.todayTotal, 1.5, accuracy: 1e-9)
        XCTAssertEqual(state.costSummary.thirtyDayTotal, 1.5, accuracy: 1e-9)
        XCTAssertEqual(state.costSummary.thirtyDayByProvider.map(\.provider), ["Claude"])
        XCTAssertEqual(state.costSummary.todayTokens, 3_200)
        let rows = try XCTUnwrap(state.dashboard).provider_breakdown
        XCTAssertEqual(rows.filter { $0.usage > 0 }.map(\.provider), ["Claude"])
        XCTAssertEqual(rows.filter { $0.estimated_cost > 0 }.map(\.provider), ["Claude"])

        let csv = try String(
            contentsOf: XCTUnwrap(ExportService.exportProviderSummaryCSV(providers: payload.providers)), encoding: .utf8)
        XCTAssertTrue(csv.contains("\nClaude,3200,3200,1.5,"), csv)
        XCTAssertTrue(csv.contains("\nOpenRouter,0,0,0.0,3100000,5000000,"), csv)
        XCTAssertTrue(csv.contains("\nMistral,0,0,0.0,"), csv)
    }

    // MARK: - Signed in

    func testAnAccountsTokensAreNotReplacedByAPercentage() async throws {
        let counted = try await refresh(
            signedIn: true, results: [Self.claude()],
            account: #"[{"provider":"Claude","today_usage":24800,"total_usage":90000,"quota":null,"remaining":null}]"#)
        let row = try XCTUnwrap(counted.providers.first { $0.provider == "Claude" })
        XCTAssertEqual(row.today_usage, 24_800)
        XCTAssertEqual(row.week_usage, 90_000)
        XCTAssertEqual(row.remaining, 53, "control: this Mac's limits did join the row")

        let empty = try await refresh(
            signedIn: true, results: [Self.claude()],
            account: #"[{"provider":"Claude","today_usage":0,"total_usage":0,"quota":null,"remaining":null}]"#)
        XCTAssertEqual(empty.providers.first { $0.provider == "Claude" }?.today_usage, 0)
        XCTAssertEqual(empty.providers.first { $0.provider == "Claude" }?.remaining, 53)

        // A tool the account does not know, too.
        let unknown = try await refresh(signedIn: true, results: [Self.openRouter])
        XCTAssertEqual(unknown.providers.map(\.provider), ["OpenRouter"])
        XCTAssertEqual(unknown.providers.first?.today_usage, 0)
        XCTAssertEqual(unknown.providers.first?.estimated_cost_week, 0)
    }

    /// The Overview's rows add up to the figure above them. The account counts
    /// Claude's cache, the cards and the tile do not.
    func testTheOverviewsRowsAddUpToUsageToday() async throws {
        let payload = try await refresh(
            signedIn: true, results: [Self.claude(), Self.openRouter],
            log: [Self.entry(cached: 50_000), Self.entry("Codex", input: 900, output: 100, cost: 0.2)],
            account: #"""
            [{"provider":"Claude","today_usage":61000,"total_usage":61000,"estimated_cost_today":1.8,
              "estimated_cost":1.8,"estimated_cost_30_day":1.8},
             {"provider":"Codex","today_usage":1000,"total_usage":1000,"estimated_cost_today":0.2,
              "estimated_cost":0.2,"estimated_cost_30_day":0.2}]
            """#)
        XCTAssertEqual(
            payload.providers.first { $0.provider == "Claude" }?.today_usage, 61_000, "control: the cache is in it")
        let state = screen(payload, signedIn: true)

        func check(_ claude: Int, _ when: String) throws {
            let dashboard = try XCTUnwrap(state.dashboard)
            let rows = dashboard.provider_breakdown
            XCTAssertEqual(rows.first { $0.provider == "Claude" }?.usage, claude, when)
            XCTAssertEqual(state.costSummary.todayTokensByProvider["Claude"], claude, when)
            XCTAssertEqual(rows.first { $0.provider == "OpenRouter" }?.usage, 0, when)
            XCTAssertEqual(rows.reduce(0) { $0 + $1.usage }, dashboard.total_usage_today, when)
        }
        try check(3_200, "from this Mac's logs")
        // Another Mac's tokens arrive with the account's daily rows.
        state.adoptFetchedDailyUsage([
            DailyUsage(date: DateRange.ymd(Date()), provider: "Claude", model: "claude-sonnet-4-5",
                       inputTokens: 5_000, cachedTokens: 55_000, outputTokens: 1_000, cost: 1.8),
        ])
        try check(6_000, "with the account's daily rows")
    }
}
#endif
