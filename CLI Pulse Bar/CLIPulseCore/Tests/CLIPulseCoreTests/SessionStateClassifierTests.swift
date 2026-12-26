import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A1): every rule of `SessionStateClassifier`, at and around its
/// thresholds.
final class SessionStateClassifierTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }

    private func state(
        _ event: SessionEvent?, ago seconds: TimeInterval = 0,
        subagent: TimeInterval? = nil, live: ClaudeLiveStatus? = nil, gone: Bool = false, unattended: Bool = false,
        lastWrite: TimeInterval = 0
    ) -> SessionDigestState {
        result(event, ago: seconds, subagent: subagent, live: live, gone: gone, unattended: unattended,
               lastWrite: lastWrite).state
    }

    private func result(
        _ event: SessionEvent?, ago seconds: TimeInterval = 0,
        subagent: TimeInterval? = nil, live: ClaudeLiveStatus? = nil, gone: Bool = false, unattended: Bool = false,
        askerIsGone: Bool = false, lastWrite: TimeInterval = 0
    ) -> SessionStateClassifier.Result {
        SessionStateClassifier.classify(
            last: event.map { SessionEventAt($0, at: ago(seconds)) },
            subagentLast: subagent.map(ago),
            process: live.map { .running($0) } ?? (gone ? .gone : .unknown),
            unattendedRun: unattended, askerIsGone: askerIsGone,
            lastWrite: ago(lastWrite), now: now)
    }

    private struct Row {
        let event: SessionEvent
        let age: TimeInterval
        let expected: SessionDigestState
        let line: UInt
        init(_ event: SessionEvent, _ age: TimeInterval, _ expected: SessionDigestState, line: UInt = #line) {
            self.event = event; self.age = age; self.expected = expected; self.line = line
        }
    }

    func test_log_rules_at_their_thresholds() {
        let quiet = SessionStateClassifier.toolQuiet
        let turn = SessionStateClassifier.modelTurnLimit
        let wait = SessionStateClassifier.waitingLimit
        let ended = SessionStateClassifier.endedAfter
        let rows: [Row] = [
            // The model's turn: working for up to 30 minutes of silence.
            Row(.userInput, 0, .working), Row(.userInput, turn - 1, .working), Row(.userInput, turn, .idle),
            Row(.toolResult, 300, .working), Row(.compaction, 300, .working), Row(.turnStarted, 300, .working),
            // A tool call: working for 20 s, then a tool or an approval.
            Row(.toolCall, quiet - 1, .working), Row(.toolCall, quiet, .toolOrApproval),
            Row(.toolCall, wait - 1, .toolOrApproval), Row(.toolCall, wait, .idle),
            // Waiting for the user: shown for 4 hours.
            Row(.turnEnded, 0, .needsYou), Row(.turnEnded, wait - 1, .needsYou), Row(.turnEnded, wait, .idle),
            Row(.askedUser, 60, .needsYou), Row(.interrupted, 60, .needsYou),
            Row(.failed, 60, .errored), Row(.failed, wait, .idle),
            // A day of nothing has ended, whatever came last.
            Row(.toolCall, ended, .ended), Row(.userInput, ended, .ended), Row(.turnEnded, ended, .ended),
        ]
        for row in rows {
            XCTAssertEqual(state(row.event, ago: row.age), row.expected, "\(row.event) \(row.age)s", line: row.line)
        }
    }

    func test_a_subagent_still_writing_keeps_the_session_working() {
        // The parent's Agent call has no result until the subagent is done.
        XCTAssertEqual(state(.toolCall, ago: 600, subagent: 5), .working)
        XCTAssertEqual(state(.toolCall, ago: 600, subagent: SessionStateClassifier.toolQuiet), .toolOrApproval)
        // A subagent from before the parent's last event says nothing.
        XCTAssertEqual(state(.turnEnded, ago: 2, subagent: 5), .needsYou)
    }

    func test_the_live_status_comes_first() {
        let busy = ClaudeLiveStatus(status: .busy, since: ago(900))
        XCTAssertEqual(state(.turnEnded, ago: 10, live: busy), .working)
        let waiting = ClaudeLiveStatus(status: .waiting(for: "approve Bash"), since: ago(30))
        XCTAssertEqual(state(.toolCall, ago: 5, live: waiting), .needsYou)
    }

    // MARK: - Why it waits

    func test_what_a_waiting_claude_session_waits_for() {
        let expected: [(String?, SessionWaitReason?)] = [
            ("permission prompt", .approval), ("sandbox request", .approval), ("worker request", .approval),
            ("goal proposal", .approval), ("Permission Prompt", .approval),
            ("input needed", .question),
            // Also a menu the user opened, a text of another version, none.
            ("dialog open", nil), ("something new", nil), ("", nil), (nil, nil),
        ]
        for (text, reason) in expected {
            let live = ClaudeLiveStatus(status: .waiting(for: text), since: ago(30))
            // The log's last event does not matter: a tool's call, or a turn
            // that ended before a menu was opened.
            for event in [SessionEvent.toolCall, .turnEnded, .interrupted, .failed] {
                let result = result(event, ago: 60, live: live)
                XCTAssertEqual(result.state, .needsYou, "\(text ?? "nil") \(event)")
                XCTAssertEqual(result.waitReason, reason, "\(text ?? "nil") \(event)")
                XCTAssertEqual(result.since, ago(30), "since the live record's status")
            }
        }
    }

    func test_an_unnamed_wait_after_a_question_is_a_question() {
        for text in ["dialog open", nil] {
            let live = ClaudeLiveStatus(status: .waiting(for: text), since: ago(30))
            let result = result(.askedUser, ago: 60, live: live)
            XCTAssertEqual(result.waitReason, .question, text ?? "nil")
            XCTAssertEqual(result.since, ago(60), "since the question: a menu opened over it is no new one")
        }
        // The live record's own word comes first.
        let live = ClaudeLiveStatus(status: .waiting(for: "permission prompt"), since: ago(30))
        XCTAssertEqual(result(.askedUser, ago: 60, live: live).waitReason, .approval)
        // A menu in a terminal that opened the session after the one that asked was closed.
        let menu = result(.askedUser, ago: 60, live: ClaudeLiveStatus(status: .waiting(for: "dialog open"), since: ago(30)), askerIsGone: true)
        XCTAssertNil(menu.waitReason, "the old question is not asked again")
        XCTAssertEqual(menu.since, ago(30))
    }

    func test_the_logs_last_event_gives_the_reason() {
        let events: [(SessionEvent, SessionDigestState, SessionWaitReason)] = [
            (.turnEnded, .needsYou, .finished), (.askedUser, .needsYou, .question),
            (.interrupted, .needsYou, .interrupted), (.failed, .errored, .error),
        ]
        let idle = ClaudeLiveStatus(status: .idle, since: ago(30))
        let idleBefore = ClaudeLiveStatus(status: .idle, since: ago(120))
        for (event, state, reason) in events {
            for (name, result) in [
                ("unknown", result(event, ago: 60)), ("gone", result(event, ago: 60, gone: true)),
                ("idle", result(event, ago: 60, live: idle)), ("idle, status older", result(event, ago: 60, live: idleBefore)),
            ] {
                XCTAssertEqual(result.state, state, "\(event) \(name)")
                XCTAssertEqual(result.waitReason, reason, "\(event) \(name)")
                XCTAssertEqual(result.since, ago(60), "\(event) \(name)")
            }
        }
    }

    func test_no_reason_without_a_wait() {
        let quiet = SessionStateClassifier.toolQuiet
        let wait = SessionStateClassifier.waitingLimit
        let busy = ClaudeLiveStatus(status: .busy, since: ago(30))
        let rows: [(SessionStateClassifier.Result, SessionDigestState)] = [
            (result(.turnEnded, ago: 60, live: busy), .working), (result(.userInput, ago: 60), .working),
            (result(.toolCall, ago: quiet), .toolOrApproval),
            (result(.turnEnded, ago: wait), .idle), (result(.askedUser, ago: wait), .idle), (result(.failed, ago: wait), .idle),
            (result(nil, lastWrite: 60), .idle),
            (result(.turnEnded, ago: SessionStateClassifier.endedAfter), .ended),
            (result(.askedUser, ago: 60, gone: true, unattended: true), .ended),
        ]
        for (result, state) in rows {
            XCTAssertEqual(result.state, state)
            XCTAssertNil(result.waitReason, "\(state)")
        }
    }

    func test_live_idle_ends_the_working_states_unless_the_log_is_newer() {
        let idle = ClaudeLiveStatus(status: .idle, since: ago(10))
        // The status changed after the last event: the model is not working.
        XCTAssertEqual(state(.userInput, ago: 60, live: idle), .idle)
        XCTAssertEqual(state(.toolCall, ago: 60, live: idle), .idle)
        // …and the log still says what the session waits for.
        XCTAssertEqual(state(.turnEnded, ago: 60, live: idle), .needsYou)
        XCTAssertEqual(state(.failed, ago: 60, live: idle), .errored)
        // An event newer than the status: the status has not caught up.
        XCTAssertEqual(state(.userInput, ago: 2, live: idle), .working)
    }

    func test_with_no_process_only_a_fresh_event_is_work() {
        let quiet = SessionStateClassifier.toolQuiet
        // A run that keeps no live record, still writing.
        XCTAssertEqual(state(.toolResult, ago: quiet - 1, gone: true), .working)
        XCTAssertEqual(state(.toolCall, ago: quiet - 1, gone: true), .working)
        // A process that died mid-turn or mid-tool.
        XCTAssertEqual(state(.userInput, ago: quiet, gone: true), .idle)
        XCTAssertEqual(state(.toolCall, ago: quiet, gone: true), .idle)
        // A subagent cannot outlive its parent's process.
        XCTAssertEqual(state(.toolCall, ago: 600, subagent: 5, gone: true), .idle)
        // What the session waits for does not depend on the process.
        XCTAssertEqual(state(.turnEnded, ago: 600, gone: true), .needsYou)
        XCTAssertEqual(state(.failed, ago: 600, gone: true), .errored)
    }

    func test_a_finished_unattended_run_has_ended() {
        // A scheduled task or `codex exec` whose turn is over: nobody is asked
        // to answer it, with or without a process known to be gone.
        for event in [SessionEvent.turnEnded, .askedUser, .interrupted] {
            XCTAssertEqual(state(event, ago: 60, unattended: true), .ended, "\(event)")
            XCTAssertEqual(state(event, ago: 60, gone: true, unattended: true), .ended, "\(event), gone")
            // Anyone else's waits for them.
            XCTAssertEqual(state(event, ago: 60, gone: true), .needsYou, "\(event), not unattended")
        }
        let ended = SessionStateClassifier.classify(
            last: SessionEventAt(.turnEnded, at: ago(600)), subagentLast: nil, process: .gone,
            unattendedRun: true, lastWrite: ago(600), now: now)
        XCTAssertEqual(ended.since, ago(600), "it ended when its turn did")
        // Until then it is shown like any other run.
        XCTAssertEqual(state(.toolResult, ago: 5, unattended: true), .working)
        XCTAssertEqual(state(.turnEnded, ago: 60, subagent: 2, unattended: true), .working, "a subagent still writing")
        XCTAssertEqual(state(.turnEnded, ago: 60, subagent: SessionStateClassifier.toolQuiet, unattended: true), .ended)
        // With its process gone, its subagents are too.
        XCTAssertEqual(state(.turnEnded, ago: 60, subagent: 2, gone: true, unattended: true), .ended)
        // A run that failed still says so.
        XCTAssertEqual(state(.failed, ago: 60, unattended: true), .errored)
        // A process still running it decides, as for anyone's: the log is read
        // as for anyone's, before and after the process's status changed.
        let idle = ClaudeLiveStatus(status: .idle, since: ago(30))
        XCTAssertEqual(state(.turnEnded, ago: 60, live: idle, unattended: true), .needsYou)
        let idleLonger = ClaudeLiveStatus(status: .idle, since: ago(120))
        XCTAssertEqual(state(.turnEnded, ago: 30, live: idleLonger, unattended: true), .needsYou)
        let busy = ClaudeLiveStatus(status: .busy, since: ago(30))
        XCTAssertEqual(state(.turnEnded, ago: 60, live: busy, unattended: true), .working)
        let waiting = ClaudeLiveStatus(status: .waiting(for: nil), since: ago(30))
        XCTAssertEqual(state(.turnEnded, ago: 60, live: waiting, unattended: true), .needsYou)
    }

    /// 1.68: the terminal that ended the turn was closed, or the session was
    /// opened again in another.
    func test_with_its_terminal_closed_nothing_waits() {
        let idle = ClaudeLiveStatus(status: .idle, since: ago(30))
        let processes: [(String, ClaudeLiveStatus?, Bool)] = [("gone", nil, true), ("unknown", nil, false), ("opened again", idle, false)]
        for (name, live, gone) in processes {
            for event in [SessionEvent.turnEnded, .askedUser, .interrupted, .failed] {
                let closed = result(event, ago: 60, live: live, gone: gone, askerIsGone: true)
                XCTAssertEqual(closed.state, .idle, "\(event), \(name)")
                XCTAssertEqual(closed.since, ago(60), "\(event), \(name): since the event, not since it was closed")
                XCTAssertNil(closed.waitReason, "\(event), \(name)")
                XCTAssertEqual(result(event, ago: 25 * 3600, live: live, gone: gone, askerIsGone: true).state, .ended, "\(event), \(name)")
            }
            // Only what waits for the user changes.
            for event in [SessionEvent.toolCall, .userInput, .turnStarted, .toolResult, .compaction] {
                for age in [5, 60, 3600] as [TimeInterval] {
                    XCTAssertEqual(result(event, ago: age, live: live, gone: gone, askerIsGone: true),
                                   result(event, ago: age, live: live, gone: gone), "\(event) \(age)s, \(name)")
                }
            }
        }
        XCTAssertEqual(result(.turnEnded, ago: 60, gone: true, unattended: true, askerIsGone: true).state, .ended, "an unattended run")
        // A running process that works, or says it waits.
        let busy = ClaudeLiveStatus(status: .busy, since: ago(30))
        XCTAssertEqual(result(.turnEnded, ago: 60, live: busy, askerIsGone: true).state, .working)
        let asks = ClaudeLiveStatus(status: .waiting(for: "permission prompt"), since: ago(30))
        XCTAssertEqual(result(.turnEnded, ago: 60, live: asks, askerIsGone: true).waitReason, .approval)
        // A terminal's status can be older than a turn that ended in another.
        XCTAssertEqual(result(.turnEnded, ago: 10, live: idle).state, .needsYou)
        XCTAssertEqual(result(.turnEnded, ago: 10, live: idle, askerIsGone: true).state, .idle)
    }

    func test_writes_after_the_last_event_are_not_activity() {
        // Bookkeeping written just now after a turn that ended 5 hours ago.
        XCTAssertEqual(state(.turnEnded, ago: 5 * 3600, lastWrite: 1), .idle)
        XCTAssertEqual(state(.toolCall, ago: 5 * 3600, lastWrite: 1), .idle)
    }

    func test_a_time_in_the_future_is_not_activity() {
        // A corrupt or skewed timestamp: the event is no later than the file's
        // last write.
        XCTAssertEqual(state(.userInput, ago: -3600, lastWrite: 5 * 3600), .idle)
        XCTAssertEqual(state(.turnEnded, ago: -365 * 86400, lastWrite: 25 * 3600), .ended)
        // A subagent time in the future says nothing.
        XCTAssertEqual(state(.toolCall, ago: 600, subagent: -100), .toolOrApproval)
    }

    func test_live_idle_with_no_event_is_idle_since_the_status() {
        let idle = ClaudeLiveStatus(status: .idle, since: ago(300))
        let result = SessionStateClassifier.classify(last: nil, subagentLast: nil, process: .running(idle), unattendedRun: false, lastWrite: ago(300), now: now)
        XCTAssertEqual(result.state, .idle)
        XCTAssertEqual(result.since, ago(300))
    }

    func test_no_event_at_all_goes_by_the_last_write() {
        XCTAssertEqual(state(nil, lastWrite: 60), .idle)
        XCTAssertEqual(state(nil, lastWrite: SessionStateClassifier.endedAfter), .ended)
    }

    func test_since_is_when_the_state_began() {
        let result = SessionStateClassifier.classify(
            last: SessionEventAt(.toolCall, at: ago(100)), subagentLast: nil, process: .unknown, unattendedRun: false, lastWrite: ago(100), now: now)
        XCTAssertEqual(result.state, .toolOrApproval)
        XCTAssertEqual(result.since, ago(100 - SessionStateClassifier.toolQuiet))
        let ended = SessionStateClassifier.classify(
            last: SessionEventAt(.turnEnded, at: ago(30 * 3600)), subagentLast: nil, process: .unknown, unattendedRun: false, lastWrite: ago(1), now: now)
        XCTAssertEqual(ended.since, ago(30 * 3600 - SessionStateClassifier.endedAfter))
    }
}

#endif
