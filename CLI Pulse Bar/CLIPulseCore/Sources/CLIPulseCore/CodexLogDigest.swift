#if os(macOS)
import Foundation

/// What a Codex rollout says about its session (1.66): the newest of each
/// field the session digest shows. Built by `CodexLogDigestParser`.
struct CodexLogDigest: Codable, Equatable {
    var lastPrompt: String?
    var lastAssistantText: String?
    var lastEvent: SessionEventAt?
    /// Whether the model's last question to the user has had neither a message
    /// nor a new turn after it.
    var hasOpenQuestion: Bool?
    /// Input tokens of the last request (`cached_input_tokens` is part of
    /// them), and the window.
    var contextTokens: Int?
    var contextWindow: Int?
    /// The newest timestamp of an event record (`event_msg`, `compacted`),
    /// whether or not it was an event the digest shows.
    var lastRecordAt: Date?
}

/// What a rollout's first line (`session_meta`) says, read once per file, and
/// its first prompt, looked for until there is one (`promptReadLimit`).
struct CodexLogHead: Codable, Equatable {
    /// The conversation: `session_id` (a subagent's rollout names its
    /// parent's), else the rollout's own `id`. The usage panel's key is
    /// `codex:` and this (`codexSessionKey`).
    var sessionId: String?
    /// The rollout's own thread id: the key of its name in
    /// `session_index.jsonl`.
    var threadId: String?
    var cwd: String?
    var branch: String?
    var originator: String?
    /// `source` when it is a plain value (`exec`, `cli`, `vscode`).
    var source: String?
    var contextWindow: Int?
    var startedBy: SessionStarter
    /// The start of the first prompt a person typed (`firstPrompt(fileURL:)`);
    /// nil until there is one, and in a session automation started.
    var firstPrompt: String?
}

/// What reading a rollout's first line found.
enum CodexLogHeadRead: Equatable {
    case head(CodexLogHead)
    /// The first line is still being written, or the file cannot be opened
    /// now: read it again later.
    case notYet
    /// The first line is not a `session_meta`, or is too long to read: it
    /// never will be.
    case notARollout
}

extension CodexLogHead {
    /// The head of `fileURL`, plain or compressed.
    static func read(fileURL: URL) -> CodexLogHeadRead {
        switch CostUsageScanner.readCodexFirstLine(fileURL: fileURL) {
        case .line(let line): return parse(line).map(CodexLogHeadRead.head) ?? .notARollout
        case .tooLong: return .notARollout
        case .incomplete, .unreadable: return .notYet
        }
    }

    /// How much of a rollout is read for its first prompt.
    static let promptReadLimit = 1024 * 1024

    /// The start of the first prompt a person typed, from at most
    /// `promptReadLimit` bytes of `fileURL`, plain or compressed.
    static func firstPrompt(fileURL: URL) -> String? {
        guard let reader = try? LogByteReader(fileURL: fileURL) else { return nil }
        defer { reader.close() }
        var parser = CodexLogDigestParser(order: .oldestFirst)
        // What was read after the last newline: the start of a line.
        var pending = Data()
        var bytesRead = 0
        while bytesRead < promptReadLimit, let block = try? reader.read(upToCount: 64 * 1024), !block.isEmpty {
            bytesRead += block.count
            pending.append(block)
            guard let end = pending.lastIndex(of: 0x0A) else { continue }
            for line in pending[...end].split(separator: 0x0A) {
                parser.consume(Data(line))
                if let prompt = parser.digest.lastPrompt {
                    return SessionDigestText.snippet(prompt, limit: SessionDigest.titleLimit)
                }
            }
            pending = Data(pending[(end + 1)...])
        }
        return nil
    }

    static func parse(_ line: Data) -> CodexLogHead? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              (object["type"] as? String) == "session_meta",
              let payload = object["payload"] as? [String: Any]
        else { return nil }
        let id = SessionDigestText.field(payload["id"] as? String, max: SessionDigestText.idLimit)
        let originator = SessionDigestText.field(payload["originator"] as? String, max: SessionDigestText.idLimit)
        let branch = ((payload["git"] as? [String: Any])?["branch"] as? String)
            .flatMap { SessionDigestText.snippet($0, limit: SessionDigest.titleLimit) }
        return CodexLogHead(
            sessionId: SessionDigestText.field(CostUsageScanner.codexSessionId(sessionMeta: object), max: SessionDigestText.idLimit),
            threadId: id,
            cwd: SessionDigestText.field(payload["cwd"] as? String, max: SessionDigestText.pathLimit),
            branch: branch,
            originator: originator,
            source: SessionDigestText.field(payload["source"] as? String, max: SessionDigestText.idLimit),
            contextWindow: (payload["context_window"] as? NSNumber)?.intValue,
            startedBy: starter(originator: originator, payload: payload))
    }

    /// Automation: `codex exec`, Codex as an MCP server, or a subagent
    /// (`source` "subagent" or a structured `source`, a thread with a
    /// `parent_thread_id`). Codex's own clients (`codex_cli_rs`, `codex-tui`,
    /// `Codex Desktop`, `codex_vscode`) with `source` "cli", "vscode" or
    /// "unknown" are a person. Another client is one when its log carries the
    /// mark Codex's clients write for a thread a person started
    /// (`thread_source` "user"), else automation: "Claude Code", which starts
    /// Codex sessions of its own, never writes it. `codex exec` does, so
    /// `source` is looked at first.
    static func starter(originator: String?, payload: [String: Any]) -> SessionStarter {
        let source = payload["source"]
        if let source = source as? String {
            if ["exec", "mcp", "subagent"].contains(source.lowercased()) { return .automation }
        } else if source != nil, !(source is NSNull) {
            return .automation
        }
        if let parent = payload["parent_thread_id"] as? String, !parent.isEmpty { return .automation }
        guard let originator else { return .person }
        if originator == "codex_exec" { return .automation }
        if originator.lowercased().hasPrefix("codex") { return .person }
        return payload["thread_source"] as? String == "user" ? .person : .automation
    }
}

/// Reads Codex rollout lines into a `CodexLogDigest` (1.66). Record shapes
/// from Codex CLI 0.13x, surveyed 2026-12-08 (key names and counts only):
///
/// * a turn is `event_msg` `task_started` … `task_complete` (with
///   `last_agent_message`, and `error` when it failed);
/// * everything in between is an `event_msg` `item_completed`: the user's
///   `UserMessage`, the model's `AgentMessage` (a question to the user when
///   it carries `questions`), `Reasoning`, `CommandExecution`,
///   `McpToolCall`, `FileChange`… There is no record of a tool starting, so a
///   running tool cannot be told from thinking: both are the model's turn.
///   Nor is there one of a question that stops the turn
///   (`request_user_input`, only a `response_item`): it reads as that too;
/// * `token_count`, `response_item`, `turn_context`, `world_state`,
///   `token_usage_record` are bookkeeping, not events.
struct CodexLogDigestParser {
    typealias Order = SessionLogOrder

    private(set) var digest: CodexLogDigest
    let order: Order
    /// Whether a backward read keeps going until it finds the last prompt a
    /// person typed: only for sessions a person started.
    let needsPrompt: Bool

    init(order: Order, digest: CodexLogDigest = CodexLogDigest(), needsPrompt: Bool = true) {
        self.order = order
        self.digest = digest
        self.needsPrompt = needsPrompt
    }

    /// Whether a backward read has what it needs and may stop.
    var isSatisfied: Bool {
        digest.lastEvent != nil && digest.lastAssistantText != nil && digest.contextTokens != nil
            && (!needsPrompt || digest.lastPrompt != nil)
    }

    /// Lines worth decoding: the rest (`response_item`, most of a rollout's
    /// bytes) are skipped without parsing them.
    static func mayMatter(_ line: Data) -> Bool {
        line.range(of: eventMarker) != nil || line.range(of: compactedMarker) != nil
    }
    private static let eventMarker = Data("event_msg".utf8)
    private static let compactedMarker = Data("\"compacted\"".utf8)

    private mutating func set<T>(_ path: WritableKeyPath<CodexLogDigest, T?>, _ value: @autoclosure () -> T?) {
        if order == .newestFirst, digest[keyPath: path] != nil { return }
        guard let value = value() else { return }
        digest[keyPath: path] = value
    }

    private mutating func setEvent(_ event: SessionEvent, at: Date?) {
        guard let at else { return }
        set(\.lastEvent, SessionEventAt(event, at: at))
    }

    mutating func consume(_ line: Data) {
        guard Self.mayMatter(line),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String
        else { return }
        guard type == "event_msg" || type == "compacted" else { return }
        let at = (object["timestamp"] as? String).flatMap(CostUsageScanner.instantFromTimestamp)
        if let at { set(\.lastRecordAt, at) }
        if type == "compacted" {
            setEvent(.compaction, at: at)
        } else {
            consumeEvent(object["payload"] as? [String: Any] ?? [:], at: at)
        }
    }

    private mutating func consumeEvent(_ payload: [String: Any], at: Date?) {
        switch payload["type"] as? String {
        case "task_started":
            set(\.contextWindow, (payload["model_context_window"] as? NSNumber)?.intValue)
            setEvent(.turnStarted, at: at)
            // Also when the message that began it was too long to read.
            set(\.hasOpenQuestion, false)
        case "task_complete":
            let error = payload["error"].flatMap { $0 is NSNull ? nil : $0 }
            setEvent(error == nil ? .turnEnded : .failed, at: at)
            // The error's own text is not kept.
            if let text = payload["last_agent_message"] as? String {
                set(\.lastAssistantText, SessionDigestText.snippet(text, limit: SessionDigest.assistantTextLimit))
            }
        case "turn_aborted":
            // The person stopped the turn; any other reason is a failure.
            setEvent((payload["reason"] as? String) == "interrupted" ? .interrupted : .failed, at: at)
        case "token_count":
            guard let info = payload["info"] as? [String: Any] else { return }
            set(\.contextTokens, ((info["last_token_usage"] as? [String: Any])?["input_tokens"] as? NSNumber)?.intValue)
            set(\.contextWindow, (info["model_context_window"] as? NSNumber)?.intValue)
        case "item_completed":
            consumeItem(payload["item"] as? [String: Any] ?? [:], at: at)
        default:
            break // thread_settings_applied…
        }
    }

    private mutating func consumeItem(_ item: [String: Any], at: Date?) {
        switch item["type"] as? String {
        case "UserMessage":
            setEvent(.userInput, at: at)
            set(\.hasOpenQuestion, false)
            if let text = Self.text(of: item["content"]).flatMap(Self.typedText) {
                set(\.lastPrompt, SessionDigestText.snippet(text, limit: SessionDigest.userInputLimit))
            }
        case "AgentMessage":
            let questions = item["questions"] as? [Any] ?? []
            // Commentary mid-turn is the model's turn going on, and so is a
            // question: Codex asks it without stopping.
            setEvent(.toolResult, at: at)
            if !questions.isEmpty { set(\.hasOpenQuestion, true) }
            if let text = Self.text(of: item["content"]) {
                set(\.lastAssistantText, SessionDigestText.snippet(text, limit: SessionDigest.assistantTextLimit))
            }
        case "ContextCompaction":
            setEvent(.compaction, at: at)
        case nil:
            break
        default:
            // Reasoning, CommandExecution, McpToolCall, FileChange…: the
            // model's turn goes on.
            setEvent(.toolResult, at: at)
        }
    }

    /// What the person typed, without what Codex's apps put before it (files,
    /// review findings, the editor's state): the text under the request
    /// heading. nil for a wrapped message (an answer to the model's question,
    /// `<send_user_message_question_reply>`) and when only files were sent.
    static func typedText(_ message: String) -> String? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.first else { return nil }
        guard first == "#" || first == "<" else { return text }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // The last one: the context may quote an older message.
        guard let heading = lines.lastIndex(where: {
            requestHeadings.contains($0.trimmingCharacters(in: .whitespaces))
        }) else {
            // Without it, "#" starts the person's own Markdown.
            return first == "<" ? nil : text
        }
        let typed = lines[(heading + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? nil : typed
    }
    /// As older Codex versions write it, and newer ones.
    private static let requestHeadings: Set<String> = ["## My request for Codex:", "## My request:"]

    /// The text of a message's content: a string, or its blocks' `text`
    /// joined (blocks are `text` in a UserMessage, `Text` in an
    /// AgentMessage).
    static func text(of content: Any?) -> String? {
        if let string = content as? String { return string.isEmpty ? nil : string }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let joined = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

extension CodexLogDigest {
    /// The digest of one rollout. A plain `.jsonl` is read from its tail
    /// backwards and stops when the parser has what it needs; a compressed
    /// one (`.jsonl.zst`, a finished session) is decoded front to back, and
    /// when it is damaged part way, what was read before the damage is kept.
    ///
    /// A line longer than `SessionLogTail.maxLineLength` is skipped unread
    /// (measured 2026-12-08: 494 of them in 1336 rollouts, up to 6 MB, mostly
    /// items holding images). None was a rollout's newest event, and a turn's
    /// items come after its `task_started`, which also closes the question
    /// before it, so the state stays right; when the newest prompt is one (2 of
    /// 184 sessions a person started), the prompt shown is the one before.
    static func read(fileURL: URL, needsPrompt: Bool) throws -> CodexLogDigest {
        if LogByteReader.isCompressed(fileURL) {
            let reader = try LogByteReader(fileURL: fileURL)
            defer { reader.close() }
            var parser = CodexLogDigestParser(order: .oldestFirst)
            do {
                try SessionLogTail.all(reader) { parser.consume($0) }
            } catch where parser.digest.lastEvent != nil {
                return parser.digest
            }
            return parser.digest
        }
        var parser = CodexLogDigestParser(order: .newestFirst, needsPrompt: needsPrompt)
        try SessionLogTail.backward(url: fileURL) { line in
            parser.consume(line)
            return parser.isSatisfied
        }
        return parser.digest
    }
}

/// Codex's names for its threads (`session_index.jsonl` in Codex's home: one
/// `{id, thread_name, updated_at}` per line; a later line renames).
enum CodexSessionIndex {
    /// The most of the file read, from its end: a name per thread is small.
    static let readLimit = 8 * 1024 * 1024

    /// Thread id → name, redacted and cut like a title. Read from the end,
    /// where the newest names and renames are; past `readLimit` only the
    /// oldest threads' names are left out.
    static func read(fileURL: URL) -> [String: String] {
        var names: [String: String] = [:]
        _ = try? SessionLogTail.backward(url: fileURL, cap: readLimit) { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = SessionDigestText.field(object["id"] as? String, max: SessionDigestText.idLimit),
                  names[id] == nil,
                  let raw = object["thread_name"] as? String,
                  let name = SessionDigestText.snippet(raw, limit: SessionDigest.titleLimit)
            else { return false }
            names[id] = name
            return false
        }
        return names
    }
}
#endif
