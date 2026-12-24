#if os(macOS)
import AppKit

/// Shows and takes away what a `SessionBannerPolicy` decides, for one kind of
/// session (1.67). Its owner says what waits now (`reading`) and calls
/// `update()` whenever that may have changed.
@MainActor
final class SessionBannerPoster {
    struct Banner {
        var session: SessionBannerPolicy.Session
        var title: String
        var body: String
    }

    enum Reading {
        /// Nothing is announced. What was shown goes, and what waits when this
        /// ends is not new.
        case off
        /// What waits is not known yet.
        case unknown
        /// - Parameters:
        ///   - onScreen: ids of the sessions the user is looking at.
        ///   - until: when this has to be asked again, if nothing calls before.
        case waiting([Banner], announces: Set<SessionWaitReason>, onScreen: Set<String>, until: Date?)
    }

    /// Whether the user has CLI Pulse in front of them, whichever window.
    static var isAppInFront: Bool { NSApp?.isActive == true && NSApp?.keyWindow?.isVisible == true }

    private let prefix: String
    private let sameWait: TimeInterval
    private let notices: any MacNotices
    private let hidesPersonalInfo: @MainActor () -> Bool
    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let reading: @MainActor () -> Reading

    private var policy: SessionBannerPolicy?
    private var announces: Set<SessionWaitReason> = []
    /// The ids this run has shown and not taken away. macOS lists a banner
    /// only a moment after it got it.
    private var shown: Set<String> = []
    /// Whether what was shown has been taken away, so that a switch that is
    /// off asks Notification Center once and not at every change.
    private var isClear = false
    /// False at launch: the last run can have ended before it had taken away
    /// the banners that name a project.
    private var wasHiding = false
    private var isDue = false
    private(set) var work: Task<Void, Never>?
    private(set) var timer: Task<Void, Never>?

    init(
        prefix: String,
        sameWait: TimeInterval = SessionBannerPolicy.sameWait,
        notices: any MacNotices,
        hidesPersonalInfo: @escaping @MainActor () -> Bool = { PersonalInfoMask.isOn() },
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        },
        reading: @escaping @MainActor () -> Reading
    ) {
        self.prefix = prefix
        self.sameWait = sameWait
        self.notices = notices
        self.hidesPersonalInfo = hidesPersonalInfo
        self.now = now
        self.sleep = sleep
        self.reading = reading
    }

    func update() {
        isDue = true
        guard work == nil else { return }
        work = Task {
            while isDue {
                isDue = false
                await pass()
            }
            work = nil
        }
    }

    private func pass() async {
        timer?.cancel()
        timer = nil
        // A banner that is up may name a project. The policy still counts it
        // as shown, so it does not come back.
        let hides = hidesPersonalInfo()
        let startsHiding = hides && !wasHiding
        wasHiding = hides
        if startsHiding { await withdrawAll() }

        switch reading() {
        case .unknown where policy == nil:
            // The last run's banners are for the first read to judge.
            break
        case .off, .unknown:
            policy = nil
            guard !isClear else { return }
            isClear = true
            await withdrawAll()
        case .waiting(let banners, let announces, let onScreen, let until):
            var leftOver: Set<String> = []
            if policy == nil || announces != self.announces {
                policy = SessionBannerPolicy(announces: announces, sameWait: sameWait)
                self.announces = announces
                isClear = false
                leftOver = Set(await up().map { String($0.dropFirst(prefix.count)) })
                // The first read takes what waited before that question. A
                // wait that began since is new.
                isDue = true
            }
            guard let step = policy?.read(
                banners.map(\.session), delivered: leftOver, onScreen: onScreen, now: now()) else { return }
            withdraw(step.withdraw.map { prefix + $0 })
            for banner in banners where step.show.contains(banner.session) {
                let id = prefix + banner.session.id
                shown.insert(id)
                notices.show(id: id, title: banner.title, body: banner.body, at: nil)
            }
            if let next = [step.next, until].compactMap({ $0 }).min() { wake(at: next) }
        }
    }

    /// The ids that may be up: what macOS lists, and what this run has shown.
    private func up() async -> Set<String> {
        await notices.delivered(prefix: prefix).union(shown)
    }

    private func withdrawAll() async {
        withdraw(await up().sorted())
    }

    private func withdraw(_ ids: [String]) {
        shown.subtract(ids)
        notices.withdraw(ids)
    }

    private func wake(at date: Date) {
        let seconds = max(0, date.timeIntervalSince(now()))
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(seconds)) != nil, !Task.isCancelled else { return }
            self?.update()
        }
    }
}
#endif
