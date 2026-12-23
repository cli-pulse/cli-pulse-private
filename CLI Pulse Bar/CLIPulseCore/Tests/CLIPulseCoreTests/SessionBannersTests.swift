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
        return Set(up.keys.filter { $0.hasPrefix(prefix) })
    }

    func pending(prefix: String) async -> [String: Date] { [:] }
}

/// A clock that a sleep moves on, unless the test moves it itself.
@MainActor
final class BannerClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var runsOnSleep = true
    private(set) var slept: [TimeInterval] = []

    func sleep(_ seconds: TimeInterval) async throws {
        slept.append(seconds)
        guard runsOnSleep else { return try await Task.sleep(nanoseconds: 3_600 * NSEC_PER_SEC) }
        try Task.checkCancellation()
        now += seconds
    }

    /// Until nothing is left to do, or only a sleep that the test ends.
    func settle(_ poster: SessionBannerPoster) async {
        while true {
            if let work = poster.work {
                await work.value
            } else if runsOnSleep, let timer = poster.timer {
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
        var isBoardOnScreen = false
        let store: SessionNotebookStore
        let notices: RecordedNotices
        let clock = BannerClock()
        /// A workbench needs the projects' numbers: how often one was made.
        private(set) var workbenches = 0
        private(set) lazy var poster = SessionBannerPoster(
            prefix: MacNotificationRouter.cardPrefix, notices: notices,
            hidesPersonalInfo: { [unowned self] in hides },
            now: { [clock] in clock.now }, sleep: { [clock] in try await clock.sleep($0) }
        ) { [unowned self] in
            SessionBanners.reading(
                announces: SessionBannerPolicy.announces(waiting: waitingSwitch, finished: finishedSwitch),
                mode: mode, digests: digests, store: store, hidesPersonalInfo: hides,
                numbers: {
                    self.workbenches += 1
                    return ProjectNameNumbers(numbersByName: ["example-shop": 3])
                },
                isBoardOnScreen: isBoardOnScreen)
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

        // The next wait is new, and turning the other switch off keeps its
        // banner.
        seen = await mac.update([digest("prompt", since: 60), waits[1]])
        XCTAssertEqual(seen, ["+" + banner("prompt")])
        mac.finishedSwitch = false
        seen = await mac.update()
        XCTAssertEqual(seen, [])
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
        mac.isBoardOnScreen = true
        var seen = await mac.update([digest()])
        XCTAssertEqual(seen, [])
        mac.isBoardOnScreen = false
        seen = await mac.update()
        XCTAssertEqual(seen, [], "nor later: the user saw it")
        seen = await mac.update([digest(since: 60)])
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

    // MARK: - In the app

    /// From Claude Code's own record of a permission prompt to the banner,
    /// through the index and the feed.
    func testAPermissionPromptInATerminalMakesABanner() async throws {
        let saved = Self.switches.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        let state = MacNotificationRouterTests.inertState()
        state.notificationsEnabled = true
        state.sessionWaitingNotifications = true

        let root = folder.appendingPathComponent("claude/projects"), live = folder.appendingPathComponent("claude/sessions")
        let log = root.appendingPathComponent("-work-example-shop/s-1.jsonl")
        for folder in [live, log.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data((ClaudeLogDigestTests.user("go", at: 1) + "\n").utf8).write(to: log)
        func record(_ status: [String: Any]) throws {
            let common: [String: Any] = [
                "pid": 101, "sessionId": "s-1", "cwd": "/tmp/demo-project", "procStart": "Mon Dec  7 17:10:26 2026",
                "entrypoint": "cli", "statusUpdatedAt": Date().timeIntervalSince1970 * 1000,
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
            return SessionDigestMonitor(
                index: SessionDigestIndex(settings: settings), sources: sources,
                timing: .init(throttle: 0.1, busyTick: 0.3, quietTick: 0.3, fullScanEvery: 600),
                isSandboxed: false, hasGrant: { _ in true })
        })
        let notices = RecordedNotices(), banners = SessionBanners()
        banners.start(state: state, feed: feed, store: SessionNotebookStore(directory: folder), notices: notices)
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
        feed.apply(.stopped)
        await feed.settle()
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
