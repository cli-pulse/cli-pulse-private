import XCTest
@testable import CLIPulseCore

/// iter22: pin the filter that strips stale + helper-process-artifact
/// rows out of the macOS Sessions tab. See `SessionFreshnessFilter`
/// for the rationale.
final class SessionFreshnessFilterTests: XCTestCase {
    // Use the same formatter shape as `SessionRecord.lastActiveDate`
    // (default ISO8601DateFormatter, no fractional seconds) so the
    // filter under test actually parses our test inputs.
    private let isoFormatter = ISO8601DateFormatter()

    private func makeSession(
        id: String = UUID().uuidString,
        name: String = "Claude · cli-pulse",
        provider: String = "Claude",
        device: String = "MacBook Pro",
        lastActive: Date,
        status: String = "running"
    ) -> SessionRecord {
        SessionRecord(
            id: id,
            name: name,
            provider: provider,
            project: "cli-pulse",
            device_name: device,
            started_at: isoFormatter.string(from: lastActive),
            last_active_at: isoFormatter.string(from: lastActive),
            status: status,
            total_usage: 0,
            estimated_cost: 0,
            cost_status: "Estimated",
            requests: 0,
            error_count: 0
        )
    }

    func test_filterCurrent_keepsFreshSessions() {
        let now = Date()
        let fresh = makeSession(lastActive: now.addingTimeInterval(-60))
        let result = SessionFreshnessFilter.filterCurrent([fresh], now: now)
        XCTAssertEqual(result.count, 1)
    }

    func test_filterCurrent_dropsSessionsOlderThan5Min() {
        let now = Date()
        let stale = makeSession(lastActive: now.addingTimeInterval(-301))
        let result = SessionFreshnessFilter.filterCurrent([stale], now: now)
        XCTAssertTrue(result.isEmpty, "Sessions older than 300s should be dropped")
    }

    func test_filterCurrent_dropsHelperUploadedHistoricalRows() {
        let now = Date()
        // Mirror the manual-test screenshot: 28 days old, helper device.
        let helperHistorical = makeSession(
            name: "Claude · my-project",
            device: "CLI Pulse Helper",
            lastActive: now.addingTimeInterval(-28 * 86_400),
            status: "ended"
        )
        let result = SessionFreshnessFilter.filterCurrent([helperHistorical], now: now)
        XCTAssertTrue(result.isEmpty, "28-day-old helper rows must not survive into the current Sessions tab")
    }

    func test_filterCurrent_dropsApplicationsPathArtifact() {
        let now = Date()
        let artifact = makeSession(
            name: "/Applications/Claude.app/Contents/MacOS/Claude",
            lastActive: now.addingTimeInterval(-60)
        )
        let result = SessionFreshnessFilter.filterCurrent([artifact], now: now)
        XCTAssertTrue(result.isEmpty, "Process-path artifact rows must not appear in Sessions")
    }

    func test_filterCurrent_dropsHelperBundleArtifact() {
        let now = Date()
        let artifact = makeSession(
            name: "/Applications/Codex.app/Contents/Helper",
            lastActive: now.addingTimeInterval(-30)
        )
        let result = SessionFreshnessFilter.filterCurrent([artifact], now: now)
        XCTAssertTrue(result.isEmpty)
    }

    func test_filterCurrent_dropsNodeFlagArtifact() {
        let now = Date()
        let artifact = makeSession(
            name: "node --no-warnings=DEP0040 /usr/local/bin/codex",
            lastActive: now.addingTimeInterval(-60)
        )
        let result = SessionFreshnessFilter.filterCurrent([artifact], now: now)
        XCTAssertTrue(result.isEmpty)
    }

    func test_filterCurrent_keepsSynthesizedJsonlSessionName() {
        let now = Date()
        // CostUsageScanner.synthesizeSessions emits "<provider> · <project>".
        let synthesized = makeSession(
            name: "Claude · cli-pulse",
            lastActive: now.addingTimeInterval(-60)
        )
        let result = SessionFreshnessFilter.filterCurrent([synthesized], now: now)
        XCTAssertEqual(result, [synthesized], "Synthesized JSONL sessions must survive the filter")
    }

    func test_filterCurrent_dropsSessionsWithUnparseableTimestamp() {
        let now = Date()
        let bad = SessionRecord(
            id: "x", name: "Claude · cli-pulse", provider: "Claude", project: "cli-pulse",
            device_name: "Mac", started_at: "not-a-date", last_active_at: "also-not-a-date",
            status: "running", total_usage: 0, estimated_cost: 0,
            cost_status: "Estimated", requests: 0, error_count: 0
        )
        XCTAssertTrue(SessionFreshnessFilter.filterCurrent([bad], now: now).isEmpty)
    }

    // MARK: - mergeCloudAndLocalSessions (iter23)

    private func makeLocalSynthSession(
        id: String,
        provider: String = "Codex",
        project: String,
        device: String = "MacBook Pro",
        lastActive: Date
    ) -> SessionRecord {
        SessionRecord(
            id: "jsonl-\(provider.lowercased())-\(id)",
            name: "\(provider) session",
            provider: provider,
            project: project,
            device_name: device,
            started_at: isoFormatter.string(from: lastActive.addingTimeInterval(-300)),
            last_active_at: isoFormatter.string(from: lastActive),
            status: "Running",
            total_usage: 0,
            estimated_cost: 0,
            cost_status: "normal",
            requests: 1,
            error_count: 0,
            collection_confidence: "medium",
            project_hash: nil
        )
    }

    func test_merge_emptyCloud_oneLocalCandidate_yieldsOneCodexRow() {
        let now = Date()
        let local = makeLocalSynthSession(id: "abc", project: "cli-pulse", lastActive: now.addingTimeInterval(-30))
        let merged = SessionFreshnessFilter.mergeCloudAndLocalSessions(cloudFresh: [], localFresh: [local])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.provider, "Codex")
        XCTAssertEqual(merged.first?.project, "cli-pulse")
    }

    func test_merge_freshCloudFromOtherDevice_andLocal_keepsBoth() {
        let now = Date()
        let local = makeLocalSynthSession(id: "abc", project: "cli-pulse", device: "MacBookPro", lastActive: now.addingTimeInterval(-30))
        let cloudOther = makeSession(
            id: "cloud-xyz",
            name: "Claude · backend",
            provider: "Claude",
            device: "OtherMac",
            lastActive: now.addingTimeInterval(-60)
        )
        let merged = SessionFreshnessFilter.mergeCloudAndLocalSessions(
            cloudFresh: [cloudOther],
            localFresh: [local]
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged.contains(where: { $0.provider == "Codex" }))
        XCTAssertTrue(merged.contains(where: { $0.provider == "Claude" }))
    }

    func test_merge_collidingId_localWins() {
        let now = Date()
        // Cloud uploaded a synthesized row earlier; local has a fresher mtime.
        let local = makeLocalSynthSession(id: "abc", project: "cli-pulse", lastActive: now.addingTimeInterval(-10))
        let cloudOlder = SessionRecord(
            id: "jsonl-codex-abc",          // same id key
            name: "Codex session",
            provider: "Codex",
            project: "cli-pulse",
            device_name: "MacBook Pro",
            started_at: isoFormatter.string(from: now.addingTimeInterval(-400)),
            last_active_at: isoFormatter.string(from: now.addingTimeInterval(-200)),
            status: "Running",
            total_usage: 1,
            estimated_cost: 0,
            cost_status: "normal",
            requests: 1, error_count: 0
        )
        let merged = SessionFreshnessFilter.mergeCloudAndLocalSessions(
            cloudFresh: [cloudOlder],
            localFresh: [local]
        )
        XCTAssertEqual(merged.count, 1, "collision must dedupe to one row")
        XCTAssertEqual(merged.first?.last_active_at, local.last_active_at, "local wins")
    }

    func test_merge_isOrderedByMostRecentlyActive() {
        let now = Date()
        let older = makeLocalSynthSession(id: "old", project: "p1", lastActive: now.addingTimeInterval(-200))
        let newer = makeLocalSynthSession(id: "new", project: "p2", lastActive: now.addingTimeInterval(-30))
        let merged = SessionFreshnessFilter.mergeCloudAndLocalSessions(
            cloudFresh: [],
            localFresh: [older, newer]
        )
        XCTAssertEqual(merged.first?.project, "p2", "Most recently active first")
    }

    // MARK: - resolveCloudSessions (iter23.1 bug fix)

    /// Pin the iter23 → iter23.1 regression: the cloud-route session
    /// merge MUST consume `costScanData.activeSessionCandidates`
    /// directly. Pre-iter23.1 it pulled from
    /// `scanResult?.activeSessionCandidates ?? []` where
    /// `scanResult` was `nil` whenever `costScanData.entries`
    /// was empty — which happens for a brand-new Codex JSONL
    /// before the daily-bucket parser has caught up. The result
    /// was an empty Sessions tab while Codex was still actively
    /// writing.
    func test_resolveCloudSessions_freshCandidate_withEmptyEntries_yieldsFinalSession() {
        let now = Date()
        // The candidate input mimics what
        // `CostUsageScanner.buildCodexCandidates` emits for a
        // freshly-written rollout JSONL whose token entries
        // haven't been parsed into the cache yet.
        let candidate = CostUsageScanResult.ActiveSessionCandidate(
            provider: "Codex",
            filePath: "/tmp/fresh.jsonl",
            projectName: "cli-pulse",
            projectRoot: "/Users/jason/cli-pulse",
            sessionId: "fresh-session-1",
            lastModified: now.addingTimeInterval(-30),
            totalTokens: 0,
            totalCost: 0,
            messageCount: 0
        )

        let resolution = SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: [],          // server hasn't seen this session yet
            candidates: [candidate],
            deviceName: "test-host",
            now: now
        )

        XCTAssertEqual(resolution.candidatesRaw, 1, "Helper must count candidates BEFORE the empty-entries gate")
        XCTAssertEqual(resolution.localSynth, 1, "Synthesized session must be retained")
        XCTAssertEqual(resolution.merged.count, 1)
        let session = resolution.merged.first
        XCTAssertEqual(session?.provider, "Codex")
        XCTAssertEqual(session?.project, "cli-pulse")
    }

    func test_resolveCloudSessions_staleCloudHelperRow_andFreshCandidate_dropsHelperRow() {
        let now = Date()
        let staleHelperRow = SessionRecord(
            id: "cloud-stale-1",
            name: "/Applications/Claude.app/Contents/MacOS/Claude",   // process artifact
            provider: "Claude",
            project: "cli-pulse",
            device_name: "CLI Pulse Helper",
            started_at: isoFormatter.string(from: now.addingTimeInterval(-30 * 86400)),
            last_active_at: isoFormatter.string(from: now.addingTimeInterval(-28 * 86400)),
            status: "ended",
            total_usage: 0, estimated_cost: 0, cost_status: "Estimated",
            requests: 0, error_count: 0
        )
        let candidate = CostUsageScanResult.ActiveSessionCandidate(
            provider: "Codex",
            filePath: "/tmp/fresh-2.jsonl",
            projectName: "cli-pulse",
            projectRoot: "/Users/jason/cli-pulse",
            sessionId: "fresh-2",
            lastModified: now.addingTimeInterval(-15),
            totalTokens: 0, totalCost: 0, messageCount: 0
        )
        let resolution = SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: [staleHelperRow],
            candidates: [candidate],
            deviceName: "MacBook Pro",
            now: now
        )
        XCTAssertEqual(resolution.cloudFresh, 0, "stale helper row must be filtered before merge")
        XCTAssertEqual(resolution.merged.count, 1)
        XCTAssertEqual(resolution.merged.first?.provider, "Codex")
    }

    func test_resolveCloudSessions_emptyEverywhere_returnsEmpty() {
        let resolution = SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: [],
            candidates: [],
            deviceName: "MacBook Pro",
            now: Date()
        )
        XCTAssertTrue(resolution.merged.isEmpty)
        XCTAssertEqual(resolution.cloudRaw, 0)
        XCTAssertEqual(resolution.candidatesRaw, 0)
    }

    func test_merge_dropsCloudRowsThatLookLikeProcessArtifacts_throughUpstreamFilter() {
        // The merge function trusts that callers already passed
        // both inputs through `filterCurrent`. This test pins the
        // documented expectation: artifact rows must be removed by
        // the caller's filter step before merging — this test mirrors
        // what the cloud-route caller in DataRefreshManager does.
        let now = Date()
        let cloudArtifact = makeSession(
            name: "/Applications/Claude.app/Contents/MacOS/Claude",
            device: "CLI Pulse Helper",
            lastActive: now.addingTimeInterval(-30)
        )
        let local = makeLocalSynthSession(id: "live", project: "cli-pulse", lastActive: now.addingTimeInterval(-10))

        // Caller-side filter step that must precede the merge.
        let filteredCloud = SessionFreshnessFilter.filterCurrent([cloudArtifact], now: now)
        let merged = SessionFreshnessFilter.mergeCloudAndLocalSessions(
            cloudFresh: filteredCloud,
            localFresh: [local]
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.provider, "Codex")
    }

    // MARK: - One row for each session (1.68)

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let host = "macbook.local"
    private let paired = "Tester's MacBook"

    /// A row LocalScanner uploaded in its last scan, 30 s ago, of a process
    /// `started` seconds old.
    private func scanRow(
        _ pid: Int, provider: String = "Claude", project: String = "shop", device: String? = nil, started: TimeInterval = 7_200
    ) -> SessionRecord {
        SessionRecord(
            id: "local-\(pid)-\(1_800_000_000 - Int(started))", name: provider.lowercased(), provider: provider, project: project,
            device_name: device ?? paired, started_at: isoFormatter.string(from: now.addingTimeInterval(-started)),
            last_active_at: isoFormatter.string(from: now.addingTimeInterval(-30)), status: "Running",
            total_usage: 10_800, estimated_cost: 0, cost_status: "Estimated", requests: 160, error_count: 0,
            collection_confidence: "high")
    }

    private func log(
        _ id: String, provider: String = "Claude", project: String = "shop", written: TimeInterval = 10,
        tokens: Int = 4_200, subagent: Bool = false
    ) -> CostUsageScanResult.ActiveSessionCandidate {
        .init(provider: provider, filePath: "/logs/\(id).jsonl", projectName: project, projectRoot: nil, sessionId: id,
              lastModified: now.addingTimeInterval(-written), totalTokens: tokens, totalCost: 0.5, messageCount: 7,
              isSubagent: subagent)
    }

    private func list(_ cloud: [SessionRecord], _ logs: [CostUsageScanResult.ActiveSessionCandidate]) -> [SessionRecord] {
        SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: cloud, candidates: logs, deviceName: host, pairedName: paired, now: now).merged
    }

    private func ids(_ cloud: [SessionRecord], _ logs: [CostUsageScanResult.ActiveSessionCandidate]) -> [String] {
        list(cloud, logs).map(\.id).sorted()
    }

    private func isRunning(_ session: SessionRecord) -> Bool {
        SessionFreshnessTierClassifier.classify(session, now: now) == .activeProcess
    }

    /// Four sessions in one folder were one row on the Mac and four on the
    /// iPhone.
    func test_sessionsInOneFolder_eachHaveARow() {
        XCTAssertEqual(ids([scanRow(1), scanRow(2)], []), [scanRow(1).id, scanRow(2).id])
        XCTAssertEqual(ids([scanRow(1), scanRow(1, device: "Other Mac")], []).count, 2, "two Macs, one pid and start")
    }

    func test_aSessionsProcessAndItsLog_areOneRunningRow() throws {
        let scan = scanRow(1)
        let row = try XCTUnwrap(list([scan], [log("a")]).first)
        XCTAssertEqual(ids([scan], [log("a")]), ["jsonl-claude-a"])
        XCTAssertEqual(row.total_usage, 4_200, "the log's tokens, not the scan's runtime")
        XCTAssertEqual(row.estimated_cost, 0.5)
        XCTAssertEqual(row.requests, 7)
        XCTAssertEqual(row.project, "shop")
        XCTAssertEqual(row.device_name, paired)
        XCTAssertEqual(row.started_at, scan.started_at)
        XCTAssertEqual(row.last_active_at, scan.last_active_at, "with the log's time a quiet session would turn Recent")
        XCTAssertTrue(isRunning(row))
        XCTAssertFalse(row.hasProcessHeuristicMetrics)
        // Control: a log without a process is no proof that one runs.
        XCTAssertEqual(list([], [log("a")]).map(isRunning), [false])
    }

    func test_thisMacIsKnownByBothItsNames_andAnotherMacIsNotTouched() {
        XCTAssertEqual(ids([scanRow(1, device: host)], [log("a")]), ["jsonl-claude-a"])
        XCTAssertEqual(ids([scanRow(1, device: "Other Mac")], [log("a")]), ["jsonl-claude-a", scanRow(1).id])
        XCTAssertEqual(SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: [scanRow(1)], candidates: [log("a")], deviceName: host, now: now).merged.count, 2,
                       "control: without the paired name the row is another Mac's")
    }

    func test_theRefreshPassesThePairedName() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        for line in ["let pairedDeviceName = HelperConfig.recordedDevice(runtimeEnvironment: runtimeEnvironment)?.name",
                     "pairedDeviceName: pairedDeviceName", "pairedName: context.pairedDeviceName,"] {
            XCTAssertTrue(source.contains(line), "\(line): a paired Mac lists each session in use twice")
        }
    }

    func test_aLogOfAnotherProjectOrTool_leavesTheScanRow() {
        XCTAssertEqual(ids([scanRow(1)], [log("a", project: "blog")]).count, 2)
        XCTAssertEqual(ids([scanRow(1)], [log("a", provider: "Codex")]).count, 2)
        XCTAssertEqual(ids([scanRow(1, project: "shop ")], [log("a", project: "shop ")]), ["jsonl-claude-a"],
                       "a folder's name is taken as it is")
        // A process with no project to show is the next best.
        XCTAssertEqual(ids([scanRow(1, project: "unknown")], [log("a")]), ["jsonl-claude-a"])
        XCTAssertEqual(ids([scanRow(1, project: "unknown", started: 60), scanRow(2)], [log("a")]),
                       ["jsonl-claude-a", scanRow(1, started: 60).id], "the same project comes first")
    }

    /// `claude` in the home folder, and one in another folder that has ended:
    /// the ended one wrote last, but the process is the other's.
    func test_everyLogLooksInItsOwnProjectFirst() {
        let home = (NSHomeDirectory() as NSString).lastPathComponent
        let rows = list([scanRow(1, project: "unknown")],
                        [log("ended", project: "blog", written: 30), log("home", project: home, written: 60)])
        XCTAssertEqual(rows.filter(isRunning).map(\.id), ["jsonl-claude-home"])
        XCTAssertEqual(rows.count, 2)
    }

    /// Whichever of the two wrote last: they changed places at random refreshes.
    func test_twoBusySessions_areTwoRunningRowsThatKeepTheirPlaces() {
        let processes = [scanRow(1), scanRow(2, started: 3_600)]
        for (a, b) in [(10.0, 20.0), (20.0, 10.0)] {
            let rows = list(processes, [log("a", written: a), log("b", written: b)])
            XCTAssertEqual(rows.map(\.id), ["jsonl-claude-b", "jsonl-claude-a"], "written \(a) s and \(b) s ago")
            XCTAssertEqual(rows.map(\.started_at), processes.reversed().map(\.started_at), "each keeps its start, too")
            XCTAssertEqual(rows.map(isRunning), [true, true])
        }
    }

    /// The ids say only which process a log in use has. A session that ended
    /// minutes ago takes none from the two that go on, and a log last written
    /// before a process started is not that process's.
    func test_theIdsGiveNoLogAProcessItCannotHave() {
        let processes = [scanRow(1), scanRow(2, started: 60)]
        let rows = list(processes, [log("a"), log("b", written: 20), log("z", written: 50)])
        XCTAssertEqual(rows.filter(isRunning).map(\.id), ["jsonl-claude-b", "jsonl-claude-a"])
        XCTAssertEqual(rows.count, 3)
        let older = list(processes, [log("a"), log("z", written: 120)])
        XCTAssertEqual(older.map(\.id), ["jsonl-claude-a", "jsonl-claude-z"])
        XCTAssertEqual(older.map(\.started_at), processes.reversed().map(\.started_at))
        XCTAssertEqual(older.map(isRunning), [true, true])
    }

    /// The last started takes the log written last. The other one, idle, keeps
    /// its row.
    func test_ofSeveralProcesses_theLastStartedTakesTheLog() {
        XCTAssertEqual(ids([scanRow(1), scanRow(2, started: 600)], [log("a")]), ["jsonl-claude-a", scanRow(1).id])
        XCTAssertEqual(ids([scanRow(2, started: 600), scanRow(1)], [log("a")]), ["jsonl-claude-a", scanRow(1).id])
        XCTAssertEqual(ids([scanRow(1), scanRow(2)], [log("a")]), ["jsonl-claude-a", scanRow(1).id])
    }

    /// `/exit`, then `claude` again in the same folder.
    func test_aLogOlderThanTheProcess_isAnotherSessions() {
        XCTAssertEqual(ids([scanRow(1, started: 60)], [log("ended", written: 120)]).count, 2)
        XCTAssertEqual(ids([scanRow(1, started: 60)], [log("ended", written: 50)]), ["jsonl-claude-ended"], "control")
    }

    /// One session is idle and one gives work to two subagents, whose logs are
    /// written last: they take no process's row and add none.
    func test_aSubagentIsPartOfItsSession() {
        let logs = [log("s1", written: 1, subagent: true), log("s2", written: 2, subagent: true), log("b")]
        let rows = list([scanRow(1), scanRow(2, started: 600)], logs)
        XCTAssertEqual(rows.map(\.id).sorted(), ["jsonl-claude-b", scanRow(1).id])
        XCTAssertEqual(rows.map(isRunning), [true, true])
        XCTAssertEqual(ids([scanRow(1)], [log("s1", subagent: true)]), [scanRow(1).id])
        // A session with no project to show has its log's.
        XCTAssertEqual(ids([scanRow(1, project: "unknown")], logs), ["jsonl-claude-b"])
        // In the home folder, which only a log names, also while the main log is silent.
        let home = (NSHomeDirectory() as NSString).lastPathComponent
        XCTAssertEqual(ids([scanRow(1, project: "unknown")], [log("s1", project: home, subagent: true)]), [scanRow(1).id])
        // Where no process is seen, as in the App Store edition, and in
        // another folder, it has its row as before.
        XCTAssertEqual(ids([], logs).count, 3)
        XCTAssertEqual(ids([scanRow(1)], [log("s1", project: "blog", subagent: true)]).count, 2)
        XCTAssertEqual(SessionFreshnessFilter.resolveCloudSessions(
            cloudSessions: [], candidates: logs, deviceName: host, now: now).localSynth, 3)
    }

    /// All rows of one scan have the same time. They came out of a dictionary
    /// in another order at every refresh.
    func test_rowsOfOneScan_keepTheirOrder() {
        let rows = (1...12).map { scanRow($0, started: TimeInterval(3_600 + $0 % 4 * 60)) }
        let expected = rows.sorted { ($0.started_at, $0.id) > ($1.started_at, $1.id) }.map(\.id)
        for _ in 0..<5 {
            XCTAssertEqual(list(rows.shuffled(), []).map(\.id), expected)
            XCTAssertEqual(SessionFreshnessTierClassifier.partition(rows.shuffled(), now: now).active.map(\.id), expected)
        }
    }
}
