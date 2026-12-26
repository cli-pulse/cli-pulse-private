import XCTest
@testable import CLIPulseCore

#if os(macOS)

final class LocalScannerTests: XCTestCase {

    private let scanner = LocalScanner.shared

    private let liveSecret = LocalScanner.loadProjectHashSecret
    override func setUp() {
        super.setUp()
        LocalScanner.loadProjectHashSecret = { Data(repeating: 7, count: 32) }
    }
    override func tearDown() {
        LocalScanner.loadProjectHashSecret = liveSecret
        super.tearDown()
    }

    // MARK: - No match

    func testNoMatchReturnsNil() {
        XCTAssertNil(scanner.detectProvider("some random process --flag"))
    }

    func testEmptyCommandReturnsNil() {
        XCTAssertNil(scanner.detectProvider(""))
    }

    func testUnrelatedCommandReturnsNil() {
        XCTAssertNil(scanner.detectProvider("/usr/bin/python3 myscript.py"))
    }

    // MARK: - Codex

    func testCodexHighConfidence() {
        let result = scanner.detectProvider("/usr/local/bin/codex --project /Users/jason/app")
        XCTAssertEqual(result?.0, "Codex")
        XCTAssertEqual(result?.1, "high")
    }

    func testOpenAIMediumConfidence() {
        let result = scanner.detectProvider("/usr/local/bin/openai chat")
        XCTAssertEqual(result?.0, "Codex")
        XCTAssertEqual(result?.1, "medium")
    }

    // MARK: - Claude

    func testClaudeHighConfidence() {
        let result = scanner.detectProvider("/opt/claude/bin/claude --project myapp")
        XCTAssertEqual(result?.0, "Claude")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Gemini

    func testGeminiHighConfidence() {
        let result = scanner.detectProvider("gemini code --dir /Users/jason/code")
        XCTAssertEqual(result?.0, "Gemini")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Cursor

    func testCursorHighConfidence() {
        let result = scanner.detectProvider("/Applications/Cursor.app/Contents/MacOS/Cursor")
        XCTAssertEqual(result?.0, "Cursor")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Ollama

    func testOllamaHighConfidence() {
        let result = scanner.detectProvider("/usr/local/bin/ollama serve")
        XCTAssertEqual(result?.0, "Ollama")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Copilot

    func testCopilotHighConfidence() {
        let result = scanner.detectProvider("node /home/user/.vscode/extensions/github.copilot-chat/dist/extension.js")
        XCTAssertEqual(result?.0, "Copilot")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - OpenRouter

    func testOpenRouterHighConfidence() {
        let result = scanner.detectProvider("/usr/local/bin/openrouter --model gpt-4o")
        XCTAssertEqual(result?.0, "OpenRouter")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - JetBrains AI

    func testJetBrainsAIHighConfidence() {
        let result = scanner.detectProvider("/Applications/IntelliJ IDEA.app/jbai-assistant")
        XCTAssertEqual(result?.0, "JetBrains AI")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Kimi K2 is Kimi (1.57)

    func testAKimiK2ProcessCountsAsKimi() {
        // The "Kimi K2" provider is retired (`ProviderRoster`); the model is
        // Moonshot's, and its process is Kimi's.
        let result = scanner.detectProvider("/usr/local/bin/kimi-k2 serve")
        XCTAssertEqual(result?.0, "Kimi")
        XCTAssertEqual(result?.1, "high")
    }

    func testKimiMatchesWithoutK2() {
        let result = scanner.detectProvider("/usr/local/bin/kimi chat")
        XCTAssertEqual(result?.0, "Kimi")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Case insensitivity

    func testCaseInsensitiveMatch() {
        let result = scanner.detectProvider("CLAUDE --version")
        XCTAssertEqual(result?.0, "Claude")
    }

    func testMixedCaseGemini() {
        let result = scanner.detectProvider("Gemini-Pro-CLI start")
        XCTAssertEqual(result?.0, "Gemini")
    }

    // MARK: - Perplexity

    func testPerplexityHighConfidence() {
        let result = scanner.detectProvider("perplexity-cli --search")
        XCTAssertEqual(result?.0, "Perplexity")
        XCTAssertEqual(result?.1, "high")
    }

    func testPplxAbbreviationMatches() {
        let result = scanner.detectProvider("/usr/local/bin/pplx run")
        XCTAssertEqual(result?.0, "Perplexity")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Confidence ranking: high beats medium

    func testHighConfidenceBeatsMediumInSameCommand() {
        // "codex" (high) + "openai" (medium) — high should win
        let result = scanner.detectProvider("/usr/local/bin/codex openai-wrapper")
        XCTAssertEqual(result?.0, "Codex")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - Warp (medium)

    func testWarpMediumConfidence() {
        let result = scanner.detectProvider("/Applications/Warp.app/Contents/MacOS/Warp")
        XCTAssertEqual(result?.0, "Warp")
        XCTAssertEqual(result?.1, "medium")
    }

    // MARK: - Node-launched CLIs (regression for sessions data staleness)

    /// Claude Code / Codex CLI / Gemini CLI etc. often run as
    /// `/usr/local/bin/node /path/to/tool.js …`. Historical `proc_pidpath`
    /// returned only `/usr/local/bin/node`, which matched nothing and left
    /// `public.sessions` empty on Supabase. With the argv-concatenated
    /// command string, the `\bclaude\b` / `\bcodex\b` patterns inside the
    /// script path must now match.
    func testNodeLaunchedCodexMatches() {
        let cmd = "/usr/local/bin/node /Users/jason/.claude/plugins/cache/openai-codex/codex/1.0.1/scripts/app-server-broker.mjs serve"
        let result = scanner.detectProvider(cmd)
        XCTAssertEqual(result?.0, "Codex")
        XCTAssertEqual(result?.1, "high")
    }

    func testNodeLaunchedClaudeCodeMatches() {
        let cmd = "/opt/homebrew/bin/node /Users/jason/.claude/local/node_modules/@anthropic-ai/claude-code/cli.js --print"
        let result = scanner.detectProvider(cmd)
        XCTAssertEqual(result?.0, "Claude")
        XCTAssertEqual(result?.1, "high")
    }

    // MARK: - processArgs(pid:)

    /// Run against the test process itself — every process has argv, so
    /// argv[0] must be non-empty. Verifies the sysctl(KERN_PROCARGS2) walk
    /// produces something we can decode back into UTF-8.
    func testProcessArgsForSelf() {
        let args = LocalScanner.processArgs(pid: getpid())
        XCTAssertNotNil(args, "KERN_PROCARGS2 should succeed for own pid")
        XCTAssertFalse(args?.isEmpty ?? true, "self argv must contain at least argv[0]")
        XCTAssertFalse(args?.first?.isEmpty ?? true, "argv[0] must be non-empty")
    }

    // MARK: - The CPU figure

    func testMachTimeIsConvertedWithTheTimebase() {
        let appleSilicon = mach_timebase_info_data_t(numer: 125, denom: 3)
        XCTAssertEqual(LocalScanner.nanoseconds(machTime: 24_000_000, timebase: appleSilicon), 1e9, accuracy: 1)
        let intel = mach_timebase_info_data_t(numer: 1, denom: 1)
        XCTAssertEqual(LocalScanner.nanoseconds(machTime: 24_000_000, timebase: intel), 24e6, accuracy: 1)
    }

    /// `proc_taskinfo`'s figure for this process, converted, against
    /// `getrusage`, which counts in microseconds. On Intel the two units are
    /// the same, so only Apple silicon can fail this.
    func testTheCPUFigureOfThisProcessMatchesGetrusage() throws {
        func measuredByGetrusage() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let start = measuredByGetrusage()
        var x = 1.0
        while measuredByGetrusage() - start < 0.3 { for _ in 0..<10_000 { x = (x + 1).squareRoot() } }
        XCTAssertGreaterThan(x, 0)

        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        XCTAssertEqual(proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size), size)
        let expected = measuredByGetrusage()
        let seconds = LocalScanner.nanoseconds(machTime: info.pti_total_user + info.pti_total_system) / 1e9
        XCTAssertEqual(seconds, expected, accuracy: expected * 0.1)
    }

    /// A process whose start the kernel did not give is listed as a minute old,
    /// and that minute must not be taken for its age: its CPU time is its whole
    /// life's. And as the made-up start moves with every scan, the alert would
    /// come back each time under another id.
    func testAProcessOfUnknownAgeRaisesNoCPUAlert() {
        let now = 1_800_000_000
        // At least an hour on each core.
        let cpuTime = UInt64(ProcessInfo.processInfo.processorCount) * 3_600_000_000_000
        func alerts(startedAt: Int?) -> [String] {
            let (age, cpu) = LocalScanner.ageAndCPU(startedAt: startedAt, now: now, cpuTime: cpuTime)
            XCTAssertEqual(age, 60, "what its row shows")
            let session = SessionRecord(
                id: "local-4242", name: "claude", provider: "Claude", project: "demo", device_name: "mac",
                started_at: sharedISO8601Formatter.string(from: Date(timeIntervalSince1970: TimeInterval(now - age))),
                last_active_at: "", status: "Running", total_usage: 500, estimated_cost: 0,
                cost_status: "normal", requests: 1, error_count: 0)
            return AlertGenerator.generate(
                device: DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40),
                sessions: [session], sessionCPU: [session.id: cpu],
                now: Date(timeIntervalSince1970: TimeInterval(now))
            ).compactMap { $0["type"] as? String }
        }
        XCTAssertEqual(alerts(startedAt: now - 60), ["Usage Spike"], "control: a start a minute ago")
        XCTAssertEqual(alerts(startedAt: nil), [], "a process of unknown age raised an alert")
    }

    // MARK: - The whole scan, over one process

    /// Runs `check` while the process list holds one real process: `/bin/cat`,
    /// started as `claude`, in `folder`.
    ///
    /// It waits until a byte comes back: the kernel gives no command line while
    /// a program starts.
    private func withOneClaudeProcess(in folder: URL? = nil, _ check: (pid_t) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipulse-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/cat")

        let process = Process()
        process.executableURL = link
        process.currentDirectoryURL = folder
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        input.fileHandleForWriting.write(Data([10]))
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1).count, 1, "the process did not start")

        let pid = process.processIdentifier
        try withProcessList([pid]) { try check(pid) }
    }

    /// Runs `check` while the kernel's list is `pids`, reported as `count` of
    /// them.
    private func withProcessList(_ pids: [pid_t], count: Int32? = nil, _ check: () throws -> Void) rethrows {
        let saved = LocalScanner.procListAllPidsImpl
        defer { LocalScanner.procListAllPidsImpl = saved }
        LocalScanner.procListAllPidsImpl = { buffer, _ in
            for (index, pid) in pids.enumerated() { buffer?[index] = pid }
            return (count ?? Int32(pids.count), 0)
        }
        try check()
    }

    private func kernelStart(of pid: pid_t) throws -> Int {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        XCTAssertEqual(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size), size)
        return Int(info.pbi_start_tvsec)
    }

    /// `proc_listallpids` returns how many pids it wrote, newest first. It was
    /// taken for bytes, so only the newest quarter was read and a session went
    /// missing as soon as enough programs had started after it.
    func testTheOldestProcessOfTheListIsFound() throws {
        try withOneClaudeProcess { pid in
            withProcessList([pid_t](repeating: getpid(), count: 7) + [pid]) {
                XCTAssertEqual(scanner.scan().sessions.map(\.provider), ["Claude"], "the end of the list was not read")
            }
            // A list longer than the buffer is cut, never read past its end.
            withProcessList([pid], count: 100_000) {
                XCTAssertEqual(scanner.scan().sessions.count, 1)
            }
        }
    }

    /// The id is the process and its start: the account keeps an id's project
    /// and provider, so another process given the same pid needs another id.
    func testASessionsIdIsItsPidAndStartInEveryScan() throws {
        try withOneClaudeProcess { pid in
            let started = try kernelStart(of: pid)
            // The first scan is often in the process's first second, in which
            // `started_at` is a second early.
            XCTAssertEqual(scanner.scan().sessions.map(\.id), ["local-\(pid)-\(started)"])
            while Int(Date().timeIntervalSince1970) < started + 2 { Thread.sleep(forTimeInterval: 0.05) }
            XCTAssertEqual(scanner.scan().sessions.map(\.id), ["local-\(pid)-\(started)"], "the next scan gave it another id")
        }
    }

    func testAToolsNameInAnArgumentIsNoSession() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo; read line", "claude"]
        process.standardInput = Pipe()
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1).count, 1, "the script did not start")
        withProcessList([process.processIdentifier]) {
            XCTAssertEqual(scanner.listProcesses(nowEpoch: 2_000_000_000).map(\.arguments.last), ["claude"],
                           "the process is not in the list; this test checks nothing")
            XCTAssertEqual(scanner.scan().sessions.map(\.name), [])
        }
    }

    /// What the grouping rests on: the parent, the start and the terminal. And
    /// another user's process, here launchd, is none of ours.
    func testTheKernelsAccountOfAProcess() throws {
        try withOneClaudeProcess { pid in
            let terminal = open("/dev/tty", O_RDONLY | O_NOCTTY)
            defer { if terminal >= 0 { close(terminal) } }
            let started = try kernelStart(of: pid)
            try withProcessList([1, pid]) {
                let rows = scanner.listProcesses(nowEpoch: started + 90)
                XCTAssertEqual(rows.map(\.pid), [pid])
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row.ppid, getpid())
                XCTAssertEqual(row.startedAt, started)
                XCTAssertEqual(row.age, 90)
                XCTAssertEqual(row.hasTerminal, terminal >= 0)
                XCTAssertEqual(row.path, "/bin/cat")
                XCTAssertEqual(row.arguments.map { ($0 as NSString).lastPathComponent }, ["claude"])
            }
        }
    }

    /// A session that has run a moment, without a cost, and a provider row that
    /// says one session runs and has no other figure: not on its card either,
    /// where a count of 0 would read as the provider's own.
    func testAScannedProcessHasNoCostAndItsProviderNoFigures() throws {
        try withOneClaudeProcess { pid in
            let result = scanner.scan()

            let session = try XCTUnwrap(result.sessions.first, "the scan did not list the process")
            XCTAssertTrue(session.id.hasPrefix("local-\(pid)-"), session.id)
            XCTAssertEqual(session.name, "claude")
            XCTAssertEqual(session.provider, "Claude")
            XCTAssertEqual(session.total_usage, 500, "the floor; it has run a moment")
            XCTAssertEqual(session.estimated_cost, 0)
            XCTAssertEqual(session.cost_status, "normal")

            XCTAssertEqual(result.providers.map(\.provider), ["Claude"])
            let row = try XCTUnwrap(result.providers.first)
            XCTAssertEqual(row.today_usage, 0)
            XCTAssertEqual(row.week_usage, 0)
            XCTAssertEqual(row.estimated_cost_today, 0)
            XCTAssertEqual(row.estimated_cost_week, 0)
            XCTAssertEqual(row.cost_status_today, "Unavailable")
            XCTAssertEqual(row.cost_status_week, "Unavailable")
            XCTAssertEqual(row.status_text, CollectorStatusText.activeSessions(1))
            let card = ProviderCardUsageBuilder.build(
                provider: row.provider, usage: row, scanEntries: [], cloudRows: [], readsCloud: false)
            XCTAssertFalse(card.hasAnyFigure, "the card shows a figure nothing counted: \(card.today)")
        }
    }

    /// An alert's id is made from its session's start. A scan that takes more
    /// than a second must not move it, or the same process gets a second alert.
    func testAProcessKeepsItsStartHoweverLongTheScanTakes() throws {
        try withOneClaudeProcess { pid in
            let started = Date(timeIntervalSince1970: TimeInterval(try kernelStart(of: pid)))
            let expected = [sharedISO8601Formatter.string(from: started)]
            // A process is taken to have run for at least a second.
            while Date().timeIntervalSince(started) < 1 { Thread.sleep(forTimeInterval: 0.05) }

            XCTAssertEqual(scanner.scan().sessions.map(\.started_at), expected)
            let list = LocalScanner.procListAllPidsImpl
            LocalScanner.procListAllPidsImpl = { buffer, size in
                Thread.sleep(forTimeInterval: 1.1)
                return list(buffer, size)
            }
            XCTAssertEqual(scanner.scan().sessions.map(\.started_at), expected, "a slow scan moved the start")
        }
    }

    // MARK: - LocalScanner rough-edges (2026-04-25 iter1)

    /// The Claude desktop app installs a Chrome native-messaging host bridge
    /// whose argv contains the literal string "Claude" plus the Chrome
    /// extension id. The provider regex `\bclaude\b` would otherwise create a
    /// zombie "Claude" session for the bridge — `shouldIgnore` must catch it.
    func testChromeNativeHostBridgeIgnored() {
        let nativeHostCommand =
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper " +
            "--type=utility " +
            "/Applications/Claude.app/Contents/Resources/nativehost/chrome-native-host " +
            "fcoeoabgfenejglbffodgkkbkcdhcgfn"
        XCTAssertTrue(
            scanner.shouldIgnore(nativeHostCommand),
            "Claude Chrome native-host bridge must be ignored"
        )

        let bundleIdForm = "node /opt/homebrew/Cellar/com.anthropic.claude.nativehost/host.js"
        XCTAssertTrue(
            scanner.shouldIgnore(bundleIdForm),
            "com.anthropic.claude.nativehost bundle id must be ignored"
        )

        let appPathForm = "/Applications/Claude.app/Contents/Helpers/nativehost arg"
        XCTAssertTrue(
            scanner.shouldIgnore(appPathForm),
            "Claude.app/.../nativehost path form must be ignored"
        )
    }

    /// Real `claude` CLI invocations from inside `Claude.app/Contents/Resources`
    /// must NOT be swept up by the native-host ignore rules. We deliberately
    /// scoped the patterns to `nativehost` / extension id to avoid this.
    func testClaudeCLIInsideAppBundleStillCounted() {
        let cliCommand = "/Applications/Claude.app/Contents/Resources/cli/claude --project /Users/jason/work"
        XCTAssertFalse(
            scanner.shouldIgnore(cliCommand),
            "claude CLI bundled with the desktop app must NOT be ignored"
        )
    }

    /// Node-launched broker scripts often live in a version directory
    /// (e.g. `…/codex/1.0.1/scripts/app-server-broker.mjs`). The label must
    /// not be the version dir, the `scripts` dir, or the `.mjs` filename.
    func testGuessProjectRejectsVersionDirAndScriptLeaf() {
        let cmd = "node /Users/jason/.claude/plugins/cache/openai-codex/codex/1.0.1/scripts/app-server-broker.mjs --port 9000"
        let label = scanner.guessProject(cmd)
        XCTAssertNotEqual(label, "1.0.1")
        XCTAssertNotEqual(label, "scripts")
        XCTAssertNotEqual(label, "app-server-broker.mjs")
        // `codex` is the first acceptable basename when walking up past
        // version + reserved-name dirs. (`openai-codex` would also pass, but
        // the leaf-walk only goes two hops; this asserts what the algorithm
        // currently produces, not the only label that would be acceptable.)
        XCTAssertNotEqual(label, "unknown", "should find SOME human-friendly label, got 'unknown'")
    }

    /// `broker.pid` is a runtime sidecar — the project label must reject it
    /// outright via the suffix list (`.pid`).
    func testGuessProjectRejectsPidSidecar() {
        let cmd = "/usr/local/bin/codex /Users/jason/.codex/broker.pid"
        let label = scanner.guessProject(cmd)
        XCTAssertNotEqual(label, "broker.pid")
        XCTAssertNotEqual(label, ".codex", "hidden dotdir must not be the label either")
    }

    /// When `guessProjectRoot` finds a repo marker, the call site uses that
    /// directory's basename as the project label. This is a behavioural test
    /// using a tmp directory containing `.git`.
    func testRepoMarkerBasenameIsPreferred() throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("clipulse-test-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let gitMarker = tmpRoot.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: gitMarker, withIntermediateDirectories: true)

        // Plant a node script under the tmp repo and verify guessProjectRoot
        // walks up to it.
        let scriptDir = tmpRoot.appendingPathComponent("packages/cli")
        try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
        let scriptPath = scriptDir.appendingPathComponent("entry.js").path

        let cmd = "node \(scriptPath)"
        let root = scanner.guessProjectRoot(cmd)
        XCTAssertEqual(root, tmpRoot.path, "guessProjectRoot must return the dir containing .git")
        XCTAssertEqual(
            (root.map { ($0 as NSString).lastPathComponent }) ?? "",
            tmpRoot.lastPathComponent,
            "basename of the repo root is the preferred project label"
        )
    }

    /// `/Applications/Claude.app/Contents/MacOS/Claude` is an app bundle
    /// dead-end — Claude/MacOS/Contents are reserved infra names and must
    /// not become the project label. Falls through to `unknown`.
    func testGuessProjectRejectsAppBundleLeaf() {
        let cmd = "/Applications/Claude.app/Contents/MacOS/Claude"
        let label = scanner.guessProject(cmd)
        XCTAssertNotEqual(label, "Claude")
        XCTAssertNotEqual(label, "MacOS")
        XCTAssertNotEqual(label, "Contents")
        XCTAssertEqual(label, "unknown", "Claude.app is a dead-end for project labelling")
    }

    // MARK: - proc_listallpids classification (sandbox-denied / no-visible-pids)

    /// When `proc_listallpids` returns `< 0` with `EPERM` (App Store sandbox
    /// denial), the scanner must emit an empty result without throwing or
    /// looping — the dashboard / Sessions tab fallback path then synthesizes
    /// from `CostUsageScanResult.activeSessionCandidates`.
    func testScanReturnsEmptyWhenProcListAllPidsDeniedEPERM() {
        let saved = LocalScanner.procListAllPidsImpl
        LocalScanner.resetDenialLogStateForTesting()
        defer {
            LocalScanner.procListAllPidsImpl = saved
            LocalScanner.resetDenialLogStateForTesting()
        }
        LocalScanner.procListAllPidsImpl = { _, _ in (-1, EPERM) }
        let result = scanner.scan()
        XCTAssertTrue(result.sessions.isEmpty)
        XCTAssertTrue(result.providers.isEmpty)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(result.activeSessionCount, 0)
    }

    /// `EACCES` is the other denial errno macOS sandbox policies can set
    /// instead of `EPERM`. Same outcome: empty result, no crash.
    func testScanReturnsEmptyWhenProcListAllPidsDeniedEACCES() {
        let saved = LocalScanner.procListAllPidsImpl
        LocalScanner.resetDenialLogStateForTesting()
        defer {
            LocalScanner.procListAllPidsImpl = saved
            LocalScanner.resetDenialLogStateForTesting()
        }
        LocalScanner.procListAllPidsImpl = { _, _ in (-1, EACCES) }
        let result = scanner.scan()
        XCTAssertTrue(result.sessions.isEmpty)
    }

    /// When the kernel returns 0 pids (sandbox profile filtered visibility
    /// rather than denying outright), the scanner also returns empty cleanly.
    func testScanReturnsEmptyWhenNoVisiblePids() {
        let saved = LocalScanner.procListAllPidsImpl
        LocalScanner.resetDenialLogStateForTesting()
        defer {
            LocalScanner.procListAllPidsImpl = saved
            LocalScanner.resetDenialLogStateForTesting()
        }
        LocalScanner.procListAllPidsImpl = { _, _ in (0, 0) }
        let result = scanner.scan()
        XCTAssertTrue(result.sessions.isEmpty)

        // What the App Store sandbox's denial looks like: libproc gives a
        // failure as 0 pids.
        LocalScanner.procListAllPidsImpl = { _, _ in (0, EPERM) }
        XCTAssertTrue(scanner.scan().isEmpty)
    }
}

#endif
