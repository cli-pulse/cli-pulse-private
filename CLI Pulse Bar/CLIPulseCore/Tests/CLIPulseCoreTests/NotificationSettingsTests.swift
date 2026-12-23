import UserNotifications
import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.67: a Mac that is signed out or not paired has alerts too, and had
/// neither the switches for their notifications nor the notifications.
final class NotificationSettingsTests: XCTestCase {

    // MARK: - The switches

    func testEveryMacThatReadsSomethingHasTheSwitches() {
        for signedIn in [false, true] {
            for paired in [false, true] {
                for localMode in [false, true] {
                    let sections = SettingsAccountSections(
                        isAuthenticated: signedIn, isPaired: paired, isLocalMode: localMode,
                        runtimeOffersCompanionCLI: true, runtimeOffersBackgroundSync: true)
                    let route = RefreshRouter.decide(
                        isAuthenticated: signedIn, isDemoMode: false, isPaired: paired, isLocalMode: localMode,
                        isMacOS: true)
                    // General, under the picker, has them for a paired account.
                    let places = [sections.pairedAccountSettings, sections.notifications].filter { $0 }.count
                    XCTAssertEqual(
                        places, route == .noOp ? 0 : 1, "signed in \(signedIn), paired \(paired), local mode \(localMode)")
                }
            }
        }
    }

    private static let app = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("CLI Pulse Bar")

    private func source(_ file: String) throws -> String {
        try String(contentsOf: Self.app.appendingPathComponent(file), encoding: .utf8)
    }

    /// The part of a view's source from `start` to the end of that member.
    private func member(_ start: String, of source: String) throws -> Substring {
        let begin = try XCTUnwrap(source.range(of: start), start)
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: begin.upperBound..<source.endIndex))
        return source[begin.upperBound..<end.lowerBound]
    }

    func testTheBlockIsDrawnOnceInEachState() throws {
        let block = "NotificationSettingsRows()"
        let settings = try source("SettingsTab.swift")
        for branch in ["private var signedOutSections: some View {", "private var authenticatedSection: some View {"] {
            let view = try member(branch, of: settings)
            XCTAssertEqual(view.components(separatedBy: block).count, 2, branch)
            XCTAssertTrue(
                view.contains("if accountSections.notifications {\n                Divider()\n                \(block)"), branch)
        }
        XCTAssertEqual(settings.components(separatedBy: block).count, 3)
        XCTAssertEqual(try source("GeneralSection.swift").components(separatedBy: block).count, 2)
    }

    // MARK: - Asking macOS

    func testEachSwitchAsksWhenTurnedOn() throws {
        let general = try source("GeneralSection.swift")
        let start = try XCTUnwrap(general.range(of: "struct NotificationSettingsRows: View {"))
        let end = try XCTUnwrap(general.range(of: "\n}\n", range: start.upperBound..<general.endIndex))
        let rows = String(general[start.upperBound..<end.lowerBound])
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: ").count, 3, "the switches")
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: asking($state.").count, 3, "each of them")
        // When one is turned on, and never because Settings is on screen.
        let asking = try member("private func asking(", of: rows)
        XCTAssertTrue(asking.contains("guard $0, state.notificationsEnabled else { return }"))
        XCTAssertTrue(asking.contains("MacNotificationPermission.ask()"))
        XCTAssertEqual(rows.components(separatedBy: "MacNotificationPermission.ask()").count, 2)
        XCTAssertTrue(rows.contains(".task(id: controlActiveState) { isAllowed = await MacNotificationPermission.current() }"))
    }

    /// The Alerts tab asks too. The iPhone's sign-in rule is for its push
    /// token; a Mac in local mode has alerts and no account.
    @MainActor
    func testTheAlertsTabMayAskInLocalMode() {
        let state = MacNotificationRouterTests.inertState()
        for (signedIn, localMode) in [(false, false), (false, true), (true, false)] {
            state.isAuthenticated = signedIn
            state.isLocalMode = localMode
            XCTAssertEqual(state.mayAskToNotify, signedIn || localMode, "signed in \(signedIn), local mode \(localMode)")
        }
    }

    @MainActor
    func testOnlyADenialIsANo() async {
        XCTAssertNil(MacNotificationPermission.allowed(.notDetermined))
        XCTAssertEqual(MacNotificationPermission.allowed(.denied), false)
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            XCTAssertEqual(MacNotificationPermission.allowed(status), true)
        }
        let answer = await MacNotificationPermission.ask()
        XCTAssertNil(answer, "a test run asks nobody")
    }

    // MARK: - Local quota banners

    private static let touchedDefaults = [
        "cli_pulse_previous_alert_ids_v1", "cli_pulse_previous_alert_suppression_keys_v1",
        "cli_pulse_local_quota_windows_v1", AlertThresholdsStore.key,
    ]
    private var savedDefaults: [(String, Any?)] = []

    override func setUp() {
        savedDefaults = Self.touchedDefaults.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for key in Self.touchedDefaults { UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// The local route with what it reads given: the share used of each
    /// provider's weekly window. A provider that is not in it was not read.
    @MainActor
    private final class LocalMac {
        private final class Reading: @unchecked Sendable {
            var used: [String: Int] = [:]
        }

        private let reading = Reading()
        private var manager: DataRefreshManager
        private(set) var banners: [String] = []

        init() { manager = Self.manager(reading) }

        func restart() { manager = Self.manager(reading) }

        private static func manager(_ reading: Reading) -> DataRefreshManager {
            let defaults = UploadOutcomeTests.freshDefaults()
            return DataRefreshManager(
                api: APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                               session: SessionRestoreStub.session()),
                localRuntime: .init(
                    prepareCredentials: {},
                    collectAccountPass: { _ in .empty },
                    readHelperSnapshot: { _ in .empty },
                    scanLocal: {
                        LocalScanResult(
                            sessions: [], providers: reading.used.map { provider($0.key, used: $0.value) }, totalUsage: 0, totalCost: 0,
                            activeSessionCount: 0)
                    },
                    scanCostUsage: { CostUsageScanResult(entries: []) },
                    logProvidersWithoutAccess: { [] },
                    syncLegacyQuotas: { _, _ in false },
                    syncDailyUsage: { _, _ in .signedOut },
                    syncAccountQuotas: { _, _ in false },
                    recordLocalHistory: { _, _, _ in }),
                hostIdentity: HostIdentity(provider: { "test-mac" }),
                uploadOutcomes: UploadOutcomeTracker(
                    reporter: RecordingUploadReporter(), defaults: defaults, log: { _ in }))
        }

        private nonisolated static func provider(_ name: String, used: Int) -> ProviderUsage {
            ProviderUsage(
                provider: name, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "normal", cost_status_week: "normal", quota: nil, remaining: nil,
                tiers: [TierDTO(name: "Weekly", quota: 100, remaining: 100 - used)], status_text: "ok",
                trend: [], recent_sessions: [], recent_errors: [])
        }

        /// The banners one refresh shows.
        func refresh(
            _ used: [String: Int], master: Bool = true, quotas: Bool = true, announces: Bool = true
        ) async -> [String] {
            reading.used = used
            banners = []
            var listed: [String]?
            let context = DataRefreshManager.Context(
                isAuthenticated: false, isDemoMode: false, isPaired: false, isLoading: false,
                notificationsEnabled: master, sessionQuotaNotificationsEnabled: quotas, authenticatedUserID: "",
                providerConfigs: [], providers: [], maxProviders: 100, currentTierName: "Free",
                tierResolutionState: .resolvedConfirmed, isLocalMode: true, localScanConsent: .granted,
                localScanConsentV2: .declined)
            await manager.refreshAll(context: context, callbacks: .init(
                isAuthenticated: { false }, setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { listed = $0.alerts.map(\.id) },
                sendNotification: { [weak self] in self?.banners.append($0.id) },
                announcesAlerts: { announces }, afterRefresh: {}, handleTokenExpired: { _ in },
                activeSuppressedAlertIDs: { [] }, setNeedsFolderAccess: { _ in }, setScanVerdict: { _ in },
                publishScanFirst: { _ in }, setCollectorOutcomes: { _ in }))
            XCTAssertEqual(listed?.count, used.values.filter { $0 >= 80 }.count, "control: listed in Alerts")
            return banners.sorted()
        }
    }

    @MainActor
    func testLocalModeSendsQuotaBannersOnce() async {
        let mac = LocalMac()
        var shown = await mac.refresh(["Claude": 50])
        XCTAssertEqual(shown, [])
        shown = await mac.refresh(["Claude": 85])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-80"])
        shown = await mac.refresh(["Claude": 86])
        XCTAssertEqual(shown, [], "once")
        mac.restart()
        shown = await mac.refresh(["Claude": 86])
        XCTAssertEqual(shown, [], "also after a restart")
        shown = await mac.refresh(["Claude": 96])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-95"], "the next threshold")
        shown = await mac.refresh(["Claude": 3])
        XCTAssertEqual(shown, [])
        shown = await mac.refresh(["Claude": 85])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-80"], "after a reset it is new")
    }

    /// 1.66 listed these alerts and showed no banner. It kept the ids of its
    /// last refresh, which may have been one without a network.
    @MainActor
    func testAnUpdateBringsNoOldBanner() async {
        let mac = LocalMac()
        let old = ["Claude": 96, "Codex": 85, "Gemini": 99]
        var shown = await mac.refresh([:])
        XCTAssertEqual(shown, [], "offline at first")
        shown = await mac.refresh(["Claude": 96, "Codex": 85])
        XCTAssertEqual(shown, [])
        shown = await mac.refresh(old)
        XCTAssertEqual(shown, [], "nor for the provider that was read last")
        mac.restart()
        shown = await mac.refresh(old)
        XCTAssertEqual(shown, [])
        shown = await mac.refresh(["Claude": 96, "Codex": 95, "Gemini": 99])
        XCTAssertEqual(shown, ["quota-Codex-Weekly-95"], "control: what comes next is announced")
    }

    /// Without an answer from the provider the alert goes from the list, but
    /// it is not over.
    @MainActor
    func testAFailedReadDoesNotRepeatTheBanner() async {
        let mac = LocalMac()
        _ = await mac.refresh(["Claude": 50, "Codex": 50])
        var shown = await mac.refresh(["Claude": 85, "Codex": 50])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-80"])
        shown = await mac.refresh(["Codex": 50])
        XCTAssertEqual(shown, [])
        mac.restart()
        shown = await mac.refresh(["Claude": 85, "Codex": 50])
        XCTAssertEqual(shown, [])
    }

    /// The local route knows only this Mac's quotas. The account's alerts stay
    /// seen, or signing in again would announce them all.
    @MainActor
    func testTheAccountsAlertsStaySeen() async {
        let defaults = UserDefaults.standard
        defaults.set(["alert-1", "quota-Claude-Weekly-80"], forKey: "cli_pulse_previous_alert_ids_v1")
        defaults.set(["project-1", "quota-Claude-Weekly-80"], forKey: "cli_pulse_previous_alert_suppression_keys_v1")
        let mac = LocalMac()
        _ = await mac.refresh(["Claude": 50])
        XCTAssertEqual(defaults.stringArray(forKey: "cli_pulse_previous_alert_ids_v1"), ["alert-1"])
        XCTAssertEqual(defaults.stringArray(forKey: "cli_pulse_previous_alert_suppression_keys_v1"), ["project-1"])
        let shown = await mac.refresh(["Claude": 85])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-80"], "over since, so it is new")
    }

    @MainActor
    func testTheSwitchesHoldInLocalMode() async {
        for (master, quotas) in [(false, true), (true, false)] {
            setUpAgain()
            let mac = LocalMac()
            _ = await mac.refresh(["Claude": 50])
            var shown = await mac.refresh(["Claude": 85], master: master, quotas: quotas)
            XCTAssertEqual(shown, [], "master \(master), quotas \(quotas)")
            shown = await mac.refresh(["Claude": 85])
            XCTAssertEqual(shown, [], "turned on later: nothing old")
        }
    }

    /// A refresh that may not announce leaves the alert to the next one.
    @MainActor
    func testARefreshThatMayNotAnnounceTakesNoBanner() async {
        let mac = LocalMac()
        _ = await mac.refresh(["Claude": 50])
        var shown = await mac.refresh(["Claude": 85], announces: false)
        XCTAssertEqual(shown, [])
        shown = await mac.refresh(["Claude": 85])
        XCTAssertEqual(shown, ["quota-Claude-Weekly-80"])
    }

    private func setUpAgain() {
        for key in Self.touchedDefaults { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// `quotaAlertPrefixes` and the ids are written apart.
    func testEveryQuotaAlertBeginsWithAPrefixOfItsProvider() throws {
        func provider(_ tiers: [TierDTO], quota: Int? = nil, remaining: Int? = nil) -> ProviderUsage {
            ProviderUsage(
                provider: "OpenRouter", today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "normal", cost_status_week: "normal", quota: quota, remaining: remaining,
                tiers: tiers, status_text: "ok", trend: [], recent_sessions: [], recent_errors: [])
        }
        let tiered = provider([
            TierDTO(name: "Weekly", quota: 100, remaining: 5), TierDTO(name: "5h Window", quota: 100, remaining: 1),
            TierDTO(name: "Unknown", quota: 0, remaining: 0)])
        let plain = provider([], quota: 100, remaining: 5)
        for (row, count) in [(tiered, 2), (plain, 1), (provider([]), 0)] {
            let prefixes = AlertGenerator.quotaAlertPrefixes(row)
            XCTAssertEqual(prefixes.count, count)
            let ids = AlertGenerator.evaluateQuotaAlerts(providers: [row]).compactMap { $0["id"] as? String }
            XCTAssertEqual(ids.count, count)
            for id in ids { XCTAssertEqual(prefixes.filter { id.hasPrefix($0) }.count, 1, id) }
        }
    }
}

#endif
