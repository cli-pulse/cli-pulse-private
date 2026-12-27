import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// Notification Center, as far as the banners use it.
@MainActor
final class RecordedNotices: MacNotices {
    struct Notice: Equatable {
        var title: String
        var body: String
    }

    /// What it has now, by id.
    private(set) var up: [String: Notice] = [:]
    /// "+id" for each one shown, "-id" for each one taken away.
    private(set) var log: [String] = []
    private(set) var asked = 0
    /// Whether it lists nothing yet, as macOS does right after it got a banner.
    var isBehind = false

    init(leftOver: [String] = []) {
        for id in leftOver { up[id] = Notice(title: "", body: "") }
    }

    func show(id: String, title: String, body: String, at: Date?) {
        up[id] = Notice(title: title, body: body)
        log.append("+\(id)")
    }

    func withdraw(_ ids: [String]) {
        for id in ids where up.removeValue(forKey: id) != nil { log.append("-\(id)") }
    }

    func delivered(prefix: String) async -> Set<String> {
        asked += 1
        return isBehind ? [] : Set(up.keys.filter { $0.hasPrefix(prefix) })
    }

    func pending(prefix: String) async -> [String: Date] { [:] }
}

/// A clock that a sleep moves on, or, without `runsOnSleep`, only `pass`.
@MainActor
final class BannerClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var runsOnSleep = true
    private(set) var slept: [TimeInterval] = []
    private var sleepers: [Int: (seconds: TimeInterval, until: Date, wake: CheckedContinuation<Void, Error>)] = [:]

    func sleep(_ seconds: TimeInterval) async throws {
        slept.append(seconds)
        try Task.checkCancellation()
        if runsOnSleep { return now += seconds }
        let id = slept.count
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sleepers[id] = (seconds, now + seconds, $0) }
        } onCancel: {
            // At once, or `settle` takes it for the sleep that comes after it.
            // All who sleep here are cancelled on the main thread.
            MainActor.assumeIsolated {
                sleepers.removeValue(forKey: id)?.wake.resume(throwing: CancellationError())
            }
        }
    }

    func pass(_ seconds: TimeInterval) {
        now += seconds
        for (id, sleeper) in sleepers where sleeper.until <= now {
            sleepers[id] = nil
            sleeper.wake.resume()
        }
    }

    /// Until somebody sleeps for that long.
    func sleeping(_ seconds: TimeInterval, file: StaticString = #filePath, line: UInt = #line) async {
        func isSleeping() -> Bool { sleepers.values.contains { $0.seconds == seconds } }
        for _ in 0..<5_000 where !isSleeping() { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(isSleeping(), "\(seconds) s", file: file, line: line)
    }

    /// Until nothing is left to do but sleep.
    func settle(
        _ poster: SessionBannerPoster, file: StaticString = #filePath, line: UInt = #line
    ) async {
        guard runsOnSleep else {
            for _ in 0..<20 {
                await Task.yield()
                await poster.work?.value
            }
            // On a busy machine the timer starts late, and a `pass` before it
            // sleeps wakes nobody.
            func isQuiet() -> Bool { poster.work == nil && (poster.timer == nil || !sleepers.isEmpty) }
            for _ in 0..<5_000 where !isQuiet() {
                try? await Task.sleep(nanoseconds: 1_000_000)
                await poster.work?.value
            }
            XCTAssertTrue(isQuiet(), "still at work", file: file, line: line)
            return
        }
        while true {
            if let work = poster.work {
                await work.value
            } else if let timer = poster.timer {
                await timer.value
                if poster.work == nil { return }
            } else {
                return
            }
        }
    }
}

/// 1.67: the banners for Claude Code sessions in a terminal. Every session,
/// name and text here is made up.
@MainActor
final class SessionBannersTests: XCTestCase {
    /// What the banners depend on, and a Notification Center to look at.
    @MainActor
    private final class Mac {
        var waitingSwitch = true
        var finishedSwitch = true
        var mode: SessionDigestFeed.Mode? = .running
        var digests: [SessionDigest]? = []
        var hides = false
        /// The cards the user has in front of them.
        var seenCards: Set<String> = []
        var hasManagedRequest = false
        let store: SessionNotebookStore
        let notices: RecordedNotices
        let clock = BannerClock()
        /// A workbench needs the projects' numbers: how often one was made.
        private(set) var workbenches = 0
        private(set) lazy var poster = SessionBannerPoster(
            prefix: MacNotificationRouter.cardPrefix, notices: notices,
            hidesPersonalInfo: { [weak self] in self?.hides ?? false },
            now: { [clock] in clock.now }, sleep: { [clock] in try await clock.sleep($0) }
        ) { [weak self] in
            // A test can end while the poster still works.
            guard let self else { return .unknown }
            return SessionBanners.reading(
                announces: SessionBannerPolicy.announces(waiting: waitingSwitch, finished: finishedSwitch),
                mode: mode, digests: digests, hasManagedRequest: hasManagedRequest, store: store,
                hidesPersonalInfo: hides,
                numbers: {
                    self.workbenches += 1
                    return ProjectNameNumbers(numbersByName: ["example-shop": 3])
                },
                isSeen: { self.seenCards.contains($0) })
        }

        init(folder: URL, leftOver: [String] = []) {
            store = SessionNotebookStore(directory: folder)
            notices = RecordedNotices(leftOver: leftOver)
        }

        /// The ids of the sessions that got ("+") and lost ("-") a banner.
        func update(_ digests: [SessionDigest]? = nil) async -> [String] {
            if let digests { self.digests = digests }
            let before = notices.log.count
            poster.update()
            await clock.settle(poster)
            return Array(notices.log[before...])
        }
    }

    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionBannersTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func digest(
        _ id: String = "a", _ reason: SessionWaitReason? = .approval, tool: SessionTool = .claude,
        origin: SessionOrigin = .terminal, project: String? = "example-shop", since: TimeInterval = 0
    ) -> SessionDigest {
        SessionDigest(
            key: "claude:x/\(id)", aliasKeys: [], tool: tool, sessionId: id, title: "Fix the zebra importer",
            cwd: project.map { "/work/\($0)" }, branch: "zebra-branch", lastUserInput: "Please delete the zebra table",
            lastAssistantText: "The zebra table has 12 rows", compactSummaryHead: "A zebra summary",
            prURL: "https://github.com/example/zebra/pull/7",
            state: reason == .error ? .errored : reason == nil ? .working : .needsYou,
            stateSince: start.addingTimeInterval(since), waitReason: reason, lastActivity: start,
            origin: origin, logPaths: ["/logs/zebra.jsonl"])
    }

    private func byHelper(_ digest: SessionDigest) -> SessionDigest {
        var digest = digest
        digest.startedByHelper = true
        return digest
    }

    private func banner(_ id: String = "a") -> String {
        MacNotificationRouter.cardPrefix + SessionWorkbench.opaqueID("s-", "claude:x/\(id)")
    }

    private func mac(leftOver: [String] = []) -> Mac { Mac(folder: folder, leftOver: leftOver) }

    // MARK: - The switches

    private static let switches = [
        "cli_pulse_notifications", "cli_pulse_session_waiting_notifications", "cli_pulse_session_finished_notifications",
    ]

    func testBothSwitchesAreOffAndTheMasterSilencesThem() {
        let saved = Self.switches.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        for key in Self.switches { UserDefaults.standard.removeObject(forKey: key) }

        let state = MacNotificationRouterTests.inertState()
        XCTAssertEqual(SessionBanners.announces(state), [], "until turned on")
        state.sessionWaitingNotifications = true
        XCTAssertEqual(SessionBanners.announces(state), [.approval, .question, .error])
        state.sessionFinishedNotifications = true
        XCTAssertEqual(SessionBanners.announces(state), [.approval, .question, .error, .finished])
        state.sessionWaitingNotifications = false
        XCTAssertEqual(SessionBanners.announces(state), [.finished])
        state.notificationsEnabled = false
        XCTAssertEqual(SessionBanners.announces(state), [])
    }

    func testTurningASwitchOnAnnouncesNothingOld() async {
        let mac = mac()
        mac.waitingSwitch = false
        mac.finishedSwitch = false
        let waits = [digest("prompt"), digest("done", .finished, project: "example-docs")]
        var seen = await mac.update(waits)
        XCTAssertEqual(seen, [])

        mac.waitingSwitch = true
        seen = await mac.update()
        XCTAssertEqual(seen, [], "it waited before the switch was on")
        mac.finishedSwitch = true
        seen = await mac.update()
        XCTAssertEqual(seen, [])

        // The next waits are new. Each switch takes its own banners away.
        seen = await mac.update(
            [digest("prompt", since: 60), digest("done", .finished, project: "example-docs", since: 60)])
        XCTAssertEqual(seen.sorted(), ["+" + banner("prompt"), "+" + banner("done")].sorted())
        mac.finishedSwitch = false
        seen = await mac.update()
        XCTAssertEqual(seen, ["-" + banner("done")])
        mac.waitingSwitch = false
        seen = await mac.update()
        XCTAssertEqual(seen, ["-" + banner("prompt")])
    }

    /// Both are off for most, and every change in the app comes here.
    func testSwitchesThatAreOffAskNotificationCenterOnce() async {
        let mac = mac(leftOver: [banner("before"), "quota-Claude-Weekly-80", "clipulse.approval.s"])
        mac.waitingSwitch = false
        mac.finishedSwitch = false
        for _ in 0..<5 { _ = await mac.update([digest()]) }
        XCTAssertEqual(mac.notices.log, ["-" + banner("before")], "and only what is its own")
        XCTAssertEqual(mac.notices.asked, 1)
        XCTAssertEqual(mac.workbenches, 0)
    }

    // MARK: - Which sessions

    func testOnlyClaudeTerminalSessions() async {
        let mac = mac()
        _ = await mac.update([])
        let origins: [SessionOrigin] = [.desktop, .terminal, .automated, .unknown]
        let digests = [SessionTool.claude, .codex].flatMap { tool in
            origins.map { digest("\(tool)-\($0)", tool: tool, origin: $0, project: "p-\(tool)-\($0)") }
        }
        let seen = await mac.update(digests)
        XCTAssertEqual(seen, ["+" + banner("claude-terminal")])
    }

    func testAWaitWithoutAReasonHasNoBanner() async {
        let mac = mac()
        _ = await mac.update([])
        var unknown = digest("unknown", .approval)
        unknown.waitReason = nil
        let seen = await mac.update([unknown, digest("stopped", .interrupted, project: "example-docs")])
        XCTAssertEqual(seen, [])
    }

    func testMarkingASessionDoneTakesItsBannerAway() async {
        let mac = mac()
        _ = await mac.update([])
        var seen = await mac.update([digest()])
        XCTAssertEqual(seen, ["+" + banner()])
        mac.store.setDone(true, for: "claude:x/a")
        seen = await mac.update()
        XCTAssertEqual(seen, ["-" + banner()])
    }

    /// A session CLI Pulse started asks its helper, and can say in its own
    /// record at the same time that it waits.
    func testASessionTheHelperStartedHasOneBannerForOneRequest() async {
        let mac = mac()
        _ = await mac.update([])
        mac.hasManagedRequest = true
        let managed = byHelper(digest("managed")), asks = byHelper(digest("asks", .question, project: "example-docs"))
        let own = digest("own", project: "example-app")
        var seen = await mac.update([managed, asks, own])
        XCTAssertEqual(seen, ["+" + banner("own")])
        // Its other waits are only in its record, and so is one that is still
        // there without a request.
        let failed = byHelper(digest("failed", .error, project: "example-api"))
        seen = await mac.update([managed, asks, own, failed])
        XCTAssertEqual(seen, ["+" + banner("failed")])
        mac.hasManagedRequest = false
        seen = await mac.update()
        XCTAssertEqual(seen.sorted(), ["+" + banner("asks"), "+" + banner("managed")].sorted())
    }

    /// One session's request says nothing about what another waits for: a
    /// banner that is up stays, and one that isn't comes after the request.
    func testARequestLeavesTheBannersThatAreUp() async {
        for seconds in [1.0, 60] {
            let mac = mac()
            _ = await mac.update([])
            let asks = byHelper(digest("asks", .question))
            var seen = await mac.update([asks])
            XCTAssertEqual(seen, ["+" + banner("asks")])

            mac.clock.now += seconds
            mac.hasManagedRequest = true
            let since = mac.clock.now.timeIntervalSince(start)
            let managed = byHelper(digest("managed", project: "example-docs", since: since))
            let late = byHelper(digest("late", .question, project: "example-app", since: since))
            seen = await mac.update([asks, managed, late])
            XCTAssertEqual(seen, [], "up for \(seconds) s")

            mac.hasManagedRequest = false
            seen = await mac.update([asks, digest("managed", nil), late])
            XCTAssertEqual(seen, ["+" + banner("late")], "answered")
            seen = await mac.update([])
            XCTAssertEqual(seen.sorted(), ["-" + banner("asks"), "-" + banner("late")].sorted())
        }
    }

    func testHidingPersonalInformationDuringARequest() async {
        let mac = mac()
        _ = await mac.update([])
        let asks = byHelper(digest("asks", .question, project: "example-docs"))
        _ = await mac.update([asks])
        mac.hasManagedRequest = true
        let managed = byHelper(digest("managed", since: 3))
        var seen = await mac.update([asks, managed])
        XCTAssertEqual(seen, [])
        mac.hides = true
        seen = await mac.update()
        XCTAssertEqual(seen, ["-" + banner("asks")])
        // Not answered in time: Claude Code asks in its own terminal.
        mac.hasManagedRequest = false
        seen = await mac.update()
        XCTAssertEqual(seen, ["+" + banner("managed")])
        XCTAssertEqual(mac.notices.up[banner("managed")]?.body, L10n.projects.anonymous(3))
    }

    func testNoWorkbenchWhileNothingWaits() async {
        let mac = mac()
        mac.finishedSwitch = false
        let idle = (0..<50).map { digest("idle-\($0)", nil) }
        for _ in 0..<20 {
            _ = await mac.update(idle + [digest("done", .finished), digest("codex", tool: .codex)])
        }
        XCTAssertEqual(mac.workbenches, 0)
        XCTAssertEqual(mac.notices.asked, 1, "the first read")
        _ = await mac.update(idle + [digest()])
        XCTAssertGreaterThan(mac.workbenches, 0, "control")
    }

    // MARK: - When

    /// CLI Pulse mostly starts while nothing waits.
    func testTheFirstWaitAfterAnEmptyStartIsShown() async {
        let mac = mac(leftOver: [banner("yesterday")])
        var seen = await mac.update([])
        XCTAssertEqual(seen, ["-" + banner("yesterday")], "answered while CLI Pulse wasn't running")
        seen = await mac.update([digest(since: 600)])
        XCTAssertEqual(seen, ["+" + banner()])
        XCTAssertEqual(mac.clock.slept, [SessionBannerPolicy.hold])
    }

    func testTheLastRunsBannersWaitForTheLogsToBeRead() async {
        let mac = mac(leftOver: [banner("answered"), banner("waits")])
        for mode in [nil, .stopped, .running] as [SessionDigestFeed.Mode?] {
            mac.mode = mode
            mac.digests = nil
            let seen = await mac.update()
            XCTAssertEqual(seen, [], "\(String(describing: mode)): not known yet")
        }
        var seen = await mac.update([digest("waits"), digest("new-to-us", project: "example-docs")])
        XCTAssertEqual(seen, ["-" + banner("answered")], "what waited at the launch gets none")
        seen = await mac.update([])
        XCTAssertEqual(seen, ["-" + banner("waits")])
    }

    func testAnAnswerWithinTheHoldIsNoBanner() async {
        let mac = mac()
        _ = await mac.update([])
        mac.clock.runsOnSleep = false
        _ = await mac.update([digest()])
        mac.clock.now += 1
        _ = await mac.update([digest("a", nil)])
        mac.clock.now += 60
        _ = await mac.update()
        XCTAssertEqual(mac.notices.log, [])
    }

    func testWhatIsOnScreenGetsNoBanner() async {
        let mac = mac()
        _ = await mac.update([])
        let other = digest("b", project: "example-blog")
        mac.seenCards = [String(banner().dropFirst(MacNotificationRouter.cardPrefix.count))]
        var seen = await mac.update([digest(), other])
        XCTAssertEqual(seen, ["+" + banner("b")], "only what is not on screen")
        mac.seenCards = []
        seen = await mac.update()
        XCTAssertEqual(seen, [], "nor later: the user saw it")
        seen = await mac.update([digest(since: 60), other])
        XCTAssertEqual(seen, ["+" + banner()], "the next one")
    }

    func testTurningOffTheNotebookWithdraws() async {
        // Off, "Not now" and a sign-out delete the index; Demo stops it.
        for mode in [SessionDigestFeed.Mode.erased, .stopped] {
            let mac = mac()
            _ = await mac.update([])
            var seen = await mac.update([digest()])
            XCTAssertEqual(seen, ["+" + banner()])
            mac.mode = mode
            mac.digests = nil
            seen = await mac.update()
            XCTAssertEqual(seen, ["-" + banner()], "\(mode)")

            mac.mode = .running
            seen = await mac.update()
            XCTAssertEqual(seen, [])
            seen = await mac.update([digest()])
            XCTAssertEqual(seen, [], "on again: the same wait is not new")
        }
    }

    // MARK: - The words

    func testTheTextNamesNoTitlePromptOrAnswer() async throws {
        let texts: [(SessionWaitReason, String)] = [
            (.approval, L10n.sessionBanner.needsApproval("Claude")), (.question, L10n.sessionBanner.question("Claude")),
            (.error, L10n.sessionBanner.error("Claude")), (.finished, L10n.sessionBanner.finished("Claude")),
        ]
        XCTAssertEqual(Set(texts.map(\.1)).count, texts.count)
        let bodies: [(project: String?, hides: Bool, body: String)] = [
            ("example-shop", false, "example-shop"), (nil, false, L10n.sessionNotebook.noFolder),
            ("example-shop", true, L10n.projects.anonymous(3)), ("example-docs", true, L10n.projects.hidden),
            (nil, true, L10n.sessionNotebook.noFolder),
        ]
        for (reason, title) in texts {
            for (project, hides, body) in bodies {
                let mac = mac()
                mac.hides = hides
                _ = await mac.update([])
                _ = await mac.update([digest("a", reason, project: project)])
                XCTAssertEqual(mac.notices.up, [banner(): .init(title: title, body: body)], "\(reason), hides \(hides)")
            }
        }
    }

    func testTurningOnHidePersonalInformationWithdrawsBanners() async {
        let mac = mac(leftOver: ["quota-Claude-Weekly-80"])
        _ = await mac.update([])
        var seen = await mac.update([digest()])
        XCTAssertEqual(seen, ["+" + banner()])

        mac.hides = true
        seen = await mac.update()
        XCTAssertEqual(seen, ["-" + banner()], "it names the project")
        seen = await mac.update()
        XCTAssertEqual(seen, [], "the same wait does not come back")
        mac.hides = false
        seen = await mac.update()
        XCTAssertEqual(seen, [])
        XCTAssertEqual(mac.notices.up.keys.sorted(), ["quota-Claude-Weekly-80"])
    }

    /// macOS lists a banner a moment after it got it. The switch can change in
    /// between, and the banner names the project.
    func testABannerMacOSDoesNotListYetGoesToo() async {
        let changes: [(String, @MainActor (Mac) -> Void)] = [
            ("hide personal information", { $0.hides = true }),
            ("both switches off", { ($0.waitingSwitch, $0.finishedSwitch) = (false, false) }),
            ("its switch off", { $0.waitingSwitch = false }),
            ("the notebook off", { ($0.mode, $0.digests) = (.erased, nil) }),
        ]
        for (name, change) in changes {
            let mac = mac()
            mac.notices.isBehind = true
            _ = await mac.update([])
            var seen = await mac.update([digest()])
            XCTAssertEqual(seen, ["+" + banner()], name)
            change(mac)
            seen = await mac.update()
            XCTAssertEqual(seen, ["-" + banner()], name)
            seen = await mac.update()
            XCTAssertEqual(seen, [], "\(name): it does not come back")
        }

        // The other switch leaves it up, and the answer still takes it away.
        let mac = mac()
        mac.notices.isBehind = true
        _ = await mac.update([])
        _ = await mac.update([digest()])
        mac.finishedSwitch = false
        var seen = await mac.update()
        XCTAssertEqual(seen, [])
        seen = await mac.update([])
        XCTAssertEqual(seen, ["-" + banner()], "answered")
    }

    /// The last run can have ended before it had taken them away.
    func testBannersFromBeforeALaunchThatHidesPersonalInformationGo() async {
        let mac = mac(leftOver: [banner("waits"), "quota-Claude-Weekly-80"])
        mac.hides = true
        var seen = await mac.update([digest("waits")])
        XCTAssertEqual(seen, ["-" + banner("waits")], "it names the project")
        seen = await mac.update()
        XCTAssertEqual(seen, [], "it waited before the launch")
        seen = await mac.update([digest("waits", since: 60)])
        XCTAssertEqual(seen, ["+" + banner("waits")])
        seen = await mac.update()
        XCTAssertEqual(seen, [], "this one says Project 3")
        XCTAssertEqual(mac.notices.up.keys.sorted(), [banner("waits"), "quota-Claude-Weekly-80"].sorted())
    }

    // MARK: - In the app

    /// From Claude Code's own record of a permission prompt to the banner,
    /// through the index and the feed; and none while the helper that started
    /// the session has a request for it.
    func testAPermissionPromptInATerminalMakesABanner() async throws {
        let saved = Self.switches.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        let state = MacNotificationRouterTests.inertState()
        state.notificationsEnabled = true
        state.sessionWaitingNotifications = true
        state.isAuthenticated = true

        let root = folder.appendingPathComponent("claude/projects"), live = folder.appendingPathComponent("claude/sessions")
        let log = root.appendingPathComponent("-work-example-shop/s-1.jsonl")
        for folder in [live, log.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data((ClaudeLogDigestTests.user("go", at: 1) + "\n").utf8).write(to: log)
        func record(_ status: [String: Any], secondsAgo: TimeInterval = 60) throws {
            let common: [String: Any] = [
                "pid": 101, "sessionId": "s-1", "cwd": "/tmp/demo-project", "procStart": "Mon Dec  7 17:10:26 2026",
                "entrypoint": "cli", "statusUpdatedAt": (Date().timeIntervalSince1970 - secondsAgo) * 1000,
            ]
            try JSONSerialization.data(withJSONObject: common.merging(status) { $1 })
                .write(to: live.appendingPathComponent("101.json"), options: .atomic)
        }
        try record(["status": "busy"])

        let cache = folder.appendingPathComponent("cache")
        let feed = SessionDigestFeed(role: .owner, makeMonitor: {
            let sources = SessionDigestSources(claudeProjectsRoots: [root], codexSessionsRoots: [], codexSessionIndex: nil)
            var settings = SessionDigestIndex.Settings(sources: sources, cacheDirectory: cache)
            settings.processStart = { _ in 1_796_663_426 }
            settings.parentName = { _ in ClaudeLiveSessions.helperName }
            return SessionDigestMonitor(
                index: SessionDigestIndex(settings: settings), sources: sources,
                timing: .init(throttle: 0.1, busyTick: 0.3, quietTick: 0.3, fullScanEvery: 600),
                isSandboxed: false, hasGrant: { _ in true })
        })
        let notices = RecordedNotices(), banners = SessionBanners(), managed = ManagedApprovalBanners()
        let (events, helper) = AsyncThrowingStream<LocalSessionEvent, Error>.makeStream()
        managed.start(state: state, deviceID: { "device-1" }, events: { events }, notices: RecordedNotices())
        banners.start(
            state: state, feed: feed, store: SessionNotebookStore(directory: folder), managed: managed,
            notices: notices)
        feed.apply(.running)
        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 50_000_000) }
            return condition()
        }
        let read = await until { feed.digests.first?.state == .working && notices.asked > 0 }
        XCTAssertTrue(read)
        try await Task.sleep(nanoseconds: 200_000_000)

        try record(["status": "waiting", "waitingFor": "permission prompt"])
        let shown = await until { !notices.up.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(
            Array(notices.up.values), [.init(title: L10n.sessionBanner.needsApproval("Claude"), body: "demo-project")])
        let card = try XCTUnwrap(feed.digests.first).key
        XCTAssertEqual(Array(notices.up.keys), [MacNotificationRouter.cardPrefix + SessionWorkbench.opaqueID("s-", card)])

        try record(["status": "busy"])
        let gone = await until { notices.up.isEmpty }
        XCTAssertTrue(gone, "answered in the terminal")

        helper.yield(.approvalRequested(approval: .init(
            approvalId: "a", sessionId: "m-1", type: "Bash", title: "Bash", summary: "", toolMetadata: ["provider": "claude"],
            status: "pending", createdAt: Date(), expiresAt: nil)))
        let requested = await until { managed.hasClaudeRequest }
        XCTAssertTrue(requested)
        try record(["status": "waiting", "waitingFor": "permission prompt"], secondsAgo: 0)
        let waits = await until { feed.digests.first?.waitReason == .approval }
        XCTAssertTrue(waits)
        // By then its project could have the next banner.
        try await Task.sleep(nanoseconds: UInt64(SessionBannerPolicy.projectGap * 1_000_000_000))
        XCTAssertEqual(notices.up, [:], "the helper's request has a banner of its own")
        helper.yield(.approvalResolved(sessionId: "m-1", approvalId: "a", decision: "rejected", status: "expired"))
        let next = await until { !notices.up.isEmpty }
        XCTAssertTrue(next, "it asks in the terminal now")
        state.sessionWaitingNotifications = false
        feed.apply(.stopped)
        await feed.settle()
    }

    /// Claude Code in a terminal, as its log, its record and the kernel show
    /// it, with an index and a feed that read them by the real clock.
    @MainActor
    private final class Terminal {
        private final class Kernel: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [Int32: Int] = [:]
            var running: [Int32: Int] {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let feed: SessionDigestFeed
        private let kernel = Kernel()
        private let log: URL
        private let live: URL
        private var process = (pid: 101, start: Int(Date().timeIntervalSince1970) - 3600)

        init(folder: URL) throws {
            let root = folder.appendingPathComponent("claude/projects"), live = folder.appendingPathComponent("claude/sessions")
            log = root.appendingPathComponent("-work-example-shop/s-1.jsonl")
            self.live = live
            for folder in [live, log.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data().write(to: log)
            let sources = SessionDigestSources(claudeProjectsRoots: [root], codexSessionsRoots: [], codexSessionIndex: nil)
            var settings = SessionDigestIndex.Settings(sources: sources, cacheDirectory: folder.appendingPathComponent("cache"))
            settings.processStart = { [kernel] in kernel.running[$0] }
            settings.parentName = { _ in nil }
            let made = settings
            feed = SessionDigestFeed(role: .owner, makeMonitor: {
                SessionDigestMonitor(
                    index: SessionDigestIndex(settings: made), sources: sources,
                    timing: .init(throttle: 0.1, busyTick: 0.3, quietTick: 0.3, fullScanEvery: 600),
                    isSandboxed: false, hasGrant: { _ in true })
            })
        }

        /// The process as it runs now, with this status since now.
        func record(_ status: String, name: String) throws {
            kernel.running = [Int32(process.pid): process.start]
            let procStart = DateFormatter()
            procStart.locale = Locale(identifier: "en_US_POSIX")
            procStart.timeZone = TimeZone(identifier: "UTC")
            procStart.dateFormat = "EEE MMM d HH:mm:ss yyyy"
            let record: [String: Any] = [
                "pid": process.pid, "sessionId": "s-1", "cwd": "/tmp/demo-project", "entrypoint": "cli", "kind": "interactive",
                "procStart": procStart.string(from: Date(timeIntervalSince1970: TimeInterval(process.start))),
                "name": name, "status": status, "statusUpdatedAt": Date().timeIntervalSince1970 * 1000,
            ]
            try JSONSerialization.data(withJSONObject: record)
                .write(to: live.appendingPathComponent("\(process.pid).json"), options: .atomic)
        }

        func prompt() throws { try append(ClaudeLogDigestTests.user("go", at: 0)) }

        func endTurn() throws {
            try append(ClaudeLogDigestTests.assistant([ClaudeLogDigestTests.text("Done.")], stop: "end_turn", at: 0))
        }

        /// Dated now.
        private func append(_ line: String) throws {
            let now = ISO8601DateFormatter()
            now.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line.replacingOccurrences(
                of: ClaudeLogDigestTests.stamp(0), with: now.string(from: Date())) + "\n").utf8))
            try handle.close()
        }

        /// The window is closed. The record can stay behind.
        func close() { kernel.running = [:] }

        /// `claude --resume` in a new window, a second or more after the turn.
        func openAgain() throws {
            process = (process.pid + 1, Int(Date().timeIntervalSince1970))
            try record("idle", name: "opened again")
        }
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 50_000_000) }
        return condition()
    }

    /// The banners of `terminal`, whose first turn runs.
    private func banners(of terminal: Terminal, state: AppState) async throws -> (RecordedNotices, SessionBanners) {
        state.notificationsEnabled = true
        state.isAuthenticated = true
        try terminal.prompt()
        try terminal.record("busy", name: "first")
        let notices = RecordedNotices(), banners = SessionBanners()
        banners.start(
            state: state, feed: terminal.feed, store: SessionNotebookStore(directory: folder),
            managed: ManagedApprovalBanners(), notices: notices)
        terminal.feed.apply(.running)
        let read = await until { terminal.feed.digests.first?.state == .working }
        XCTAssertTrue(read)
        try await Task.sleep(nanoseconds: 200_000_000)
        return (notices, banners)
    }

    /// 1.68: the banner of a finished turn goes with its terminal, and comes
    /// again only for the next turn.
    func testAClosedTerminalTakesItsBannerAway() async throws {
        let saved = Self.switches.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        let state = MacNotificationRouterTests.inertState()
        state.sessionWaitingNotifications = false
        state.sessionFinishedNotifications = true
        let terminal = try Terminal(folder: folder)
        let (notices, banners) = try await banners(of: terminal, state: state)

        try terminal.endTurn()
        try terminal.record("idle", name: "first")
        let shown = await until { !notices.up.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(Array(notices.up.values), [.init(title: L10n.sessionBanner.finished("Claude"), body: "demo-project")])

        terminal.close()
        let gone = await until { notices.up.isEmpty }
        XCTAssertTrue(gone, "nobody waits in a closed terminal")
        XCTAssertEqual(terminal.feed.digests.first?.state, .idle)

        try terminal.openAgain()
        let opened = await until { terminal.feed.digests.first?.title == "opened again" }
        XCTAssertTrue(opened)
        // By then its project could have the next banner.
        try await Task.sleep(nanoseconds: UInt64(SessionBannerPolicy.projectGap * 1_000_000_000))
        XCTAssertEqual(terminal.feed.digests.first?.state, .idle)
        XCTAssertEqual(notices.log.count, 2, "one shown, one taken away: \(notices.log)")

        try terminal.prompt()
        try terminal.endTurn()
        try terminal.record("idle", name: "opened again")
        let next = await until { !notices.up.isEmpty }
        XCTAssertTrue(next, "its own turn has ended")
        withExtendedLifetime(banners) { terminal.feed.apply(.stopped) }
        await terminal.feed.settle()
    }

    /// The old turn is not a new wait for a switch turned on in between.
    func testATerminalOpenedAgainAnnouncesNoOldTurn() async throws {
        let saved = Self.switches.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        let state = MacNotificationRouterTests.inertState()
        state.sessionWaitingNotifications = false
        state.sessionFinishedNotifications = false
        let terminal = try Terminal(folder: folder)
        let (notices, banners) = try await banners(of: terminal, state: state)

        try terminal.endTurn()
        try terminal.record("idle", name: "first")
        let waits = await until { terminal.feed.digests.first?.waitReason == .finished }
        XCTAssertTrue(waits)
        terminal.close()
        let idle = await until { terminal.feed.digests.first?.state == .idle }
        XCTAssertTrue(idle)
        let asked = notices.asked
        state.sessionFinishedNotifications = true
        let looked = await until { notices.asked > asked }
        XCTAssertTrue(looked)
        try await Task.sleep(nanoseconds: 1_000_000_000)

        try terminal.openAgain()
        let opened = await until { terminal.feed.digests.first?.title == "opened again" }
        XCTAssertTrue(opened)
        try await Task.sleep(nanoseconds: UInt64((SessionBannerPolicy.hold + 1) * 1_000_000_000))
        XCTAssertEqual(notices.log, [])
        withExtendedLifetime(banners) { terminal.feed.apply(.stopped) }
        await terminal.feed.settle()
    }

    func testTheAppStartsThemAfterTheFeed() throws {
        let app = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8)
        let feed = try XCTUnwrap(app.range(of: "SessionDigestFeed.shared.start(state: state)"))
        let start = try XCTUnwrap(app.range(of: "SessionBanners.shared.start(state: state)"))
        XCTAssertLessThan(feed.lowerBound, start.lowerBound)
        XCTAssertFalse(app[feed.upperBound..<start.lowerBound].contains("}"), "under the same condition: never in QA runs")
        XCTAssertEqual(app.components(separatedBy: "SessionBanners.shared.start(").count, 2, "started once")
    }
}
#endif
