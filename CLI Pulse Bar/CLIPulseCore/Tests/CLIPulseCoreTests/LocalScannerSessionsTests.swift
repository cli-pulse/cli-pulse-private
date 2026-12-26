import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.68: which processes of a list are sessions. Every process here is made
/// up; `LocalScannerTests` scans real ones.
final class LocalScannerSessionsTests: XCTestCase {
    private typealias Row = LocalScanner.ProcessRow

    private static let claudeCode =
        "/Users/tester/Library/Application Support/Claude/claude-code/2.1.0/claude.app/Contents/MacOS/claude"
    private static let node = "/opt/homebrew/bin/node"
    private static let codexScript = "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js"
    private static let codexNative =
        "/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/codex/codex"

    /// A process started as its path, a second after the one with the pid
    /// before it unless `start` says otherwise.
    private func row(
        _ pid: pid_t, under parent: pid_t = 1, _ path: String, _ arguments: [String] = [], as name: String? = nil,
        start: Int? = nil, terminal: Bool = false, age: Int = 3_600, cpu: Double = 0
    ) -> Row {
        Row(pid: pid, ppid: parent, startedAt: start ?? 1_000 + Int(pid), hasTerminal: terminal,
            path: path, arguments: [name ?? path] + arguments, age: age, cpu: cpu)
    }

    private func roots(_ rows: [Row]) -> [pid_t] {
        LocalScanner.sessions(in: rows).map(\.root.pid)
    }

    private func names(_ path: String, _ arguments: [String]) -> [String] {
        LocalScanner.programNames(path: path, arguments: arguments)
    }

    // MARK: - One session for each topmost tool process

    func testAToolsServersBelongToItsSession() {
        let servers = (20..<26).map { row($0, under: 12, Self.node, ["/Users/tester/tools/server-\($0)/index.js"]) }
        let named = row(30, under: 12, Self.node, ["/x/node_modules/claude-mcp-server/index.js"])
        let rows = [row(10, "/Applications/Terminal.app/Contents/MacOS/Terminal"), row(11, under: 10, "/bin/zsh", as: "-zsh"),
                    row(12, under: 11, "/Users/tester/.local/bin/claude", as: "claude", terminal: true)] + servers + [named]
        XCTAssertEqual(roots(rows), [12])
        XCTAssertEqual(LocalScanner.sessions(in: rows).map { $0.members.map(\.pid) }, [[12]])
    }

    /// Codex from npm: a `node` that starts the native program, here through a
    /// shell, so the direct parent alone would not find it.
    func testAWrapperAndItsProgramAreOneSession() {
        let direct = [row(20, Self.node, [Self.codexScript], as: "node"), row(21, under: 20, Self.codexNative)]
        XCTAssertEqual(roots(direct), [20])
        let throughAShell = [row(20, Self.node, [Self.codexScript], as: "node"), row(21, under: 20, "/bin/zsh"),
                             row(22, under: 21, Self.codexNative)]
        XCTAssertEqual(roots(throughAShell), [20])
        XCTAssertEqual(LocalScanner.sessions(in: throughAShell).map { Set($0.members.map(\.pid)) }, [[20, 22]])
        // The wrapper is gone: the program goes on as the session.
        XCTAssertEqual(roots([row(21, under: 1, Self.codexNative)]), [21])
    }

    func testTwoPanesAreTwoSessions() {
        let rows = [row(5, "/opt/homebrew/bin/tmux", ["new", "-s", "claude"], as: "tmux"),
                    row(6, under: 5, "/bin/zsh"), row(7, under: 5, "/bin/zsh"),
                    row(8, under: 6, "/Users/tester/.local/bin/claude", terminal: true),
                    row(9, under: 7, "/Users/tester/.local/bin/claude", terminal: true)]
        XCTAssertEqual(roots(rows), [8, 9])
    }

    func testAnOpenAppIsNoSessionAndItsSessionsAre() {
        let app = [row(10, "/Applications/Claude.app/Contents/MacOS/Claude"),
                   row(11, under: 10, "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
                       ["--type=gpu-process"]),
                   row(12, under: 10, "/Applications/Claude.app/Contents/Helpers/disclaimer")]
        XCTAssertEqual(roots(app), [])
        let working = app + [row(20, under: 12, Self.claudeCode), row(21, under: 12, Self.claudeCode)]
        XCTAssertEqual(roots(working), [20, 21])
        // An editor's terminal, and a server one of its extensions starts.
        let editor = row(30, "/Applications/Cursor.app/Contents/MacOS/Cursor")
        XCTAssertEqual(roots([editor, row(31, under: 30, "/bin/zsh"),
                              row(32, under: 31, "/Users/tester/.local/bin/claude", terminal: true)]), [32])
        XCTAssertEqual(roots([editor, row(33, under: 30, "/Users/tester/.vscode/extensions/openai.chatgpt/bin/codex",
                                          ["app-server"])]), [33])
    }

    func testACodexRunUnderClaudeIsClaudesSession() {
        let rows = [row(40, "/Users/tester/.local/bin/claude"), row(41, under: 40, "/bin/zsh"),
                    row(42, under: 41, Self.codexNative, ["exec", "x"])]
        XCTAssertEqual(roots(rows), [40])
    }

    func testClaudeCodesBackgroundServiceIsNoSessionAndItsSessionsAre() {
        let claude = "/Users/tester/.local/bin/claude"
        let service = [row(50, claude, ["daemon", "run"]),
                       row(51, under: 50, claude, ["--bg-pty-host", "/tmp/a.sock", "--", claude]),
                       row(52, under: 50, claude, ["--bg-spare"])]
        XCTAssertEqual(roots(service), [], "the idle service counts as a session")
        let working = service + [row(53, under: 51, claude), row(54, under: 50, claude, ["--bg-pty-host", "/tmp/b.sock"]),
                                 row(55, under: 54, claude, ["--resume"])]
        XCTAssertEqual(roots(working), [53, 55])
    }

    /// The ids and their order must be the same in every scan, whatever order
    /// the kernel lists the processes in.
    func testTheSessionsDoNotDependOnTheListsOrder() {
        let rows = [row(10, Self.node, [Self.codexScript]), row(11, under: 10, Self.codexNative),
                    row(12, "/Users/tester/.local/bin/claude", start: 1_005), row(9, "/opt/homebrew/bin/gemini", start: 1_005),
                    row(14, under: 12, "/bin/zsh"), row(15, under: 14, Self.codexNative)]
        XCTAssertEqual(roots(rows), [9, 12, 10], "the oldest first, then the lower pid")
        XCTAssertEqual(roots(rows.reversed()), [9, 12, 10])
        for _ in 0..<20 { XCTAssertEqual(roots(rows.shuffled()), [9, 12, 10]) }
    }

    /// A parent younger than its child is another program, given the pid of the
    /// parent that ended.
    func testAReusedPidIsNoParentAndACycleEnds() {
        let claude = "/Users/tester/.local/bin/claude"
        XCTAssertEqual(roots([row(60, claude, start: 2_000), row(61, under: 60, claude, start: 1_000)]), [61, 60])
        XCTAssertEqual(roots([row(60, claude, start: 1_000), row(61, under: 60, claude, start: 1_000)]), [60],
                       "control: a parent started in the same second is one")
        XCTAssertEqual(Set(roots([row(70, under: 71, claude, start: 1), row(71, under: 70, "/bin/zsh", start: 1)])), [70])
    }

    func testTheOldestFortyAreKeptAndANewOneMovesNone() {
        let claude = "/Users/tester/.local/bin/claude"
        let rows = (100..<145).map { row(pid_t($0), claude) }
        XCTAssertEqual(roots(rows), Array(100..<140))
        XCTAssertEqual(roots([row(99, claude, start: 9_000)] + rows), Array(100..<140))
    }

    // MARK: - What a process is

    func testAProcessIsNamedByItsProgramItsStartAndItsScript() {
        XCTAssertEqual(names(Self.claudeCode, ["claude", "--resume", "codex"]), ["claude"])
        XCTAssertEqual(names("/bin/cat", ["/tmp/claude", "codex"]), ["cat", "claude"])
        XCTAssertEqual(names(Self.node, ["node", "--no-warnings", Self.codexScript, "exec"]), ["node", "@openai/codex"])
        XCTAssertEqual(names(Self.node, ["node", "/w/node_modules/.bin/codex"]), ["node", "codex"])
        XCTAssertEqual(names(Self.node, ["node", "/w/node_modules/opencode-ai/bin/run.js"]), ["node", "opencode-ai"])
        XCTAssertEqual(names("/usr/bin/python3", ["python3", "-c", "import claude"]), ["python3"])
        XCTAssertEqual(names(Self.node, ["node", "-e", "x", "/w/claude"]), ["node"])
        XCTAssertEqual(names("/Users/tester/My Tools/kimi", ["kimi"]), ["kimi"], "a space in the path")
        XCTAssertEqual(names("/bin/zsh", ["-zsh"]), ["zsh", "-zsh"])
        XCTAssertEqual(names("/bin/zsh", []), ["zsh"])
        // A program that renamed itself leaves its other arguments empty.
        XCTAssertEqual(names(Self.node, ["claude", "", ""]), ["node", "claude"])
        // Homebrew's and python.org's Python.
        XCTAssertEqual(names("/opt/homebrew/Frameworks/Python.app/Contents/MacOS/Python", ["python3", "/opt/homebrew/bin/kimi"]),
                       ["Python", "python3", "kimi"])
    }

    func testAVersionsFolderNamesItsProgram() {
        XCTAssertEqual(names("/Users/tester/.local/share/claude/versions/2.1.0", ["/Users/tester/.local/bin/claude"]),
                       ["2.1.0", "claude"])
        XCTAssertEqual(names("/Users/tester/.local/share/claude/versions/2.1.0", []), ["2.1.0", "claude"])
        let cursor = names("/Users/tester/.local/share/cursor-agent/versions/1/node",
                           ["agent", "/Users/tester/.local/share/cursor-agent/versions/1/index.js"])
        XCTAssertEqual(cursor, ["node", "agent", "index.js", "cursor-agent"])
        XCTAssertEqual(LocalScanner.shared.detectProvider(cursor.joined(separator: " "))?.0, "Cursor")
        XCTAssertEqual(names("/Users/tester/.nvm/versions/node/v20.1.0/bin/codex", ["codex"]), ["codex", ".nvm"],
                       "in addition to the program's own name, not instead")
    }

    // MARK: - What is a tool process

    private func isTool(_ path: String, _ arguments: [String] = [], as name: String? = nil, terminal: Bool = false) -> Bool {
        LocalScanner.isToolProcess(row(80, path, arguments, as: name, terminal: terminal), home: "/Users/tester")
    }

    func testAnAppsProcessCountsOnlyInATerminal() {
        for app in ["/Applications/Codex.app/Contents/Resources/codex",
                    "/Users/tester/Applications/Codex.app/Contents/Resources/codex"] {
            XCTAssertFalse(isTool(app, ["app-server"]), app)
            XCTAssertTrue(isTool(app, terminal: true), app)
        }
        XCTAssertTrue(isTool(Self.claudeCode), "Claude Code of the Claude app is in no Applications folder")
        XCTAssertFalse(isTool("/opt/Electron/claude", ["--type=renderer"], terminal: true))
        XCTAssertTrue(isTool("/opt/Electron/claude", terminal: true), "control: the same without --type=")
    }

    func testPartsOfAToolAreNoSession() {
        let claude = "/Users/tester/.local/bin/claude"
        for arguments in [["--chrome-native-host"], ["daemon", "run"], ["mcp", "serve"], ["--bg-spare"]] {
            XCTAssertFalse(isTool(claude, arguments), "claude \(arguments)")
        }
        XCTAssertFalse(isTool(Self.codexNative, ["mcp-server"]))
        XCTAssertFalse(isTool(Self.node, [Self.codexScript, "mcp-server"], as: "node"), "after the script")
        XCTAssertTrue(isTool(Self.node, [Self.codexScript, "exec"], as: "node"))
        XCTAssertTrue(isTool(claude, ["-p", "mcp"]), "only the first argument decides")
        for program in ["/x/copilot-language-server", "/x/claude-mcp-server", "/x/Codex Computer Use",
                        "/x/codex-app-server-broker"] {
            XCTAssertFalse(isTool(program), program)
        }
        // The Claude app's bridge to Chrome, which names Claude in its path.
        XCTAssertFalse(isTool("/Applications/Claude.app/Contents/Helpers/chrome-native-host", ["chrome-extension://abc/"]))
        XCTAssertFalse(isTool(Self.node, ["/opt/homebrew/lib/com.anthropic.claude.nativehost/host.js"], as: "node"))
        XCTAssertFalse(isTool("/opt/homebrew/bin/com.anthropic.claude.nativehost"))
        XCTAssertFalse(isTool("/usr/bin/grep", ["claude"]))
        XCTAssertFalse(isTool("/usr/bin/vim", ["/Users/tester/claude/notes.md"]))
    }

    /// CLI Pulse's own `claude` is told apart by the settings it passes, so all
    /// three programs that start one must pass the same.
    func testCLIPulsesOwnChecksAreNoSession() throws {
        let claude = "/Users/tester/.local/bin/claude"
        XCTAssertFalse(isTool(claude, ClaudeCLIPTYStrategy.probeLaunchArguments + ["/usage"]))
        #if DEVID_BUILD
        XCTAssertFalse(isTool(claude, ClaudeSignInRenewalProcess.launchArguments))
        #endif
        XCTAssertTrue(isTool(claude, ["--safe-mode", "--settings", "{}"]), "control: a person's own settings")
        let helper = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("helper/system_collector.py")
        XCTAssertTrue(try String(contentsOf: helper, encoding: .utf8)
            .contains("\"--settings\", '\(ClaudeCLIPTYStrategy.ownCheckSettings)',"),
                      "the Companion CLI's check passes other settings; the scan counts it as a session")
    }

    // MARK: - Ollama

    func testOllamaCountsWhileAModelIsLoaded() {
        let app = row(90, "/Applications/Ollama.app/Contents/MacOS/Ollama")
        let serve = row(91, under: 90, "/Applications/Ollama.app/Contents/Resources/ollama", ["serve"])
        XCTAssertEqual(roots([app, serve]), [], "the open app")
        let model = row(92, under: 91, "/Applications/Ollama.app/Contents/Resources/llama-server", ["--port", "1"])
        XCTAssertEqual(roots([app, serve, model]), [92])
        let older = row(93, under: 91, "/Applications/Ollama.app/Contents/Resources/ollama", ["runner", "--port", "1"])
        XCTAssertEqual(roots([app, serve, older]), [93])
        XCTAssertEqual(roots([row(94, "/opt/homebrew/bin/llama-server", ["-m", "/Users/tester/models/a.gguf"])]), [],
                       "somebody else's llama.cpp")
        XCTAssertEqual(roots([row(95, "/Applications/Other.app/Contents/MacOS/llama-server")]), [])
        XCTAssertEqual(names(model.path, model.arguments).last, "ollama")
    }

    /// `ollama launch claude`, or Claude Code picked from the menu of `ollama`.
    func testAToolOllamaStartsIsTheSession() {
        for arguments in [["launch", "claude"], []] {
            let rows = [row(96, "/opt/homebrew/bin/ollama", arguments, terminal: true),
                        row(97, under: 96, "/Users/tester/.local/bin/claude", terminal: true)]
            XCTAssertEqual(roots(rows), [97], "ollama \(arguments)")
        }
        XCTAssertEqual(roots([row(98, "/opt/homebrew/bin/ollama", ["run", "launch"], terminal: true)]), [98],
                       "control: a chat with a model")
        // A tool no pattern knows, here run with a model that has a known name.
        XCTAssertEqual(roots([
            row(99, "/opt/homebrew/bin/ollama", ["launch", "pi", "--model", "kimi-k2.5:cloud"], terminal: true),
            row(100, under: 99, "/opt/homebrew/bin/node", ["/opt/homebrew/lib/node_modules/@mariozechner/pi-coding-agent/dist/cli.js"], terminal: true),
        ]), [99])
    }

    // MARK: - A session's CPU

    /// The alerts the sessions of `rows` raise, by the root's pid.
    private func alerts(_ rows: [Row]) -> [String] {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var cpu: [String: Double] = [:]
        let sessions = LocalScanner.sessions(in: rows).map { root, members -> SessionRecord in
            cpu["local-\(root.pid)"] = LocalScanner.cpu(of: members, root: root)
            return SessionRecord(
                id: "local-\(root.pid)", name: "claude", provider: "Claude", project: "demo", device_name: "mac",
                started_at: sharedISO8601Formatter.string(from: now.addingTimeInterval(-TimeInterval(root.age))),
                last_active_at: "", status: "Running", total_usage: 500, estimated_cost: 0,
                cost_status: "normal", requests: 1, error_count: 0)
        }
        return AlertGenerator.generate(
            device: DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40),
            sessions: sessions, sessionCPU: cpu, now: now
        ).compactMap { $0["related_session_id"] as? String }
    }

    func testASessionsCPUIsTheSumOfItsProcesses() throws {
        let mac = Double(ProcessInfo.processInfo.processorCount * 100)
        let claude = "/Users/tester/.local/bin/claude"
        XCTAssertEqual(alerts([row(10, claude, cpu: mac * 0.25), row(11, under: 10, Self.codexNative, cpu: mac * 0.25)]),
                       ["local-10"], "two at a quarter of the Mac each are over the alert's 40%")
        XCTAssertEqual(alerts([row(10, claude, cpu: mac * 0.25), row(11, under: 10, "/usr/bin/clang", cpu: mac * 0.25)]), [],
                       "a compiler is no tool process")
        XCTAssertEqual(alerts([row(10, claude, cpu: mac * 0.25)]), [])
        XCTAssertEqual(alerts([row(10, claude, cpu: mac * 0.25), row(11, under: 10, Self.codexNative, age: 10, cpu: mac * 0.9)]),
                       [], "a process in its first minute is judged by its start")
        XCTAssertEqual(alerts([row(10, "/opt/homebrew/bin/ollama", ["serve"], cpu: mac * 0.01),
                               row(11, under: 10, "/opt/homebrew/bin/llama-server", ["-m", "/Users/tester/.ollama/models/a"],
                                   cpu: mac * 0.45)]), ["local-10"], "the model's CPU is Ollama's")

        let busy = [row(10, claude, cpu: mac * 0.8), row(11, under: 10, claude, cpu: mac * 0.8)]
        XCTAssertEqual(LocalScanner.cpu(of: busy, root: busy[0]), mac, "more than the whole Mac")
        let young = row(12, claude, age: 5, cpu: 30)
        XCTAssertEqual(LocalScanner.cpu(of: [young], root: young), 30)
    }
}

#endif
