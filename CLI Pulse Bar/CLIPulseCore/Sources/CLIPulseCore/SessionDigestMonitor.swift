#if os(macOS)
import Foundation

/// Keeps a `SessionDigestIndex` current (1.66).
///
/// * Reads the logs a `SessionLogWatcher` saw change: at most once every
///   `throttle`, and a change that comes in between is read when it ends (a
///   debounce would never fire while a session keeps writing).
/// * Looks at the states again on a timer, since they change with time alone:
///   every `busyTick` while a session is working, else every `quietTick`.
/// * Lists every folder again every `fullScanEvery`, for what the watcher
///   missed; without a watcher every `quietTick`, trying to start one again.
///   A folder made or removed after the start is watched from the next tick.
/// * In the App Store app, reads only granted folders: at the start and at
///   each `BookmarkManager.grantsDidChange` the index forgets the roots
///   without a grant and reads those granted again, and the watcher starts
///   again on what is granted.
///
/// Nothing starts it yet (1.66's first PRs are dark).
@MainActor
final class SessionDigestMonitor {
    struct Timing: Sendable {
        var throttle: TimeInterval = 1
        var busyTick: TimeInterval = 10
        var quietTick: TimeInterval = 60
        var fullScanEvery: TimeInterval = 300
    }

    let index: SessionDigestIndex
    private let sources: SessionDigestSources
    private let timing: Timing
    private let isSandboxed: Bool
    private let hasGrant: @Sendable (String) -> Bool

    private var isRunning = false
    /// Which `start()` is current: one that `stop()` overtook while it
    /// awaited goes no further.
    private var runID = 0
    private var watcher: SessionLogWatcher?
    /// The folders `watcher` was asked to watch that existed then.
    private var watched: [URL] = []
    private var grantObserver: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    /// The current `scheduled`: one that `stop()` cancelled runs nothing.
    private var scheduleID = 0
    /// A refresh is running: the next waits for it, then for `throttle`.
    private var refreshing = false
    private var pending: Set<String> = []
    private var pendingFull = false
    private var lastRun: Date?
    private var lastFull = Date.distantPast

    init(index: SessionDigestIndex, sources: SessionDigestSources, timing: Timing = Timing(),
         isSandboxed: Bool = MASSandboxGate.isSandboxed,
         hasGrant: @escaping @Sendable (String) -> Bool = { BookmarkManager.hasGrant(covering: $0) }) {
        self.index = index
        self.sources = sources
        self.timing = timing
        self.isSandboxed = isSandboxed
        self.hasGrant = hasGrant
    }

    /// Starts the index (only in the main app, see `SessionDigestIndex.start`)
    /// and keeps it current until `stop()`.
    func start(role: BookmarkManager.Role = .of(bundleIdentifier: Bundle.main.bundleIdentifier)) async {
        guard !isRunning, role == .owner else { return }
        isRunning = true
        runID += 1
        let id = runID
        await index.start(role: role)
        guard isRunning, id == runID else { return }
        grantObserver = NotificationCenter.default.addObserver(
            forName: BookmarkManager.grantsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.grantsChanged() }
        }
        await applyGrants()
        guard isRunning, id == runID else { return }
        watch()
        pendingFull = true
        schedule()
        // Holds the monitor only while it looks, not while it sleeps.
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.tickDelay() else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    /// Stops watching and refreshing. What the index holds stays: `clear()`
    /// on the index forgets it.
    func stop() {
        isRunning = false
        watcher?.stop()
        watcher = nil
        watched = []
        ticker?.cancel()
        ticker = nil
        scheduled?.cancel()
        scheduled = nil
        scheduleID += 1
        if let grantObserver { NotificationCenter.default.removeObserver(grantObserver) }
        grantObserver = nil
    }

    // MARK: - Grants

    private func grantsChanged() {
        guard isRunning else { return }
        let id = runID
        Task {
            await applyGrants()
            guard isRunning, id == runID else { return }
            watch()
            pendingFull = true
            schedule()
        }
    }

    private func applyGrants() async {
        guard isSandboxed else { return }
        for root in sources.claudeProjectsRoots + sources.codexSessionsRoots {
            // Stopped meanwhile: `forget` would start the stopped scan again.
            // The next start applies the grants.
            guard isRunning else { return }
            if hasGrant(root.path) { await index.allow(root: root) } else { await index.forget(root: root) }
        }
    }

    // MARK: - Watching

    /// The folders to watch that exist now; in the App Store app, only
    /// granted ones.
    private func folders() -> [URL] {
        let readable = { (folder: URL) in !self.isSandboxed || self.hasGrant(folder.path) }
        var folders: [URL] = []
        for root in sources.claudeProjectsRoots {
            folders += [root, SessionDigestSources.claudeLiveFolder(forProjectsRoot: root)].filter(readable)
        }
        folders += sources.codexSessionsRoots.filter(readable)
        return SessionLogWatcher.existing(folders)
    }

    private func watch() {
        watcher?.stop()
        watcher = nil
        watched = folders()
        let watcher = SessionLogWatcher { [weak self] change in
            Task { @MainActor in self?.receive(change) }
        }
        if watcher.start(folders: watched) { self.watcher = watcher }
    }

    private func receive(_ change: SessionLogWatcher.Change) {
        guard isRunning else { return }
        switch change {
        case .paths(let paths): pending.formUnion(paths)
        case .rescan:
            pendingFull = true
            // A watched folder moved or was removed.
            if folders() != watched { watch() }
        }
        schedule()
    }

    // MARK: - Refreshing

    /// Refreshes now, or when `throttle` has passed since the last one
    /// ended; everything that comes in meanwhile goes with it.
    private func schedule() {
        guard isRunning, scheduled == nil, !refreshing else { return }
        let wait = lastRun.map { timing.throttle - Date().timeIntervalSince($0) } ?? 0
        scheduleID += 1
        let id = scheduleID
        scheduled = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            await self?.run(id)
        }
    }

    private func run(_ id: Int) async {
        guard id == scheduleID, isRunning else { return }
        scheduled = nil
        let full = pendingFull
        let paths = pending
        pendingFull = false
        pending = []
        if full { lastFull = Date() }
        refreshing = true
        await index.refresh(changed: full ? nil : paths)
        refreshing = false
        lastRun = Date()
        if pendingFull || !pending.isEmpty { schedule() }
    }

    private func tickDelay() async -> TimeInterval {
        let busy = await index.digests.contains { $0.state == .working }
        return busy ? timing.busyTick : timing.quietTick
    }

    private func tick() {
        guard isRunning else { return }
        let sinceFull = Date().timeIntervalSince(lastFull)
        if folders() != watched || (watcher == nil && sinceFull >= timing.quietTick) {
            // A folder came or went, or no watcher runs: what was written
            // meanwhile is found by listing everything.
            watch()
            pendingFull = true
        } else if sinceFull >= timing.fullScanEvery {
            pendingFull = true
        }
        schedule()
    }

    /// Whether a watcher runs (tests).
    var isWatching: Bool { watcher != nil }
}
#endif
