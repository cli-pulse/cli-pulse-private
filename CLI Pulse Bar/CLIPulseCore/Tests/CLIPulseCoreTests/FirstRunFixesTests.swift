import XCTest
@testable import CLIPulseCore

/// v1.59 (59-15): the first-run fixes for a Mac whose session logs are read
/// but whose quota collectors are not ready, the case where the App Store
/// build's October installs stalled.
///
/// - F1: a provider with log rows in the rolling week and no row of its own
///   gets one from the scan, so its usage and its collector's not-ready reason
///   have a card to appear on (`DataRefreshManager.localDisplayProviders`).
/// - F3: every tab asks for the folder through the one setup card (1.65; a
///   banner before).
/// - F4: no "No AI tools detected" beside log rows or while a log folder may not be read
///   (`OverviewOptionalCardsTests` holds the producer's truth table).
/// - F5: no "collecting locally" card after "Not now".
///
/// Runs in Simplified Chinese: the one string these paths produce is resolved
/// when it is made, and under English a broken lookup still passes. No
/// `AppState`: constructing one walks into a real keychain read.
final class FirstRunFixesTests: XCTestCase {

    private var savedOverride: String?

    override func setUp() {
        super.setUp()
        savedOverride = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("zh-Hans")
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedOverride)
        super.tearDown()
    }

    // MARK: - Fixtures

    /// A fixed noon, so "today" and "six days ago" are the days they say.
    private static let now: Date = {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 10; parts.day = 21; parts.hour = 12
        return Calendar.current.date(from: parts)!
    }()

    private static func day(_ offset: Int) -> String {
        DateRange.ymd(Calendar.current.date(byAdding: .day, value: offset, to: now)!)
    }

    private static func entry(_ day: String, _ provider: String,
                              input: Int, cached: Int = 0, output: Int,
                              cost: Double?) -> CostUsageScanResult.DailyEntry {
        .init(date: day, provider: provider, model: "model-\(provider.lowercased())",
              inputTokens: input, cachedTokens: cached, outputTokens: output, costUSD: cost)
    }

    private static let allKinds = Set(ProviderKind.allCases)

    /// What a quota collector returns: a utilization row with tiers.
    private static func collectorRow(_ kind: ProviderKind) -> ProviderUsage {
        ProviderUsage(
            provider: kind.rawValue, today_usage: 40, week_usage: 12,
            estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: 100, remaining: 60,
            tiers: [TierDTO(name: "5h", quota: 100, remaining: 60, windowMinutes: 300)],
            status_text: "40% used", trend: [], recent_sessions: [], recent_errors: [],
            metadata: ProviderMetadata(display_name: kind.rawValue, category: "cloud"))
    }

    /// What `LocalScanner` makes of a running CLI (Developer ID only).
    private static func processRow(_ kind: ProviderKind) -> ProviderUsage {
        ProviderUsage(
            provider: kind.rawValue, today_usage: 0, week_usage: 0,
            estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: nil, remaining: nil,
            status_text: CollectorStatusText.activeSessions(1),
            trend: [], recent_sessions: [], recent_errors: [], metadata: nil)
    }

    // MARK: - F1: scan-backed provider rows

    /// The stall itself: logs read, no collector ready, no process running
    /// (the App Store sandbox denies the process list). The provider gets a
    /// row with this Mac's tokens and cost, and no quota it does not have.
    func testAProviderWithLogRowsAndNoRowOfItsOwnGetsOneFromTheScan() throws {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Claude", input: 1_000, cached: 50_000, output: 200, cost: 1.50),
            Self.entry(Self.day(-3), "Claude", input: 4_000, output: 800, cost: 6.00),
        ])
        let providers = DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: scan,
            enabledKinds: Self.allKinds, now: Self.now)

        XCTAssertEqual(providers.map(\.provider), ["Claude"], "the scan's rows found no card to appear on")
        let claude = try XCTUnwrap(providers.first)
        XCTAssertEqual(claude.today_usage, 1_200, "today is the scan's input + output, cache excluded")
        XCTAssertEqual(claude.week_usage, 6_000)
        XCTAssertEqual(claude.estimated_cost_today, 1.50, accuracy: 1e-9)
        XCTAssertEqual(claude.estimated_cost_week, 7.50, accuracy: 1e-9)
        XCTAssertEqual(claude.cost_status_today, "Estimated")
        XCTAssertNil(claude.quota, "a row read from logs claims a quota")
        XCTAssertNil(claude.remaining)
        XCTAssertTrue(claude.tiers.isEmpty)
        XCTAssertEqual(claude.metadata?.supports_quota, true,
                       "the card no longer says the quota is unavailable for a quota provider")
    }

    /// A collector's row always wins: its quota and tiers stay, the scan only
    /// prices it (as before 1.59), and the provider is not listed twice.
    func testACollectorRowWinsOverTheScan() throws {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Codex", input: 3_000, output: 300, cost: 2.25),
            Self.entry(Self.day(0), "Claude", input: 1_000, output: 100, cost: 1.00),
        ])
        let providers = DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [Self.collectorRow(.codex)], scan: scan,
            enabledKinds: Self.allKinds, now: Self.now)

        XCTAssertEqual(providers.map(\.provider).sorted(), ["Claude", "Codex"])
        let codex = try XCTUnwrap(providers.first { $0.provider == "Codex" })
        XCTAssertEqual(codex.quota, 100, "the scan replaced the collector's row")
        XCTAssertEqual(codex.remaining, 60)
        XCTAssertEqual(codex.tiers.count, 1)
        XCTAssertEqual(codex.today_usage, 3_300, "today's tokens are the scan's, with a quota beside them too")
        XCTAssertEqual(codex.estimated_cost_today, 2.25, accuracy: 1e-9, "the scan no longer prices the row")
    }

    /// Developer ID: a running CLI's process row has no figures, so it does not
    /// hide the ones in its logs. Without logs it is the provider's row.
    func testTheScanWinsOverAProcessRow() throws {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Claude", input: 1_000, output: 100, cost: 1.00),
        ])
        let providers = DataRefreshManager.localDisplayProviders(
            processRows: [Self.processRow(.claude), Self.processRow(.codex)], collectorRows: [], scan: scan,
            enabledKinds: Self.allKinds, now: Self.now)

        XCTAssertEqual(providers.map(\.provider), ["Claude", "Codex"])
        let claude = try XCTUnwrap(providers.first)
        XCTAssertEqual(claude.today_usage, 1_100, "a running CLI hid its own tokens")
        XCTAssertEqual(claude.estimated_cost_today, 1.00, accuracy: 1e-9)
        let codex = try XCTUnwrap(providers.last)
        XCTAssertEqual(codex.status_text, CollectorStatusText.activeSessions(1))
        XCTAssertEqual(codex.today_usage, 0)
    }

    /// Collector, log scan, process, and the empty row of a kept card only
    /// where none of the three has the provider.
    func testEachSourceIsShownBeforeTheNextAndTheKeptCardLast() throws {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Codex", input: 3_000, output: 300, cost: 2.25),
        ])
        func codex(process: Bool, collector: Bool, scan: CostUsageScanResult?) throws -> ProviderUsage {
            let rows = DataRefreshManager.localDisplayProviders(
                processRows: process ? [Self.processRow(.codex)] : [],
                collectorRows: collector ? [Self.collectorRow(.codex)] : [],
                scan: scan, enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now)
            XCTAssertEqual(rows.map(\.provider), ["Codex"])
            return try XCTUnwrap(rows.first)
        }
        XCTAssertEqual(try codex(process: true, collector: true, scan: scan).quota, 100)
        let fromLogs = try codex(process: true, collector: false, scan: scan)
        XCTAssertNil(fromLogs.quota)
        XCTAssertEqual(fromLogs.today_usage, 3_300)
        XCTAssertEqual(try codex(process: true, collector: false, scan: nil).status_text,
                       CollectorStatusText.activeSessions(1), "the empty row replaced the running session's")
        XCTAssertEqual(try codex(process: false, collector: false, scan: nil).status_text, "")
    }

    /// The rolling week: rows six days back count, rows older do not (the
    /// cost scan reads 30 days; a provider unused for a week is not shown).
    func testOnlyTheRollingWeekMakesARow() throws {
        let old = CostUsageScanResult(entries: [
            Self.entry(Self.day(-10), "Codex", input: 5_000, output: 500, cost: 3.00),
        ])
        XCTAssertTrue(DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: old,
            enabledKinds: Self.allKinds, now: Self.now).isEmpty,
            "a provider last used ten days ago got a row")

        let sixDaysBack = CostUsageScanResult(entries: [
            Self.entry(Self.day(-6), "Codex", input: 5_000, output: 500, cost: 3.00),
        ])
        let codex = try XCTUnwrap(DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: sixDaysBack,
            enabledKinds: Self.allKinds, now: Self.now).first)
        XCTAssertEqual(codex.provider, "Codex")
        XCTAssertEqual(codex.today_usage, 0)
        XCTAssertEqual(codex.week_usage, 5_500)
        XCTAssertEqual(codex.estimated_cost_today, 0)
        XCTAssertEqual(codex.estimated_cost_week, 3.00, accuracy: 1e-9)
    }

    /// A provider the user switched off, or the free plan's limit did, gets no
    /// row, so the plan-limit migration cannot count it back in; and only the
    /// scanned providers can gain one, so it counts at most two more.
    func testASwitchedOffProviderGetsNoRowAndOnlyScannedOnesCan() {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Claude", input: 1_000, output: 100, cost: 1.00),
            Self.entry(Self.day(0), "Codex", input: 1_000, output: 100, cost: 1.00),
            Self.entry(Self.day(0), "NotAProvider", input: 1_000, output: 100, cost: 1.00),
        ])
        let claudeOff = DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: scan,
            enabledKinds: Self.allKinds.subtracting([.claude]), now: Self.now)
        XCTAssertEqual(claudeOff.map(\.provider), ["Codex"], "a switched-off provider came back from its logs")

        let configs = ProviderKind.allCases.map { ProviderConfig(kind: $0, isEnabled: $0 != .claude) }
        let active = AppState.activeKindsForMigrationBanner(providers: claudeOff, providerConfigs: configs)
        XCTAssertEqual(active, [.codex])

        let allOn = DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: scan,
            enabledKinds: Self.allKinds, now: Self.now)
        XCTAssertEqual(Set(allOn.map(\.provider)), ["Claude", "Codex"])
    }

    /// 1.65: the cloud route's rows. What the cloud or a collector has wins,
    /// is not doubled and keeps its order; the logs add what is missing.
    func testTheCloudRowsGainOnlyWhatIsMissing() throws {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(0), "Codex", input: 3_000, output: 300, cost: 2.25),
            Self.entry(Self.day(0), "Claude", input: 1_000, output: 100, cost: 1.00),
            Self.entry(Self.day(-9), "Gemini", input: 1_000, output: 100, cost: 1.00),
        ])
        let cloud = [Self.collectorRow(.codex)]
        let rows = DataRefreshManager.withScanBackedRows(
            cloud, scan: scan, enabledKinds: Self.allKinds, now: Self.now)
        XCTAssertEqual(rows.map(\.provider), ["Claude", "Codex"], "sorted by today's usage, as the cloud's are")
        XCTAssertEqual(rows.last?.quota, 100)
        XCTAssertEqual(rows.last?.today_usage, 40)

        let both = [Self.collectorRow(.gemini), Self.collectorRow(.codex), Self.collectorRow(.claude)]
        XCTAssertEqual(
            DataRefreshManager.withScanBackedRows(both, scan: scan, enabledKinds: Self.allKinds, now: Self.now)
                .map(\.provider),
            ["Gemini", "Codex", "Claude"], "nothing to add, and the rows were touched")
    }

    /// No scan, no rows: nothing is invented.
    func testNoScanAddsNothing() {
        XCTAssertTrue(DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: nil,
            enabledKinds: Self.allKinds, now: Self.now).isEmpty)
        XCTAssertTrue(DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: CostUsageScanResult(entries: []),
            enabledKinds: Self.allKinds, now: Self.now).isEmpty)
    }

    // MARK: - 1.67: a card kept for its reason

    /// Codex's sign-in has expired: Codex has not run for days, so nothing in
    /// this week's logs brings its card back, and only the card says why.
    func testAWaitingCodexKeepsItsCard() throws {
        XCTAssertTrue(CollectorOutcome.notReady(.loginExpired).keepsTheCard)
        XCTAssertFalse(CollectorOutcome.notReady(.missingCredentials).keepsTheCard)
        XCTAssertFalse(CollectorOutcome.producedData.keepsTheCard)

        let old = CostUsageScanResult(entries: [
            Self.entry(Self.day(-10), "Codex", input: 5_000, output: 500, cost: 3.00),
        ])
        for scan in [old, nil] {
            let local = DataRefreshManager.localDisplayProviders(
                processRows: [], collectorRows: [Self.collectorRow(.claude)], scan: scan,
                enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now)
            let cloud = DataRefreshManager.withScanBackedRows(
                [Self.collectorRow(.claude)], scan: scan,
                enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now)
            for rows in [local, cloud] {
                XCTAssertEqual(rows.map(\.provider), ["Claude", "Codex"], "no card is left to say what Codex waits for")
                let codex = try XCTUnwrap(rows.last)
                XCTAssertNil(codex.quota)
                XCTAssertTrue(codex.tiers.isEmpty)
                XCTAssertEqual(codex.week_usage, 0)
            }
        }
    }

    /// A row with figures is not replaced by the empty one, nor doubled.
    func testAKeptKindThatHasARowKeepsThatRow() {
        let scan = CostUsageScanResult(entries: [
            Self.entry(Self.day(-6), "Codex", input: 5_000, output: 500, cost: 3.00),
        ])
        for rows in [
            DataRefreshManager.localDisplayProviders(
                processRows: [], collectorRows: [], scan: scan,
                enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now),
            DataRefreshManager.withScanBackedRows(
                [], scan: scan, enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now),
        ] {
            XCTAssertEqual(rows.map(\.week_usage), [5_500])
        }
        let cloud = DataRefreshManager.withScanBackedRows(
            [Self.collectorRow(.codex)], scan: nil, enabledKinds: Self.allKinds, keptKinds: [.codex], now: Self.now)
        XCTAssertEqual(cloud.map(\.quota), [100])
    }

    func testAKeptKindThatIsSwitchedOffGetsNoCard() {
        let enabled = Self.allKinds.subtracting([.codex])
        XCTAssertTrue(DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: nil,
            enabledKinds: enabled, keptKinds: [.codex], now: Self.now).isEmpty)
        XCTAssertTrue(DataRefreshManager.withScanBackedRows(
            [], scan: nil, enabledKinds: enabled, keptKinds: [.codex], now: Self.now).isEmpty)
    }

    #if os(macOS)
    /// The same through a local refresh, and "No AI tools detected" is not
    /// said beside it.
    @MainActor
    func testALocalRefreshShowsAWaitingCodex() async throws {
        XCTAssertTrue(DataRefreshManager.foundATool([.codex: .notReady(.loginExpired)]))
        let payload = try await Self.localRefreshPayload(
            costEntries: [], configs: [ProviderConfig(kind: .codex)], outcome: .notReady(.loginExpired))
        XCTAssertEqual(payload.providers.map(\.provider), ["Codex"])
        XCTAssertEqual(payload.dashboard.risk_signals, [])
    }

    // MARK: - F1 + F4 through a local refresh

    /// The App Store first run end to end: signed out, scan consent given, no
    /// collector ready, Claude Code's logs read. The payload shows Claude with
    /// its cost, and no "No AI tools detected".
    @MainActor
    func testALocalRefreshShowsTheLogsProviderAndNoNoAIToolsSignal() async throws {
        let today = DateRange.ymd(Date())
        let payload = try await Self.localRefreshPayload(
            costEntries: [Self.entry(today, "Claude", input: 1_000, output: 200, cost: 1.50)],
            configs: [ProviderConfig(kind: .claude), ProviderConfig(kind: .codex)])

        XCTAssertEqual(payload.providers.map(\.provider), ["Claude"])
        XCTAssertEqual(payload.providers.first?.today_usage, 1_200)
        XCTAssertEqual(payload.dashboard.provider_breakdown.map(\.provider), ["Claude"],
                       "the Overview's Provider Usage card still has no row")
        XCTAssertEqual(payload.dashboard.risk_signals, [], "a provider is on screen and the hint says no AI tools")
    }

    /// Logs read for a provider switched off: no row, and still no "No AI
    /// tools detected", because the logs were read.
    @MainActor
    func testALocalRefreshWithLogsForASwitchedOffProviderRaisesNoSignal() async throws {
        let today = DateRange.ymd(Date())
        let payload = try await Self.localRefreshPayload(
            costEntries: [Self.entry(today, "Claude", input: 1_000, output: 200, cost: 1.50)],
            configs: [ProviderConfig(kind: .claude, isEnabled: false)])

        XCTAssertTrue(payload.providers.isEmpty)
        XCTAssertEqual(payload.dashboard.risk_signals, [])
    }

    /// The positive control for the two above: with nothing read at all, the
    /// refresh still raises the signal, in Chinese.
    @MainActor
    func testALocalRefreshThatFoundNothingStillRaisesTheSignalInChinese() async throws {
        let payload = try await Self.localRefreshPayload(
            costEntries: [], configs: [ProviderConfig(kind: .claude)])

        XCTAssertTrue(payload.providers.isEmpty)
        XCTAssertEqual(payload.dashboard.risk_signals, [L10n.dashboard.noAiToolsDetected])
        let signal = try XCTUnwrap(payload.dashboard.risk_signals.first)
        XCTAssertNil(signal.range(of: "[A-Za-z]{3,}", options: .regularExpression),
                     "English words in the Chinese risk signal: \(signal)")
    }

    /// 1.65: a tool that was found and shows nothing yet is named by "Finish
    /// setup" on the same page. A Mac without tools still gets the hint.
    @MainActor
    func testAToolThatWasFoundRaisesNoSignal() async throws {
        for (kind, outcome, found) in [
            (.claude, .notReady(.keychainApprovalNeeded), true),
            (.claude, .notReady(.keychainDenied), true),
            (.claude, .failed(.auth), true),
            (.codex, .notReady(.missingCredentials), true),
            (.codex, .failed(.network), true),
            (.gemini, .notReady(.missingCredentials), true),
            (.gemini, .failed(.retired), true),
            (.claude, .notReady(.missingCredentials), false),
            (.codex, .notReady(.notInstalled), false),
            (.gemini, .notReady(.notInstalled), false),
            (.cursor, .failed(.auth), false),
            (.cursor, .notReady(.missingCredentials), false),
        ] as [(ProviderKind, CollectorOutcome, Bool)] {
            let payload = try await Self.localRefreshPayload(
                costEntries: [], configs: [ProviderConfig(kind: kind)], outcome: outcome)
            XCTAssertTrue(payload.providers.isEmpty, "control")
            XCTAssertEqual(payload.dashboard.risk_signals, found ? [] : [L10n.dashboard.noAiToolsDetected],
                           "\(kind) \(outcome)")
        }
    }

    @MainActor
    private static func localRefreshPayload(
        costEntries: [CostUsageScanResult.DailyEntry],
        configs: [ProviderConfig],
        outcome: CollectorOutcome? = nil
    ) async throws -> DataRefreshManager.RefreshPayload {
        let manager = DataRefreshManager(
            api: APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon"),
            localRuntime: .recording(
                LocalRuntimeRecorder(), costEntries: costEntries,
                collectorPass: AccountCollectorPass(runs: outcome.map { outcome in
                    configs.map { AccountCollectorRun(config: $0, outcome: outcome, scopedResult: nil) }
                } ?? [])))
        let box = PayloadBox()
        await manager.refreshAll(
            context: DataRefreshManager.Context(
                isAuthenticated: false, isDemoMode: false, isPaired: false, isLoading: false,
                notificationsEnabled: false, sessionQuotaNotificationsEnabled: true,
                authenticatedUserID: "", providerConfigs: configs, providers: [],
                maxProviders: 100, currentTierName: "Free", tierResolutionState: .resolvedConfirmed,
                isLocalMode: true, localScanConsent: .granted, localScanConsentV2: .undecided),
            callbacks: DataRefreshManager.Callbacks(
                isAuthenticated: { false },
                setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { box.payload = $0 },
                sendNotification: { _ in }, afterRefresh: {}, handleTokenExpired: { _ in },
                activeSuppressedAlertIDs: { [] }, setNeedsFolderAccess: { _ in }, setScanVerdict: { _ in }, publishScanFirst: { _ in },
                setCollectorOutcomes: { _ in }))
        return try XCTUnwrap(box.payload, "the local refresh published no payload")
    }

    private final class PayloadBox {
        var payload: DataRefreshManager.RefreshPayload?
    }
    #endif

    // MARK: - F1: display only

    /// 1.65: the cloud route shows the scan-backed rows too, and uploads none
    /// of them either.
    func testTheCloudRefreshUploadsNothingFromTheDisplayList() throws {
        let code = Self.codeOnly(try String(
            contentsOf: Self.coreRoot.appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8))
        let start = try XCTUnwrap(code.range(of: "private func refreshCloud(context: Context, callbacks: Callbacks) async"))
        let end = try XCTUnwrap(code.range(of: "func startRefreshLoop(", range: start.upperBound..<code.endIndex))
        let body = String(code[start.upperBound..<end.lowerBound])
        XCTAssertTrue(body.contains("let shownProviders = Self.withScanBackedRows("))
        XCTAssertEqual(try Self.uploadArguments(in: body, receiver: "localRuntime"), [
            "syncDailyUsage": "scanResult",
            "syncLegacyQuotas": "cloudOwnedLocalResults",
            "syncAccountQuotas": "cloudOwnedLocalProviderAccounts",
        ], "a cloud refresh's upload now reads something else; the scan-backed rows must stay display-only")
    }

    /// The first argument of each upload in `body`.
    private static func uploadArguments(in body: String, receiver: String) throws -> [String: String] {
        let write = try NSRegularExpression(pattern: receiver + #"\.(sync\w+)\(\s*(\w+)"#)
        var firstArguments: [String: String] = [:]
        for match in write.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard let name = Range(match.range(at: 1), in: body),
                  let argument = Range(match.range(at: 2), in: body) else { continue }
            firstArguments[String(body[name])] = String(body[argument])
        }
        return firstArguments
    }

    /// The scan-backed rows never reach an upload: inside `refreshLocal`, the
    /// three writes take the scan, the collector results and the provider
    /// accounts, never the display list `localDisplayProviders` returns.
    func testTheLocalRefreshUploadsNothingFromTheDisplayList() throws {
        let code = Self.codeOnly(try String(
            contentsOf: Self.coreRoot.appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8))
        // No ` {` in the anchor: the signature may gain a return type
        // (`async -> UploadOutcome`) without moving the body this reads.
        let start = try XCTUnwrap(code.range(of: "private func refreshLocal(context: Context, callbacks: Callbacks) async"),
                                  "refreshLocal was not found")
        let end = try XCTUnwrap(code.range(of: "nonisolated static func runCollectorPass(", range: start.upperBound..<code.endIndex),
                                "the end of refreshLocal was not found")
        let body = String(code[start.upperBound..<end.lowerBound])

        XCTAssertTrue(body.contains("let providers = Self.localDisplayProviders("),
                      "refreshLocal no longer builds its display list with localDisplayProviders")
        XCTAssertEqual(try Self.uploadArguments(in: body, receiver: "runtime"), [
            "syncDailyUsage": "costScanResult",
            "syncLegacyQuotas": "cloudOwnedCollectorResults",
            "syncAccountQuotas": "cloudOwnedProviderAccounts",
        ], "a local refresh's upload now reads something else; the scan-backed rows must stay display-only")
    }

    // MARK: - F5: the local-mode card

    /// The card says usage is being collected; it shows only while the
    /// collection gate lets a signed-out local-mode refresh through, and (1.65)
    /// nothing is left to set up.
    func testTheLocalModeCardShowsOnlyWhileCollecting() {
        func shows(
            _ consent: LocalScanConsent, authenticated: Bool = false, localMode: Bool = true, setupPending: Bool = false
        ) -> Bool {
            LocalCollectionPolicy.showsLocalModeGuide(
                isAuthenticated: authenticated, isLocalMode: localMode, consent: consent, setupPending: setupPending)
        }
        XCTAssertTrue(shows(.granted))
        XCTAssertFalse(shows(.granted, setupPending: true), "without the folder nothing is collected")
        XCTAssertFalse(shows(.declined), "after \"Not now\" the card still says usage is being collected")
        XCTAssertFalse(shows(.undecided), "nothing is collected before the answer")
        XCTAssertFalse(shows(.granted, localMode: false))
        XCTAssertFalse(shows(.granted, authenticated: true), "a signed-in Mac is not in local mode")
    }

    /// 1.65: "Local scan is off", after "Not now", wherever the scan would run
    /// but for that answer: signed in too, where nothing said so.
    func testTheDeclinedCardIsDrawnSignedInToo() {
        func shows(_ consent: LocalScanConsent, authenticated: Bool, localMode: Bool, demo: Bool = false) -> Bool {
            LocalCollectionPolicy.showsDeclinedCard(
                isAuthenticated: authenticated, isLocalMode: localMode, isDemoMode: demo, consent: consent)
        }
        XCTAssertTrue(shows(.declined, authenticated: false, localMode: true))
        XCTAssertTrue(shows(.declined, authenticated: true, localMode: false))
        XCTAssertTrue(shows(.declined, authenticated: true, localMode: true))
        XCTAssertFalse(shows(.declined, authenticated: true, localMode: false, demo: true), "Demo reads nothing")
        XCTAssertFalse(shows(.declined, authenticated: false, localMode: false), "over the bare sign-in form")
        for consent in [LocalScanConsent.granted, .undecided] {
            XCTAssertFalse(shows(consent, authenticated: true, localMode: true), "\(consent)")
        }
    }

    // MARK: - Wiring (F3, F5; 1.65 A3)

    /// Source-level, because the views are out of this package's reach. Each
    /// tab that can be the first one a person sees draws the setup card once,
    /// under its own surface and above what it is about.
    func testTheSetupCardHasItsPlaceOnThreeTabs() throws {
        for (file, surface, below) in [
            ("OverviewTab", ".overview", ["LocalModeGuideCard()", "LocalScanDeclinedCard()", "metricsGrid(dash)"]),
            ("ProvidersTab", ".providers", ["costSummaryBar", "EmptyStateView("]),
            ("SettingsTab", ".settings", ["LocalScanDeclinedCard()", "if authState.isAuthenticated {"]),
        ] {
            let code = try Self.appCode("CLI Pulse Bar/\(file).swift")
            XCTAssertEqual(code.components(separatedBy: "MacSetupSection(").count - 1, 1, file)
            let section = try XCTUnwrap(code.range(of: "MacSetupSection(surface: \(surface))"), file)
            for view in below {
                let first = try XCTUnwrap(code.range(of: view), "\(file): \(view)")
                XCTAssertLessThan(section.lowerBound, first.lowerBound, "\(file): \(view) is above the setup card")
            }
        }
    }

    /// The local-mode card is drawn only under its rule, which waits for the
    /// setup card; the declined card under its own, on the Overview and in
    /// Settings; and signed in it reopens the question.
    func testTheTwoCardsOfTheAnswerAreDrawnUnderTheirRules() throws {
        let overview = try Self.appCode("CLI Pulse Bar/OverviewTab.swift").components(separatedBy: "\n")
        let cards = overview.indices.filter { overview[$0].contains("LocalModeGuideCard()") }
        XCTAssertEqual(cards.count, 1, "the Overview's local-mode card was not found once")
        for line in cards {
            let above = overview[max(0, line - 6)..<line]
            XCTAssertTrue(above.contains { $0.contains("LocalCollectionPolicy.showsLocalModeGuide(") }, """
                the Overview draws the local-mode card without LocalCollectionPolicy.showsLocalModeGuide just \
                above it, so it is back after "Not now"
                """)
            XCTAssertTrue(above.contains { $0.contains("setupPending: !state.setupRows(on: .overview") },
                          "the card says usage is being collected while the folder is still asked for")
        }

        for file in ["OverviewTab", "SettingsTab"] {
            let lines = try Self.appCode("CLI Pulse Bar/\(file).swift").components(separatedBy: "\n")
            let declined = lines.indices.filter { lines[$0].contains("LocalScanDeclinedCard()") }
            XCTAssertEqual(declined.count, 1, file)
            XCTAssertTrue(declined.allSatisfy {
                lines[$0 - 1].trimmingCharacters(in: .whitespaces) == "if state.showsLocalScanDeclined {"
            }, "\(file): the declined card is not under its rule")
        }
        let consent = Self.squeezed(try Self.appCode("CLI Pulse Bar/LocalScanConsentView.swift"))
        XCTAssertTrue(consent.contains(
            "if authState.isAuthenticated { Button(L10n.localScanConsent.chooseAgain) { state.chooseLocalScanAgain() }"))
        XCTAssertTrue(consent.contains("} else { Button(L10n.localScanConsent.start) { state.localScanConsent = .granted"))
    }

    /// 1.65: after "Not now" two tabs promised that using a tool would show
    /// something there.
    func testTheEmptyTabsSayThatTheScanIsOff() throws {
        let providers = Self.squeezed(try Self.appCode("CLI Pulse Bar/ProvidersTab.swift"))
        XCTAssertTrue(providers.contains("""
            title: L10n.providers.noProviders, subtitle: state.showsLocalScanDeclined \
            ? L10n.localScanConsent.declinedBody : L10n.providers.emptyHint )
            """))
        let sessions = Self.squeezed(try Self.appCode("CLI Pulse Bar/SessionsTab.swift"))
        XCTAssertTrue(sessions.contains("""
            private var emptyHint: String { state.showsLocalScanDeclined \
            ? L10n.localScanConsent.declinedBody : L10n.sessions.emptyHint }
            """))
        XCTAssertEqual(sessions.components(
            separatedBy: "title: L10n.sessions.noSessions, subtitle: emptyHint )").count - 1, 2)
    }

    /// The first ask says that the folder comes next, where it will.
    func testTheFirstAskSaysTheFolderComesNext() throws {
        let consent = Self.squeezed(try Self.appCode("CLI Pulse Bar/LocalScanConsentView.swift"))
        XCTAssertTrue(consent.contains("next: folderComesNext ? L10n.localScanConsent.filesFolderNext : nil"))
        XCTAssertTrue(consent.contains("""
            mode == .firstAsk && (asksForFolderNext \
            ?? CostUsageScanner.lacksEveryLogFolder(CostUsageScanner.logProvidersWithoutFolderAccess()))
            """), "not only on the first ask, or not from this Mac's grants")
    }

    /// One folder panel, as a sheet on the setup window, and what came of it is
    /// said. Up to 1.64 there were three, each run from the popover they close.
    func testEveryFolderIsAskedForThroughTheSetupWindow() throws {
        var panels: [String] = []
        for folder in ["CLIPulseCore/Sources", "CLI Pulse Bar", "CLIPulseHelper"] {
            let root = Self.appSourceRoot.appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let code = Self.codeOnly(try String(contentsOf: file, encoding: .utf8))
                XCTAssertFalse(code.contains("ScannerFolderAccessBanner"), file.lastPathComponent)
                guard code.contains("NSOpenPanel()") else { continue }
                panels.append(file.lastPathComponent)
                XCTAssertFalse(code.contains("panel.runModal()"), "\(file.lastPathComponent): it stops the main queue")
            }
        }
        // The other is the terminal's working folder, which uses `begin`.
        XCTAssertEqual(panels.sorted(), ["BookmarkManager.swift", "CLIPulseBarApp.swift"])

        let settings = Self.squeezed(Self.codeOnly(try String(
            contentsOf: Self.coreRoot.appendingPathComponent("Sources/CLIPulseCore/FolderAccessView.swift"),
            encoding: .utf8)))
        XCTAssertTrue(settings.contains("Button(L10n.folderAccess.grant) { choose(.directory(item.directory)) }"))
        XCTAssertTrue(settings.contains("Button { choose(.home) } label:"))
        XCTAssertEqual(settings.components(separatedBy: ".disabled(!mayAsk)").count - 1, 2,
                       "a button that does nothing after \"Not now\"")
        XCTAssertTrue(settings.contains("setup.chooseFolder(request, state.setupActions())"))
        XCTAssertTrue(try Self.appCode("CLI Pulse Bar/ProvidersTab.swift").contains(
            "MacSetupController.shared.chooseFolder(.directory(CodexResetCreditsFolder.directory), state.setupActions())"))
        XCTAssertTrue(try Self.appCode("CLI Pulse Bar/ProvidersTab.swift").contains(
            "CodexResetCreditsFolder.hasAccess || !state.setupInputs().mayReadThisMac"),
                      "the Codex card's link does nothing after \"Not now\"")
    }

    // MARK: - Source helpers

    /// The `CLIPulseCore` package root.
    private static var coreRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // CLIPulseCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // CLIPulseCore
    }

    /// `CLI Pulse Bar/`, which holds the app targets and `CLIPulseCore`.
    private static var appSourceRoot: URL {
        coreRoot.deletingLastPathComponent()
    }

    private static func appCode(_ path: String) throws -> String {
        codeOnly(try String(contentsOf: appSourceRoot.appendingPathComponent(path), encoding: .utf8))
    }

    /// One space for every run of white space.
    private static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whole-line comments dropped: comments name the symbols these scans
    /// look for.
    private static func codeOnly(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
