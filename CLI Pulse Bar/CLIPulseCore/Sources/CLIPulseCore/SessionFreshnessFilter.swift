import Foundation

/// Pure filter shared between `refreshAll` (cloud route) and
/// `refreshLocal` (local-only route) so the macOS Sessions tab only
/// renders genuinely current AI sessions.
///
/// iter22 (2026-05-01): manual smoke surfaced 28-30 day-old "ended"
/// rows uploaded by the helper daemon (`device: CLI Pulse Helper`)
/// plus process-path artifacts ("/Applications/Claude.app/...",
/// "node --no-warnings ...") leaking into the Sessions tab via
/// `api.sessions()` cached history. The fix is twofold:
///   1. Drop sessions whose `last_active_at` is older than the
///      same `activeSessionFreshnessWindow` (300s) that
///      `CostUsageScanner.synthesizeSessions` already enforces.
///   2. Drop helper / process-path artifact rows entirely so they
///      never confuse the user's "what's running right now?"
///      mental model. These are stable patterns the helper emits
///      when it dumps `proc_listallpids` output verbatim.
public enum SessionFreshnessFilter {
    /// Same window used by `CostUsageScanner.synthesizeSessions` —
    /// keeps the cloud and local code paths consistent.
    public static let freshnessWindow: TimeInterval = 300

    /// Filter the merged session list before it lands in
    /// `AppState.sessions`. Returns only sessions that:
    ///   - have a parseable `last_active_at`,
    ///   - whose `last_active_at >= now - freshnessWindow`,
    ///   - and are not helper/process-path artifacts.
    public static func filterCurrent(
        _ sessions: [SessionRecord],
        now: Date
    ) -> [SessionRecord] {
        let cutoff = now.addingTimeInterval(-freshnessWindow)
        return sessions.filter { session in
            if isProcessPathArtifact(session) { return false }
            guard let lastActive = session.lastActiveDate else { return false }
            return lastActive >= cutoff
        }
    }

    /// Decide whether a row is a process-enumeration artifact rather
    /// than a real CLI session.
    ///
    /// Earlier shape (iter22) was too aggressive: any path-prefixed
    /// name OR anything containing `.app/Contents/` got dropped. That
    /// blanket rule incorrectly hides Claude Code 2.x — its CLI
    /// binary lives at:
    ///
    ///   ~/Library/Application Support/Claude/claude-code/<version>/claude.app/Contents/MacOS/claude
    ///
    /// which is a real CLI tool, not a desktop-app artifact. The
    /// helper's `_pretty_name` truncates the `ps` command line to
    /// 48 chars, so even a normal Claude Code invocation surfaces a
    /// session name beginning with `/Users/.../Library/...`.
    ///
    /// New rules (more surgical):
    ///
    ///   1. **Drop**: GUI desktop apps installed under `/Applications/`
    ///      whose name implies a Helper / Frameworks / MacOS
    ///      subprocess. Specifically:
    ///        /Applications/<X>.app/Contents/MacOS/<X>           — desktop GUI binary
    ///        /Applications/<X>.app/Contents/Helpers/...         — helper subprocess
    ///        /Applications/<X>.app/Contents/Frameworks/...      — bundled framework
    ///
    ///   2. **Drop**: Electron / Chromium child processes with
    ///      diagnostic flags (`--type=renderer / gpu-process /
    ///      utility / zygote`, `--utility-sub-type`, `crashpad`,
    ///      `electron framework`, `--ms-enable-electron`).
    ///
    ///   3. **Drop**: Native-host bridges (`nativehost`,
    ///      `chrome-native-host`, `native-messaging`).
    ///
    ///   4. **Drop**: Specific noisy patterns (`node_modules/.bin`,
    ///      bare `node --no-warnings`).
    ///
    ///   5. **Keep**: Any other name. In particular, paths under
    ///      `~/Library/Application Support/...` and `/usr/local/bin/...`
    ///      are real CLI tools the user installed and we should
    ///      surface as process-confirmed when the helper sees them.
    public static func isProcessPathArtifact(_ session: SessionRecord) -> Bool {
        let name = session.name

        // 1. /Applications/-rooted desktop-app subprocesses. The
        //    `.app/Contents/` test inside `/Applications/` is broad
        //    on purpose — anything in a bundle under /Applications is
        //    a system-installed GUI app's binary or a helper. CLI
        //    tools we want to track (Claude Code 2.x, codex,
        //    homebrew, etc.) live elsewhere (~/Library/.../
        //    claude.app/..., /usr/local/bin/, ~/.local/bin/).
        if name.hasPrefix("/Applications/") && name.contains(".app/Contents/") {
            return true
        }

        // 2. Electron / Chromium child processes.
        if name.contains("--type=renderer")
            || name.contains("--type=gpu-process")
            || name.contains("--type=utility")
            || name.contains("--type=zygote")
            || name.contains("--utility-sub-type")
            || name.contains(" --ms-enable-electron")
            || name.contains("crashpad") {
            return true
        }
        let lower = name.lowercased()
        if lower.contains("electron framework") { return true }

        // 3. Native-host bridges.
        if lower.contains("nativehost") || lower.contains("chrome-native-host") {
            return true
        }

        // 4. node_modules + bare-node noise.
        if name.contains("node_modules/.bin") { return true }
        if name.hasPrefix("node ") || name.contains(" --no-warnings") { return true }

        // 5. Otherwise keep — including ~/Library/.../claude.app/Contents/MacOS/claude
        // (Claude Code 2.x) and /usr/local/bin/codex etc.
        return false
    }

    /// iter23 telemetry record for cloud-route session resolution.
    /// `candidates` is the **raw count from the cost scanner**, NOT
    /// the post-`scanResult?` count — the latter dropped the bug
    /// case (fresh Codex JSONL emits a candidate while
    /// `entries.isEmpty == true`, which made `scanResult` nil and
    /// silently swallowed the candidate). Surfacing both numbers in
    /// the log makes a future regression visible immediately.
    public struct CloudSessionResolution: Sendable, Equatable {
        public let merged: [SessionRecord]
        public let cloudRaw: Int
        public let cloudFresh: Int
        public let candidatesRaw: Int
        public let localSynth: Int

        public init(
            merged: [SessionRecord],
            cloudRaw: Int,
            cloudFresh: Int,
            candidatesRaw: Int,
            localSynth: Int
        ) {
            self.merged = merged
            self.cloudRaw = cloudRaw
            self.cloudFresh = cloudFresh
            self.candidatesRaw = candidatesRaw
            self.localSynth = localSynth
        }
    }

    /// Pure helper for `DataRefreshManager.refreshAll` cloud route:
    /// take the cloud-fetched session list + the raw cost scan
    /// `activeSessionCandidates`, run both through `filterCurrent`,
    /// synthesize local sessions, and merge. Extracted so the
    /// "fresh JSONL with empty cache" bug — where iter22's
    /// `scanResult?.activeSessionCandidates ?? []` swallowed
    /// candidates whenever `entries.isEmpty` was true — has a unit
    /// test seam.
    ///
    /// `pairedName` is the name this Mac's helper was paired under, which its
    /// rows in the account carry; it need not be `deviceName`.
    public static func resolveCloudSessions(
        cloudSessions: [SessionRecord],
        candidates: [CostUsageScanResult.ActiveSessionCandidate],
        deviceName: String,
        pairedName: String? = nil,
        now: Date
    ) -> CloudSessionResolution {
        let cloudFresh = filterCurrent(cloudSessions, now: now)
        // `CostUsageScanner` itself is `#if os(macOS)`; `ActiveSessionCandidate`
        // lives outside the gate so the signature stays cross-platform.
        // On non-macOS (iOS / watchOS / Widgets), the JSONL synthesizer
        // doesn't exist and the local-fresh list is always empty — the
        // cloud route still works exactly as before iter23.
        #if os(macOS)
        func logRows(ofSubagents: Bool) -> [SessionRecord] {
            filterCurrent(CostUsageScanner.synthesizeSessions(
                candidates: candidates.filter { $0.isSubagent == ofSubagents },
                now: now,
                deviceName: deviceName
            ), now: now)
        }
        let mainLogs = logRows(ofSubagents: false)
        let subagentLogs = logRows(ofSubagents: true)
        #else
        let mainLogs: [SessionRecord] = []
        let subagentLogs: [SessionRecord] = []
        #endif
        let rows = oneRowForEachSession(
            cloudFresh: cloudFresh,
            mainLogs: mainLogs,
            subagentLogs: subagentLogs,
            thisMac: Set([deviceName, pairedName].compactMap { $0 })
        )
        let merged = mergeCloudAndLocalSessions(
            cloudFresh: rows.cloud,
            localFresh: rows.local
        )
        return CloudSessionResolution(
            merged: merged,
            cloudRaw: cloudSessions.count,
            cloudFresh: cloudFresh.count,
            candidatesRaw: candidates.count,
            localSynth: mainLogs.count + subagentLogs.count
        )
    }

    /// 1.68: a session of this Mac that is in use has two rows, its process's
    /// (on a paired Mac from the account) and its log's. They become one: the log's figures,
    /// and the scan's proof that it runs.
    ///
    /// A process has no session id to go by. A log is that of a process of the
    /// same tool, already running when the log was last written: in the same
    /// project, else one with no project to show; of several, the last started.
    /// Every log looks in its own project before any takes the next best.
    ///
    /// Nothing says which of two sessions in one folder has which process. When
    /// each log was last written decides only which logs have one; their ids
    /// decide which. A row's place in the list is its process's start, so two
    /// busy sessions changed places whenever the other had written last.
    ///
    /// A subagent's log stands for no process. It is part of a session, so it
    /// has a row of its own only when this Mac runs none in its project.
    static func oneRowForEachSession(
        cloudFresh: [SessionRecord],
        mainLogs: [SessionRecord],
        subagentLogs: [SessionRecord],
        thisMac: Set<String>
    ) -> (cloud: [SessionRecord], local: [SessionRecord]) {
        let scanned = cloudFresh.filter { $0.isProcessScanRow && thisMac.contains($0.device_name) }
        func place(_ row: SessionRecord) -> String { "\(row.provider)|\(row.project)" }
        // The scan gives the home folder no project; a log names it.
        let homeFolder = (NSHomeDirectory() as NSString).lastPathComponent
        func scanPlace(_ row: SessionRecord) -> String {
            "\(row.provider)|\(row.displayProject == nil ? homeFolder : row.project)"
        }
        var running = Set(scanned.map(scanPlace))

        /// Each log's process, by the log's id; the first of `logs` chooses first.
        func processes(of logs: [SessionRecord]) -> [String: SessionRecord] {
            var open = scanned
            var scans: [String: SessionRecord] = [:]
            for inItsProject in [true, false] {
                for log in logs where scans[log.id] == nil {
                    let written = log.lastActiveDate ?? .distantPast
                    let possible = open.filter { row in
                        row.provider == log.provider && (row.startedDate ?? .distantFuture) <= written
                            && (inItsProject ? scanPlace(row) == place(log) : row.displayProject == nil)
                    }
                    guard let scan = possible.max(by: {
                        ($0.startedDate ?? .distantPast, $0.id) < ($1.startedDate ?? .distantPast, $1.id)
                    }) else { continue }
                    open.removeAll { $0.id == scan.id && $0.device_name == scan.device_name }
                    scans[log.id] = scan
                }
            }
            return scans
        }
        // `mainLogs` has the log written last first: an ended session's log is left over.
        let inUse = processes(of: mainLogs)
        let scans = processes(of: mainLogs.filter { inUse[$0.id] != nil }.sorted { $0.id > $1.id })
        let taken = Set(scans.values.map { "\($0.device_name)|\($0.id)" })

        let mains = mainLogs.map { log -> SessionRecord in
            guard let scan = scans[log.id] else { return log }
            running.insert(place(log))
            return SessionRecord(
                id: log.id, name: log.name, provider: log.provider, project: log.project,
                device_name: scan.device_name, started_at: scan.started_at, last_active_at: scan.last_active_at,
                status: scan.status, total_usage: log.total_usage, estimated_cost: log.estimated_cost,
                cost_status: log.cost_status, requests: log.requests, error_count: log.error_count,
                collection_confidence: CollectionConfidence.high.rawValue
            )
        }
        return (
            cloud: cloudFresh.filter { !taken.contains("\($0.device_name)|\($0.id)") },
            local: mains + subagentLogs.filter { !running.contains(place($0)) }
        )
    }

    /// iter23: merge cloud-fetched sessions (already-filtered through
    /// `filterCurrent`) with local JSONL-synthesized sessions on
    /// macOS so paired Mac users see fresh Codex/Claude activity in
    /// the Sessions tab even when `RefreshRouter` routes them to the
    /// `.cloud` branch (which previously ignored local synthesis
    /// entirely).
    ///
    /// De-dupe rule: keep every process-scan row (one for each session, as the
    /// iPhone lists them), and else at most one session per
    /// `(provider, sessionId)` — falling back to `(provider, project,
    /// device_name)` when the local synthesizer didn't recover a
    /// session id. **Local wins** on collision because the
    /// synthesized row reflects the most recent JSONL mtime, which is
    /// fresher than whatever Supabase last persisted from a helper
    /// upload tick.
    ///
    /// Cloud sessions from OTHER devices (different `device_name`)
    /// are preserved verbatim — they're already filterable evidence
    /// of remote activity that the local scanner can't see.
    public static func mergeCloudAndLocalSessions(
        cloudFresh: [SessionRecord],
        localFresh: [SessionRecord]
    ) -> [SessionRecord] {
        // Build the merge keyed by stable identity. We bucket by
        // `provider|sessionId` first because synthesized + cloud rows
        // for the same JSONL share that pair. Fall back to
        // `provider|project|device` when sessionId is missing — that's
        // unique enough for a single device's same-project rows.
        func key(_ s: SessionRecord) -> String {
            // Until 1.67 by project like the rows below, so four sessions in
            // one folder were one row here and four on the iPhone.
            if s.isProcessScanRow { return "\(s.device_name)|\(s.id)" }
            // SessionRecord doesn't expose a separate `sessionId`
            // field; the synthesized row encodes it as
            // `jsonl-<provider>-<sid>` in `id`. Use `id` directly so
            // local↔cloud collision needs the cloud helper to upload
            // a row with the same id (which it does for synthesized
            // rows — see `synthesizeSessions`). Otherwise fall back
            // to provider+project+device.
            if s.id.hasPrefix("jsonl-") { return s.id }
            return "\(s.provider)|\(s.project)|\(s.device_name)"
        }

        var merged: [String: SessionRecord] = [:]
        // Insert cloud first so local can overwrite on collision.
        for c in cloudFresh {
            merged[key(c)] = c
        }
        for l in localFresh {
            merged[key(l)] = l
        }
        return inListOrder(Array(merged.values))
    }

    /// Most-recently-active first. Use the robust
    /// shared parser so helper-uploaded fractional-second
    /// timestamps (Python `datetime.isoformat()`) sort correctly
    /// alongside locally-synthesized no-fractional timestamps.
    ///
    /// One scan gives all its rows the same time, so the last started comes
    /// first among them, then the id: without that the rows changed places at
    /// every refresh. The dates are read once for each row, not in every
    /// comparison.
    static func inListOrder(_ rows: [SessionRecord]) -> [SessionRecord] {
        rows.map { row in
            (order: (sharedISO8601Parse(row.last_active_at) ?? .distantPast,
                     sharedISO8601Parse(row.started_at) ?? .distantPast, row.id),
             row: row)
        }
        .sorted { $0.order > $1.order }
        .map(\.row)
    }
}
