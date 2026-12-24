#if os(macOS)
import Combine
import Foundation

/// A banner when a Claude Code session in a terminal waits for the user
/// (1.67), as Settings › Notifications says.
///
/// * It follows the session notebook's index (`SessionDigestFeed`), so
///   sessions have banners only while the notebook is on.
/// * Not for a session of the Claude app, which has notifications of its own,
///   and not for Codex, whose logs say nothing of its approval prompts.
/// * A banner names the tool, what it waits for and the project, never the
///   session's title or anything from the conversation.
@MainActor
public final class SessionBanners {
    public static let shared = SessionBanners()

    private var poster: SessionBannerPoster?
    private var watching: AnyCancellable?

    /// The app calls it once, at launch, after `SessionDigestFeed.start`.
    public func start(state: AppState) {
        start(state: state, feed: .shared, store: .shared, managed: .shared, notices: LiveMacNotices())
    }

    func start(
        state: AppState, feed: SessionDigestFeed, store: SessionNotebookStore, managed: ManagedApprovalBanners,
        notices: any MacNotices
    ) {
        guard poster == nil else { return }
        let poster = SessionBannerPoster(prefix: MacNotificationRouter.cardPrefix, notices: notices) { [weak state] in
            guard let state else { return .off }
            let hides = PersonalInfoMask.isOn()
            return Self.reading(
                announces: Self.announces(state), mode: feed.mode, digests: feed.hasRead ? feed.digests : nil,
                managedRequestedAt: managed.claudeRequestedAt, store: store, hidesPersonalInfo: hides,
                numbers: { state.projectNameNumbers(hidePersonalInfo: hides) },
                isBoardOnScreen: SessionBannerPoster.isAppInFront && MacNotificationRouter.shared.boardsOnScreen > 0)
        }
        self.poster = poster
        // Sent before a change: `reading` is asked after it.
        watching = Publishers.Merge4(
            feed.objectWillChange, state.objectWillChange, store.objectWillChange, managed.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { poster.update() } }
        poster.update()
    }

    static func announces(_ state: AppState) -> Set<SessionWaitReason> {
        guard state.notificationsEnabled else { return [] }
        return SessionBannerPolicy.announces(
            waiting: state.sessionWaitingNotifications, finished: state.sessionFinishedNotifications)
    }

    /// - Parameters:
    ///   - digests: nil until the index has read the logs.
    ///   - managedRequestedAt: since when a session CLI Pulse started asks for
    ///     approval, with a banner for it (`ManagedApprovalBanners`); nil while
    ///     none does. Claude Code can say in its own record too that this
    ///     session waits: one request, one banner. A wait that began before is
    ///     not that request and keeps its own.
    static func reading(
        announces: Set<SessionWaitReason>, mode: SessionDigestFeed.Mode?, digests: [SessionDigest]?,
        managedRequestedAt: Date?, store: SessionNotebookStore, hidesPersonalInfo: Bool,
        numbers: () -> ProjectNameNumbers, isBoardOnScreen: Bool
    ) -> SessionBannerPoster.Reading {
        guard !announces.isEmpty, mode != .erased else { return .off }
        guard var digests else { return .unknown }
        if let managedRequestedAt {
            let earliest = managedRequestedAt.addingTimeInterval(-SessionBannerPolicy.sameWait)
            digests.removeAll {
                $0.startedByHelper && ($0.waitReason == .approval || $0.waitReason == .question)
                    && $0.stateSince >= earliest
            }
        }
        // Most of the time nothing waits, and the index can change once a
        // second: no workbench is made for that.
        let waits = digests.contains {
            $0.tool == .claude && $0.origin == .terminal && $0.waitReason.map(announces.contains) == true
        }
        guard waits else { return .waiting([], announces: announces, onScreen: [], until: nil) }

        // The workbench's cards, so that a banner names the project as the
        // notebook does, and a session marked done has none.
        let workbench = SessionWorkbench.make(
            digests: digests, options: .init(hidePersonalInfo: hidesPersonalInfo, numbers: numbers()),
            store: store, folderExists: { _ in false })
        let banners = workbench.projects.flatMap { project in
            project.cards.compactMap { card -> SessionBannerPoster.Banner? in
                guard card.tool == .claude, card.origin == .terminal,
                      let reason = card.waitReason, let title = title(for: reason) else { return nil }
                return .init(
                    session: .init(id: card.id, project: project.id, reason: reason, since: card.stateSince),
                    title: title, body: project.name ?? L10n.sessionNotebook.noFolder)
            }
        }
        return .waiting(
            banners, announces: announces, onScreen: isBoardOnScreen ? Set(banners.map(\.session.id)) : [], until: nil)
    }

    private static func title(for reason: SessionWaitReason) -> String? {
        let tool = ProviderDisplay.displayName(for: SessionTool.claude.rawValue)
        switch reason {
        case .approval: return L10n.sessionBanner.needsApproval(tool)
        case .question: return L10n.sessionBanner.question(tool)
        case .error: return L10n.sessionBanner.error(tool)
        case .finished: return L10n.sessionBanner.finished(tool)
        case .interrupted: return nil
        }
    }
}
#endif
