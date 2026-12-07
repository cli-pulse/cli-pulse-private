#if os(macOS)
import Darwin
import Foundation

/// The folders the session digest reads (1.66).
struct SessionDigestSources: Equatable, Sendable {
    var claudeProjectsRoots: [URL]
    /// `~/.claude/sessions/`: the live records of running Claude processes.
    var claudeLiveFolder: URL
    /// Codex's `sessions/` and `archived_sessions/`.
    var codexSessionsRoots: [URL]
    /// Codex's `session_index.jsonl`: its names for threads.
    var codexSessionIndex: URL?

    /// The folders the usage panel reads (`$CODEX_HOME` included), and
    /// Claude's live records.
    static func standard() -> SessionDigestSources {
        let options = CostUsageScanner.Options()
        let codex = CostUsageScanner.codexSessionsRoots(options: options)
        return SessionDigestSources(
            claudeProjectsRoots: CostUsageScanner.defaultClaudeProjectsRoots(options: options),
            claudeLiveFolder: ClaudeLiveSessions.defaultFolder(),
            codexSessionsRoots: codex,
            codexSessionIndex: codex.first?.deletingLastPathComponent()
                .appendingPathComponent("session_index.jsonl", isDirectory: false))
    }
}

/// Which file a log is, and when it last changed: a file whose stamp is the
/// same is not read again.
struct FileStamp: Codable, Equatable, Sendable {
    var inode: UInt64
    var size: UInt64
    var modified: Date

    /// nil when `path` is not a regular file that can be looked at.
    static func of(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return FileStamp(inode: UInt64(info.st_ino), size: UInt64(info.st_size), modified: modified)
    }
}

/// What the index keeps of one session log (a Claude transcript, a Codex
/// rollout), on disk between launches.
struct SessionDigestFile: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case claude, codex }
    var kind: Kind
    /// The file when it was last read, from a look taken before that read.
    var stamp: FileStamp
    /// Where reading on starts: just after the last newline read. nil: the
    /// tail is read again.
    var readTo: UInt64?
    var claudeHead: ClaudeLogHead?
    var claude: ClaudeLogDigest?
    var codexHead: CodexLogHead?
    var codex: CodexLogDigest?
    /// The first line is not a Codex `session_meta`: the file is not read
    /// again while it stays the same file.
    var notARollout = false
}

/// What one scan read, for tests and the local check.
struct SessionDigestScanStats: Equatable, Sendable {
    var files = 0
    var headReads = 0
    var tailReads = 0
    var appendReads = 0
    /// Lines read by the append reads.
    var appendedLines = 0
    var readErrors = 0
}

/// Keeps a digest of every recent Claude Code and Codex session on this Mac
/// (1.66, the session notebook).
///
/// * A file is read only when it changed: what was appended (`forward`),
///   or, when it was replaced, cut short, or grew by more than `growLimit`,
///   its tail again (`backward`).
/// * Sessions are keyed as the usage panel keys them, so their tokens and
///   cost can be looked up. A Claude log that continued earlier ones
///   (`derived-from`) takes their keys as `aliasKeys`.
/// * Only files written in the last `window` count, and at most
///   `maxSessions` sessions a person started plus as many automated ones,
///   newest first. (Measured 2026-12-08: 94% of a month's Claude logs were
///   scheduled tasks; one cap for both kept 39 of the 114 a person started.)
/// * What it read is kept in `cacheDirectory` between launches: the directory
///   is 0700 and not backed up, the file 0600. It is written when something
///   changed, at most every `saveInterval` (a month of logs is megabytes);
///   what a launch finds older is read on from where the cache stops.
///   `clear()` removes it.
///
/// Reads nothing until `start()`, which does nothing outside the main app
/// (`BookmarkManager.Role`). Still dark in 1.66's first PRs: nothing starts
/// it yet.
actor SessionDigestIndex {
    static let window: TimeInterval = 30 * 86_400
    static let maxSessions = 500
    /// The most appended bytes read on from where the last read stopped; past
    /// it the tail is read again instead.
    static let growLimit: UInt64 = UInt64(SessionLogTail.tailCap)
    static let saveInterval: TimeInterval = 30
    static let cacheVersion = 1
    static var cacheFileName: String { "v\(cacheVersion).json" }

    /// `<Caches>/CLIPulse/session-digests/`: inside the container in the App
    /// Store app.
    static func defaultCacheDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CLIPulse", isDirectory: true)
            .appendingPathComponent("session-digests", isDirectory: true)
    }

    struct Settings: Sendable {
        var sources: SessionDigestSources
        var cacheDirectory: URL?
        var window = SessionDigestIndex.window
        var maxSessions = SessionDigestIndex.maxSessions
        var growLimit = SessionDigestIndex.growLimit
        var saveInterval = SessionDigestIndex.saveInterval
        var now: @Sendable () -> Date = { Date() }
        var processStart: @Sendable (Int32) -> Int? = { ClaudeLiveSessions.systemProcessStart($0) }
    }

    private let settings: Settings
    private(set) var digests: [SessionDigest] = []
    private(set) var lastScanStats = SessionDigestScanStats()
    private var files: [String: SessionDigestFile] = [:]
    /// Whether `files` changed since the cache was written, and when it was.
    private var unsaved = false
    private var savedAt: Date?
    private var isActive = false
    /// Raised by `clear()`: a scan that began before it is thrown away.
    private var generation = 0
    private var isScanning = false
    private var scanAgain = false
    private var subscribers: [UUID: AsyncStream<[SessionDigest]>.Continuation] = [:]
    private var beforeCommit: (@Sendable () async -> Void)?

    init(settings: Settings) {
        self.settings = settings
    }

    /// Starts keeping digests, from the disk cache first. Does nothing in the
    /// LoginItem helper, which may not open the folder grants.
    func start(role: BookmarkManager.Role = .of(bundleIdentifier: Bundle.main.bundleIdentifier)) {
        guard role == .owner, !isActive else { return }
        isActive = true
        files = settings.cacheDirectory.flatMap(Self.loadCache) ?? [:]
    }

    /// Every digest, each time they change.
    func updates() -> AsyncStream<[SessionDigest]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[SessionDigest]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        continuation.yield(digests)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    /// Tests: what runs between a scan and keeping its result.
    func setBeforeCommit(_ hook: (@Sendable () async -> Void)?) { beforeCommit = hook }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    /// Reads what changed and builds the digests again. A call while a scan
    /// runs makes that scan run once more when it ends.
    func refresh() async {
        guard isActive else { return }
        if isScanning {
            scanAgain = true
            return
        }
        isScanning = true
        repeat {
            scanAgain = false
            let started = generation
            let input = SessionDigestScan.Input(settings: settings, files: files)
            let output = await Task.detached(priority: .utility) { SessionDigestScan.run(input) }.value
            if let beforeCommit { await beforeCommit() }
            // Cleared while it ran: what it read is not kept.
            guard started == generation, isActive else { continue }
            if output.files != files {
                files = output.files
                unsaved = true
            }
            lastScanStats = output.stats
            if output.digests != digests { publish(output.digests) }
            saveIfDue()
        } while scanAgain && isActive
        isScanning = false
    }

    /// Forgets everything, in memory and on disk, and reads nothing until
    /// `start()`. For the notebook switched off, a sign-out, log reading
    /// declined.
    func clear() {
        generation += 1
        isActive = false
        scanAgain = false
        files = [:]
        unsaved = false
        savedAt = nil
        publish([])
        if let directory = settings.cacheDirectory {
            Self.removeCache(at: directory)
        }
    }

    /// Forgets the sessions under `root`, whose folder grant was taken back.
    /// Paths are compared with their links resolved (`canonicalKey`, as grants
    /// are stored): a log may have been found through a linked folder
    /// (`$CODEX_HOME`), or as `/private/var/…`.
    func forget(root: URL) {
        let prefix = BookmarkManager.canonicalKey(forPath: root.path) + "/"
        func under(_ path: String) -> Bool { BookmarkManager.canonicalKey(forPath: path).hasPrefix(prefix) }
        let before = files.count
        files = files.filter { !under($0.key) }
        guard files.count != before else { return }
        publish(digests.filter { digest in !digest.logPaths.contains(where: under) })
        // What it read must not outlive the grant: written now.
        unsaved = true
        savedAt = nil
        saveIfDue()
    }

    private func saveIfDue() {
        guard unsaved, isActive, let directory = settings.cacheDirectory else { return }
        let now = settings.now()
        if let savedAt, now.timeIntervalSince(savedAt) < settings.saveInterval, now >= savedAt { return }
        Self.saveCache(files, in: directory)
        unsaved = false
        savedAt = now
    }

    private func publish(_ new: [SessionDigest]) {
        digests = new
        for continuation in subscribers.values { continuation.yield(new) }
    }

    // MARK: - Disk cache

    private struct CacheFile: Codable {
        var version: Int
        var files: [String: SessionDigestFile]
    }

    /// The cached files, after removing every other file in `directory` (an
    /// older version's, a temporary file left by a crash). nil when there is
    /// none or it cannot be read.
    static func loadCache(in directory: URL) -> [String: SessionDigestFile]? {
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
            for name in names where name != cacheFileName {
                try? fm.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(cacheFileName)),
              let cache = try? JSONDecoder().decode(CacheFile.self, from: data),
              cache.version == cacheVersion
        else { return nil }
        return cache.files
    }

    /// Writes the cache: a 0600 temporary file in the same directory, renamed
    /// over the old one. (`Data.write(options: .atomic)` creates its file
    /// with the process's umask, 0644.)
    static func saveCache(_ files: [String: SessionDigestFile], in directory: URL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)

            let data = try JSONEncoder().encode(CacheFile(version: cacheVersion, files: files))
            let temporary = directory.appendingPathComponent(".\(cacheFileName).\(UUID().uuidString)")
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { return }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                try? fm.removeItem(at: temporary)
                return
            }
            if rename(temporary.path, directory.appendingPathComponent(cacheFileName).path) != 0 {
                try? fm.removeItem(at: temporary)
            }
        } catch {
            return
        }
    }

    /// Removes the cache directory: also at a launch with the notebook off,
    /// for a cache the last run could not remove.
    static func removeCache(at directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// One scan: what changed is read, then every digest is built. Runs off the
/// index's actor.
enum SessionDigestScan {
    struct Input: Sendable {
        var settings: SessionDigestIndex.Settings
        var files: [String: SessionDigestFile]
    }

    struct Output: Sendable {
        var files: [String: SessionDigestFile]
        var digests: [SessionDigest]
        var stats: SessionDigestScanStats
    }

    /// A Claude transcript found: the session's key and folder.
    private struct ClaudeLog {
        var path: String
        var stamp: FileStamp
        var key: String
        var sessionId: String
        var directory: String
        /// Subagent and workflow logs under the session's own folder.
        var subagentPaths: [String]
    }

    static func run(_ input: Input) -> Output {
        let settings = input.settings
        let now = settings.now()
        let since = now.addingTimeInterval(-settings.window)
        var stats = SessionDigestScanStats()
        var files: [String: SessionDigestFile] = [:]
        // When each file was last written, from a look taken after reading it.
        var lastWrite: [String: Date] = [:]

        func update(_ path: String, kind: SessionDigestFile.Kind, stamp: FileStamp) {
            stats.files += 1
            let old = input.files[path]
            if let old, old.kind == kind, old.stamp == stamp {
                files[path] = old
                lastWrite[path] = stamp.modified
                return
            }
            do {
                files[path] = try read(path, kind: kind, stamp: stamp, old: old?.kind == kind ? old : nil,
                                       growLimit: settings.growLimit, stats: &stats)
            } catch {
                stats.readErrors += 1
                if let old { files[path] = old }
            }
            let after = FileStamp.of(path)?.modified ?? stamp.modified
            lastWrite[path] = max(after, stamp.modified)
        }

        let claudeLogs = findClaudeLogs(settings.sources.claudeProjectsRoots, since: since)
        for log in claudeLogs { update(log.path, kind: .claude, stamp: log.stamp) }
        let range = CostUsageScanner.DayRange(since: since, until: now)
        var codexPaths: [String] = []
        for root in settings.sources.codexSessionsRoots {
            for url in CostUsageScanner.listCodexSessionFiles(root: root, range: range).files {
                guard let stamp = FileStamp.of(url.path), stamp.modified >= since else { continue }
                update(url.path, kind: .codex, stamp: stamp)
                codexPaths.append(url.path)
            }
        }

        var digests = claudeDigests(claudeLogs, files: files, lastWrite: lastWrite, settings: settings, now: now)
        digests += codexDigests(codexPaths.sorted(), files: files, lastWrite: lastWrite, settings: settings, now: now)
        digests.sort { ($0.lastActivity, $1.key) > ($1.lastActivity, $0.key) }
        var kept: [SessionDigest] = []
        var counts: [Bool: Int] = [:]
        for digest in digests {
            let automated = digest.origin == .automated
            guard counts[automated, default: 0] < settings.maxSessions else { continue }
            counts[automated, default: 0] += 1
            kept.append(digest)
        }
        return Output(files: files, digests: kept, stats: stats)
    }

    // MARK: - Reading a file

    private static func read(
        _ path: String, kind: SessionDigestFile.Kind, stamp: FileStamp, old: SessionDigestFile?,
        growLimit: UInt64, stats: inout SessionDigestScanStats
    ) throws -> SessionDigestFile {
        let url = URL(fileURLWithPath: path)
        var entry = SessionDigestFile(kind: kind, stamp: stamp)
        // The same file, only longer: what came before is still true.
        let sameFile = old.map { $0.stamp.inode == stamp.inode && stamp.size >= $0.stamp.size } ?? false
        let appendFrom: UInt64? = sameFile ? old?.readTo.flatMap { from in
            stamp.size >= from && stamp.size - from <= growLimit ? from : nil
        } : nil

        switch kind {
        case .claude:
            if sameFile, let head = old?.claudeHead, head.startedBy != nil {
                entry.claudeHead = head
            } else {
                entry.claudeHead = ClaudeLogHead.read(fileURL: url)
                stats.headReads += 1
            }
            if let from = appendFrom, let digest = old?.claude {
                var parser = ClaudeLogDigestParser(order: .oldestFirst, digest: digest)
                entry.readTo = try SessionLogTail.forward(url: url, from: from) { line in
                    parser.consume(line)
                    stats.appendedLines += 1
                }
                entry.claude = parser.digest
                stats.appendReads += 1
            } else {
                var parser = ClaudeLogDigestParser(order: .newestFirst, needsPrompt: entry.claudeHead?.startedBy != .automation)
                let result = try SessionLogTail.backward(url: url) { line in
                    parser.consume(line)
                    return parser.isSatisfied
                }
                var digest = parser.digest
                // A name given further back than the tail still holds.
                if sameFile, digest.title == nil { digest.title = old?.claude?.title }
                entry.claude = digest
                entry.readTo = result.completeEnd
                stats.tailReads += 1
            }

        case .codex:
            if sameFile, let old, old.codexHead != nil || old.notARollout {
                entry.codexHead = old.codexHead
                entry.notARollout = old.notARollout
            } else {
                stats.headReads += 1
                switch CodexLogHead.read(fileURL: url) {
                case .head(let head): entry.codexHead = head
                case .notARollout: entry.notARollout = true
                case .notYet: break
                }
            }
            guard let head = entry.codexHead else { return entry }
            let needsPrompt = head.startedBy != .automation
            if LogByteReader.isCompressed(url) {
                entry.codex = try CodexLogDigest.read(fileURL: url, needsPrompt: needsPrompt)
                stats.tailReads += 1
            } else if let from = appendFrom, let digest = old?.codex {
                var parser = CodexLogDigestParser(order: .oldestFirst, digest: digest)
                entry.readTo = try SessionLogTail.forward(url: url, from: from) { line in
                    parser.consume(line)
                    stats.appendedLines += 1
                }
                entry.codex = parser.digest
                stats.appendReads += 1
            } else {
                var parser = CodexLogDigestParser(order: .newestFirst, needsPrompt: needsPrompt)
                let result = try SessionLogTail.backward(url: url) { line in
                    parser.consume(line)
                    return parser.isSatisfied
                }
                entry.codex = parser.digest
                entry.readTo = result.completeEnd
                stats.tailReads += 1
            }
        }
        return entry
    }

    // MARK: - Claude

    /// Every transcript written since `since`, with its subagents' logs:
    /// `<root>/<directory>/<id>.jsonl`, and the `.jsonl` files under
    /// `<root>/<directory>/<id>/`.
    private static func findClaudeLogs(_ roots: [URL], since: Date) -> [ClaudeLog] {
        let fm = FileManager.default
        var logs: [ClaudeLog] = []
        var seen: Set<String> = []
        for root in roots {
            guard let directories = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for directory in directories.sorted() where !directory.hasPrefix(".") {
                let folder = root.appendingPathComponent(directory, isDirectory: true)
                guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
                let nameSet = Set(names)
                for name in names.sorted() where name.hasSuffix(".jsonl") {
                    let path = folder.appendingPathComponent(name, isDirectory: false).path
                    guard seen.insert(path).inserted,
                          let stamp = FileStamp.of(path), stamp.modified >= since else { continue }
                    let id = String(name.dropLast(".jsonl".count))
                    let key = CostUsageScanner.claudeSession(path: path, place: (directory, 2, root, name)).key
                    var subagents: [String] = []
                    if nameSet.contains(id),
                       let walker = fm.enumerator(atPath: folder.appendingPathComponent(id, isDirectory: true).path) {
                        for case let relative as String in walker where relative.hasSuffix(".jsonl") {
                            subagents.append(folder.appendingPathComponent(id, isDirectory: true)
                                .appendingPathComponent(relative, isDirectory: false).path)
                        }
                    }
                    logs.append(ClaudeLog(path: path, stamp: stamp, key: key, sessionId: id, directory: directory,
                                          subagentPaths: subagents.sorted()))
                }
            }
        }
        return logs
    }

    private static func claudeDigests(
        _ logs: [ClaudeLog], files: [String: SessionDigestFile], lastWrite: [String: Date],
        settings: SessionDigestIndex.Settings, now: Date
    ) -> [SessionDigest] {
        let liveFolder = settings.sources.claudeLiveFolder
        // The folder can be listed: a session with no live record has no
        // process. Otherwise nothing is known.
        let liveListed = (try? FileManager.default.contentsOfDirectory(atPath: liveFolder.path)) != nil
        let live = liveListed ? ClaudeLiveSessions.read(folder: liveFolder, processStart: settings.processStart) : [:]

        var digests: [SessionDigest] = []
        var heads: [ClaudeLogHead?] = []
        for log in logs {
            guard let file = files[log.path] else { continue }
            let digest = file.claude ?? ClaudeLogDigest()
            let head = file.claudeHead
            var written = lastWrite[log.path] ?? file.stamp.modified
            // A subagent still writing keeps its session working: only those
            // written in the last moments are read, to their last event.
            var subagentLast: Date?
            for path in log.subagentPaths {
                guard let stamp = FileStamp.of(path) else { continue }
                written = max(written, stamp.modified)
                guard now.timeIntervalSince(stamp.modified) < SessionStateClassifier.toolQuiet,
                      let at = lastSubagentEvent(path) else { continue }
                let clamped = min(at, stamp.modified)
                subagentLast = max(subagentLast ?? clamped, clamped)
            }
            let liveSession = live[log.sessionId]
            let process: SessionProcess = liveSession.map { .running($0.status) } ?? (liveListed ? .gone : .unknown)
            let result = SessionStateClassifier.classify(
                last: digest.lastEvent, subagentLast: subagentLast, process: process, lastWrite: written, now: now)

            var title: String?
            var titleSource: SessionDigest.TitleSource?
            if let name = liveSession?.name {
                (title, titleSource) = (name, .liveName)
            } else if let custom = digest.title {
                (title, titleSource) = (custom, .customTitle)
            } else if let first = head?.firstPrompt {
                (title, titleSource) = (first, .firstPrompt)
            }

            let origin: SessionDigest.Origin
            if head?.startedBy == .automation {
                origin = .automated
            } else {
                switch liveSession?.entrypoint ?? digest.entrypoint {
                case "claude-desktop": origin = .desktop
                case "cli": origin = .terminal
                default: origin = .unknown
                }
            }

            digests.append(SessionDigest(
                key: log.key, aliasKeys: [], tool: .claude, sessionId: log.sessionId,
                hostSessionId: liveSession?.hostSessionId,
                title: title, titleSource: titleSource,
                cwd: liveSession?.cwd ?? digest.cwd ?? head?.firstCwd, originalCwd: head?.firstCwd,
                branch: digest.branch,
                lastUserInput: digest.lastPrompt, lastAssistantText: digest.lastAssistantText,
                compactSummaryHead: digest.compactSummaryHead, prURL: digest.prURL,
                state: result.state, stateSince: result.since,
                lastActivity: min(digest.lastEvent?.at ?? written, written, now),
                contextTokens: digest.contextTokens, contextWindow: nil,
                origin: origin, logPaths: [log.path]))
            heads.append(head)
        }
        return mergeContinuations(digests, heads: heads, directories: logs.filter { files[$0.path] != nil }.map(\.directory))
    }

    /// The time of a subagent log's last event, read from its tail.
    private static func lastSubagentEvent(_ path: String) -> Date? {
        var parser = ClaudeLogDigestParser(order: .newestFirst, needsPrompt: false)
        _ = try? SessionLogTail.backward(url: URL(fileURLWithPath: path)) { line in
            parser.consume(line)
            return parser.digest.lastEvent != nil
        }
        return parser.digest.lastEvent?.at
    }

    /// Folds each session that a later one continued (`derived-from`, a
    /// `/clear` or a session opened again) into the newest session of its
    /// chain: its key goes into `aliasKeys`, its log into `logPaths`.
    private static func mergeContinuations(
        _ digests: [SessionDigest], heads: [ClaudeLogHead?], directories: [String]
    ) -> [SessionDigest] {
        var bySessionId: [String: [Int]] = [:]
        for (index, digest) in digests.enumerated() { bySessionId[digest.sessionId, default: []].append(index) }
        // The session that continued each one; the newest wins when two did.
        var continuedBy: [Int: Int] = [:]
        for (index, head) in heads.enumerated() {
            for id in head?.derivedFrom ?? [] {
                guard let candidates = bySessionId[id] else { continue }
                let earlier = candidates.first { directories[$0] == directories[index] } ?? candidates[0]
                guard earlier != index else { continue }
                if let kept = continuedBy[earlier], digests[kept].lastActivity >= digests[index].lastActivity { continue }
                continuedBy[earlier] = index
            }
        }
        guard !continuedBy.isEmpty else { return digests }
        var merged = digests
        var folded: Set<Int> = []
        for earlier in continuedBy.keys.sorted() {
            var newest = earlier
            var visited: Set<Int> = [earlier]
            var loops = false
            while let next = continuedBy[newest] {
                guard visited.insert(next).inserted else { loops = true; break }
                newest = next
            }
            // Logs that name each other: neither is folded.
            guard !loops else { continue }
            merged[newest].aliasKeys.append(digests[earlier].key)
            merged[newest].logPaths.append(contentsOf: digests[earlier].logPaths)
            folded.insert(earlier)
        }
        return merged.indices.filter { !folded.contains($0) }.map { index in
            var digest = merged[index]
            digest.aliasKeys.sort()
            digest.logPaths = [digest.logPaths[0]] + digest.logPaths.dropFirst().sorted()
            return digest
        }
    }

    // MARK: - Codex

    private static func codexDigests(
        _ paths: [String], files: [String: SessionDigestFile], lastWrite: [String: Date],
        settings: SessionDigestIndex.Settings, now: Date
    ) -> [SessionDigest] {
        var groups: [String: [String]] = [:]
        for path in paths {
            guard let head = files[path]?.codexHead else { continue }
            let key = (head.sessionId ?? head.threadId).map { "codex:" + $0 } ?? "codex-file:" + path
            groups[key, default: []].append(path)
        }
        let names = settings.sources.codexSessionIndex.map(CodexSessionIndex.read) ?? [:]

        var digests: [SessionDigest] = []
        for (key, members) in groups {
            func written(_ path: String) -> Date { lastWrite[path] ?? files[path]?.stamp.modified ?? .distantPast }
            func head(_ path: String) -> CodexLogHead? { files[path]?.codexHead }
            // The conversation's own rollout (a copy may be in both
            // folders), else the newest file of the group.
            let own = members.filter { head($0)?.threadId != nil && head($0)?.threadId == head($0)?.sessionId }
            guard let main = (own.isEmpty ? members : own).max(by: { (written($0), $1) < (written($1), $0) }),
                  let mainHead = head(main)
            else { continue }
            let digest = files[main]?.codex ?? CodexLogDigest()
            let lastWritten = members.map(written).max() ?? written(main)
            let subagentLast = members.filter { head($0)?.threadId != mainHead.threadId }
                .compactMap { path in files[path]?.codex?.lastEvent.map { min($0.at, written(path)) } }
                .max()
            let result = SessionStateClassifier.classify(
                last: digest.lastEvent, subagentLast: subagentLast, process: .unknown, lastWrite: lastWritten, now: now)

            let origin: SessionDigest.Origin
            if mainHead.startedBy == .automation {
                origin = .automated
            } else if mainHead.originator?.lowercased().contains("desktop") == true {
                origin = .desktop
            } else if mainHead.source == "cli" {
                origin = .terminal
            } else {
                origin = .unknown
            }
            let name = mainHead.threadId.flatMap { names[$0] }

            digests.append(SessionDigest(
                key: key, aliasKeys: [], tool: .codex,
                sessionId: mainHead.sessionId ?? mainHead.threadId ?? URL(fileURLWithPath: main).lastPathComponent,
                hostSessionId: nil,
                title: name, titleSource: name == nil ? nil : .threadName,
                cwd: mainHead.cwd, originalCwd: mainHead.cwd, branch: mainHead.branch,
                lastUserInput: digest.lastPrompt, lastAssistantText: digest.lastAssistantText,
                compactSummaryHead: nil, prURL: nil,
                state: result.state, stateSince: result.since,
                lastActivity: min(digest.lastEvent?.at ?? lastWritten, lastWritten, now),
                contextTokens: digest.contextTokens, contextWindow: digest.contextWindow ?? mainHead.contextWindow,
                origin: origin, logPaths: [main] + members.filter { $0 != main }.sorted()))
        }
        return digests
    }
}
#endif
