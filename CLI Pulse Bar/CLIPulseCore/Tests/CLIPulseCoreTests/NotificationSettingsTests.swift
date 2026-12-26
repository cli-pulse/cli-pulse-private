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
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: ").count, 5, "the switches")
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: asking($state.").count, 5, "each of them")
        // When one is turned on, and never because Settings is on screen.
        let asking = try member("private func asking(", of: rows)
        XCTAssertTrue(asking.contains("guard $0, state.notificationsEnabled else { return }"))
        XCTAssertTrue(asking.contains("MacNotificationPermission.ask()"))
        for (rule, text) in [("state.notificationsEnabled && answer == .denied", "notificationsDenied"),
                             ("state.offersToAsk(answer)", "notificationsNotAsked")] {
            XCTAssertTrue(rows.contains("""
                            if \(rule) {
                                MissingPermissionLine(
                                    text: L10n.settings.\(text), color: .orange,
                """), text)
        }
        // Once more on the line that says macOS never asked, by its button.
        XCTAssertEqual(rows.components(separatedBy: "MacNotificationPermission.ask()").count, 3)
        XCTAssertTrue(rows.contains("action: { Task { answer = await MacNotificationPermission.ask() } })"))
        XCTAssertTrue(rows.contains(".task(id: controlActiveState) { answer = await state.notificationAnswer() }"))
    }

    /// 1.68: Overview offers it too, and only its button asks.
    func testOverviewAsksOnlyByItsButton() throws {
        let overview = try source("OverviewTab.swift")
        XCTAssertEqual(overview.components(separatedBy: "MacNotificationPermission.ask()").count, 2)
        XCTAssertTrue(
            overview.contains("action: { Task { notificationAnswer = await MacNotificationPermission.ask() } },"))
        XCTAssertTrue(
            overview.contains(".task(id: controlActiveState) { notificationAnswer = await state.notificationAnswer() }"))
        XCTAssertTrue(overview.contains("if offersNotifications { notificationsLine }"))
        let offers = try member("private var offersNotifications: Bool {", of: overview)
        for part in ["state.offersToAsk(notificationAnswer)", "!notificationsDismissed",
                     "providerState.providers.contains(where: AlertGenerator.hasLimitToWarnAbout)",
                     "state.setupRows(on: .overview, privacy: privacy, settled: setup.settled).isEmpty",
                     "!state.showLaunchAtLoginNotice"] {
            XCTAssertTrue(offers.contains(part), part)
        }
    }

    /// Overview offers it for a limit that can bring an alert, not for the full
    /// quota that stands where nobody measured one.
    func testOnlyAMeasuredLimitIsOneToWarnAbout() throws {
        func codex(_ rest: String) throws -> ProviderUsage {
            let usage = try CodexCollector.parseUsage(Data(#"{"plan_type": "plus", \#(rest)}"#.utf8))
            return CodexCollector().buildResult(usage: usage, accountHadCredits: false).usage
        }
        func row(
            _ name: String, quota: Int?, left: Int?, reset: String? = nil, cost: Double = 0, tiers: [TierDTO] = []
        ) -> ProviderUsage {
            ProviderUsage(
                provider: name, today_usage: 0, week_usage: 0, estimated_cost_today: cost, estimated_cost_week: cost,
                cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: quota, remaining: left,
                reset_time: reset, tiers: tiers, status_text: "Operational", trend: [], recent_sessions: [],
                recent_errors: [])
        }
        let reset = "2026-12-28T00:00:00Z"
        let credits = #""credits": {"has_credits": true, "unlimited": false, "balance": "12.5"}"#
        let window = #""rate_limit": {"primary_window": {"used_percent": 0, "limit_window_seconds": 604800}}"#
        XCTAssertEqual(try codex(credits).tiers.map(\.name), ["Credits"])

        let cases: [(String, ProviderUsage, Bool)] = [
            ("no quota", row("Codex", quota: nil, left: nil), false),
            ("a status alone", row("Cursor", quota: 100, left: 100), false),
            ("Codex without a window", try codex(#""rate_limit": null"#), false),
            ("the same with a cost from the logs", row("Codex", quota: 100, left: 100, cost: 1.5), false),
            ("the same with credits", try codex(credits), false),
            ("Codex with a full week", try codex(window), true),
            ("a week and credits", try codex(window + ", " + credits), true),
            ("a used quota without windows", row("Cursor", quota: 500, left: 400), true),
            ("a full one that resets", row("Cursor", quota: 500, left: 500, reset: reset), true),
            ("a headline nobody read, beside a week", row("Claude", quota: 100, left: 100, tiers: [
                TierDTO(name: "Weekly", quota: 100, remaining: 30, reset_time: reset)]), true),
            ("a window that never brings an alert", row("Claude", quota: 100, left: 60, tiers: [
                TierDTO(name: "Daily Routines", quota: 15, remaining: 9, reset_time: reset)]), false),
        ]
        for (name, provider, isOne) in cases {
            XCTAssertEqual(AlertGenerator.hasLimitToWarnAbout(provider), isOne, name)
        }
    }

    /// Only a Mac that was never asked is asked. A test run has no centre to
    /// ask, so nothing but the source shows it.
    func testMacOSIsAskedWhenItNeverWas() throws {
        let permission = try String(
            contentsOf: Self.app.deletingLastPathComponent()
                .appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/MacNotificationPermission.swift"),
            encoding: .utf8)
        XCTAssertEqual(permission.components(separatedBy: "if await current() == .neverAsked {").count, 2)
        XCTAssertFalse(permission.contains("== nil"))
    }

    @MainActor
    func testWhoIsOfferedTheQuestion() {
        let state = MacNotificationRouterTests.inertState()
        let was = (state.notificationsEnabled, state.isDemoMode)
        defer { (state.notificationsEnabled, state.isDemoMode) = was }
        for answer in [nil, .neverAsked, .denied, .allowed] as [MacNotificationPermission.Answer?] {
            for isOn in [false, true] {
                for (signedIn, localMode) in [(false, false), (false, true), (true, false)] {
                    for demo in [false, true] {
                        state.notificationsEnabled = isOn
                        state.isAuthenticated = signedIn
                        state.isLocalMode = localMode
                        state.isDemoMode = demo
                        XCTAssertEqual(
                            state.offersToAsk(answer),
                            answer == .neverAsked && isOn && (signedIn || localMode) && !demo,
                            "\(String(describing: answer)), on \(isOn), signed in \(signedIn), local \(localMode), demo \(demo)")
                    }
                }
            }
        }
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

    /// 1.68: Demo is signed in, to sample data, and on the iPhone its Alerts
    /// tab had iOS ask its one question about that. The question is for the
    /// account that comes after Demo.
    @MainActor
    func testDemoDoesNotAskAndTheSignInAfterItMay() throws {
        // Demo is stored: in a file, in a folder that goes with the test.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotificationSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("settings").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let state = MacNotificationRouterTests.inertState(defaults: defaults)

        state.enterDemoMode()
        XCTAssertTrue(state.isAuthenticated, "control: Demo is signed in")
        XCTAssertFalse(state.mayAskToNotify)

        // As `signOut` leaves it.
        state.isDemoMode = false
        state.applySignedOutState()
        XCTAssertFalse(state.mayAskToNotify)
        state.isAuthenticated = true
        XCTAssertTrue(state.mayAskToNotify, "the account after Demo")
    }

    /// Opening Alerts asks by that rule, and Demo is ruled out before the
    /// platforms part: the iPhone's half does not run here, and a test run
    /// asks nobody, so the source shows it.
    func testOpeningAlertsAsksByThatRuleOnTheIPhoneToo() throws {
        let refresh = try String(
            contentsOf: Self.app.deletingLastPathComponent()
                .appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8)
        XCTAssertTrue(try member("var mayAskToNotify: Bool {", of: refresh)
            .hasPrefix("\n        guard !isDemoMode else { return false }\n        #if os(macOS)\n"))
        XCTAssertTrue(try member("public func alertsTabDidAppear() {", of: refresh)
            .contains("isAuthenticated: mayAskToNotify,"))
        XCTAssertTrue(try member("public func requestNotificationPermission() {", of: refresh)
            .hasPrefix("\n        guard mayAskToNotify else {\n"))
    }

    @MainActor
    func testOnlyADenialIsANo() async {
        XCTAssertEqual(MacNotificationPermission.answer(.notDetermined), .neverAsked)
        XCTAssertEqual(MacNotificationPermission.answer(.denied), .denied)
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            XCTAssertEqual(MacNotificationPermission.answer(status), .allowed)
        }
        let answer = await MacNotificationPermission.ask()
        XCTAssertNil(answer, "a test run asks nobody")
    }

    // MARK: - Local quota banners

    private static let touchedDefaults = [
        "cli_pulse_previous_alert_ids_v1", "cli_pulse_previous_alert_suppression_keys_v1",
        "cli_pulse_local_quota_windows_v1", "cli_pulse_quota_window_resets_v1", AlertThresholdsStore.key,
        AlertSuppression.currentKey, AlertSuppression.legacyKey,
    ]
    private var savedDefaults: [(String, Any?)] = []

    override func setUp() {
        savedDefaults = Self.touchedDefaults.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        setUpAgain()
    }

    override func tearDown() {
        resetAccount()
        for (key, value) in savedDefaults {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// The local route with what it reads given: the share used of each
    /// provider's weekly window ("Claude"), or of another one ("Claude/Opus
    /// only"). A provider or window that is not in it was not read. By the
    /// same names, what each says of its reset time, if anything.
    /// With an account, the same readings come from the server, and nothing of
    /// this Mac is read. With the app, what is resolved and snoozed is its own.
    @MainActor
    private final class LocalMac {
        private final class Reading: @unchecked Sendable {
            var used: [String: Int] = [:]
            var resets: [String: String] = [:]
            var now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())

            var windows: [String: [TierDTO]] {
                Dictionary(grouping: used) { String($0.key.prefix { $0 != "/" }) }.mapValues { windows in
                    windows.map { key, used in
                        let name = key.split(separator: "/").dropFirst().first.map(String.init) ?? "Weekly"
                        return TierDTO(name: name, quota: 100, remaining: 100 - used, reset_time: resets[key])
                    }
                }
            }
        }

        private let reading = Reading()
        private let account: String
        private let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
            session: SessionRestoreStub.session(), providerAccountFlags: .init(readV2: false, writeV2: false))
        private var manager: DataRefreshManager
        private(set) var app: AppState?
        private(set) var banners: [String] = []
        /// What the last refresh listed in Alerts.
        private(set) var listed: [String] = []
        /// The time of the next refresh. A relaunch does not change it.
        var now: Date {
            get { reading.now }
            set { reading.now = newValue }
        }

        init(account: String = "", withApp: Bool = false) {
            self.account = account
            manager = Self.manager(reading, api)
            if withApp { app = Self.app(manager, api) }
            guard !account.isEmpty else { return }
            SessionRestoreStub.respond { [reading] request in
                switch request.url?.path {
                case "/auth/v1/health", "/rest/v1/rpc/dashboard_summary": return .status(200, "{}")
                case "/rest/v1/rpc/evaluate_budget_alerts": return .status(200, #"{"alerts_created":0}"#)
                case "/rest/v1/rpc/provider_summary":
                    let rows = reading.windows.map { name, windows in
                        let tiers = windows.map { window in
                            let reset = window.reset_time.map { #","reset_time":"\#($0)""# } ?? ""
                            return #"{"name":"\#(window.name)","quota":100,"remaining":\#(window.remaining)\#(reset)}"#
                        }
                        return #"{"provider":"\#(name)","today_usage":0,"total_usage":0,"quota":100,"remaining":100,"#
                            + #""tiers":[\#(tiers.joined(separator: ","))]}"#
                    }
                    return .status(200, "[\(rows.joined(separator: ","))]")
                default: return .status(200, "[]")
                }
            }
        }

        func restart() {
            manager = Self.manager(reading, api)
            if app != nil { app = Self.app(manager, api) }
        }

        /// The app without collectors, helper, Keychain or network, and what a
        /// launch reads of the alerts resolved before.
        private static func app(_ manager: DataRefreshManager, _ api: APIClient) -> AppState {
            let state = AppState(
                runtimeEnvironment: RefreshAfterSessionRestoreTests.refreshOnlyRuntime,
                defaults: UploadOutcomeTests.freshDefaults(), api: api, dataRefreshManager: manager,
                performLaunchSetup: false)
            state.loadSuppressedAlertIDs()
            return state
        }

        private static func manager(_ reading: Reading, _ api: APIClient) -> DataRefreshManager {
            let defaults = UploadOutcomeTests.freshDefaults()
            let manager = DataRefreshManager(
                api: api,
                localRuntime: .init(
                    prepareCredentials: {},
                    collectAccountPass: { _ in .empty },
                    readHelperSnapshot: { _ in .empty },
                    scanLocal: {
                        LocalScanResult(
                            sessions: [], providers: reading.windows.map { provider($0.key, tiers: $0.value) }, totalUsage: 0,
                            activeSessionCount: 0)
                    },
                    scanCostUsage: { CostUsageScanResult(entries: []) },
                    logProvidersWithoutAccess: { [] },
                    syncLegacyQuotas: { _, _ in false },
                    syncDailyUsage: { _, _ in .signedOut },
                    syncAccountQuotas: { _, _ in false },
                    emptyAntigravityLimits: { _ in .noneThere },
                    isSandboxed: { false },
                    recordLocalHistory: { _, _, _ in }),
                hostIdentity: HostIdentity(provider: { "test-mac" }),
                uploadOutcomes: UploadOutcomeTracker(
                    reporter: RecordingUploadReporter(), defaults: defaults, log: { _ in }))
            manager.clock = { reading.now }
            return manager
        }

        private nonisolated static func provider(_ name: String, tiers: [TierDTO]) -> ProviderUsage {
            ProviderUsage(
                provider: name, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "normal", cost_status_week: "normal", quota: nil, remaining: nil,
                tiers: tiers, status_text: "ok",
                trend: [], recent_sessions: [], recent_errors: [])
        }

        /// The banners one refresh shows.
        func refresh(
            _ used: [String: Int], resets: [String: String] = [:], master: Bool = true, quotas: Bool = true,
            announces: Bool = true, dismissed: Set<String> = []
        ) async -> [String] {
            reading.used = used
            reading.resets = resets
            banners = []
            var listed: [String]?
            // Does nothing without an account.
            await api.installExternalAuthenticatedSession(
                accessToken: "access", refreshToken: "refresh-1", userID: account, transitionGeneration: 0)
            let live = app?.refreshCallbacks()
            let context = DataRefreshManager.Context(
                isAuthenticated: !account.isEmpty, isDemoMode: false, isPaired: !account.isEmpty, isLoading: false,
                notificationsEnabled: master, sessionQuotaNotificationsEnabled: quotas, authenticatedUserID: account,
                providerConfigs: [], providers: [], maxProviders: 100, currentTierName: "Free",
                tierResolutionState: .resolvedConfirmed, isLocalMode: account.isEmpty,
                localScanConsent: account.isEmpty ? .granted : .declined, localScanConsentV2: .declined)
            await manager.refreshAll(context: context, callbacks: .init(
                isAuthenticated: { [account] in !account.isEmpty },
                setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { listed = $0.alerts.map(\.id); live?.applyPayload($0) },
                sendNotification: { [weak self] in self?.banners.append($0.id) },
                announcesAlerts: { announces }, afterRefresh: {}, handleTokenExpired: { _ in },
                activeSuppressedAlertIDs: { await live?.activeSuppressedAlertIDs() ?? dismissed },
                setNeedsFolderAccess: { _ in }, setScanVerdict: { _ in },
                publishScanFirst: { _ in }, setCollectorOutcomes: { _ in }))
            self.listed = listed ?? []
            guard app == nil else { return banners.sorted() }
            // Only the alert of the highest threshold is dismissed in these tests.
            let thresholds = AlertThresholdsStore.load()
            let end = dismissed.isEmpty ? Int.max : thresholds.critical
            let current = used.filter { key, _ in
                // An old reading is not listed. The epoch is a missing time.
                guard let reset = resets[key].flatMap(sharedISO8601Parse) else { return true }
                return reset > now || reset.timeIntervalSince1970 == 0
            }
            XCTAssertEqual(
                listed?.count, current.values.filter { $0 >= thresholds.warning && $0 < end }.count, "control: listed in Alerts")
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

    private static let account = "00000000-0000-0000-0000-00000000000a"

    /// One weekly window read again and again (nil: it could not be read), and
    /// the thresholds each reading announces.
    private struct Course {
        var thresholds = AlertThresholds.defaults
        let used: [Int?]
        let banners: [[Int]]
    }

    @MainActor
    private func check(_ course: Course, on mac: LocalMac, relaunched: Bool = false) async {
        AlertThresholdsStore.save(course.thresholds)
        for (step, used) in course.used.enumerated() {
            if relaunched { mac.restart() }
            let shown = await mac.refresh(used.map { ["Claude": $0] } ?? [:])
            XCTAssertEqual(
                shown, course.banners[step].map { "quota-Claude-Weekly-\($0)" },
                "reading \(step + 1) of \(course.used), relaunched \(relaunched)")
        }
    }

    /// The alert of a window at 96% is the one for 95%. The 80% it is also past
    /// is no news at 85%, and is again once usage was below it.
    @MainActor
    func testAThresholdStaysSeenUntilUsageIsBelowIt() async {
        let courses = [
            Course(used: [96, 85], banners: [[], []]),
            Course(used: [50, 85, 96, 85], banners: [[], [80], [95], []]),
            Course(used: [50, 85, 96, 85, 96], banners: [[], [80], [95], [], [95]]),
            Course(used: [85, 50, 85], banners: [[], [], [80]]),
            Course(used: [96, 50, 85], banners: [[], [], [80]]),
            Course(used: [85, nil, 96, 85], banners: [[], [], [95], []]),
            Course(used: [50, 96, nil, 85], banners: [[], [95], [], []]),
            Course(
                thresholds: .init(warning: 60, critical: 90), used: [50, 70, 92, 85, 92, 50, 70],
                banners: [[], [60], [90], [], [90], [], [60]]),
        ]
        for course in courses {
            for relaunched in [false, true] {
                setUpAgain()
                await check(course, on: LocalMac(), relaunched: relaunched)
            }
        }
    }

    /// 1.68: with an account too, a first reading announces nothing.
    @MainActor
    func testAThresholdStaysSeenWithAnAccountToo() async {
        let courses = [
            Course(used: [96, 85], banners: [[], []]),
            Course(used: [50, 85, 96, 85, 96, 50, 85], banners: [[], [80], [95], [], [95], [], [80]]),
            Course(used: [96, nil, 85], banners: [[], [], []]),
            Course(used: [85, nil, 85, nil, 50, 85], banners: [[], [], [], [], [], [80]]),
        ]
        for course in courses {
            for relaunched in [false, true] {
                setUpAgain()
                await check(course, on: LocalMac(account: Self.account), relaunched: relaunched)
            }
        }
    }

    /// A dismissed or snoozed alert is not listed. The lower threshold is
    /// passed all the same. After a snooze the alert itself is back.
    @MainActor
    func testADismissedAlertDoesNotMakeTheLowerThresholdNew() async {
        let critical = "quota-Claude-Weekly-95"
        for account in ["", Self.account] {
            for next in [85, 96] {
                setUpAgain()
                let mac = LocalMac(account: account)
                _ = await mac.refresh(["Claude": 50])
                var shown = await mac.refresh(["Claude": 96])
                XCTAssertEqual(shown, [critical])
                shown = await mac.refresh(["Claude": 96], dismissed: [critical])
                XCTAssertEqual(shown, [])
                shown = await mac.refresh(["Claude": next])
                XCTAssertEqual(shown, next == 96 ? [critical] : [], "at \(next)%, account \(!account.isEmpty)")
            }
        }
    }

    /// The end of a snooze sends the notification again if there was a refresh
    /// in the meantime, whether or not that read the window. The lower
    /// threshold stays seen, and a dismissed alert sends nothing.
    @MainActor
    func testASnoozeEndsTheSameWhenTheQuotaWasNotRead() async {
        let critical = "quota-Claude-Weekly-95"
        let failed: [String: Int] = [:]
        let withoutTheWindow = ["Claude/5h Window": 50]
        for account in ["", Self.account] {
            for relaunched in [false, true] {
                for snoozed in [[failed], [withoutTheWindow], [["Claude": 96]], [["Claude": 96], failed], [failed, ["Claude": 96]]] {
                    // What is read when it is over, or while the dismissal lasts.
                    for (next, isOver, banners) in [(96, true, [critical]), (85, true, []), (96, false, []), (85, false, [])] {
                        setUpAgain()
                        let mac = LocalMac(account: account)
                        let step = "\(snoozed), then \(next)%, over \(isOver), account \(!account.isEmpty), relaunched \(relaunched)"
                        _ = await mac.refresh(["Claude": 50])
                        var shown = await mac.refresh(["Claude": 96])
                        XCTAssertEqual(shown, [critical], step)
                        for used in snoozed {
                            if relaunched { mac.restart() }
                            shown = await mac.refresh(used, dismissed: [critical])
                            XCTAssertEqual(shown, [], step)
                        }
                        for expected in [banners, []] {
                            if relaunched { mac.restart() }
                            shown = await mac.refresh(["Claude": next], dismissed: isOver ? [] : [critical])
                            XCTAssertEqual(shown, expected, step)
                        }
                    }
                }
            }
        }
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
    /// it is not over. Nor is that of a window the answer does not have: the
    /// ways to read Claude do not all report the weeks of single models.
    @MainActor
    func testAFailedReadDoesNotRepeatTheBanner() async {
        for account in ["", Self.account] {
            for (window, name) in [("Claude", "Weekly"), ("Claude/Opus only", "Opus only")] {
                setUpAgain()
                let mac = LocalMac(account: account)
                let others = ["Claude/5h Window": 50, "Codex": 50]
                let missing = window == "Claude" ? ["Codex": 50] : others
                _ = await mac.refresh(others.merging([window: 50]) { $1 })
                var shown = await mac.refresh(others.merging([window: 85]) { $1 })
                XCTAssertEqual(shown, ["quota-Claude-\(name)-80"])
                shown = await mac.refresh(missing)
                XCTAssertEqual(shown, [])
                mac.restart()
                shown = await mac.refresh(others.merging([window: 85]) { $1 })
                XCTAssertEqual(shown, [], "\(name), account \(!account.isEmpty)")
            }
        }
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

    /// The account's route has the whole list of its other alerts. One that is
    /// not in it is over, and new if it comes back.
    @MainActor
    func testTheAccountsOtherAlertsAreOverWhenTheyLeaveItsList() async {
        let defaults = UserDefaults.standard
        defaults.set(["alert-1", "quota-Claude-Weekly-80"], forKey: "cli_pulse_previous_alert_ids_v1")
        defaults.set(["project-1", "quota-Claude-Weekly-80"], forKey: "cli_pulse_previous_alert_suppression_keys_v1")
        _ = await LocalMac(account: Self.account).refresh(["Codex": 50])
        for key in ["cli_pulse_previous_alert_ids_v1", "cli_pulse_previous_alert_suppression_keys_v1"] {
            XCTAssertEqual(defaults.stringArray(forKey: key), ["quota-Claude-Weekly-80"], key)
        }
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

    // MARK: - The next period (1.68)

    /// One reading of the weekly window, `at` hours after the start, and the
    /// thresholds it announces. `reset`: its reset time, in hours after the
    /// start.
    private struct Reading {
        var at: Double = 0
        let used: Int
        var reset: Double?
        /// The reset time as the provider words it, in place of `reset`.
        var words: String?
        var isListed = true
        var announces = true
        let banners: [Int]

        func resets(from start: Date) -> [String: String] {
            let time = reset.map { sharedISO8601Formatter.string(from: start.addingTimeInterval($0 * 3600)) } ?? words
            return time.map { ["Claude": $0] } ?? [:]
        }
    }

    /// Both routes, each also with a relaunch before every reading.
    @MainActor
    private func check(_ readings: [Reading], _ name: String = "") async {
        for account in ["", Self.account] {
            for relaunched in [false, true] {
                setUpAgain()
                let mac = LocalMac(account: account)
                let start = mac.now
                for (step, reading) in readings.enumerated() {
                    let place = "\(name) reading \(step + 1), account \(!account.isEmpty), relaunched \(relaunched)"
                    if relaunched { mac.restart() }
                    mac.now = start.addingTimeInterval(reading.at * 3600)
                    let shown = await mac.refresh(
                        ["Claude": reading.used], resets: reading.resets(from: start), announces: reading.announces)
                    XCTAssertEqual(shown, reading.banners.map { "quota-Claude-Weekly-\($0)" }, place)
                    XCTAssertEqual(mac.listed.isEmpty, !reading.isListed || reading.used < 80, place)
                }
            }
        }
    }

    /// The Mac slept, or the app was closed, over the reset: no reading of the
    /// new period was below the threshold.
    @MainActor
    func testTheNextPeriodWarnsAgain() async {
        for (used, threshold) in [(85, 80), (96, 95)] {
            await check([
                Reading(used: 50, reset: 2, banners: []),
                Reading(used: used, reset: 2, banners: [threshold]),
                Reading(at: 4, used: used, reset: 5, banners: [threshold]),
                Reading(at: 4, used: used, reset: 5, banners: []),
            ], "\(used)%")
        }
        await check([
            Reading(used: 50, reset: 2, banners: []),
            Reading(used: 96, reset: 2, banners: [95]),
            Reading(at: 4, used: 85, reset: 5, banners: [80]),
            Reading(at: 4, used: 96, reset: 5, banners: [95]),
        ], "96%, 85%, 96%")
    }

    /// Two limits of one name are one alert, also in a new period.
    @MainActor
    func testTwoWindowsOfOneNameWarnOnceInTheNextPeriod() async {
        for account in ["", Self.account] {
            for relaunched in [false, true] {
                setUpAgain()
                let mac = LocalMac(account: account)
                let start = mac.now
                func refresh(_ used: Int, at: Double, reset: Double) async -> [String] {
                    if relaunched { mac.restart() }
                    mac.now = start.addingTimeInterval(at * 3600)
                    let time = sharedISO8601Formatter.string(from: start.addingTimeInterval(reset * 3600))
                    // Without a name of its own a window is "Weekly".
                    return await mac.refresh(
                        ["Claude": used, "Claude/Weekly": used], resets: ["Claude": time, "Claude/Weekly": time])
                }
                let place = "account \(!account.isEmpty), relaunched \(relaunched)"
                _ = await refresh(50, at: 0, reset: 2)
                var shown = await refresh(85, at: 0, reset: 2)
                XCTAssertEqual(shown, ["quota-Claude-Weekly-80"], place)
                shown = await refresh(85, at: 4, reset: 5)
                XCTAssertEqual(shown, ["quota-Claude-Weekly-80"], place)
            }
        }
    }

    /// Gemini's models, say: the alerts of "flash-lite" begin as those of "flash".
    @MainActor
    func testALimitIsNotTheOneItsNameBeginsWith() async {
        typealias Limit = (used: Int, reset: Double?)
        let courses: [(name: String, steps: [(at: Double, flash: Limit?, lite: Limit?, banners: [String])])] = [
            ("a new period of one", [
                (0, (50, 2), (50, 10), []),
                (0, (85, 2), (85, 10), ["flash-80", "flash-lite-80"]),
                (4, (85, 5), (85, 10), ["flash-80"]),
                (6, (50, 9), (85, 10), []),
            ]),
            ("the first reading of the other", [
                (0, (50, 2), nil, []),
                (1, (50, 2), (85, 10), []),
            ]),
            ("the other is not read for a while", [
                (0, (50, 5), (50, 10), []),
                (1, (50, 5), (85, 10), ["flash-lite-80"]),
                (2, (50, 5), nil, []),
                (3, (50, 5), (85, 10), []),
            ]),
            ("a banner of the other while one has no reset time", [
                (0, (50, 2), (50, 10), []),
                (0, (85, 2), (50, 10), ["flash-80"]),
                (3, (85, nil), (85, 10), ["flash-lite-80"]),
                (4, (85, 7), (85, 10), ["flash-80"]),
            ]),
        ]
        for (name, steps) in courses {
            for account in ["", Self.account] {
                for relaunched in [false, true] {
                    setUpAgain()
                    let mac = LocalMac(account: account)
                    let start = mac.now
                    for (number, step) in steps.enumerated() {
                        if relaunched { mac.restart() }
                        mac.now = start.addingTimeInterval(step.at * 3600)
                        let limits = ["Claude/flash": step.flash, "Claude/flash-lite": step.lite].compactMapValues { $0 }
                        let shown = await mac.refresh(
                            limits.mapValues(\.used),
                            resets: limits.compactMapValues { limit in
                                limit.reset.map { sharedISO8601Formatter.string(from: start.addingTimeInterval($0 * 3600)) }
                            })
                        XCTAssertEqual(
                            shown, step.banners.map { "quota-Claude-\($0)" },
                            "\(name), step \(number + 1), account \(!account.isEmpty), relaunched \(relaunched)")
                    }
                }
            }
        }
    }

    @MainActor
    func testAMovedResetIsNoNewPeriod() async {
        for minutes in [-1.0 / 60, 1.0 / 60, -5, 5, 59] {
            for at in [1.0, 2.5] {
                await check([
                    Reading(used: 50, reset: 2, banners: []),
                    Reading(used: 85, reset: 2, banners: [80]),
                    // Before the reset, and after it if there is still a later one.
                    Reading(at: at, used: 85, reset: 2 + minutes / 60, isListed: 2 + minutes / 60 > at, banners: []),
                ], "\(minutes) min, after \(at) h")
            }
        }
        // A limit that is full again five hours after now, whenever that is. Not
        // read for longer than that, it cannot be told from a new period.
        let start = [Reading(used: 50, reset: 5, banners: []), Reading(used: 85, reset: 5, banners: [80])]
        await check(start + (1...20).map { step in
            let at = Double(step * 70) / 60
            return Reading(at: at, used: 85, reset: at + 5, banners: [])
        } + [Reading(at: 30, used: 85, reset: 35, banners: [80])], "rolling")
    }

    /// Then nothing tells one period from the next but usage below the threshold.
    @MainActor
    func testWithoutAResetTimeItIsAsBefore() async {
        for words in [nil, "in 5 days", "2026-09-18 09:00 PDT", "1970-01-01T00:00:00Z"] {
            await check([
                Reading(used: 50, words: words, banners: []),
                Reading(used: 85, words: words, banners: [80]),
                Reading(at: 240, used: 85, words: words, banners: []),
                Reading(at: 240, used: 50, words: words, banners: []),
                Reading(at: 240, used: 85, words: words, banners: [80]),
            ], words ?? "none")
        }
    }

    /// The server keeps the last upload of a Mac that is asleep.
    @MainActor
    func testAnOldRowSaysNothing() async {
        await check([
            Reading(used: 50, reset: 2, banners: []),
            Reading(used: 85, reset: 2, banners: [80]),
            Reading(at: 3, used: 85, reset: 2, isListed: false, banners: []),
            Reading(at: 3.5, used: 96, reset: 2, isListed: false, banners: []),
            Reading(at: 4, used: 85, reset: 5, banners: [80]),
        ])
    }

    /// Installed, or updated, at 85%: that may have been so for days. What
    /// 1.67 noted without the reset times counts for nothing.
    @MainActor
    func testAFirstReadingIsOnlyListed() async {
        let old = "cli_pulse_local_quota_windows_v1"
        for account in ["", Self.account] {
            for relaunched in [false, true] {
                setUpAgain()
                UserDefaults.standard.set(["quota-Claude-Weekly-"], forKey: old)
                let mac = LocalMac(account: account)
                let place = "account \(!account.isEmpty), relaunched \(relaunched)"
                var shown = await mac.refresh(["Claude": 85])
                XCTAssertEqual(shown, [], place)
                XCTAssertEqual(mac.listed, ["quota-Claude-Weekly-80"], place)
                XCTAssertNil(UserDefaults.standard.object(forKey: old), place)
                if relaunched { mac.restart() }
                shown = await mac.refresh(["Claude": 96])
                XCTAssertEqual(shown, ["quota-Claude-Weekly-95"], "control: what comes next is announced, \(place)")
            }
        }
    }

    /// A push for the iPhone's widgets brings the new period's first reading.
    @MainActor
    func testARefreshThatMayNotAnnounceLeavesTheNewPeriod() async {
        await check([
            Reading(used: 50, reset: 2, banners: []),
            Reading(used: 85, reset: 2, banners: [80]),
            Reading(at: 4, used: 85, reset: 5, announces: false, banners: []),
            Reading(at: 4, used: 85, reset: 5, banners: [80]),
            Reading(at: 4, used: 85, reset: 5, banners: []),
        ])
    }

    /// Two readers of one limit, and only one of them knows its reset time.
    @MainActor
    func testAResetTimeThatComesLaterIsNoNewPeriod() async {
        await check([
            Reading(used: 50, reset: 2, banners: []),
            Reading(at: 3, used: 85, banners: [80]),
            Reading(at: 3, used: 85, reset: 5, banners: []),
        ], "first past it without a time")
        await check([
            Reading(used: 50, reset: 2, banners: []),
            Reading(used: 85, reset: 2, banners: [80]),
            Reading(at: 3, used: 85, banners: []),
            Reading(at: 3, used: 85, reset: 5, banners: [80]),
            Reading(at: 3, used: 85, reset: 5, banners: []),
        ], "past it before")
    }

    // MARK: - Resolve and Snooze (1.68)

    /// What the user does with the alert after a reading.
    private enum Answer { case nothing, resolve, snoozeForAnHour }

    /// As `check`, through the app. `resolvedBefore`: an earlier version has
    /// the alert as resolved for good.
    @MainActor
    private func checkApp(_ steps: [(reading: Reading, answer: Answer)], resolvedBefore: Bool = false) async throws {
        let id = "quota-Claude-Weekly-80"
        for account in ["", Self.account] {
            for relaunched in [false, true] {
                setUpAgain()
                if resolvedBefore {
                    UserDefaults.standard.set(
                        [id: [Date.distantFuture.timeIntervalSince1970, Date().timeIntervalSince1970 - 86_400]],
                        forKey: AlertSuppression.currentKey)
                }
                let mac = LocalMac(account: account, withApp: true)
                let start = mac.now
                for (step, (reading, answer)) in steps.enumerated() {
                    let place = "reading \(step + 1), account \(!account.isEmpty), relaunched \(relaunched)"
                    if relaunched { mac.restart() }
                    mac.now = start.addingTimeInterval(reading.at * 3600)
                    let shown = await mac.refresh(["Claude": reading.used], resets: reading.resets(from: start))
                    XCTAssertEqual(shown, reading.banners.map { "quota-Claude-Weekly-\($0)" }, place)
                    XCTAssertEqual(mac.listed, reading.isListed && reading.used >= 80 ? [id] : [], place)
                    let app = try XCTUnwrap(mac.app)
                    XCTAssertEqual(app.alerts.map(\.id), mac.listed, "control, \(place)")
                    if answer == .nothing { continue }
                    let alert = try XCTUnwrap(app.alerts.first, place)
                    if answer == .resolve {
                        await app.resolveAlert(alert)
                    } else {
                        await app.snoozeAlert(alert, minutes: 60)
                    }
                    XCTAssertEqual(app.alerts.map(\.id), [], place)
                }
            }
        }
    }

    /// Also when the provider's clock puts the reset a little later, and the
    /// reading at that moment is still of the old period.
    @MainActor
    func testAResolvedWarningIsBackInTheNextPeriod() async throws {
        try await checkApp([
            (Reading(used: 50, reset: 2, banners: []), .nothing),
            (Reading(used: 85, reset: 2, banners: [80]), .resolve),
            (Reading(at: 1, used: 85, reset: 2, isListed: false, banners: []), .nothing),
            (Reading(at: 2 + 1.0 / 3600, used: 85, reset: 2 + 61.0 / 3600, isListed: false, banners: []), .nothing),
            (Reading(at: 4, used: 85, reset: 5, banners: [80]), .nothing),
            (Reading(at: 4, used: 85, reset: 5, banners: []), .resolve),
            (Reading(at: 4.5, used: 85, reset: 5, isListed: false, banners: []), .nothing),
        ])
    }

    /// Then usage below the threshold ends it. It used to last 180 days.
    @MainActor
    func testWithoutAResetTimeAResolvedWarningLastsUntilUsageIsBelowIt() async throws {
        try await checkApp([
            (Reading(used: 50, banners: []), .nothing),
            (Reading(used: 85, banners: [80]), .resolve),
            (Reading(at: 240, used: 85, isListed: false, banners: []), .nothing),
            (Reading(at: 241, used: 50, banners: []), .nothing),
            (Reading(at: 242, used: 85, banners: [80]), .nothing),
        ])
    }

    /// Resolved in 1.67 or before, for good. The update brings none of these
    /// back, and the next period does.
    @MainActor
    func testAWarningResolvedInAnEarlierVersionStaysAwayUntilTheReset() async throws {
        try await checkApp([
            (Reading(used: 85, reset: 2, isListed: false, banners: []), .nothing),
            (Reading(at: 0.5, used: 85, reset: 2, isListed: false, banners: []), .nothing),
            (Reading(at: 1, used: 85, reset: 2, isListed: false, banners: []), .nothing),
            (Reading(at: 4, used: 85, reset: 5, banners: [80]), .nothing),
            (Reading(at: 4, used: 85, reset: 5, banners: []), .nothing),
        ], resolvedBefore: true)
    }

    /// Over the reset too.
    @MainActor
    func testASnoozeEndsWhenTheUserSaid() async throws {
        try await checkApp([
            (Reading(used: 50, reset: 2, banners: []), .nothing),
            (Reading(at: 1.5, used: 85, reset: 2, banners: [80]), .snoozeForAnHour),
            (Reading(at: 2.25, used: 85, reset: 7, isListed: false, banners: []), .nothing),
            (Reading(at: 2.75, used: 85, reset: 7, banners: [80]), .nothing),
            (Reading(at: 2.75, used: 85, reset: 7, banners: []), .nothing),
        ])
    }

    private func setUpAgain() {
        resetAccount()
        for key in Self.touchedDefaults { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func resetAccount() {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
    }

    /// The keys of `quotaReadings` and the ids are written apart.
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
            let prefixes = AlertGenerator.quotaReadings(of: [row], now: Date()).keys
            XCTAssertEqual(prefixes.count, count)
            let ids = AlertGenerator.evaluateQuotaAlerts(providers: [row]).compactMap { $0["id"] as? String }
            XCTAssertEqual(ids.count, count)
            XCTAssertEqual(Set(ids.compactMap(AlertGenerator.quotaWindowKey)), Set(prefixes))
        }
        // Two windows of one name: the fuller, and only from a current reading.
        let now = Date()
        let soon = sharedISO8601Formatter.string(from: now.addingTimeInterval(3600))
        let past = sharedISO8601Formatter.string(from: now.addingTimeInterval(-3600))
        let same = [
            TierDTO(name: "Weekly", quota: 100, remaining: 40), TierDTO(name: "Weekly", quota: 100, remaining: 10, reset_time: soon),
            TierDTO(name: "Weekly", quota: 100, remaining: 0, reset_time: past)]
        for tiers in [same, same.reversed()] {
            let reading = try XCTUnwrap(
                AlertGenerator.quotaReadings(of: [provider(tiers)], now: now)["quota-OpenRouter-Weekly-"])
            XCTAssertEqual(reading.used, 90)
            XCTAssertEqual(reading.reset, sharedISO8601Parse(soon))
        }
        // As full as each other: the one that has a reset time, and the last.
        let later = sharedISO8601Formatter.string(from: now.addingTimeInterval(7200))
        let even = [nil, later, soon].map { TierDTO(name: "Weekly", quota: 100, remaining: 10, reset_time: $0) }
        for tiers in [even, even.reversed()] {
            XCTAssertEqual(
                AlertGenerator.quotaReadings(of: [provider(tiers)], now: now)["quota-OpenRouter-Weekly-"]?.reset,
                sharedISO8601Parse(later))
        }
        // No limit's alert.
        for id in ["quota-Claude", "quota-Claude-Weekly", "session-1", "cpu-80"] {
            XCTAssertNil(AlertGenerator.quotaWindowKey(ofAlertID: id), id)
        }
    }
}

#endif
