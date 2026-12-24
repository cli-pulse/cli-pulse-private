#if os(macOS)
import AppKit
import SwiftUI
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

    /// Nothing live: no helper, no Keychain, no network.
    static func inertState() -> AppState {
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
        let state = Self.inertState(), router = Router()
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
        let state = Self.inertState(), router = Router()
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

    /// In local mode every launch ends its restore on the Overview, which can
    /// be after the click that launched the app was followed.
    func testALaunchInLocalModeKeepsTheTabOfTheClick() {
        defer { UserDefaults.standard.removeObject(forKey: AppState.localModeEnabledKey) }
        let clicks: [(Router.Destination, AppState.Tab)] = [
            (.alerts, .alerts), (.providers, .providers), (.managedSession("local-7"), .sessions),
        ]
        for (destination, tab) in clicks {
            let state = Self.inertState(), router = Router()
            router.start(state: state)
            router.open(destination)
            router.openWindow = { _ in }
            state.applyColdLaunchLanding(.localMode, startRefreshing: false)
            XCTAssertTrue(state.isLocalMode)
            XCTAssertEqual(state.selectedTab, tab)
        }

        let state = Self.inertState()
        state.applyColdLaunchLanding(.localMode, startRefreshing: false)
        XCTAssertEqual(state.selectedTab, .overview, "without a click")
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

    // MARK: - The card in the notebook

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func digest(_ id: String, project: String = "app", _ state: SessionDigestState = .idle) -> SessionDigest {
        SessionDigest(
            key: "claude:\(id)", aliasKeys: [], tool: .claude, sessionId: id, cwd: "/work/\(project)",
            state: state, stateSince: now, waitReason: state == .needsYou ? .finished : nil, lastActivity: now,
            origin: .terminal, logPaths: [])
    }

    private func workbench(
        _ digests: [SessionDigest], onlyWaiting: Bool = false, query: String = "", done: Set<String> = []
    ) -> SessionWorkbench {
        SessionWorkbench.make(
            digests: digests, options: .init(onlyWaiting: onlyWaiting, query: query),
            note: { key, _ in
                var note = SessionNotebook.SessionNote()
                note.done = done.contains(key)
                return note
            },
            projectNote: { _ in "" }, folderExists: { _ in false })
    }

    private func card(_ id: String, in workbench: SessionWorkbench) throws -> (id: String, project: String) {
        for project in workbench.projects {
            for card in project.cards + project.done where card.key == "claude:\(id)" { return (card.id, project.id) }
        }
        return try XCTUnwrap(nil, "no card for \(id)")
    }

    func testAFocusTurnsOffTheFiltersThatHideItsCard() throws {
        typealias Board = SessionWorkbenchBoard
        let digests = [digest("waits", .needsYou), digest("idle"), digest("done", .needsYou)]
        let all = workbench(digests, done: ["claude:done"])
        let waiting = workbench(digests, onlyWaiting: true, done: ["claude:done"])
        let (waits, idle, done) = (try card("waits", in: all), try card("idle", in: all), try card("done", in: all))
        func step(
            _ focus: String?, _ workbench: SessionWorkbench, filtering: Bool = false, onlyWaiting: Bool, reading: Bool = false
        ) -> Board.FocusStep {
            Board.focusStep(focus, in: workbench, filtering: filtering, onlyWaiting: onlyWaiting, reading: reading)
        }

        XCTAssertEqual(step(nil, waiting, onlyWaiting: true), .nothing)
        // It still waits: the filter stays.
        XCTAssertEqual(
            step(waits.id, waiting, onlyWaiting: true), .show(card: waits.id, project: waits.project, done: false))
        // It doesn't any more, or was marked done.
        for focus in [idle, done] { XCTAssertEqual(step(focus.id, waiting, onlyWaiting: true), .showAll) }
        XCTAssertEqual(step(idle.id, all, onlyWaiting: false), .show(card: idle.id, project: idle.project, done: false))
        XCTAssertEqual(step(done.id, all, onlyWaiting: false), .show(card: done.id, project: done.project, done: true))
        // What is typed goes first, and only when it hides the card: "Waiting
        // for you" may not have to change.
        let typed = workbench(digests, onlyWaiting: true, query: "other", done: ["claude:done"])
        XCTAssertEqual(step(waits.id, typed, filtering: true, onlyWaiting: true), .clearFilter)
        XCTAssertEqual(
            step(waits.id, waiting, filtering: true, onlyWaiting: true),
            .show(card: waits.id, project: waits.project, done: false))
        // Not there: later, while the logs are being read; then never.
        XCTAssertEqual(step("s-gone", waiting, onlyWaiting: true, reading: true), .nothing)
        XCTAssertEqual(step("s-gone", typed, filtering: true, onlyWaiting: true, reading: true), .nothing)
        XCTAssertEqual(step("s-gone", all, onlyWaiting: false), .forget)
    }

    private final class Model: ObservableObject {
        @Published var focus: String?
        /// The filters the board was last drawn with.
        var onlyWaiting = true
        var query = "p0"
    }

    /// Holds the filters as `SessionWorkbenchView` does, in the view: SwiftUI
    /// limits how often such a value may change in one frame.
    private struct Harness: View {
        @ObservedObject var model: Model
        @State private var onlyWaiting: Bool
        @State private var query: String
        let store: SessionNotebookStore
        let now: Date
        let make: (Bool, String) -> SessionWorkbench

        init(
            model: Model, store: SessionNotebookStore, now: Date, make: @escaping (Bool, String) -> SessionWorkbench
        ) {
            self.model = model
            _onlyWaiting = State(initialValue: model.onlyWaiting)
            _query = State(initialValue: model.query)
            (self.store, self.now, self.make) = (store, now, make)
        }

        var body: some View {
            (model.onlyWaiting, model.query) = (onlyWaiting, query)
            return ScrollView {
                SessionWorkbenchBoard(
                    workbench: make(onlyWaiting, query), store: store, onlyWaiting: $onlyWaiting,
                    showAutomated: .constant(false), hidePersonalInfo: false, usage: [], showsCost: false, now: now,
                    focus: $model.focus, query: $query)
            }
        }
    }

    /// The board itself, off screen: a click on a banner scrolls to the card
    /// of a project far down the list, also when the window has only opened.
    func testTheBoardScrollsToTheCard() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("router-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let digests = (0..<40).flatMap { index in
            [digest("a\(index)", project: "p\(index)", .needsYou), digest("b\(index)", project: "p\(index)")]
        }
        let done: Set<String> = ["claude:b39"]
        let all = workbench(digests, done: done)
        let last = try XCTUnwrap(all.projects.last)
        let far = try XCTUnwrap((last.cards + last.done).first { !$0.waitsForUser }, "in the last project")

        for clickedFirst in [true, false] {
            let model = Model()
            if clickedFirst { model.focus = far.id }
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: 300),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: Harness(
                model: model, store: SessionNotebookStore(directory: folder), now: now,
                make: { self.workbench(digests, onlyWaiting: $0, query: $1, done: done) }))
            window.orderFrontRegardless()
            func pump(_ timeout: TimeInterval, until reached: () -> Bool) {
                let deadline = Date().addingTimeInterval(timeout)
                repeat {
                    // No layout by hand: that splits up the frame in which
                    // the filters change, and hides a step that got lost.
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                } while !reached() && Date() < deadline
            }
            func offset() -> CGFloat {
                func find(_ view: NSView?) -> NSScrollView? {
                    guard let view else { return nil }
                    if let scroll = view as? NSScrollView { return scroll }
                    return view.subviews.lazy.compactMap(find).first
                }
                return find(window.contentView)?.contentView.bounds.minY ?? -1
            }
            if !clickedFirst {
                pump(0.3) { false }
                XCTAssertEqual(offset(), 0, "nothing was clicked")
                model.focus = far.id
            }
            pump(10) { model.focus == nil && offset() > 1_000 }
            XCTAssertNil(model.focus, "done with it")
            XCTAssertEqual(model.query, "", "the text hid the card")
            XCTAssertFalse(model.onlyWaiting, "the card doesn't wait any more")
            XCTAssertGreaterThan(offset(), 1_000, "clicked first: \(clickedFirst)")
        }
    }
}
#endif
