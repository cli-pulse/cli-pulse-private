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

    static func meta(originator: String = "codex_cli_rs", source: Any = "cli", sessionId: String? = nil,
                     _ extra: [String: Any] = [:]) -> String {
        var payload: [String: Any] = ["id": "t-1", "cwd": "/tmp/demo-project", "originator": originator, "source": source,
                                      "cli_version": "0.130.0", "context_window": 258_400,
                                      "git": ["branch": "main", "commit_hash": "abc"]]
        if let sessionId { payload["session_id"] = sessionId }
        payload.merge(extra) { _, new in new }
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
        XCTAssertEqual(digest([Self.agentMessage("Which one?", at: 1, questions: [["title": "pick", "options": ["a", "b"]]])]).lastEvent?.event, .toolResult,
                       "Codex asks without stopping")
        XCTAssertEqual(digest([Self.item("ContextCompaction", at: 1)]).lastEvent?.event, .compaction)
        XCTAssertEqual(digest([Self.json(["type": "compacted", "timestamp": Self.stamp(1), "payload": ["message": "m"]])]).lastEvent?.event, .compaction)
        XCTAssertEqual(digest([Self.event("turn_aborted", at: 1, ["reason": "interrupted"])]).lastEvent?.event, .interrupted)
        XCTAssertEqual(digest([Self.event("turn_aborted", at: 1, ["reason": "review_ended"])]).lastEvent?.event, .failed,
                       "only the person stopping the turn is an interruption")
        XCTAssertEqual(digest([Self.event("turn_aborted", at: 1)]).lastEvent?.event, .failed)
        // Spaced JSON is still read.
        let spaced = "{\"timestamp\": \"\(Self.stamp(1))\", \"type\": \"event_msg\", \"payload\": {\"type\": \"task_started\"}}"
        XCTAssertEqual(digest([spaced]).lastEvent?.event, .turnStarted)
        let spacedCompaction = "{\"timestamp\": \"\(Self.stamp(1))\", \"type\": \"compacted\", \"payload\": {}}"
        XCTAssertEqual(digest([spacedCompaction]).lastEvent?.event, .compaction)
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

    func test_the_prompt_is_what_was_typed_not_the_attached_context() {
        let files = "# Files mentioned by the user:\n\n## notes.md: /tmp/demo-project/notes.md\n\n"
        let cases: [(message: String, typed: String?)] = [
            ("  fix the parser\n", "fix the parser"),
            (files + "## My request for Codex:\nfix the parser\n", "fix the parser"),
            (files + "## My request:\nfix the parser\nand the lexer", "fix the parser\nand the lexer"),
            ("# Review findings:\n\n## Finding 1\nUnused import\n\n## My request:\n\nfix them", "fix them"),
            ("# Context from my IDE setup:\r\n\r\n## Open tabs:\r\n- a.swift\r\n\r\n## My request for Codex:\r\nfix the parser\r\n",
             "fix the parser"),
            // The context quotes an older message: the last heading counts.
            (files + "## My request:\nan older one\n\n## My request:\nthe new one", "the new one"),
            ("<page_comment>\nwrong colour\n</page_comment>\n\n## My request:\nfix the colour", "fix the colour"),
            // The person's own Markdown, whole; the heading only inside a line.
            ("# Plan\n\n1. parser\n2. lexer", "# Plan\n\n1. parser\n2. lexer"),
            ("# Plan\nput it under ## My request: please", "# Plan\nput it under ## My request: please"),
            ("why does it print\n## My request:\nhere?", "why does it print\n## My request:\nhere?"),
            ("<send_user_message_question_reply>a</send_user_message_question_reply>", nil),
            (files + "## My request:\n", nil), (" \n", nil), ("", nil),
        ]
        for (message, typed) in cases {
            XCTAssertEqual(CodexLogDigestParser.typedText(message), typed, message)
        }
        XCTAssertEqual(digest([Self.userMessage(files + "## My request:\nfix the parser\nand the lexer", at: 1)]).lastPrompt,
                       "fix the parser and the lexer")
    }

    func test_a_message_with_only_files_keeps_the_prompt_before_it() {
        let onlyFiles = Self.userMessage("# Files mentioned by the user:\n\n## a.png: /tmp/a.png\n\n## My request for Codex:\n", at: 2)
        for order in [SessionLogOrder.oldestFirst, .newestFirst] {
            let d = digest([Self.userMessage("typed", at: 1), onlyFiles], order: order)
            XCTAssertEqual(d.lastPrompt, "typed", "\(order)")
            XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(2)), "still input, \(order)")
        }
    }

    func test_the_first_prompt_of_a_rollout() throws {
        func first(_ lines: [String]) throws -> [String?] {
            let content = Data((lines.joined(separator: "\n") + "\n").utf8)
            let plain = folder.appendingPathComponent("rollout-first.jsonl")
            try content.write(to: plain)
            let compressed = folder.appendingPathComponent("rollout-first.jsonl.zst")
            try ZstdTestFrames.write(content, to: compressed)
            return [CodexLogHead.firstPrompt(fileURL: plain), CodexLogHead.firstPrompt(fileURL: compressed)]
        }
        let wrapped = Self.userMessage("<environment_context>demo</environment_context>", at: 1)
        let prompts = [Self.userMessage("name the parser", at: 2), Self.userMessage("then the lexer", at: 3)]
        XCTAssertEqual(try first([Self.meta(), wrapped] + prompts), ["name the parser", "name the parser"])
        // So far in that a block read ends in the middle of its line, then in
        // the middle of what is looked through.
        let sizes = [Self.meta(), Self.responseItem("", at: 1), prompts[0]].map { $0.utf8.count + 1 }
        for padding in [64 * 1024 - sizes[0] - sizes[1] - sizes[2] / 2, 600 * 1024] {
            XCTAssertEqual(try first([Self.meta(), Self.responseItem(String(repeating: "x", count: padding), at: 1)] + prompts),
                           ["name the parser", "name the parser"], "after \(padding)")
        }
        let past = (0..<5).map { _ in Self.responseItem(String(repeating: "x", count: 256 * 1024), at: 1) }
        XCTAssertEqual(try first([Self.meta()] + past + prompts), [nil, nil], "past what is looked through")
        XCTAssertEqual(try first([Self.meta(), wrapped]), [nil, nil])
        XCTAssertNil(CodexLogHead.firstPrompt(fileURL: folder.appendingPathComponent("missing.jsonl")))
        // Cut like a title, and without what looks like a key.
        let long = try XCTUnwrap(try first([Self.meta(), Self.userMessage("use ghp_" + String(repeating: "F", count: 36) + " "
                                                                          + String(repeating: "word ", count: 60), at: 1)])[0])
        XCTAssertEqual(long.count, SessionDigest.titleLimit)
        XCTAssertFalse(long.contains("ghp_"), long)
    }

    func test_a_question_stays_open_until_a_message_or_a_new_turn() {
        let asked = Self.agentMessage("Which one?", at: 2, questions: [["title": "pick", "options": ["a", "b"]]])
        let worksOn = [Self.item("CommandExecution", at: 3), Self.agentMessage("Going on.", at: 4), Self.event("task_complete", at: 5)]
        let answer = Self.userMessage("<send_user_message_question_reply>a</send_user_message_question_reply>", at: 6)
        for order in [SessionLogOrder.oldestFirst, .newestFirst] {
            func open(_ lines: [String]) -> Bool? { digest([Self.userMessage("go", at: 1)] + lines, order: order).hasOpenQuestion }
            XCTAssertEqual(open([Self.agentMessage("No question.", at: 2)]), false, "\(order)")
            XCTAssertEqual(open([asked]), true, "\(order)")
            XCTAssertEqual(open([asked] + worksOn), true, "\(order): Codex asks without stopping")
            XCTAssertEqual(open([asked] + worksOn + [answer]), false, "\(order)")
            XCTAssertEqual(open([asked, Self.userMessage("never mind", at: 3)]), false, "\(order): any message")
            XCTAssertEqual(open([asked, answer, asked]), true, "\(order): asked again")
            // The message that began the next turn may be missing: too long to
            // read.
            let nextTurn = [Self.event("task_started", at: 7), Self.agentMessage("Done.", at: 8), Self.event("task_complete", at: 9)]
            XCTAssertEqual(open([asked] + worksOn + nextTurn), false, "\(order): a new turn")
            XCTAssertEqual(open([Self.event("task_started", at: 1), asked] + worksOn), true, "\(order): its own turn")
        }
        XCTAssertNil(digest([Self.event("task_complete", at: 1)]).hasOpenQuestion)
    }

    func test_broken_and_missing_input_does_not_crash() {
        let d = digest(["", "{", "event_msg", "[1]", "{\"type\":\"event_msg\"}",
                        Self.json(["type": "event_msg", "payload": ["type": "item_completed"]]),
                        Self.json(["type": "event_msg", "timestamp": Self.stamp(1), "payload": ["type": "item_completed", "item": "x"]])])
        XCTAssertEqual(d.lastEvent, nil)
        XCTAssertEqual(d.lastRecordAt, CostUsageScanner.instantFromTimestamp(Self.stamp(1)))
    }

    func test_a_record_that_only_mentions_an_event_is_not_one() {
        for order in [SessionLogOrder.oldestFirst, .newestFirst] {
            let d = digest(turn + [Self.responseItem("quoting \"event_msg\" and \"compacted\"", at: 9)], order: order)
            XCTAssertEqual(d.lastEvent?.event, .turnEnded, "\(order)")
            XCTAssertEqual(d.lastRecordAt, CostUsageScanner.instantFromTimestamp(Self.stamp(6)), "\(order)")
        }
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
        // The spellings the usage panel reads, so both name the same session.
        let camel = Self.meta(["sessionId": "parent-2"])
        XCTAssertEqual(CodexLogHead.parse(Data(camel.utf8))?.sessionId, "parent-2")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(camel.utf8)) as? [String: Any])
        XCTAssertEqual(CostUsageScanner.codexSessionId(sessionMeta: object), "parent-2")

        let cases: [(String, Any, SessionStarter)] = [
            ("codex_cli_rs", "cli", .person), ("Codex Desktop", "vscode", .person), ("codex_vscode", "vscode", .person),
            ("codex-tui", "cli", .person), ("codex_cli_rs", "unknown", .person),
            ("codex_exec", "exec", .automation), ("codex_cli_rs", "exec", .automation),
            ("codex_cli_rs", "subagent", .automation), ("codex_cli_rs", "mcp", .automation),
            ("Claude Code", "cli", .automation), ("codex_cli_rs", ["subagent": "review"], .automation),
        ]
        for (originator, source, expected) in cases {
            XCTAssertEqual(CodexLogHead.parse(Data(Self.meta(originator: originator, source: source).utf8))?.startedBy,
                           expected, "\(originator) \(source)")
        }
        let spawned = Self.meta(["parent_thread_id": "t-0"])
        XCTAssertEqual(CodexLogHead.parse(Data(spawned.utf8))?.startedBy, .automation, "a spawned thread")

        // Another app's chat, by the mark Codex writes for one a person
        // started; `codex exec` carries it too.
        let marked: [(String, Any, [String: Any], SessionStarter)] = [
            ("sample_desktop", "vscode", ["thread_source": "user"], .person),
            ("sample_desktop", "cli", ["thread_source": "user"], .person),
            ("sample_desktop", "vscode", [:], .automation),
            ("sample_desktop", "vscode", ["thread_source": "subagent"], .automation),
            ("Claude Code", "vscode", [:], .automation),
            ("codex_exec", "exec", ["thread_source": "user"], .automation),
            ("sample_desktop", "exec", ["thread_source": "user"], .automation),
            ("sample_desktop", ["subagent": "review"], ["thread_source": "user"], .automation),
            ("sample_desktop", "vscode", ["thread_source": "user", "parent_thread_id": "t-0"], .automation),
        ]
        for (originator, source, extra, expected) in marked {
            XCTAssertEqual(CodexLogHead.parse(Data(Self.meta(originator: originator, source: source, extra).utf8))?.startedBy,
                           expected, "\(originator) \(source) \(extra)")
        }
        XCTAssertNil(CodexLogHead.parse(Data(Self.event("task_started", at: 1).utf8)), "not a session_meta")
    }

    func test_reading_a_head_says_whether_to_try_again() throws {
        let url = folder.appendingPathComponent("rollout-head.jsonl")
        XCTAssertEqual(CodexLogHead.read(fileURL: url), .notYet, "not there yet")
        try Data(Self.meta().utf8).write(to: url)
        XCTAssertEqual(CodexLogHead.read(fileURL: url), .notYet, "the first line is still being written")
        try Data((Self.meta() + "\n").utf8).write(to: url)
        guard case .head(let head) = CodexLogHead.read(fileURL: url) else { return XCTFail("no head") }
        XCTAssertEqual(head.threadId, "t-1")
        try Data((Self.event("task_started", at: 1) + "\n").utf8).write(to: url)
        XCTAssertEqual(CodexLogHead.read(fileURL: url), .notARollout)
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
        for url in [compressed, plain] {
            guard case .head(let head) = CodexLogHead.read(fileURL: url) else { return XCTFail("no head \(url.lastPathComponent)") }
            XCTAssertEqual(head.threadId, "t-1")
        }

        // Blocks far smaller than a line: lines are put back together.
        let small = folder.appendingPathComponent("rollout-small.jsonl.zst")
        try ZstdTestFrames.raw(content, blockSize: 7).write(to: small)
        XCTAssertEqual(try CodexLogDigest.read(fileURL: small, needsPrompt: true), fromPlain)
    }

    func test_a_damaged_archive_keeps_what_was_read_before_the_damage() throws {
        let content = Data((turn.joined(separator: "\n") + "\n").utf8)
        let frame = ZstdTestFrames.raw(content, blockSize: 64)
        // Cut inside the last turn's task_complete: what came before it is kept.
        let cutAt = content.range(of: Data("task_complete".utf8))!.lowerBound
        let cut = folder.appendingPathComponent("rollout-cut.jsonl.zst")
        try frame.prefix(6 + cutAt / 64 * 67).write(to: cut)
        let partial = try CodexLogDigest.read(fileURL: cut, needsPrompt: true)
        XCTAssertEqual(partial.lastEvent?.event, .toolResult)
        XCTAssertEqual(partial.lastPrompt, "please fix the parser")
        // Damaged before any event: nothing to keep.
        let early = folder.appendingPathComponent("rollout-early.jsonl.zst")
        try frame.prefix(6 + 3 + 10).write(to: early)
        XCTAssertThrowsError(try CodexLogDigest.read(fileURL: early, needsPrompt: true))
    }

    func test_an_overlong_line_is_skipped_and_the_state_stays_right() throws {
        // A prompt holding an image: longer than a line is read.
        let image = Self.item("UserMessage", at: 8, ["content": [["type": "text", "text": "see this"],
                                                                 ["type": "image", "data": String(repeating: "A", count: SessionLogTail.maxLineLength)]]])
        let lines = turn + [Self.event("task_started", at: 7), image]
        let content = Data((lines.joined(separator: "\n") + "\n").utf8)
        let plain = folder.appendingPathComponent("rollout-image.jsonl")
        try content.write(to: plain)
        let compressed = folder.appendingPathComponent("rollout-image.jsonl.zst")
        try ZstdTestFrames.write(content, to: compressed)
        for url in [plain, compressed] {
            let d = try CodexLogDigest.read(fileURL: url, needsPrompt: true)
            XCTAssertEqual(d.lastEvent?.event, .turnStarted, url.lastPathComponent)
            XCTAssertEqual(d.lastPrompt, "please fix the parser", "the prompt before it")
        }
    }

    func test_an_overlong_answer_closes_the_question() throws {
        // Answered with an image: that line is longer than one is read.
        let image = Self.item("UserMessage", at: 8, ["content": [["type": "text", "text": "this one"],
                                                                 ["type": "image", "data": String(repeating: "A", count: SessionLogTail.maxLineLength)]]])
        let asked = turn.dropLast(3) + [Self.agentMessage("Which one?", at: 6, questions: [["title": "pick", "options": ["a", "b"]]]),
                                        Self.event("task_complete", at: 6)]
        let answered = asked + [Self.event("task_started", at: 7), image, Self.agentMessage("Done.", at: 9),
                                Self.tokenCount(input: 7000, at: 9), Self.event("task_complete", at: 10)]
        for (lines, open) in [(asked, true), (answered, false)] {
            let content = Data((lines.joined(separator: "\n") + "\n").utf8)
            let plain = folder.appendingPathComponent("rollout-answer.jsonl")
            try content.write(to: plain)
            let compressed = folder.appendingPathComponent("rollout-answer.jsonl.zst")
            try ZstdTestFrames.write(content, to: compressed)
            for url in [plain, compressed] {
                let d = try CodexLogDigest.read(fileURL: url, needsPrompt: true)
                XCTAssertEqual(d.lastEvent?.event, .turnEnded, url.lastPathComponent)
                XCTAssertEqual(d.hasOpenQuestion, open, url.lastPathComponent)
            }
        }
    }

    func test_a_finished_turn_stops_a_backward_read_early() throws {
        // Many older turns, then the newest: the read stops inside the newest.
        let older = (0..<400).flatMap { _ in turn.dropFirst() }
        let content = Data(((turn.prefix(1) + older + turn.dropFirst()).joined(separator: "\n") + "\n").utf8)
        let url = folder.appendingPathComponent("rollout-long.jsonl")
        try content.write(to: url)
        var parser = CodexLogDigestParser(order: .newestFirst, needsPrompt: true)
        let result = try SessionLogTail.backward(url: url, chunk: 4096) { line in
            parser.consume(line)
            return parser.isSatisfied
        }
        XCTAssertTrue(result.stoppedByVisitor)
        XCTAssertLessThan(result.bytesRead, content.count / 10)
        XCTAssertEqual(try CodexLogDigest.read(fileURL: url, needsPrompt: true), parser.digest)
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
        // The last line is still being written: not read yet.
        try Data((lines.joined(separator: "\n") + "\n" + #"{"id":"t-4","thread_na"#).utf8).write(to: url)
        let names = CodexSessionIndex.read(fileURL: url)
        XCTAssertEqual(names["t-1"], "second name")
        XCTAssertEqual(names["t-2"], "other thread")
        XCTAssertFalse(names["t-3"]?.contains("ghp_") ?? true)
        XCTAssertNil(names["t-4"])
        XCTAssertEqual(CodexSessionIndex.read(fileURL: folder.appendingPathComponent("missing.jsonl")), [:])
    }
}

#endif
