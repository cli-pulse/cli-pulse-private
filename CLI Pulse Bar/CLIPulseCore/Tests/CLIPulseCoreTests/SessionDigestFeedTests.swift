import Combine
import XCTest
@testable import CLIPulseCore

#if os(macOS)
/// 1.66 (B0): when the session notebook's index runs, stops and is deleted.
/// Logs, keys and folders are made up, in a temporary folder.
@MainActor
final class SessionDigestFeedTests: XCTestCase {
    private var folder: URL!
    private var claudeRoot: URL { folder.appendingPathComponent("claude/projects") }
    private var cacheFile: URL {
        folder.appendingPathComponent("cache").appendingPathComponent(SessionDigestIndex.cacheFileName)
    }
    private var suite: String!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionDigestFeedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        suite = "SessionDigestFeedTests-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// `onMake` is handed the monitor the feed makes, when it makes it.
    private func feed(onMake: ((SessionDigestMonitor) -> Void)? = nil,
                      onDigests: @escaping @MainActor ([SessionDigest]) -> Void = { _ in }) -> SessionDigestFeed {
        let root = claudeRoot
        let cache = folder.appendingPathComponent("cache")
        return SessionDigestFeed(role: .owner, makeMonitor: {
            let sources = SessionDigestSources(claudeProjectsRoots: [root], codexSessionsRoots: [], codexSessionIndex: nil)
            var settings = SessionDigestIndex.Settings(sources: sources, cacheDirectory: cache)
            settings.saveInterval = 0
            let monitor = SessionDigestMonitor(
                index: SessionDigestIndex(settings: settings), sources: sources,
                timing: .init(throttle: 0.1, busyTick: 60, quietTick: 60, fullScanEvery: 600),
                isSandboxed: false, hasGrant: { _ in true })
            onMake?(monitor)
            return monitor
        }, onDigests: onDigests)
    }

    private func writeLog(_ id: String) throws {
        let url = claudeRoot.appendingPathComponent("-tmp-demo-project/\(id).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = [ClaudeLogDigestTests.user("go", at: 1),
                     ClaudeLogDigestTests.assistant([ClaudeLogDigestTests.text("Done.")], stop: "end_turn", at: 2)]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private func appendToLog(_ id: String) throws {
        let url = claudeRoot.appendingPathComponent("-tmp-demo-project/\(id).jsonl")
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((ClaudeLogDigestTests.user("again", at: 3) + "\n").utf8))
    }

    private func until(_ condition: () -> Bool, within timeout: TimeInterval = 10) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func sessionIds(_ feed: SessionDigestFeed) -> Set<String> { Set(feed.digests.map(\.sessionId)) }

    private var cacheExists: Bool { FileManager.default.fileExists(atPath: cacheFile.path) }

    private func privacy(notebook: Bool) -> PrivacySettings {
        let privacy = PrivacySettings(defaults: UserDefaults(suiteName: suite)!)
        privacy.sessionNotebook = notebook
        return privacy
    }

    private func appState() -> AppState {
        AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UserDefaults(suiteName: suite)!, performLaunchSetup: false)
    }

    // MARK: - When

    func test_it_runs_only_while_the_notebook_is_on_and_this_mac_may_be_read() {
        typealias F = SessionDigestFeed
        XCTAssertEqual(F.mode(notebook: true, consent: .granted, mayReadThisMac: true), .running)
        XCTAssertEqual(F.mode(notebook: true, consent: .undecided, mayReadThisMac: true), .running)
        XCTAssertEqual(F.mode(notebook: true, consent: .granted, mayReadThisMac: false), .stopped,
                       "Demo, or the sign-in still being restored: kept")
        XCTAssertEqual(F.mode(notebook: true, consent: .undecided, mayReadThisMac: false), .stopped)
        XCTAssertEqual(F.mode(notebook: false, consent: .granted, mayReadThisMac: true), .erased)
        XCTAssertEqual(F.mode(notebook: true, consent: .declined, mayReadThisMac: false), .erased, "Not now")
    }

    func test_the_switch_is_off_until_turned_on_and_kept() {
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertFalse(PrivacySettings(defaults: defaults).sessionNotebook)
        PrivacySettings(defaults: defaults).sessionNotebook = true
        XCTAssertTrue(PrivacySettings(defaults: defaults).sessionNotebook)
        XCTAssertTrue(defaults.bool(forKey: "privacy.sessionNotebook"), "a privacy. key: it moves with the app's data")
    }

    func test_the_gate_is_the_one_finish_setup_uses() {
        // A yes to the scan stays after a sign-out: the gate still says no
        // while the Mac is neither signed in nor in local mode. (The answer is
        // read at init, so no didSet runs.)
        let before = LocalScanConsentStore.load()
        defer { LocalScanConsentStore.save(before) }
        for consent in [LocalScanConsent.granted, .undecided] {
            LocalScanConsentStore.save(consent)
            let state = appState()
            state.isAuthenticated = true
            XCTAssertTrue(state.mayReadThisMac, "signed in, \(consent)")
            XCTAssertEqual(state.mayReadThisMac, state.setupInputs().mayReadThisMac)
            state.isAuthenticated = false
            state.isLocalMode = true
            XCTAssertEqual(state.mayReadThisMac, consent == .granted, "local mode: only a yes counts")
            state.isLocalMode = false
            XCTAssertFalse(state.mayReadThisMac, "neither signed in nor in local mode, \(consent)")
            XCTAssertEqual(state.mayReadThisMac, state.setupInputs().mayReadThisMac)
        }
    }

    // MARK: - Running, stopping, deleting

    func test_running_shows_the_sessions_and_a_stop_hides_them_but_keeps_the_index() async throws {
        try writeLog("s-1")
        let feed = feed()
        feed.apply(.running)
        let shown = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(shown)
        let saved = await until { self.cacheExists }
        XCTAssertTrue(saved)

        XCTAssertTrue(feed.isWatching)
        feed.apply(.stopped)
        XCTAssertEqual(feed.digests, [], "nothing shown at once")
        XCTAssertFalse(feed.isWatching)
        await feed.settle()
        XCTAssertTrue(cacheExists, "kept for the next start")

        try writeLog("s-2")
        feed.apply(.running)
        let again = await until { self.sessionIds(feed) == ["s-1", "s-2"] }
        XCTAssertTrue(again)
        feed.apply(.stopped)
    }

    /// Before they are shown: a note moves to the session that continued its
    /// own first.
    func test_each_list_is_handed_on_before_it_is_shown() async throws {
        try writeLog("s-1")
        var feed: SessionDigestFeed!
        var shownWhenHanded: Set<String>?
        feed = self.feed(onDigests: { digests in
            guard !digests.isEmpty, shownWhenHanded == nil else { return }
            shownWhenHanded = self.sessionIds(feed)
        })
        feed.apply(.running)
        let shown = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(shown)
        XCTAssertEqual(shownWhenHanded, [], "handed on, not shown yet")
        feed.apply(.stopped)
    }

    func test_the_apps_feed_moves_the_notes() throws {
        let feed = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionDigestFeed.swift"), encoding: .utf8)
        XCTAssertTrue(feed.contains("static let shared = SessionDigestFeed(onDigests: { SessionNotebookStore.shared.adopt($0) })"))
    }

    /// Until the logs are read once, an empty list is "not read yet".
    func test_it_says_when_it_has_read_the_logs_even_if_there_are_no_sessions() async throws {
        let feed = feed()
        XCTAssertFalse(feed.hasRead)
        feed.apply(.running)
        let read = await until { feed.hasRead }
        XCTAssertTrue(read)
        XCTAssertEqual(feed.digests, [], "no sessions")
        feed.apply(.stopped)
        XCTAssertFalse(feed.hasRead, "stopped: not read")
        feed.apply(.running)
        let readAgain = await until { feed.hasRead }
        XCTAssertTrue(readAgain, "started again: read once its next scan is kept")
        feed.apply(.erased)
        await feed.settle()
        XCTAssertFalse(feed.hasRead)
    }

    /// While the notebook is off, no log is read. Off from the start, the
    /// index never scans; stopped, a log written or grown since is never
    /// read; deleted, nothing is read back. The control: running, the same
    /// feed reads the log.
    func test_nothing_is_read_while_the_notebook_is_off() async throws {
        try writeLog("s-1")
        var made: SessionDigestMonitor?
        let feed = feed(onMake: { made = $0 })
        let nothing = SessionDigestScanStats()

        feed.apply(.stopped)
        feed.apply(.erased)
        await feed.settle()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let neverRun = await made?.index.lastScanStats
        XCTAssertEqual(neverRun ?? nothing, nothing, "off from the start: nothing read")
        XCTAssertFalse(feed.isWatching)

        feed.apply(.running)
        let read = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(read, "the control: running, it reads the log")
        let monitor = try XCTUnwrap(made)

        feed.apply(.stopped)
        await feed.settle()
        try writeLog("s-2")
        try appendToLog("s-1")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let afterStop = await monitor.index.digests
        XCTAssertEqual(Set(afterStop.map(\.sessionId)), ["s-1"], "stopped: the new log was not read")
        XCTAssertFalse(feed.isWatching)

        feed.apply(.erased)
        await feed.settle()
        try appendToLog("s-2")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let afterErase = await monitor.index.digests
        XCTAssertEqual(afterErase, [], "deleted: nothing read back")
        XCTAssertFalse(cacheExists)
        XCTAssertFalse(feed.isWatching)
    }

    func test_erasing_deletes_the_index_on_disk() async throws {
        try writeLog("s-1")
        let feed = feed()
        feed.apply(.running)
        let saved = await until { self.cacheExists && self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(saved)

        feed.apply(.erased)
        await feed.settle()
        XCTAssertEqual(feed.digests, [])
        XCTAssertFalse(cacheExists)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: claudeRoot.appendingPathComponent("-tmp-demo-project/s-1.jsonl").path), "the logs are not touched")
    }

    func test_a_stop_right_after_a_start_leaves_nothing_shown() async throws {
        try writeLog("s-1")
        let feed = feed()
        feed.apply(.running)
        feed.apply(.stopped)
        await feed.settle()
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(feed.digests, [])
        XCTAssertFalse(feed.isWatching)
    }

    func test_on_off_and_on_again_before_anything_ran_ends_running() async throws {
        try writeLog("s-1")
        let feed = feed()
        // The switch turned off and on while the first start waits in the queue.
        feed.apply(.running)
        feed.apply(.erased)
        feed.apply(.running)
        let shown = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(shown, "the index runs after the deletion, not under it")
        XCTAssertTrue(feed.isWatching)
        feed.apply(.stopped)
    }

    func test_a_start_after_an_erase_reads_everything_again() async throws {
        try writeLog("s-1")
        let feed = feed()
        feed.apply(.running)
        let first = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(first)
        feed.apply(.erased)
        feed.apply(.running)
        let again = await until { self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(again)
        feed.apply(.stopped)
    }

    // MARK: - Following the app

    /// What the app would say, changed by the test.
    private final class Wanted {
        var mode: SessionDigestFeed.Mode = .erased
        let changes = PassthroughSubject<Void, Never>()
        func set(_ mode: SessionDigestFeed.Mode) {
            changes.send()
            self.mode = mode
        }
    }

    private func start(_ feed: SessionDigestFeed, _ wanted: Wanted) {
        feed.start(changes: wanted.changes.eraseToAnyPublisher()) { wanted.mode }
    }

    func test_it_follows_what_the_app_wants() async throws {
        try writeLog("s-1")
        let wanted = Wanted()
        let feed = feed()
        start(feed, wanted)
        XCTAssertEqual(feed.mode, .erased)

        wanted.set(.running)
        let running = await until { feed.mode == .running && self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(running, "looked at after the change, not before")

        wanted.set(.stopped)
        let stopped = await until { feed.mode == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(feed.digests, [])
        await feed.settle()
        XCTAssertTrue(cacheExists)

        wanted.set(.erased)
        let erased = await until { feed.mode == .erased }
        XCTAssertTrue(erased)
        await feed.settle()
        XCTAssertFalse(cacheExists)
    }

    func test_it_watches_the_switch_and_the_sign_in() async throws {
        let state = appState()
        state.isLocalMode = false
        state.isAuthenticated = false
        let wasDemo = state.isDemoMode
        defer { state.isDemoMode = wasDemo }
        state.isDemoMode = false
        let privacy = privacy(notebook: false)
        let feed = feed()
        var wanted: SessionDigestFeed.Mode {
            SessionDigestFeed.mode(notebook: privacy.sessionNotebook, consent: state.localScanConsent,
                                   mayReadThisMac: state.mayReadThisMac)
        }
        try XCTSkipIf(state.localScanConsent == .declined, "this test process declined reading this Mac")
        feed.start(state: state, privacy: privacy)
        XCTAssertEqual(feed.mode, .erased)
        privacy.sessionNotebook = true
        let followed = await until { feed.mode == .stopped }
        XCTAssertTrue(followed, "the switch")
        state.isAuthenticated = true
        let signedIn = await until { feed.mode == wanted }
        XCTAssertTrue(signedIn, "the sign-in")
        XCTAssertEqual(wanted, .running)
        feed.apply(.stopped)
        await feed.settle()
    }

    func test_demo_mode_stops_it_and_shows_nothing() async throws {
        try writeLog("s-1")
        let state = appState()
        state.isAuthenticated = true
        try XCTSkipIf(state.localScanConsent == .declined, "this test process declined reading this Mac")
        let wasDemo = state.isDemoMode
        defer { state.isDemoMode = wasDemo }
        state.isDemoMode = false
        let feed = feed()
        // The feed holds it weakly, as the app's `.shared`.
        let privacy = privacy(notebook: true)
        feed.start(state: state, privacy: privacy)
        let running = await until { feed.mode == .running && self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(running)

        state.isDemoMode = true
        let stopped = await until { feed.mode == .stopped }
        XCTAssertTrue(stopped, "Demo's screens show no real session")
        XCTAssertEqual(feed.digests, [])
        XCTAssertFalse(feed.isWatching)
        await feed.settle()
        XCTAssertTrue(cacheExists, "kept for after Demo")
    }

    func test_the_app_starts_it_after_the_grants_and_a_sign_out_deletes_it() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(
            contentsOf: package.deletingLastPathComponent().appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "resolveAllBookmarks()").count, 2, "the one launch-time restore")
        let grants = try XCTUnwrap(app.range(of: "await BookmarkManager.shared.resolveAllBookmarks()"))
        let start = try XCTUnwrap(app.range(of: "SessionDigestFeed.shared.start(state: state)"))
        XCTAssertLessThan(grants.lowerBound, start.lowerBound, "the App Store app reads only through the grants")
        XCTAssertTrue(app[..<start.lowerBound].suffix(120).contains("allowsLiveCollection"), "never in QA runs")
        XCTAssertEqual(app.components(separatedBy: "SessionDigestFeed.shared.start(").count, 2, "started once")

        let auth = try String(
            contentsOf: package.appendingPathComponent("Sources/CLIPulseCore/AuthManager.swift"), encoding: .utf8)
        let signedOut = try XCTUnwrap(auth.range(of: "func applySignedOutState() {"))
        let body = auth[signedOut.upperBound...].prefix(6000)
        XCTAssertTrue(body.contains("SessionDigestFeed.shared.signedOut()"))
    }

    func test_a_sign_out_deletes_the_index() async throws {
        try writeLog("s-1")
        let wanted = Wanted()
        wanted.mode = .running
        let feed = feed()
        start(feed, wanted)
        let saved = await until { self.cacheExists && self.sessionIds(feed) == ["s-1"] }
        XCTAssertTrue(saved)

        feed.signedOut()
        XCTAssertEqual(feed.digests, [])
        wanted.set(.stopped)
        await feed.settle()
        XCTAssertFalse(cacheExists)
    }

    func test_a_sign_out_before_the_start_deletes_the_index_at_the_start() async throws {
        try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: cacheFile)
        let wanted = Wanted()
        wanted.mode = .stopped
        let feed = feed()
        feed.signedOut()
        await feed.settle()
        XCTAssertTrue(cacheExists, "nothing removed before the app starts the feed")

        start(feed, wanted)
        await feed.settle()
        XCTAssertEqual(feed.mode, .stopped)
        XCTAssertFalse(cacheExists)
    }

    func test_a_stop_at_launch_keeps_the_index() async throws {
        try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: cacheFile)
        let wanted = Wanted()
        wanted.mode = .stopped
        let feed = feed()
        start(feed, wanted)
        await feed.settle()
        XCTAssertEqual(feed.mode, .stopped, "the sign-in is not restored yet")
        XCTAssertTrue(cacheExists)
    }
}
#endif
