import CoreServices
import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A3b): the FSEvents watcher, and the monitor that keeps the index
/// current with it, over made-up logs in a temporary folder.
final class SessionLogWatcherTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionLogWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var changes: [SessionLogWatcher.Change] = []

        func add(_ change: SessionLogWatcher.Change) { lock.withLock { changes.append(change) } }

        var paths: Set<String> {
            lock.withLock {
                changes.reduce(into: Set<String>()) { all, change in
                    if case .paths(let paths) = change { all.formUnion(paths) }
                }
            }
        }

        func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if condition() { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return condition()
        }
    }

    func test_only_logs_and_live_records_count() {
        XCTAssertTrue(SessionLogWatcher.isLog("/r/-tmp-demo/s-1.jsonl"))
        XCTAssertTrue(SessionLogWatcher.isLog("/r/2026/12/08/rollout-t-1.jsonl.zst"))
        XCTAssertTrue(SessionLogWatcher.isLog("/c/sessions/101.json"))
        XCTAssertFalse(SessionLogWatcher.isLog("/c/sessions/101.key"))
        XCTAssertFalse(SessionLogWatcher.isLog("/c/projects/-tmp-demo/s-1/tool-results/r.json"))
        XCTAssertFalse(SessionLogWatcher.isLog("/c/projects/-tmp-demo/notes.txt"))
    }

    func test_lost_events_ask_for_every_folder_again() {
        let plain = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        XCTAssertEqual(SessionLogWatcher.change(paths: ["/r/a.jsonl", "/r/b.txt"], flags: [plain, plain]), .paths(["/r/a.jsonl"]))
        XCTAssertNil(SessionLogWatcher.change(paths: ["/r/b.txt"], flags: [plain]))
        for lost in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagRootChanged] {
            XCTAssertEqual(SessionLogWatcher.change(paths: ["/r/a.jsonl", "/r"], flags: [plain, FSEventStreamEventFlags(lost)]),
                           .rescan, "flag \(lost)")
        }
    }

    func test_a_written_log_is_reported_and_nothing_else() throws {
        let recorder = Recorder()
        let watcher = SessionLogWatcher { recorder.add($0) }
        XCTAssertTrue(watcher.start(folders: [folder, folder.appendingPathComponent("missing")], latency: 0.1))
        defer { watcher.stop() }

        try Data("x".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        let log = folder.appendingPathComponent("-tmp-demo-project/s-1.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: log)

        XCTAssertTrue(recorder.waitFor(timeout: 10) { recorder.paths.contains { $0.hasSuffix("/-tmp-demo-project/s-1.jsonl") } })
        XCTAssertFalse(recorder.paths.contains { $0.hasSuffix("notes.txt") })
    }

    func test_nothing_reported_after_stop() throws {
        let recorder = Recorder()
        let watcher = SessionLogWatcher { recorder.add($0) }
        XCTAssertTrue(watcher.start(folders: [folder], latency: 0.1))
        watcher.stop()
        try Data("{}\n".utf8).write(to: folder.appendingPathComponent("s-1.jsonl"))
        XCTAssertFalse(recorder.waitFor(timeout: 1.5) { !recorder.paths.isEmpty })
    }

    func test_nothing_to_watch_does_not_start() {
        let watcher = SessionLogWatcher { _ in }
        XCTAssertFalse(watcher.start(folders: [folder.appendingPathComponent("missing")]))
    }
}

@MainActor
final class SessionDigestMonitorTests: XCTestCase {
    private var folder: URL!
    private var claudeRoot: URL { folder.appendingPathComponent("claude/projects", isDirectory: true) }
    private var codexRoot: URL { folder.appendingPathComponent("codex/sessions", isDirectory: true) }

    final class Grants: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var granted: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionDigestMonitorTests-\(UUID().uuidString)", isDirectory: true)
        for url in [claudeRoot, codexRoot] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Grant lookups, by path; the first one can run something.
    final class GrantCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private var first: (@Sendable () -> Void)?
        init(first: (@Sendable () -> Void)? = nil) { self.first = first }
        func record(_ path: String) {
            let run: (@Sendable () -> Void)? = lock.withLock {
                paths.append(path)
                defer { first = nil }
                return first
            }
            run?()
        }
        func count(of path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }
    }

    final class MonitorBox: @unchecked Sendable {
        var monitor: SessionDigestMonitor?
    }

    // By default only the watcher can bring a change in time: the timers are long.
    private func monitor(isSandboxed: Bool = false, grants: Grants = Grants(),
                         timing: SessionDigestMonitor.Timing = .init(throttle: 0.1, busyTick: 60, quietTick: 60, fullScanEvery: 600),
                         hasGrant: (@Sendable (String) -> Bool)? = nil) -> SessionDigestMonitor {
        let sources = SessionDigestSources(claudeProjectsRoots: [claudeRoot], codexSessionsRoots: [codexRoot], codexSessionIndex: nil)
        var settings = SessionDigestIndex.Settings(sources: sources, cacheDirectory: folder.appendingPathComponent("cache"))
        settings.saveInterval = 0
        return SessionDigestMonitor(
            index: SessionDigestIndex(settings: settings), sources: sources, timing: timing,
            isSandboxed: isSandboxed, hasGrant: hasGrant ?? { _ in grants.granted })
    }

    private func writeLog(_ id: String) throws {
        let url = claudeRoot.appendingPathComponent("-tmp-demo-project/\(id).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = [ClaudeLogDigestTests.user("go", at: 1),
                     ClaudeLogDigestTests.assistant([ClaudeLogDigestTests.text("Done.")], stop: "end_turn", at: 2)]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private func sessionIds(of monitor: SessionDigestMonitor, becoming expected: Set<String>, within timeout: TimeInterval = 10) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if Set(await monitor.index.digests.map(\.sessionId)) == expected { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return Set(await monitor.index.digests.map(\.sessionId)) == expected
    }

    func test_a_new_log_is_read_from_the_watcher_alone() async throws {
        try writeLog("s-0")
        let monitor = monitor()
        await monitor.start(role: .owner)
        defer { monitor.stop() }
        let first = await sessionIds(of: monitor, becoming: ["s-0"])
        XCTAssertTrue(first, "the first scan")

        // The event for a log written just before the start can come late and
        // join the next one's, so one scan may read both. Scans that always
        // read every log never read only one.
        var written: Set<String> = ["s-0"]
        var read = Int.max
        for number in 1...5 where read > 1 {
            try writeLog("s-\(number)")
            written.insert("s-\(number)")
            let found = await sessionIds(of: monitor, becoming: written)
            XCTAssertTrue(found)
            read = await monitor.index.lastScanStats.files
        }
        XCTAssertLessThanOrEqual(read, 1, "only what changed was read")
    }

    func test_a_grant_taken_back_and_given_again() async throws {
        try writeLog("s-1")
        let grants = Grants()
        let monitor = monitor(isSandboxed: true, grants: grants)
        await monitor.start(role: .owner)
        defer { monitor.stop() }
        let first = await sessionIds(of: monitor, becoming: ["s-1"])
        XCTAssertTrue(first)

        grants.granted = false
        NotificationCenter.default.post(name: BookmarkManager.grantsDidChange, object: nil)
        let gone = await sessionIds(of: monitor, becoming: [])
        XCTAssertTrue(gone)

        grants.granted = true
        NotificationCenter.default.post(name: BookmarkManager.grantsDidChange, object: nil)
        let back = await sessionIds(of: monitor, becoming: ["s-1"])
        XCTAssertTrue(back)
    }

    func test_stop_while_starting_leaves_nothing_running() async throws {
        try writeLog("s-1")
        let box = MonitorBox()
        // Stopped while it applies the grants, as when the notebook is
        // switched off as it starts.
        let calls = GrantCalls { MainActor.assumeIsolated { box.monitor?.stop() } }
        let live = SessionDigestSources.claudeLiveFolder(forProjectsRoot: claudeRoot).path
        let monitor = monitor(isSandboxed: true, hasGrant: { calls.record($0); return true })
        box.monitor = monitor
        await monitor.start(role: .owner)
        XCTAssertFalse(monitor.isWatching)
        NotificationCenter.default.post(name: BookmarkManager.grantsDidChange, object: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calls.count(of: live), 0, "nothing watched, and a grant change heard by no one")

        await monitor.start(role: .owner)
        defer { monitor.stop() }
        XCTAssertTrue(monitor.isWatching)
        XCTAssertEqual(calls.count(of: live), 1)
        NotificationCenter.default.post(name: BookmarkManager.grantsDidChange, object: nil)
        let end = Date().addingTimeInterval(5)
        while calls.count(of: live) < 2, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calls.count(of: live), 2, "one observer: the grants are looked at once per change")
        let ids = await sessionIds(of: monitor, becoming: ["s-1"])
        XCTAssertTrue(ids)
    }

    func test_a_folder_made_after_the_start_is_watched() async throws {
        try FileManager.default.removeItem(at: claudeRoot)
        let monitor = monitor(timing: .init(throttle: 0.1, busyTick: 0.2, quietTick: 0.2, fullScanEvery: 600))
        await monitor.start(role: .owner)
        defer { monitor.stop() }
        try writeLog("s-1")
        let first = await sessionIds(of: monitor, becoming: ["s-1"])
        XCTAssertTrue(first, "listed once the folder is there")
        // The timers list nothing again for 600 s: only a watcher on the new
        // folder brings this one.
        try writeLog("s-2")
        let second = await sessionIds(of: monitor, becoming: ["s-1", "s-2"])
        XCTAssertTrue(second)
    }

    func test_the_helper_starts_nothing() async throws {
        try writeLog("s-1")
        let monitor = monitor()
        await monitor.start(role: .reader)
        let ids = await sessionIds(of: monitor, becoming: ["s-1"], within: 1)
        XCTAssertFalse(ids)
    }
}
#endif
