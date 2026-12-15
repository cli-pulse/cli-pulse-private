#if os(macOS)
import Combine
import Foundation

/// Runs the session digest index for the session notebook (1.66) and hands
/// its digests to the views.
///
/// * Runs while the notebook is on (`PrivacySettings.sessionNotebook`) and
///   CLI Pulse may read this Mac's logs (`AppState.mayReadThisMac`).
///   Otherwise it stops and shows nothing, in Demo mode too.
/// * Deletes the index, in memory and on disk, when the notebook is off,
///   when reading this Mac was declined ("Not now"), and at sign-out
///   (`signedOut()`). Any other stop keeps it: at launch the sign-in is still
///   being restored, and may wait for the network.
/// * Its own object, not `AppState`: the digests change up to once a second
///   while a session works, and each change would draw again every view that
///   watches `AppState`.
///
/// Nothing turns the notebook on yet (1.66's first PRs are dark).
@MainActor
public final class SessionDigestFeed: ObservableObject {
    public static let shared = SessionDigestFeed(onDigests: { SessionNotebookStore.shared.adopt($0) })

    /// The sessions of the last 30 days; empty while the index does not run.
    /// Internal: an app shows them only through `SessionWorkbench`
    /// (`make(feed:store:options:)`).
    @Published private(set) var digests: [SessionDigest] = []
    /// The index has read the logs at least once since it started: until
    /// then an empty list means "not read yet", not "no sessions".
    @Published public private(set) var hasRead = false

    enum Mode: Equatable { case running, stopped, erased }

    static func mode(notebook: Bool, consent: LocalScanConsent, mayReadThisMac: Bool) -> Mode {
        if !notebook || consent == .declined { return .erased }
        return mayReadThisMac ? .running : .stopped
    }

    private let role: BookmarkManager.Role
    private let makeMonitor: @MainActor () -> SessionDigestMonitor
    /// Given each list of digests before it is shown: `shared` moves notes to
    /// the sessions that continued theirs (`SessionNotebookStore.adopt`).
    private let onDigests: @MainActor ([SessionDigest]) -> Void
    /// Made when first needed: tests and QA runs that never start the feed
    /// read and remove nothing.
    private var made: SessionDigestMonitor?
    private var monitor: SessionDigestMonitor {
        if let made { return made }
        let monitor = makeMonitor()
        made = monitor
        return monitor
    }
    private(set) var mode: Mode?
    /// Moved on by every change of mode: a start queued before the change is
    /// dropped, or it would start the monitor ahead of a deletion queued
    /// after it.
    private var epoch = 0
    private var watching: Set<AnyCancellable> = []
    /// A sign-out before `start(state:)`: the first mode deletes the index.
    private var signedOutBeforeStart = false
    /// Starts and deletions, one after another.
    private var queue: Task<Void, Never>?
    private var reader: Task<Void, Never>?

    init(role: BookmarkManager.Role = .of(bundleIdentifier: Bundle.main.bundleIdentifier),
         makeMonitor: @escaping @MainActor () -> SessionDigestMonitor = SessionDigestFeed.standardMonitor,
         onDigests: @escaping @MainActor ([SessionDigest]) -> Void = { _ in }) {
        self.role = role
        self.onDigests = onDigests
        self.makeMonitor = makeMonitor
    }

    static func standardMonitor() -> SessionDigestMonitor {
        let sources = SessionDigestSources.standard()
        let index = SessionDigestIndex(settings: .init(
            sources: sources, cacheDirectory: SessionDigestIndex.defaultCacheDirectory()))
        return SessionDigestMonitor(index: index, sources: sources)
    }

    /// Follows the switch, the sign-in and the consent from now on. The app
    /// calls it once, at launch, after the folder grants are opened.
    public func start(state: AppState, privacy: PrivacySettings = .shared) {
        start(
            changes: Publishers.Merge3(
                privacy.objectWillChange, state.objectWillChange, state.authState.objectWillChange
            ).map { _ in () }.eraseToAnyPublisher()
        ) { [weak state, weak privacy] in
            guard let state, let privacy else { return nil }
            return Self.mode(
                notebook: privacy.sessionNotebook, consent: state.localScanConsent,
                mayReadThisMac: state.mayReadThisMac)
        }
    }

    /// `changes` is sent before a change (`objectWillChange`): `wanted` is
    /// asked after it.
    func start(changes: AnyPublisher<Void, Never>, wanted: @escaping @MainActor () -> Mode?) {
        guard watching.isEmpty else { return }
        let update = { [weak self] in
            guard let self, let next = wanted() else { return }
            self.apply(next)
        }
        changes
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { update() } }
            .store(in: &watching)
        if signedOutBeforeStart {
            signedOutBeforeStart = false
            apply(.erased)
        }
        update()
    }

    /// At sign-out (`AuthManager.applySignedOutState`): the index goes with
    /// the account's other figures. The notes stay.
    public func signedOut() {
        guard !watching.isEmpty else {
            signedOutBeforeStart = true
            return
        }
        set(.erased)
    }

    func apply(_ next: Mode) {
        guard next != mode else { return }
        set(next)
    }

    private func set(_ next: Mode) {
        mode = next
        epoch += 1
        switch next {
        case .running: run()
        case .stopped: stop()
        case .erased: erase()
        }
    }

    private func run() {
        let monitor = self.monitor
        let role = self.role
        let epoch = self.epoch
        enqueue { [weak self] in
            guard self?.epoch == epoch else { return }
            await monitor.start(role: role)
            let updates = await monitor.index.updates()
            guard let self, self.epoch == epoch else { return }
            self.reader?.cancel()
            self.reader = Task { [weak self] in
                for await update in updates {
                    // A value already handed over when `stop()` came is not shown.
                    guard !Task.isCancelled, let self else { return }
                    self.onDigests(update.digests)
                    self.digests = update.digests
                    if self.hasRead != update.scanned { self.hasRead = update.scanned }
                }
            }
        }
    }

    private func stop() {
        made?.stop()
        if let index = made?.index { enqueue { await index.stopScan() } }
        reader?.cancel()
        reader = nil
        digests = []
        hasRead = false
    }

    private func erase() {
        stop()
        let index = monitor.index
        enqueue { await index.clear() }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }

    /// Tests: whether the monitor watches the logs.
    var isWatching: Bool { made?.isWatching ?? false }

    /// Tests: until what was asked has been done.
    func settle() async {
        while let current = queue {
            await current.value
            if queue == current { return }
        }
    }
}
#endif
