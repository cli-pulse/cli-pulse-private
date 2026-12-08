#if os(macOS)
import Foundation

/// What one Claude Code log says about its session (1.66): the newest of each
/// field the session digest shows. Built by `ClaudeLogDigestParser` from the
/// log's tail and then from what is appended to it.
struct ClaudeLogDigest: Codable, Equatable {
    var title: String?
    var lastPrompt: String?
    /// Who wrote the newest prompt read: a person, or a scheduled task or
    /// another session. nil when the read did not reach one.
    var lastInputBy: SessionStarter?
    var lastAssistantText: String?
    var compactSummaryHead: String?
    var prURL: String?
    var cwd: String?
    var branch: String?
    var entrypoint: String?
    var lastEvent: SessionEventAt?
    /// Tokens in the context at the last request: input, cache read and cache
    /// creation of the last response.
    var contextTokens: Int?
    /// When the last record with a timestamp was written.
    var lastRecordAt: Date?
}

/// What the start of a Claude Code log says: read once per file.
struct ClaudeLogHead: Codable, Equatable {
    /// The logs this one continued (`derived-from` elements with an id): a
    /// `/clear`, or a session opened again. Measured 2026-12-08: most
    /// `derived-from` records carry no id and continue nothing.
    var derivedFrom: [String] = []
    var firstCwd: String?
    var firstPrompt: String?
    /// Who wrote the log's first prompt. Measured 2026-12-08: 94% of 30 days'
    /// logs were started by a scheduled task, not by a person.
    var startedBy: SessionStarter?
}

/// Who started a session, from the start of its log.
enum SessionStarter: String, Codable, Equatable {
    case person
    /// Claude: a scheduled task (`<scheduled-task>` prompt) or a prompt whose
    /// origin is not a person (`task-notification`, `peer`). Codex: `codex
    /// exec`, or another tool that drives Codex.
    case automation
}

/// The order a log parser gets lines in: newest first (a tail read
/// backwards) or oldest first (bytes appended since the last read, or a
/// compressed log read whole). Either way each field ends up as the newest
/// value.
enum SessionLogOrder { case newestFirst, oldestFirst }

/// Reads Claude Code log lines into a `ClaudeLogDigest` (1.66).
///
/// Lines come either newest first (the tail, read backwards) or oldest first
/// (bytes appended since the last read). Either way each field ends up as the
/// newest value: going backwards the first value found is kept, going forwards
/// every value replaces the one before.
struct ClaudeLogDigestParser {
    typealias Order = SessionLogOrder

    private(set) var digest: ClaudeLogDigest
    let order: Order

    /// Whether a backward read keeps going until it finds the last prompt a
    /// person typed. Only for sessions a person started: a scheduled run has
    /// none, and looking for one would read every such log to the cap.
    let needsPrompt: Bool

    init(order: Order, digest: ClaudeLogDigest = ClaudeLogDigest(), needsPrompt: Bool = true) {
        self.order = order
        self.digest = digest
        self.needsPrompt = needsPrompt
    }

    /// Whether a backward read has what it needs and may stop. The title is
    /// usually the field furthest from the end (2026-12-08: 94% within
    /// 256 KB, all within 2 MB). A person's last prompt can be further: of
    /// 103 such sessions, 82 had it within 2 MB.
    var isSatisfied: Bool {
        digest.title != nil && digest.lastEvent != nil && digest.cwd != nil
            && digest.lastAssistantText != nil
            && (!needsPrompt || digest.lastPrompt != nil)
    }

    /// Keeps the newest value. `value` is worked out only when it is kept:
    /// reading newest first, most lines would otherwise redact text for a
    /// field already found.
    private mutating func set<T>(_ path: WritableKeyPath<ClaudeLogDigest, T?>, _ value: @autoclosure () -> T?) {
        if order == .newestFirst, digest[keyPath: path] != nil { return }
        guard let value = value() else { return }
        digest[keyPath: path] = value
    }

    mutating func consume(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String
        else { return }
        let at = (object["timestamp"] as? String).flatMap(CostUsageScanner.instantFromTimestamp)
        if let at { set(\.lastRecordAt, at) }
        if let cwd = object["cwd"] as? String { set(\.cwd, SessionDigestText.field(cwd, max: SessionDigestText.pathLimit)) }
        if let branch = object["gitBranch"] as? String {
            set(\.branch, SessionDigestText.snippet(branch, limit: SessionDigest.titleLimit))
        }
        if let entrypoint = object["entrypoint"] as? String {
            set(\.entrypoint, SessionDigestText.field(entrypoint, max: SessionDigestText.idLimit))
        }

        switch type {
        case "custom-title":
            if let title = object["customTitle"] as? String {
                set(\.title, SessionDigestText.snippet(title, limit: SessionDigest.titleLimit))
            }
        case "last-prompt":
            // Has no origin: only wrappers and scheduled tasks are told apart.
            if let raw = object["lastPrompt"] as? String {
                let prompt = Self.promptText(raw)
                if !prompt.hasPrefix("<") {
                    set(\.lastPrompt, SessionDigestText.snippet(prompt, limit: SessionDigest.userInputLimit))
                }
            }
        case "pr-link":
            if let url = object["prUrl"] as? String {
                set(\.prURL, Self.prLink(url))
            }
        case "assistant":
            consumeAssistant(object, at: at)
        case "user":
            consumeUser(object, at: at)
        case "system":
            switch object["subtype"] as? String {
            case "compact_boundary":
                setEvent(.compaction, at: at)
            case "api_error", "model_refusal_fallback":
                // Retried by Claude Code; a final failure is written as an
                // assistant line with `isApiErrorMessage`.
                setEvent(.toolResult, at: at)
            default:
                break // stop_hook_summary, informational, local_command…
            }
        default:
            break // agent-name, mode, cost-state, queue-operation, file-history-snapshot…
        }
    }

    private mutating func setEvent(_ event: SessionEvent, at: Date?) {
        guard let at else { return }
        set(\.lastEvent, SessionEventAt(event, at: at))
    }

    private mutating func consumeAssistant(_ object: [String: Any], at: Date?) {
        let message = object["message"] as? [String: Any] ?? [:]
        let blocks = message["content"] as? [[String: Any]] ?? []
        if let text = blocks.last(where: { ($0["type"] as? String) == "text" })?["text"] as? String {
            set(\.lastAssistantText, SessionDigestText.snippet(text, limit: SessionDigest.assistantTextLimit))
        }
        if let usage = message["usage"] as? [String: Any] {
            let parts = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                .compactMap { (usage[$0] as? NSNumber)?.intValue }
            if !parts.isEmpty { set(\.contextTokens, parts.reduce(0, +)) }
        }
        let error = object["error"].flatMap { $0 is NSNull ? nil : $0 }
        if (object["isApiErrorMessage"] as? Bool) == true || error != nil {
            setEvent(.failed, at: at)
            return
        }
        let asksUser = blocks.contains {
            ($0["type"] as? String) == "tool_use" && ($0["name"] as? String) == "AskUserQuestion"
        }
        switch message["stop_reason"] as? String {
        case "end_turn", "stop_sequence":
            setEvent(.turnEnded, at: at)
        case "refusal":
            setEvent(.failed, at: at)
        case "tool_use":
            setEvent(asksUser ? .askedUser : .toolCall, at: at)
        default:
            break
        }
    }

    private mutating func consumeUser(_ object: [String: Any], at: Date?) {
        if (object["isMeta"] as? Bool) == true { return }
        let message = object["message"] as? [String: Any] ?? [:]
        if (object["isCompactSummary"] as? Bool) == true {
            if let text = Self.text(of: message["content"]) {
                set(\.compactSummaryHead, SessionDigestText.snippet(text, limit: SessionDigest.summaryLimit))
            }
            setEvent(.compaction, at: at)
            return
        }
        if let blocks = message["content"] as? [[String: Any]],
           blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) {
            setEvent(.toolResult, at: at)
            return
        }
        guard let raw = Self.text(of: message["content"]) else { return }
        let text = Self.promptText(raw)
        if text.hasPrefix("[Request interrupted") {
            setEvent(.interrupted, at: at)
            return
        }
        // A slash command's own lines (`<command-name>`, `<local-command-
        // stdout>`) start no turn of the model.
        if text.hasPrefix("<command-") || text.hasPrefix("<local-command") { return }
        setEvent(.userInput, at: at)
        let starter = Self.starter(of: object, text: text)
        set(\.lastInputBy, starter)
        // Only what a person typed is shown as the last prompt; a scheduled
        // task or another session's message also starts a turn.
        if starter == .person, !text.isEmpty, !text.hasPrefix("<") {
            set(\.lastPrompt, SessionDigestText.snippet(text, limit: SessionDigest.userInputLimit))
        }
    }

    /// A PR link as the digest keeps it: https with a host and nothing that
    /// could carry a secret (no user or password, no query, no fragment).
    static func prLink(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    /// Who wrote a prompt: automation when its origin is not a person or it is
    /// a scheduled task's prompt.
    static func starter(of object: [String: Any], text: String) -> SessionStarter {
        let kind = (object["origin"] as? [String: Any])?["kind"] as? String
        if let kind, kind != "human" { return .automation }
        return text.hasPrefix("<scheduled-task") ? .automation : .person
    }

    /// The text of a prompt as the digest shows it: without the
    /// `<system-reminder>` blocks Claude Code adds, and with text pasted into
    /// the desktop app (`<pasted_content …>…</pasted_content>`) only when the
    /// person wrote nothing around it. Measured 2026-12-08: of 110 sessions a
    /// person started, 19 began with a reminder and 23 with a paste.
    static func promptText(_ raw: String) -> String {
        let text = split(raw, open: "<system-reminder>", close: "</system-reminder>").outside
        guard text.contains("<pasted_content") else { return text }
        let paste = split(text, open: "<pasted_content", close: "</pasted_content>")
        return paste.outside.isEmpty ? paste.inside : paste.outside
    }

    /// `text` as what lies outside the blocks from `open` to `close` and what
    /// lies inside them, after the end of the opening tag; each trimmed. An
    /// unclosed block runs to the end.
    static func split(_ text: String, open: String, close: String) -> (outside: String, inside: String) {
        var rest = Substring(text)
        var outside = "", inside = ""
        while let start = rest.range(of: open) {
            outside += rest[..<start.lowerBound]
            guard let tagEnd = rest[start.lowerBound...].firstIndex(of: ">") else { rest = rest[rest.endIndex...]; break }
            let body = rest[rest.index(after: tagEnd)...]
            guard let end = body.range(of: close) else {
                inside += body
                rest = rest[rest.endIndex...]
                break
            }
            inside += body[..<end.lowerBound] + "\n"
            rest = rest[end.upperBound...]
        }
        outside += rest
        return (outside.trimmingCharacters(in: .whitespacesAndNewlines), inside.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The text of a message's content: the string itself, or its text
    /// blocks joined.
    static func text(of content: Any?) -> String? {
        if let string = content as? String { return string.isEmpty ? nil : string }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { block -> String? in
            guard (block["type"] as? String) == "text" else { return nil }
            return block["text"] as? String
        }
        let joined = texts.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

extension ClaudeLogHead {
    /// How far into a log its head is read.
    static let readLimit = 64 * 1024

    /// The head of a log: its `derived-from` record, its first `cwd`, and its
    /// first prompt, from at most `readLimit` bytes.
    static func read(fileURL: URL) -> ClaudeLogHead {
        var head = ClaudeLogHead()
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return head }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: readLimit), !data.isEmpty else { return head }
        // A line the cap cuts through does not parse; nothing else is lost.
        for (index, line) in data.split(separator: 0x0A, omittingEmptySubsequences: true).enumerated() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if index == 0, (object["type"] as? String) == "derived-from",
               let sessions = object["sessions"] as? [[String: Any]] {
                head.derivedFrom = sessions.compactMap { element in
                    SessionDigestText.field(element["id"] as? String, max: SessionDigestText.idLimit)
                }
            }
            if head.firstCwd == nil {
                head.firstCwd = SessionDigestText.field(object["cwd"] as? String, max: SessionDigestText.pathLimit)
            }
            if head.startedBy == nil, (object["type"] as? String) == "user",
               (object["isMeta"] as? Bool) != true, (object["isCompactSummary"] as? Bool) != true,
               let raw = ClaudeLogDigestParser.text(of: (object["message"] as? [String: Any])?["content"]) {
                let text = ClaudeLogDigestParser.promptText(raw)
                // Slash commands and interruptions are not the first prompt.
                if !text.isEmpty, !text.hasPrefix("[Request interrupted"),
                   !text.hasPrefix("<command-"), !text.hasPrefix("<local-command") {
                    let starter = ClaudeLogDigestParser.starter(of: object, text: text)
                    head.startedBy = starter
                    if starter == .person, !text.hasPrefix("<") {
                        head.firstPrompt = SessionDigestText.snippet(text, limit: SessionDigest.titleLimit)
                    }
                }
            }
            if head.firstCwd != nil, head.startedBy != nil { break }
        }
        return head
    }
}
#endif
