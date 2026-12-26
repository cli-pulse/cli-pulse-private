#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: the notification for a limit that should be back. Nothing reads the
/// limit when it comes, so what was planned has to be right.
@MainActor
final class QuotaResetNoticesTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let hour: TimeInterval = 3600
    private static let day: TimeInterval = 86_400

    /// What macOS has still to show, and Notification Center. Both stay while
    /// CLI Pulse is not running.
    private final class Center: MacNotices {
        var now = QuotaResetNoticesTests.now
        private(set) var planned: [String: Date] = [:]
        private(set) var shown: [String] = []
        private(set) var texts: [[String]] = []
        /// The next answer takes this long.
        var turns = 1

        func show(id: String, title: String, body: String, at: Date?) {
            XCTAssertNotNil(at, "planned, not shown at once")
            planned[id] = at
            texts.append([title, body])
        }

        func withdraw(_ ids: [String]) {
            for id in ids { planned[id] = nil }
            shown.removeAll(where: ids.contains)
        }

        func delivered(prefix: String) async -> Set<String> {
            await Task.yield()
            return Set(shown.filter { $0.hasPrefix(prefix) })
        }

        /// As `LiveMacNotices`: not one whose time has passed.
        func pending(prefix: String) async -> [String: Date] {
            let wait = turns
            turns = 1
            for _ in 0..<wait { await Task.yield() }
            return planned.filter { $0.key.hasPrefix(prefix) && $0.value > now }
        }

        func showWhatIsDue() {
            for id in planned.filter({ $0.value <= now }).keys.sorted() {
                planned[id] = nil
                shown.append(id)
            }
        }
    }

    // MARK: - Rows

    private static func iso(_ seconds: TimeInterval, from date: Date = now) -> String {
        sharedISO8601Formatter.string(from: date.addingTimeInterval(seconds))
    }

    private static func tier(
        _ name: String, _ used: Int, in seconds: TimeInterval?, role: TierRole? = nil, from date: Date = now
    ) -> TierDTO {
        TierDTO(name: name, quota: 100, remaining: 100 - used, reset_time: seconds.map { iso($0, from: date) }, role: role)
    }

    private static func row(
        _ provider: String, _ tiers: [TierDTO] = [], used: Int? = nil, reset: String? = nil
    ) -> ProviderUsage {
        ProviderUsage(
            provider: provider, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "normal", cost_status_week: "normal", quota: used.map { _ in 100 },
            remaining: used.map { 100 - $0 }, reset_time: reset, tiers: tiers, status_text: "ok",
            trend: [], recent_sessions: [], recent_errors: [])
    }

    private struct Step: Equatable {
        /// Seconds from `now`.
        var add: [String: TimeInterval] = [:]
        var remove: [String] = []
    }

    /// `QuotaResetNotices.plan`, with the ids and times written short.
    private func plan(
        _ rows: [ProviderUsage], enabled: Set<String>? = nil, critical: Int = 95, pending: [String: TimeInterval] = [:],
        now: Date = now
    ) -> Step {
        let prefix = MacNotificationRouter.quotaResetPrefix
        let step = QuotaResetNotices.plan(
            rows: rows, enabled: enabled ?? Set(rows.map(\.provider)), critical: critical,
            pending: Dictionary(uniqueKeysWithValues: pending.map { (prefix + $0.key, now.addingTimeInterval($0.value)) }),
            now: now)
        for notice in step.add { XCTAssertEqual(notice.id, prefix + notice.provider + "." + notice.tier) }
        return Step(
            add: Dictionary(uniqueKeysWithValues: step.add.map {
                (String($0.id.dropFirst(prefix.count)), $0.fireAt.timeIntervalSince(now).rounded())
            }),
            remove: step.remove.map { String($0.dropFirst(prefix.count)) })
    }

    // MARK: - What is planned

    func testOnlyPastTheCriticalLevel() {
        for (used, critical, isPlanned) in [
            (94, 95, false), (95, 95, true), (100, 95, true), (110, 95, true), (85, 95, false), (85, 80, true),
        ] {
            XCTAssertEqual(
                plan([Self.row("Claude", [Self.tier("5h Window", used, in: 2 * Self.hour)])], critical: critical),
                Step(add: isPlanned ? ["Claude.5h Window": 2 * Self.hour + 60] : [:]), "\(used)% of \(critical)%")
        }
        XCTAssertEqual(
            plan([Self.row("Kilo", used: 99, reset: Self.iso(Self.day))]), Step(add: ["Kilo.Overall": Self.day + 60]))
    }

    func testAVendorWordingSchedulesNothing() {
        for reset in [nil, "", "in 5 days", "2h 15m", Self.iso(0), Self.iso(-60)] {
            XCTAssertEqual(plan([Self.row("Kilo", used: 99, reset: reset)]), Step(), reset ?? "nil")
        }
    }

    /// "Should be back" would be false: Warp's bonus and Alibaba's credits expire
    /// then, and Zed's row is the share of the month that has passed.
    func testATimeThatIsNoResetSchedulesNothing() {
        let now = Date()
        let warp = WarpCollector().buildResult(.init(
            isUnlimited: false, requestLimit: 100, requestsUsed: 98, nextRefreshTime: Self.iso(Self.day, from: now),
            bonusGranted: 100, bonusRemaining: 1, bonusExpiration: Self.iso(Self.day, from: now))).usage
        let zed = ZedCollector.buildResult(.init(
            planV3: "zed_free", githubLogin: "someone", editUsed: 1, editLimit: .limited(100),
            cycleStart: now.addingTimeInterval(-60 * Self.day), cycleEnd: now.addingTimeInterval(Self.day),
            hasOverdueInvoices: false)).usage
        let alibaba = AlibabaTokenPlanCollector.buildResult(.init(
            planName: nil, used: nil, total: 1000, remaining: 10, resetsAt: now.addingTimeInterval(Self.day))).usage
        let rows = [warp, zed, alibaba]
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: rows, thresholds: [95]).compactMap { $0["id"] as? String }
        XCTAssertEqual(alerts, [
            "quota-Warp-Requests-95", "quota-Warp-Bonus Credits-95", "quota-Zed-Billing Cycle-95",
            "quota-Alibaba Token Plan-Token Plan-95",
        ], "control")
        XCTAssertEqual(Set(plan(rows, now: now).add.keys), ["Warp.Requests"])
    }

    /// As the cards: no Antigravity limits in the App Store app, none that has
    /// reset, and for Claude only limits it reported.
    func testALimitThatIsNotShownHasNoNotice() {
        let gemini = Self.row("Gemini", [
            Self.tier("Gemini (5h)", 97, in: Self.hour), Self.tier("Gemini (Weekly)", 40, in: 3 * Self.day),
        ], used: 97, reset: Self.iso(Self.hour))
        XCTAssertEqual(plan([gemini]), Step(add: ["Gemini.Gemini (5h)": Self.hour + 60]), "control")
        XCTAssertEqual(plan([gemini.withoutAntigravityLimits()]), Step())
        let later = Self.now.addingTimeInterval(2 * Self.hour)
        XCTAssertEqual(plan([gemini.withoutPastLimits(now: later)], now: later), Step())

        XCTAssertEqual(plan([Self.row("Claude", used: 99, reset: Self.iso(Self.hour))]), Step())
        XCTAssertEqual(plan([Self.row("Claude", [
            Self.tier("Daily Routines", 99, in: Self.hour),
            TierDTO(name: "Opus only", quota: 0, remaining: 0, reset_time: Self.iso(Self.hour)),
        ])]), Step())
    }

    // MARK: - The week

    func testAUsedUpWeekSilencesTheShorterWindow() {
        typealias Row = (_ week: Int, _ weekReset: TimeInterval?) -> ProviderUsage
        let codex: Row = { Self.row("Codex", [
            Self.tier("5h Window", 97, in: 2 * Self.hour, role: .primary), Self.tier("Weekly", $0, in: $1, role: .secondary)]) }
        // What versions before 1.55 and the helpers send has no roles.
        let olderCodex: Row = { Self.row("Codex", [Self.tier("5h Window", 97, in: 2 * Self.hour), Self.tier("Weekly", $0, in: $1)]) }
        let claude: Row = { Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour), Self.tier("Weekly", $0, in: $1)]) }
        for row in [codex, olderCodex, claude] {
            let name = row(0, nil).provider
            let short = "\(name).5h Window", week = "\(name).Weekly"
            XCTAssertEqual(plan([row(100, 3 * Self.day)]), Step(add: [week: 3 * Self.day + 60]), "only the week itself")
            XCTAssertEqual(plan([row(100, nil)]), Step(), "nobody knows when")
            XCTAssertEqual(plan([row(100, nil)], pending: [week: Self.day]), Step(), "but its own notice stays")
            XCTAssertEqual(
                plan([row(99, 3 * Self.day)]), Step(add: [short: 2 * Self.hour + 60, week: 3 * Self.day + 60]), "a little is left")
            XCTAssertEqual(
                plan([row(100, Self.hour)]), Step(add: [short: 2 * Self.hour + 60, week: Self.hour + 60]), "back before it")
            // Planned before the week was used up, or due now.
            for due in [2 * Self.hour, 30] {
                XCTAssertEqual(
                    plan([row(100, 3 * Self.day)], pending: [short: due, week: 3 * Self.day + 60]), Step(remove: [short]))
            }
            // Also when this reading has the week alone.
            let full = row(100, 3 * Self.day)
            let weekAlone = Self.row(name, full.tiers.filter { $0.name == "Weekly" })
            XCTAssertEqual(
                plan([weekAlone], pending: [short: 2 * Self.hour, week: 3 * Self.day + 60]), Step(remove: [short]))
            XCTAssertEqual(
                plan([weekAlone], pending: [short: 4 * Self.day, week: 3 * Self.day + 60]), Step(), "the week is back before it")
        }
        // Another provider's week says nothing about its other limits.
        XCTAssertEqual(
            plan([Self.row("Kimi", [Self.tier("5h Window", 97, in: 2 * Self.hour), Self.tier("Weekly", 100, in: 3 * Self.day)])]),
            Step(add: ["Kimi.5h Window": 2 * Self.hour + 60, "Kimi.Weekly": 3 * Self.day + 60]))
    }

    // MARK: - What is planned already

    private static let claude = "Claude.5h Window"

    func testAMovedResetReplacesAndASecondDoesNot() async {
        for shift: TimeInterval in [-59, -1, 0, 1, 59] {
            XCTAssertEqual(
                plan([Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour + shift)])],
                     pending: [Self.claude: 2 * Self.hour + 60]), Step(), "\(shift) s")
        }
        for shift: TimeInterval in [-3600, -60, 60, 3600] {
            XCTAssertEqual(
                plan([Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour + shift)])],
                     pending: [Self.claude: 2 * Self.hour + 60]), Step(add: [Self.claude: 2 * Self.hour + 60 + shift]), "\(shift) s")
        }

        // Two limits of one name share the id: always the first.
        let first = Self.tier("Window", 97, in: Self.hour), second = Self.tier("Window", 98, in: 3 * Self.hour)
        XCTAssertEqual(plan([Self.row("Kilo", [first, second])]), Step(add: ["Kilo.Window": Self.hour + 60]))
        XCTAssertEqual(plan([Self.row("Kilo", [first, second])], pending: ["Kilo.Window": Self.hour + 60]), Step())
        XCTAssertEqual(
            plan([Self.row("Kilo", [first, Self.tier("Window", 1, in: 3 * Self.hour)])], pending: ["Kilo.Window": Self.hour + 60]),
            Step(), "nor does the other one withdraw it")

        let center = Center(), notices = QuotaResetNotices(notices: center, now: { center.now })
        for reading in 0..<30 {
            center.now = Self.now.addingTimeInterval(Double(reading) * 120)
            notices.update(
                [Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour + Double(reading % 5) - 2)])],
                enabled: ["Claude"], critical: 95)
            await notices.work?.value
        }
        XCTAssertEqual(center.planned.count, 1)
        XCTAssertEqual(center.texts.count, 1, "handed to macOS once")
    }

    func testARefreshAtTheResetDoesNotCancelIt() {
        let fresh = Self.row("Claude", [Self.tier("5h Window", 0, in: 5 * Self.hour)])
        for due: TimeInterval in [1, 60, 300] {
            XCTAssertEqual(plan([fresh], pending: [Self.claude: due]), Step(), "due in \(due) s")
        }
        // The provider gave the limit back before that time.
        for due: TimeInterval in [301, 2 * Self.hour] {
            XCTAssertEqual(plan([fresh], pending: [Self.claude: due]), Step(remove: [Self.claude]), "due in \(due) s")
        }
    }

    func testAFailedReadKeepsAndATurnedOffProviderRemoves() {
        let pending = [Self.claude: 2 * Self.hour, "Claude.Opus only": 2 * Self.hour]
        let readings: [String: [ProviderUsage]] = [
            "nothing": [],
            "no limits": [Self.row("Claude")],
            "another limit": [Self.row("Claude", [Self.tier("Weekly", 10, in: 3 * Self.day)])],
            "no time": [Self.row("Claude", [Self.tier("5h Window", 97, in: nil)])],
            "a time that has passed": [Self.row("Claude", [Self.tier("5h Window", 97, in: -Self.hour)])],
        ]
        for (name, rows) in readings {
            XCTAssertEqual(plan(rows, enabled: ["Claude"], pending: pending), Step(), name)
            XCTAssertEqual(
                plan(rows, enabled: ["Codex"], pending: pending), Step(remove: [Self.claude, "Claude.Opus only"]), "off, \(name)")
        }
        XCTAssertEqual(
            plan([Self.row("Claude", [Self.tier("5h Window", 10, in: Self.hour)])], pending: pending),
            Step(remove: [Self.claude]), "control: read, and below the threshold")
        XCTAssertEqual(
            plan([], enabled: ["Kimi", "z.ai"], pending: ["Kimi.Weekly": 600, "Kimi K2.Weekly": 600, "z.ai.Weekly": 600]),
            Step(remove: ["Kimi K2.Weekly"]))
    }

    func testTheThresholdChangesWhileANoticeIsPlanned() async {
        let center = Center(), notices = QuotaResetNotices(notices: center, now: { center.now })
        let row = Self.row("Claude", [Self.tier("5h Window", 90, in: 2 * Self.hour)])
        for (critical, planned) in [(85, 1), (95, 0), (90, 1)] {
            notices.update([row], enabled: ["Claude"], critical: critical)
            await notices.work?.value
            XCTAssertEqual(center.planned.count, planned, "\(critical)%")
        }
    }

    /// macOS shows it without CLI Pulse, and late if the Mac slept. Neither the
    /// next start nor the readings after it bring it again.
    func testItComesOnceAlsoAfterAQuitOrASleep() async {
        let afterwards = [
            "read again": Self.row("Claude", [Self.tier("5h Window", 0, in: 9 * Self.hour)]),
            "not read since": Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour)]),
        ]
        for (name, reading) in afterwards {
            for sleeps in [false, true] {
                let center = Center()
                var notices = QuotaResetNotices(notices: center, now: { center.now })
                notices.update(
                    [Self.row("Claude", [Self.tier("5h Window", 97, in: 2 * Self.hour)])], enabled: ["Claude"], critical: 95)
                await notices.work?.value

                center.now = Self.now.addingTimeInterval(4 * Self.hour)
                if !sleeps { center.showWhatIsDue() }
                notices = QuotaResetNotices(notices: center, now: { center.now })
                notices.update([reading], enabled: ["Claude"], critical: 95)
                await notices.work?.value
                center.showWhatIsDue()
                XCTAssertEqual(center.shown, [MacNotificationRouter.quotaResetPrefix + Self.claude], "\(name), sleeps \(sleeps)")
                XCTAssertEqual(center.planned, [:], name)
                XCTAssertEqual(center.texts.count, 1, name)
            }
        }
    }

    // MARK: - The text

    func testTheTextClaimsNoMoreThanIsKnown() async throws {
        let center = Center(), notices = QuotaResetNotices(notices: center, now: { center.now })
        notices.update([Self.row("Claude", [Self.tier("Weekly", 97, in: Self.hour)])], enabled: ["Claude"], critical: 95)
        await notices.work?.value
        XCTAssertEqual(
            center.texts, [[L10n.quotaReset.title("Claude"), L10n.quotaReset.body(L10n.quotaTier.localized("Weekly"))]])

        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/Resources")
        func strings(_ language: String) throws -> [String: String] {
            try XCTUnwrap(NSDictionary(
                contentsOf: resources.appendingPathComponent("\(language).lproj/Localizable.strings")) as? [String: String])
        }
        XCTAssertEqual(try strings("en")["quota_reset.title"], "%@ limit should be back")
        for language in ["en", "es", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try strings(language)
            for key in ["quota_reset.title", "quota_reset.body"] {
                let text = try XCTUnwrap(table[key])
                // The name goes in. A percentage would be old when it is shown.
                XCTAssertEqual(text.components(separatedBy: "%").count, 2, "\(language) \(key)")
                XCTAssertTrue(text.contains("%@"), "\(language) \(key)")
            }
            for key in ["quota_reset.title", "quota_reset.body", "settings.session_quota_hint"] {
                XCTAssertNil(table[key]?.rangeOfCharacter(from: .decimalDigits), "\(language) \(key)")
            }
        }
    }

    // MARK: - In the app

    private static let touchedDefaults = [
        "cli_pulse_notifications", "cli_pulse_session_quota_notifications", AlertThresholdsStore.key,
        LocalScanConsentStore.key, LocalScanConsentStore.v2Key, AppState.localModeEnabledKey,
        "cli_pulse_previous_alert_ids_v1", "cli_pulse_previous_alert_suppression_keys_v1", "cli_pulse_local_quota_windows_v1",
        "cli_pulse_quota_window_resets_v1",
    ]
    private var savedDefaults: [(String, Any?)] = []

    override func setUp() async throws {
        savedDefaults = Self.touchedDefaults.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for key in Self.touchedDefaults { UserDefaults.standard.removeObject(forKey: key) }
        LocalScanConsentStore.save(.granted)
        resetAccount()
    }

    override func tearDown() async throws {
        resetAccount()
        for (key, value) in savedDefaults {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private func resetAccount() {
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
    }

    /// The app without collectors, helper, Keychain or network.
    private func makeApp() -> (AppState, Center) {
        let state = AppState(
            runtimeEnvironment: RefreshAfterSessionRestoreTests.refreshOnlyRuntime,
            defaults: UploadOutcomeTests.freshDefaults(),
            api: APIClient(
                supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon", session: SessionRestoreStub.session()),
            performLaunchSetup: false)
        let center = Center()
        center.now = Date()
        state.quotaResetNotices = QuotaResetNotices(notices: center, now: { center.now })
        state.providerConfigs = [ProviderKind.claude, .codex].map { ProviderConfig(kind: $0, isEnabled: true) }
        return (state, center)
    }

    private func payload(_ rows: [ProviderUsage]) -> DataRefreshManager.RefreshPayload {
        .init(
            dashboard: DashboardSummary(
                total_usage_today: 0, total_estimated_cost_today: 0, cost_status: "Estimated", total_requests_today: 0,
                active_sessions: 0, online_devices: 0, unresolved_alerts: 0, provider_breakdown: [], top_projects: [],
                trend: [], recent_activity: [], risk_signals: [], alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: 0)),
            providers: rows, providerAccounts: [], sessions: [], devices: [], alerts: [], locallySupplementedProviders: [],
            tierLimitWarning: nil, lastRefresh: Date(), isLocalMode: true, costUsageScanResult: nil)
    }

    private static func usedUp(_ provider: String) -> ProviderUsage {
        row(provider, [tier("5h Window", 97, in: 2 * hour, from: Date())])
    }

    private func planned(_ state: AppState, _ center: Center) async -> [String] {
        await state.quotaResetNotices.work?.value
        // For a step that did not wait for the one before it.
        for _ in 0..<100 { await Task.yield() }
        return center.planned.keys.map { String($0.dropFirst(MacNotificationRouter.quotaResetPrefix.count)) }.sorted()
    }

    /// The card's 5-hour limit reads used up while the week is
    /// (`QuotaBindingCap`). The notice goes by what was read.
    func testItIsPlannedFromWhatWasReadAndNotFromTheCard() async {
        let (state, center) = makeApp()
        state.providerConfigs.append(ProviderConfig(kind: .kimiK2, isEnabled: true))
        let now = Date()
        state.refreshCallbacks().applyPayload(payload([
            Self.row("Codex", [
                Self.tier("5h Window", 40, in: 2 * Self.hour, role: .primary, from: now),
                Self.tier("Weekly", 100, in: 3 * Self.day, role: .secondary, from: now),
            ]),
            Self.row("Claude", [
                Self.tier("5h Window", 40, in: 2 * Self.hour, from: now), Self.tier("Weekly", 100, in: 3 * Self.day, from: now),
            ]),
            Self.usedUp("Kilo"), Self.usedUp("Kimi K2"),
        ]))
        XCTAssertEqual(state.providers.prefix(2).map { $0.tiers.first?.remaining }, [0, 0], "control: the cards")
        let ids = await planned(state, center)
        XCTAssertEqual(ids, ["Claude.Weekly", "Codex.Weekly"],
                       "and none for a provider that is not turned on, or is retired")
    }

    /// As the refreshes, which a QA build does not have.
    func testAnAppThatMayReadNothingPlansNothing() async {
        let state = MacNotificationRouterTests.inertState(), center = Center()
        center.now = Date()
        state.quotaResetNotices = QuotaResetNotices(notices: center, now: { center.now })
        state.providerConfigs = [ProviderConfig(kind: .claude, isEnabled: true)]
        state.refreshCallbacks().applyPayload(payload([Self.usedUp("Claude")]))
        let ids = await planned(state, center)
        XCTAssertEqual(ids, [])
    }

    func testTurningItOffWithdrawsWhatIsPlannedAtOnce() async {
        let steps: [(String, @MainActor (AppState, Bool) -> Void, [String])] = [
            ("Desktop notifications", { $0.notificationsEnabled = $1 }, []),
            ("Session quota notifications", { $0.sessionQuotaNotifications = $1 }, []),
            ("Claude", { $0.setProviderEnabled(.claude, isEnabled: $1) }, ["Codex.5h Window"]),
        ]
        let all = [Self.claude, "Codex.5h Window"]
        let rows = [Self.usedUp("Claude"), Self.usedUp("Codex")]
        for (name, turn, left) in steps {
            let (state, center) = makeApp()
            state.refreshCallbacks().applyPayload(payload(rows))
            var ids = await planned(state, center)
            XCTAssertEqual(ids, all, "control, \(name)")
            turn(state, false)
            ids = await planned(state, center)
            XCTAssertEqual(ids, left, name)
            state.refreshCallbacks().applyPayload(payload(rows))
            ids = await planned(state, center)
            XCTAssertEqual(ids, left, "still off, \(name)")
            turn(state, true)
            state.refreshCallbacks().applyPayload(payload(rows))
            ids = await planned(state, center)
            XCTAssertEqual(ids, all, "on again, \(name)")
        }
    }

    /// Also what a refresh that ends in the same moment is still planning, and
    /// what one plans that ends after it.
    func testASignOutAndNotNowWithdrawEverything() async {
        let ends: [(String, @MainActor (AppState) -> Void)] = [
            ("sign-out", { $0.applySignedOutState() }), ("Not now", { $0.localScanConsent = .declined }),
        ]
        for (name, end) in ends {
            LocalScanConsentStore.save(.granted)
            let (state, center) = makeApp()
            state.refreshCallbacks().applyPayload(payload([Self.usedUp("Claude")]))
            var ids = await planned(state, center)
            XCTAssertEqual(ids, [Self.claude])
            center.now = Date().addingTimeInterval(3 * Self.hour)
            center.showWhatIsDue()
            center.now = Date()
            XCTAssertEqual(center.shown.count, 1, "control, \(name)")

            let late = state.refreshCallbacks()
            center.turns = 50
            state.refreshCallbacks().applyPayload(payload([Self.usedUp("Codex")]))
            end(state)
            ids = await planned(state, center)
            XCTAssertEqual(ids, [], name)
            XCTAssertEqual(center.texts.count, 2, "control: planned before \(name)")
            XCTAssertEqual(center.shown, [], name)

            late.applyPayload(payload([Self.usedUp("Claude")]))
            ids = await planned(state, center)
            XCTAssertEqual(ids, [], "a refresh that began before \(name)")
        }
    }

    /// Without a sign-out in between. The same account's restored session, and
    /// a first sign-in, take nothing away.
    func testAnotherAccountTakesTheNoticesAway() async {
        let (state, center) = makeApp()
        state.refreshCallbacks().applyPayload(payload([Self.usedUp("Claude")]))
        for (account, left) in [("first", [Self.claude]), ("first", [Self.claude]), ("second", [])] {
            state.applyAuthenticatedState(
                AuthSessionState(userId: account, userName: "n", userEmail: "e@x.test", isPaired: false))
            let ids = await planned(state, center)
            XCTAssertEqual(ids, left, account)
        }
    }

    /// Both routes hand over the reset times. The account's figures are enough,
    /// so each Mac of an account plans its own, also after "Not now"; an alert
    /// that was dismissed or snoozed changes nothing here.
    func testBothRoutesPlanIt() async {
        let reset = Self.iso(2 * Self.hour, from: Date())
        for account in ["", "00000000-0000-0000-0000-00000000000a"] {
            for dismissed: Set<String> in [[], ["quota-Claude-5h Window-95"]] {
                resetAccount()
                SessionRestoreStub.respond { request in
                    switch request.url?.path {
                    case "/auth/v1/health", "/rest/v1/rpc/dashboard_summary": return .status(200, "{}")
                    case "/rest/v1/rpc/evaluate_budget_alerts": return .status(200, #"{"alerts_created":0}"#)
                    case "/rest/v1/rpc/provider_summary":
                        return .status(200, #"[{"provider":"Claude","today_usage":0,"total_usage":0,"quota":100,"remaining":3,"#
                            + #""tiers":[{"name":"5h Window","quota":100,"remaining":3,"reset_time":"\#(reset)"}]}]"#)
                    default: return .status(200, "[]")
                    }
                }
                let (state, center) = makeApp()
                if !account.isEmpty { state.localScanConsent = .declined }
                let alerts = await refresh(state, account: account, dismissed: dismissed)
                XCTAssertEqual(alerts, dismissed.isEmpty ? ["quota-Claude-5h Window-95"] : [], "control")
                let ids = await planned(state, center)
                XCTAssertEqual(ids, [Self.claude], "account \(!account.isEmpty), dismissed \(!dismissed.isEmpty)")
            }
        }
    }

    /// One refresh of `state` over the local route, or with an account over the
    /// cloud route, where this Mac reads nothing itself. The alerts it lists.
    private func refresh(_ state: AppState, account: String, dismissed: Set<String>) async -> [String] {
        let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon", session: SessionRestoreStub.session(),
            providerAccountFlags: .init(readV2: false, writeV2: false))
        let local = [Self.usedUp("Claude")]
        let manager = DataRefreshManager(
            api: api,
            localRuntime: .init(
                prepareCredentials: {}, collectAccountPass: { _ in .empty }, readHelperSnapshot: { _ in .empty },
                scanLocal: {
                    LocalScanResult(sessions: [], providers: local, totalUsage: 0, activeSessionCount: 0)
                },
                scanCostUsage: { CostUsageScanResult(entries: []) }, logProvidersWithoutAccess: { [] },
                syncLegacyQuotas: { _, _ in false }, syncDailyUsage: { _, _ in .signedOut },
                syncAccountQuotas: { _, _ in false }, emptyAntigravityLimits: { _ in .noneThere }, isSandboxed: { false },
                recordLocalHistory: { _, _, _ in }),
            hostIdentity: HostIdentity(provider: { "test-mac" }),
            uploadOutcomes: UploadOutcomeTracker(
                reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }))
        await api.installExternalAuthenticatedSession(
            accessToken: "access", refreshToken: "refresh-1", userID: account, transitionGeneration: 0)
        let apply = state.refreshCallbacks().applyPayload
        var alerts: [String] = []
        await manager.refreshAll(
            context: .init(
                isAuthenticated: !account.isEmpty, isDemoMode: false, isPaired: !account.isEmpty, isLoading: false,
                notificationsEnabled: true, sessionQuotaNotificationsEnabled: true, authenticatedUserID: account,
                providerConfigs: [], providers: [], maxProviders: 100, currentTierName: "Free",
                tierResolutionState: .resolvedConfirmed, isLocalMode: account.isEmpty,
                localScanConsent: account.isEmpty ? .granted : .declined, localScanConsentV2: .declined),
            callbacks: .init(
                isAuthenticated: { !account.isEmpty }, setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                applyPayload: { alerts = $0.alerts.map(\.id); apply($0) }, sendNotification: { _ in },
                announcesAlerts: { true }, afterRefresh: {}, handleTokenExpired: { _ in },
                activeSuppressedAlertIDs: { dismissed }, setNeedsFolderAccess: { _ in }, setScanVerdict: { _ in },
                publishScanFirst: { _ in }, setCollectorOutcomes: { _ in }))
        return alerts
    }
}
#endif
