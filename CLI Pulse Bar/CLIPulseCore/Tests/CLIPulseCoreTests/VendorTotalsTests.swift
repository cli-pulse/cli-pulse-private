#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.68: what a provider's vendor counts for a month, a billing cycle or all
/// time was added to today's and this week's usage, because every collector
/// writes the figure it has into those fields. Rows come from the real
/// `buildResult`s; the routes run with a stubbed network and an injected scan.
@MainActor
final class VendorTotalsTests: XCTestCase {

    private var savedLocale: String?

    override func setUp() {
        super.setUp()
        savedLocale = LocaleOverrideStore.shared.override
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedLocale)
        UploadOutcomeStubProtocol.reset()
        super.tearDown()
    }

    // MARK: - Fixtures

    private nonisolated static let openRouter = openRouter(bought: 50, used: 19)
    /// With a key that may spend 20 dollars and has spent 5.
    private nonisolated static func openRouter(bought: Double, used: Double) -> CollectorResult {
        OpenRouterCollector().buildResult(
            credits: .init(totalCredits: bought, totalUsage: used),
            keyInfo: .init(limit: 20, usage: 5, rateLimitRequests: nil, rateLimitInterval: nil))
    }
    private nonisolated static let mistral = MistralCollector.buildResult(.init(
        totalCost: 1.2345, currency: "EUR", currencySymbol: "€", totalTokens: 1_234, startDate: nil, endDate: nil))
    private nonisolated static let bedrock = BedrockCollector.buildResult(spend: 8.5, region: "us-east-1", budget: 100)
    private nonisolated static let ollama = OllamaCollector().buildResult(
        models: [.init(name: "a", size: 1), .init(name: "b", size: 1)], running: ["a"])

    private nonisolated static func kilo(bought: Int64, left: Int64, pass: Double?, passUsed: Double?) -> CollectorResult {
        KiloCollector().buildResult(.init(
            creditsTotalMuUsd: bought * 1_000_000, creditsRemainingMuUsd: left * 1_000_000,
            subscriptionUsageUsd: passUsed, subscriptionBaseUsd: pass, subscriptionBonusUsd: pass.map { _ in 0 },
            tier: nil, nextBillingAt: nil))
    }
    private nonisolated static func perplexity(granted: Double, used: Double, balance: Double) -> CollectorResult {
        PerplexityCollector().buildResult(.init(
            response: .init(
                balanceCents: balance, renewalDateTs: 1_800_000_000, currentPeriodPurchasedCents: 0,
                creditGrants: granted > 0 ? [.init(type: "recurring", amountCents: granted, expiresAtTs: nil)] : [],
                totalUsageCents: used),
            now: Date(timeIntervalSince1970: 1_790_000_000)))
    }
    private nonisolated static func cursor(onDemand: Int) -> CollectorResult {
        CursorCollector().buildResult(.init(
            membershipType: "pro", planUsedCents: 1_100, planLimitCents: 2_000, planRemainingCents: 900,
            onDemandUsedCents: onDemand, onDemandLimitCents: 5_000, billingCycleEnd: nil, totalPercentUsed: 55))
    }
    /// On-demand use alone, without a limit of any kind.
    private nonisolated static let cursorWithoutLimits = CursorCollector().buildResult(.init(
        membershipType: "team", planUsedCents: 0, planLimitCents: 0, planRemainingCents: 0,
        onDemandUsedCents: 1_234, onDemandLimitCents: nil, billingCycleEnd: nil, totalPercentUsed: nil))
    private nonisolated static let llmProxy = LLMProxyCollector.buildResult(.init(
        providerCount: 2, totalKeys: 3, activeKeys: 2, totalRequests: 1_500, totalTokens: 90_000,
        approxCostUSD: 2, minRemainingPercent: 40, nextResetAt: nil))

    /// One result of every collector that writes a total of its vendor's.
    private nonisolated static let vendors: [CollectorResult] = [
        openRouter,
        kilo(bought: 20, left: 13, pass: 19, passUsed: 4),
        perplexity(granted: 2_000, used: 500, balance: 1_500),
        cursor(onDemand: 1_234),
        CommandCodeCollector.buildResult(
            credits: .init(monthly: 12, purchased: 3, premium: 0, opensource: 0),
            plan: CommandCodeCollector.planForID("individual-pro"), periodEnd: nil),
        bedrock,
        mistral,
        OpenAIAdminCollector.buildResult(total: 6.25, currency: "USD"),
        llmProxy,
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
        var config = ProviderConfig(kind: ProviderKind(rawValue: result.usage.provider)!)
        config.syncOwnerUserID = "user-a"
        return AccountScopedCollectorResult(accountID: config.accountID, config: config, result: result)
    }

    private nonisolated static func pass(
        _ results: [CollectorResult], unread: KeyValuePairs<ProviderKind, CollectorOutcome> = [:]
    ) -> AccountCollectorPass {
        AccountCollectorPass(runs: results.map {
            let scoped = scoped($0)
            return AccountCollectorRun(config: scoped.config, outcome: .producedData, scopedResult: scoped)
        } + unread.map { AccountCollectorRun(config: ProviderConfig(kind: $0), outcome: $1, scopedResult: nil) })
    }

    private nonisolated static func entry(
        _ provider: String = "Claude", input: Int = 3_000, cached: Int = 0, output: Int = 200, cost: Double = 1.5,
        daysAgo: Int = 0
    ) -> CostUsageScanResult.DailyEntry {
        .init(date: DateRange.ymd(Date().addingTimeInterval(-86_400 * Double(daysAgo))),
              provider: provider, model: "claude-sonnet-4-5",
              inputTokens: input, cachedTokens: cached, outputTokens: output, costUSD: cost)
    }

    /// One refresh whose collectors answered `results`, or nothing for the
    /// reason in `unread`, the helper's `helper`, and what it published.
    private func refresh(
        signedIn: Bool, results: [CollectorResult], unread: KeyValuePairs<ProviderKind, CollectorOutcome> = [:],
        helper: [CollectorResult] = [], log: [CostUsageScanResult.DailyEntry] = [],
        account: String = "[]", accountTotals: String = "{}"
    ) async throws -> DataRefreshManager.RefreshPayload {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadOutcomeStubProtocol.self]
        let api = APIClient(
            supabaseURL: "https://vendor-totals.test", supabaseAnonKey: "anon",
            session: URLSession(configuration: config), providerAccountFlags: .init(readV2: false, writeV2: false))
        if signedIn {
            RefreshUploadOutcomeTests.answerCloudReads(dashboardSummary: accountTotals, providerSummary: account)
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "token", refreshToken: "refresh", userID: "user-a", transitionGeneration: 1)
        }
        let pass = Self.pass(results, unread: unread)
        let manager = DataRefreshManager(
            api: api, localRuntime: .outcomeTest(
                costEntries: log, pass: pass,
                helperSnapshot: HelperCollectorSnapshot(accountResults: [], providerResults: helper),
                syncLegacyQuotas: { await api.syncProviderQuotas($0, authorizationLease: $1) }),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        var payloads: [DataRefreshManager.RefreshPayload] = []
        await manager.refreshAll(
            context: RefreshUploadOutcomeTests.context(
                isAuthenticated: signedIn, isPaired: signedIn, configs: pass.runs.map(\.config)),
            callbacks: DataRefreshManager.Callbacks(
                isAuthenticated: { signedIn }, setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { payloads.append($0) }, sendNotification: { _ in }, afterRefresh: {},
                handleTokenExpired: { _ in }, activeSuppressedAlertIDs: { [] }, setNeedsFolderAccess: { _ in },
                setScanVerdict: { _ in }, publishScanFirst: { _ in }, setCollectorOutcomes: { _ in }))
        return try XCTUnwrap(payloads.last, "the refresh published nothing")
    }

    /// The providers whose quota a refresh sent to the account.
    private func quotasSent() throws -> [String] {
        try UploadOutcomeStubProtocol.requests()
            .filter { $0.url?.path == "/rest/v1/provider_quotas" && $0.httpMethod == "POST" }
            .flatMap { request in
                let rows = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [[String: Any]]
                return try XCTUnwrap(rows).compactMap { $0["provider"] as? String }
            }
    }

    /// The Overview and the cards as `AppState` makes them from a refresh. The
    /// runtime is quarantined and the API has no user: no widget data, no
    /// network. `dailyUsage`: the account's daily rows of an earlier refresh.
    private func screen(
        _ payload: DataRefreshManager.RefreshPayload, signedIn: Bool, dailyUsage: [DailyUsage] = []
    ) -> AppState {
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.isAuthenticated = signedIn
        state.dailyUsage = dailyUsage
        state.applyRefreshPayload(payload)
        state.completeRefresh()
        return state
    }

    private nonisolated static func day(
        _ provider: String = "Claude", input: Int = 5_000, cached: Int = 56_000, output: Int = 1_000, cost: Double = 1.8
    ) -> DailyUsage {
        DailyUsage(date: DateRange.ymd(Date()), provider: provider, model: "claude-sonnet-4-5",
                   inputTokens: input, cachedTokens: cached, outputTokens: output, cost: cost)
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

    // MARK: - The provider's own line on the card

    private func showsLine(
        _ usage: ProviderUsage, outcome: CollectorOutcome? = .producedData, showsCost: Bool = true
    ) -> Bool {
        // The bars a card draws (`AppState.computedProviderDetails`).
        let bars = usage.tiers.filter { $0.quota > 0 }.count
        return ProviderCardUsage.showsOwnText(
            usage, tierCount: bars, collectorOutcome: outcome, showsCost: showsCost)
    }

    private func row(
        _ text: String, metadata: ProviderMetadata?, quota: Int? = 100, of provider: String = "Groq"
    ) -> ProviderUsage {
        ProviderUsage(
            provider: provider, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: quota, remaining: quota,
            status_text: text, trend: [], recent_sessions: [], recent_errors: [], metadata: metadata)
    }

    func testTheCardSaysWhatTheProviderItselfReports() {
        for result in Self.vendors {
            let shown = result.withoutVendorTotals.usage
            XCTAssertTrue(showsLine(shown), "\(shown.provider): \(shown.status_text)")
        }

        // Limits and no total of its own: the bars say it. An account's row is
        // one of these, and one of a running process says nothing about itself.
        let limits = ProviderMetadata(display_name: "Groq", category: "cloud")
        let statusOnly = ProviderMetadata(display_name: "Groq", category: "cloud", supports_quota: false)
        XCTAssertFalse(showsLine(row("5h 40% left", metadata: limits)))
        XCTAssertFalse(showsLine(row("5h 40% left", metadata: nil)))
        XCTAssertTrue(showsLine(row("5h 40% left", metadata: statusOnly)))

        // A placeholder, or what the bar says already.
        for text in ["", "Operational", "Unknown", "40% used"] {
            XCTAssertFalse(showsLine(row(text, metadata: statusOnly)), text)
        }
        XCTAssertFalse(showsLine(Self.cursor(onDemand: 0).usage))
        // The one thing Grok or Windsurf may have to say.
        XCTAssertTrue(showsLine(row("Connected", metadata: statusOnly)))
    }

    /// Without limits the orange warning prints the text: not twice.
    func testTheLineIsNotUnderTheWarningThatSaysIt() {
        let nothingBought = Self.perplexity(granted: 0, used: 0, balance: 0).usage
        XCTAssertNil(nothingBought.quota)
        XCTAssertTrue(ProviderCardUsage.warnsOfMissingQuota(supportsQuota: true, collectorOutcome: .producedData))
        XCTAssertFalse(showsLine(nothingBought))
        let unpaid = OpenRouterCollector().buildResult(credits: .init(totalCredits: 0, totalUsage: 3), keyInfo: nil)
        XCTAssertFalse(showsLine(unpaid.usage))
        // An exact cost, no limit, and no warning: the line.
        XCTAssertTrue(showsLine(Self.mistral.usage))
    }

    func testAmountsGoWithTheCosts() {
        let hidden = Self.vendors.map(\.usage).filter { !showsLine($0, showsCost: false) }.map(\.provider)
        XCTAssertEqual(Set(hidden), [
            "OpenRouter", "Kilo", "Perplexity", "Cursor", "Command Code", "AWS Bedrock", "Mistral", "OpenAI Admin",
        ])
        XCTAssertTrue(showsLine(Self.ollama.usage, showsCost: false))
    }

    /// The orange warning, VoiceOver and the row of each of several accounts
    /// say the same text, so an amount goes from them as well.
    func testTheWarningKeepsAnAmountToItselfWithoutTheCosts() async throws {
        // Cards without a bar, whose warning is an amount.
        let billed = [
            Self.cursorWithoutLimits, Self.perplexity(granted: 0, used: 0, balance: 0),
            OpenRouterCollector().buildResult(credits: .init(totalCredits: 0, totalUsage: 3), keyInfo: nil),
        ].map(\.usage)
        XCTAssertEqual(billed.map(\.status_text), ["0% used · On-Demand: $12.34", "$0.00 balance", "$3.00/$0.00 used"])
        for usage in billed {
            XCTAssertTrue(usage.tiers.allSatisfy { $0.quota <= 0 } && (usage.quota ?? 0) <= 0, usage.provider)
            XCTAssertTrue(ProviderCardUsage.warnsOfMissingQuota(
                supportsQuota: usage.metadata?.supports_quota == true, collectorOutcome: .producedData), usage.provider)
            XCTAssertTrue(ProviderCardUsage.maySayText(of: usage, showsCost: true), usage.provider)
            XCTAssertFalse(ProviderCardUsage.maySayText(of: usage, showsCost: false), usage.provider)
        }
        // How to sign in, what runs, and a row without metadata stay.
        for usage in [Self.claude().usage, Self.ollama.usage, row("5h 40% left", metadata: nil)] {
            XCTAssertTrue(ProviderCardUsage.maySayText(of: usage, showsCost: false), usage.provider)
        }
        // The account's reading has the amount; the provider's row, the
        // collector's metadata, also where the account already has a row.
        let payload = try await refresh(signedIn: true, results: [Self.cursorWithoutLimits], account: #"""
            [{"provider":"Cursor","today_usage":0,"total_usage":0,"remaining":0}]
            """#)
        XCTAssertEqual(payload.providerAccounts.map(\.statusText), ["0% used · On-Demand: $12.34"])
        let cursor = try XCTUnwrap(payload.providers.first { $0.provider == "Cursor" })
        XCTAssertFalse(ProviderCardUsage.maySayText(of: cursor, showsCost: false))

        let card = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("../CLI Pulse Bar/ProvidersTab.swift"),
            encoding: .utf8)
        XCTAssertTrue(card.contains("""
                                       !s.lowercased().contains("try `/usage`"),
                                       ProviderCardUsage.maySayText(of: provider, showsCost: showCost) {
                                        return L10n.providers.localizedStatusText(s)
            """))
        XCTAssertTrue(card.contains("""
                    if ProviderCardUsage.maySayText(of: provider, showsCost: showCost) {
                        parts.append(L10n.providers.localizedStatusText(provider.status_text))
                    }
            """))
        XCTAssertTrue(card.contains("""
                                outcome: state.collectorOutcomes[config.kind],
                                showProviderCostNote: showCost,
            """))
        XCTAssertTrue(card.contains("""
                            let row = providerState.providers.first { $0.provider == provider.rawValue }
                            let saysText = row.map {
                                ProviderCardUsage.maySayText(of: $0, showsCost: showProviderCostNote)
                            } ?? true
                            Text(saysText
                                ? L10n.providers.localizedStatusText(usage.statusText)
                                : L10n.providers.quotaDataUnavailable)
            """))
    }

    /// Each amount stands with a word that says which it is.
    func testEachTotalHasItsWord() {
        let lines: [(CollectorResult, String)] = [
            (Self.openRouter, "$19.00/$50.00 used"),
            // A key's limit alone: "$0.00/$0.00 used" stood under its bar.
            (Self.openRouter(bought: 0, used: 0), "$5.00/$20.00 used"),
            (Self.openRouter(bought: 0, used: 6), "$5.00/$20.00 used"),
            (Self.kilo(bought: 20, left: 13, pass: 19, passUsed: 4), "$7.00/$20.00 used"),
            // A Kilo Pass alone: "$0.00/$0.00 used" stood under a used bar.
            (Self.kilo(bought: 0, left: 0, pass: 19, passUsed: 4), "$4.00/$19.00 used"),
            (Self.perplexity(granted: 2_000, used: 500, balance: 1_500), "$15.00 balance · $5.00/$20.00 used"),
            (Self.perplexity(granted: 0, used: 0, balance: 0), "$0.00 balance"),
            (Self.cursor(onDemand: 1_234), "55% used · On-Demand: $12.34"),
            (Self.cursor(onDemand: 0), "55% used"),
            (Self.llmProxy, "40% left · 2/3 keys · 1,500 req · 90,000 tok · ≈$2.00"),
        ]
        for (result, text) in lines {
            XCTAssertEqual(result.usage.status_text, text)
            LocaleOverrideStore.shared.set("en")
            XCTAssertEqual(L10n.providers.localizedStatusText(text), text)
        }
        let translated: [String: [String]] = [
            "zh-Hans": ["已使用 $19.00/$50.00", "余额：$15.00 · 已使用 $5.00/$20.00", "已使用 55% · 按量付费：$12.34",
                        "剩余 40% · 2/3 个密钥 · 1,500 次请求 · 90,000 token · ≈$2.00"],
            "zh-Hant": ["已使用 $19.00/$50.00", "餘額：$15.00 · 已使用 $5.00/$20.00", "已使用 55% · 用量計費：$12.34",
                        "剩餘 40% · 2/3 個金鑰 · 1,500 次請求 · 90,000 token · ≈$2.00"],
            "ja": ["$19.00/$50.00 使用済み", "残高: $15.00 · $5.00/$20.00 使用済み", "55% 使用済み · 従量課金: $12.34",
                   "残り 40% · 2/3 キー · 1,500 リクエスト · 90,000 トークン · ≈$2.00"],
            "ko": ["$19.00/$50.00 사용됨", "잔액: $15.00 · $5.00/$20.00 사용됨", "55% 사용됨 · 종량제: $12.34",
                   "40% 남음 · 2/3 키 · 요청 1,500건 · 90,000 토큰 · ≈$2.00"],
            "es": ["$19.00/$50.00 usados", "Saldo: $15.00 · $5.00/$20.00 usados", "55% usado · Pago por uso: $12.34",
                   "40% restante · 2/3 claves · 1,500 solic. · 90,000 tokens · ≈$2.00"],
        ]
        let shown = [
            Self.openRouter, Self.perplexity(granted: 2_000, used: 500, balance: 1_500),
            Self.cursor(onDemand: 1_234), Self.llmProxy,
        ]
        for (locale, texts) in translated {
            LocaleOverrideStore.shared.set(locale)
            XCTAssertEqual(shown.map { L10n.providers.localizedStatusText($0.usage.status_text) }, texts, locale)
        }
    }

    /// The card draws the line where the function says so, inside its Quota section.
    func testTheCardDrawsTheLine() throws {
        let card = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("../CLI Pulse Bar/ProvidersTab.swift"),
            encoding: .utf8)
        XCTAssertTrue(card.contains("""
                            if showsQuota, ProviderCardUsage.showsOwnText(
                                provider, tierCount: detail.tiers.count,
                                collectorOutcome: state.collectorOutcomes[config.kind], showsCost: showCost) {
                                Text(L10n.providers.localizedStatusText(provider.status_text))
            """))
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

    /// The dashboard's rows add up to the figure above them. The account counts
    /// Claude's cache, the cards and the tile do not. (The Overview leaves out
    /// the row of a tool that is switched off; the tile holds its tokens.)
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
        state.adoptFetchedDailyUsage([Self.day()])
        try check(6_000, "with the account's daily rows")
    }

    /// Claude used on another Mac only: until the account's daily rows are
    /// here its card has no tokens for today, and the tile holds none of it.
    /// Nor does its row, instead of the account's count with the cache in it.
    func testARowHasNoTokensTheTileDoesNotHold() async throws {
        let account = #"""
            [{"provider":"Claude","today_usage":62000,"total_usage":62000,"estimated_cost_today":1.8,
              "estimated_cost":1.8,"estimated_cost_30_day":1.8},
             {"provider":"Codex","today_usage":1000,"total_usage":1000,"estimated_cost_today":0.2,
              "estimated_cost":0.2,"estimated_cost_30_day":0.2}]
            """#
        let payload = try await refresh(
            signedIn: true, results: [Self.claude()],
            log: [Self.entry("Codex", input: 900, output: 100, cost: 0.2)], account: account)
        let state = screen(payload, signedIn: true)

        func check(_ claude: Int?, _ when: String) throws {
            let dashboard = try XCTUnwrap(state.dashboard)
            let row = try XCTUnwrap(dashboard.provider_breakdown.first { $0.provider == "Claude" })
            let card = ProviderCardUsageBuilder.build(
                provider: "Claude", usage: state.providers.first { $0.provider == "Claude" },
                scanEntries: state.costUsageScanResult?.entries ?? [], cloudRows: state.dailyUsage, readsCloud: true)
            XCTAssertEqual(card.today.ioTokens, claude, when)
            XCTAssertEqual(row.usage, claude ?? 0, when)
            // Not "0", which nobody counted: the card's dash, and its cost.
            XCTAssertEqual(
                OverviewFormatters.providerUsageDetail(row),
                (claude.map(CostFormatter.formatUsage) ?? "—") + " · " + CostFormatter.format(1.8), when)
            XCTAssertEqual(dashboard.total_usage_today, 1_000 + (claude ?? 0), when)
            XCTAssertEqual(dashboard.provider_breakdown.reduce(0) { $0 + $1.usage }, dashboard.total_usage_today, when)
        }
        try check(nil, "the daily rows are not here yet")
        state.adoptFetchedDailyUsage(nil)
        try check(nil, "the daily rows could not be read")
        state.adoptFetchedDailyUsage([Self.day(input: 0, output: 0)])
        try check(nil, "only cached tokens")
        state.adoptFetchedDailyUsage([Self.day()])
        try check(6_000, "with the account's daily rows")

        // Nothing counted on this Mac: the tile is the account's, and the rows.
        let uncounted = try await refresh(signedIn: true, results: [Self.claude()], account: account)
        let dashboard = try XCTUnwrap(screen(uncounted, signedIn: true).dashboard)
        XCTAssertEqual(dashboard.provider_breakdown.map(\.usage), [62_000, 1_000])
        XCTAssertEqual(dashboard.total_usage_today, uncounted.dashboard.total_usage_today)
    }

    /// The rows as the Overview draws them, and that they add up to the two
    /// figures above them.
    private func drawnRows(_ state: AppState, _ when: String) throws -> [String] {
        let dashboard = try XCTUnwrap(state.dashboard)
        let rows = dashboard.provider_breakdown
        XCTAssertEqual(rows.reduce(0) { $0 + $1.usage }, dashboard.total_usage_today, when)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.estimated_cost }, dashboard.total_estimated_cost_today, accuracy: 1e-9, when)
        let ranked = OverviewFormatters.rankedProviderBreakdown(rows, enabledNames: Set(rows.map(\.provider)))
        return ranked.map {
            let bar = Int((OverviewFormatters.providerUsageBarFraction($0, in: ranked) * 100).rounded())
            return "\($0.provider) \(OverviewFormatters.providerUsageDetail($0)) | \($0.cost_status) \(bar)%"
        }
    }

    /// Another Mac's Claude, of which the account's summary has nothing yet or
    /// does not even have a row: tokens and cost come with the daily rows. The
    /// row had the tokens only, "6K · $0.00" under a tile with its $1.80.
    func testARowHasTheCostOfItsCardWhenTheDailyRowsArrive() async throws {
        let codex = #"{"provider":"Codex","today_usage":1000,"total_usage":1000,"estimated_cost_today":0.45,"estimated_cost":0.45}"#
        for claude in [#"{"provider":"Claude","today_usage":0,"total_usage":0},"#, ""] {
            let payload = try await refresh(
                signedIn: true, results: [Self.claude(), Self.openRouter],
                log: [Self.entry("Codex", input: 900, output: 100, cost: 0.45)], account: "[\(claude)\(codex)]")
            let state = screen(payload, signedIn: true)
            XCTAssertEqual(try drawnRows(state, "first"), ["Codex 1K · $0.45 | Estimated 100%"])
            state.adoptFetchedDailyUsage([Self.day(), Self.day("Codex", input: 900, cached: 0, output: 100, cost: 0.45)])
            XCTAssertEqual(
                try drawnRows(state, "with the daily rows"),
                ["Claude 6K · $1.80 | Estimated 100%", "Codex 1K · $0.45 | Estimated 25%"])
            // A card without a cost of its own leaves its row as it was.
            let other = try XCTUnwrap(state.dashboard?.provider_breakdown.first { $0.provider == "OpenRouter" })
            XCTAssertEqual(other.estimated_cost, 0)
            XCTAssertEqual(other.cost_status, "Unavailable")
        }
    }

    /// The tile and the rows start from what the refresh brought each time: the
    /// daily rows it began with were an earlier one's, and are gone now.
    func testNothingCountedAnyMoreShowsTheAccountsFiguresAgain() async throws {
        let payload = try await refresh(
            signedIn: true, results: [Self.claude()], log: [Self.entry("Codex", daysAgo: 3)],
            account: #"""
            [{"provider":"Claude","today_usage":62000,"total_usage":62000,"estimated_cost_today":1.8,"estimated_cost":1.8},
             {"provider":"Codex","today_usage":0,"total_usage":3200,"estimated_cost_today":0,"estimated_cost":1.5}]
            """#, accountTotals: #"{"today_usage":62000,"today_cost":1.8}"#)
        let state = screen(payload, signedIn: true, dailyUsage: [
            Self.day("Codex", input: 900, cached: 0, output: 100, cost: 0.45)])
        XCTAssertEqual(
            try drawnRows(state, "with the earlier daily rows"),
            ["Claude — · $1.80 | Estimated 100%", "Codex 1K · $0.45 | Estimated 25%"])

        // The refresh's own read of them, which finds none.
        for read in state.readsAfterRefresh { await read.value }
        XCTAssertEqual(state.dailyUsage.count, 0, "control: they were read again")
        XCTAssertEqual(try drawnRows(state, "without"), ["Claude 62K · $1.80 | Estimated 100%"])
        XCTAssertEqual(state.dashboard?.total_usage_today, 62_000)

        // Nor does the earlier dashboard come back when an answer without rows
        // arrives after Demo was entered, or after the sign-out.
        let demo = DemoDataProvider.generate()
        state.applyDemoData(demo)
        XCTAssertEqual(state.dashboard?.active_sessions, demo.dashboard.active_sessions)
        let demoRows = try drawnRows(state, "Demo")
        state.adoptFetchedDailyUsage([])
        XCTAssertEqual(state.dashboard?.active_sessions, demo.dashboard.active_sessions, "Demo's")
        XCTAssertEqual(try drawnRows(state, "Demo, after the late read"), demoRows)
        state.applySignedOutState()
        XCTAssertNil(state.dashboard)
        state.adoptFetchedDailyUsage([])
        XCTAssertNil(state.dashboard, "signed out")
    }

    /// The account has nothing yet, so the tile stands on this Mac's logs alone.
    /// A rescan that finds nothing, or nothing of today, leaves the rows to the
    /// refresh that follows it, and the tile with them.
    func testARescanThatFindsNothingLeavesTheTileWithTheRows() async throws {
        let state = screen(try await refresh(signedIn: true, results: [Self.claude()], log: [Self.entry()]), signedIn: true)
        let drawn = ["Claude 3.2K · $1.50 | Estimated 100%"]
        XCTAssertEqual(try drawnRows(state, "found"), drawn)
        state.publishScanFirst(CostUsageScanResult(entries: [Self.entry(daysAgo: 3)]))
        XCTAssertEqual(try drawnRows(state, "nothing of today"), drawn)
        state.publishScanFirst(CostUsageScanResult(entries: []))
        XCTAssertEqual(try drawnRows(state, "nothing"), drawn)
        XCTAssertNil(state.costUsageScanResult, "control")
    }

    // MARK: - Cards for a status alone

    /// The source each card of a signed-in Mac names.
    private func sources(_ payload: DataRefreshManager.RefreshPayload) -> [String: SourceType] {
        Dictionary(uniqueKeysWithValues: screen(payload, signedIn: true).providerDetails.map {
            ($0.provider.provider, $0.sourceType)
        })
    }

    /// Signed in and paired, a tool that only reports a status had no card.
    func testAStatusAloneIsACardWhereTheAccountHasNoRow() async throws {
        let none = try await refresh(signedIn: true, results: [Self.ollama, Self.mistral])
        XCTAssertEqual(none.providers.map(\.provider), ["Mistral", "Ollama"])
        XCTAssertEqual(none.providers.map(\.status_text), ["€1.2345 this month · 1,234 tokens", "1 running, 2 installed"])
        XCTAssertEqual(none.locallySupplementedProviders, ["Mistral", "Ollama"])
        XCTAssertEqual(none.dashboard.total_usage_today, 0)
        // Nothing on the card is the account's: not "Cloud + this Mac".
        XCTAssertEqual(sources(none), ["Mistral": .local, "Ollama": .local])

        // What an older helper sent for it is no data.
        let placeholder = try await refresh(
            signedIn: true, results: [Self.ollama], account: #"[{"provider":"Ollama","quota":100,"remaining":100}]"#)
        XCTAssertEqual(placeholder.providers.map(\.status_text), ["1 running, 2 installed"])
        XCTAssertNil(placeholder.providers.first?.quota)
        XCTAssertEqual(sources(placeholder), ["Ollama": .local])

        // A row with something in it is the account's.
        let real = try await refresh(
            signedIn: true, results: [Self.ollama],
            account: #"[{"provider":"Ollama","quota":100,"remaining":40}]"#)
        XCTAssertEqual(real.providers.map(\.remaining), [40])
        XCTAssertEqual(real.providers.map(\.status_text), ["Operational"])
        XCTAssertEqual(real.locallySupplementedProviders, [])
        XCTAssertEqual(sources(real), ["Ollama": .api])

        // Nothing of it is sent as a quota. Control: a balance is.
        XCTAssertEqual(try quotasSent(), [])
        let balances = try await refresh(
            signedIn: true, results: [Self.ollama, Self.openRouter, PoeCollector.buildResult(1_000)])
        XCTAssertEqual(try quotasSent(), ["OpenRouter", "Poe"])
        XCTAssertEqual(sources(balances), ["Ollama": .local, "OpenRouter": .merged, "Poe": .merged])
    }

    /// What the card shows does not say whose it is: a balance is sent to the
    /// account, a status with a window or without a limit is not.
    func testTheSourceGoesByWhatIsSentNotByWhatIsShown() async throws {
        let glm = GLMCollector().buildResult(.init(modelCount: 0, balance: 50, currency: "CNY"))
        let volcano = VolcanoEngineCollector().buildResult(.init(modelCount: 4, quota: 0, remaining: 0, endTime: nil))
        let codebuff = CodebuffCollector.buildResult(
            usage: .init(remaining: 12), subscription: .init(weeklyUsed: 30, weeklyLimit: 100))
        let first = try await refresh(signedIn: true, results: [glm, volcano, codebuff])
        XCTAssertEqual(try quotasSent(), ["GLM"])
        XCTAssertEqual(sources(first), ["GLM": .merged, "Volcano Engine": .local, "Codebuff": .local])

        // The account has the balance by the next refresh. The helper reads a
        // limit where the app itself got no more than a status.
        let limit = VolcanoEngineCollector().buildResult(.init(modelCount: 0, quota: 100, remaining: 40, endTime: nil))
        let next = try await refresh(
            signedIn: true, results: [glm, volcano], helper: [limit],
            account: #"[{"provider":"GLM","quota":null,"remaining":0}]"#)
        XCTAssertEqual(next.providers.first { $0.provider == "Volcano Engine" }?.remaining, 40)
        XCTAssertEqual(sources(next), ["GLM": .merged, "Volcano Engine": .merged])

        // The next account's cards are not this one's.
        let state = screen(first, signedIn: true)
        XCTAssertEqual(state.statusOnlyProviders, ["Volcano Engine", "Codebuff"])
        state.applySignedOutState()
        XCTAssertEqual(state.statusOnlyProviders, [])
    }

    /// A card kept for the reason it has no figures is this Mac's alone. One
    /// whose usage is in this Mac's logs is not: that is sent, for each of the
    /// 30 days.
    func testACardKeptForItsReasonIsThisMacs() async throws {
        let unread: KeyValuePairs<ProviderKind, CollectorOutcome> = [
            .codex: .notReady(.loginExpired), .gemini: .notReady(.antigravityNotShown)]
        let nothingRead = try await refresh(signedIn: true, results: [], unread: unread)
        XCTAssertEqual(sources(nothingRead), ["Codex": .local, "Gemini": .local])
        XCTAssertEqual(try quotasSent(), [])

        for daysAgo in [0, 10] {
            let logged = try await refresh(
                signedIn: true, results: [], unread: unread, log: [Self.entry("Codex", daysAgo: daysAgo)])
            XCTAssertEqual(sources(logged), ["Codex": .merged, "Gemini": .local], "\(daysAgo) days ago")
        }
        let known = try await refresh(
            signedIn: true, results: [], unread: unread, account: #"[{"provider":"Codex","quota":100,"remaining":40}]"#)
        XCTAssertEqual(sources(known), ["Codex": .api, "Gemini": .local])
    }

    /// What was measured first stands: a status is not put over it, and a
    /// limit read after it is.
    func testAStatusDoesNotReplaceALimit() {
        let limit = Self.claude()
        let status = CollectorResult(usage: row("Connected", metadata: nil, quota: nil, of: "Claude"), dataKind: .statusOnly)
        for local in [[limit, status], [status, limit]] {
            let (merged, _) = DataRefreshManager.mergeCloudWithLocal(cloud: [], local: local)
            XCTAssertEqual(merged.map(\.remaining), [53])
            XCTAssertEqual(merged.map(\.status_text), ["47% used"])
        }
    }

    /// On the free plan such a card counts as a tool in use by its key only.
    func testACardForAStatusCountsByItsCredentials() {
        let shown = [Self.ollama, Self.mistral].map(\.withoutVendorTotals.usage)
        let outcomes: [ProviderKind: CollectorOutcome] = [.ollama: .producedData, .mistral: .producedData]
        func count(_ configs: [ProviderConfig]) -> Int {
            DataRefreshManager.activeProviderCount(
                providers: shown, providerConfigs: configs, collectorOutcomes: outcomes)
        }
        let ollama = ProviderConfig(kind: .ollama)
        var mistral = ProviderConfig(kind: .mistral)
        XCTAssertEqual(count([ollama, mistral]), 0)
        mistral.manualCookieHeader = "sample"
        XCTAssertEqual(count([ollama, mistral]), 1)
    }
}
#endif
