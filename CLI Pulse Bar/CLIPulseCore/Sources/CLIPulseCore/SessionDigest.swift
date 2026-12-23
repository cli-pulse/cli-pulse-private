#if os(macOS)
import Foundation

/// The tool a session of the session notebook ran in (1.66).
public enum SessionTool: String, Codable, Sendable { case claude, codex }

/// Where a session runs, as far as its log says (1.66).
public enum SessionOrigin: String, Codable, Sendable {
    /// The Claude or Codex desktop app.
    case desktop
    /// An interactive terminal session.
    case terminal
    /// Run by a script or another tool (`codex exec`, a headless run).
    case automated
    case unknown
}

/// What one AI coding session on this Mac is about and where it stands (1.66,
/// the session notebook): its title, folder, branch, the last prompt and
/// answer, its state. Read from the logs Claude Code and Codex write, on this
/// Mac only.
///
/// Never uploaded and never part of `SessionRecord` (which syncs): the text in
/// it comes from conversations. Every text field is redacted and cut short
/// (`SessionDigestText`); every field may be nil, independently of the others.
///
/// Internal to CLIPulseCore, with everything in it: an app never holds one,
/// and the compiler refuses a public declaration that would hand one out. An
/// app shows a session only through `SessionWorkbench`, which leaves what a
/// digest read from a conversation or a folder out while "Hide personal
/// information" is on. scripts/check_personal_info_mask.py keeps it internal
/// (rule 7).
struct SessionDigest: Codable, Equatable, Sendable, Identifiable {
    typealias Tool = SessionTool
    typealias Origin = SessionOrigin

    /// Where `title` came from, best first.
    enum TitleSource: String, Codable, Sendable {
        /// The name of a Claude session whose process is running.
        case liveName
        /// The last `custom-title` record of a Claude log.
        case customTitle
        /// Codex's `session_index.jsonl`.
        case threadName
        /// The start of the first prompt.
        case firstPrompt
    }

    /// The usage panel's key for the same session: `claude:<dir>/<id>` or
    /// `codex:<session id>`, so its tokens and cost can be looked up.
    var key: String
    /// Keys of earlier logs this session continued from (`derived-from`).
    var aliasKeys: [String]
    var tool: Tool
    /// The tool's own id for the session.
    var sessionId: String
    /// The Claude desktop app's id (`local_…`) while the session's process
    /// runs; nil otherwise.
    var hostSessionId: String?
    var title: String?
    var titleSource: TitleSource?
    /// The start of the first prompt: the title when there is no better one.
    var firstPrompt: String?
    /// The folder the session works in now.
    var cwd: String?
    /// The folder it started in (Claude files its log under that one).
    var originalCwd: String?
    var branch: String?
    var lastUserInput: String?
    var lastAssistantText: String?
    var compactSummaryHead: String?
    var prURL: String?
    var state: SessionDigestState
    var stateSince: Date
    /// Why the session waits for the user; nil when it doesn't, or when its
    /// records don't say.
    var waitReason: SessionWaitReason?
    var lastActivity: Date
    /// Tokens in the context at the last request, and the window, when known.
    var contextTokens: Int?
    var contextWindow: Int?
    var origin: Origin
    /// Whether CLI Pulse's helper started the process that runs it now.
    var startedByHelper = false
    /// The log files of the session, its own first.
    var logPaths: [String]

    var id: String { key }

    /// Text limits, in characters.
    static let titleLimit = 120
    static let userInputLimit = 200
    static let assistantTextLimit = 300
    static let summaryLimit = 200
}

/// Where a session stands.
public enum SessionDigestState: String, Codable, Sendable, CaseIterable {
    /// The model or a tool is working.
    case working
    /// The session waits for the user: an approval, a question, a finished or
    /// interrupted turn, or something Claude Code doesn't name
    /// (`SessionWaitReason`).
    case needsYou
    /// A tool call has had no result for a while: a long command, or an
    /// approval prompt. The log does not say which.
    case toolOrApproval
    /// The last turn ended in an error or a refusal. (An interruption is the
    /// user's doing: the session then waits for them, `needsYou`.)
    case errored
    case idle
    /// Nothing for a day, or an unattended run whose turn has ended
    /// (`SessionStateClassifier.classify`).
    case ended
}
#endif
