import XCTest
@testable import CLIPulseCore

/// The iPhone's and iPad's Overview draws its setup card above a dashboard
/// that has arrived when the account has nothing synced (1.59). Up to 1.58 the
/// card drew only with no dashboard at all, and the cloud answers an empty
/// account with zeros, so a signed-in iPhone with nothing synced opened on
/// zero tiles with no reason and no step on the Mac.
///
/// 1.65: the card, Settings' badge and the empty tabs also say whether a Mac
/// is there at all, and a quota nobody measured is not data.
///
/// Runs in Simplified Chinese: under English a broken lookup of the copy would
/// still pass, because the fallback copy is English.
@MainActor
final class OverviewSyncSetupTests: XCTestCase {

    private var savedOverride: String?
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedOverride = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("zh-Hans")
        suiteName = "OverviewSyncSetupTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedOverride)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    /// What `dashboard_summary` returns for an account with nothing synced,
    /// through the app's own mapping: an online Mac and nothing else.
    private func emptyAccountDashboard(onlineDevices: Int = 1, unresolvedAlerts: Int = 0) throws -> DashboardSummary {
        let row = Data("""
            {"today_usage": 0, "today_cost": 0, "active_sessions": 0,
             "online_devices": \(onlineDevices), "unresolved_alerts": \(unresolvedAlerts), "today_sessions": 0}
            """.utf8)
        let payload = try JSONDecoder().decode(APIClient.DashboardSummaryPayload.self, from: row)
        return APIClient.dashboardSummary(from: payload)
    }

    private func dashboard(usage: Int = 0, cost: Double = 0, requests: Int = 0, sessions: Int = 0,
                           breakdown: [ProviderBreakdown] = []) -> DashboardSummary {
        DashboardSummary(
            total_usage_today: usage, total_estimated_cost_today: cost, cost_status: "Estimated",
            total_requests_today: requests, active_sessions: sessions, online_devices: 1, unresolved_alerts: 0,
            provider_breakdown: breakdown, top_projects: [], trend: [], recent_activity: [],
            risk_signals: [], alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: 0))
    }

    private var oneDailyRow: DailyUsage {
        DailyUsage(date: DailyUsageStats.localDayKey(), provider: "Claude", model: "claude-sonnet-4-5",
                   inputTokens: 100, cachedTokens: 0, outputTokens: 50, cost: 0.01)
    }

    private var oneArchivedDay: DailyUsageArchive {
        var archive = DailyUsageArchive()
        archive.mergeCloudDays([CloudEntry(archiving: oneDailyRow)])
        return archive
    }

    private var oneProviderAccount: ProviderAccountUsage {
        ProviderAccountUsage(
            id: UUID(), provider: .claude, accountLabel: nil,
            planEvidence: ProviderPlanEvidence(rawValue: "pro", displayValue: "Pro", source: .providerAPI,
                                               confidence: .high, observedAt: nil),
            quota: 100, remaining: 50, tiers: [], resetTime: nil,
            observedAt: nil, sourceDeviceID: nil, statusText: "Operational")
    }

    private func device(_ id: String, _ type: String = "macOS", name: String = "Mac",
                        seen: String? = nil) -> DeviceRecord {
        DeviceRecord(id: id, name: name, type: type, system: "", status: "Offline", last_sync_at: seen,
                     helper_version: "", current_session_count: 0, cpu_usage: nil, memory_usage: nil)
    }

    private func providerRow(
        today: Int = 0, week: Int = 0, costToday: Double = 0, costWeek: Double = 0, cost30: Double = 0,
        quota: Int? = 100, remaining: Int? = 100, plan: String? = nil, reset: String? = nil, tiers: [TierDTO] = []
    ) -> ProviderUsage {
        ProviderUsage(
            provider: "Cursor", today_usage: today, week_usage: week,
            estimated_cost_today: costToday, estimated_cost_week: costWeek, estimated_cost_30_day: cost30,
            cost_status_today: "Estimated", cost_status_week: "Estimated",
            quota: quota, remaining: remaining, plan_type: plan, reset_time: reset, tiers: tiers,
            status_text: "Operational", trend: [], recent_sessions: [], recent_errors: [])
    }

    private func nothingSynced(
        isDemoMode: Bool = false,
        dashboard: DashboardSummary,
        providers: [ProviderUsage] = [],
        providerAccounts: [ProviderAccountUsage] = [],
        dailyUsage: [DailyUsage] = [],
        archive: DailyUsageArchive = DailyUsageArchive()
    ) -> Bool {
        OverviewSyncSetup.accountHasNothingSynced(
            isDemoMode: isDemoMode, dashboard: dashboard, providers: providers,
            providerAccounts: providerAccounts, dailyUsage: dailyUsage, archive: archive)
    }

    /// A signed-in state with no network, its widget data kept out of the
    /// real app group (an empty Info.plist resolves to the quarantine
    /// capabilities).
    private func signedInState() -> AppState {
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: defaults,
            performLaunchSetup: false)
        state.isAuthenticated = true
        return state
    }

    // MARK: - The rule

    /// The case 1.59 is for: the dashboard is there, every figure is zero,
    /// the Activity card's archive is empty, and a Mac is online.
    func testAnEmptyAccountsDashboardDrawsTheCard() throws {
        let dash = try emptyAccountDashboard()
        XCTAssertEqual(dash.online_devices, 1, "the row did not decode, so this proves nothing")
        XCTAssertTrue(nothingSynced(dashboard: dash),
                      "an account with nothing synced opens on zeros with no reason again")
    }

    /// A paired Mac that is online but uploads nothing, an alert, or a running
    /// session is not synced usage: the card stays, since what to do is still on
    /// the Mac. Android's twin takes the same cases.
    func testAnOnlineMacAnAlertOrASessionDoesNotHideTheCard() throws {
        XCTAssertTrue(nothingSynced(dashboard: try emptyAccountDashboard(onlineDevices: 3, unresolvedAlerts: 2)))
        XCTAssertTrue(nothingSynced(dashboard: try emptyAccountDashboard(onlineDevices: 0)))
        XCTAssertTrue(nothingSynced(dashboard: dashboard(sessions: 1)),
                      "the card goes while a tool runs, and is back five minutes after it quits")

        let state = signedInState()
        state.dashboard = dashboard(sessions: 1)
        state.sessions = [try XCTUnwrap(DemoDataProvider.generate().sessions.first, "Demo has no session")]
        state.devices = [device("a")]
        XCTAssertNotNil(state.macSetupStep, "a session is taken for usage")
        XCTAssertEqual(state.accountSyncStatus, .connected)
    }

    /// Anything synced hides it, each on its own.
    func testAnythingSyncedHidesTheCard() throws {
        let demo = DemoDataProvider.generate()
        let provider = try XCTUnwrap(demo.providers.first, "Demo has no provider row to sync")
        let empty = try emptyAccountDashboard()
        let breakdown = ProviderBreakdown(provider: "Claude", usage: 1, estimated_cost: 0,
                                          cost_status: "Estimated", remaining: nil)

        let cases: [(String, Bool)] = [
            ("a provider row", nothingSynced(dashboard: empty, providers: [provider])),
            ("a provider account", nothingSynced(dashboard: empty, providerAccounts: [oneProviderAccount])),
            ("a daily row in the window", nothingSynced(dashboard: empty, dailyUsage: [oneDailyRow])),
            ("a day in the year's archive", nothingSynced(dashboard: empty, archive: oneArchivedDay)),
            ("usage today", nothingSynced(dashboard: dashboard(usage: 1))),
            ("cost today", nothingSynced(dashboard: dashboard(cost: 0.01))),
            ("requests today", nothingSynced(dashboard: dashboard(requests: 1))),
            ("a provider in the dashboard", nothingSynced(dashboard: dashboard(breakdown: [breakdown]))),
        ]
        // Positive control: the fixtures above start from an empty account.
        XCTAssertTrue(nothingSynced(dashboard: empty))
        XCTAssertTrue(nothingSynced(dashboard: dashboard()))
        for (what, drawsCard) in cases {
            XCTAssertFalse(drawsCard, "an account with \(what) still gets \"\(L10n.macSetup.title)\"")
        }
        XCTAssertFalse(oneArchivedDay.days.isEmpty, "the archive fixture holds no day, so its case proves nothing")
    }

    // MARK: - Demo

    /// Try Demo is not an account, and every screenshot is drawn from it:
    /// never the card, not even if Demo's data were all gone.
    func testDemoNeverDrawsTheCard() throws {
        XCTAssertFalse(nothingSynced(isDemoMode: true, dashboard: try emptyAccountDashboard()))

        let state = signedInState()
        state.enterDemoMode()
        XCTAssertTrue(state.isDemoMode)
        XCTAssertNotNil(state.dashboard, "Demo has no dashboard, so this proves nothing")
        XCTAssertFalse(state.overviewAccountHasNothingSynced, "Try Demo draws the setup card")

        state.dashboard = try emptyAccountDashboard()
        state.providers = []
        state.providerAccounts = []
        state.sessions = []
        state.dailyUsage = []
        state.usageArchive = DailyUsageArchive()
        XCTAssertFalse(state.overviewAccountHasNothingSynced, "an emptied Try Demo draws the setup card")
        state.devices = [device("a")]
        XCTAssertNil(state.macSetupStep, "an emptied Try Demo with a Mac draws the setup card")
        XCTAssertEqual(state.accountSyncStatus, .synced, "Try Demo is always Synced")
        XCTAssertEqual(state.noRows, .nothingToList, "Try Demo is asked to set up a Mac")
    }

    // MARK: - The app's state

    /// Through `AppState`, as the Overview reads it: no dashboard leaves the
    /// card to the Overview's own branch; an empty account's dashboard draws
    /// it; a daily row, or a day in the archive, arriving after the dashboard
    /// takes it away.
    func testTheAppStateReadsItsOwnAccount() throws {
        let state = signedInState()
        XCTAssertFalse(state.isDemoMode)
        XCTAssertNil(state.dashboard)
        XCTAssertFalse(state.overviewAccountHasNothingSynced,
                       "with no dashboard the Overview already draws the card in its place; twice is wrong")

        state.dashboard = try emptyAccountDashboard()
        XCTAssertTrue(state.overviewAccountHasNothingSynced)

        state.dailyUsage = [oneDailyRow]
        XCTAssertFalse(state.overviewAccountHasNothingSynced, "a daily row arrived and the card stayed")

        state.dailyUsage = []
        state.usageArchive = oneArchivedDay
        XCTAssertFalse(state.overviewAccountHasNothingSynced, "the archive has a day and the card stayed")
    }

    // MARK: - A quota nobody measured (1.65)

    /// Android's twin takes the same table. Only the exact row an older helper
    /// made up is not data; one figure more and it is.
    func testOnlyTheMadeUpRowIsAPlaceholder() {
        let tier = TierDTO(name: "Weekly", quota: 100, remaining: 100)
        let cases: [(String, ProviderUsage, Bool)] = [
            ("100 of 100 and nothing else", providerRow(), true),
            ("the same with a plan name", providerRow(plan: "Pro"), true),
            ("part of the quota used", providerRow(remaining: 99), false),
            ("another quota, unused", providerRow(quota: 500, remaining: 500), false),
            ("no quota", providerRow(quota: nil, remaining: nil), false),
            ("a window", providerRow(tiers: [tier]), false),
            ("a reset time", providerRow(reset: "2026-12-06T00:00:00Z"), false),
            ("a token today", providerRow(today: 1), false),
            ("a token this week", providerRow(week: 1), false),
            ("a cost today", providerRow(costToday: 0.01), false),
            ("a cost this week", providerRow(costWeek: 0.01), false),
            ("a cost in 30 days", providerRow(cost30: 0.01), false),
        ]
        for (what, row, isPlaceholder) in cases {
            XCTAssertEqual(row.isPlaceholderQuota, isPlaceholder, what)
        }
    }

    /// Through `AppState`, before and after the refresh copies the provider
    /// rows into the dashboard (`applyCostSummaryToDashboard`): neither copy of
    /// a placeholder hides the card, and one real row does.
    func testAPlaceholderRowDoesNotHideTheCard() throws {
        let state = signedInState()
        state.dashboardAsRead = try emptyAccountDashboard()
        state.providers = [providerRow()]
        XCTAssertEqual(state.macSetupStep, .noMac, "the made-up row itself counts as data")

        state.applyCostSummaryToDashboard()
        XCTAssertEqual(state.dashboard?.provider_breakdown.count, 1,
                       "the row was not copied into the dashboard, so this proves nothing")
        XCTAssertEqual(state.macSetupStep, .noMac, "the dashboard's copy of the made-up row counts as data")
        XCTAssertEqual(state.accountSyncStatus, .notSynced)
        state.devices = [device("a")]
        XCTAssertEqual(state.accountSyncStatus, .connected)

        state.providers = [providerRow(), providerRow(remaining: 40)]
        XCTAssertNil(state.macSetupStep, "a real quota beside a made-up one does not hide the card")
        XCTAssertEqual(state.accountSyncStatus, .synced)

        // The dashboard alone, with a figure of its own.
        let used = ProviderBreakdown(provider: "Cursor", usage: 1, estimated_cost: 0, cost_status: "Estimated", remaining: 100)
        let paid = ProviderBreakdown(provider: "Cursor", usage: 0, estimated_cost: 0.01, cost_status: "Estimated", remaining: 100)
        let named = ProviderBreakdown(provider: "Cursor", usage: 0, estimated_cost: 0, cost_status: "Estimated", remaining: 100)
        XCTAssertFalse(nothingSynced(dashboard: dashboard(breakdown: [used])))
        XCTAssertFalse(nothingSynced(dashboard: dashboard(breakdown: [paid])))
        XCTAssertTrue(nothingSynced(dashboard: dashboard(breakdown: [named])))
    }

    // MARK: - The next step (1.65)

    /// An Android phone registers itself as a device, and a Windows or Linux
    /// computer is not what the card's steps are about.
    func testOnlyAMacCountsAsAMac() {
        XCTAssertEqual(OverviewSyncSetup.macStep(devices: []), .noMac)
        XCTAssertEqual(OverviewSyncSetup.macStep(devices: [device("a", "Android")]), .noMac)
        XCTAssertEqual(OverviewSyncSetup.macStep(devices: [device("a", "Windows"), device("b", "Linux")]), .noMac)
        for type in ["macOS", "Mac", "darwin"] {
            XCTAssertEqual(
                OverviewSyncSetup.macStep(devices: [device("a", "Android", name: "Phone"), device("b", type, name: "Studio")]),
                .nothingSent(.init(id: "b", name: "Studio", lastSeenAt: nil)), type)
        }
    }

    func testTheMacSeenLastIsNamed() {
        let older = device("a", name: "Older", seen: "2026-12-01T10:00:00Z")
        let never = device("b", name: "Never")
        // Fractional seconds: how the server writes them.
        let newer = device("c", name: "Newer", seen: "2026-12-03T10:00:00.123Z")
        for order in [[older, never, newer], [newer, older, never], [never, newer, older]] {
            guard case .nothingSent(let mac) = OverviewSyncSetup.macStep(devices: order) else {
                return XCTFail("no Mac found")
            }
            XCTAssertEqual(mac.name, "Newer")
            XCTAssertNotNil(mac.lastSeenAt)
        }
        // Equal times, as two rows of one reinstalled Mac can have: always the
        // same one.
        let twins = [device("e", name: "E", seen: "2026-12-03T10:00:00Z"), device("d", name: "D", seen: "2026-12-03T10:00:00Z")]
        for order in [twins, twins.reversed()] {
            guard case .nothingSent(let mac) = OverviewSyncSetup.macStep(devices: order) else {
                return XCTFail("no Mac found")
            }
            XCTAssertEqual(mac.id, "d", "the Mac named changes with the server's order")
        }
    }

    func testLastSeenIsNeverInTheFuture() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func text(_ seconds: TimeInterval?) -> String? {
            OverviewSyncSetup.SeenMac(id: "a", name: "Mac", lastSeenAt: seconds.map(now.addingTimeInterval))
                .lastSeenText(now: now)
        }
        XCTAssertEqual(text(-300), "上次在线：5 分钟前")
        XCTAssertEqual(text(-2 * 86_400), "上次在线：2 天前")
        XCTAssertEqual(text(90), "上次在线：刚刚", "the server's clock is ahead")
        XCTAssertNil(text(nil), "a Mac that never reported has no last-seen line")
    }

    /// Through `AppState`: the badge reads what arrived, not `profiles.paired`.
    func testTheBadgeFollowsWhatArrived() throws {
        let state = signedInState()
        for paired in [true, false] {
            state.isPaired = paired
            state.dashboard = nil
            state.providers = []
            state.devices = []
            XCTAssertNil(state.accountSyncStatus, "a badge before any refresh has answered")

            state.dashboard = try emptyAccountDashboard()
            XCTAssertEqual(state.accountSyncStatus, .notSynced, "paired: \(paired)")
            state.devices = [device("a")]
            XCTAssertEqual(state.accountSyncStatus, .connected, "paired: \(paired)")
            state.providers = [providerRow(remaining: 40)]
            XCTAssertEqual(state.accountSyncStatus, .synced, "paired: \(paired)")
            state.devices = []
            XCTAssertEqual(state.accountSyncStatus, .synced, "a Mac that is signed in but not paired sent it")
        }
    }

    func testWhyATabIsEmpty() throws {
        let mac = OverviewSyncSetup.MacStep.nothingSent(.init(id: "a", name: "Mac", lastSeenAt: nil))
        func why(_ hasDashboard: Bool, _ error: String?, _ step: OverviewSyncSetup.MacStep?) -> OverviewSyncSetup.NoRows {
            OverviewSyncSetup.noRows(hasDashboard: hasDashboard, lastError: error, macStep: step)
        }
        XCTAssertEqual(why(false, nil, nil), .loading)
        XCTAssertEqual(why(false, "offline", nil), .failed("offline"))
        XCTAssertEqual(why(true, nil, .noMac), .needsMac)
        XCTAssertEqual(why(true, nil, mac), .needsMac)
        XCTAssertEqual(why(true, nil, nil), .nothingToList)
        XCTAssertEqual(why(true, "offline", nil), .nothingToList, "a later refresh's error hides the account's own answer")
        XCTAssertEqual(why(true, "offline", .noMac), .needsMac)

        // Through `AppState`.
        let state = signedInState()
        XCTAssertEqual(state.noRows, .loading)
        state.lastError = "offline"
        XCTAssertEqual(state.noRows, .failed("offline"))
        state.dashboard = try emptyAccountDashboard()
        XCTAssertEqual(state.noRows, .needsMac)
        state.dailyUsage = [oneDailyRow]
        XCTAssertEqual(state.noRows, .nothingToList)
    }

    func testNearbyMacsMovesUnderTheCard() {
        let mac = OverviewSyncSetup.MacStep.nothingSent(.init(id: "a", name: "Mac", lastSeenAt: nil))
        for (step, paired, leads) in [
            (nil, false, true), (nil, true, true),
            (.noMac, false, false), (.noMac, true, true),
            (mac, false, false), (mac, true, true),
        ] as [(OverviewSyncSetup.MacStep?, Bool, Bool)] {
            XCTAssertEqual(OverviewSyncSetup.nearbyMacsLead(macStep: step, hasPairedMacs: paired), leads,
                           "\(String(describing: step)), paired \(paired)")
        }
    }

    // MARK: - Copy

    /// Each line of the card resolves in Simplified Chinese, and none is the
    /// English fallback.
    func testTheCardsCopyIsInTheUsersLanguage() {
        let lines: [(String, () -> String)] = [
            ("mac_setup.title", { L10n.macSetup.title }),
            ("mac_setup.intro", { L10n.macSetup.intro }),
            ("mac_setup.send_link", { L10n.macSetup.sendLink }),
            ("mac_setup.share_message", { L10n.macSetup.shareMessage }),
            ("mac_setup.step_install", { L10n.macSetup.stepInstall }),
            ("mac_setup.step_sign_in", { L10n.macSetup.stepSignIn }),
            ("mac_setup.step_use", { L10n.macSetup.stepUse }),
            ("mac_setup.same_apple_account", { L10n.macSetup.sameAppleAccount }),
            ("mac_setup.other_apple_account", { L10n.macSetup.otherAppleAccount(L10n.account.linkedAccounts) }),
            ("mac_setup.silent_title", { L10n.macSetup.silentTitle }),
            ("mac_setup.last_seen", { L10n.macSetup.lastSeen(L10n.time.justNow) }),
            ("mac_setup.step_open", { L10n.macSetup.stepOpen }),
            ("mac_setup.checked", { L10n.macSetup.checked(L10n.time.justNow) }),
            ("mac_setup.empty_hint", { L10n.macSetup.emptyHint }),
            ("mac_setup.show_steps", { L10n.macSetup.showSteps }),
            ("auth.sign_in_apple", { L10n.auth.signInApple }),
            ("auth.demo_hint", { L10n.auth.demoHint }),
            ("onboarding.check_sync", { L10n.onboarding.checkSync }),
        ]
        let chinese = lines.map { ($0.0, $0.1()) }
        LocaleOverrideStore.shared.set("en")
        let english = lines.map { $0.1() }
        LocaleOverrideStore.shared.set("zh-Hans")

        XCTAssertEqual(L10n.macSetup.title, "在 Mac 上设置 CLI\u{00A0}Pulse", "the zh-Hans override is not in effect")
        for ((key, zh), en) in zip(chinese, english) {
            XCTAssertNotEqual(zh, key, "\(key) has no zh-Hans entry")
            XCTAssertNotEqual(zh, en, "\(key) is English under zh-Hans: \(zh)")
            XCTAssertNotNil(zh.range(of: "\\p{Han}", options: .regularExpression),
                            "\(key) has no Chinese in it: \(zh)")
        }
    }

    /// What the share sheet sends: the one store link, and a sentence that
    /// names the app and the Mac in every language, and no address.
    func testTheLinkAndItsMessage() throws {
        XCTAssertEqual(AppStoreListing.url.absoluteString, "https://apps.apple.com/app/id6761163709")
        for language in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(language)
            let message = L10n.macSetup.shareMessage
            XCTAssertTrue(message.contains("CLI\u{00A0}Pulse"), "\(language): \(message)")
            XCTAssertTrue(message.contains("Mac"), "\(language): \(message)")
            XCTAssertFalse(message.contains("@"), "\(language): \(message)")
        }

        // One place for the link, so it cannot go stale in a view.
        var holders: [String] = []
        for folder in ["CLI Pulse Bar", "CLI Pulse Bar iOS", "CLI Pulse Bar Watch", "CLI Pulse Widgets",
                       "CLIPulseCore/Sources/CLIPulseCore"] {
            let root = Self.appSourceRoot.appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), folder)
            for case let file as URL in files where file.pathExtension == "swift" {
                if try String(contentsOf: file, encoding: .utf8).contains("apps.apple.com") {
                    holders.append(file.lastPathComponent)
                }
            }
        }
        XCTAssertEqual(holders, ["AppStoreListing.swift"])
    }

    // MARK: - Wiring

    // Source-level: the iOS app target has no tests of its own.

    /// The card is drawn inside the dashboard branch, just under the rule, and
    /// above the metric tiles. With no dashboard nothing is known about the
    /// account, so that branch says it is loading or why it failed.
    func testTheOverviewDrawsTheCardAboveTheDashboardUnderTheRule() throws {
        let path = "CLI Pulse Bar iOS/iOSOverviewTab.swift"
        let lines = try Self.code(path).components(separatedBy: "\n")

        let dashboardBranch = try XCTUnwrap(lines.firstIndex { $0.contains("if let dash = state.dashboard {") },
                                            "\(path) no longer opens a dashboard branch")
        let tiles = try XCTUnwrap(lines.firstIndex { $0.contains("metricsGrid(dash)") },
                                  "\(path) no longer draws the metric tiles")
        let cards = lines.indices.filter { lines[$0].contains("iOSSyncOnboardingCard(") }
        XCTAssertEqual(cards.count, 1, "\(path) draws the setup card \(cards.count) times; expected one")
        let card = try XCTUnwrap(cards.first)
        XCTAssertTrue(lines[max(0, card - 3)..<card].contains { $0.contains("if let step = state.macSetupStep {") }, """
            \(path): the setup card is not drawn under `if let step = state.macSetupStep {`, so an account with \
            nothing synced opens on zeros with no reason again.
            """)
        XCTAssertTrue(dashboardBranch < card && card < tiles, """
            \(path): the setup card is not inside the dashboard branch above the metric tiles \
            (branch \(dashboardBranch), card \(card), tiles \(tiles)).
            """)

        let rows = try XCTUnwrap(lines.firstIndex { $0.contains("iOSNoRowsView(title:") },
                                 "\(path): the branch with no dashboard says nothing")
        XCTAssertGreaterThan(rows, tiles)
        XCTAssertTrue(lines[rows - 1].contains("} else if accountGroups.isEmpty {"), lines[rows - 1])
    }

    /// Nearby Macs is drawn once: above the dashboard, or right under the card.
    func testNearbyMacsIsDrawnByTheRule() throws {
        let overview = try Self.code("CLI Pulse Bar iOS/iOSOverviewTab.swift")
        let lines = overview.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let drawn = lines.indices.filter { lines[$0] == "nearbyMacsSection" }
        XCTAssertEqual(drawn.map { lines[$0 - 1] }, [
            "if OverviewSyncSetup.nearbyMacsLead(macStep: state.macSetupStep, hasPairedMacs: hasPairedMacs) {",
            "if !OverviewSyncSetup.nearbyMacsLead(macStep: step, hasPairedMacs: hasPairedMacs) {",
        ])
        XCTAssertTrue(overview.contains(".onAppear(perform: readPairedMacs)"), "nothing reads the paired Macs")

        // The section moves when the first data arrives, so the screen it opens
        // must not hang on it. And no button without the feature.
        let squeezed = overview.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(squeezed.contains("""
            .navigationDestination(isPresented: $showsNearbyMacs) { \
            if RemoteControlFeature.isAvailable() { LANNearbyMacsView() } }
            """), "Nearby Macs is opened from inside the section that moves")
        XCTAssertTrue(squeezed.contains(
            "private var nearbyMacsSection: some View { if RemoteControlFeature.isAvailable() {"),
            "a build without the feature shows a button that opens nothing")
        XCTAssertTrue(squeezed.contains("Button { showsNearbyMacs = true }"), "nothing opens Nearby Macs")
    }

    /// The link is the shared one, the Mac's name goes through the mask, and
    /// an address reaches the screen only from `MacSignInGuide`, which follows
    /// "Hide personal information".
    func testTheCardSharesTheOneLinkAndMasksTheMac() throws {
        let overview = try Self.code("CLI Pulse Bar iOS/iOSOverviewTab.swift")
        let start = try XCTUnwrap(overview.range(of: "struct iOSMacSetupGuide: View {"))
        let end = try XCTUnwrap(overview.range(of: "struct iOSNoRowsView: View {"))
        let guide = String(overview[start.lowerBound..<end.lowerBound])
        let squeezed = guide.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for needed in [
            "ShareLink(item: AppStoreListing.url,",
            "message: Text(L10n.macSetup.shareMessage))",
            "MacSignInGuide.ways( identities: state.linkedIdentities, accountEmail: authState.userEmail, hidePersonalInfo: hidePersonalInfo)",
            "if step == .noMac { await state.loadLinkedIdentitiesIfNeeded() }",
            // A failed read is tried again after the next refresh.
            #".task(id: step == .noMac ? "\(authState.userId) \(state.lastRefresh?.timeIntervalSince1970 ?? 0)" : "")"#,
            "MacSignInGuide.onlyApple(ways, identities: state.linkedIdentities)",
            "PersonalInfoMask.deviceName( mac.name, id: mac.id,",
        ] {
            XCTAssertTrue(squeezed.contains(needed), "the setup card lost: \(needed)")
        }
        XCTAssertEqual(guide.components(separatedBy: "userEmail").count - 1, 1,
                       "the account's address is used outside MacSignInGuide")
        XCTAssertEqual(guide.components(separatedBy: "mac.name").count - 1, 1,
                       "the Mac's name is used outside the mask")
    }

    func testSettingsReadsWhatArrived() throws {
        let settings = try Self.code("CLI Pulse Bar iOS/iOSSettingsTab.swift")
        XCTAssertFalse(settings.contains("authState.isPaired"),
                       "Settings says Synced, or draws the setup steps, from `profiles.paired` again")
        XCTAssertTrue(settings.contains("switch state.accountSyncStatus {"))
        let squeezed = settings.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(squeezed.contains("if let step = state.macSetupStep { Section { iOSMacSetupGuide(step: step)"))
        XCTAssertTrue(squeezed.contains(
            "case .connected?: StatusBadge(text: L10n.settings.connected, color: .secondary)"),
            "Connected has the Mac's colour: grey, not a warning")
    }

    /// Settings › Providers. The account rows come from a read that is off by
    /// default, so an empty list of them says nothing: "No provider data" would
    /// stand there for an account with synced providers. The provider rows are
    /// asked first, and no text stands there before a refresh has answered.
    func testSettingsAsksTheProviderRowsBeforeItSaysNoData() throws {
        let settings = try Self.code("CLI Pulse Bar iOS/iOSSettingsTab.swift")
        let squeezed = settings.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let start = try XCTUnwrap(squeezed.range(of: "Section { if providerAccountGroups.isEmpty { "))
        let end = try XCTUnwrap(squeezed.range(of: "} else { ForEach(providerAccountGroups)"))
        let empty = String(squeezed[start.upperBound..<end.lowerBound])
        let order = try [
            "if state.macSetupStep != nil { noProvidersLabel(L10n.macSetup.emptyHint) }",
            "else if !providerState.providers.isEmpty { ForEach(providerState.providers)",
            "else if state.noRows == .nothingToList { noProvidersLabel(L10n.providers.noData) }",
        ].map { try XCTUnwrap(empty.range(of: $0), "Settings › Providers lost: \($0)").lowerBound }
        XCTAssertEqual(order, order.sorted())
        XCTAssertEqual(empty.components(separatedBy: "L10n.providers.noData").count - 1, 1)
    }

    /// The Providers tab asks for the setup step before it looks at its rows: a
    /// made-up row would otherwise stand there as "100% left".
    func testTheProvidersTabDrawsTheCardBeforeItsRows() throws {
        let providers = try Self.code("CLI Pulse Bar iOS/iOSProvidersTab.swift")
        let step = try XCTUnwrap(providers.range(of: "if let step = state.macSetupStep {"))
        let card = try XCTUnwrap(providers.range(of: "iOSSyncOnboardingCard(step: step)"))
        let rows = try XCTUnwrap(providers.range(of: "} else if visibleDetails.isEmpty"))
        XCTAssertTrue(step.lowerBound < card.lowerBound && card.lowerBound < rows.lowerBound)
        XCTAssertTrue(providers.contains("iOSNoRowsView(title: L10n.providers.noProviders"),
                      "a failed first refresh says nothing on Providers")
    }

    /// "All Clear" and "Sessions appear here while…" are answers for an account
    /// with data. The Alerts tab asks why it is empty first, of the whole list
    /// and not of the filtered one, and both devices' Sessions lists do.
    func testEmptyTabsAskWhyBeforeSayingAllClear() throws {
        let alerts = try Self.squeezed("CLI Pulse Bar iOS/iOSAlertsTab.swift")
        XCTAssertTrue(alerts.contains("""
            if alertState.alerts.isEmpty, state.noRows != .nothingToList { \
            iOSNoRowsView(title: L10n.alerts.noAlerts, systemImage: "bell.slash") } \
            else if filteredAlerts.isEmpty {
            """), "Alerts says All Clear to an account nothing watches")
        XCTAssertEqual(alerts.components(separatedBy: "L10n.alerts.allClear").count - 1, 1)

        let sessions = try Self.squeezed("CLI Pulse Bar iOS/iOSSessionsTab.swift")
        XCTAssertTrue(sessions.contains("""
            private var noSessionsView: some View { if state.noRows == .nothingToList { ContentUnavailableView {
            """), "Sessions does not ask why it is empty")
        XCTAssertTrue(sessions.contains(
            #"} else { iOSNoRowsView(title: L10n.sessions.noSessions, systemImage: "terminal") }"#))
        XCTAssertEqual(sessions.components(separatedBy: "L10n.sessions.emptyHint").count - 1, 1,
                       "an empty Sessions list that does not ask why")
        // The iPhone with no session at all, the iPhone with none to show, and
        // the iPad's list, which was blank.
        XCTAssertTrue(sessions.contains("if state.sessions.isEmpty { noSessionsView }"))
        XCTAssertEqual(sessions.components(
            separatedBy: "if buckets.active.isEmpty && buckets.recent.isEmpty { noSessionsView }").count - 1, 2)
        let list = try XCTUnwrap(sessions.range(of: "private var sessionList: some View {"))
        let row = try XCTUnwrap(sessions.range(of: "private func iPadSessionSection("))
        XCTAssertTrue(sessions[list.upperBound..<row.lowerBound].contains(
            ".overlay { if buckets.active.isEmpty && buckets.recent.isEmpty { noSessionsView } }"),
            "the iPad's empty Sessions list is blank")
    }

    /// The Watch's four pages: the next step while nothing is synced, and what
    /// they said before for an account with data.
    func testTheWatchSaysSetUpNotAllClear() throws {
        let state = try Self.squeezed("CLI Pulse Bar Watch/WatchAppState.swift")
        XCTAssertTrue(state.contains("""
            var nothingSynced: Bool { guard providerDataLoaded, let dashboard else { return false } \
            return OverviewSyncSetup.accountHasNothingSynced( \
            isDemoMode: isDemoMode || currentUserID == "demo", dashboard: dashboard, \
            providers: providers, providerAccounts: providerAccounts, \
            dailyUsage: [], archive: DailyUsageArchive() )
            """), "the Watch has a rule of its own, or answers before its data arrived")
        // A quota nobody measured is not drawn as "100% left" beside "No
        // provider data".
        XCTAssertTrue(state.contains("var visibleProviders: [ProviderUsage] { guard !nothingSynced else { return [] }"))

        for (file, page) in [
            ("PulseHomeView", "Text(L10n.providers.noData) .font(.caption.weight(.semibold))"),
            ("QuotaRingsView", "Text(L10n.providers.noData) .font(.caption) .foregroundStyle(.secondary)"),
            ("WatchSessionsView", "Text(L10n.sessions.noSessions) .font(.caption) .foregroundStyle(.secondary)"),
        ] {
            let source = try Self.squeezed("CLI Pulse Bar Watch/\(file).swift")
            XCTAssertTrue(source.contains(page + " if state.nothingSynced { Text(L10n.macSetup.title)"),
                          "\(file): an empty page does not say what to do, or says it to an account with data")
            XCTAssertEqual(source.components(separatedBy: "L10n.macSetup.title").count - 1, 1, file)
        }
        for file in ["PulseHomeView", "QuotaRingsView"] {
            let source = try Self.squeezed("CLI Pulse Bar Watch/\(file).swift")
            XCTAssertTrue(source.contains("private var visibleProviders: [ProviderUsage] { state.visibleProviders }"), file)
            XCTAssertFalse(source.contains("state.providers"), "\(file) draws rows past the rule")
        }

        let alerts = try Self.squeezed("CLI Pulse Bar Watch/WatchAlertsView.swift")
        let start = try XCTUnwrap(alerts.range(of: "private var allClearState: some View { VStack(spacing: 8) { if state.nothingSynced {"),
                                  "the Watch says All Clear to an account nothing watches")
        let end = try XCTUnwrap(alerts.range(of: "private func fireCriticalHapticIfNeeded()"))
        let halves = String(alerts[start.upperBound..<end.lowerBound]).components(separatedBy: "} else {")
        XCTAssertEqual(halves.count, 2)
        XCTAssertTrue(halves[0].contains("Text(L10n.macSetup.title)"))
        XCTAssertFalse(halves[0].contains("L10n.alerts."))
        XCTAssertTrue(halves[1].contains("Text(L10n.alerts.allClear)"))
        XCTAssertEqual(alerts.components(separatedBy: "L10n.alerts.allClear").count - 1, 1)
    }

    /// Before an account is made: the card's own sentence, above every way in.
    func testTheSignInScreenSaysAMacIsNeeded() throws {
        let login = try Self.code("CLI Pulse Bar iOS/iOSLoginView.swift")
        let subtitle = try XCTUnwrap(login.range(of: "Text(L10n.auth.subtitle)"))
        let sentence = try XCTUnwrap(login.range(of: "Text(L10n.macSetup.intro)"),
                                     "the sign-in screen does not say that a Mac is needed")
        let firstButton = try XCTUnwrap(login.range(of: "SignInWithAppleButton("))
        XCTAssertTrue(subtitle.lowerBound < sentence.lowerBound && sentence.lowerBound < firstButton.lowerBound)
    }

    /// Every sign-in sets `isLoading` until it has ended. Demo chosen meanwhile
    /// stayed on when the account came: its figures, under the account's name.
    /// And a second request that ends clears the flag under the first, so none
    /// of the buttons that send one may be on either. Try Demo asks the sign-in
    /// itself as well (`MacSignInFlowTests` has what `enterDemoMode` does then).
    func testNothingElseCanBeChosenWhileASignInIsOut() throws {
        let login = try Self.squeezed("CLI Pulse Bar iOS/iOSLoginView.swift")
        XCTAssertTrue(login.contains(".frame(height: 50) .disabled(currentNonce == nil || state.isLoading)"), "Apple")
        for (button, off) in [
            ("Button { signInWithProvider(\"google\") } label: {", ".tint(.blue) .disabled(state.isLoading)"),
            ("Button { signInWithProvider(\"github\") } label: {",
             ".tint(Color(red: 0.14, green: 0.16, blue: 0.22)) .disabled(state.isLoading)"),
            ("Button { state.enterDemoMode() } label: {",
             ".tint(.secondary) .disabled(state.isLoading || state.isSignInOnItsWay)"),
            ("Task { await state.sendOTP(email: state.otpEmail) } } label: {",
             "Text(L10n.auth.resendCode) .font(.subheadline) } .disabled(state.isLoading)"),
        ] {
            let start = try XCTUnwrap(login.range(of: button), button)
            XCTAssertTrue(login[start.upperBound...].prefix(400).contains(off), button)
        }
        for request in ["sendOTP(email: email)", "signInWithPassword(", "verifyOTP("] {
            let start = try XCTUnwrap(login.range(of: "Task { await state." + request), request)
            let next = try XCTUnwrap(login.range(of: ".disabled(", range: start.upperBound..<login.endIndex), request)
            XCTAssertTrue(login[next.upperBound...].prefix(120).contains("|| state.isLoading)"), request)
        }
    }

    /// The kept account can come back while Apple's sheet or the browser is open,
    /// and is signed in then. As on the Mac (`MacSignInFlow.isWaiting`), what the
    /// sheet returns afterwards is not sent.
    func testAnAnswerAfterAnAccountCameBackIsNotSent() throws {
        let login = try Self.squeezed("CLI Pulse Bar iOS/iOSLoginView.swift")
        XCTAssertTrue(login.contains(
            "if !state.isAuthenticated, let appleIDCredential = authorization.credential as? ASAuthorizationAppleIDCredential,"))
        XCTAssertTrue(login.contains(
            "guard let state, !state.isAuthenticated else { return } await state.exchangeOAuthCode("))
        for request in ["state.signInWithApple(", "state.exchangeOAuthCode("] {
            XCTAssertEqual(login.components(separatedBy: request).count - 1, 1, request)
        }
        XCTAssertFalse(login.contains("state?.exchangeOAuthCode("))
    }

    // MARK: - Source helpers

    /// The file's code on one line, so a check reads past its line breaks.
    private static func squeezed(_ path: String) throws -> String {
        try code(path).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `CLI Pulse Bar/`, which holds the app targets and `CLIPulseCore`.
    private static var appSourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // CLIPulseCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // CLIPulseCore
            .deletingLastPathComponent()   // CLI Pulse Bar
    }

    private static func code(_ path: String) throws -> String {
        codeOnly(try String(contentsOf: appSourceRoot.appendingPathComponent(path), encoding: .utf8))
    }

    /// Whole-line comments dropped: the comment above the call site names
    /// the very symbols this scan looks for.
    private static func codeOnly(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
