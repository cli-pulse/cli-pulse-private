#if os(macOS)
import Foundation

/// The last thing in a session's log that says where the session stands
/// (1.66). Bookkeeping lines (`stop_hook_summary`, `cost-state`,
/// `file-history-snapshot`, Codex `token_count`…) are not events: Claude Code
/// writes several of them after a turn has ended, and reading them as activity
/// would show a finished session as working.
public enum SessionEvent: String, Codable, Equatable, Sendable {
    /// A prompt from the user: the model's turn.
    case userInput
    /// The start of a Codex turn: the model's turn.
    case turnStarted
    /// A tool call whose result has not been written yet.
    case toolCall
    /// A tool's result: the model's turn again.
    case toolResult
    /// The context was compacted: the model's turn.
    case compaction
    /// The model finished its turn (`end_turn`, Codex `task_complete`).
    case turnEnded
    /// The model asked the user something and waits for the answer:
    /// `AskUserQuestion`, or a Codex turn that ended with its question open
    /// (`CodexLogDigest.hasOpenQuestion`; Codex asks without stopping).
    case askedUser
    /// The user interrupted the turn.
    case interrupted
    /// The turn ended in an error or a refusal.
    case failed
}

public struct SessionEventAt: Codable, Equatable, Sendable {
    public var event: SessionEvent
    public var at: Date
    public init(_ event: SessionEvent, at: Date) {
        self.event = event
        self.at = at
    }
}

/// What a running Claude Code process says about its session
/// (`~/.claude/sessions/<pid>.json`), already checked to be alive.
public struct ClaudeLiveStatus: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case busy
        case waiting(for: String?)
        case idle
        case other(String)
    }
    public var status: Status
    public var since: Date
    public init(status: Status, since: Date) {
        self.status = status
        self.since = since
    }
}

/// Why a session waits for the user (1.67), when its records say so.
public enum SessionWaitReason: String, Codable, Sendable, CaseIterable {
    /// A permission prompt. Only Claude Code's live record says this: neither
    /// tool logs one.
    case approval
    case question
    /// The turn ended by itself.
    case finished
    /// The user stopped the turn.
    case interrupted
    /// The turn ended in an error or a refusal.
    case error
}

extension SessionWaitReason {
    /// Claude Code's own words for what a waiting session waits for
    /// (`waitingFor`). "dialog open" is also a menu the user opened, so it
    /// says nothing, and neither does a text this version doesn't know.
    init?(claudeWaitingFor text: String?) {
        switch text?.lowercased() {
        case "permission prompt", "sandbox request", "worker request", "goal proposal": self = .approval
        case "input needed": self = .question
        default: return nil
        }
    }
}

/// What is known about the process that runs a session.
public enum SessionProcess: Equatable, Sendable {
    /// Nothing: a Codex session, or Claude's live records cannot be read.
    case unknown
    /// No process runs it: Claude Code keeps a live record for each session it
    /// runs (`~/.claude/sessions/<pid>.json`), and none of the running ones is
    /// this session.
    case gone
    /// A running Claude process, and what it says.
    case running(ClaudeLiveStatus)
}

/// Decides a session's state from its last event (1.66). A pure function of
/// its inputs, so every rule has a test (`SessionStateClassifierTests`).
public enum SessionStateClassifier {
    /// How long a tool call may go without a result before the session is
    /// shown as running a tool or waiting for approval.
    public static let toolQuiet: TimeInterval = 20
    /// How long the model's turn (after a prompt, a tool result, a
    /// compaction) counts as working with nothing new written. Long thinking
    /// writes nothing for minutes; past this the process is most likely gone.
    public static let modelTurnLimit: TimeInterval = 30 * 60
    /// How long a finished turn, a question or an error is shown before the
    /// session counts as idle, unless its terminal was closed.
    public static let waitingLimit: TimeInterval = 4 * 3600
    /// A session with no event for this long has ended.
    public static let endedAfter: TimeInterval = 24 * 3600

    public struct Result: Equatable, Sendable {
        public var state: SessionDigestState
        public var since: Date
        /// Only with `needsYou` and `errored`. nil with `needsYou`: Claude
        /// Code says the session waits, not for what.
        public var waitReason: SessionWaitReason?
    }

    /// - Parameters:
    ///   - last: the session's last event, from its own log.
    ///   - subagentLast: the time of the last event in any of its subagents'
    ///     logs.
    ///   - process: what is known about the process that runs the session.
    ///   - unattendedRun: a run nobody is in (a scheduled task, `codex exec`,
    ///     another tool) and nothing can be asked any more, so a turn that has
    ///     ended ends the run, unless a running process says otherwise. The
    ///     caller decides it (`SessionDigestIndex`).
    ///   - askerIsGone: the terminal process that ended the last turn runs the
    ///     session no more, so nobody waits for an answer there: a finished
    ///     turn, a question, an interruption and an error are idle at once.
    ///     The caller decides it, from a process it saw: `.gone` alone is also
    ///     a session of another Mac.
    ///   - lastWrite: when the session's logs were last written: the state of
    ///     a session with no event at all, and the latest an event can be (a
    ///     corrupt or skewed timestamp in the future is read as this). It must
    ///     be the newest write across all the session's files, from a stat
    ///     taken no earlier than the read that found `last`, or a real event
    ///     is pulled back to a stale time.
    public static func classify(
        last: SessionEventAt?,
        subagentLast: Date?,
        process: SessionProcess,
        unattendedRun: Bool,
        askerIsGone: Bool = false,
        lastWrite: Date,
        now: Date
    ) -> Result {
        let last = last.map { SessionEventAt($0.event, at: min($0.at, lastWrite, now)) }
        let subagentLast = subagentLast.flatMap { $0 <= now ? $0 : nil }
        if case .running(let live) = process {
            switch live.status {
            case .busy:
                return Result(state: .working, since: live.since)
            case .waiting(let text):
                if let reason = SessionWaitReason(claudeWaitingFor: text) {
                    return Result(state: .needsYou, since: live.since, waitReason: reason)
                }
                // The log may still say what the record doesn't, unless that
                // question was another process's.
                if !askerIsGone, let last, last.event == .askedUser {
                    return Result(state: .needsYou, since: last.at, waitReason: .question)
                }
                return Result(state: .needsYou, since: live.since)
            case .idle, .other:
                // Idle says the model is not working. A log event newer than
                // the status means the status has not caught up yet: the logs
                // decide. Otherwise the logs say what it is waiting for.
                guard let last else { return Result(state: .idle, since: live.since) }
                if last.at > live.since {
                    return fromLog(
                        last: last, subagentLast: subagentLast, processGone: false, finishedRun: false, askerIsGone: askerIsGone, now: now)
                }
                let settled = fromLog(
                    last: last, subagentLast: nil, processGone: false, finishedRun: false, askerIsGone: askerIsGone, now: now)
                if settled.state == .working || settled.state == .toolOrApproval {
                    return Result(state: .idle, since: live.since)
                }
                return settled
            }
        }
        guard let last else {
            if now.timeIntervalSince(lastWrite) >= endedAfter {
                return Result(state: .ended, since: lastWrite.addingTimeInterval(endedAfter))
            }
            return Result(state: .idle, since: lastWrite)
        }
        // Subagents run in their parent's process.
        let gone = process == .gone
        return fromLog(
            last: last, subagentLast: gone ? nil : subagentLast, processGone: gone,
            finishedRun: unattendedRun, askerIsGone: askerIsGone, now: now)
    }

    /// - Parameter processGone: no process runs the session, so only a fresh
    ///   event means work: a run that keeps no live record still shows as
    ///   working while it writes, and one that died stops showing so soon.
    /// - Parameter finishedRun: an unattended run that no running process
    ///   speaks for, so a turn that has ended ends the run: nobody is waiting
    ///   to answer it.
    private static func fromLog(
        last: SessionEventAt, subagentLast: Date?, processGone: Bool, finishedRun: Bool, askerIsGone: Bool, now: Date
    ) -> Result {
        let age = now.timeIntervalSince(last.at)
        if age >= endedAfter {
            return Result(state: .ended, since: last.at.addingTimeInterval(endedAfter))
        }
        // A subagent still writing keeps the session working, whatever its
        // own log last said (its Agent call has no result until the end).
        if let subagentLast, now.timeIntervalSince(subagentLast) < toolQuiet, subagentLast >= last.at {
            return Result(state: .working, since: last.at)
        }
        switch last.event {
        case .failed:
            if askerIsGone { return Result(state: .idle, since: last.at) }
            return waiting(.errored, reason: .error, at: last.at, age: age)
        case .turnEnded, .askedUser, .interrupted:
            if finishedRun { return Result(state: .ended, since: last.at) }
            if askerIsGone { return Result(state: .idle, since: last.at) }
            let reason: SessionWaitReason = last.event == .turnEnded ? .finished
                : last.event == .askedUser ? .question : .interrupted
            return waiting(.needsYou, reason: reason, at: last.at, age: age)
        case .toolCall:
            if age < toolQuiet { return Result(state: .working, since: last.at) }
            if processGone { return Result(state: .idle, since: last.at.addingTimeInterval(toolQuiet)) }
            // An approval prompt waits as long as a question does.
            if age < waitingLimit { return Result(state: .toolOrApproval, since: last.at.addingTimeInterval(toolQuiet)) }
            return Result(state: .idle, since: last.at.addingTimeInterval(waitingLimit))
        case .userInput, .turnStarted, .toolResult, .compaction:
            let limit = processGone ? toolQuiet : modelTurnLimit
            if age < limit { return Result(state: .working, since: last.at) }
            return Result(state: .idle, since: last.at.addingTimeInterval(limit))
        }
    }

    private static func waiting(
        _ state: SessionDigestState, reason: SessionWaitReason, at: Date, age: TimeInterval
    ) -> Result {
        if age < waitingLimit { return Result(state: state, since: at, waitReason: reason) }
        return Result(state: .idle, since: at.addingTimeInterval(waitingLimit))
    }
}
#endif
