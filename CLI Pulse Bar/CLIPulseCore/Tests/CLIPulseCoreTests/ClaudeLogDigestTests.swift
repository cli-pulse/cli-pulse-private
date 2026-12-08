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

    /// A typed prompt the way Claude Code sends it with context: a
    /// `<system-reminder>` text block, then the prompt.
    static func userWithReminder(_ text: String, at second: Int) -> String {
        var o = common("user", second)
        o["message"] = ["role": "user", "content": [
            ["type": "text", "text": "<system-reminder>\nmade-up context\n</system-reminder>"],
            ["type": "text", "text": text],
        ]]
        o["origin"] = ["kind": "human"]
        return json(o)
    }

    static let scheduled = "<scheduled-task name=\"demo-task\">run the demo check</scheduled-task>"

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
            Self.user(Self.scheduled, at: 4),
        ])
        XCTAssertEqual(d.lastPrompt, "typed by me")
        XCTAssertEqual(d.lastEvent?.event, .userInput, "an injected prompt still starts a turn")
        XCTAssertEqual(d.lastEvent?.at, CostUsageScanner.instantFromTimestamp(Self.stamp(4)))
    }

    func test_who_wrote_the_newest_prompt() {
        let reply = [Self.user(Self.scheduled, at: 1), Self.assistant([Self.text("Checked.")], stop: "end_turn", at: 2),
                     Self.user("now check the docs too", at: 3), Self.assistant([Self.text("Done.")], stop: "end_turn", at: 4)]
        let notified = [Self.user("typed by me", at: 1), Self.assistant([Self.text("Started.")], stop: "end_turn", at: 2),
                        Self.user("a background task finished", at: 3, origin: "task-notification"),
                        Self.assistant([Self.text("It passed.")], stop: "end_turn", at: 4)]
        for order in [ClaudeLogDigestParser.Order.oldestFirst, .newestFirst] {
            XCTAssertEqual(digest(reply, order: order).lastInputBy, .person, "\(order)")
            XCTAssertEqual(digest(notified, order: order).lastInputBy, .automation, "\(order)")
            XCTAssertEqual(digest(Array(reply.prefix(2)), order: order).lastInputBy, .automation, "\(order)")
            XCTAssertNil(digest([Self.assistant([Self.text("Done.")], stop: "end_turn", at: 4)], order: order).lastInputBy)
        }
    }

    func test_system_reminders_are_not_part_of_the_prompt() {
        for order in [ClaudeLogDigestParser.Order.oldestFirst, .newestFirst] {
            let d = digest([Self.user("older", at: 1), Self.userWithReminder("typed after context", at: 2)], order: order)
            XCTAssertEqual(d.lastPrompt, "typed after context", "\(order)")
        }
        XCTAssertEqual(ClaudeLogDigestParser.promptText("a <system-reminder>x</system-reminder> b"), "a  b")
        XCTAssertEqual(ClaudeLogDigestParser.promptText("keep <system-reminder>never closed"), "keep")
        XCTAssertEqual(ClaudeLogDigestParser.promptText("<system-reminder>only</system-reminder>"), "")
        // A prompt that is only a reminder still starts a turn but is no prompt.
        var o = Self.common("user", 1)
        o["message"] = ["role": "user", "content": "<system-reminder>only</system-reminder>"]
        let d = digest([Self.json(o)])
        XCTAssertNil(d.lastPrompt)
        XCTAssertEqual(d.lastEvent?.event, .userInput)
    }

    func test_the_last_prompt_record_is_cleaned_like_a_prompt() {
        XCTAssertEqual(digest([Self.lastPrompt("<system-reminder>context</system-reminder>\ntyped words")]).lastPrompt, "typed words")
        XCTAssertNil(digest([Self.lastPrompt(Self.scheduled)]).lastPrompt)
    }

    func test_an_oversized_path_or_id_is_not_kept() throws {
        var o = Self.common("user", 1)
        o["cwd"] = "/" + String(repeating: "p", count: 2000)
        o["message"] = ["role": "user", "content": "go"]
        XCTAssertNil(digest([Self.json(o)]).cwd)
        XCTAssertEqual(digest([Self.json(o), Self.user("again", at: 2)]).cwd, "/tmp/demo-project")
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

    func test_pr_links_and_branches_carry_no_secrets() {
        XCTAssertEqual(ClaudeLogDigestParser.prLink("https://github.com/example/demo/pull/7"), "https://github.com/example/demo/pull/7")
        XCTAssertEqual(ClaudeLogDigestParser.prLink("https://github.com/example/demo/pull/7?token=abc#top"), "https://github.com/example/demo/pull/7")
        XCTAssertNil(ClaudeLogDigestParser.prLink("https://user:secret@github.com/example/demo/pull/7"))
        XCTAssertNil(ClaudeLogDigestParser.prLink("http://github.com/example/demo/pull/7"))
        XCTAssertNil(ClaudeLogDigestParser.prLink("not a link"))
        var o = Self.common("user", 1)
        o["gitBranch"] = "fix/ghp_" + String(repeating: "D", count: 36)
        o["message"] = ["role": "user", "content": "go"]
        let branch = digest([Self.json(o)]).branch ?? ""
        XCTAssertFalse(branch.contains("ghp_"), branch)
        XCTAssertTrue(branch.hasPrefix("fix/"), branch)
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

    func test_a_paste_is_the_prompt_only_when_nothing_was_typed_around_it() {
        let paste = "<pasted_content id=\"p1\">\npasted words\n</pasted_content>"
        XCTAssertEqual(ClaudeLogDigestParser.promptText(paste), "pasted words")
        XCTAssertEqual(ClaudeLogDigestParser.promptText(paste + "\nwhat does this mean?"), "what does this mean?")
        XCTAssertEqual(ClaudeLogDigestParser.promptText("<system-reminder>r</system-reminder>" + paste), "pasted words")
        XCTAssertEqual(ClaudeLogDigestParser.promptText("<pasted_content id=\"p1\">cut off"), "cut off")
        XCTAssertEqual(digest([Self.user(paste, at: 1)]).lastPrompt, "pasted words")
    }

    func test_only_a_session_a_person_started_waits_for_a_prompt() {
        // A scheduled run: everything but a typed prompt.
        let lines = [Self.title("nightly"), Self.user(Self.scheduled, at: 1),
                     Self.assistant([Self.text("Done.")], stop: "end_turn", at: 2)]
        for needsPrompt in [false, true] {
            var parser = ClaudeLogDigestParser(order: .newestFirst, needsPrompt: needsPrompt)
            for line in lines.reversed() { parser.consume(Data(line.utf8)) }
            XCTAssertNil(parser.digest.lastPrompt)
            XCTAssertEqual(parser.isSatisfied, !needsPrompt, "needsPrompt \(needsPrompt)")
        }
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
                     Self.user("[Request interrupted by user]", at: 2),
                     Self.userWithReminder("the real first prompt", at: 3), Self.user("second prompt", at: 4)]
        let url = folder.appendingPathComponent("s-2.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let head = ClaudeLogHead.read(fileURL: url)
        XCTAssertEqual(head.derivedFrom, ["s-1"], "only elements with an id continue a log")
        XCTAssertEqual(head.firstCwd, "/tmp/demo-project")
        XCTAssertEqual(head.firstPrompt, "the real first prompt")
        XCTAssertEqual(head.startedBy, .person)
    }

    func test_head_knows_a_session_automation_started() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeLogHead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let starts: [(String, String)] = [
            ("scheduled", Self.user(Self.scheduled, at: 1)),
            ("scheduled, notification origin", Self.user(Self.scheduled, at: 1, origin: "task-notification")),
            ("another session", Self.user("look at this", at: 1, origin: "peer")),
        ]
        for (name, first) in starts {
            let url = folder.appendingPathComponent("\(UUID().uuidString).jsonl")
            try Data([first, Self.user("typed later", at: 2)].joined(separator: "\n").utf8).write(to: url)
            let head = ClaudeLogHead.read(fileURL: url)
            XCTAssertEqual(head.startedBy, .automation, name)
            XCTAssertNil(head.firstPrompt, name)
        }
    }
}

#endif
