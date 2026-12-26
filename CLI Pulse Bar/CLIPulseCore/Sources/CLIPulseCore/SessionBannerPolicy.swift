#if os(macOS)
import Foundation

/// Which waiting sessions get a banner, and when it goes away (1.67). A pure
/// value: its caller shows, withdraws and calls `read` again at `Step.next`.
///
/// Nothing is stored. The first read announces nothing, so a restart repeats
/// no banner, and a wait that began while CLI Pulse wasn't running gets none.
struct SessionBannerPolicy {
    /// A session that waits for the user.
    struct Session: Equatable {
        let id: String
        let project: String
        /// nil: it waits, but nothing says for what. Never announced.
        let reason: SessionWaitReason?
        let since: Date
        /// It gets no banner until this ends, and keeps one that is up.
        var isHeldBack = false
    }

    struct Step: Equatable {
        var show: [Session] = []
        /// Ids whose banner goes.
        var withdraw: [String] = []
        /// When a wait that is held can be shown.
        var next: Date?
    }

    /// The user may be answering already.
    static let hold: TimeInterval = 2.5
    /// One banner per project.
    static let projectGap: TimeInterval = 5
    /// The log and the live record date one wait a little differently.
    static let sameWait: TimeInterval = 5

    /// The reasons the two switches announce. Never `interrupted`: the user
    /// stopped that turn.
    static func announces(waiting: Bool, finished: Bool) -> Set<SessionWaitReason> {
        var reasons: Set<SessionWaitReason> = waiting ? [.approval, .question, .error] : []
        if finished { reasons.insert(.finished) }
        return reasons
    }

    private struct Wait {
        let reason: SessionWaitReason
        let since: Date
        let sameWait: TimeInterval

        /// Whether `session` still waits for this, or did before and is back:
        /// a menu opened and closed takes a finished turn off the list and
        /// puts it back with the same date.
        func isStill(_ session: Session) -> Bool {
            session.reason == reason && session.since.timeIntervalSince(since) <= sameWait
        }
    }

    private let announces: Set<SessionWaitReason>
    private let sameWait: TimeInterval
    /// Whether the first read, which announces nothing, has been. It has to
    /// happen while nothing waits too, or the first wait after it is lost.
    private(set) var hasRead = false
    /// Waits not shown yet, with the time they can be.
    private var held: [String: (wait: Wait, until: Date)] = [:]
    /// The last wait of each session that was shown, or passed over because
    /// the user saw it. Kept after the session left the list, and for each
    /// reason: in a session open in two terminals, the request left in one
    /// comes back after a turn that ended in the other.
    private var announced: [String: [SessionWaitReason: Wait]] = [:]
    /// The sessions whose banner is up, with the wait it is for.
    private var shown: [String: Wait] = [:]
    private var lastBanner: [String: Date] = [:]

    /// A changed switch makes a new value, so what waits already when a switch
    /// is turned on is not announced.
    /// `sameWait`: 0 where every wait has an exact date of its own.
    init(announces: Set<SessionWaitReason>, sameWait: TimeInterval = Self.sameWait) {
        self.announces = announces
        self.sameWait = sameWait
    }

    /// - Parameters:
    ///   - sessions: every session that waits now.
    ///   - delivered: ids whose banner may still be up from before this value.
    ///     Only the first read looks at it.
    ///   - onScreen: ids of the sessions the user is looking at.
    mutating func read(
        _ sessions: [Session], delivered: Set<String>, onScreen: Set<String>, now: Date
    ) -> Step {
        var step = Step()
        let waiting = sessions.compactMap { session -> (session: Session, wait: Wait)? in
            guard let reason = session.reason, announces.contains(reason) else { return nil }
            return (session, Wait(reason: reason, since: session.since, sameWait: sameWait))
        }
        let byID = Dictionary(waiting.map { ($0.session.id, $0.session) }, uniquingKeysWith: { first, _ in first })
        guard hasRead else {
            hasRead = true
            for (session, wait) in waiting {
                announced[session.id] = [wait.reason: wait]
                if delivered.contains(session.id) { shown[session.id] = wait }
            }
            step.withdraw = delivered.subtracting(byID.keys).sorted()
            return step
        }

        let over = shown.filter { id, wait in byID[id].map { !wait.isStill($0) } ?? true }.keys
        for id in over { shown[id] = nil }
        step.withdraw = over.sorted()
        // Not kept either once the session waits for an announced one again:
        // its time would be `next` at every read, in the past.
        held = held.filter { id, entry in
            byID[id].map { !$0.isHeldBack && entry.wait.isStill($0) && !isAnnounced($0) } ?? false
        }

        for (session, wait) in waiting {
            let id = session.id
            if session.isHeldBack || isAnnounced(session) { continue }
            guard let until = held[id]?.until else {
                held[id] = (wait, now.addingTimeInterval(Self.hold))
                continue
            }
            guard until <= now else { continue }
            if onScreen.contains(id) {
                announced[id, default: [:]][wait.reason] = wait
                held[id] = nil
            } else if let last = lastBanner[session.project],
                      (0..<Self.projectGap).contains(now.timeIntervalSince(last)) {
                held[id] = (wait, last.addingTimeInterval(Self.projectGap))
            } else {
                announced[id, default: [:]][wait.reason] = wait
                held[id] = nil
                shown[id] = wait
                lastBanner[session.project] = now
                step.show.append(session)
            }
        }
        step.next = held.values.map(\.until).min()
        return step
    }

    private func isAnnounced(_ session: Session) -> Bool {
        session.reason.flatMap { announced[session.id]?[$0] }?.isStill(session) == true
    }
}
#endif
