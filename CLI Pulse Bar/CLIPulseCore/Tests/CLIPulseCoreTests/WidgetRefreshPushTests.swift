// 1.67: the server's silent push lets an iPhone's widgets update while the app
// is closed (`AppState.answerWidgetPush`). Up to 1.66 nothing received it.
//
// These drive the real `AppState` down the cloud route against a stub, after
// "Not now", so nothing of this Mac is read: the refresh is then the iPhone's.
// What the widgets would be given is recorded instead of written.

#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

@MainActor
final class WidgetRefreshPushTests: XCTestCase {

    private static let userID = "00000000-0000-0000-0000-00000000000a"
    private static let userPath = "/auth/v1/user"
    private static let healthPath = "/auth/v1/health"
    private static let alertsPath = "/rest/v1/alerts"
    private static let dailyRowsPath = "/rest/v1/rpc/get_daily_usage"
    private static let yieldPath = "/rest/v1/yield_score_daily"

    /// What a refresh and a restore write to the standard defaults.
    private static let touchedDefaults = [
        LocalScanConsentStore.key,
        "cli_pulse_previous_alert_ids_v1", "cli_pulse_previous_alert_suppression_keys_v1",
    ]
    private var savedDefaults: [(String, Any?)] = []
    private var written = Written()

    override func setUp() async throws {
        Self.resetSession()
        SessionRestoreStub.respond(Self.answer)
        savedDefaults = Self.touchedDefaults.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        LocalScanConsentStore.save(.declined)
        written = Written()
    }

    override func tearDown() async throws {
        Self.resetSession()
        for (key, value) in savedDefaults {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private static func resetSession() {
        SessionRestoreStub.reset()
        KeychainHelper.lockedForTesting = false
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionTokenStore.shared.resetForTesting()
    }

    // MARK: - Which push

    func test_only_a_silent_push_is_one() {
        XCTAssertTrue(WidgetRefreshPush.isOne(["aps": ["content-available": 1]]))
        XCTAssertFalse(WidgetRefreshPush.isOne(["aps": ["content-available": 1, "alert": ["title": "Example"]]]))
        XCTAssertFalse(WidgetRefreshPush.isOne(["aps": ["content-available": 0]]))
        XCTAssertFalse(WidgetRefreshPush.isOne(["aps": [String: Any]()]))
        XCTAssertFalse(WidgetRefreshPush.isOne([:]))
    }

    // MARK: - The figures

    /// One refresh, and one write that is done when the answer is given: iOS
    /// may suspend the app right after it.
    func test_a_push_brings_the_figures_and_the_widgets_have_them_when_it_is_answered() async throws {
        let state = await makeState()

        let answer = await state.answerWidgetPush()

        XCTAssertEqual(answer, .updated)
        XCTAssertEqual(SessionRestoreStub.count(Self.healthPath), 1)
        XCTAssertEqual(written.entries.count, 1, "not written before the answer, or written twice")
        let data = try XCTUnwrap(written.entries.first ?? nil)
        let payload = try JSONDecoder().decode(PublishedWidgetData.self, from: data)
        XCTAssertEqual(payload.providers.map(\.name), ["Claude"])
        XCTAssertFalse(state.answersWidgetPush)

        // `completeRefresh` publishes before the account's daily rows are read,
        // and again with them. On an iPhone they change nothing the widgets
        // show, so what it wrote first was complete, and nothing is written twice.
        state.adoptFetchedDailyUsage([DailyUsage(
            date: DateRange.ymd(Date()), provider: "Claude", model: "example-model",
            inputTokens: 9_000, cachedTokens: 0, outputTokens: 900, cost: 9)])
        await Self.widgetWritesEnd()
        XCTAssertEqual(written.entries.count, 1)
    }

    func test_fresh_figures_are_not_fetched_again() async {
        let state = await makeState()

        state.lastRefresh = Date().addingTimeInterval(-60)
        let fresh = await state.answerWidgetPush()
        XCTAssertEqual(fresh, .nothingToDo)
        XCTAssertEqual(SessionRestoreStub.count(Self.healthPath), 0)

        state.lastRefresh = Date().addingTimeInterval(-600)
        let old = await state.answerWidgetPush()
        XCTAssertEqual(old, .updated)
        XCTAssertEqual(SessionRestoreStub.count(Self.healthPath), 1)
    }

    /// The Forecast, Yield Score and settings reads follow the figures. Cut off
    /// by a suspension, what they bring would be missing in the app itself.
    func test_the_answer_waits_for_what_a_refresh_reads_afterwards() async {
        for path in [Self.dailyRowsPath, Self.yieldPath] {
            Self.resetSession()
            SessionRestoreStub.respond { $0.url?.path == path ? .held(200, "[]") : Self.answer($0) }
            let state = await makeState()
            var answer: WidgetRefreshPush.Outcome?
            let push = Task { @MainActor in answer = await state.answerWidgetPush() }
            await Self.until { SessionRestoreStub.count(path) == 1 && !state.isLoading }
            try? await Task.sleep(nanoseconds: 400_000_000)
            XCTAssertNotNil(state.lastRefresh, "control: the figures came")
            XCTAssertNil(answer, "answered while \(path) was out")

            SessionRestoreStub.releaseHeld(path: path)
            await push.value
            XCTAssertEqual(answer, .updated)
        }
    }

    // MARK: - Out of time

    /// The figures are there and only what follows them is late: the widgets
    /// get them.
    func test_a_late_forecast_does_not_keep_the_figures_from_the_widgets() async {
        SessionRestoreStub.respond { $0.url?.path == Self.dailyRowsPath ? .held(200, "[]") : Self.answer($0) }
        let state = await makeState()

        let answer = await state.answerWidgetPush(atMost: 3)

        XCTAssertEqual(SessionRestoreStub.count(Self.dailyRowsPath), 1, "control: it was asked for, and never came")
        XCTAssertEqual(answer, .updated)
        XCTAssertEqual(written.entries.count, 1)
    }

    func test_out_of_time_the_refresh_is_given_up_and_nothing_is_written() async {
        SessionRestoreStub.respond { $0.url?.path == Self.healthPath ? .held(200, "{}") : Self.answer($0) }
        let state = await makeState()

        let answer = await state.answerWidgetPush(atMost: 1.5)

        XCTAssertEqual(SessionRestoreStub.count(Self.healthPath), 1, "control: a refresh was out")
        XCTAssertEqual(answer, .failed)
        XCTAssertFalse(state.answersWidgetPush, "no refresh would announce an alert again")
        SessionRestoreStub.releaseHeld()
        await Self.until { !state.isLoading }
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.lastRefresh, "it went on behind the answer")
        await Self.widgetWritesEnd()
        XCTAssertTrue(written.entries.isEmpty)
    }

    // MARK: - The launch

    /// iOS launches the app for a push. The session is restored then, which
    /// brings a refresh of its own.
    func test_a_push_waits_for_the_launch_and_starts_no_second_refresh() async {
        SessionRestoreStub.respond { $0.url?.path == Self.userPath ? .held(200, Self.user) : Self.answer($0) }
        let state = await makeState(signedIn: false)
        AppState.persistAuthTokens(access: "access", refresh: "refresh-1")
        state.launchRestorePending = true

        let push = Task { @MainActor in await state.answerWidgetPush() }
        await Self.until { state.answersWidgetPush }
        let launch = Task { @MainActor in await state.restoreSession() }
        await Self.until { SessionRestoreStub.count(Self.userPath) == 1 }
        SessionRestoreStub.releaseHeld(path: Self.userPath)
        await launch.value
        state.stopRefreshLoop()

        let answer = await push.value
        XCTAssertEqual(answer, .updated)
        XCTAssertEqual(SessionRestoreStub.count(Self.healthPath), 1)
        XCTAssertEqual(written.entries.count, 1)
    }

    /// A push that launches the app while the iPhone is locked can restore
    /// nothing. The next one finds that app suspended, signed out, and not
    /// told that the iPhone was unlocked.
    func test_a_push_restores_the_session_a_locked_launch_could_not_read() async {
        let state = await makeState(signedIn: false)
        defer { state.cancelDeferredSessionRestore() }
        let clock = LockedKeychainTests.Clock()
        var unlocked = false
        state.deferredSessionRestoreClock = { clock.now }
        state.makeNetworkReturnMonitor = { LockedKeychainTests.NoNetworkMonitor() }
        state.isProtectedDataAvailable = { unlocked }
        AppState.persistAuthTokens(access: "access", refresh: "refresh-1")
        KeychainHelper.lockedForTesting = true

        await state.restoreSession()
        let locked = await state.answerWidgetPush()
        XCTAssertEqual(locked, .nothingToDo)
        XCTAssertNotNil(state.deferredSessionRestoreTask, "control: the restore was put off")
        XCTAssertEqual(SessionRestoreStub.paths(), [])

        KeychainHelper.lockedForTesting = false
        unlocked = true
        clock.now += 3_600
        let answer = await state.answerWidgetPush()
        state.stopRefreshLoop()
        XCTAssertEqual(answer, .updated)
        XCTAssertTrue(state.isAuthenticated)
        XCTAssertEqual(written.entries.count, 1)
    }

    // MARK: - Nothing to do

    func test_nothing_is_sent_when_locked_signed_out_or_in_demo() async {
        let locked = await makeState()
        locked.isProtectedDataAvailable = { false }
        let signedOut = await makeState(signedIn: false)
        let demo = await makeState()
        demo.isDemoMode = true

        for (name, state) in [("locked", locked), ("signed out", signedOut), ("Demo", demo)] {
            let answer = await state.answerWidgetPush()
            XCTAssertEqual(answer, .nothingToDo, name)
            XCTAssertFalse(state.refreshOwedAfterUnlock, "\(name): the unlock would run a refresh nobody asked for")
            XCTAssertFalse(state.answersWidgetPush, name)
        }
        XCTAssertEqual(SessionRestoreStub.paths(), [])
        XCTAssertTrue(written.entries.isEmpty)
    }

    // MARK: - Alerts

    /// Through the callbacks `AppState` gives each refresh; only the banner
    /// itself is recorded. The refresh here is the launch's own, which the push
    /// is waiting for.
    func test_a_push_shows_no_banner_and_the_next_refresh_does() async {
        let id = "alert-\(UUID().uuidString)"
        SessionRestoreStub.respond { request in
            guard request.url?.path == Self.alertsPath else { return Self.answer(request) }
            return .status(200, #"[{"id":"\#(id)","type":"Example","severity":"Warning","title":"Example"}]"#)
        }
        let state = await makeState()
        XCTAssertTrue(state.refreshContext().notificationsEnabled, "control")
        var banners: [String] = []
        func refresh() async {
            await state.dataRefreshManager.refreshAll(
                context: state.refreshContext(),
                callbacks: Self.callbacks(of: state) { banners.append($0.id) })
        }

        state.launchRestorePending = true
        let push = Task { @MainActor in await state.answerWidgetPush() }
        await Self.until { state.answersWidgetPush }
        await refresh()
        XCTAssertEqual(state.alerts.map(\.id), [id], "control: the alert came")
        XCTAssertEqual(banners, [], "a banner out of a push")
        state.launchRestorePending = false
        let answer = await push.value
        XCTAssertEqual(answer, .updated)

        await refresh()
        XCTAssertEqual(banners, [id], "the push took the alert's banner")
        await refresh()
        XCTAssertEqual(banners, [id], "control: once")
    }

    // MARK: - The app target

    /// SwiftPM does not build the iPhone app, and no other check reads these keys.
    func test_the_iphone_app_is_set_up_to_receive_it() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CLI Pulse Bar iOS")
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        XCTAssertEqual(info["UIBackgroundModes"] as? [String], ["remote-notification"])
        XCTAssertNil(info["NSSupportsLiveActivities"], "the app has no Live Activity")

        let delegate = try String(contentsOf: app.appendingPathComponent("iOSAppDelegate.swift"), encoding: .utf8)
        let start = try XCTUnwrap(delegate.range(of: "didReceiveRemoteNotification userInfo: [AnyHashable: Any]"))
        let end = try XCTUnwrap(delegate.range(of: "\n    }\n", range: start.upperBound..<delegate.endIndex))
        let handler = delegate[start.lowerBound..<end.lowerBound]
        // In front, a refresh that runs meanwhile would hold back its banners.
        XCTAssertTrue(handler.contains("guard application.applicationState == .background,"), "\(handler)")
        XCTAssertTrue(handler.contains("WidgetRefreshPush.isOne(userInfo)"), "\(handler)")
        XCTAssertTrue(handler.contains("switch await state.answerWidgetPush() {"), "\(handler)")
    }

    // MARK: - Helpers

    /// What the widgets were given (nil: taken away), in order. Slow on
    /// purpose: an answer that does not wait for the write comes before it.
    private final class Written: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Data?] = []
        func add(_ data: Data?) {
            usleep(200_000)
            lock.withLock { items.append(data) }
        }
        var entries: [Data?] { lock.withLock { items } }
    }

    private static let user = #"{"id":"\#(userID)","email":"someone@example.test"}"#

    /// Every read of a launch and of a refresh, answered.
    private static func answer(_ request: URLRequest) -> SessionRestoreStub.Answer {
        switch request.url?.path {
        case userPath: return .status(200, user)
        case "/rest/v1/profiles":
            return .status(200, #"[{"paired":true,"name":"Someone","email":"someone@example.test"}]"#)
        case healthPath, "/rest/v1/rpc/dashboard_summary": return .status(200, "{}")
        case "/rest/v1/rpc/evaluate_budget_alerts": return .status(200, #"{"alerts_created":0}"#)
        case "/rest/v1/rpc/provider_summary":
            return .status(200, #"[{"provider":"Claude","today_usage":1200,"total_usage":3400,"quota":100,"remaining":40}]"#)
        default: return .status(200, "[]")
        }
    }

    private func makeState(signedIn: Bool = true) async -> AppState {
        let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
            session: SessionRestoreStub.session(), providerAccountFlags: .init(readV2: false, writeV2: false))
        let defaults = UploadOutcomeTests.freshDefaults()
        let state = AppState(
            runtimeEnvironment: RefreshAfterSessionRestoreTests.refreshRuntime(publishesWidgets: true),
            defaults: defaults,
            api: api,
            dataRefreshManager: DataRefreshManager(
                api: api, localRuntime: .outcomeTest(), hostIdentity: HostIdentity(provider: { "test-mac" }),
                uploadOutcomes: UploadOutcomeTracker(reporter: RecordingUploadReporter(), defaults: defaults, log: { _ in })),
            performLaunchSetup: false)
        let written = self.written
        state.storeWidgetData = { written.add($0) }
        if signedIn {
            await api.installExternalAuthenticatedSession(
                accessToken: "access", refreshToken: "refresh-1", userID: Self.userID, transitionGeneration: 0)
            state.userId = Self.userID
            state.isAuthenticated = true
            state.isPaired = true
            XCTAssertEqual(state.refreshRoute, .cloud)
        }
        return state
    }

    /// The state's own callbacks, with the banner recorded: the live one needs
    /// an app bundle.
    private static func callbacks(
        of state: AppState, banner: @escaping (AlertRecord) -> Void
    ) -> DataRefreshManager.Callbacks {
        let live = state.refreshCallbacks()
        return DataRefreshManager.Callbacks(
            isAuthenticated: live.isAuthenticated,
            setLoading: live.setLoading,
            setLastError: live.setLastError,
            setServerOnline: live.setServerOnline,
            applyPayload: live.applyPayload,
            sendNotification: banner,
            announcesAlerts: live.announcesAlerts,
            afterRefresh: live.afterRefresh,
            handleTokenExpired: live.handleTokenExpired,
            activeSuppressedAlertIDs: live.activeSuppressedAlertIDs,
            setNeedsFolderAccess: live.setNeedsFolderAccess,
            setScanVerdict: live.setScanVerdict,
            publishScanFirst: live.publishScanFirst,
            setCollectorOutcomes: live.setCollectorOutcomes)
    }

    private static func widgetWritesEnd() async {
        await withCheckedContinuation { ended in AppState.widgetWriteQueue.async { ended.resume() } }
    }

    private static func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
#endif
