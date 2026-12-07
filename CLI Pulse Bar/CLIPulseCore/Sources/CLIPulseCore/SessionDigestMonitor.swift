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
    private var watcher: SessionLogWatcher?
    private var grantObserver: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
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
        await index.start(role: role)
        grantObserver = NotificationCenter.default.addObserver(
            forName: BookmarkManager.grantsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.grantsChanged() }
        }
        await applyGrants()
        watch()
        pendingFull = true
        schedule()
        ticker = Task { [weak self] in await self?.tick() }
    }

    /// Stops watching and refreshing. What the index holds stays: `clear()`
    /// on the index forgets it.
    func stop() {
        isRunning = false
        watcher?.stop()
        watcher = nil
        ticker?.cancel()
        ticker = nil
        scheduled?.cancel()
        scheduled = nil
        if let grantObserver { NotificationCenter.default.removeObserver(grantObserver) }
        grantObserver = nil
    }

    // MARK: - Grants

    private func grantsChanged() {
        guard isRunning else { return }
        Task {
            await applyGrants()
            guard isRunning else { return }
            watch()
            pendingFull = true
            schedule()
        }
    }

    private func applyGrants() async {
        guard isSandboxed else { return }
        for root in sources.claudeProjectsRoots + sources.codexSessionsRoots {
            if hasGrant(root.path) { await index.allow(root: root) } else { await index.forget(root: root) }
        }
    }

    // MARK: - Watching

    private func watch() {
        watcher?.stop()
        watcher = nil
        let readable = { (folder: URL) in !self.isSandboxed || self.hasGrant(folder.path) }
        var folders: [URL] = []
        for root in sources.claudeProjectsRoots {
            folders += [root, SessionDigestSources.claudeLiveFolder(forProjectsRoot: root)].filter(readable)
        }
        folders += sources.codexSessionsRoots.filter(readable)
        let watcher = SessionLogWatcher { [weak self] change in
            Task { @MainActor in self?.receive(change) }
        }
        if watcher.start(folders: folders) { self.watcher = watcher }
    }

    private func receive(_ change: SessionLogWatcher.Change) {
        guard isRunning else { return }
        switch change {
        case .paths(let paths): pending.formUnion(paths)
        case .rescan: pendingFull = true
        }
        schedule()
    }

    // MARK: - Refreshing

    /// Refreshes now, or when `throttle` has passed since the last one;
    /// everything that comes in meanwhile goes with it.
    private func schedule() {
        guard isRunning, scheduled == nil else { return }
        let wait = lastRun.map { timing.throttle - Date().timeIntervalSince($0) } ?? 0
        scheduled = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            await self?.run()
        }
    }

    private func run() async {
        scheduled = nil
        guard isRunning else { return }
        let full = pendingFull
        let paths = pending
        pendingFull = false
        pending = []
        let now = Date()
        lastRun = now
        if full { lastFull = now }
        await index.refresh(changed: full ? nil : paths)
    }

    private func tick() async {
        while isRunning, !Task.isCancelled {
            let busy = await index.digests.contains { $0.state == .working }
            try? await Task.sleep(nanoseconds: UInt64((busy ? timing.busyTick : timing.quietTick) * 1_000_000_000))
            guard isRunning, !Task.isCancelled else { return }
            let sinceFull = Date().timeIntervalSince(lastFull)
            if watcher == nil, sinceFull >= timing.quietTick {
                watch()
                pendingFull = true
            } else if sinceFull >= timing.fullScanEvery {
                pendingFull = true
            }
            schedule()
        }
    }
}
#endif
