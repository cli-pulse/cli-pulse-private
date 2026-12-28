#if os(macOS)
import Darwin
import Foundation

/// The folders the session digest reads (1.66).
struct SessionDigestSources: Equatable, Sendable {
    var claudeProjectsRoots: [URL]
    /// Codex's `sessions/` and `archived_sessions/`.
    var codexSessionsRoots: [URL]
    /// Codex's `session_index.jsonl`: its names for threads.
    var codexSessionIndex: URL?

    /// The folders the usage panel reads (`$CODEX_HOME` included;
    /// `$CLAUDE_CONFIG_DIR` is not read).
    static func standard() -> SessionDigestSources {
        let options = CostUsageScanner.Options()
        let codex = CostUsageScanner.codexSessionsRoots(options: options)
        return SessionDigestSources(
            claudeProjectsRoots: CostUsageScanner.defaultClaudeProjectsRoots(options: options),
            codexSessionsRoots: codex,
            codexSessionIndex: codex.first?.deletingLastPathComponent()
                .appendingPathComponent("session_index.jsonl", isDirectory: false))
    }

    /// `<config>/sessions/`, beside `<config>/projects/`: the live records of
    /// the Claude processes that write to that projects folder.
    static func claudeLiveFolder(forProjectsRoot root: URL) -> URL {
        root.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true)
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
    var codexIndexReads = 0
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
///   what a launch finds older is read on from where the cache stops. A
///   build of the app that is not the one that wrote it reads every log
///   again, so a fixed reader is not undone by what it cached. `clear()`
///   removes it.
///
/// Reads nothing until `start()`, which does nothing outside the main app
/// (`BookmarkManager.Role`). The Mac app starts it at launch
/// (`SessionDigestFeed`); it runs while the notebook is on.
actor SessionDigestIndex {
    static let window: TimeInterval = 30 * 86_400
    static let maxSessions = 500
    /// The most appended bytes read on from where the last read stopped; past
    /// it the tail is read again instead.
    static let growLimit: UInt64 = UInt64(SessionLogTail.tailCap)
    static let saveInterval: TimeInterval = 30
    static let cacheVersion = 1
    static var cacheFileName: String { "v\(cacheVersion).json" }
    static var appBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }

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
        var build = SessionDigestIndex.appBuild
        var now: @Sendable () -> Date = { Date() }
        var processStart: @Sendable (Int32) -> Int? = { ClaudeLiveSessions.systemProcessStart($0) }
        var parentName: @Sendable (Int32) -> String? = { ClaudeLiveSessions.systemParentName($0) }
    }

    private let settings: Settings
    private(set) var digests: [SessionDigest] = []
    private(set) var lastScanStats = SessionDigestScanStats()
    private var files: [String: SessionDigestFile] = [:]
    private var codexNames: SessionDigestScan.CodexNames?
    /// What this run of CLI Pulse saw of each Claude session's process (by its
    /// log's key). In memory only.
    private var processes: [String: SessionDigestScan.SeenProcess] = [:]
    /// Folders whose grant was taken back (`canonicalKey`): nothing under
    /// them is read.
    private var forgotten: Set<String> = []
    /// Whether `files` changed since the cache was written, and when it was.
    private var unsaved = false
    private var savedAt: Date?
    private var isActive = false
    /// Raised by `stopScan()`: a scan that began before it is thrown away.
    private var generation = 0
    private var isScanning = false
    private var scanAgain = false
    /// The scan running now: cancelled when what it reads will be thrown away.
    private var scan: Task<SessionDigestScan.Output, Never>?
    /// The logs the last scan found. nil: the next scan lists every folder.
    private var listing: SessionDigestScan.Listing?
    /// A scan has been kept since `start()`: an empty list means no sessions,
    /// not "not read yet".
    private var scanned = false
    /// What the next scan reads: everything, or only these paths.
    private var pendingFull = false
    private var pendingChanged: Set<String> = []
    private var subscribers: [UUID: AsyncStream<Update>.Continuation] = [:]
    private var beforeCommit: (@Sendable () async -> Void)?

    init(settings: Settings) {
        self.settings = settings
    }

    /// Starts keeping digests, from the disk cache first. Does nothing in the
    /// LoginItem helper, which may not open the folder grants.
    func start(role: BookmarkManager.Role = .of(bundleIdentifier: Bundle.main.bundleIdentifier)) {
        guard role == .owner else { return }
        // Started again after a stop: what it holds was not watched since,
        // so it counts as read only once the next scan is kept.
        scanned = false
        guard !isActive else { return }
        isActive = true
        files = settings.cacheDirectory.flatMap { Self.loadCache(in: $0, build: settings.build) } ?? [:]
    }

    /// What `updates()` hands out.
    struct Update: Equatable, Sendable {
        var digests: [SessionDigest]
        /// A scan has been kept since `start()`.
        var scanned: Bool
    }

    /// Every digest, each time they change, and once when the first scan is
    /// kept even if it found none.
    func updates() -> AsyncStream<Update> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        continuation.yield(Update(digests: digests, scanned: scanned))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    /// Tests: what runs between a scan and keeping its result.
    func setBeforeCommit(_ hook: (@Sendable () async -> Void)?) { beforeCommit = hook }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    /// Lists every folder again, reads what changed and builds the digests
    /// again. A call while a scan runs makes that scan run once more when it
    /// ends.
    ///
    /// States also change with time alone (`SessionStateClassifier`): the
    /// caller refreshes on a timer too, not only when a log changes.
    func refresh() async {
        await refresh(changed: nil)
    }

    /// Reads only `changed`, the paths a file watcher saw change, and builds
    /// the digests again; every folder is listed again only when the last
    /// scan's listing is gone. An empty set reads nothing: the states move on
    /// with the time. nil: `refresh()`.
    func refresh(changed: Set<String>?) async {
        guard isActive else { return }
        if let changed { pendingChanged.formUnion(changed) } else { pendingFull = true }
        if isScanning {
            scanAgain = true
            return
        }
        isScanning = true
        repeat {
            scanAgain = false
            let full = pendingFull || listing == nil
            let changed = pendingChanged
            pendingFull = false
            pendingChanged = []
            let started = generation
            let input = SessionDigestScan.Input(settings: settings, files: files, codexNames: codexNames, processes: processes,
                                                forgotten: forgotten, listing: full ? nil : listing, changed: full ? nil : changed)
            let scan = Task.detached(priority: .utility) { SessionDigestScan.run(input) }
            self.scan = scan
            let output = await scan.value
            self.scan = nil
            if let beforeCommit { await beforeCommit() }
            // Cleared, or a grant taken back, while it ran: what it read is
            // not kept, and after a grant taken back what it was asked to
            // read goes to the next scan.
            guard started == generation, isActive else {
                if isActive {
                    pendingChanged.formUnion(changed)
                    if full { pendingFull = true }
                }
                continue
            }
            if output.files != files {
                files = output.files
                unsaved = true
            }
            listing = output.listing
            codexNames = output.codexNames
            processes = output.processes
            lastScanStats = output.stats
            let first = !scanned
            scanned = true
            if output.digests != digests || first { publish(output.digests) }
            saveIfDue()
        } while scanAgain && isActive
        isScanning = false
    }

    /// Stops the scan running now, for a stop that keeps the index: nothing it
    /// read is kept, and the next scan reads what it was asked to.
    func stopScan() {
        generation += 1
        scanAgain = false
        scan?.cancel()
    }

    /// Forgets everything, in memory and on disk, and reads nothing until
    /// `start()`. For the notebook switched off, a sign-out, log reading
    /// declined.
    func clear() {
        stopScan()
        isActive = false
        pendingFull = false
        pendingChanged = []
        files = [:]
        listing = nil
        codexNames = nil
        processes = [:]
        unsaved = false
        savedAt = nil
        scanned = false
        publish([])
        if let directory = settings.cacheDirectory {
            Self.removeCache(at: directory)
        }
    }

    /// Forgets the sessions under `root`, whose folder grant was taken back,
    /// and reads nothing under it until `allow(root:)`. Paths are compared
    /// with their links resolved (`canonicalKey`, as grants are stored): a
    /// log may have been found through a linked folder (`$CODEX_HOME`), or
    /// as `/private/var/…`.
    func forget(root: URL) {
        let key = BookmarkManager.canonicalKey(forPath: root.path)
        // Already forgotten (grants are applied again at each change).
        guard forgotten.insert(key).inserted else { return }
        // A scan running now may have read it. The caller refreshes next.
        stopScan()
        codexNames = nil
        let prefix = key + "/"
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

    /// A folder granted again: it is read from the next scan.
    func allow(root: URL) {
        guard forgotten.remove(BookmarkManager.canonicalKey(forPath: root.path)) != nil else { return }
        listing = nil
    }

    private func saveIfDue() {
        guard unsaved, isActive, let directory = settings.cacheDirectory else { return }
        let now = settings.now()
        if let savedAt, now.timeIntervalSince(savedAt) < settings.saveInterval, now >= savedAt { return }
        Self.saveCache(files, in: directory, build: settings.build)
        unsaved = false
        savedAt = now
    }

    private func publish(_ new: [SessionDigest]) {
        digests = new
        for continuation in subscribers.values { continuation.yield(Update(digests: new, scanned: scanned)) }
    }

    // MARK: - Disk cache

    private struct CacheFile: Codable {
        var version: Int
        /// The app build that wrote it (`CFBundleVersion`).
        var build: String
        var files: [String: SessionDigestFile]
    }

    /// The cached files, after removing the cache's other files in
    /// `directory` (an older version's, a temporary file left by a crash).
    /// nil when there is none, it cannot be read, or another build wrote it.
    static func loadCache(in directory: URL, build: String = appBuild) -> [String: SessionDigestFile]? {
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
            for name in names where name != cacheFileName
                && (name.hasPrefix("v") || name.hasPrefix(".v")) && name.contains(".json") {
                try? fm.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(cacheFileName)),
              let cache = try? JSONDecoder().decode(CacheFile.self, from: data),
              cache.version == cacheVersion, cache.build == build
        else { return nil }
        return cache.files
    }

    /// Writes the cache: a 0600 temporary file in the same directory, renamed
    /// over the old one. (`Data.write(options: .atomic)` creates its file
    /// with the process's umask, 0644.)
    static func saveCache(_ files: [String: SessionDigestFile], in directory: URL, build: String = appBuild) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)

            let data = try JSONEncoder().encode(CacheFile(version: cacheVersion, build: build, files: files))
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
/// index's actor. Cancelled, it opens no further log; what it returns then is
/// not kept.
enum SessionDigestScan {
    /// Codex's names for its threads, and the index file they were read from.
    struct CodexNames: Equatable, Sendable {
        var stamp: FileStamp
        var names: [String: String]
    }

    /// The logs a scan found: where a scan of changed paths starts.
    struct Listing: Sendable {
        fileprivate var claude: [ClaudeLog]
        fileprivate var codex: [String]
        /// Each Codex log by its path with links resolved, as a file watcher
        /// reports it.
        fileprivate var codexByCanonicalPath: [String: String]
    }

    /// The process a Claude session's last event was seen with.
    struct SeenProcess: Equatable, Sendable {
        var process: ClaudeLiveSession
        /// As its log dates it.
        var lastEvent: SessionEventAt?
        /// Nobody waits for an answer to `lastEvent` any more: the terminal
        /// that ended that turn left the session. Opened again in a terminal,
        /// it stays so until the next event.
        var askerIsGone: Bool
        /// `process` no longer ran the session then: a later event is not its.
        var hasLeft = false
    }

    struct Input: Sendable {
        var settings: SessionDigestIndex.Settings
        var files: [String: SessionDigestFile]
        var codexNames: CodexNames?
        /// What the last scan knew of each Claude session's process, by its log's key.
        var processes: [String: SeenProcess] = [:]
        var forgotten: Set<String> = []
        /// With `changed`: only those paths are looked at.
        var listing: Listing?
        var changed: Set<String>?
    }

    struct Output: Sendable {
        var files: [String: SessionDigestFile]
        var listing: Listing
        var codexNames: CodexNames?
        /// `Input.processes` for the logs found, with what this scan saw.
        var processes: [String: SeenProcess]
        var digests: [SessionDigest]
        var stats: SessionDigestScanStats
    }

    /// A Claude transcript found: the session's key and folder.
    fileprivate struct ClaudeLog {
        var root: URL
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
            guard !Task.isCancelled else { return }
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

        // Nothing under a folder whose grant was taken back is read.
        func allowed(_ url: URL) -> Bool {
            guard !input.forgotten.isEmpty else { return true }
            let key = BookmarkManager.canonicalKey(forPath: url.path)
            return !input.forgotten.contains { key == $0 || key.hasPrefix($0 + "/") }
        }

        // A folder named twice (a linked config folder) is read once.
        func distinct(_ roots: [URL]) -> [URL] {
            var seen: Set<String> = []
            return roots.filter { seen.insert(BookmarkManager.canonicalKey(forPath: $0.path)).inserted }
        }
        let claudeRoots = distinct(settings.sources.claudeProjectsRoots.filter(allowed))
        let codexRoots = distinct(settings.sources.codexSessionsRoots.filter(allowed))
        var claudeLogs: [ClaudeLog]
        var codexPaths: [String] = []
        func listCodex() {
            codexPaths = []
            guard !Task.isCancelled else { return }
            let range = CostUsageScanner.DayRange(since: since, until: now)
            for root in codexRoots {
                for url in CostUsageScanner.listCodexSessionFiles(root: root, range: range).files {
                    guard let stamp = FileStamp.of(url.path), stamp.modified >= since else { continue }
                    update(url.path, kind: .codex, stamp: stamp)
                    codexPaths.append(url.path)
                }
            }
        }

        if let changed = input.changed, let listing = input.listing {
            // Only what changed is looked at; the rest is as the last scan
            // left it.
            claudeLogs = listing.claude
            codexPaths = listing.codex
            files = input.files
            var relistCodex = false
            for path in changed.sorted() {
                switch locate(path, claudeRoots: claudeRoots, codexRoots: codexRoots) {
                case .claudeLog(let root, let directory, let name):
                    let log = claudeLog(root: root, directory: directory, name: name, since: since, now: now)
                    let path = log?.path ?? root.appendingPathComponent(directory, isDirectory: true)
                        .appendingPathComponent(name, isDirectory: false).path
                    claudeLogs.removeAll { $0.path == path }
                    files[path] = nil
                    if let log {
                        claudeLogs.append(log)
                        update(log.path, kind: .claude, stamp: log.stamp)
                    }
                case .claudeSubagents(let root, let directory, let sessionId):
                    guard let index = claudeLogs.firstIndex(where: {
                        $0.root == root && $0.directory == directory && $0.sessionId == sessionId
                    }) else { continue }
                    let session = root.appendingPathComponent(directory, isDirectory: true)
                        .appendingPathComponent(sessionId, isDirectory: true)
                    claudeLogs[index].subagentPaths = subagentLogs(session, modified: claudeLogs[index].stamp.modified, now: now)
                case .codex(let canonical):
                    // A log not listed yet, or one archived (`.jsonl` to
                    // `.jsonl.zst`): the folders are listed again.
                    guard let known = listing.codexByCanonicalPath[canonical],
                          let stamp = FileStamp.of(known), stamp.modified >= since
                    else {
                        relistCodex = true
                        continue
                    }
                    update(known, kind: .codex, stamp: stamp)
                case nil:
                    continue
                }
            }
            if relistCodex { listCodex() }
            // What the window has left behind.
            let rootOrder = Dictionary(claudeRoots.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            claudeLogs = claudeLogs
                .filter { (files[$0.path]?.stamp.modified ?? .distantPast) >= since }
                .sorted { (rootOrder[$0.root] ?? 0, $0.directory, $0.path) < (rootOrder[$1.root] ?? 0, $1.directory, $1.path) }
            codexPaths = codexPaths.filter { (files[$0]?.stamp.modified ?? .distantPast) >= since }
            let kept = Set(claudeLogs.map(\.path)).union(codexPaths)
            files = files.filter { kept.contains($0.key) }
        } else {
            claudeLogs = findClaudeLogs(claudeRoots, since: since, now: now)
            for log in claudeLogs { update(log.path, kind: .claude, stamp: log.stamp) }
            listCodex()
        }

        guard !Task.isCancelled else {
            return Output(files: files, listing: Listing(claude: [], codex: [], codexByCanonicalPath: [:]),
                          processes: input.processes, digests: [], stats: stats)
        }

        var codexNames: CodexNames?
        if let index = settings.sources.codexSessionIndex, allowed(index), let stamp = FileStamp.of(index.path) {
            if let old = input.codexNames, old.stamp == stamp {
                codexNames = old
            } else {
                codexNames = CodexNames(stamp: stamp, names: CodexSessionIndex.read(fileURL: index))
                stats.codexIndexReads += 1
            }
        }

        var (digests, processes) = claudeDigests(
            claudeLogs, files: files, lastWrite: lastWrite, processes: input.processes, settings: settings, now: now)
        digests += codexDigests(codexPaths.sorted(), files: files, lastWrite: lastWrite,
                                names: codexNames?.names ?? [:], now: now)
        digests.sort { ($0.lastActivity, $1.key) > ($1.lastActivity, $0.key) }
        var kept: [SessionDigest] = []
        var counts: [Bool: Int] = [:]
        for digest in digests {
            let automated = digest.origin == .automated
            guard counts[automated, default: 0] < settings.maxSessions else { continue }
            counts[automated, default: 0] += 1
            kept.append(digest)
        }
        var codexByCanonicalPath: [String: String] = [:]
        if let changed = input.changed, let listing = input.listing, changed.isEmpty || codexPaths == listing.codex {
            codexByCanonicalPath = listing.codexByCanonicalPath
        } else {
            for path in codexPaths { codexByCanonicalPath[canonicalPath(path)] = path }
        }
        let listing = Listing(claude: claudeLogs, codex: codexPaths, codexByCanonicalPath: codexByCanonicalPath)
        return Output(files: files, listing: listing, codexNames: codexNames, processes: processes, digests: kept, stats: stats)
    }

    // MARK: - Reading a file

    private static func read(
        _ path: String, kind: SessionDigestFile.Kind, stamp: FileStamp, old: SessionDigestFile?,
        growLimit: UInt64, stats: inout SessionDigestScanStats
    ) throws -> SessionDigestFile {
        let url = URL(fileURLWithPath: path)
        var entry = SessionDigestFile(kind: kind, stamp: stamp)
        // The same file, only longer: what came before is still true. One
        // written again without growing was rewritten in place, and one
        // rewritten longer no longer ends a line where the last read stopped.
        let sameFile = old.map { old in
            old.stamp.inode == stamp.inode && stamp.size > old.stamp.size
                && (old.readTo.map { endsLine(path, at: $0) } ?? true)
        } ?? false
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
                // A name given further back than the tail still holds, and so
                // does a sign that a person typed in the session (`lastPrompt`,
                // which decides whether a run is unattended).
                if sameFile, digest.title == nil { digest.title = old?.claude?.title }
                if sameFile, digest.lastPrompt == nil { digest.lastPrompt = old?.claude?.lastPrompt }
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
            // Looked for again only while the file was shorter than what is
            // looked through, or could not be read at all.
            if needsPrompt, head.firstPrompt == nil,
               !sameFile || old?.codexHead == nil || (old?.stamp.size ?? 0) < UInt64(CodexLogHead.promptReadLimit) {
                entry.codexHead?.firstPrompt = CodexLogHead.firstPrompt(fileURL: url)
            }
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

    /// Whether the byte before `offset` is a newline.
    private static func endsLine(_ path: String, at offset: UInt64) -> Bool {
        guard offset > 0 else { return true }
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var byte: UInt8 = 0
        return pread(descriptor, &byte, 1, off_t(offset - 1)) == 1 && byte == 0x0A
    }

    /// A path with its folder's links resolved (`canonicalKey`), also for a
    /// file that is gone.
    private static func canonicalPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return BookmarkManager.canonicalKey(forPath: url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
    }

    /// What a changed path is, under the folders a scan reads.
    private enum Change {
        case claudeLog(root: URL, directory: String, name: String)
        case claudeSubagents(root: URL, directory: String, sessionId: String)
        case codex(canonicalPath: String)
    }

    private static func locate(_ path: String, claudeRoots: [URL], codexRoots: [URL]) -> Change? {
        let key = canonicalPath(path)
        func parts(under root: URL) -> [String]? {
            let prefix = BookmarkManager.canonicalKey(forPath: root.path) + "/"
            // A folder removed with its log keeps `/private`: links are
            // resolved only on paths that exist.
            let found = key.hasPrefix(prefix) ? key
                : key.hasPrefix("/private" + prefix) ? String(key.dropFirst("/private".count)) : nil
            guard let found else { return nil }
            return found.dropFirst(prefix.count).split(separator: "/").map(String.init)
        }
        for root in claudeRoots {
            guard let parts = parts(under: root) else { continue }
            guard parts.count >= 2, !parts[0].hasPrefix("."), parts[parts.count - 1].hasSuffix(".jsonl") else { return nil }
            if parts.count == 2 { return .claudeLog(root: root, directory: parts[0], name: parts[1]) }
            if parts.count >= 4, parts[2] == "subagents" {
                return .claudeSubagents(root: root, directory: parts[0], sessionId: parts[1])
            }
            return nil
        }
        for root in codexRoots {
            guard let parts = parts(under: root), let name = parts.last?.lowercased() else { continue }
            guard !name.hasPrefix("."), name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") else { return nil }
            return .codex(canonicalPath: key)
        }
        return nil
    }

    // MARK: - Claude

    /// Every transcript written since `since`, with its subagents' logs.
    private static func findClaudeLogs(_ roots: [URL], since: Date, now: Date) -> [ClaudeLog] {
        let fm = FileManager.default
        var logs: [ClaudeLog] = []
        var seen: Set<String> = []
        for root in roots {
            guard let directories = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for directory in directories.sorted() where !directory.hasPrefix(".") && !Task.isCancelled {
                let folder = root.appendingPathComponent(directory, isDirectory: true)
                guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
                for name in names.sorted() where name.hasSuffix(".jsonl") && !Task.isCancelled {
                    guard let log = claudeLog(root: root, directory: directory, name: name, since: since, now: now),
                          seen.insert(log.path).inserted else { continue }
                    logs.append(log)
                }
            }
        }
        return logs
    }

    /// The transcript `<root>/<directory>/<name>` when it was written since
    /// `since`, with its subagents' logs.
    private static func claudeLog(root: URL, directory: String, name: String, since: Date, now: Date) -> ClaudeLog? {
        let folder = root.appendingPathComponent(directory, isDirectory: true)
        let path = folder.appendingPathComponent(name, isDirectory: false).path
        guard let stamp = FileStamp.of(path), stamp.modified >= since else { return nil }
        let id = String(name.dropLast(".jsonl".count))
        let key = CostUsageScanner.claudeSession(path: path, place: (directory, 2, root, name)).key
        return ClaudeLog(root: root, path: path, stamp: stamp, key: key, sessionId: id, directory: directory,
                         subagentPaths: subagentLogs(folder.appendingPathComponent(id, isDirectory: true),
                                                     modified: stamp.modified, now: now))
    }

    /// The `.jsonl` files under `<session>/subagents/` (subagents' and
    /// workflows' logs), looked for only when the transcript was written in
    /// the last `endedAfter`: an older session is ended whatever its subagents
    /// do. (The session folder also holds tool results, images and scripts,
    /// thousands of files on a busy Mac.)
    private static func subagentLogs(_ session: URL, modified: Date, now: Date) -> [String] {
        guard now.timeIntervalSince(modified) < SessionStateClassifier.endedAfter else { return [] }
        let folder = session.appendingPathComponent("subagents", isDirectory: true)
        guard let walker = FileManager.default.enumerator(atPath: folder.path) else { return [] }
        var paths: [String] = []
        for case let relative as String in walker where relative.hasSuffix(".jsonl") {
            paths.append(folder.appendingPathComponent(relative, isDirectory: false).path)
        }
        return paths.sorted()
    }

    private static func claudeDigests(
        _ logs: [ClaudeLog], files: [String: SessionDigestFile], lastWrite: [String: Date],
        processes: [String: SeenProcess], settings: SessionDigestIndex.Settings, now: Date
    ) -> (digests: [SessionDigest], processes: [String: SeenProcess]) {
        // The live records of each projects folder's processes, when their
        // folder can be listed: a session with no record there has no
        // process. Otherwise nothing is known.
        var live: [URL: [String: [ClaudeLiveSession]]] = [:]
        for root in Set(logs.map(\.root)) {
            let folder = SessionDigestSources.claudeLiveFolder(forProjectsRoot: root)
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil else { continue }
            live[root] = ClaudeLiveSessions.read(folder: folder, processStart: settings.processStart)
        }

        var digests: [SessionDigest] = []
        var seen: [String: SeenProcess] = [:]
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
                guard !Task.isCancelled, let stamp = FileStamp.of(path) else { continue }
                written = max(written, stamp.modified)
                guard now.timeIntervalSince(stamp.modified) < SessionStateClassifier.toolQuiet,
                      let at = lastSubagentEvent(path) else { continue }
                let clamped = min(at, stamp.modified)
                subagentLast = max(subagentLast ?? clamped, clamped)
            }
            seen[log.key] = seenProcess(
                log.sessionId, lastEvent: digest.lastEvent, latest: min(written, now), before: processes[log.key],
                live: live[log.root] ?? [:], processStart: settings.processStart)
            let liveSession = speaker(live[log.root]?[log.sessionId] ?? [], seen: seen[log.key], latest: min(written, now))
            let process: SessionProcess = liveSession.map { .running($0.status) } ?? (live[log.root] != nil ? .gone : .unknown)
            // Unattended: started by automation, no sign of a person in what
            // was read (`lastPrompt`: a prompt they typed, or the
            // `last-prompt` record Claude Code writes for one), and Claude's
            // live records say no process runs it. With those records unreadable, a person may
            // still be in it. Measured 2026-12-08: no automated log had a
            // `last-prompt` record, and the short read automated logs get saw
            // a person's prompt or that record in 91 of 107 sessions a person
            // started. Reading back to the newest prompt instead would read
            // about 1 MB of each automated log.
            let unattended = head?.startedBy == .automation && digest.lastPrompt == nil && process == .gone
            let result = SessionStateClassifier.classify(
                last: digest.lastEvent, subagentLast: subagentLast, process: process,
                unattendedRun: unattended, askerIsGone: seen[log.key]?.askerIsGone ?? false, lastWrite: written, now: now)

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
                title: title, titleSource: titleSource, firstPrompt: head?.firstPrompt,
                cwd: liveSession?.cwd ?? digest.cwd ?? head?.firstCwd, originalCwd: head?.firstCwd,
                branch: digest.branch,
                lastUserInput: digest.lastPrompt, lastAssistantText: digest.lastAssistantText,
                compactSummaryHead: digest.compactSummaryHead, prURL: digest.prURL,
                state: result.state, stateSince: result.since, waitReason: result.waitReason,
                lastActivity: min(digest.lastEvent?.at ?? written, written, now),
                contextTokens: digest.contextTokens, contextWindow: nil,
                origin: origin,
                startedByHelper: liveSession.map { settings.parentName($0.pid) == ClaudeLiveSessions.helperName } ?? false,
                logPaths: [log.path]))
            heads.append(head)
        }
        return (mergeContinuations(digests, heads: heads, directories: logs.filter { files[$0.path] != nil }.map(\.directory)), seen)
    }

    /// The process that runs a session, or ran it when it was last looked at,
    /// and whether anybody still waits there for an answer to its last event.
    ///
    /// A terminal that was closed waits for nobody. Only a process seen
    /// running this session on this Mac tells: no record at all is also a log
    /// synced from another Mac. The kernel says whether it still runs: a
    /// killed one leaves its record behind. In the Claude app, in an editor
    /// and in the background a session waits on without its process.
    ///
    /// - Parameters:
    ///   - latest: the latest an event can be, as in `classify`.
    ///   - live: the live records beside the session's projects folder.
    private static func seenProcess(
        _ sessionId: String, lastEvent: SessionEventAt?, latest: Date, before: SeenProcess?,
        live: [String: [ClaudeLiveSession]], processStart: ClaudeLiveSessions.ProcessStart
    ) -> SeenProcess? {
        let running = live[sessionId] ?? []
        guard let current = running.first ?? before?.process else { return nil }
        func left(_ process: ClaudeLiveSession) -> Bool {
            processStart(process.pid) != process.start
                || live.contains { id, others in id != sessionId && others.contains { $0.pid == process.pid } }
        }
        if let before, before.lastEvent == lastEvent {
            // Still in its terminal, whoever else opened the session.
            if before.process.isTerminal, !before.askerIsGone, !left(before.process) { return before }
            // It left, or was no terminal. A terminal that runs the session now
            // ended no turn yet.
            return SeenProcess(
                process: current, lastEvent: lastEvent, askerIsGone: current.isTerminal, hasLeft: left(current))
        }
        if running.isEmpty {
            let gone = left(current)
            // One that had left before did not write this event. Whoever did
            // was not seen, and may be a terminal that waits.
            guard before?.hasLeft == false, current.isTerminal || !gone else { return nil }
            return SeenProcess(process: current, lastEvent: lastEvent, askerIsGone: gone, hasLeft: gone)
        }
        // A process opened after the turn did not end it. Of the others it is
        // the one whose status changed next (for an interruption: nearest to
        // it), or one still at work: its hooks run.
        // The app's turn is no terminal's.
        let at = lastEvent.map { min($0.at, latest) } ?? .distantPast
        let able = running.filter { Date(timeIntervalSince1970: TimeInterval($0.start)) <= at }
        let since = at.addingTimeInterval(-statusLead(lastEvent))
        let ended = able.filter { $0.status.since >= since }
            .min { abs($0.status.since.timeIntervalSince(at)) < abs($1.status.since.timeIntervalSince(at)) }
            ?? able.first { $0.status.status == .busy } ?? able.first(where: \.isTerminal)
        let asker = ended.flatMap { $0.isTerminal ? $0 : nil }
        return SeenProcess(process: asker ?? current, lastEvent: lastEvent, askerIsGone: asker == nil && current.isTerminal)
    }

    /// The process whose status counts for the session: the first, or the
    /// terminal that ended the last turn where the first one's status is older.
    /// A terminal left at a prompt, or stopped at work, does not hide the turns
    /// that end in another.
    private static func speaker(
        _ running: [ClaudeLiveSession], seen: SeenProcess?, latest: Date
    ) -> ClaudeLiveSession? {
        guard let first = running.first, let seen, let last = seen.lastEvent,
              [.turnEnded, .askedUser, .interrupted, .failed].contains(last.event) else { return running.first }
        let at = min(last.at, latest).addingTimeInterval(-statusLead(last))
        guard first.status.since < at else { return first }
        return running.first { $0.pid == seen.process.pid && $0.status.since >= at } ?? first
    }

    /// How long before an event the status that goes with it can have changed.
    /// Claude Code usually dates an interruption after the status (by up to
    /// 35 ms in a few tries with 2.1.357), a finished turn before it.
    private static func statusLead(_ event: SessionEventAt?) -> TimeInterval { event?.event == .interrupted ? 0.25 : 0 }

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
    /// chain: its key goes into `aliasKeys`, its log into `logPaths`. One whose
    /// log is gone gives its key alone, as if filed in the same folder: its
    /// notes may still be under it.
    private static func mergeContinuations(
        _ digests: [SessionDigest], heads: [ClaudeLogHead?], directories: [String]
    ) -> [SessionDigest] {
        var bySessionId: [String: [Int]] = [:]
        for (index, digest) in digests.enumerated() { bySessionId[digest.sessionId, default: []].append(index) }
        // The session that continued each one; the newest wins when two did.
        var continuedBy: [Int: Int] = [:]
        var gone: [String: Int] = [:]
        for (index, head) in heads.enumerated() {
            for id in head?.derivedFrom ?? [] {
                guard let candidates = bySessionId[id] else {
                    let key = "claude:" + directories[index] + "/" + id
                    if let kept = gone[key], digests[kept].lastActivity >= digests[index].lastActivity { continue }
                    gone[key] = index
                    continue
                }
                let earlier = candidates.first { directories[$0] == directories[index] } ?? candidates[0]
                guard earlier != index else { continue }
                if let kept = continuedBy[earlier], digests[kept].lastActivity >= digests[index].lastActivity { continue }
                continuedBy[earlier] = index
            }
        }
        guard !continuedBy.isEmpty || !gone.isEmpty else { return digests }
        var merged = digests
        var folded: [Int: Int] = [:]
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
            folded[earlier] = newest
        }
        for (key, index) in gone { merged[folded[index] ?? index].aliasKeys.append(key) }
        return merged.indices.filter { folded[$0] == nil }.map { index in
            var digest = merged[index]
            digest.aliasKeys.sort()
            digest.logPaths = [digest.logPaths[0]] + digest.logPaths.dropFirst().sorted()
            return digest
        }
    }

    // MARK: - Codex

    private static func codexDigests(
        _ paths: [String], files: [String: SessionDigestFile], lastWrite: [String: Date],
        names: [String: String], now: Date
    ) -> [SessionDigest] {
        var groups: [String: [String]] = [:]
        for path in paths {
            guard let head = files[path]?.codexHead else { continue }
            let key = (head.sessionId ?? head.threadId).map { "codex:" + $0 } ?? "codex-file:" + path
            groups[key, default: []].append(path)
        }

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
            // Codex asks without stopping: a turn that ended with the question
            // still open waits for the answer.
            var last = digest.lastEvent
            if last?.event == .turnEnded, digest.hasOpenQuestion == true { last?.event = .askedUser }
            // Codex logs don't say who wrote a prompt or whether a process
            // still runs the session. `codex exec` exits when its task ends.
            let result = SessionStateClassifier.classify(
                last: last, subagentLast: subagentLast, process: .unknown,
                unattendedRun: mainHead.startedBy == .automation, lastWrite: lastWritten, now: now)

            let origin: SessionDigest.Origin
            if mainHead.startedBy == .automation {
                origin = .automated
            } else if let originator = mainHead.originator?.lowercased(),
                      originator.hasPrefix("codex"), originator.contains("desktop") {
                // Codex's own app: a link opens its session there.
                origin = .desktop
            } else if mainHead.source == "cli" {
                origin = .terminal
            } else {
                origin = .unknown
            }
            let name = mainHead.threadId.flatMap { names[$0] }
            let titleSource: SessionDigest.TitleSource? = name != nil ? .threadName
                : mainHead.firstPrompt != nil ? .firstPrompt : nil

            digests.append(SessionDigest(
                key: key, aliasKeys: [], tool: .codex,
                sessionId: mainHead.sessionId ?? mainHead.threadId ?? URL(fileURLWithPath: main).lastPathComponent,
                hostSessionId: nil,
                title: name ?? mainHead.firstPrompt, titleSource: titleSource, firstPrompt: mainHead.firstPrompt,
                cwd: mainHead.cwd, originalCwd: mainHead.cwd, branch: mainHead.branch,
                lastUserInput: digest.lastPrompt, lastAssistantText: digest.lastAssistantText,
                compactSummaryHead: nil, prURL: nil,
                state: result.state, stateSince: result.since, waitReason: result.waitReason,
                lastActivity: min(digest.lastEvent?.at ?? lastWritten, lastWritten, now),
                contextTokens: digest.contextTokens, contextWindow: digest.contextWindow ?? mainHead.contextWindow,
                origin: origin, logPaths: [main] + members.filter { $0 != main }.sorted()))
        }
        return digests
    }
}
#endif
