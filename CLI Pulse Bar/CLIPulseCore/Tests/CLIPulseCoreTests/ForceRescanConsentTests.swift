#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): the one rescan of this Mac's logs (`AppState.rescanLogs`).
///
/// Force Rescan and a folder grant in Settings read the logs after "Not now"
/// until 1.64, because they asked nobody. Every button goes through this one
/// function now, and it asks. What it finds is on screen at once, and a
/// refresh that began before it does not put its older scan back.
///
/// Signed out in local mode, with a stubbed network and an injected scan: no
/// keychain, no app group, no log file is read.
@MainActor
final class ForceRescanConsentTests: XCTestCase {

    private var savedConsent: [(String, Any?)] = []

    override func setUp() async throws {
        SessionRestoreStub.reset()
        SessionRestoreStub.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        savedConsent = [LocalScanConsentStore.key, LocalScanConsentStore.v2Key].map {
            ($0, UserDefaults.standard.object(forKey: $0))
        }
    }

    override func tearDown() async throws {
        SessionRestoreStub.reset()
        for (key, value) in savedConsent {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private let api = APIClient(
        token: "", supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
        session: SessionRestoreStub.session())

    private func state(
        consent: LocalScanConsent, signedIn: Bool = false, demo: Bool = false, live: Bool = true,
        manager: DataRefreshManager? = nil
    ) -> AppState {
        LocalScanConsentStore.save(consent)
        let state = AppState(
            runtimeEnvironment: live
                ? RefreshAfterSessionRestoreTests.refreshOnlyRuntime
                : .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(), api: api,
            dataRefreshManager: manager, performLaunchSetup: false)
        state.isAuthenticated = signedIn
        state.isLocalMode = !signedIn
        state.isDemoMode = demo
        state.providerConfigs = [ProviderConfig(kind: .claude), ProviderConfig(kind: .codex)]
        return state
    }

    private static func usage(_ provider: String = "Claude") -> CostUsageScanResult {
        CostUsageScanResult(entries: [
            .init(date: DateRange.ymd(Date()), provider: provider, model: "model",
                  inputTokens: 1_000, cachedTokens: 0, outputTokens: 200, costUSD: 1.5),
        ])
    }

    // MARK: - Who may be read

    func testTheLogsAreReadOnlyWhenTheAnswerAllowsIt() async {
        let refused = [
            ("declined, local mode", self.state(consent: .declined)),
            ("declined, signed in", self.state(consent: .declined, signedIn: true)),
            ("not answered, local mode", self.state(consent: .undecided)),
            ("Demo", self.state(consent: .granted, demo: true)),
            ("QA", self.state(consent: .granted, live: false)),
        ]
        for (name, state) in refused {
            var reads = 0
            let result = await state.rescanLogs { reads += 1; return Self.usage() }
            XCTAssertNil(result, name)
            XCTAssertEqual(reads, 0, "\(name): the logs were read")
            XCTAssertNil(state.costUsageScanResult, name)
            XCTAssertTrue(state.providers.isEmpty, name)
        }
        for (name, state) in [
            ("granted, local mode", self.state(consent: .granted)),
            ("signed in, not asked", self.state(consent: .undecided, signedIn: true)),
        ] {
            var reads = 0
            let result = await state.rescanLogs { reads += 1; return Self.usage() }
            XCTAssertEqual(reads, 1, name)
            XCTAssertEqual(result?.entries.count, 1, name)
        }
    }

    /// The answer can change while the logs are being read. What was read then
    /// is not shown.
    func testWhatWasReadIsNotShownAfterNotNowOrInDemo() async {
        let declined = self.state(consent: .granted)
        let first = await declined.rescanLogs { declined.localScanConsent = .declined; return Self.usage() }
        XCTAssertNil(first)
        XCTAssertNil(declined.costUsageScanResult)
        XCTAssertTrue(declined.providers.isEmpty)

        let demo = self.state(consent: .granted)
        let second = await demo.rescanLogs { demo.isDemoMode = true; return Self.usage() }
        XCTAssertNil(second)
        XCTAssertNil(demo.costUsageScanResult, "this Mac's logs were put into Demo")
    }

    /// A sign-out while the logs are being read: the signed-out screen has no
    /// dashboard, and the sign-out has just emptied it.
    func testARescanThatOutlivesASignOutFillsNoDashboard() async {
        let state = self.state(consent: .granted)
        await state.rescanLogs { state.isLocalMode = false; return Self.usage() }
        XCTAssertEqual(state.refreshRoute, .noOp, "control")
        XCTAssertTrue(state.providers.isEmpty)
        XCTAssertNil(state.dashboard)
        XCTAssertEqual(state.costSummary.todayTotal, 0)
    }

    /// No second way to re-read the logs, so none without the question.
    func testThereIsOneRescan() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = [package.appendingPathComponent("Sources"), package.deletingLastPathComponent().appendingPathComponent("CLI Pulse Bar"),
                     package.deletingLastPathComponent().appendingPathComponent("CLIPulseHelper")]
        var rescans: [String] = [], restores: [String] = []
        for root in roots {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") || code.contains("func ") { continue }
                    if code.contains("forceRescanAsync()") { rescans.append(file.lastPathComponent) }
                    if code.contains("resolveAllBookmarks()") { restores.append(file.lastPathComponent) }
                }
            }
        }
        XCTAssertEqual(rescans, ["DataRefreshManager.swift"], "the logs are re-read outside AppState.rescanLogs")
        XCTAssertEqual(restores.sorted(), ["CLIPulseBarApp.swift", "DataRefreshManager.swift"])
    }

    // MARK: - What Settings says about it

    /// Settings › Advanced › CLI Tool Access: a grant is kept and nothing is
    /// read, so the section says so, and Force Rescan cannot be clicked.
    func testTheFolderSectionSaysTheScanIsOff() throws {
        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CLIPulseCore/FolderAccessView.swift"),
            encoding: .utf8)
        let shown = try XCTUnwrap(view.range(of: "if !state.mayScanThisMac && !state.isDemoMode {"))
        XCTAssertTrue(view[shown.upperBound...].prefix(120).contains("L10n.folderAccess.scanOff"))
        XCTAssertTrue(view.contains(".disabled(isRescanning || !state.mayScanThisMac)"))
    }

    func testTheLineNamesThePlaceInEveryLanguage() {
        let savedOverride = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(savedOverride) }
        LocaleOverrideStore.shared.set("en")
        let english = L10n.folderAccess.scanOff
        XCTAssertGreaterThanOrEqual(LocaleOverrideStore.shippedLocalizations.count, 6)
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let line = L10n.folderAccess.scanOff
            XCTAssertTrue(line.contains("› \(L10n.settings.privacy)"), "\(localization): \(line)")
            XCTAssertFalse(line.contains("folder_access."), "\(localization): a raw key")
            if localization != "en" { XCTAssertNotEqual(line, english, "\(localization) shows the English text") }
        }
    }

    // MARK: - On screen at once

    /// Nothing on screen: the row, its figures and a dashboard, and nothing of
    /// the refresh's own state.
    func testARescanShowsTheProviderAtOnce() async throws {
        let state = self.state(consent: .granted)
        state.isLoading = true                   // a refresh is in its collector pass
        await state.rescanLogs { Self.usage() }

        let row = try XCTUnwrap(state.providers.first)
        XCTAssertEqual(state.providers.map(\.provider), ["Claude"])
        XCTAssertEqual(row.today_usage, 1_200)
        XCTAssertEqual(row.estimated_cost_today, 1.5, accuracy: 1e-9)
        XCTAssertEqual(state.providerDetails.map(\.provider.provider), ["Claude"], "the Providers tab has no card")
        XCTAssertEqual(state.providerDetails.first?.sourceType, .local)
        XCTAssertEqual(state.costSummary.todayTotal, 1.5, accuracy: 1e-9)
        let dashboard = try XCTUnwrap(state.dashboard, "the Overview still waits")
        XCTAssertEqual(dashboard.total_estimated_cost_today, 1.5, accuracy: 1e-9)
        XCTAssertEqual(dashboard.provider_breakdown.map(\.provider), ["Claude"])
        XCTAssertTrue(state.isLoading, "it let go of a flag that is the refresh's")
        XCTAssertNil(state.lastRefresh)
        XCTAssertTrue(state.alerts.isEmpty)
    }

    /// Signed in and not paired: the popover has no tabs until its first
    /// payload says it shows this Mac's own data. That is up to 240 s away.
    func testASignedInUnpairedMacHasTabsToShowItOn() async {
        let state = self.state(consent: .undecided, signedIn: true)
        XCTAssertFalse(state.isLocalMode)
        await state.rescanLogs { Self.usage() }
        XCTAssertTrue(state.isLocalMode)

        let paired = self.state(consent: .undecided, signedIn: true)
        paired.isPaired = true
        await paired.rescanLogs { Self.usage() }
        XCTAssertFalse(paired.isLocalMode, "a paired Mac shows the account's data")
        XCTAssertEqual(paired.locallySupplementedProviders, ["Claude"])
        XCTAssertEqual(paired.providerDetails.first?.sourceType, .merged)
    }

    /// Rows already there keep their quota and gain their cost; the empty
    /// refresh's "No AI tools detected" goes.
    func testRowsOnScreenAreKeptAndPriced() async throws {
        let state = self.state(consent: .granted)
        let codex = ProviderUsage(
            provider: "Codex", today_usage: 40, week_usage: 12, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: 100, remaining: 60,
            tiers: [TierDTO(name: "5h", quota: 100, remaining: 60, windowMinutes: 300)],
            status_text: "40% used", trend: [], recent_sessions: [], recent_errors: [],
            metadata: ProviderMetadata(display_name: "Codex", category: "cloud"))
        state.providers = [codex]
        state.dashboardAsRead = DashboardSummary(
            total_usage_today: 40, total_estimated_cost_today: 0, cost_status: "Estimated",
            total_requests_today: 0, active_sessions: 2, online_devices: 1, unresolved_alerts: 0,
            provider_breakdown: [ProviderBreakdown(
                provider: "Codex", usage: 40, estimated_cost: 0, cost_status: "Unavailable", remaining: 60)],
            top_projects: [], trend: [], recent_activity: [],
            risk_signals: [L10n.dashboard.noAiToolsDetected],
            alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: 0))

        await state.rescanLogs {
            CostUsageScanResult(entries: Self.usage("Claude").entries + Self.usage("Codex").entries)
        }

        XCTAssertEqual(Set(state.providers.map(\.provider)), ["Claude", "Codex"])
        let shown = try XCTUnwrap(state.providers.first { $0.provider == "Codex" })
        XCTAssertEqual(shown.remaining, 60)
        XCTAssertEqual(shown.today_usage, 1_200)
        XCTAssertEqual(shown.estimated_cost_today, 1.5, accuracy: 1e-9)
        let dashboard = try XCTUnwrap(state.dashboard)
        XCTAssertEqual(Set(dashboard.provider_breakdown.map(\.provider)), ["Codex", "Claude"])
        XCTAssertEqual(dashboard.active_sessions, 2)
        XCTAssertEqual(dashboard.risk_signals, [], "\"No AI tools detected\" beside Claude's figures")

        // The Overview's rows are priced too: Codex's had tokens and "$0.00"
        // under a tile with its cost. A rescan that finds nothing leaves what
        // is on screen to the refresh that follows it.
        for when in ["found", "found nothing after it"] {
            let shown = try XCTUnwrap(state.dashboard, when)
            XCTAssertEqual(shown.provider_breakdown.map(\.usage), [1_200, 1_200], when)
            XCTAssertEqual(shown.provider_breakdown.map(\.estimated_cost), [1.5, 1.5], when)
            XCTAssertEqual(shown.provider_breakdown.map(\.cost_status), ["Estimated", "Estimated"], when)
            XCTAssertEqual(shown.total_usage_today, 2_400, when)
            XCTAssertEqual(shown.total_estimated_cost_today, 3, accuracy: 1e-9, when)
            await state.rescanLogs { CostUsageScanResult(entries: []) }
        }
        XCTAssertNil(state.costUsageScanResult, "control")
    }

    // MARK: - A refresh that began before the rescan

    /// The first minutes of an App Store install: the first refresh, started
    /// before the grant, sits in its collector pass with an empty scan. The
    /// user grants the folder. Claude is on screen at once, and still there
    /// when that refresh ends.
    func testAnOlderRefreshDoesNotTakeTheNewerScanBack() async {
        let state = self.state(consent: .granted)
        let gate = RefreshOutcomeGate()
        let manager = DataRefreshManager(
            api: api, localRuntime: .outcomeTest(collectorGate: gate),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        let old = Task { @MainActor in
            await manager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        }
        await gate.waitUntilEntered()

        await state.rescanLogs { Self.usage() }
        XCTAssertEqual(state.providers.map(\.provider), ["Claude"], "the grant showed nothing while the pass waits")
        XCTAssertTrue(state.isLoading, "control: the refresh is still out")

        await gate.open()
        await old.value
        XCTAssertFalse(state.isLoading)
        XCTAssertNotNil(state.lastRefresh, "control: the older refresh did publish")
        XCTAssertEqual(state.providers.map(\.provider), ["Claude"], "the older refresh put its empty scan back")
        XCTAssertEqual(state.costUsageScanResult?.entries.count, 1)
        XCTAssertEqual(state.costSummary.todayTotal, 1.5, accuracy: 1e-9)
        XCTAssertEqual(state.dashboard?.provider_breakdown.map(\.provider), ["Claude"])
        XCTAssertEqual(state.dashboard?.risk_signals, [])

        // Nor does the status report say "nothing" beside the logs just read.
        XCTAssertEqual(state.scanVerdict, .found, "the older refresh's verdict replaced the rescan's")

        // The next refresh started after it, and its own scan is the newest.
        await manager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        XCTAssertNil(state.costUsageScanResult, "a refresh can never replace a rescan")
        XCTAssertEqual(state.scanVerdict, .empty)
    }

    /// An early scan that a cancelled refresh left running may have begun
    /// before the folder grant. After a rescan no refresh waits for it.
    func testARefreshAfterARescanDoesNotWaitForTheScanBeforeIt() async {
        let scanGate = RefreshOutcomeGate()
        let log = UploadCallLog()
        let manager = DataRefreshManager(
            api: api, localRuntime: .outcomeTest(
                uploadLog: log, passProbe: PassProbe(hold: .sleep(30)), scanGate: scanGate),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        let state = self.state(consent: .granted, manager: manager)
        let before = Task { @MainActor in
            await manager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        }
        await scanGate.waitUntilEntered()
        before.cancel()
        await before.value
        XCTAssertEqual(log.scans, 1, "control: the scan of the cancelled refresh is still reading")

        // It finds nothing, so the next refresh has an empty screen too.
        await state.rescanLogs { CostUsageScanResult(entries: []) }
        let after = Task { @MainActor in
            await manager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        }
        let end = Date().addingTimeInterval(5)
        while log.scans < 2, Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(log.scans, 2, "the refresh after the grant was given the scan from before it")
        after.cancel()
        await after.value
        await scanGate.open()
    }

    // MARK: - Something that happens while a refresh runs

    /// The question about older logs comes right after a sign-in, while the
    /// sign-in's refresh is still out. The answer must not cancel it and then
    /// be skipped behind it.
    func testAnAnswerDuringARefreshLetsItEndAndOneFollows() async {
        let (gate, log) = (RefreshOutcomeGate(), UploadCallLog())
        let manager = self.manager(gate, log)
        let state = self.state(consent: .granted, manager: manager)
        state.requestRefresh()
        await gate.waitUntilEntered()
        let running = manager.refreshTask

        state.answerLocalScanDisclosure(.last30DaysOnly, to: .olderLogs)
        XCTAssertEqual(state.localScanConsentV2, .declined, "control: the answer was taken")
        try? await Task.sleep(nanoseconds: 50_000_000)
        await gate.open()
        await running?.value
        XCTAssertNotNil(state.lastRefresh, "the refresh in flight was thrown away")

        let end = Date().addingTimeInterval(5)
        while log.scans < 2 || state.isLoading, Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(log.scans, 2, "no refresh followed the answer")
    }

    /// A sign-in from local mode whose refresh found this one still out, and was
    /// skipped. This one had no account to upload to.
    func testASignInDuringALocalRefreshIsFollowedByOneForTheAccount() async {
        let gate = RefreshOutcomeGate()
        let state = self.state(consent: .granted, manager: manager(gate, UploadCallLog()))
        let refresh = Task { @MainActor in await state.refreshAll() }
        await gate.waitUntilEntered()
        state.isAuthenticated = true
        state.isPaired = true                    // the route whose refreshes the stub can count
        await gate.open()
        await refresh.value
        XCTAssertNotNil(state.lastRefresh, "control: the first one published")
        XCTAssertEqual(SessionRestoreStub.count("/auth/v1/health"), 1, "nothing was sent for the account")

        await state.refreshAll()
        XCTAssertEqual(SessionRestoreStub.count("/auth/v1/health"), 2, "signed in from the start, one is enough")
    }

    private func manager(_ gate: RefreshOutcomeGate, _ log: UploadCallLog) -> DataRefreshManager {
        DataRefreshManager(
            api: api, localRuntime: .outcomeTest(uploadLog: log, collectorGate: gate),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
    }

    // MARK: - The refresh's own early scan, through the app

    /// The first refresh after a yes, with the collectors held: the figures
    /// are on screen before they return.
    func testTheFirstRefreshShowsTheLogsBeforeItsPassReturns() async {
        let state = self.state(consent: .granted)
        let gate = RefreshOutcomeGate()
        let manager = DataRefreshManager(
            api: api, localRuntime: .outcomeTest(costEntries: Self.usage().entries, collectorGate: gate),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        let refresh = Task { @MainActor in
            await manager.refreshAll(context: state.refreshContext(), callbacks: state.refreshCallbacks())
        }
        await gate.waitUntilEntered()
        let end = Date().addingTimeInterval(5)
        while state.providers.isEmpty, Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }

        XCTAssertEqual(state.providers.map(\.provider), ["Claude"])
        XCTAssertNotNil(state.dashboard)
        XCTAssertNil(state.lastRefresh, "control: the refresh has not published")
        XCTAssertTrue(state.isLoading)
        await gate.open()
        await refresh.value
        XCTAssertEqual(state.providers.map(\.provider), ["Claude"])
        XCTAssertNotNil(state.lastRefresh)
    }

    /// The refresh hands its scan out later than it was asked for. By then it
    /// may be another session's, refused, or older than a rescan.
    func testAnEarlyScanIsDroppedWhenItIsNoLongerThisSessionsOrTheNewest() async {
        let signedOut = self.state(consent: .granted)
        let afterSignOut = signedOut.refreshCallbacks()
        signedOut.beginSessionGeneration()
        afterSignOut.publishScanFirst(Self.usage())
        XCTAssertTrue(signedOut.providers.isEmpty, "shown to the session after it")

        let declined = self.state(consent: .granted)
        let afterNotNow = declined.refreshCallbacks()
        declined.localScanConsent = .declined
        afterNotNow.publishScanFirst(Self.usage())
        XCTAssertTrue(declined.providers.isEmpty, "shown after \"Not now\"")

        let rescanned = self.state(consent: .granted)
        let older = rescanned.refreshCallbacks()
        await rescanned.rescanLogs { Self.usage("Codex") }
        older.publishScanFirst(Self.usage("Claude"))
        XCTAssertEqual(rescanned.costUsageScanResult?.entries.map(\.provider), ["Codex"], "an older scan over a newer one")

        let current = self.state(consent: .granted)
        current.refreshCallbacks().publishScanFirst(Self.usage())
        XCTAssertEqual(current.providers.map(\.provider), ["Claude"], "control: nothing is ever shown")
    }
}
#endif
