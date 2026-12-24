#if os(macOS)
import Combine
import Foundation

/// A banner when a session CLI Pulse started asks for approval (1.67). The
/// request waits in the helper for a minute and is then denied, whatever the
/// user has in front of them.
///
/// * It has a connection of its own to the helper: the Sessions tab ends its
///   own (`AppState.localEventTasks`) at every selection. The helper sends
///   everything every session prints over it, so all but the requests is
///   dropped where it is read, off the main thread.
/// * One banner per session, however many tools ask at once.
/// * A banner names the tool and the project, never what the tool wants to do.
@MainActor
public final class ManagedApprovalBanners: ObservableObject {
    public static let shared = ManagedApprovalBanners()

    /// What an event changes; nil for one that says nothing about requests.
    enum Change: Sendable {
        /// The helper took the connection: what waits now.
        case all([PendingApproval])
        case requested(PendingApproval)
        case resolved(approvalID: String)
        case stopped(sessionID: String)

        init?(_ event: LocalSessionEvent) {
            switch event {
            case .subscribed(_, _, let approvals): self = .all(approvals)
            case .approvalRequested(let approval): self = .requested(approval)
            case .approvalResolved(_, let approvalID, _, _): self = .resolved(approvalID: approvalID)
            case .sessionStopped(let sessionID, _): self = .stopped(sessionID: sessionID)
            case .sessionStarted, .sessionStatus, .sessionRemoteControl, .outputDelta, .outputRaw,
                 .heartbeat, .error, .other:
                return nil
            }
        }
    }

    /// The wait before the next try, doubled after each one that failed.
    nonisolated static let firstRetry: TimeInterval = 5
    nonisolated static let lastRetry: TimeInterval = 60

    /// What waits for an answer, by approval id.
    @Published private var requests: [String: PendingApproval] = [:]
    /// Whether the helper has said what waits, or could not be reached.
    private var isKnown = false

    private(set) var poster: SessionBannerPoster?
    private var watching: AnyCancellable?
    private var events: @Sendable () -> AsyncThrowingStream<LocalSessionEvent, Error> = { .init { $0.finish() } }
    private var sleep: @MainActor (TimeInterval) async throws -> Void = { _ in }

    /// The connection, tried again and again while banners are wanted.
    private var listening: Task<Void, Never>?
    /// Which `listening` it is: what an ended one still brings is dropped.
    private var run = 0
    private var pause: Task<Void, Never>?
    private var wasControlOn = false
    private var knownSessions: Set<String> = []

    /// The app calls it once, at launch.
    public func start(state: AppState) {
        start(
            state: state, deviceID: { [weak state] in state?.selfDeviceId },
            events: Self.helperEvents(state.runtimeEnvironment), notices: LiveMacNotices())
    }

    /// A client of its own for each try: it chooses between the helpers'
    /// sockets when it is made, so one made while no helper runs would go on
    /// asking at a place where the Companion CLI never listens.
    nonisolated static func helperEvents(
        _ environment: CLIPulseRuntimeEnvironment,
        basePath: @escaping @Sendable () -> String = { LocalSessionControlClient.resolveBasePath() }
    ) -> @Sendable () -> AsyncThrowingStream<LocalSessionEvent, Error> {
        {
            LocalSessionControlClient(runtimeEnvironment: environment, basePathResolver: basePath)
                .subscribeEvents(sessionId: nil)
        }
    }

    func start(
        state: AppState,
        deviceID: @escaping @MainActor () -> String?,
        events: @escaping @Sendable () -> AsyncThrowingStream<LocalSessionEvent, Error>,
        notices: any MacNotices,
        hidesPersonalInfo: @escaping @MainActor () -> Bool = { PersonalInfoMask.isOn() },
        isSeen: @escaping @MainActor (String) -> Bool = { MacNotificationRouter.shared.isSeen(.request($0)) },
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) {
        guard poster == nil else { return }
        self.events = events
        self.sleep = sleep
        // A request's date is exact, so the next one is new however soon it
        // comes.
        let poster = SessionBannerPoster(
            prefix: MacNotificationRouter.approvalPrefix, sameWait: 0, notices: notices,
            hidesPersonalInfo: hidesPersonalInfo, now: now, sleep: sleep
        ) { [weak self, weak state] in
            guard let self, let state else { return .off }
            let hides = hidesPersonalInfo()
            return self.reading(
                hidesPersonalInfo: hides, numbers: { state.projectNameNumbers(hidePersonalInfo: hides) },
                isSeen: isSeen, now: now())
        }
        self.poster = poster
        let update = { [weak self, weak state] in
            guard let self, let state else { return }
            self.follow(state, deviceID: deviceID())
            poster.update()
        }
        // Sent before a change: looked at after it.
        watching = Publishers.Merge(state.objectWillChange, state.authState.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { update() } }
        update()
    }

    /// `deviceID`: the one this Mac is paired as. Without it, or signed out,
    /// CLI Pulse has no such sessions and no tab to answer them in.
    static func isWanted(_ state: AppState, deviceID: @autoclosure () -> String?) -> Bool {
        state.notificationsEnabled && state.sessionWaitingNotifications
            && !state.isDemoMode && (state.isAuthenticated || state.isLocalMode)
            && deviceID()?.isEmpty == false
    }

    /// Whether a Claude Code session waits for an approval here. Its own
    /// record can say so at the same time (`SessionBanners`).
    var hasClaudeRequest: Bool {
        requests.values.contains { Self.provider(of: $0) == SessionTool.claude.rawValue }
    }

    // MARK: - The connection

    private func follow(_ state: AppState, deviceID: @autoclosure () -> String?) {
        let sessions = Set(state.localManagedSessions.map(\.id))
        // The helper answers the app again: no need to wait any longer. When
        // it stops, only `localHelperReachable` says so.
        let isControlOn = state.localHelperReachable && state.localControlEnabled
        if (isControlOn && !wasControlOn) || !sessions.isSubset(of: knownSessions) { pause?.cancel() }
        wasControlOn = isControlOn
        knownSessions = sessions

        let isWanted = Self.isWanted(state, deviceID: deviceID())
        guard isWanted != (listening != nil) else { return }
        listening?.cancel()
        run += 1
        requests = [:]
        isKnown = false
        listening = isWanted ? listen(run) : nil
    }

    private func listen(_ run: Int) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self, events] in
            var retry = Self.firstRetry
            while !Task.isCancelled {
                do {
                    for try await event in events() {
                        guard let change = Change(event) else { continue }
                        if case .all = change { retry = Self.firstRetry }
                        await self?.apply(change, from: run)
                    }
                } catch {
                    // No helper, or it went away: the same as an end.
                }
                guard let isBack = await self?.disconnected(run, retryIn: retry) else { return }
                retry = isBack ? Self.firstRetry : min(retry * 2, Self.lastRetry)
            }
        }
    }

    private func apply(_ change: Change, from run: Int) {
        guard run == self.run else { return }
        switch change {
        case .all(let approvals):
            requests = Dictionary(approvals.map { ($0.approvalId, $0) }, uniquingKeysWith: { $1 })
        case .requested(let approval): requests[approval.approvalId] = approval
        case .resolved(let approvalID): requests[approvalID] = nil
        case .stopped(let sessionID): requests = requests.filter { $0.value.sessionId != sessionID }
        }
        isKnown = true
        poster?.update()
    }

    /// Nobody says what waits now, so no banner stays. The policy keeps what
    /// it announced: a request that still waits when the helper is back is
    /// not new, and one made meanwhile is. Waits then; true when the app has
    /// seen before the time is up that the helper is back.
    private func disconnected(_ run: Int, retryIn seconds: TimeInterval) async -> Bool? {
        guard run == self.run else { return nil }
        requests = [:]
        isKnown = true
        poster?.update()
        let pause = Task { _ = try? await sleep(seconds) }
        self.pause = pause
        await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        return pause.isCancelled
    }

    // MARK: - The banners

    private func reading(
        hidesPersonalInfo: Bool, numbers: () -> ProjectNameNumbers, isSeen: @MainActor (String) -> Bool, now: Date
    ) -> SessionBannerPoster.Reading {
        guard listening != nil else { return .off }
        guard isKnown else { return .unknown }
        // The helper denies a request whose time is up, and doesn't always
        // say so.
        let over = requests.values.filter { $0.expiresAt.map { $0 <= now } ?? false }
        for request in over { requests[request.approvalId] = nil }

        let oldest = Dictionary(grouping: requests.values, by: \.sessionId)
            .compactMapValues { all in all.min { $0.createdAt < $1.createdAt } }
        let banners = oldest.map { id, request in
            let tool = ProviderDisplay.displayName(for: Self.provider(of: request))
            let project = PersonalInfoMask.projectName(
                request.toolMetadata["cwd_basename"], numbers: numbers(), hidePersonalInfo: hidesPersonalInfo)
            return SessionBannerPoster.Banner(
                session: .init(id: id, project: id, reason: .approval, since: request.createdAt),
                title: L10n.sessionBanner.managedNeedsApproval(tool),
                body: L10n.sessionBanner.managedBody(project ?? L10n.sessions.rowFallbackLabel(tool)))
        }
        // By request, not by session: the Sessions tab can be some seconds
        // behind, or still show the request before.
        return .waiting(
            banners, announces: [.approval], onScreen: Set(oldest.filter { isSeen($0.value.approvalId) }.keys),
            until: requests.values.compactMap(\.expiresAt).min())
    }

    private static func provider(of request: PendingApproval) -> String {
        request.toolMetadata["provider"] ?? SessionTool.claude.rawValue
    }
}
#endif
