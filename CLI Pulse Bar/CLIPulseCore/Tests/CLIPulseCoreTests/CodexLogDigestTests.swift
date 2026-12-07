import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A2): reading Codex rollouts into a `CodexLogDigest`. Record shapes
/// follow Codex CLI 0.13x's (key names surveyed on 2026-12-08); every value
/// is made up.
final class CodexLogDigestTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexLogDigestTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    static func stamp(_ second: Int) -> String {
        String(format: "2026-12-08T02:%02d:%02d.000Z", second / 60, second % 60)
    }

    static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func meta(originator: String = "codex_cli_rs", source: Any = "cli", sessionId: String? = nil) -> String {
        var payload: [String: Any] = ["id": "t-1", "cwd": "/tmp/demo-project", "originator": originator, "source": source,
                                      "cli_version": "0.130.0", "context_window": 258_400,
                                      "git": ["branch": "main", "commit_hash": "abc"]]
        if let sessionId { payload["session_id"] = sessionId }
        return json(["type": "session_meta", "timestamp": stamp(0), "payload": payload])
    }

    static func event(_ type: String, at second: Int, _ fields: [String: Any] = [:]) -> String {
        var payload = fields
        payload["type"] = type
        return json(["type": "event_msg", "timestamp": stamp(second), "payload": payload])
    }

    static func item(_ type: String, at second: Int, _ fields: [String: Any] = [:]) -> String {
        var item = fields
        item["type"] = type
        item["id"] = "i-\(second)"
        return event("item_completed", at: second, ["item": item, "turn_id": "u-1", "thread_id": "t-1"])
    }

    static func userMessage(_ text: String, at second: Int) -> String {
        item("UserMessage", at: second, ["content": [["type": "text", "text": text, "text_elements": [] as [Any]]]])
    }

    static func agentMessage(_ text: String, at second: Int, questions: [[String: Any]]? = nil) -> String {
        var fields: [String: Any] = ["content": [["type": "Text", "text": text]], "phase": "final_answer"]
        if let questions { fields["questions"] = questions; fields["delivery"] = "async" }
        return item("AgentMessage", at: second, fields)
    }

    static func tokenCount(input: Int, at second: Int) -> String {
        let usage: [String: Any] = ["input_tokens": input, "cached_input_tokens": input / 2, "output_tokens": 10,
                                    "reasoning_output_tokens": 0, "total_tokens": input + 10, "cache_write_input_tokens": 0]
        return event("token_count", at: second, ["info": ["last_token_usage": usage, "total_token_usage": usage,
                                                          "model_context_window": 258_400]])
    }

    static func responseItem(_ text: String, at second: Int) -> String {
        json(["type": "response_item", "timestamp": stamp(second),
              "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]])
    }

    /// One finished turn, then bookkeeping.
    private let turn: [String] = [
        meta(),
        event("task_started", at: 1, ["model_context_window": 258_400, "turn_id": "u-1"]),
        userMessage("please fix the parser", at: 1),
        item("Reasoning", at: 2, ["summary_text": ["thinking"]]),
        agentMessage("Looking at it.", at: 3),
        item("CommandExecution", at: 4, ["command": "ls", "status": "completed", "exit_code": 0]),
        tokenCount(input: 5000, at: 4),
        agentMessage("Fixed it.", at: 5),
        tokenCount(input: 6000, at: 5),
        event("task_complete", at: 6, ["last_agent_message": "Fixed it.", "turn_id": "u-1"]),
        responseItem("Fixed it. event_msg mentioned in text", at: 6),
        json(["type": "turn_context", "timestamp": stamp(7), "payload": ["cwd": "/tmp/demo-project"]]),
    ]

    private func digest(_ lines: [String], order: SessionLogOrder = .oldestFirst) -> CodexLogDigest {
        var parser = CodexLogDigestParser(order: order)
        for line in order == .oldestFirst ? lines : lines.reversed() { parser.consume(Data(line.utf8)) }
        return parser.digest
    }

    func test_both_orders_give_the_newest_value_of_every_field() {
        for order in [SessionLogOrder.oldestFirst, .newestFirst] {
            let d = digest(turn, order: order)
            XCTAssertEqual(d.lastPrompt, "please fix the parser", "\(order)")
            XCTAssertEqual(d.lastAssistantText, "Fixed it.")
            XCTAssertEqual(d.contextTokens, 6000)
            XCTAssertEqual(d.contextWindow, 258_400)
            // Bookkeeping after task_complete is not an event.
            XCTAssertEqual(d.lastEvent?.event, .turnEnded)
            XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(6)))
        }
    }

    func test_events() {
        XCTAssertEqual(digest([Self.event("task_started", at: 1)]).lastEvent?.event, .turnStarted)
        XCTAssertEqual(digest([Self.userMessage("go", at: 1)]).lastEvent?.event, .userInput)
        XCTAssertEqual(digest([Self.item("CommandExecution", at: 1)]).lastEvent?.event, .toolResult)
        XCTAssertEqual(digest([Self.item("Reasoning", at: 1)]).lastEvent?.event, .toolResult)
        XCTAssertEqual(digest([Self.agentMessage("working on it", at: 1)]).lastEvent?.event, .toolResult)
        XCTAssertEqual(digest([Self.agentMessage("Which one?", at: 1, questions: [["title": "pick", "options": ["a", "b"]]])]).lastEvent?.event, .askedUser)
        XCTAssertEqual(digest([Self.item("ContextCompaction", at: 1)]).lastEvent?.event, .compaction)
        XCTAssertEqual(digest([Self.json(["type": "compacted", "timestamp": Self.stamp(1), "payload": ["message": "m"]])]).lastEvent?.event, .compaction)
        XCTAssertEqual(digest([Self.event("turn_aborted", at: 1, ["reason": "interrupted"])]).lastEvent?.event, .interrupted)
        // A turn that failed, and one whose error is null.
        let failed = Self.event("task_complete", at: 1, ["error": ["codex_error_info": "usage_limit_exceeded", "message": "made-up text"],
                                                         "last_agent_message": NSNull()])
        XCTAssertEqual(digest([failed]).lastEvent?.event, .failed)
        XCTAssertNil(digest([failed]).lastAssistantText, "the error's text is not kept")
        XCTAssertEqual(digest([Self.event("task_complete", at: 1, ["error": NSNull()])]).lastEvent?.event, .turnEnded)
        // Not events.
        XCTAssertNil(digest([Self.tokenCount(input: 1, at: 1), Self.responseItem("x", at: 1), Self.meta(),
                             Self.event("thread_settings_applied", at: 1), Self.event("token_count", at: 1, ["info": NSNull()])]).lastEvent)
    }

    func test_a_wrapped_message_is_input_but_not_a_prompt() {
        let d = digest([Self.userMessage("typed", at: 1),
                        Self.userMessage("<send_user_message_question_reply>a</send_user_message_question_reply>", at: 2)])
        XCTAssertEqual(d.lastPrompt, "typed")
        XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(2)))
    }

    func test_broken_and_missing_input_does_not_crash() {
        let d = digest(["", "{", "event_msg", "[1]", "{\"type\":\"event_msg\"}",
                        Self.json(["type": "event_msg", "payload": ["type": "item_completed"]]),
                        Self.json(["type": "event_msg", "timestamp": Self.stamp(1), "payload": ["type": "item_completed", "item": "x"]])])
        XCTAssertEqual(d.lastEvent, nil)
        XCTAssertEqual(d.lastRecordAt, CostUsageScanner.instantFromTimestamp(Self.stamp(1)))
    }

    func test_only_a_session_a_person_started_waits_for_a_prompt() {
        let lines = [Self.agentMessage("Done.", at: 1), Self.tokenCount(input: 9, at: 1), Self.event("task_complete", at: 2)]
        for needsPrompt in [false, true] {
            var parser = CodexLogDigestParser(order: .newestFirst, needsPrompt: needsPrompt)
            for line in lines.reversed() { parser.consume(Data(line.utf8)) }
            XCTAssertEqual(parser.isSatisfied, !needsPrompt, "needsPrompt \(needsPrompt)")
        }
    }

    func test_head_and_who_started_the_session() throws {
        let head = try XCTUnwrap(CodexLogHead.parse(Data(Self.meta(sessionId: "parent-1").utf8)))
        XCTAssertEqual(head.sessionId, "parent-1", "a subagent's rollout names its parent")
        XCTAssertEqual(head.threadId, "t-1")
        XCTAssertEqual(head.cwd, "/tmp/demo-project")
        XCTAssertEqual(head.branch, "main")
        XCTAssertEqual(head.contextWindow, 258_400)
        XCTAssertEqual(head.startedBy, .person)
        XCTAssertEqual(CodexLogHead.parse(Data(Self.meta().utf8))?.sessionId, "t-1")

        let cases: [(String, Any, SessionStarter)] = [
            ("codex_cli_rs", "cli", .person), ("Codex Desktop", "vscode", .person), ("codex_vscode", "vscode", .person),
            ("codex_exec", "exec", .automation), ("codex_cli_rs", "exec", .automation),
            ("Claude Code", "cli", .automation), ("codex_cli_rs", ["subagent": "review"], .automation),
        ]
        for (originator, source, expected) in cases {
            XCTAssertEqual(CodexLogHead.parse(Data(Self.meta(originator: originator, source: source).utf8))?.startedBy,
                           expected, "\(originator) \(source)")
        }
        XCTAssertNil(CodexLogHead.parse(Data(Self.event("task_started", at: 1).utf8)), "not a session_meta")
    }

    func test_reads_a_plain_rollout_backwards_and_a_compressed_one_whole() throws {
        let content = Data((turn.joined(separator: "\n") + "\n").utf8)
        let plain = folder.appendingPathComponent("rollout-demo.jsonl")
        try content.write(to: plain)
        let compressed = folder.appendingPathComponent("rollout-demo.jsonl.zst")
        try ZstdTestFrames.write(content, to: compressed)

        let fromPlain = try CodexLogDigest.read(fileURL: plain, needsPrompt: true)
        let fromCompressed = try CodexLogDigest.read(fileURL: compressed, needsPrompt: true)
        XCTAssertEqual(fromPlain, fromCompressed)
        XCTAssertEqual(fromCompressed.lastAssistantText, "Fixed it.")
        XCTAssertEqual(CodexLogHead.read(fileURL: compressed)?.threadId, "t-1")
        XCTAssertEqual(CodexLogHead.read(fileURL: plain)?.threadId, "t-1")
    }

    func test_session_index_names_threads_and_a_later_line_renames() throws {
        let url = folder.appendingPathComponent("session_index.jsonl")
        let lines = [
            Self.json(["id": "t-1", "thread_name": "first name", "updated_at": "2026-12-08T01:00:00Z"]),
            "not json",
            Self.json(["id": "t-2", "thread_name": "  other\n thread  ", "updated_at": "2026-12-08T01:00:00Z"]),
            Self.json(["id": "t-1", "thread_name": "second name", "updated_at": "2026-12-08T02:00:00Z"]),
            Self.json(["id": "t-3", "thread_name": "key ghp_" + String(repeating: "F", count: 36)]),
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: url)
        let names = CodexSessionIndex.read(fileURL: url)
        XCTAssertEqual(names["t-1"], "second name")
        XCTAssertEqual(names["t-2"], "other thread")
        XCTAssertFalse(names["t-3"]?.contains("ghp_") ?? true)
        XCTAssertEqual(CodexSessionIndex.read(fileURL: folder.appendingPathComponent("missing.jsonl")), [:])
    }
}

#endif
