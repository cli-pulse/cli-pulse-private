import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.67: which waits get a banner, when, and when it goes away.
final class SessionBannerPolicyTests: XCTestCase {
    private typealias Policy = SessionBannerPolicy
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func session(
        _ reason: SessionWaitReason?, id: String = "a", project: String = "example", since: TimeInterval = 0,
        isHeldBack: Bool = false
    ) -> Policy.Session {
        Policy.Session(id: id, project: project, reason: reason, since: at(since), isHeldBack: isHeldBack)
    }

    /// Both switches on, and the first read done while nothing waited.
    private func started() -> Policy {
        var policy = Policy(announces: Policy.announces(waiting: true, finished: true))
        XCTAssertEqual(read(&policy, [], -60), Policy.Step())
        return policy
    }

    private func read(
        _ policy: inout Policy, _ sessions: [Policy.Session], _ seconds: TimeInterval,
        delivered: Set<String> = [], onScreen: Set<String> = []
    ) -> Policy.Step {
        policy.read(sessions, delivered: delivered, onScreen: onScreen, now: at(seconds))
    }

    /// The ids shown and withdrawn over several reads, two and a half seconds
    /// or more apart.
    private func banners(_ policy: inout Policy, _ reads: [(TimeInterval, [Policy.Session])]) -> [String] {
        reads.flatMap { seconds, sessions -> [String] in
            let step = read(&policy, sessions, seconds)
            return step.withdraw.map { "-\($0)" } + step.show.map { "+\($0.id)" }
        }
    }

    // MARK: - The first read

    func testTheFirstReadAnnouncesNothing() {
        var policy = Policy(announces: Policy.announces(waiting: true, finished: true))
        let waiting = [session(.approval, id: "old"), session(.question, id: "before", project: "other")]

        XCTAssertFalse(policy.hasRead)
        let first = read(&policy, waiting, 0, delivered: ["before", "answered"])
        XCTAssertTrue(policy.hasRead)
        XCTAssertEqual(first, Policy.Step(withdraw: ["answered"]), "a banner from before a restart, answered since")
        XCTAssertEqual(read(&policy, waiting, 60), Policy.Step(), "nor later")

        // One that macOS still shows goes when its wait does; one that never
        // had a banner has none to take away.
        XCTAssertEqual(read(&policy, [], 61).withdraw, ["before"])
    }

    /// CLI Pulse mostly starts while nothing waits. That read counts as the
    /// first, or the first wait of the day would be the one passed over.
    func testTheFirstWaitAfterAnEmptyStartIsShown() {
        var policy = Policy(announces: Policy.announces(waiting: true, finished: false))
        XCTAssertEqual(read(&policy, [], 0), Policy.Step())
        let prompt = [session(.approval, since: 600)]
        XCTAssertEqual(banners(&policy, [(601, prompt), (604, prompt)]), ["+a"])
    }

    // MARK: - The hold

    func testAWaitIsShownOnceAfterTheHold() {
        var policy = started()
        let waiting = [session(.approval)]
        XCTAssertEqual(read(&policy, waiting, 0), Policy.Step(next: at(Policy.hold)))
        XCTAssertEqual(read(&policy, waiting, 1), Policy.Step(next: at(Policy.hold)), "the time doesn't move")
        XCTAssertEqual(read(&policy, waiting, Policy.hold), Policy.Step(show: waiting))
        for seconds in stride(from: 3.0, through: 3_600, by: 30) {
            XCTAssertEqual(read(&policy, waiting, seconds), Policy.Step())
        }
    }

    func testAWaitAnsweredWithinTheHoldIsNeverShown() {
        var policy = started()
        XCTAssertNotNil(read(&policy, [session(.approval)], 0).next)
        XCTAssertEqual(read(&policy, [], Policy.hold), Policy.Step())
        // Answered, and the next one has come: its own hold.
        XCTAssertNotNil(read(&policy, [session(.approval, since: 10)], 10).next)
        XCTAssertEqual(read(&policy, [session(.approval, since: 20)], 20), Policy.Step(next: at(20 + Policy.hold)))
    }

    // MARK: - What is announced

    func testInterruptedAndAnUnknownReasonAreNeverAnnounced() {
        let expected: [(waiting: Bool, finished: Bool, announced: Set<SessionWaitReason>)] = [
            (false, false, []), (false, true, [.finished]),
            (true, false, [.approval, .question, .error]),
            (true, true, [.approval, .question, .error, .finished]),
        ]
        for row in expected {
            var policy = Policy(announces: Policy.announces(waiting: row.waiting, finished: row.finished))
            _ = read(&policy, [], -60)
            let waiting = (SessionWaitReason.allCases + [nil]).map {
                session($0, id: $0?.rawValue ?? "unknown", project: $0?.rawValue ?? "unknown")
            }
            _ = read(&policy, waiting, 0)
            XCTAssertEqual(
                Set(read(&policy, waiting, Policy.hold).show.map(\.reason)), Set(row.announced.map(Optional.some)),
                "waiting \(row.waiting), finished \(row.finished)")
        }
    }

    func testFinishedNeedsItsOwnSwitch() {
        for (finishedSwitch, expected) in [(false, [String]()), (true, ["+a"])] {
            var policy = Policy(announces: Policy.announces(waiting: true, finished: finishedSwitch))
            _ = read(&policy, [], -60)
            XCTAssertEqual(banners(&policy, [(0, [session(.finished)]), (3, [session(.finished)])]), expected)
        }
    }

    // MARK: - When it goes away

    func testTheBannerIsWithdrawnWhenTheWaitEndsOrChanges() {
        let after: [(name: String, sessions: [Policy.Session])] = [
            ("answered, done or gone", []),
            ("stopped by the user", [session(.interrupted, since: 5)]),
            ("nothing says for what", [session(nil)]),
            ("finished", [session(.finished, since: 5)]),
        ]
        for (name, sessions) in after {
            var policy = started()
            XCTAssertEqual(banners(&policy, [(0, [session(.approval)]), (3, [session(.approval)])]), ["+a"])
            XCTAssertEqual(read(&policy, sessions, 6).withdraw, ["a"], name)
            XCTAssertEqual(read(&policy, sessions, 7).withdraw, [], "\(name): once")
        }
    }

    // MARK: - The same wait, or a new one

    func testALaterWaitOfTheSameReasonIsNew() {
        var policy = started()
        let second = [session(.approval, since: 30)]
        XCTAssertEqual(
            banners(&policy, [(0, [session(.approval)]), (3, [session(.approval)]), (30, second), (33, second)]),
            ["+a", "-a", "+a"])
    }

    /// The log and Claude Code's live record can take turns saying the same.
    func testASmallShiftIsTheSameWait() {
        var policy = started()
        let log = [session(.question)], record = [session(.question, since: Policy.sameWait)]
        XCTAssertEqual(
            banners(&policy, [(0, log), (2, record), (3, log), (6, record), (9, log), (12, record)]), ["+a"])
    }

    /// A request to the helper has an exact date: a later one is another.
    func testWithExactDatesEveryLaterWaitIsNew() {
        var policy = Policy(announces: [.approval], sameWait: 0)
        XCTAssertEqual(read(&policy, [], -60), Policy.Step())
        XCTAssertEqual(
            banners(&policy, [
                (0, [session(.approval)]), (3, [session(.approval)]), (6, [session(.approval)]),
                (9, [session(.approval, since: 0.5)]), (12, [session(.approval, since: 0.5)]),
            ]),
            ["+a", "-a", "+a"])
    }

    /// Opening a menu in a session that has finished its turn takes it off the
    /// list, and closing the menu puts it back with the same date.
    func testAMenuOpenedAndClosedDoesNotRepeatTheBanner() {
        var policy = started()
        let finished = [session(.finished)], menu = [session(nil, since: 20)]
        XCTAssertEqual(
            banners(&policy, [(0, finished), (3, finished), (20, menu), (30, finished), (33, finished), (36, finished)]),
            ["+a", "-a"])
        // The same when the session left the list altogether.
        XCTAssertEqual(banners(&policy, [(40, []), (50, finished), (53, finished)]), [])
        // The next turn is a new one.
        let next = [session(.finished, since: 60)]
        XCTAssertEqual(banners(&policy, [(60, next), (63, next)]), ["+a"])
    }

    /// A session open in two terminals: a turn ends in one, then the request
    /// left in the other is the session's wait again.
    func testAWaitThatComesBackAfterAnotherIsNotRepeated() {
        var policy = started()
        let request = [session(.approval)], turn = [session(.finished, since: 30)]
        XCTAssertEqual(
            banners(&policy, [(0, request), (3, request), (31, turn), (34, turn), (60, request), (63, request),
                              (70, turn), (73, turn)]),
            ["+a", "-a", "+a", "-a"])
        let next = [session(.approval, since: 90)]
        XCTAssertEqual(banners(&policy, [(91, next), (94, next)]), ["+a"], "a request of its own")

        // The same when the turn had no banner because the user saw it end.
        var seen = started()
        XCTAssertEqual(banners(&seen, [(0, request), (3, request)]), ["+a"])
        XCTAssertEqual(read(&seen, turn, 31, onScreen: ["a"]).withdraw, ["a"])
        XCTAssertEqual(read(&seen, turn, 34, onScreen: ["a"]), Policy.Step())
        XCTAssertEqual(banners(&seen, [(60, request), (63, request)]), [])
    }

    /// The second terminal asks as well and is closed before that was shown.
    /// With a `next` in the past the caller would read again without end.
    func testAnAnnouncedWaitThatComesBackLeavesNothingToShowLater() {
        let request = [session(.approval)]
        for turn in [[], [session(.finished, since: 30)]] {
            var policy = started()
            XCTAssertEqual(banners(&policy, [(0, request), (3, request)]), ["+a"])
            if !turn.isEmpty { XCTAssertEqual(banners(&policy, [(31, turn), (34, turn)]), ["-a", "+a"]) }
            XCTAssertEqual(read(&policy, [session(.approval, since: 60)], 60).next, at(60 + Policy.hold))
            XCTAssertNil(read(&policy, request, 61).next)
            XCTAssertEqual(read(&policy, request, 90), Policy.Step())
        }
    }

    /// A session whose log is in both of Claude's folders has two cards with
    /// one id, the newer first. The old one's wait does not end the new one's.
    func testAnOlderCardOfTheSameSessionDoesNotHideANewWait() {
        var policy = started()
        let old = session(.finished), both = [session(.finished, since: 60), old]
        XCTAssertEqual(banners(&policy, [(0, [old]), (3, [old]), (60, both), (63, both), (70, both)]), ["+a", "-a", "+a"])
    }

    /// Nor does a wait in between that was over before it had a banner.
    func testAWaitNeverShownDoesNotMakeTheLastOneNew() {
        var policy = started()
        let finished = [session(.finished)]
        XCTAssertEqual(
            banners(&policy, [(0, finished), (3, finished), (20, [session(.question, since: 20)]),
                              (21, finished), (24, finished)]),
            ["+a", "-a"])
    }

    // MARK: - Held back

    func testHoldingBackLeavesABannerThatIsUp() {
        let question = [session(.question)], heldBack = [session(.question, isHeldBack: true)]
        for up in [1.0, 60] {
            var policy = started()
            XCTAssertEqual(banners(&policy, [(0, question), (3, question)]), ["+a"])
            XCTAssertEqual(
                banners(&policy, [(3 + up, heldBack), (33 + up, heldBack), (34 + up, question), (37 + up, question)]),
                [], "up for \(up) s")
            // It goes with its wait, also while held back.
            XCTAssertEqual(read(&policy, heldBack, 40 + up), Policy.Step())
            XCTAssertEqual(read(&policy, [session(.approval, since: 41 + up, isHeldBack: true)], 41 + up).withdraw, ["a"])
        }
    }

    func testWhatIsHeldBackIsShownOnceItIsReleased() {
        var policy = started()
        let waiting = [session(.question)], heldBack = [session(.question, isHeldBack: true)]
        XCTAssertNotNil(read(&policy, waiting, 0).next)
        XCTAssertEqual(read(&policy, heldBack, 1), Policy.Step(), "in the middle of its hold")
        XCTAssertEqual(read(&policy, heldBack, 60), Policy.Step())
        XCTAssertEqual(read(&policy, waiting, 61), Policy.Step(next: at(61 + Policy.hold)), "a hold of its own")
        XCTAssertEqual(read(&policy, waiting, 61 + Policy.hold), Policy.Step(show: waiting))
    }

    /// A record can say for a moment longer that the session waits, and keep
    /// one date through two prompts in a row.
    func testAWaitThatEndsWithItsRequestIsNeverShown() {
        var policy = started()
        let waiting = [session(.approval)], heldBack = [session(.approval, isHeldBack: true)]
        XCTAssertEqual(
            banners(&policy, [(0, heldBack), (20, waiting), (21, heldBack), (40, waiting), (41, []), (60, [])]), [])
    }

    func testTheFirstReadPassesOverWhatIsHeldBack() {
        var policy = Policy(announces: Policy.announces(waiting: true, finished: true))
        let heldBack = [session(.question, isHeldBack: true), session(.question, id: "up", isHeldBack: true)]
        let waiting = [session(.question), session(.question, id: "up")]
        XCTAssertEqual(read(&policy, heldBack, 0, delivered: ["up"]), Policy.Step())
        XCTAssertEqual(banners(&policy, [(1, heldBack), (60, waiting), (63, waiting), (64, [])]), ["-up"])
    }

    // MARK: - One per project, none for what is on screen

    func testOneBannerPerProjectInFiveSeconds() {
        var policy = started()
        let waiting = [session(.approval), session(.question, id: "b"), session(.error, id: "c", project: "other")]
        _ = read(&policy, waiting, 0)
        let first = read(&policy, waiting, 3)
        XCTAssertEqual(first.show.map(\.id), ["a", "c"])
        XCTAssertEqual(first.next, at(3 + Policy.projectGap), "delayed, not lost")
        XCTAssertEqual(read(&policy, waiting, 7.5).show, [])
        XCTAssertEqual(read(&policy, waiting, 8).show.map(\.id), ["b"])
    }

    func testNothingForWhatIsOnScreen() {
        var policy = started()
        let waiting = [session(.approval), session(.approval, id: "b", project: "other")]
        _ = read(&policy, waiting, 0, onScreen: ["a"])
        XCTAssertEqual(read(&policy, waiting, 3, onScreen: ["a"]).show.map(\.id), ["b"])
        XCTAssertEqual(read(&policy, waiting, 60), Policy.Step(), "nor once it is off the screen")
    }
}

#endif
