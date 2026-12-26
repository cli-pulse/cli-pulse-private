import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A1): `~/.claude/sessions/<pid>.json`, read only while the process it
/// names is the one running. Made-up files in a temporary folder; the process
/// table is a stub.
final class ClaudeLiveSessionsTests: XCTestCase {
    private var folder: URL!
    // "Mon Dec  7 17:10:26 2026" in UTC.
    private let started = 1_796_663_426

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeLiveSessionsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ name: String, _ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: folder.appendingPathComponent(name))
    }

    private func record(pid: Int, session: String, status: String?, extra: [String: Any] = [:]) -> [String: Any] {
        var o: [String: Any] = [
            "pid": pid, "sessionId": session, "cwd": "/tmp/demo", "procStart": "Mon Dec  7 17:10:26 2026",
            "kind": "interactive", "entrypoint": "claude-desktop", "hostSessionId": "local_0000-demo",
            "name": "demo session", "statusUpdatedAt": 1_796_663_500_000, "startedAt": 1_796_663_427_737,
        ]
        if let status { o["status"] = status }
        for (k, v) in extra { o[k] = v }
        return o
    }

    func test_reads_a_running_session_and_its_status() throws {
        try write("101.json", record(pid: 101, session: "s-busy", status: "busy"))
        try write("102.json", record(pid: 102, session: "s-wait", status: "waiting", extra: ["waitingFor": "dialog open"]))
        try write("103.json", record(pid: 103, session: "s-idle", status: "idle"))
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { _ in self.started })
        XCTAssertEqual(live.count, 3)
        XCTAssertEqual(live["s-busy"]?.first?.status.status, .busy)
        XCTAssertEqual(live["s-wait"]?.first?.status.status, .waiting(for: "dialog open"))
        XCTAssertEqual(live["s-idle"]?.first?.status.status, .idle)
        XCTAssertEqual(live["s-busy"]?.first?.status.since, Date(timeIntervalSince1970: 1_796_663_500))
        XCTAssertEqual(live["s-busy"]?.first?.hostSessionId, "local_0000-demo")
        XCTAssertEqual(live["s-busy"]?.first?.name, "demo session")
    }

    func test_a_file_whose_process_is_gone_or_another_one_is_ignored() throws {
        try write("201.json", record(pid: 201, session: "s-gone", status: "waiting"))
        try write("202.json", record(pid: 202, session: "s-reused", status: "busy"))
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { pid in
            pid == 202 ? self.started + 3600 : nil  // 201 not running; 202 is a later process
        })
        XCTAssertTrue(live.isEmpty)
    }

    func test_only_pid_json_files_are_opened() throws {
        try write("301.json", record(pid: 301, session: "s-ok", status: "idle"))
        // A key file next to it, a pid that does not match its name, other names.
        try Data("secret".utf8).write(to: folder.appendingPathComponent("301.abcdef.key"))
        try write("302.json", record(pid: 999, session: "s-mismatch", status: "busy"))
        try write("notes.json", record(pid: 303, session: "s-name", status: "busy"))
        try write("304.json.bak", record(pid: 304, session: "s-bak", status: "busy"))
        var asked: [Int32] = []
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { pid in asked.append(pid); return self.started })
        XCTAssertEqual(Set(live.keys), ["s-ok"])
        XCTAssertFalse(asked.contains(303))
        XCTAssertFalse(asked.contains(304))
    }

    func test_a_host_id_is_kept_only_in_the_desktop_apps_form() throws {
        try write("401.json", record(pid: 401, session: "s-x", status: "idle", extra: ["hostSessionId": "something-else"]))
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { _ in self.started })
        XCTAssertNil(live["s-x"]?.first?.hostSessionId)
    }

    func test_what_a_process_says_is_kept_short() throws {
        let long = String(repeating: "word ", count: 1000)
        try write("501.json", record(pid: 501, session: "s-long", status: "waiting",
                                     extra: ["waitingFor": long, "cwd": "/" + String(repeating: "d", count: 2000)]))
        try write("502.json", record(pid: 502, session: "s-odd", status: String(repeating: "x", count: 500)))
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { _ in self.started })
        guard case .waiting(let reason)? = live["s-long"]?.first?.status.status else { return XCTFail("waiting") }
        XCTAssertLessThanOrEqual(reason?.count ?? .max, SessionDigest.titleLimit)
        XCTAssertNil(live["s-long"]?.first?.cwd, "a path longer than PATH_MAX is not kept")
        guard case .other(let odd)? = live["s-odd"]?.first?.status.status else { return XCTFail("other") }
        XCTAssertLessThanOrEqual(odd.count, 40)
    }

    func test_two_processes_for_one_session_the_newer_status_is_first() throws {
        // Either order of pid, so the directory's order cannot decide.
        try write("601.json", record(pid: 601, session: "s-a", status: "idle", extra: ["statusUpdatedAt": 1_796_663_500_000]))
        try write("602.json", record(pid: 602, session: "s-a", status: "idle", extra: ["statusUpdatedAt": 1_796_663_600_000]))
        try write("603.json", record(pid: 603, session: "s-b", status: "idle", extra: ["statusUpdatedAt": 1_796_663_600_000]))
        try write("604.json", record(pid: 604, session: "s-b", status: "idle", extra: ["statusUpdatedAt": 1_796_663_500_000]))
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { _ in self.started })
        XCTAssertEqual(live["s-a"]?.map(\.pid), [602, 601])
        XCTAssertEqual(live["s-b"]?.map(\.pid), [603, 604])
    }

    /// A second terminal that only opened the session does not hide what the
    /// first asks for or works on.
    func test_of_the_processes_of_one_session_those_that_ask_or_work_are_first() throws {
        let statuses: [(Int, String, [String: Any])] = [
            (601, "waiting", ["waitingFor": "permission prompt"]), (602, "busy", [:]),
            (603, "waiting", ["waitingFor": "dialog open"]), (604, "idle", [:]),
        ]
        for (pid, status, more) in statuses {
            // The later in the list, the newer.
            let extra = more.merging(["statusUpdatedAt": 1_796_663_000_000 + pid * 1000]) { $1 }
            try write("\(pid).json", record(pid: pid, session: "s-a", status: status, extra: extra))
        }
        let live = ClaudeLiveSessions.read(folder: folder, processStart: { _ in self.started })
        XCTAssertEqual(live["s-a"]?.map(\.pid), [602, 601, 603, 604])
    }

    func test_proc_start_is_read_in_utc() {
        XCTAssertTrue(ClaudeLiveSessions.procStartCandidates("Mon Dec  7 17:10:26 2026").contains(started))
        XCTAssertTrue(ClaudeLiveSessions.procStartCandidates("garbage").isEmpty)
    }

    func test_the_real_process_table_knows_this_process() {
        let pid = getpid()
        XCTAssertNotNil(ClaudeLiveSessions.systemProcessStart(pid))
        XCTAssertNil(ClaudeLiveSessions.systemProcessStart(Int32.max))
    }

    func test_the_process_table_names_the_parent() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        XCTAssertEqual(
            ClaudeLiveSessions.systemParentName(child.processIdentifier),
            String(ProcessInfo.processInfo.processName.prefix(16)))
        XCTAssertNil(ClaudeLiveSessions.systemParentName(Int32.max))
        XCTAssertLessThanOrEqual(ClaudeLiveSessions.helperName.utf8.count, 16, "macOS keeps no more of a name")
    }
}

#endif
