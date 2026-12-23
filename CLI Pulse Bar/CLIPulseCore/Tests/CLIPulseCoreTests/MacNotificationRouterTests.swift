#if os(macOS)
import UserNotifications
import XCTest
@testable import CLIPulseCore

/// 1.67: what a click on a notification opens. No test target builds the app,
/// so its scene and its menu bar label are read as text.
@MainActor
final class MacNotificationRouterTests: XCTestCase {
    private typealias Router = MacNotificationRouter

    // MARK: - From a banner to its place

    func testEveryIdentifierHasItsDestination() throws {
        let banners: [String: Router.Destination] = [
            "clipulse.session.s-0a1b2c": .card("s-0a1b2c"),
            "clipulse.approval.local-7.b": .managedSession("local-7.b"),
            "clipulse.quota-reset.Claude.Weekly": .providers,
        ]
        for (identifier, destination) in banners {
            XCTAssertEqual(Router.destination(for: identifier), destination, identifier)
        }

        // An alert's banner has the alert's id: what the generator makes, and
        // the ids our server and the helper send.
        let provider = ProviderUsage(
            provider: "Claude", today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "normal", cost_status_week: "normal", quota: nil, remaining: nil,
            tiers: [TierDTO(name: "Weekly", quota: 100, remaining: 5)], status_text: "ok",
            trend: [], recent_sessions: [], recent_errors: [])
        let quota = AlertGenerator.evaluateQuotaAlerts(providers: [provider], thresholds: [80, 95])
        let device = AlertGenerator.generate(device: .init(cpuUsage: 95, memoryUsage: 40), sessions: [])
        let generated = (quota + device).compactMap { $0["id"] as? String }
        XCTAssertGreaterThanOrEqual(generated.count, 2)
        for identifier in generated + ["proc-cpu-example", "5F9C1C0E-0000-4000-8000-000000000001", ""] {
            XCTAssertEqual(Router.destination(for: identifier), .alerts, identifier)
        }
    }

    private func makeState() -> AppState {
        // Nothing live: no helper, no Keychain, no network.
        AppState(
            runtimeEnvironment: .init(
                channel: .production, bundleIdentifier: "test.notification-router",
                fixedUserHome: nil, resolvedFixedUserHome: nil,
                capabilities: .init(
                    allowsTelemetry: false, allowsUnsandboxedMigration: false, allowsHelperRegistration: false,
                    allowsPermissionSnapshot: false, allowsStoreKitBootstrap: false, allowsLiveCollection: false,
                    allowsWidgetPublishing: false, allowsProductionCloudEndpoints: false,
                    allowsPassiveDiscovery: false, allowsInMemoryDemoRendering: false,
                    allowsBookmarkRestoration: false, allowsPetRestoration: false,
                    allowsHelperManifestRefresh: false, allowsAppUpdateRefresh: false,
                    allowsCurrencyNetworkRefresh: false, allowsCloudSessionRestore: false,
                    allowsBackgroundActivityAssertion: false),
                allowsProductionCloudEndpoints: false, shouldResetQAExperience: false),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                           session: SessionRestoreStub.session()),
            performLaunchSetup: false)
    }

    func testAClickOpensItsPlace() {
        let state = makeState(), router = Router()
        router.start(state: state)
        var opened: [String] = []
        router.openWindow = { opened.append($0) }
        XCTAssertEqual(opened, [], "nothing was clicked")

        state.selectedTab = .overview
        router.open(.alerts)
        XCTAssertEqual(state.selectedTab, .alerts)
        router.open(.providers)
        XCTAssertEqual(state.selectedTab, .providers)
        router.open(.managedSession("local-7"))
        XCTAssertEqual(state.selectedTab, .sessions)
        XCTAssertEqual(state.selectedManagedSessionID, "local-7")
        XCTAssertEqual(opened, Array(repeating: Router.windowID, count: 3))
        XCTAssertNil(router.focusedCard)

        router.open(.card("s-1"))
        XCTAssertEqual(router.focusedCard, "s-1")
        XCTAssertEqual(opened.last, SessionWorkbenchView.windowID)
    }

    /// The session it had open goes with the account.
    func testASignOutClosesTheManagedSession() throws {
        let auth = try String(
            contentsOf: Self.project.appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/AuthManager.swift"),
            encoding: .utf8)
        let signedOut = try XCTUnwrap(auth.range(of: "func applySignedOutState() {"))
        let end = try XCTUnwrap(auth.range(of: "\n    }\n", range: signedOut.upperBound..<auth.endIndex))
        XCTAssertTrue(auth[signedOut.upperBound..<end.lowerBound].contains("selectedManagedSessionID = nil"))
    }

    /// A click can launch the app, before the menu bar label is there.
    func testAClickBeforeTheWindowActionIsKept() {
        let state = makeState(), router = Router()
        state.selectedTab = .overview
        router.start(state: state)
        router.open(.alerts)
        XCTAssertEqual(state.selectedTab, .overview)
        var opened: [String] = []
        router.openWindow = { opened.append($0) }
        XCTAssertEqual(opened, [Router.windowID])
        XCTAssertEqual(state.selectedTab, .alerts)
        router.openWindow = { opened.append($0) }
        XCTAssertEqual(opened, [Router.windowID], "once")
    }

    // MARK: - The notification center

    func testATestRunHasNoNotificationCenter() async {
        XCTAssertNil(LiveMacNotices.center)
        let notices = LiveMacNotices()
        notices.show(id: "clipulse.session.s-1", title: "Example", body: "Example", at: nil)
        notices.withdraw(["clipulse.session.s-1"])
        let (delivered, pending) = (await notices.delivered(prefix: ""), await notices.pending(prefix: ""))
        XCTAssertEqual(delivered, [])
        XCTAssertEqual(pending, [:])
    }

    func testABannerForLaterKeepsItsMoment() throws {
        let moment = Date(timeIntervalSince1970: 4_000_000_000)
        let parts = LiveMacNotices.trigger(at: moment).dateComponents
        XCTAssertEqual(parts.timeZone, .gmt)
        for zone in ["Asia/Tokyo", "America/Los_Angeles"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            XCTAssertEqual(calendar.date(from: parts), moment, zone)
        }
    }

    // MARK: - In the app

    private static let project = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func appSource() throws -> String {
        try String(contentsOf: Self.project.appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"), encoding: .utf8)
    }

    /// macOS gives the click that launched the app only to a delegate that is
    /// there before the launch ends.
    func testTheAppSetsTheDelegateInInit() throws {
        let app = try appSource()
        XCTAssertEqual(app.components(separatedBy: "MacNotificationRouter.shared.start(").count, 2, "once")
        let start = try XCTUnwrap(app.range(of: "MacNotificationRouter.shared.start(state: state)"))
        let initializer = try XCTUnwrap(app.range(of: "\n    init() {"))
        let body = try XCTUnwrap(app.range(of: "\n    var body: some Scene {"))
        XCTAssertTrue((initializer.upperBound..<body.lowerBound).contains(start.lowerBound))
        XCTAssertTrue(app[..<start.lowerBound].suffix(120).contains("allowsLiveCollection"), "never in QA runs")
        // Not inside a closure, which runs later: two levels in, the
        // initializer's and the condition's.
        let line = try XCTUnwrap(app[..<start.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).last)
        XCTAssertEqual(line, "            ")
        let router = try String(
            contentsOf: Self.project.appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/MacNotifications.swift"),
            encoding: .utf8)
        XCTAssertTrue(router.contains("LiveMacNotices.center?.delegate = self"))
    }

    func testTheLabelHandsOverOpenWindow() throws {
        let app = try appSource()
        let label = try XCTUnwrap(app.range(of: "struct MenuBarLabel: View {"))
        let handOver = try XCTUnwrap(app.range(of: "MacNotificationRouter.shared.openWindow = {"))
        XCTAssertLessThan(label.lowerBound, handOver.lowerBound)
        XCTAssertFalse(app[label.upperBound..<handOver.lowerBound].contains("\nstruct "))
        XCTAssertTrue(app[..<handOver.lowerBound].suffix(40).contains(".onAppear {"))
        let action = app[handOver.upperBound...].prefix(160)
        XCTAssertTrue(action.contains("openWindow(id: id)"))
        XCTAssertTrue(action.contains("NSApplication.shared.activate(ignoringOtherApps: true)"))

        let scene = try XCTUnwrap(app.range(of: "id: MacNotificationRouter.windowID) {\n            MenuBarView()"))
        for object in ["appState", "appState.subscriptionManager", "appState.authState", "appState.alertState", "appState.providerState"] {
            XCTAssertTrue(app[scene.upperBound...].prefix(420).contains(".environmentObject(\(object))"), object)
        }
    }

    /// The text of every banner goes through one of two places, which hide
    /// personal information (`sendNotification`) or are given text that does.
    func testNotificationsAreBuiltInTwoPlaces() throws {
        var files: [String] = []
        for folder in ["CLI Pulse Bar", "CLI Pulse Bar iOS", "CLI Pulse Bar Watch", "CLI Pulse Widgets",
                       "CLIPulseHelper", "CLIPulseCore/Sources"] {
            let root = Self.project.appendingPathComponent(folder)
            let found = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            let sources = found.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(sources.isEmpty, folder)
            for file in sources where try String(contentsOf: file, encoding: .utf8).contains("UNMutableNotificationContent(") {
                files.append(file.lastPathComponent)
            }
        }
        XCTAssertEqual(files.sorted(), ["DataRefreshManager.swift", "MacNotifications.swift"])
    }
}
#endif
