#if os(macOS)
import Foundation
import Darwin
import os

/// Scans local processes to detect running AI coding tools.
///
/// This is **process-detection only** — it finds the running processes that are
/// a known AI tool.  It does NOT perform provider-native
/// collection (no real quota, remaining, tiers, or reset times).  All
/// `ProviderUsage` instances produced here have `quota=nil` and `remaining=nil`.
///
/// For real quota/tier data, the app relies on the backend/helper cloud path
/// (`APIClient.providers()` → `provider_summary` RPC).
///
/// A process list has no tokens and no cost either, so a provider row says only
/// how many sessions run, and a session's `total_usage` is how long it has run
/// (`SessionRecord.hasProcessHeuristicMetrics`). Until 1.66 both also followed
/// the CPU figure, and were priced at a flat rate per provider.
public final class LocalScanner: @unchecked Sendable {
    public static let shared = LocalScanner()

    /// Every session `scan()` returns has this prefix, its pid and its start in
    /// whole seconds as its id (`local-<pid>-<start>`; until 1.67 without the
    /// start). The account keeps an id's project, provider and start as they
    /// first came, so a pid that is given out again must not bring back an old
    /// id. The prefix is `SessionRecord.localScanIDPrefix`, which the
    /// iPhone and iPad need as well (they read these rows from the cloud), so
    /// it lives there; `SessionRecord.isProcessScanRow` is how the alert rule,
    /// the Sessions tab's tier and its hidden figures tell a scan row from
    /// another. Each of them used to test for `proc-`, the Companion CLI's
    /// prefix, which no row here carries: the long-running alert went on
    /// firing for every detected AI tool (Claude.app included) open five
    /// hours, and these rows read "Recent activity" with heuristic figures.
    static let sessionIDPrefix = SessionRecord.localScanIDPrefix

    private static let scanLogger = Logger(subsystem: "com.clipulse", category: "LocalScanner")

    // Patterns for process-based detection of running AI coding tools.
    // NOTE: This is process scanning only — it detects running processes, not
    // provider-native quota/usage data. All results have quota=nil, remaining=nil.
    //
    // They are matched against what a process itself is (`programNames`). Until
    // 1.67 it was the whole command line, so an editor, `grep claude` or a
    // server with "claude" in a path counted as a session.
    //
    // Order matters: more-specific patterns must come before less-specific ones
    // for the same keyword.
    private static let processPatterns: [(provider: String, pattern: String, confidence: String)] = [
        ("Codex", #"\bcodex\b"#, "high"),
        ("Codex", #"\bopenai\b"#, "medium"),
        ("Gemini", #"\bgemini\b"#, "high"),
        ("Claude", #"\bclaude\b"#, "high"),
        ("Cursor", #"\bcursor\b"#, "high"),
        ("OpenCode", #"\bopencode\b"#, "high"),
        ("Copilot", #"\bcopilot\b|\bgithub\.copilot\b"#, "high"),
        ("Ollama", #"\bollama\b"#, "high"),
        ("OpenRouter", #"\bopenrouter\b"#, "high"),
        ("Kilo", #"\bkilo\b|\bkilo[_-]?code\b"#, "high"),
        ("Warp", #"\bwarp\b"#, "medium"),
        ("Augment", #"\baugment\b"#, "medium"),
        ("JetBrains AI", #"\bjetbrains[\s-]?ai\b|\bjbai\b"#, "high"),
        // Kimi K2 is Moonshot's model, so a process that names it counts as
        // Kimi (this pattern also catches "kimik2" and "kimi_k2", which the
        // bare one misses). The "Kimi K2" provider, retired in 1.57
        // (`ProviderRoster`), was a relay's credit balance, not this, and a
        // session must not be labelled with a provider CLI Pulse no longer
        // shows.
        ("Kimi", #"\bkimi[\s_-]*k2\b"#, "high"),
        ("Kimi", #"\bkimi\b"#, "high"),
        ("Amp", #"\bamp\b"#, "low"),
        ("MiniMax", #"\bminimax\b"#, "high"),
        ("Alibaba", #"\balibaba\b|\bqwen\b|\btongyi\b"#, "high"),
        ("z.ai", #"\bz\.ai\b|\bzai\b"#, "high"),
        // Zhipu (智谱) GLM CLI. Provider string "GLM" == ProviderKind.glm
        // rawValue so it maps back via `ProviderKind(rawValue:)`. `\bglm\b` is
        // word-boundaried (won't match inside "chatglm", which its own branch
        // catches). Enables auto-detection of a running glm/zhipu CLI — the
        // GLM descriptor alone does NOT (cliNames is not read for detection).
        ("GLM", #"\bglm\b|\bzhipu\b|\bchatglm\b"#, "high"),
        // OWNER-BLOCKED (Issue 3): "zcode" — a Zhipu coding plan a user asked
        // about. Its runtime/process signature and quota API are unknown (not
        // present in CLI Pulse or CodexBar), so we do NOT guess a pattern. It
        // is likely a Claude-Code-compatible CLI launched with ANTHROPIC_BASE_URL
        // pointed at z.ai, in which case the `\bclaude\b` pattern above would
        // currently MIS-ATTRIBUTE it to Claude. Do not enable until the owner
        // confirms the launch command + usage endpoint:
        //   ("GLM", #"\bzcode\b"#, "high"),
        ("Antigravity", #"\bantigravity\b"#, "high"),
        ("Droid", #"\bdroid\b"#, "low"),
        ("Synthetic", #"\bsynthetic\b"#, "medium"),
        ("Kiro", #"\bkiro\b"#, "high"),
        ("Vertex AI", #"\bvertex[\s_-]?ai\b|\bgcloud\b.*\baiplatform\b"#, "high"),
        ("Perplexity", #"\bperplexity\b|\bpplx\b"#, "high"),
        ("Volcano Engine", #"\bvecli\b|\bvolcengine\b|\bdoubao\b|\bvolcano[\s_-]?engine\b|\bark\b.*\bvolc"#, "high"),
    ]

    private static let ignoredPatterns: [String] = [
        #"crashpad"#,
        #"--type=renderer"#,
        #"--type=gpu-process"#,
        #"--utility-sub-type"#,
        #"codex helper"#,
        #"electron framework"#,
        #"\.vscode-server"#,
        #"--ms-enable-electron"#,
        #"node_modules/\.bin"#,
        // The Claude desktop app installs a Chrome native-messaging host bridge
        // whose argv contains the literal "Claude" plus the Chrome extension id.
        // Our `\bclaude\b` provider regex would otherwise create a zombie
        // "Claude" session for the bridge — it's not a coding CLI.
        #"chrome-native-host"#,
        #"fcoeoabgfenejglbffodgkkbkcdhcgfn"#,
        #"com\.anthropic\.claude\.nativehost"#,
        #"Claude\.app/Contents/.*/nativehost"#,
        // Programs that carry a tool's name and are no session: MCP servers,
        // Codex's Computer Use, the brokers its editor plugins start, and an
        // editor's language server (`copilot-language-server`).
        #"\bmcp\b"#,
        #"codex computer use"#,
        #"app-server-(broker|launcher)"#,
        #"language[-_]server"#,
    ]

    private static let confidenceRank: [String: Int] = ["high": 3, "medium": 2, "low": 1]

    /// Pre-compiled regex patterns (compiled once, reused every scan)
    private static let compiledProcessPatterns: [(provider: String, regex: NSRegularExpression, confidence: String)] = {
        processPatterns.compactMap { entry in
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: .caseInsensitive) else { return nil }
            return (entry.provider, regex, entry.confidence)
        }
    }()

    private static let compiledIgnorePatterns: [NSRegularExpression] = {
        ignoredPatterns.compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }()

    private init() {}

    // MARK: - Testability hook for proc_listallpids

    /// Override only in unit tests. Receives the buffer + bufsize that
    /// `listProcesses()` was about to hand to `proc_listallpids`; returns
    /// `(number of pids, errno)` to feed back into the classification logic.
    /// Production callers always go through `defaultProcListAllPids`.
    nonisolated(unsafe) static var procListAllPidsImpl: (UnsafeMutablePointer<pid_t>?, Int32) -> (Int32, Int32) =
        LocalScanner.defaultProcListAllPids

    static func defaultProcListAllPids(
        _ buffer: UnsafeMutablePointer<pid_t>?,
        _ bufSize: Int32
    ) -> (Int32, Int32) {
        let pidCount = proc_listallpids(buffer, bufSize)
        return (pidCount, errno)
    }

    /// Override only in unit tests, which must not read the Keychain.
    nonisolated(unsafe) static var loadProjectHashSecret: () -> Data? = { try? UserSecret.loadOrCreate() }

    // MARK: - Sandbox denial logging (once per process)

    private static let denialLogLock = NSLock()
    nonisolated(unsafe) private static var loggedSandboxDenied = false
    nonisolated(unsafe) private static var loggedNoVisiblePids = false

    private static func logSandboxDeniedOnce(errno: Int32) {
        denialLogLock.lock()
        let already = loggedSandboxDenied
        loggedSandboxDenied = true
        denialLogLock.unlock()
        guard !already else { return }
        scanLogger.info("proc_listallpids denied by sandbox (errno=\(errno)); LocalScanner will return empty — Sessions tab falls back to CostUsageScanner.activeSessionCandidates")
    }

    private static func logNoVisiblePidsOnce() {
        denialLogLock.lock()
        let already = loggedNoVisiblePids
        loggedNoVisiblePids = true
        denialLogLock.unlock()
        guard !already else { return }
        scanLogger.info("proc_listallpids returned 0 pids; sandbox profile likely filters to caller-owned processes only — falling back to CostUsageScanner.activeSessionCandidates")
    }

    /// Test-only reset for the log-once flags so `LocalScannerTests` can
    /// re-exercise the sandbox-denied / no-visible-pids paths within a
    /// single test process.
    static func resetDenialLogStateForTesting() {
        denialLogLock.lock()
        loggedSandboxDenied = false
        loggedNoVisiblePids = false
        denialLogLock.unlock()
    }

    /// Scan running processes and return detected AI sessions + provider summary.
    public func scan() -> LocalScanResult {
        // One reading of the clock for the whole scan, in whole seconds as the
        // kernel dates a process's start, so that a session's `started_at` is
        // the same in every scan: an alert's id is made from it
        // (`AlertGenerator.alertSessionIDSuffix`).
        let scannedAt = Int(Date().timeIntervalSince1970)
        let found = Self.sessions(in: listProcesses(nowEpoch: scannedAt))
        var sessions: [SessionRecord] = []
        var sessionCPU: [String: Double] = [:]
        var providerSessions: [String: Int] = [:]
        let now = sharedISO8601Formatter.string(from: Date(timeIntervalSince1970: TimeInterval(scannedAt)))
        let hostName = ProcessInfo.processInfo.hostName

        // Load the per-device secret only when a detected session could use
        // it. Empty/denied process scans must not touch Keychain at all.
        let secret: Data? = found.isEmpty ? nil : Self.loadProjectHashSecret()

        for (root, members) in found {
            let names = Self.programNames(path: root.path, arguments: root.arguments)
            guard let (provider, confidence) = detectProvider(names.joined(separator: " ")) else { continue }
            let elapsed = max(1, root.age)
            let cpu = Self.cpu(of: members, root: root)
            let usage = max(500, Int(Double(elapsed) * 1.5))
            // Prefer the basename of the discovered project root when a repo
            // marker (.git/package.json/...) was found nearby — that's strictly
            // a better label than what `guessProject` can derive from argv
            // alone, especially for node-launched CLIs whose argv is full of
            // version dirs and runtime sidecars. Fall back to argv-based
            // inference when no marker is present.
            let command = ([root.path] + root.arguments).joined(separator: " ")
            let projectRoot: String? = guessProjectRoot(command)
            let project: String = projectRoot
                .map { ($0 as NSString).lastPathComponent }
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? guessProject(command)
            let projectHash: String? = {
                guard let secret, let root = projectRoot else { return nil }
                return UserSecret.projectHash(secret: secret, absolutePath: root)
            }()

            let session = SessionRecord(
                id: "\(Self.sessionIDPrefix)\(root.pid)-\(root.startedAt)",
                name: names.first { detectProvider($0) != nil }.map { String($0.prefix(30)) } ?? provider,
                provider: provider,
                project: project,
                device_name: hostName,
                started_at: sharedISO8601Formatter.string(from: Date(timeIntervalSince1970: TimeInterval(scannedAt - elapsed))),
                last_active_at: now,
                status: "Running",
                total_usage: usage,
                estimated_cost: 0,
                cost_status: "normal",
                requests: max(1, elapsed / 45),
                error_count: 0,
                collection_confidence: confidence,
                project_hash: projectHash
            )
            sessions.append(session)
            sessionCPU[session.id] = cpu

            providerSessions[provider, default: 0] += 1
        }

        let providers = providerSessions.map { (name, count) in
            ProviderUsage(
                provider: name,
                today_usage: 0,
                week_usage: 0,
                estimated_cost_today: 0,
                estimated_cost_week: 0,
                cost_status_today: "Unavailable",
                cost_status_week: "Unavailable",
                quota: nil,
                remaining: nil,
                status_text: CollectorStatusText.activeSessions(count),
                trend: [],
                recent_sessions: [],
                recent_errors: [],
                metadata: nil
            )
        }.sorted { $0.provider < $1.provider }

        let totalUsage = sessions.reduce(0) { $0 + $1.total_usage }

        Self.scanLogger.info("scan produced \(sessions.count) sessions across \(providers.count) providers")

        return LocalScanResult(
            sessions: sessions,
            providers: providers,
            totalUsage: totalUsage,
            activeSessionCount: sessions.count,
            sessionCPU: sessionCPU
        )
    }

    // MARK: - Process listing

    /// One of this user's processes, as the kernel describes it.
    struct ProcessRow {
        let pid: pid_t
        let ppid: pid_t
        /// The kernel's start of it, in whole seconds.
        let startedAt: Int
        /// Whether it has a controlling terminal.
        let hasTerminal: Bool
        let path: String
        let arguments: [String]
        /// `ageAndCPU`, at the time of the scan.
        let age: Int
        let cpu: Double
    }

    /// Lists running processes via libproc (in-process, no subprocess fork).
    ///
    /// Previous implementation forked /bin/ps, which returned zero rows when
    /// called from the MAS-sandboxed CLIPulseHelper LoginItem even though the
    /// main app's identical call worked. libproc avoids the subprocess hop
    /// entirely and works in unsandboxed dev builds.
    ///
    /// **Sandbox caveat**: in the App Store sandbox profile, `proc_listallpids`
    /// returns `0` with `errno = EPERM` (call denied): libproc gives every
    /// failure as 0 pids. That, and a negative count, give an empty list here;
    /// callers should fall back to `CostUsageScanner.activeSessionCandidates`
    /// for evidence of recently-active AI sessions.
    ///
    /// `proc_pidpath` only returns the executable path, not argv. Many AI CLIs
    /// (Claude Code, Codex CLI, Gemini CLI, …) run as
    /// `/usr/local/bin/node /path/to/tool.js` — the executable is `node`, so
    /// pattern-matching on the path alone misses them. We additionally read
    /// `KERN_PROCARGS2` via sysctl to get argv[0..n], for the name the program
    /// was started by and for its script (`programNames`).
    ///
    /// Only this user's processes: of another's the kernel gives no start, no
    /// parent and no arguments. `internal` so tests can read a row.
    func listProcesses(nowEpoch: Int) -> [ProcessRow] {
        var pidBuf = [pid_t](repeating: 0, count: 8192)
        let bufSize = Int32(pidBuf.count * MemoryLayout<pid_t>.size)
        let (pidCount, errnoCode) = Self.procListAllPidsImpl(&pidBuf, bufSize)
        if pidCount < 0 {
            // Log a denial once at info so the user-visible Console isn't
            // spammed every refresh tick (5–30 s cadence) with the same denial.
            if errnoCode == EPERM || errnoCode == EACCES {
                Self.logSandboxDeniedOnce(errno: errnoCode)
            } else {
                Self.scanLogger.error("proc_listallpids failed errno=\(errnoCode)")
            }
            return []
        }
        if pidCount == 0 {
            // What the App Store sandbox's denial looks like, and an empty pid
            // set. Treat as no-data, not error.
            Self.logNoVisiblePidsOnce()
            return []
        }
        // The call returns how many pids it wrote, newest process first. Until
        // 1.67 this took it for bytes and read the newest quarter of the list,
        // so a session went missing once enough programs had started after it.
        let count = min(Int(pidCount), pidBuf.count)
        var rows: [ProcessRow] = []
        rows.reserveCapacity(count)

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var argumentBuf = Self.argumentBuffer()
        for i in 0..<count {
            let pid = pidBuf[i]
            guard pid > 0 else { continue }

            var bsd = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let bsdRead = withUnsafeMutablePointer(to: &bsd) { ptr -> Int32 in
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, bsdSize)
            }
            guard bsdRead == bsdSize, bsd.pbi_uid == getuid() else { continue }

            pathBuf.withUnsafeMutableBufferPointer { _ = memset($0.baseAddress, 0, Int(MAXPATHLEN)) }
            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(MAXPATHLEN))
            guard pathLen > 0 else { continue }
            let path = String(cString: pathBuf)
            guard !path.isEmpty else { continue }

            var taskInfo = proc_taskinfo()
            let taskSize = Int32(MemoryLayout<proc_taskinfo>.stride)
            let taskRead = withUnsafeMutablePointer(to: &taskInfo) { ptr -> Int32 in
                proc_pidinfo(pid, PROC_PIDTASKINFO, 0, ptr, taskSize)
            }
            let startedAt = Int(bsd.pbi_start_tvsec)
            let (age, cpu) = Self.ageAndCPU(
                startedAt: startedAt, now: nowEpoch,
                cpuTime: taskRead == taskSize ? taskInfo.pti_total_user + taskInfo.pti_total_system : nil)

            rows.append(ProcessRow(
                pid: pid,
                ppid: pid_t(bitPattern: bsd.pbi_ppid),
                startedAt: startedAt,
                hasTerminal: bsd.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0,
                path: path,
                // None while the program is still starting: its path decides.
                arguments: Self.processArgs(pid: pid, buffer: &argumentBuf) ?? [],
                age: age,
                cpu: cpu
            ))
        }
        Self.scanLogger.info("libproc enumeration: \(count) pids, \(rows.count) rows")
        return rows
    }

    /// How long a process has run, in seconds, and its average CPU% over that
    /// time, matching ps's pcpu semantics (100% = one full core). Computed as
    /// (user+system cpu time) / wall elapsed. Per-core units; AlertGenerator
    /// normalizes by core count before threshold comparison.
    ///
    /// `startedAt` and `cpuTime` (Mach time units) are nil when the kernel did
    /// not give them. A process without a start (since 1.68 `listProcesses`
    /// leaves it out) counts as a minute old, but its CPU time is not divided by
    /// that minute. The figure without a start or a CPU time is 1%, which raises
    /// no alert.
    static func ageAndCPU(startedAt: Int?, now: Int, cpuTime: UInt64?) -> (etime: Int, pcpu: Double) {
        let etime = startedAt.map { max(0, now - $0) } ?? 60
        var pcpu = 1.0
        if startedAt != nil, let cpuTime, etime > 0 {
            let cpuNanos = nanoseconds(machTime: cpuTime)
            let elapsedNanos = Double(etime) * 1_000_000_000
            pcpu = min(max(cpuNanos / elapsedNanos * 100.0, 0), 10_000)
        }
        return (etime, pcpu)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// `proc_taskinfo` counts CPU time in Mach time units: nanoseconds on
    /// Intel, 125/3 ns each on Apple silicon. Until 1.66 they were read as
    /// nanoseconds on both, so on Apple silicon the CPU figure came out about
    /// 42 times too small.
    static func nanoseconds(
        machTime: UInt64, timebase: mach_timebase_info_data_t = LocalScanner.timebase
    ) -> Double {
        Double(machTime) * Double(timebase.numer) / Double(timebase.denom)
    }

    /// Read `argv` of a running process via sysctl(KERN_PROCARGS2).
    ///
    /// Layout of the returned buffer on Darwin (see `ps` source):
    ///
    ///   [ int32 argc ]
    ///   [ exec_path \0 ]
    ///   [ padding \0* aligned to next non-null byte ]
    ///   [ argv[0] \0 ] [ argv[1] \0 ] ... [ argv[argc-1] \0 ]
    ///   [ envp[0] \0 ] ...
    ///
    /// We return `argv[0..argc-1]`. Returns nil on sysctl failure (which
    /// happens for processes owned by other users — expected in sandbox).
    nonisolated static func processArgs(pid: pid_t) -> [String]? {
        var buffer = argumentBuffer()
        return processArgs(pid: pid, buffer: &buffer)
    }

    /// A buffer for the longest argument list the kernel allows (1 MB), empty
    /// when it does not say. One serves a whole scan.
    private nonisolated static func argumentBuffer() -> [CChar] {
        var argMax: Int32 = 0
        var argMaxSize = MemoryLayout<Int32>.size
        var argMaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        if sysctl(&argMaxMib, 2, &argMax, &argMaxSize, nil, 0) != 0 || argMax <= 0 {
            return []
        }
        return [CChar](repeating: 0, count: Int(argMax))
    }

    private nonisolated static func processArgs(pid: pid_t, buffer: inout [CChar]) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        let result = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return sysctl(&mib, 3, UnsafeMutableRawPointer(base), &size, nil, 0)
        }
        if result != 0 || size < MemoryLayout<Int32>.size {
            return nil
        }

        // First 4 bytes are argc (little-endian on Darwin).
        var argc: Int32 = 0
        withUnsafeMutableBytes(of: &argc) { argcBytes in
            buffer.withUnsafeBytes { bufBytes in
                argcBytes.copyMemory(from: UnsafeRawBufferPointer(rebasing: bufBytes.prefix(4)))
            }
        }
        guard argc > 0 else { return [] }

        // Walk past exec_path + padding, then collect `argc` strings.
        var cursor = MemoryLayout<Int32>.size

        // Skip the exec_path C-string.
        while cursor < size, buffer[cursor] != 0 {
            cursor += 1
        }
        // Skip trailing NULs between exec_path and argv[0].
        while cursor < size, buffer[cursor] == 0 {
            cursor += 1
        }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard cursor < size else { break }
            let start = cursor
            while cursor < size, buffer[cursor] != 0 {
                cursor += 1
            }
            let byteCount = cursor - start
            if byteCount > 0 {
                let bytes: [UInt8] = buffer[start..<cursor].map { UInt8(bitPattern: $0) }
                if let str = String(bytes: bytes, encoding: .utf8) {
                    args.append(str)
                } else {
                    args.append("")
                }
            } else {
                args.append("")
            }
            // Skip the terminating NUL.
            if cursor < size, buffer[cursor] == 0 {
                cursor += 1
            }
        }
        return args
    }

    // MARK: - What a process is

    private static let interpreterRegex = try? NSRegularExpression(
        pattern: #"^(node|bun|deno|ruby|python[\d.]*)$"#, options: .caseInsensitive)

    private static func fileName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// Where an interpreter's script stands in its arguments: the first that is
    /// no option. Nil for any other program, and for code given on the command
    /// line.
    private static func scriptIndex(path: String, arguments: [String]) -> Int? {
        let program = fileName(path)
        guard interpreterRegex?.firstMatch(
            in: program, range: NSRange(program.startIndex..., in: program)) != nil else { return nil }
        for (index, argument) in arguments.enumerated().dropFirst() where !argument.isEmpty {
            if ["-c", "-e", "--eval", "-p"].contains(argument) { return nil }
            if !argument.hasPrefix("-") { return index }
        }
        return nil
    }

    /// The package a script under `node_modules` belongs to (`@openai/codex`),
    /// or the command (`.bin/codex`).
    private static func packageName(ofScript script: String) -> String? {
        guard let modules = script.range(of: "/node_modules/", options: .backwards) else { return nil }
        let parts = script[modules.upperBound...].split(separator: "/").map(String.init)
        if parts.first == ".bin" { return parts.dropFirst().first }
        return parts.prefix(parts.first?.hasPrefix("@") == true ? 2 : 1).joined(separator: "/")
    }

    /// What a process itself is, not what its command line mentions: its
    /// program's file name, the name it was started by, and for an interpreter
    /// its script's.
    static func programNames(path: String, arguments: [String]) -> [String] {
        var names = [fileName(path)]
        if let startedAs = arguments.first { names.append(fileName(startedAs)) }
        var files = [path]
        if let index = scriptIndex(path: path, arguments: arguments) {
            let script = arguments[index]
            names.append(packageName(ofScript: script) ?? fileName(script))
            files.append(script)
        }
        // `claude/versions/2.1.0` is a program, `cursor-agent/versions/1/node`
        // runs one: the folder has the tool's name.
        for file in files {
            guard let versions = file.range(of: "/versions/", options: .backwards) else { continue }
            names.append(fileName(String(file[..<versions.lowerBound])))
        }
        // Ollama runs a loaded model in a program of llama.cpp's.
        if names[0] == "llama-server", ([path] + arguments).contains(where: { $0.lowercased().contains("ollama") }) {
            names.append("ollama")
        }
        var seen: Set<String> = []
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// First arguments that make a tool's own program something else than a
    /// session: Claude Code's bridge to Chrome, its background service
    /// (whose `--bg-…` helpers are left out too), and an MCP server.
    private static let noSessionArguments: Set<String> = ["--chrome-native-host", "daemon", "mcp", "mcp-server"]

    /// Whether a process is an AI tool at work. A desktop app that is only open
    /// is none, and neither are its parts; its own command-line tool is one, in
    /// a terminal, and so is a model Ollama's app has loaded.
    static func isToolProcess(_ row: ProcessRow, home: String = NSHomeDirectory()) -> Bool {
        if row.arguments.contains(where: {
            // A child of an Electron app, or a check CLI Pulse itself makes.
            $0.hasPrefix("--type=") || $0 == ClaudeCLIPTYStrategy.ownCheckSettings
        }) { return false }

        let program = fileName(row.path)
        let script = scriptIndex(path: row.path, arguments: row.arguments) ?? 0
        let first = row.arguments.dropFirst(script + 1).first ?? ""
        if noSessionArguments.contains(first) || first.hasPrefix("--bg-") { return false }

        let isInApp = row.path.contains(".app/Contents/")
            && (row.path.hasPrefix("/Applications/") || row.path.hasPrefix(home + "/Applications/"))
        let isLoadedModel = program == "llama-server" || (program == "ollama" && first == "runner")
        if isInApp, !row.hasTerminal, !isLoadedModel { return false }

        let names = programNames(path: row.path, arguments: row.arguments).joined(separator: " ")
        return shared.detectProvider(names) != nil && !shared.shouldIgnore(names)
    }

    // MARK: - Sessions

    /// At most this many sessions of one Mac. Every device reads the account's
    /// 50 newest rows, of all its Macs together.
    static let maximumSessions = 40

    /// The sessions in a process list: each tool process with no tool process
    /// above it, and the ones below it, which are part of it. The topmost lives
    /// as long as its session, so the session keeps its id in every scan. The
    /// oldest first, and the oldest kept, so that a new one moves no other.
    static func sessions(in rows: [ProcessRow]) -> [(root: ProcessRow, members: [ProcessRow])] {
        let byPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let tools = byPID.values.filter { isToolProcess($0) }
        let toolPIDs = Set(tools.map(\.pid))
        var members: [pid_t: [ProcessRow]] = [:]
        for tool in tools {
            var root = tool
            var process = tool
            // Through shells, `node`, `tmux` and the like. A parent younger than
            // its child is another program that was given the parent's pid.
            for _ in 0..<64 {
                guard let parent = byPID[process.ppid], parent.startedAt <= process.startedAt else { break }
                process = parent
                if toolPIDs.contains(parent.pid) { root = parent }
            }
            members[root.pid, default: []].append(tool)
        }
        let sessions = members.compactMap { pid, members in byPID[pid].map { (root: $0, members: members) } }
        return Array(sessions
            .sorted { ($0.root.startedAt, $0.root.pid) < ($1.root.startedAt, $1.root.pid) }
            .prefix(maximumSessions))
    }

    /// A session's CPU figure: the sum of its processes', as the alert says how
    /// much of the Mac the session uses. One younger than the alert's minute is
    /// left out, since its average is that of its start.
    static func cpu(of members: [ProcessRow], root: ProcessRow) -> Double {
        let settled = members.filter { TimeInterval($0.age) >= AlertGenerator.sessionCPUMinimumAge }
        guard !settled.isEmpty else { return root.cpu }
        let wholeMac = Double(max(ProcessInfo.processInfo.processorCount, 1) * 100)
        return min(settled.reduce(0) { $0 + $1.cpu }, wholeMac)
    }

    // MARK: - Detection

    /// Detect provider from a command string. Returns (providerName, confidence) or nil.
    /// Exposed as internal for testing.
    func detectProvider(_ command: String) -> (String, String)? {
        let lower = command.lowercased()
        var best: (String, String)? = nil
        var bestRank = 0
        let range = NSRange(lower.startIndex..., in: lower)
        for entry in Self.compiledProcessPatterns
        where entry.regex.firstMatch(in: lower, range: range) != nil {
            let rank = Self.confidenceRank[entry.confidence] ?? 0
            if rank > bestRank {
                best = (entry.provider, entry.confidence)
                bestRank = rank
            }
        }
        return best
    }

    /// Exposed at `internal` so `@testable` can exercise the ignore list
    /// without spinning a real process scan. Not part of the public API.
    func shouldIgnore(_ command: String) -> Bool {
        let lower = command.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        for regex in Self.compiledIgnorePatterns
        where regex.firstMatch(in: lower, range: range) != nil {
            return true
        }
        return false
    }

    /// Pure version strings like `1.0.1`, `v2.3.4-beta` — never useful as a
    /// project label. Caches the regex object across scans.
    private static let versionDirRegex = try? NSRegularExpression(
        pattern: #"^v?\d+(\.\d+)+[a-z0-9\-]*$"#,
        options: .caseInsensitive
    )

    /// Sidecar/runtime files we never want as a project label.
    private static let sidecarSuffixes: [String] = [
        ".pid", ".sock", ".lock", ".log", ".tmp", ".cache", ".db", ".sqlite",
        ".json", ".yaml", ".yml", ".toml", ".plist",
        ".mjs", ".cjs", ".js", ".ts", ".py", ".rb", ".go", ".rs", ".sh",
        ".env", ".pem", ".key", ".crt", ".p12", ".keychain",
    ]

    /// Reserved infrastructure / build / framework directory names. A user repo
    /// is unlikely to be one of these, so they make a poor project label.
    private static let reservedNames: Set<String> = [
        "bin", "sbin", "lib", "libexec", "share", "etc", "var", "tmp",
        "Contents", "Resources", "MacOS", "Frameworks", "PlugIns", "Helpers",
        "node_modules", "dist", "build", "out", "target",
        ".git", ".claude", ".codex", ".cache", ".config", ".local", ".npm",
        "scripts",
    ]

    /// Walk argv right-to-left and return the first basename that survives a
    /// strict allow rule. Walks up the path components inside each argv token
    /// until the user-root anchor (`/Users` / `/home`) is reached, then moves
    /// to the next argv token. Used only as a fallback when `guessProjectRoot`
    /// did not find a repo marker — a marker-derived basename always wins.
    /// `internal` so unit tests can drive it directly.
    func guessProject(_ command: String) -> String {
        let parts = command.split(separator: " ").map(String.init)

        for part in parts.reversed() {
            guard part.contains("/"),
                  !part.hasPrefix("-"),
                  !part.hasPrefix("/usr"),
                  !part.hasPrefix("/bin"),
                  !part.hasPrefix("/opt") else { continue }

            // Path entirely inside an .app bundle is a dead end — system or
            // third-party app internals are never a useful project label.
            // Skip the whole argv token and try the next one.
            if part.range(of: #"\.app(/|$)"#, options: .regularExpression) != nil { continue }

            let pathComponents = part.split(separator: "/").map(String.init)
            // Walk leaf → root, stopping at the user-root anchors so we don't
            // ever emit `/Users` or `/home` as a label. Returns the first
            // segment that satisfies `isAcceptableProjectName`.
            for component in pathComponents.reversed() {
                if component.isEmpty { continue }
                if component == "Users" || component == "home" { break }
                if isAcceptableProjectName(component) {
                    return component
                }
            }
        }
        return SessionRecord.scanRowUnknownProject
    }

    /// Allow rule for a project label. Returns true only when the name is
    /// plausibly a human-chosen project directory.
    private func isAcceptableProjectName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }

        // Hidden dotfiles / dot-dirs that aren't repo names.
        if name.hasPrefix(".") { return false }

        // Existing secret/token/key filter — keep it.
        let lower = name.lowercased()
        if lower.contains("token") || lower.contains("secret") || lower.contains("key") {
            return false
        }

        // Pure version strings.
        if let regex = Self.versionDirRegex {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            if regex.firstMatch(in: name, options: [], range: range) != nil {
                return false
            }
        }

        // Sidecar / runtime / source-file extensions.
        for suffix in Self.sidecarSuffixes where lower.hasSuffix(suffix) {
            return false
        }

        // Reserved infrastructure / build / framework names. The reservedNames
        // set is small; the cost of an isolated false-negative for a user repo
        // literally called e.g. "scripts" is mitigated by `guessProjectRoot`
        // taking precedence whenever a `.git` marker is present nearby.
        if Self.reservedNames.contains(name) { return false }

        return true
    }

    /// Best-effort absolute project root path inferred from command's path arguments.
    /// Used only to compute project_hash (HMAC) before discarding — never transmitted.
    /// Walks up looking for a marker file; returns nil if no project structure is found.
    private static let projectMarkers = [".git", "package.json", "Cargo.toml", "pyproject.toml", "go.mod", "pom.xml", "Gemfile"]
    /// `internal` so the repo-marker test can assert the basename it returns.
    func guessProjectRoot(_ command: String) -> String? {
        let parts = command.split(separator: " ").map(String.init)
        let fm = FileManager.default
        for part in parts {
            // Look for absolute paths under common user roots
            guard part.hasPrefix("/Users/") || part.hasPrefix("/home/") || part.hasPrefix("/opt/") || part.hasPrefix("/var/") else { continue }
            var dir = (part as NSString).standardizingPath
            // Walk up looking for a project marker
            while dir.count > 1 && dir != "/" && dir != "/Users" && dir != "/home" {
                for marker in Self.projectMarkers {
                    let markerPath = (dir as NSString).appendingPathComponent(marker)
                    if fm.fileExists(atPath: markerPath) {
                        return dir
                    }
                }
                let parent = (dir as NSString).deletingLastPathComponent
                if parent == dir { break }
                dir = parent
            }
        }
        return nil
    }
}

public struct LocalScanResult: Sendable {
    public let sessions: [SessionRecord]
    public let providers: [ProviderUsage]
    public let totalUsage: Int
    public let activeSessionCount: Int
    /// Per-session average CPU% over the process's lifetime (per-core units,
    /// 100% = one full core). Keyed by `SessionRecord.id`. Consumed by
    /// `AlertGenerator.generate` where it is normalized against core count.
    public let sessionCPU: [String: Double]

    public init(
        sessions: [SessionRecord],
        providers: [ProviderUsage],
        totalUsage: Int,
        activeSessionCount: Int,
        sessionCPU: [String: Double] = [:]
    ) {
        self.sessions = sessions
        self.providers = providers
        self.totalUsage = totalUsage
        self.activeSessionCount = activeSessionCount
        self.sessionCPU = sessionCPU
    }

    public var isEmpty: Bool { sessions.isEmpty }
}
#endif
