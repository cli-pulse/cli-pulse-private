#if os(macOS)
import Darwin
import Foundation
import os

private let logger = Logger(subsystem: "com.clipulse", category: "ClaudeCLIPTY")

/// Fetches Claude usage by running `claude /usage` inside a PTY.
///
/// Unlike plain Process + stdout pipes, the PTY approach:
/// - Handles interactive prompts (trust folder, command palette)
/// - Processes TUI initialization delays
/// - Properly captures output from Claude's rich terminal UI
///
/// Modeled after CodexBar's `ClaudeCLISession` + `ClaudeStatusProbe`.
public struct ClaudeCLIPTYStrategy: ClaudeSourceStrategy, Sendable {
    public let sourceLabel = "cli-pty"
    public let sourceType: SourceType = .cli

    /// Timeout for the entire PTY capture.
    private let timeout: TimeInterval = 20

    /// Shared throttle: reuse a recent snapshot for a TTL and sit out a growing
    /// backoff after failures, so the up-to-20s (×2 on parse retry) `/usage` PTY
    /// isn't re-spawned on every 120s tick / helper-sync / manual refresh when
    /// OAuth is failing (the resolver order is OAuth → cli-pty → Web).
    static let throttle = ClaudePTYProbeThrottle()

    /// Whether the probe may start Claude Code now. Claude Code reads its own
    /// keychain item when it starts: "Skip Claude Code keychain access" and
    /// Strict privacy mode keep CLI Pulse away from that item
    /// (`PrivacySettings.skipsClaudeKeychainOnItsOwn`), so they keep it from starting Claude Code to
    /// read it as well. On a locked screen, Claude Code's keychain call could
    /// put up a password dialog with nobody there to answer it
    /// (`ClaudeSignInRenewal` holds back for the same reason). An unknown
    /// screen (`nil`, no console session to ask) does not hold it back.
    ///
    /// Never from the App Store build: Claude Code would run inside its
    /// sandbox, where its own keychain and folder are not its own. (Until
    /// 2026-12-08 the probe ran there too, in a mode that read neither.)
    static func mayStartClaudeCode(sandboxed: Bool, skipsClaudeKeychain: Bool, screenLocked: Bool?) -> Bool {
        !sandboxed && !skipsClaudeKeychain && screenLocked != true
    }

    public func isAvailable(config: ProviderConfig) -> Bool {
        config.sharedCredentialFallbackDisabled != true
            && ProviderSharedCredentialOwner.claim(
                kind: .claude,
                accountID: config.accountID
            )
            && Self.findClaudeBinary() != nil
    }

    public func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot {
        guard
            config.sharedCredentialFallbackDisabled != true,
            ProviderSharedCredentialOwner.claim(
                kind: .claude,
                accountID: config.accountID
            )
        else {
            throw ClaudeStrategyError.noToken
        }
        // In the LoginItem helper, `PrivacySettings.shared` follows the app's
        // copy of the switches.
        guard Self.mayStartClaudeCode(
            sandboxed: MASSandboxGate.isSandboxed,
            skipsClaudeKeychain: PrivacySettings.shared.skipsClaudeKeychainOnItsOwn,
            screenLocked: ClaudeSignInRenewal.liveScreenLocked()
        ) else {
            throw ClaudeStrategyError.noToken
        }
        switch await Self.throttle.decide() {
        case .useCached(let snapshot):
            logger.debug("cli-pty: reusing cached snapshot within TTL, skipping PTY spawn")
            return snapshot
        case .backoff(let remaining):
            // shouldFallback == true → resolver moves on to Web instead of
            // burning a 20-40s PTY spawn while we're in the cooldown window.
            throw ClaudeStrategyError.parseFailed(
                String(format: "cli-pty probe throttled (~%.0fs backoff remaining); skipping PTY spawn", remaining))
        case .proceed:
            break
        }

        guard let binary = Self.findClaudeBinary() else {
            throw ClaudeStrategyError.noBinary
        }

        do {
            let rawOutput = try await capturePTY(binary: binary, subcommand: "/usage")

            // Dump raw output for debugging
            Self.dumpRawOutput(rawOutput)

            let parsed: CLISnapshot
            do {
                parsed = try Self.parseCLIOutput(rawOutput)
            } catch {
                // If parse fails, try once more with a longer wait
                let retryOutput = try await capturePTY(binary: binary, subcommand: "/usage")
                Self.dumpRawOutput(retryOutput)
                parsed = try Self.parseCLIOutput(retryOutput)
            }

            // Try to get tier from credentials if available
            let tier = ClaudeCredentials.readCurrentCredentialsFile()?.rateLimitTier
                ?? ClaudeCredentials.readKeychainCredentialsIfAllowed()?.rateLimitTier

            let snapshot = ClaudeSnapshot(
                sessionUsed: parsed.sessionPercentLeft.map { 100 - $0 },
                weeklyUsed: parsed.weeklyPercentLeft.map { 100 - $0 },
                opusUsed: parsed.opusPercentLeft.map { 100 - $0 },
                sonnetUsed: parsed.sonnetPercentLeft.map { 100 - $0 },
                sessionReset: parsed.primaryResetDescription.flatMap { Self.resetTimestamp($0, window: 5 * 3600) },
                weeklyReset: parsed.secondaryResetDescription.flatMap { Self.resetTimestamp($0, window: 7 * 24 * 3600) },
                rateLimitTier: tier,
                sourceLabel: sourceLabel
            )
            await Self.throttle.recordSuccess(snapshot)
            return snapshot
        } catch {
            // Both the probe and its one retry failed — record so the next few
            // refreshes skip the spawn entirely.
            await Self.throttle.recordFailure()
            throw error
        }
    }

    // MARK: - Binary discovery

    static func findClaudeBinary() -> String? {
        if let override = ProcessInfo.processInfo.environment["CLAUDE_CLI_PATH"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let realHome = ClaudeCredentials.realHomeDir
        let candidates = [
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude",
            (realHome as NSString).appendingPathComponent(".npm-global/bin/claude"),
            (realHome as NSString).appendingPathComponent(".local/bin/claude"),
            (realHome as NSString).appendingPathComponent(".local/share/claude/cli/claude"),
            (realHome as NSString).appendingPathComponent(".claude/local/claude"),
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        // Fallback: search PATH via which (synchronous — completes in <1s)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        task.arguments = ["claude"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !path.isEmpty { return path }
            }
        } catch {
            logger.debug("claude binary lookup failed: \(error.localizedDescription)")
        }
        return nil
    }

    // MARK: - PTY capture

    /// The probe's command line, minus the binary.
    ///
    /// 2026-12-08: no `--bare` any more. Until now the probe passed it, and
    /// bare mode never reads the claude.ai login ("OAuth and keychain are
    /// never read", `claude --help`, 2.1.330), so `/usage` never had a
    /// subscription to show and this fallback never produced a number. For
    /// someone who uses Claude Code only from the Claude desktop app, whose
    /// sessions never renew the login in Claude Code's keychain item, every
    /// Claude refresh failed once that login expired.
    ///
    /// With the login read, Claude Code renews an expired one when it starts
    /// (under its own lock, as `ClaudeSignInRenewal` relies on), so the next
    /// OAuth read works again. CodexBar's probe passes no `--bare` either.
    ///
    /// - `--safe-mode` (Claude Code 2.1.330): none of the user's plugins,
    ///   hooks, MCP servers, skills or CLAUDE.md, while the stored login is
    ///   used as usual. A Claude Code without it refuses the option and
    ///   exits, which reads as a failed probe.
    /// - `--allowed-tools ""`, `--strict-mcp-config`: no tools, no MCP server.
    /// - `--settings` with `ownCheckSettings`:
    ///   no Claude Code Remote Control session for a start the user did not
    ///   make (CodexBar hit exactly that, steipete/CodexBar#3651), and no
    ///   hooks from managed settings. Passed as a flag, so the user's saved
    ///   settings are untouched; flag scope is one of the scopes Claude Code
    ///   lets decide these.
    static let probeLaunchArguments: [String] = [
        "--safe-mode",
        "--allowed-tools", "",
        "--strict-mcp-config",
        "--settings", ownCheckSettings,
    ]

    /// The settings every `claude` that CLI Pulse starts for a check of its own
    /// gets (this probe, `ClaudeSignInRenewal`, and the Companion CLI's probe in
    /// helper/system_collector.py). `LocalScanner` knows such a process by it
    /// and does not count it as a session.
    static let ownCheckSettings = #"{"remoteControlAtStartup":false,"disableAllHooks":true}"#

    /// Prompts the PTY auto-responds to (matching CodexBar).
    /// Claude v2.x uses selection-style prompts; Enter confirms the default choice.
    ///
    /// 1.59: no MCP prompt is answered any more. Until 1.58 "New MCP
    /// server found" got an Enter, which confirms that dialog's default,
    /// "Use this and all future MCP servers": a standing approval, given by a
    /// background probe, for every server the user's config names. Upstream
    /// answers none either. `--strict-mcp-config` and the probe's own empty
    /// folder mean the dialog should never appear; if it does,
    /// `mcpApprovalPromptVisible` stops the probe without sending another key
    /// (an Enter for `/usage` or `/exit` would confirm the default just the
    /// same). `ClaudeProbeMCPPromptTests` pins both.
    static let promptResponses: [(needle: String, response: String)] = [
        ("Do you trust the files in this folder?", "y\r"),
        ("Quick safety check:", "\r"),           // v2.x trust prompt (Enter confirms default "Yes")
        ("Yes, I trust this folder", "\r"),
        ("Ready to code here?", "\r"),
        ("Press Enter to continue", "\r"),
        // Command palette entries for /usage
        ("Show plan", "\r"),
        ("Show plan usage limits", "\r"),
    ]

    /// Lowercased text that marks Claude Code's MCP server approval dialog.
    static let mcpApprovalNeedles: [String] = [
        "new mcp server found",
        "use this and all future mcp servers",
        "use this mcp server",
        "continue without using this mcp server",
    ]

    /// True while the screen shows an MCP server approval. `normalized` is the
    /// probe's ANSI-stripped, lowercased output.
    static func mcpApprovalPromptVisible(_ normalized: String) -> Bool {
        mcpApprovalNeedles.contains { normalized.contains($0) }
    }

    private func capturePTY(binary: String, subcommand: String) async throws -> String {
        // Open a PTY pair
        var primaryFD: Int32 = -1
        var secondaryFD: Int32 = -1
        var win = winsize(ws_row: 50, ws_col: 160, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&primaryFD, &secondaryFD, nil, nil, &win) == 0 else {
            throw ClaudeStrategyError.parseFailed("openpty failed")
        }
        _ = fcntl(primaryFD, F_SETFL, O_NONBLOCK)

        let secondaryHandle = FileHandle(fileDescriptor: secondaryFD, closeOnDealloc: false)

        defer {
            close(primaryFD)
            close(secondaryFD)
        }

        // Launch process
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = Self.probeLaunchArguments
        proc.standardInput = secondaryHandle
        proc.standardOutput = secondaryHandle
        proc.standardError = secondaryHandle

        let workDir = Self.probeWorkingDirectory()
        proc.currentDirectoryURL = URL(fileURLWithPath: workDir)

        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("ANTHROPIC_") || key.hasPrefix("CODEXBAR_") {
            env.removeValue(forKey: key)
        }
        env["PWD"] = workDir
        proc.environment = env

        do {
            try proc.run()
        } catch {
            throw ClaudeStrategyError.parseFailed("failed to launch claude CLI: \(error.localizedDescription)")
        }

        let pid = proc.processIdentifier
        _ = setpgid(pid, pid)

        // Set when an MCP approval dialog is on screen: from then on nothing
        // is written to the PTY, not even `/exit` (see `promptResponses`).
        var stoppedAtMCPPrompt = false

        defer {
            if !stoppedAtMCPPrompt {
                Self.writeToPTY(primaryFD, "/exit\r")
            }
            proc.terminate()
            kill(-pid, SIGTERM)
            let killDeadline = Date().addingTimeInterval(1.0)
            while proc.isRunning && Date() < killDeadline { usleep(100_000) }
            if proc.isRunning { kill(-pid, SIGKILL); kill(pid, SIGKILL) }
        }

        // Phase 1: Startup — read output, handle trust prompts, wait for TUI ready.
        // We run a continuous read loop instead of sleep-then-read, so we can
        // respond to prompts immediately as they appear.
        let cursorQueryBytes = Data([0x1B, 0x5B, 0x36, 0x6E]) // ESC[6n
        var allOutput = Data()
        var triggeredPrompts = Set<String>()
        var commandSent = false
        var lastOutputAt = Date()
        let launchTime = Date()
        let overallDeadline = Date().addingTimeInterval(timeout)
        let commandIdleTimeout: TimeInterval = 4.0  // idle after /usage sent

        while Date() < overallDeadline {
            let chunk = Self.readFromPTY(primaryFD)
            if !chunk.isEmpty {
                allOutput.append(chunk)
                lastOutputAt = Date()

                // Respond to cursor position queries
                if chunk.range(of: cursorQueryBytes) != nil {
                    Self.writeToPTY(primaryFD, "\u{1b}[1;1R")
                }

                // Check all accumulated output for prompts
                if let text = String(data: allOutput, encoding: .utf8) {
                    let normalized = ClaudeCredentials.stripANSI(text).lowercased()
                    if Self.mcpApprovalPromptVisible(normalized) {
                        stoppedAtMCPPrompt = true
                        throw ClaudeStrategyError.parseFailed(
                            "claude /usage showed an MCP server approval; probe stopped without answering it")
                    }
                    for prompt in Self.promptResponses where !triggeredPrompts.contains(prompt.needle) {
                        if normalized.contains(prompt.needle.lowercased()) {
                            Self.writeToPTY(primaryFD, prompt.response)
                            triggeredPrompts.insert(prompt.needle)
                        }
                    }
                }
            }

            // Phase 2: After initial startup stabilizes (2s of output + 0.5s idle),
            // send the subcommand and switch to command-output mode.
            if !commandSent {
                let sinceStart = Date().timeIntervalSince(launchTime)
                let idleSinceOutput = Date().timeIntervalSince(lastOutputAt)

                // Send command when: we've waited at least 2s AND output has been idle for 0.5s
                // OR we've waited 4s total (safety fallback)
                if (sinceStart >= 2.0 && idleSinceOutput >= 0.5 && !allOutput.isEmpty) || sinceStart >= 4.0 {
                    // Clear buffer — we only want post-command output for parsing
                    allOutput.removeAll()
                    triggeredPrompts.removeAll()
                    Self.writeToPTY(primaryFD, subcommand + "\r")
                    commandSent = true
                    lastOutputAt = Date()
                }
            }

            // After command is sent, use idle timeout to detect completion
            if commandSent && !allOutput.isEmpty {
                if Date().timeIntervalSince(lastOutputAt) >= commandIdleTimeout {
                    break
                }
            }

            if !proc.isRunning {
                if !commandSent {
                    // Process died during startup
                    let text = String(data: allOutput, encoding: .utf8) ?? "(no output)"
                    Self.dumpRawOutput("PROCESS EXITED DURING STARTUP (status=\(proc.terminationStatus)): " + text)
                    throw ClaudeStrategyError.processExited
                }
                break
            }

            try await Task.sleep(nanoseconds: 60_000_000) // 60ms poll
        }

        guard !allOutput.isEmpty, let text = String(data: allOutput, encoding: .utf8) else {
            throw ClaudeStrategyError.timedOut
        }
        return text
    }

    // MARK: - PTY I/O helpers

    private static func readFromPTY(_ fd: Int32) -> Data {
        var result = Data()
        var tmp = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &tmp, tmp.count)
            if n > 0 {
                result.append(contentsOf: tmp.prefix(n))
                continue
            }
            break
        }
        return result
    }

    @discardableResult
    private static func writeToPTY(_ fd: Int32, _ text: String) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            var retries = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 { offset += written; retries = 0; continue }
                if written == 0 { break }
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    retries += 1
                    if retries > 100 { return false }
                    usleep(5000)
                    continue
                }
                return false
            }
            return offset == raw.count
        }
    }

    /// Working directory for the probe process.
    /// Uses /tmp to avoid inheriting ~/.mcp.json or other configs via directory walk-up.
    private static func probeWorkingDirectory() -> String {
        let tmpDir = NSTemporaryDirectory() + "clipulse_probe_dir"
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        // Create a minimal .claude/settings.json to auto-trust
        let claudeDir = (tmpDir as NSString).appendingPathComponent(".claude")
        try? FileManager.default.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)
        let settingsPath = (claudeDir as NSString).appendingPathComponent("settings.json")
        if !FileManager.default.fileExists(atPath: settingsPath) {
            try? "{}".write(toFile: settingsPath, atomically: true, encoding: .utf8)
        }
        return tmpDir
    }

    // MARK: - Diagnostics

    /// Appends the probe's screen text to `$TMPDIR/clipulse_claude_pty_raw.txt`,
    /// in DEBUG builds only. 1.59: release builds wrote it for every
    /// user; it holds whatever `claude` printed, account details included.
    private static func dumpRawOutput(_ output: String) {
        #if DEBUG
        let clean = ClaudeCredentials.stripANSI(output)
        let path = NSTemporaryDirectory() + "clipulse_claude_pty_raw.txt"
        let timestamp = sharedISO8601Formatter.string(from: Date())
        let entry = "=== PTY dump \(timestamp) ===\n\(clean)\n=== END ===\n\n"
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile()
            fh.write(entry.data(using: .utf8) ?? Data())
            fh.closeFile()
        } else {
            try? entry.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #endif
    }

    // MARK: - CLI output parsing

    struct CLISnapshot: Sendable {
        let sessionPercentLeft: Int?
        let weeklyPercentLeft: Int?
        let opusPercentLeft: Int?
        /// "Current week (Sonnet only)". It used to be read into
        /// `opusPercentLeft`, which was harmless while every per-model row
        /// was called "Sonnet only"; the row is now named for its model.
        var sonnetPercentLeft: Int? = nil
        let primaryResetDescription: String?
        let secondaryResetDescription: String?
    }

    /// Extract a percentage from a line, interpreting "left/remaining" vs "used" semantics.
    /// Returns percent USED (0-100).
    static func percentUsedFromLine(_ line: String) -> Int? {
        let pattern = #"([0-9]{1,3}(?:\.[0-9]+)?)\s*%"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let valRange = Range(match.range(at: 1), in: line),
              let val = Double(line[valRange]) else { return nil }
        let clamped = max(0, min(100, val))
        let lower = line.lowercased()
        if lower.contains("left") || lower.contains("remaining") || lower.contains("available") {
            return Int((100 - clamped).rounded())
        } else if lower.contains("used") || lower.contains("spent") || lower.contains("consumed") {
            return Int(clamped.rounded())
        }
        return Int((100 - clamped).rounded())
    }

    /// The moment a reset line of `/usage` names, as ISO 8601; nil when it names none.
    ///
    /// Claude Code writes "Resets 9pm (Asia/Tokyo)" or, a day or more ahead,
    /// "Resets Dec 29 at 9pm (Asia/Tokyo) · day 3 of 7" (2.1.357). 1.67: the
    /// line itself used to be the snapshot's reset. No countdown could read it,
    /// and the server, whose column is a timestamp, refused it together with
    /// every other provider's quota in the same upload.
    ///
    /// `window` is the limit's length: no reset is further away. Claude Code can
    /// first draw figures it stored up to an hour ago, so "Resets 9pm" is still
    /// on the screen after 9pm, and would be tomorrow's.
    static func resetTimestamp(
        _ line: String, window: TimeInterval, now: Date = Date(), timeZone: TimeZone = .current
    ) -> String? {
        // The screen is drawn with cursor moves, so its spaces can be missing.
        let text = line.filter { !$0.isWhitespace }
        let pattern = #"resets?(?:at)?(?:([a-z]{3})[a-z]*(\d{1,2})(?:,(\d{4}))?(?:,|at))?(\d{1,2})(?::(\d{2}))?([ap])m(?:\(([^)]+)\))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        guard let hour = group(4).flatMap(Int.init), (1...12).contains(hour),
              let minute = Int(group(5) ?? "0"), minute < 60 else { return nil }
        var parts = DateComponents(minute: minute, second: 0)
        parts.hour = hour % 12 + (group(6)?.lowercased() == "p" ? 12 : 0)
        if let name = group(1)?.lowercased() {
            let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            guard let month = months.firstIndex(of: name) else { return nil }
            parts.month = month + 1
            parts.day = group(2).flatMap(Int.init)
            parts.year = group(3).flatMap(Int.init)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = group(7).flatMap(TimeZone.init(identifier:)) ?? timeZone
        guard let date = calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime),
              date <= now.addingTimeInterval(window + 600) else { return nil }
        return sharedISO8601Formatter.string(from: date)
    }

    /// Parse the raw CLI /usage text output into a structured snapshot.
    static func parseCLIOutput(_ rawText: String) throws -> CLISnapshot {
        let text = ClaudeCredentials.stripANSI(rawText)
        let lines = text.components(separatedBy: .newlines)

        var sessionPct: Int? = nil
        var weeklyPct: Int? = nil
        var opusPct: Int? = nil
        var sonnetPct: Int? = nil
        var primaryReset: String? = nil
        var secondaryReset: String? = nil

        enum Section { case none, session, weekly, opus, sonnet }
        var currentSection: Section = .none

        for line in lines {
            let lower = line.lowercased().trimmingCharacters(in: .whitespaces)
            let normalized = lower.replacingOccurrences(of: " ", with: "")

            if normalized.contains("currentsession") {
                currentSection = .session; continue
            } else if normalized.contains("currentweek") && normalized.contains("sonnet") {
                currentSection = .sonnet; continue
            } else if normalized.contains("currentweek") && normalized.contains("opus") {
                currentSection = .opus; continue
            } else if normalized.contains("currentweek") {
                currentSection = .weekly; continue
            }

            if let pct = percentUsedFromLine(line) {
                switch currentSection {
                case .session where sessionPct == nil: sessionPct = pct
                case .weekly where weeklyPct == nil: weeklyPct = pct
                case .opus where opusPct == nil: opusPct = pct
                case .sonnet where sonnetPct == nil: sonnetPct = pct
                default: break
                }
            }

            if lower.contains("resets") || lower.contains("reset") {
                let resetText = line.trimmingCharacters(in: .whitespaces)
                switch currentSection {
                case .session where primaryReset == nil: primaryReset = resetText
                case .weekly where secondaryReset == nil: secondaryReset = resetText
                default: break
                }
            }
        }

        guard sessionPct != nil || weeklyPct != nil else {
            throw ClaudeStrategyError.parseFailed("no usage percentages found in CLI output")
        }

        return CLISnapshot(
            sessionPercentLeft: sessionPct.map { max(0, 100 - $0) },
            weeklyPercentLeft: weeklyPct.map { max(0, 100 - $0) },
            opusPercentLeft: opusPct.map { max(0, 100 - $0) },
            sonnetPercentLeft: sonnetPct.map { max(0, 100 - $0) },
            primaryResetDescription: primaryReset,
            secondaryResetDescription: secondaryReset
        )
    }
}

/// Snapshot TTL cache + post-failure exponential backoff for the cli-pty
/// `/usage` probe. The probe spawns a real PTY child (up to 20s, twice on a
/// parse retry) and is NOT covered by the OAuth rate-limit backoff, so without
/// this a persistently signed-in-but-unreadable user re-spawns it on every 120s
/// tick, every helper-sync notification, and every manual refresh — a real
/// battery/CPU regression. All times injectable so the decision logic is
/// deterministically unit-testable.
actor ClaudePTYProbeThrottle {
    enum Decision {
        /// No recent snapshot and not in backoff — run the probe.
        case proceed
        /// A snapshot from within `ttl` exists; reuse it (no spawn).
        case useCached(ClaudeSnapshot)
        /// In the post-failure cooldown; skip the spawn for `remaining` seconds.
        case backoff(remaining: TimeInterval)
    }

    private struct Cached { let snapshot: ClaudeSnapshot; let at: Date }
    private var cached: Cached?
    private var lastFailureAt: Date?
    private var consecutiveFailures = 0

    let ttl: TimeInterval
    let baseBackoff: TimeInterval
    let maxBackoff: TimeInterval

    init(ttl: TimeInterval = 300, baseBackoff: TimeInterval = 120, maxBackoff: TimeInterval = 900) {
        self.ttl = ttl
        self.baseBackoff = baseBackoff
        self.maxBackoff = maxBackoff
    }

    func decide(now: Date = Date()) -> Decision {
        if let c = cached, now.timeIntervalSince(c.at) < ttl {
            return .useCached(c.snapshot)
        }
        if consecutiveFailures > 0, let failedAt = lastFailureAt {
            // Exponential: base, 2·base, 4·base … capped at maxBackoff.
            let window = min(maxBackoff, baseBackoff * pow(2, Double(consecutiveFailures - 1)))
            let elapsed = now.timeIntervalSince(failedAt)
            if elapsed < window {
                return .backoff(remaining: window - elapsed)
            }
        }
        return .proceed
    }

    func recordSuccess(_ snapshot: ClaudeSnapshot, at: Date = Date()) {
        cached = Cached(snapshot: snapshot, at: at)
        lastFailureAt = nil
        consecutiveFailures = 0
    }

    func recordFailure(at: Date = Date()) {
        lastFailureAt = at
        consecutiveFailures += 1
    }
}
#endif
