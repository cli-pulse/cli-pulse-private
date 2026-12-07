import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A1): reading Claude Code log lines into a `ClaudeLogDigest`. Record
/// shapes follow Claude Code 2.1.335's (key names surveyed on 2026-12-08);
/// every value is made up.
final class ClaudeLogDigestTests: XCTestCase {
    static let t0 = "2026-12-08T01:00:00.000Z"

    static func stamp(_ second: Int) -> String {
        String(format: "2026-12-08T01:%02d:%02d.000Z", second / 60, second % 60)
    }

    static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func common(_ type: String, _ second: Int) -> [String: Any] {
        ["type": type, "timestamp": stamp(second), "cwd": "/tmp/demo-project", "gitBranch": "main",
         "entrypoint": "cli", "sessionId": "s-1", "isSidechain": false]
    }

    static func user(_ text: String, at second: Int, origin: String? = "human") -> String {
        var o = common("user", second)
        o["message"] = ["role": "user", "content": text]
        if let origin { o["origin"] = ["kind": origin] }
        return json(o)
    }

    static func toolResult(at second: Int) -> String {
        var o = common("user", second)
        o["message"] = ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]
        return json(o)
    }

    static func assistant(_ blocks: [[String: Any]], stop: String, at second: Int, usage: [String: Int]? = nil, extra: [String: Any] = [:]) -> String {
        var o = common("assistant", second)
        var message: [String: Any] = ["role": "assistant", "content": blocks, "stop_reason": stop]
        if let usage { message["usage"] = usage }
        o["message"] = message
        for (k, v) in extra { o[k] = v }
        return json(o)
    }

    static func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }
    static func toolUse(_ name: String) -> [String: Any] { ["type": "tool_use", "id": "t1", "name": name, "input": [:] as [String: Any]] }

    static func title(_ s: String) -> String { json(["type": "custom-title", "customTitle": s, "sessionId": "s-1"]) }
    static func lastPrompt(_ s: String) -> String { json(["type": "last-prompt", "lastPrompt": s, "leafUuid": "u", "sessionId": "s-1"]) }
    static func system(_ subtype: String, at second: Int) -> String {
        var o = common("system", second); o["subtype"] = subtype; return json(o)
    }
    static func costState() -> String { json(["type": "cost-state", "sessionId": "s-1", "totalCostUSD": 1]) }

    private func digest(_ lines: [String], order: ClaudeLogDigestParser.Order = .oldestFirst) -> ClaudeLogDigest {
        var parser = ClaudeLogDigestParser(order: order)
        let ordered = order == .oldestFirst ? lines : lines.reversed()
        for line in ordered { parser.consume(Data(line.utf8)) }
        return parser.digest
    }

    private let session: [String] = [
        title("first name"),
        user("please fix the parser", at: 1),
        assistant([text("Looking.")], stop: "tool_use", at: 2),
        assistant([toolUse("Read")], stop: "tool_use", at: 2, usage: ["input_tokens": 10, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 50, "output_tokens": 7]),
        toolResult(at: 3),
        title("second name"),
        assistant([text("Fixed it.")], stop: "end_turn", at: 4, usage: ["input_tokens": 12, "cache_read_input_tokens": 1100, "cache_creation_input_tokens": 0, "output_tokens": 9]),
        system("stop_hook_summary", at: 5),
        costState(),
        lastPrompt("please fix the parser"),
        json(["type": "pr-link", "prUrl": "https://github.com/example/demo/pull/7", "prNumber": 7, "prRepository": "example/demo", "sessionId": "s-1", "timestamp": stamp(6)]),
    ]

    func test_both_orders_give_the_newest_value_of_every_field() {
        for order in [ClaudeLogDigestParser.Order.oldestFirst, .newestFirst] {
            let d = digest(session, order: order)
            XCTAssertEqual(d.title, "second name", "\(order)")
            XCTAssertEqual(d.lastPrompt, "please fix the parser")
            XCTAssertEqual(d.lastAssistantText, "Fixed it.")
            XCTAssertEqual(d.prURL, "https://github.com/example/demo/pull/7")
            XCTAssertEqual(d.cwd, "/tmp/demo-project")
            XCTAssertEqual(d.branch, "main")
            XCTAssertEqual(d.entrypoint, "cli")
            XCTAssertEqual(d.contextTokens, 12 + 1100 + 0)
            // The bookkeeping after end_turn is not an event.
            XCTAssertEqual(d.lastEvent?.event, .turnEnded)
            XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(4)))
        }
    }

    func test_events() {
        XCTAssertEqual(digest([Self.user("go", at: 1)]).lastEvent?.event, .userInput)
        XCTAssertEqual(digest([Self.assistant([Self.toolUse("Bash")], stop: "tool_use", at: 1)]).lastEvent?.event, .toolCall)
        XCTAssertEqual(digest([Self.assistant([Self.toolUse("AskUserQuestion")], stop: "tool_use", at: 1)]).lastEvent?.event, .askedUser)
        XCTAssertEqual(digest([Self.toolResult(at: 1)]).lastEvent?.event, .toolResult)
        XCTAssertEqual(digest([Self.assistant([Self.text("no")], stop: "refusal", at: 1)]).lastEvent?.event, .failed)
        XCTAssertEqual(digest([Self.assistant([Self.text("API Error")], stop: "stop_sequence", at: 1, extra: ["isApiErrorMessage": true, "error": "rate_limit"])]).lastEvent?.event, .failed)
        XCTAssertEqual(digest([Self.user("[Request interrupted by user]", at: 1)]).lastEvent?.event, .interrupted)
        XCTAssertEqual(digest([Self.system("compact_boundary", at: 1)]).lastEvent?.event, .compaction)
        // A retried API error is still the model's turn.
        XCTAssertEqual(digest([Self.system("api_error", at: 1)]).lastEvent?.event, .toolResult)
        // Not events: bookkeeping, meta lines, slash-command output.
        XCTAssertNil(digest([Self.system("stop_hook_summary", at: 1), Self.costState(), Self.title("t")]).lastEvent)
        var meta = Self.common("user", 1); meta["isMeta"] = true; meta["message"] = ["role": "user", "content": "injected"]
        XCTAssertNil(digest([Self.json(meta)]).lastEvent)
        XCTAssertNil(digest([Self.user("<local-command-stdout>done</local-command-stdout>", at: 1)]).lastEvent)
        // An error key that is null is no error.
        XCTAssertEqual(digest([Self.assistant([Self.text("ok")], stop: "end_turn", at: 1, extra: ["error": NSNull()])]).lastEvent?.event, .turnEnded)
    }

    func test_only_what_a_person_typed_is_the_last_prompt() {
        let d = digest([
            Self.user("typed by me", at: 1),
            Self.user("scheduled task fired", at: 2, origin: "task-notification"),
            Self.user("message from another session", at: 3, origin: "peer"),
        ])
        XCTAssertEqual(d.lastPrompt, "typed by me")
        XCTAssertEqual(d.lastEvent?.event, .userInput, "an injected prompt still starts a turn")
        XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(3)))
    }

    func test_compaction_summary() {
        var o = Self.common("user", 1)
        o["isCompactSummary"] = true
        o["message"] = ["role": "user", "content": [["type": "text", "text": "This session is being continued.\n\nSummary: work on the parser."]]]
        let d = digest([Self.json(o)])
        XCTAssertEqual(d.compactSummaryHead, "This session is being continued. Summary: work on the parser.")
        XCTAssertEqual(d.lastEvent?.event, .compaction)
    }

    func test_broken_and_missing_input_does_not_crash() {
        let d = digest(["", "{", "not json", "[1,2]", "{\"type\":5}", Self.json(["type": "assistant"]),
                        Self.json(["type": "user", "message": "x"]), Self.json(["type": "custom-title"])])
        XCTAssertEqual(d, ClaudeLogDigest())
    }

    func test_text_is_redacted_before_it_is_cut() throws {
        // A key that starts inside the title's limit and ends past it.
        let key = "sk-ant-" + String(repeating: "A", count: 40)
        let prefix = String(repeating: "t", count: SessionDigest.titleLimit - 10)
        let d = digest([Self.title(prefix + key)])
        let title = try XCTUnwrap(d.title)
        XCTAssertFalse(title.contains("sk-ant-"), "no part of the key: \(title)")
        XCTAssertFalse(title.contains("AAAA"))
        XCTAssertLessThanOrEqual(title.count, SessionDigest.titleLimit)
    }

    func test_the_parser_is_satisfied_once_the_newest_fields_are_found() {
        var parser = ClaudeLogDigestParser(order: .newestFirst)
        for line in session.reversed() {
            parser.consume(Data(line.utf8))
            if parser.isSatisfied { break }
        }
        XCTAssertTrue(parser.isSatisfied)
        XCTAssertEqual(parser.digest.title, "second name")
    }

    func test_head_reads_derived_from_ids_first_cwd_and_first_prompt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeLogHead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let derived = Self.json(["type": "derived-from", "v": 1, "sessionId": "s-2", "sessions": [
            ["type": "unknown", "via": "launch"],
            ["type": "claude_code_session", "via": "clear", "id": "s-1"],
        ]])
        let lines = [derived, Self.user("<command-name>/clear</command-name>", at: 1),
                     Self.user("scheduled", at: 2, origin: "task-notification"),
                     Self.user("the real first prompt", at: 3), Self.user("second prompt", at: 4)]
        let url = folder.appendingPathComponent("s-2.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let head = ClaudeLogHead.read(fileURL: url)
        XCTAssertEqual(head.derivedFrom, ["s-1"], "only elements with an id continue a log")
        XCTAssertEqual(head.firstCwd, "/tmp/demo-project")
        XCTAssertEqual(head.firstPrompt, "the real first prompt")
    }
}

#endif
