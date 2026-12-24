import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.67: the banners for sessions CLI Pulse started. The helper, its sessions
/// and every text here are made up.
@MainActor
final class ManagedApprovalBannersTests: XCTestCase {
    /// The helper's end of the event stream.
    @MainActor
    private final class Helper {
        /// What the next connections find: nil when nothing answers.
        var isRunning = true
        private(set) var connections = 0
        private var reader: CheckedContinuation<LocalSessionEvent?, Error>?

        nonisolated func connect() -> AsyncThrowingStream<LocalSessionEvent, Error> {
            let isNew = Once()
            return AsyncThrowingStream { try await self.next(isFirst: isNew.take()) }
        }

        private final class Once: @unchecked Sendable {
            private var isNew = true
            func take() -> Bool { defer { isNew = false }; return isNew }
        }

        private func next(isFirst: Bool) async throws -> LocalSessionEvent? {
            if isFirst { connections += 1 }
            guard isRunning else { throw SessionControlError.helperNotRunning }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { reader = $0 }
            } onCancel: {
                Task { @MainActor in self.answer(nil) }
            }
        }

        private func answer(_ event: LocalSessionEvent?) {
            reader?.resume(returning: event)
            reader = nil
        }

        /// Until the app asks for the next event: it is done with the last.
        func idle(file: StaticString = #filePath, line: UInt = #line) async {
            for _ in 0..<5_000 where reader == nil { try? await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertNotNil(reader, "connected", file: file, line: line)
        }

        func send(_ events: LocalSessionEvent..., file: StaticString = #filePath, line: UInt = #line) async {
            for event in events {
                await idle(file: file, line: line)
                answer(event)
            }
            await idle(file: file, line: line)
        }

        /// The connection ends; `isRunning` says whether the next one works.
        func hangUp(isRunning: Bool) async {
            await idle()
            self.isRunning = isRunning
            answer(nil)
        }
    }

    /// The app with the switch on, signed in and paired; a helper; a clock
    /// that only `pass` moves.
    @MainActor
    private final class Mac {
        let state = MacNotificationRouterTests.inertState()
        let helper = Helper()
        let notices = RecordedNotices()
        let clock = BannerClock()
        let banners = ManagedApprovalBanners()
        var deviceID: String? = "device-1"
        var hides = false
        var isInFront = false
        private var seen = 0

        init(isWanted: Bool = true) {
            clock.runsOnSleep = false
            state.notificationsEnabled = true
            state.sessionWaitingNotifications = isWanted
            state.isDemoMode = false
            state.isAuthenticated = true
        }

        func start() {
            let helper = helper
            banners.start(
                state: state, deviceID: { [unowned self] in deviceID }, events: { helper.connect() }, notices: notices,
                hidesPersonalInfo: { [unowned self] in hides }, isAppInFront: { [unowned self] in isInFront },
                now: { [clock] in clock.now }, sleep: { [clock] in try await clock.sleep($0) })
        }

        /// The ids of the sessions that got ("+") and lost ("-") a banner
        /// since the last call, once everything so far is dealt with.
        func changes() async -> [String] {
            if let poster = banners.poster { await clock.settle(poster) }
            defer { seen = notices.log.count }
            return notices.log[seen...].map {
                $0.replacingOccurrences(of: MacNotificationRouter.approvalPrefix, with: "")
            }
        }

        func pass(_ seconds: TimeInterval) async -> [String] {
            if let poster = banners.poster { await clock.settle(poster) }
            clock.pass(seconds)
            return await changes()
        }
    }

    private var saved: [(String, Any?)] = []

    override func setUp() async throws {
        saved = ["cli_pulse_notifications", "cli_pulse_session_waiting_notifications", "cli_pulse_demo_mode"]
            .map { ($0, UserDefaults.standard.object(forKey: $0)) }
    }

    override func tearDown() async throws {
        for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
    }

    private func request(
        _ id: String, session: String = "s-1", at seconds: TimeInterval = 0, provider: String = "claude",
        project: String? = "example-shop"
    ) -> PendingApproval {
        let at = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
        var metadata = ["provider": provider, "tool_name": "Bash", "tool_input": "rm zebra.txt"]
        metadata["cwd_basename"] = project
        return PendingApproval(
            approvalId: id, sessionId: session, type: "Bash", title: "Bash zebra", summary: "rm zebra.txt",
            toolMetadata: metadata, status: "pending", createdAt: at, expiresAt: at.addingTimeInterval(60))
    }

    private func snapshot(_ approvals: PendingApproval...) -> LocalSessionEvent {
        .subscribed(sessionId: nil, managedSessions: [], pendingApprovals: approvals)
    }

    private func resolved(_ id: String, session: String = "s-1", as status: String = "approved") -> LocalSessionEvent {
        .approvalResolved(sessionId: session, approvalId: id, decision: status, status: status)
    }

    // MARK: - One banner

    func testParallelRequestsMakeOneBanner() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(
            snapshot(), .approvalRequested(approval: request("a")), .approvalRequested(approval: request("b", at: 0.1)),
            .approvalRequested(approval: request("c", at: 0.2)),
            .approvalRequested(approval: request("d", session: "s-2")))
        var changes = await mac.changes()
        XCTAssertEqual(changes, [], "held: the user may be answering")
        changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes.sorted(), ["+s-1", "+s-2"])

        await mac.helper.send(
            resolved("b"), resolved("c"), .approvalRequested(approval: request("e", at: 3)))
        changes = await mac.pass(10)
        XCTAssertEqual(changes, [], "the first one still waits")
    }

    /// The next one can come right after an answer, and is one more to answer.
    func testTheNextRequestIsNewHoweverSoonItComes() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(snapshot(), .approvalRequested(approval: request("a")))
        var changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-1"])
        await mac.helper.send(resolved("a"), .approvalRequested(approval: request("b", at: 3)))
        changes = await mac.changes()
        XCTAssertEqual(changes, ["-s-1"])
        changes = await mac.pass(SessionBannerPolicy.projectGap)
        XCTAssertEqual(changes, ["+s-1"])
    }

    /// The terminal banners go by it (`SessionBanners`).
    func testTheOldestClaudeRequestSaysSinceWhen() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(snapshot(), .approvalRequested(approval: request("a", provider: "codex")))
        XCTAssertNil(mac.banners.claudeRequestedAt, "Codex")
        let first = request("b", session: "s-2", at: 3), second = request("c", session: "s-3", at: 5)
        await mac.helper.send(.approvalRequested(approval: first), .approvalRequested(approval: second))
        XCTAssertEqual(mac.banners.claudeRequestedAt, first.createdAt)
        await mac.helper.send(resolved("b", session: "s-2"))
        XCTAssertEqual(mac.banners.claudeRequestedAt, second.createdAt)
    }

    func testAnsweredExpiredCancelledAndStoppedWithdraw() async {
        for end in [
            resolved("a"), resolved("a", as: "rejected"), resolved("a", as: "expired"), resolved("a", as: "cancelled"),
            .sessionStopped(sessionId: "s-1", exitCode: 0),
        ] {
            let mac = Mac()
            mac.start()
            await mac.helper.send(snapshot(), .approvalRequested(approval: request("a")))
            var changes = await mac.pass(SessionBannerPolicy.hold)
            XCTAssertEqual(changes, ["+s-1"])
            await mac.helper.send(resolved("other"), .sessionStopped(sessionId: "s-2", exitCode: 0))
            changes = await mac.changes()
            XCTAssertEqual(changes, [], "another session's")
            await mac.helper.send(end)
            changes = await mac.changes()
            XCTAssertEqual(changes, ["-s-1"], "\(end)")
        }
    }

    func testExpiryNeedsNoEvent() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(snapshot(), .approvalRequested(approval: request("a")))
        var changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-1"])
        changes = await mac.pass(50)
        XCTAssertEqual(changes, [])
        changes = await mac.pass(8)
        XCTAssertEqual(changes, ["-s-1"], "denied after a minute")
    }

    func testTheSessionOnScreenGetsNone() async {
        let mac = Mac()
        mac.start()
        mac.isInFront = true
        mac.state.selectedTab = .sessions
        mac.state.selectedManagedSessionID = "s-1"
        await mac.helper.send(
            snapshot(), .approvalRequested(approval: request("a")),
            .approvalRequested(approval: request("b", session: "s-2")))
        var changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-2"])
        mac.state.selectedTab = .overview
        await mac.helper.send(resolved("a"), .approvalRequested(approval: request("c", at: 3)))
        changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-1"], "another tab")
    }

    // MARK: - The words

    func testTheCommandIsNeverInTheText() async {
        let cases: [(provider: String, folder: String?, hides: Bool, tool: String, project: String)] = [
            ("claude", "example-shop", false, "Claude", "example-shop"),
            ("codex", "example-shop", false, "Codex", "example-shop"),
            ("codex", "example-shop", true, "Codex", L10n.projects.hidden),
            ("claude", nil, false, "Claude", L10n.sessions.rowFallbackLabel("Claude")),
        ]
        for (provider, folder, hides, tool, project) in cases {
            let mac = Mac()
            mac.hides = hides
            mac.start()
            await mac.helper.send(
                snapshot(), .approvalRequested(approval: request("a", provider: provider, project: folder)))
            _ = await mac.pass(SessionBannerPolicy.hold)
            XCTAssertEqual(
                Array(mac.notices.up.values),
                [.init(title: L10n.sessionBanner.managedNeedsApproval(tool), body: L10n.sessionBanner.managedBody(project))])
        }
        XCTAssertTrue(L10n.sessionBanner.managedBody("example-shop").contains("example-shop"))
    }

    // MARK: - The connection

    func testWhatWaitsAtTheFirstConnectionIsNotNew() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(snapshot(request("a")))
        var changes = await mac.pass(10)
        XCTAssertEqual(changes, [], "it waited before the switch was on")
        await mac.helper.send(.approvalRequested(approval: request("b", session: "s-2", at: 10)))
        changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-2"])
    }

    /// The helper starts later than CLI Pulse, and a session asks before the
    /// next try.
    func testARequestInALateFirstSnapshotIsShown() async {
        let mac = Mac()
        mac.helper.isRunning = false
        mac.start()
        await mac.clock.sleeping(ManagedApprovalBanners.firstRetry)
        _ = await mac.changes()
        mac.helper.isRunning = true
        _ = await mac.pass(ManagedApprovalBanners.firstRetry)
        await mac.helper.send(snapshot(request("a", at: 4)))
        let changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-1"])
    }

    func testAReconnectTakesTheSnapshotAndRepeatsNothing() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(
            snapshot(), .approvalRequested(approval: request("a")),
            .approvalRequested(approval: request("b", session: "s-2")))
        var changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes.sorted(), ["+s-1", "+s-2"])

        await mac.helper.hangUp(isRunning: true)
        await mac.clock.sleeping(ManagedApprovalBanners.firstRetry)
        changes = await mac.changes()
        XCTAssertEqual(changes.sorted(), ["-s-1", "-s-2"], "nobody says whether they still wait")

        // Meanwhile s-1 still waits, s-2 was answered and asks again, and a
        // third asks for the first time.
        _ = await mac.pass(ManagedApprovalBanners.firstRetry)
        await mac.helper.send(
            snapshot(request("a"), request("c", session: "s-2", at: 4), request("d", session: "s-3", at: 5)))
        changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes.sorted(), ["+s-2", "+s-3"])
        await mac.helper.send(resolved("a"))
        changes = await mac.changes()
        XCTAssertEqual(changes, [])
    }

    func testBackoffIsCutShortByANewSession() async {
        let mac = Mac()
        mac.helper.isRunning = false
        mac.start()
        for seconds: TimeInterval in [5, 10, 20, 40, 60, 60] {
            await mac.clock.sleeping(seconds)
            _ = await mac.pass(seconds)
        }
        await mac.clock.sleeping(60)
        XCTAssertEqual(mac.helper.connections, 7)

        mac.state.localManagedSessions = [
            .init(id: "s-1", provider: "claude", clientLabel: nil, status: "running", controllable: true, source: .managed)
        ]
        await mac.clock.sleeping(5)
        XCTAssertEqual(mac.helper.connections, 8, "started from the app: asked at once")
        mac.helper.isRunning = true
        mac.state.localHelperReachable = true
        mac.state.localControlEnabled = true
        await mac.helper.send(snapshot())
        XCTAssertEqual(mac.helper.connections, 9)

        // A connection that worked starts over at five seconds.
        await mac.helper.hangUp(isRunning: false)
        await mac.clock.sleeping(5)

        // The app sees the helper gone, then back. `localControlEnabled` keeps
        // its last value all the while.
        mac.state.localHelperReachable = false
        _ = await mac.changes()
        mac.helper.isRunning = true
        mac.state.localHelperReachable = true
        await mac.helper.send(snapshot())
        XCTAssertEqual(mac.helper.connections, 10)
    }

    /// At launch there can be no helper yet, and the one that starts later can
    /// listen at another place.
    func testEachTryLooksForTheHelperAgain() async {
        final class Places: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var asked: Int { lock.withLock { count } }
            func next() -> String { lock.withLock { count += 1; return "/nonexistent/\(count)" } }
        }
        let places = Places()
        let events = ManagedApprovalBanners.helperEvents(TestRuntimeFixtures.productionApp, basePath: { places.next() })
        for tries in 1...3 {
            do {
                for try await event in events() { XCTFail("\(event)") }
                XCTFail("nobody is there")
            } catch {
                XCTAssertEqual(error as? SessionControlError, .unauthenticated, "no token there, so no connection")
            }
            XCTAssertEqual(places.asked, tries)
        }
    }

    func testNotWithoutAPairedHelperOrInDemo() async {
        let state = Mac().state
        XCTAssertTrue(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: nil))
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: ""))
        state.isAuthenticated = false
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
        state.isLocalMode = true
        XCTAssertTrue(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
        state.isDemoMode = true
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
        state.isDemoMode = false
        state.sessionWaitingNotifications = false
        state.sessionFinishedNotifications = true
        defer { state.sessionFinishedNotifications = false }
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
        state.sessionWaitingNotifications = true
        state.notificationsEnabled = false
        XCTAssertFalse(ManagedApprovalBanners.isWanted(state, deviceID: "device-1"))
    }

    func testTheSwitchOpensAndEndsTheConnection() async {
        let mac = Mac(isWanted: false)
        mac.start()
        _ = await mac.changes()
        XCTAssertEqual(mac.helper.connections, 0)
        mac.state.sessionWaitingNotifications = true
        await mac.helper.send(snapshot(), .approvalRequested(approval: request("a")))
        var changes = await mac.pass(SessionBannerPolicy.hold)
        XCTAssertEqual(changes, ["+s-1"])
        XCTAssertNotNil(mac.banners.claudeRequestedAt)

        mac.state.isAuthenticated = false
        for _ in 0..<200 where !mac.notices.up.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        changes = await mac.changes()
        XCTAssertEqual(changes, ["-s-1"], "signed out")
        XCTAssertNil(mac.banners.claudeRequestedAt)
        XCTAssertEqual(mac.helper.connections, 1)
    }

    func testItLeavesTheTabsStreamsAlone() async {
        let mac = Mac()
        mac.start()
        await mac.helper.send(
            snapshot(request("a")), .sessionStarted(sessionId: "s-2", provider: "codex", clientLabel: nil),
            .approvalRequested(approval: request("b", session: "s-2")), resolved("a"))
        _ = await mac.pass(10)
        XCTAssertTrue(mac.state.localEventTasks.isEmpty)
        XCTAssertTrue(mac.state.localManagedSessions.isEmpty)
        XCTAssertTrue(mac.state.localPendingApprovals.isEmpty)
    }

    /// The stream carries everything every session prints.
    func testOutputNeverReachesTheMainThread() async {
        for event: LocalSessionEvent in [
            .outputDelta(sessionId: "s-1", payload: "zebra", ts: 0), .outputRaw(sessionId: "s-1", payload: "zebra", ts: 0),
            .sessionStatus(sessionId: "s-1", status: "running"), .heartbeat(ts: 0), .other(name: "zebra", raw: [:]),
        ] {
            XCTAssertNil(ManagedApprovalBanners.Change(event), "\(event)")
        }

        final class Printer: @unchecked Sendable {
            let isDone = DispatchSemaphore(value: 0)
            private var left = 5_000
            func next() async throws -> LocalSessionEvent? {
                left -= 1
                if left > 0 { return .outputDelta(sessionId: "s-1", payload: "zebra", ts: 0) }
                isDone.signal()
                try await Task.sleep(nanoseconds: 3_600 * NSEC_PER_SEC)
                return nil
            }
        }
        let printer = Printer(), mac = Mac()
        mac.banners.start(
            state: mac.state, deviceID: { "device-1" }, events: { AsyncThrowingStream { try await printer.next() } },
            notices: mac.notices)
        // The main thread stands still, and all of it is read all the same.
        XCTAssertEqual(blockMainThread(until: printer.isDone), .success)
        mac.state.sessionWaitingNotifications = false
    }

    private func blockMainThread(until done: DispatchSemaphore) -> DispatchTimeoutResult {
        dispatchPrecondition(condition: .onQueue(.main))
        return done.wait(timeout: .now() + 10)
    }

    func testTheAppStartsThem() throws {
        let app = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8)
        let before = try XCTUnwrap(app.range(of: "SessionBanners.shared.start(state: state)"))
        let start = try XCTUnwrap(app.range(of: "ManagedApprovalBanners.shared.start(state: state)"))
        XCTAssertLessThan(before.lowerBound, start.lowerBound)
        XCTAssertFalse(app[before.upperBound..<start.lowerBound].contains("}"), "under the same condition")
    }
}
#endif
