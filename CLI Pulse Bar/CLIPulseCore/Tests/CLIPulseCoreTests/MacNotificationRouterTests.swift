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
    static func inertState(defaults: UserDefaults? = nil) -> AppState {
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
            defaults: defaults ?? UploadOutcomeTests.freshDefaults(),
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
        /// What the user types next.
        @Published var typed: String?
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
            .onChange(of: model.typed) { if let typed = $0 { query = typed } }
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

    // MARK: - What the user sees

    /// With a toolbar over its content when asked, as the notebook's has.
    private final class Window: NSWindow {
        var toolbarHeight: CGFloat = 0
        override var contentLayoutRect: NSRect {
            NSRect(x: 0, y: 0, width: frame.width, height: frame.height - toolbarHeight)
        }
    }

    /// Off screen, as the user's own screen is not for tests.
    private func window<Content: View>(_ content: Content, height: CGFloat = 300) -> Window {
        let window = Window(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.orderFrontRegardless()
        return window
    }

    /// Lets SwiftUI draw until `router` says what is expected, then asks once.
    private func shows(
        _ what: MacNotificationRouter.Shown, on router: MacNotificationRouter, after expected: Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        } while router.isInSight(what) != expected && Date() < deadline
        return router.isInSight(what)
    }

    /// The first view of its kind in the window.
    private func find<Found: NSView>(_: Found.Type, in window: NSWindow) -> Found? {
        func search(_ view: NSView?) -> Found? {
            guard let view else { return nil }
            return view as? Found ?? view.subviews.lazy.compactMap(search).first
        }
        return search(window.contentView)
    }

    private final class Marks: ObservableObject {
        @Published var shown: [MacNotificationRouter.Shown] = []
    }

    private struct MarkedViews: View {
        @ObservedObject var marks: Marks
        let router: MacNotificationRouter

        var body: some View {
            // The popover has its tabs above the list and a footer below it.
            VStack(spacing: 0) {
                Color.clear.frame(height: 60)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(marks.shown.indices, id: \.self) { index in
                            Text(verbatim: "view").background(OnScreenMark(shown: marks.shown[index], router: router))
                        }
                        // So that the last one is under the footer.
                        Color.clear.frame(height: 190 - 16 * CGFloat(marks.shown.count))
                        Text(verbatim: "last").background(OnScreenMark(shown: .card("last"), router: router))
                        Color.clear.frame(height: 2_000)
                    }
                }
                Color.clear.frame(height: 60)
            }
        }
    }

    /// A popover keeps its content when it closes, and another window of
    /// CLI Pulse can be in front then: what waits gets its banner.
    func testOnlyAnOpenWindowShowsAnything() throws {
        let router = MacNotificationRouter()
        router.isWindowInSight = { $0.isVisible }
        let (inPopover, inWindow) = (Marks(), Marks())
        let popover = window(MarkedViews(marks: inPopover, router: router))
        let other = window(MarkedViews(marks: inWindow, router: router))
        defer { [popover, other].forEach { $0.close() } }
        func shows(_ what: MacNotificationRouter.Shown, after expected: Bool) -> Bool {
            self.shows(what, on: router, after: expected)
        }

        XCTAssertFalse(shows(.card("a"), after: false), "nothing drawn")
        inPopover.shown = [.card("a"), .request("s-1")]
        XCTAssertTrue(shows(.card("a"), after: true))
        XCTAssertTrue(shows(.request("s-1"), after: true))
        XCTAssertFalse(shows(.request("s-2"), after: false), "another request")

        XCTAssertFalse(shows(.card("last"), after: false), "below the fold")
        let scroll = try XCTUnwrap(find(NSScrollView.self, in: popover))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 40))
        XCTAssertTrue(shows(.card("last"), after: true), "scrolled to")
        XCTAssertFalse(shows(.card("a"), after: false), "scrolled away")
        scroll.contentView.scroll(to: .zero)
        XCTAssertTrue(shows(.card("a"), after: true), "scrolled back")
        let height = try XCTUnwrap(find(OnScreenMark.MarkView.self, in: popover)).bounds.height
        XCTAssertGreaterThan(height, 5, "control")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: height * 0.8))
        XCTAssertFalse(shows(.card("a"), after: false), "only its edge")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: height * 0.2))
        XCTAssertTrue(shows(.card("a"), after: true), "most of it")
        scroll.contentView.scroll(to: .zero)
        popover.toolbarHeight = 100
        XCTAssertFalse(shows(.card("a"), after: false), "under the toolbar")
        popover.toolbarHeight = 0
        XCTAssertTrue(shows(.card("a"), after: true))

        popover.orderOut(nil)
        XCTAssertNotNil(find(OnScreenMark.MarkView.self, in: popover), "control: it keeps its content")
        XCTAssertTrue(other.isVisible, "control: another window is open")
        XCTAssertFalse(shows(.card("a"), after: false), "closed")
        XCTAssertFalse(shows(.request("s-1"), after: false), "closed")
        inWindow.shown = [.card("a")]
        XCTAssertTrue(shows(.card("a"), after: true), "in the other window")

        inWindow.shown = [.request("s-2")]
        XCTAssertTrue(shows(.request("s-2"), after: true), "the view shows another one now")
        XCTAssertFalse(shows(.card("a"), after: false), "and not the first any more")
        inWindow.shown = []
        XCTAssertFalse(shows(.request("s-2"), after: false), "the view is gone")
        popover.orderFrontRegardless()
        XCTAssertTrue(shows(.card("a"), after: true), "opened again")
    }

    /// The board itself: the cards that wait and are not scrolled away or
    /// filtered out.
    func testTheNotebookShowsTheCardsInSight() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("router-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let router = MacNotificationRouter.shared
        let isWindowInSight = router.isWindowInSight
        router.isWindowInSight = { $0.isVisible }
        defer { router.isWindowInSight = isWindowInSight }
        let digests = (0..<40).flatMap { index in
            [digest("a\(index)", project: "p\(index)", .needsYou), digest("b\(index)", project: "p\(index)")]
        }
        let projects = workbench(digests).projects
        let (first, last) = (try XCTUnwrap(projects.first), try XCTUnwrap(projects.last))
        func id(_ project: SessionWorkbench.Project, waits: Bool) throws -> String {
            try XCTUnwrap(project.cards.first { $0.waitsForUser == waits }).id
        }
        let model = Model()
        (model.onlyWaiting, model.query) = (false, "")
        let board = window(Harness(
            model: model, store: SessionNotebookStore(directory: folder), now: now,
            make: { self.workbench(digests, onlyWaiting: $0, query: $1) }), height: 600)
        defer { board.close() }
        func shows(_ card: String, after expected: Bool) -> Bool {
            self.shows(.card(card), on: router, after: expected)
        }

        XCTAssertTrue(shows(try id(first, waits: true), after: true))
        XCTAssertFalse(shows(try id(first, waits: false), after: false), "no banner is about a card that doesn't wait")
        XCTAssertFalse(shows(try id(last, waits: true), after: false), "far down the list")
        model.typed = try XCTUnwrap(last.name)
        XCTAssertTrue(shows(try id(last, waits: true), after: true), "found")
        XCTAssertFalse(shows(try id(first, waits: true), after: false), "the filter hides it")
        model.typed = ""
        XCTAssertTrue(shows(try id(first, waits: true), after: true))
        board.orderOut(nil)
        XCTAssertFalse(shows(try id(first, waits: true), after: false), "closed")
    }

    /// The request itself, wherever Approve and Reject are: the session's
    /// controls alone say nothing of one.
    func testTheTextOfARequestShowsIt() throws {
        let router = MacNotificationRouter.shared
        let isWindowInSight = router.isWindowInSight
        router.isWindowInSight = { $0.isVisible }
        defer { router.isWindowInSight = isWindowInSight }
        func request(_ id: String) -> ApprovalRequestView {
            ApprovalRequestView(approval: PendingApproval(
                approvalId: id, sessionId: "s-1", type: "Bash", title: "Bash", summary: "ls", toolMetadata: [:],
                status: "pending", createdAt: now, expiresAt: nil))
        }
        let tab = window(request("router-a"))
        defer { tab.close() }
        XCTAssertTrue(shows(.request("router-a"), on: router, after: true))
        XCTAssertFalse(shows(.request("router-b"), on: router, after: false))
        try XCTUnwrap(tab.contentView as? NSHostingView<ApprovalRequestView>).rootView = request("router-b")
        XCTAssertTrue(shows(.request("router-b"), on: router, after: true))
        XCTAssertFalse(shows(.request("router-a"), on: router, after: false), "answered")
    }

    /// What the tests replace: the live rule, and who asks for it.
    func testTheBannersAskForWhatTheUserSees() throws {
        func code(_ path: String) throws -> String {
            try String(contentsOf: Self.project.appendingPathComponent(path), encoding: .utf8)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let core = "CLIPulseCore/Sources/CLIPulseCore/"
        let router = try code(core + "MacNotifications.swift")
        XCTAssertTrue(router.contains("{ $0.isVisible && $0.occlusionState.contains(.visible) }"))
        XCTAssertTrue(router.contains("{ SessionBannerPoster.isAppInFront && isInSight(what) }"))
        XCTAssertTrue(try code(core + "SessionBanners.swift").contains(
            "isSeen: { MacNotificationRouter.shared.isSeen(.card($0)) }"))
        XCTAssertTrue(try code(core + "ManagedApprovalBanners.swift").contains(
            "= { MacNotificationRouter.shared.isSeen(.request($0)) }"))
        XCTAssertTrue(try code("CLI Pulse Bar/SessionsTab.swift").contains(
            "state.localPendingApprovals[session.id]?.min { $0.createdAt < $1.createdAt }"),
            "the request a banner is about")
    }
}
#endif
