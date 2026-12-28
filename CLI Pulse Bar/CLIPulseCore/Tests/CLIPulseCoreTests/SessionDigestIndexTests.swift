import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A3): the session digest index over made-up Claude and Codex logs in
/// a temporary folder. Every file's modification date is set, so the clock is
/// the test's.
final class SessionDigestIndexTests: XCTestCase {
    private var folder: URL!
    private var claudeRoot: URL { folder.appendingPathComponent("claude/projects", isDirectory: true) }
    private var liveFolder: URL { folder.appendingPathComponent("claude/sessions", isDirectory: true) }
    private var codexRoot: URL { folder.appendingPathComponent("codex/sessions", isDirectory: true) }
    private var codexIndex: URL { folder.appendingPathComponent("codex/session_index.jsonl") }
    private var cacheFolder: URL { folder.appendingPathComponent("cache/session-digests", isDirectory: true) }
    private let clock = TestClock()

    /// 2026-12-08T01:00:00Z, where `ClaudeLogDigestTests.stamp(0)` is.
    static let base = CostUsageScanner.instantFromTimestamp("2026-12-08T01:00:00.000Z")!

    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = SessionDigestIndexTests.base.addingTimeInterval(2 * 3600)
        var now: Date {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionDigestIndexTests-\(UUID().uuidString)", isDirectory: true)
        for url in [claudeRoot, liveFolder, codexRoot] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func settings(growLimit: UInt64 = SessionDigestIndex.growLimit, maxSessions: Int = SessionDigestIndex.maxSessions,
                          processStart: @escaping @Sendable (Int32) -> Int? = { _ in nil }) -> SessionDigestIndex.Settings {
        let clock = clock
        var settings = SessionDigestIndex.Settings(
            sources: SessionDigestSources(claudeProjectsRoots: [claudeRoot],
                                          codexSessionsRoots: [codexRoot], codexSessionIndex: codexIndex),
            cacheDirectory: cacheFolder)
        settings.growLimit = growLimit
        settings.maxSessions = maxSessions
        settings.saveInterval = 0
        settings.now = { clock.now }
        settings.processStart = processStart
        return settings
    }

    private func started(_ settings: SessionDigestIndex.Settings) async -> SessionDigestIndex {
        let index = SessionDigestIndex(settings: settings)
        await index.start(role: .owner)
        return index
    }

    /// Writes `text` and dates the file `second` seconds after `base`.
    @discardableResult
    private func write(_ text: String, to url: URL, at second: Int) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try date(url, second)
        return url
    }

    private func append(_ text: String, to url: URL, at second: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        try date(url, second)
    }

    private func date(_ url: URL, _ second: Int) throws {
        try FileManager.default.setAttributes([.modificationDate: Self.base.addingTimeInterval(TimeInterval(second))],
                                              ofItemAtPath: url.path)
    }

    private func claudeLog(_ id: String, project: String = "-tmp-demo-project") -> URL {
        claudeRoot.appendingPathComponent(project, isDirectory: true).appendingPathComponent(id + ".jsonl")
    }

    private func lines(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n" }

    private typealias C = ClaudeLogDigestTests
    private typealias X = CodexLogDigestTests

    private var finishedTurn: [String] {
        [C.title("demo title"), C.user("please fix the parser", at: 1),
         C.assistant([C.toolUse("Read")], stop: "tool_use", at: 2), C.toolResult(at: 3),
         C.assistant([C.text("Fixed it.")], stop: "end_turn", at: 4)]
    }

    // MARK: - Reading

    func test_reads_claude_and_codex_sessions_under_the_usage_panel_keys() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let rollout = codexRoot.appendingPathComponent("2026/12/08/rollout-2026-12-08T02-00-00-t-1.jsonl")
        try write(lines([X.meta(), X.event("task_started", at: 1), X.userMessage("add a test", at: 1),
                         X.agentMessage("Added.", at: 5), X.tokenCount(input: 900, at: 5),
                         X.event("task_complete", at: 6, ["last_agent_message": "Added."])]), to: rollout, at: 3606)
        try write(X.json(["id": "t-1", "thread_name": "demo thread", "updated_at": "2026-12-08T02:00:00Z"]) + "\n",
                  to: codexIndex, at: 3606)

        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.key), ["codex:t-1", "claude:-tmp-demo-project/s-1"], "newest first")

        let claude = try XCTUnwrap(digests.last)
        XCTAssertEqual(claude.title, "demo title")
        XCTAssertEqual(claude.titleSource, .customTitle)
        XCTAssertEqual(claude.lastUserInput, "please fix the parser")
        XCTAssertEqual(claude.lastAssistantText, "Fixed it.")
        XCTAssertEqual(claude.state, .needsYou)
        XCTAssertEqual(claude.origin, .terminal)
        XCTAssertEqual(claude.cwd, "/tmp/demo-project")
        XCTAssertEqual(claude.logPaths, [claudeLog("s-1").path])

        let codex = try XCTUnwrap(digests.first)
        XCTAssertEqual(codex.title, "demo thread")
        XCTAssertEqual(codex.titleSource, .threadName)
        XCTAssertEqual(codex.lastUserInput, "add a test")
        XCTAssertEqual(codex.contextTokens, 900)
        XCTAssertEqual(codex.contextWindow, 258_400)
        XCTAssertEqual(codex.state, .needsYou)
        XCTAssertEqual(codex.origin, .terminal)
    }

    func test_a_finished_unattended_run_has_ended() async throws {
        // A scheduled task and a `codex exec` run, both finished two hours ago,
        // beside a person's session finished at the same time.
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Checked.")], stop: "end_turn", at: 4)]),
                  to: claudeLog("a-1"), at: 4)
        // A scheduled task a person then replied to, and one a background
        // task's notification continued.
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Checked.")], stop: "end_turn", at: 2),
                         C.user("now check the docs too", at: 3), C.assistant([C.text("Done.")], stop: "end_turn", at: 4)]),
                  to: claudeLog("a-2"), at: 4)
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Started.")], stop: "end_turn", at: 2),
                         C.user("a background task finished", at: 3, origin: "task-notification"),
                         C.assistant([C.text("It passed.")], stop: "end_turn", at: 4)]),
                  to: claudeLog("a-3"), at: 4)
        // A reply further back than the read goes: the `last-prompt` record
        // near the end says a person typed. And a notification after a
        // person's reply.
        let work = (0..<40).flatMap { _ in [C.assistant([C.toolUse("Read")], stop: "tool_use", at: 3), C.toolResult(at: 3)] }
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Checked.")], stop: "end_turn", at: 2),
                         C.user("now check the docs too", at: 3)] + work
                        + [C.title("demo title"), C.lastPrompt("now check the docs too"),
                           C.assistant([C.text("Done.")], stop: "end_turn", at: 4)]),
                  to: claudeLog("a-4"), at: 4)
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Checked.")], stop: "end_turn", at: 2),
                         C.user("now check the docs too", at: 3), C.lastPrompt("now check the docs too"),
                         C.assistant([C.text("Started.")], stop: "end_turn", at: 3),
                         C.user("a background task finished", at: 4, origin: "task-notification"),
                         C.assistant([C.text("It passed.")], stop: "end_turn", at: 4)]),
                  to: claudeLog("a-5"), at: 4)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let rollout = codexRoot.appendingPathComponent("2026/12/08/rollout-2026-12-08T01-00-00-t-2.jsonl")
        try write(lines([X.meta(originator: "codex_exec", source: "exec", ["id": "t-2"]),
                         X.event("task_started", at: 1), X.userMessage("run the check", at: 1),
                         X.agentMessage("Checked.", at: 5), X.event("task_complete", at: 6, ["last_agent_message": "Checked."])]),
                  to: rollout, at: 6)

        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        let byKey = Dictionary(uniqueKeysWithValues: digests.map { ($0.key, $0) })
        let scheduled = try XCTUnwrap(byKey["claude:-tmp-demo-project/a-1"])
        XCTAssertEqual(scheduled.origin, .automated)
        XCTAssertEqual(scheduled.state, .ended)
        XCTAssertEqual(scheduled.stateSince, Self.base.addingTimeInterval(4))
        let exec = try XCTUnwrap(byKey["codex:t-2"])
        XCTAssertEqual(exec.origin, .automated)
        XCTAssertEqual(exec.state, .ended)
        let person = try XCTUnwrap(byKey["claude:-tmp-demo-project/s-1"])
        XCTAssertEqual(person.origin, .terminal)
        XCTAssertEqual(person.state, .needsYou)
        let replied = try XCTUnwrap(byKey["claude:-tmp-demo-project/a-2"])
        XCTAssertEqual(replied.origin, .automated)
        XCTAssertEqual(replied.state, .needsYou, "a person is in it")
        let notified = try XCTUnwrap(byKey["claude:-tmp-demo-project/a-3"])
        XCTAssertEqual(notified.state, .ended)
        XCTAssertEqual(byKey["claude:-tmp-demo-project/a-4"]?.state, .needsYou, "a reply further back than the read")
        XCTAssertEqual(byKey["claude:-tmp-demo-project/a-5"]?.state, .needsYou, "a notification after a person's reply")

        // With Claude's live records unreadable, nothing says the scheduled
        // run's process is gone. Codex is the same as before.
        try FileManager.default.removeItem(at: liveFolder)
        let unknown = await started(settings())
        await unknown.refresh()
        let unknownDigests = await unknown.digests
        let unknownByKey = Dictionary(uniqueKeysWithValues: unknownDigests.map { ($0.key, $0) })
        XCTAssertEqual(unknownByKey["claude:-tmp-demo-project/a-1"]?.state, .needsYou)
        XCTAssertEqual(unknownByKey["codex:t-2"]?.state, .ended)
    }

    func test_a_sign_of_a_person_outlives_a_full_read_again() async throws {
        // A scheduled run a person replied to, read once.
        let url = claudeLog("a-1")
        try write(lines([C.user(C.scheduled, at: 1), C.assistant([C.text("Checked.")], stop: "end_turn", at: 2),
                         C.user("now check the docs too", at: 3), C.lastPrompt("now check the docs too"),
                         C.assistant([C.text("Done.")], stop: "end_turn", at: 3)]), to: url, at: 3)
        let index = await started(settings(growLimit: 64))
        await index.refresh()
        var digests = await index.digests
        XCTAssertEqual(digests.first?.state, .needsYou)

        // It grows past the append limit: read again from the end, and the read
        // stops before the reply.
        let work = (0..<40).flatMap { _ in [C.assistant([C.toolUse("Read")], stop: "tool_use", at: 4), C.toolResult(at: 4)] }
        try append(lines(work + [C.title("demo title"), C.assistant([C.text("Done again.")], stop: "end_turn", at: 5)]),
                   to: url, at: 5)
        await index.refresh()
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.tailReads, 1, "read again from the end")
        digests = await index.digests
        XCTAssertEqual(digests.first?.lastAssistantText, "Done again.")
        XCTAssertEqual(digests.first?.state, .needsYou)
    }

    func test_an_append_reads_only_the_new_bytes() async throws {
        let url = claudeLog("s-1")
        try write(lines(Array(finishedTurn.prefix(3))), to: url, at: 2)
        let index = await started(settings())
        await index.refresh()
        var stats = await index.lastScanStats
        XCTAssertEqual(stats.tailReads, 1)
        let v1 = await index.digests
        XCTAssertEqual(v1.first?.lastAssistantText, nil)

        let added = lines(Array(finishedTurn.suffix(2)))
        try append(added, to: url, at: 4)
        await index.refresh()
        stats = await index.lastScanStats
        XCTAssertEqual(stats.tailReads, 0)
        XCTAssertEqual(stats.headReads, 0)
        XCTAssertEqual(stats.appendReads, 1)
        XCTAssertEqual(stats.appendedLines, 2, "the two lines appended, nothing before them")
        let v2 = await index.digests
        XCTAssertEqual(v2.first?.lastAssistantText, "Fixed it.")
        let v3 = await index.digests
        XCTAssertEqual(v3.first?.title, "demo title", "kept from the first read")

        // Nothing changed: nothing is read.
        await index.refresh()
        stats = await index.lastScanStats
        XCTAssertEqual(stats.tailReads + stats.appendReads + stats.headReads, 0)
    }

    func test_a_codex_append_reads_only_the_new_lines() async throws {
        let url = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        try write(lines([X.meta(), X.event("task_started", at: 1), X.userMessage("first", at: 1)]), to: url, at: 3601)
        let index = await started(settings())
        await index.refresh()
        let added = [X.agentMessage("Done.", at: 5), X.tokenCount(input: 700, at: 5),
                     X.event("task_complete", at: 6, ["last_agent_message": "Done."])]
        try append(lines(added), to: url, at: 3606)
        await index.refresh()
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.appendReads, 1)
        XCTAssertEqual(stats.tailReads + stats.headReads, 0)
        XCTAssertEqual(stats.appendedLines, 3)
        let codexDigests = await index.digests
        let digest = try XCTUnwrap(codexDigests.first)
        XCTAssertEqual(digest.lastUserInput, "first")
        XCTAssertEqual(digest.lastAssistantText, "Done.")
        XCTAssertEqual(digest.contextTokens, 700)
        XCTAssertEqual(digest.state, .needsYou)
    }

    func test_a_line_still_being_written_is_read_once_it_is_finished() async throws {
        let url = claudeLog("s-1")
        let last = finishedTurn.last!
        let cut = last.index(last.startIndex, offsetBy: last.count / 2)
        try write(lines(Array(finishedTurn.dropLast())) + last[..<cut], to: url, at: 4)
        clock.now = Self.base.addingTimeInterval(10)
        let index = await started(settings())
        await index.refresh()
        let v4 = await index.digests
        XCTAssertEqual(v4.first?.state, .working, "the tool result is the last whole line")

        try append(String(last[cut...]) + "\n", to: url, at: 5)
        await index.refresh()
        let v5 = await index.lastScanStats
        XCTAssertEqual(v5.appendReads, 1)
        let v6 = await index.digests
        XCTAssertEqual(v6.first?.state, .needsYou)
        let v7 = await index.digests
        XCTAssertEqual(v7.first?.lastAssistantText, "Fixed it.")
    }

    func test_past_the_grow_limit_the_tail_is_read_again_and_the_name_kept() async throws {
        let url = claudeLog("s-1")
        try write(lines(finishedTurn), to: url, at: 4)
        let index = await started(settings())
        await index.refresh()

        // More than a tail read reaches: the name at the start is not seen.
        let filler = (0..<2200).map { C.user("more \($0) " + String(repeating: "x", count: 1000), at: 5) }
        try append(lines(filler + [C.assistant([C.text("Done again.")], stop: "end_turn", at: 6)]), to: url, at: 6)
        await index.refresh()
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.tailReads, 1)
        XCTAssertEqual(stats.appendReads, 0)
        let v8 = await index.digests
        let digest = try XCTUnwrap(v8.first)
        XCTAssertEqual(digest.lastAssistantText, "Done again.")
        XCTAssertEqual(digest.title, "demo title", "named before the tail read")
    }

    func test_a_shorter_or_replaced_file_is_read_again() async throws {
        let url = claudeLog("s-1")
        try write(lines(finishedTurn), to: url, at: 4)
        let index = await started(settings())
        await index.refresh()

        // Cut short.
        try write(lines([C.title("short name"), C.user("again", at: 5), C.assistant([C.text("Short.")], stop: "end_turn", at: 6)]),
                  to: url, at: 6)
        await index.refresh()
        let v9 = await index.lastScanStats
        XCTAssertEqual(v9.tailReads, 1)
        let v10 = await index.digests
        XCTAssertEqual(v10.first?.lastAssistantText, "Short.")

        // Another file in its place, longer: its own name or none. A line
        // ends where the last read stopped, so only the inode tells them apart.
        let shortSize = Int(try XCTUnwrap(FileStamp.of(url.path)).size)
        let first = C.user("new file", at: 7)
        let padding = shortSize - first.utf8.count - #"{"type":"progress","pad":""}"#.utf8.count - 2
        XCTAssertGreaterThan(padding, 0)
        let filler = #"{"type":"progress","pad":""# + String(repeating: "x", count: padding) + #""}"#
        let other = folder.appendingPathComponent("other.jsonl")
        try write(lines([first, filler] + Array(repeating: C.toolResult(at: 7), count: 5)
                        + [C.assistant([C.text("Replaced.")], stop: "end_turn", at: 8)]), to: other, at: 8)
        XCTAssertEqual(try Data(contentsOf: other)[shortSize - 1], UInt8(ascii: "\n"))
        XCTAssertEqual(rename(other.path, url.path), 0)
        await index.refresh()
        let v11 = await index.lastScanStats
        XCTAssertEqual(v11.tailReads, 1)
        let v12 = await index.lastScanStats
        XCTAssertEqual(v12.headReads, 1)
        let v13 = await index.digests
        let digest = try XCTUnwrap(v13.first)
        XCTAssertEqual(digest.lastAssistantText, "Replaced.")
        XCTAssertEqual(digest.title, "new file", "the old file's name is not kept")
        XCTAssertEqual(digest.titleSource, .firstPrompt)
    }

    func test_a_file_written_over_in_place_and_longer_is_read_again() async throws {
        let url = claudeLog("s-1")
        try write(lines(finishedTurn), to: url, at: 4)
        let index = await started(settings())
        await index.refresh()
        let before = try XCTUnwrap(FileStamp.of(url.path))

        // The same file, written over from its start.
        let rewritten = Data(lines([C.title("other name"), C.user("written over", at: 5)]
                                   + Array(repeating: C.toolResult(at: 5), count: 6)
                                   + [C.assistant([C.text("Written over.")], stop: "end_turn", at: 6)]).utf8)
        XCTAssertNotEqual(rewritten[Int(before.size) - 1], UInt8(ascii: "\n"), "no line ends where the last read stopped")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: rewritten)
        try handle.close()
        try date(url, 6)
        let after = try XCTUnwrap(FileStamp.of(url.path))
        XCTAssertEqual(after.inode, before.inode)
        XCTAssertGreaterThan(after.size, before.size)

        await index.refresh()
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.appendReads, 0)
        XCTAssertEqual(stats.tailReads, 1)
        let digests = await index.digests
        let digest = try XCTUnwrap(digests.first)
        XCTAssertEqual(digest.lastUserInput, "written over")
        XCTAssertEqual(digest.title, "other name")
    }

    func test_a_file_written_over_in_place_and_as_long_is_read_again() async throws {
        let url = claudeLog("s-1")
        try write(lines(finishedTurn), to: url, at: 4)
        let index = await started(settings())
        await index.refresh()
        let before = try XCTUnwrap(FileStamp.of(url.path))

        let rewritten = Data(lines(finishedTurn).replacingOccurrences(of: "Fixed it.", with: "Broke it.").utf8)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: rewritten)
        try handle.close()
        try date(url, 6)
        let after = try XCTUnwrap(FileStamp.of(url.path))
        XCTAssertEqual(after.inode, before.inode)
        XCTAssertEqual(after.size, before.size)

        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.first?.lastAssistantText, "Broke it.")
    }

    func test_a_codex_session_without_a_name_is_named_by_its_first_prompt() async throws {
        let turns = [X.event("task_started", at: 1), X.userMessage("add a parser", at: 1), X.event("task_complete", at: 2),
                     X.event("task_started", at: 3), X.userMessage("now test it", at: 3), X.event("task_complete", at: 4)]
        for (id, originator, source) in [("t-1", "codex_cli_rs", "cli"), ("t-2", "codex_cli_rs", "cli"), ("t-3", "codex_exec", "exec")] {
            try write(lines([X.meta(originator: originator, source: source, ["id": id])] + turns),
                      to: codexRoot.appendingPathComponent("2026/12/08/rollout-\(id).jsonl"), at: 3604)
        }
        try write(X.json(["id": "t-1", "thread_name": "demo thread"]) + "\n", to: codexIndex, at: 3604)
        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        let byId = Dictionary(uniqueKeysWithValues: digests.map { ($0.sessionId, $0) })
        XCTAssertEqual(byId["t-1"]?.title, "demo thread", "its name first")
        XCTAssertEqual(byId["t-1"]?.titleSource, .threadName)
        XCTAssertEqual(byId["t-1"]?.firstPrompt, "add a parser")
        XCTAssertEqual(byId["t-2"]?.title, "add a parser")
        XCTAssertEqual(byId["t-2"]?.titleSource, .firstPrompt)
        XCTAssertEqual(byId["t-2"]?.lastUserInput, "now test it")
        XCTAssertNil(byId["t-3"]?.title, "nobody typed in an automated run")
        XCTAssertNil(byId["t-3"]?.titleSource)
        XCTAssertNil(byId["t-3"]?.firstPrompt)
    }

    func test_a_codex_session_is_named_once_its_first_prompt_is_there() async throws {
        let url = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        try write(lines([X.meta()]), to: url, at: 3600)
        let index = await started(settings())
        await index.refresh()
        var digests = await index.digests
        XCTAssertNil(try XCTUnwrap(digests.first).title)

        try append(lines([X.event("task_started", at: 1), X.userMessage("add a parser", at: 1)]), to: url, at: 3601)
        await index.refresh()
        digests = await index.digests
        XCTAssertEqual(digests.first?.title, "add a parser")

        try append(lines([X.userMessage("now test it", at: 2)]), to: url, at: 3602)
        await index.refresh()
        digests = await index.digests
        XCTAssertEqual(digests.first?.title, "add a parser", "the first one stays")
        XCTAssertEqual(digests.first?.lastUserInput, "now test it")
    }

    /// The rest of a rollout that had no prompt in what is looked through is
    /// not looked at, nor is its start read again each time it grows.
    func test_the_first_prompt_is_not_looked_for_again_in_a_long_rollout() async throws {
        let url = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        let padding = X.responseItem(String(repeating: "x", count: CodexLogHead.promptReadLimit), at: 1)
        try write(lines([X.meta(), padding]), to: url, at: 3601)
        let index = await started(settings())
        await index.refresh()

        // Written over at its start, which only a second look would see.
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(lines([X.meta(), X.userMessage("add a parser", at: 1)]).utf8))
        try handle.close()
        try append(lines([X.userMessage("now test it", at: 2)]), to: url, at: 3602)
        await index.refresh()
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.appendReads, 1)
        let digests = await index.digests
        XCTAssertEqual(digests.first?.lastUserInput, "now test it")
        XCTAssertNil(try XCTUnwrap(digests.first).firstPrompt)
    }

    /// A long rollout that could not be opened at first was not looked
    /// through: its first prompt is looked for once it can be.
    func test_a_long_rollout_opened_late_gets_its_first_prompt() async throws {
        let url = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        let padding = X.responseItem(String(repeating: "x", count: CodexLogHead.promptReadLimit), at: 1)
        try write(lines([X.meta(), X.userMessage("add a parser", at: 1), padding]), to: url, at: 3601)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let index = await started(settings())
        await index.refresh()
        let unread = await index.digests
        XCTAssertEqual(unread, [], "it cannot be opened")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try append(lines([X.userMessage("now test it", at: 2)]), to: url, at: 3602)
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.first?.title, "add a parser")
        XCTAssertEqual(digests.first?.lastUserInput, "now test it")
    }

    /// A chat a person started in another app through Codex is theirs, but no
    /// link opens it in Codex's app.
    func test_another_apps_codex_session_gets_no_codex_link() async throws {
        let turn = [X.event("task_started", at: 1), X.userMessage("add a parser", at: 1), X.event("task_complete", at: 2)]
        for (id, originator, source) in [("t-1", "sample_desktop", "vscode"), ("t-2", "Codex Desktop", "vscode"),
                                         ("t-3", "sample_desktop", "cli")] {
            try write(lines([X.meta(originator: originator, source: source, ["id": id, "thread_source": "user"])] + turn),
                      to: codexRoot.appendingPathComponent("2026/12/08/rollout-\(id).jsonl"), at: 3602)
        }
        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: digests.map { ($0.sessionId, $0.origin) }),
                       ["t-1": .unknown, "t-2": .desktop, "t-3": .terminal])
    }

    func test_codex_names_are_read_again_only_when_their_index_changes() async throws {
        try write(lines([X.meta(), X.event("task_complete", at: 6)]),
                  to: codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl"), at: 3606)
        try write(X.json(["id": "t-1", "thread_name": "first name"]) + "\n", to: codexIndex, at: 3606)
        let index = await started(settings())
        await index.refresh()
        var stats = await index.lastScanStats
        XCTAssertEqual(stats.codexIndexReads, 1)
        var digests = await index.digests
        XCTAssertEqual(digests.first?.title, "first name")

        await index.refresh()
        stats = await index.lastScanStats
        XCTAssertEqual(stats.codexIndexReads, 0)

        try write(X.json(["id": "t-1", "thread_name": "second name"]) + "\n", to: codexIndex, at: 3700)
        await index.refresh()
        stats = await index.lastScanStats
        XCTAssertEqual(stats.codexIndexReads, 1)
        digests = await index.digests
        XCTAssertEqual(digests.first?.title, "second name")
    }

    // MARK: - Changed paths

    func test_a_refresh_of_changed_paths_reads_only_those() async throws {
        let one = claudeLog("s-1"), two = claudeLog("s-2")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        try write(lines(Array(finishedTurn.prefix(3))), to: two, at: 2)
        try write(lines([X.meta(), X.event("task_complete", at: 6)]),
                  to: codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl"), at: 3606)
        let index = await started(settings())
        await index.refresh()
        var stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 3)

        let finish = lines(Array(finishedTurn.suffix(2)))
        try append(finish, to: one, at: 4)
        try append(finish, to: two, at: 4)
        await index.refresh(changed: [one.path])
        stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 1, "only the path that was named")
        XCTAssertEqual(stats.appendReads, 1)
        var digests = await index.digests
        var byId = Dictionary(uniqueKeysWithValues: digests.map { ($0.sessionId, $0) })
        XCTAssertEqual(digests.count, 3)
        XCTAssertEqual(byId["s-1"]?.lastAssistantText, "Fixed it.")
        XCTAssertNil(byId["s-2"]?.lastAssistantText, "not named, not read")

        // Nothing named: nothing read, the states move on.
        await index.refresh(changed: [])
        stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 0)

        await index.refresh()
        digests = await index.digests
        byId = Dictionary(uniqueKeysWithValues: digests.map { ($0.sessionId, $0) })
        XCTAssertEqual(byId["s-2"]?.lastAssistantText, "Fixed it.")
    }

    func test_changed_paths_find_new_and_removed_logs() async throws {
        let one = claudeLog("s-1")
        try write(lines(finishedTurn), to: one, at: 4)
        let first = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        let second = codexRoot.appendingPathComponent("2026/12/08/rollout-t-2.jsonl")
        try write(lines([X.meta(), X.event("task_started", at: 1)]), to: first, at: 3601)
        try write(lines([X.meta(["id": "t-2"]), X.event("task_complete", at: 6)]), to: second, at: 3606)
        let index = await started(settings())
        await index.refresh()

        let two = claudeLog("s-2", project: "-tmp-other-project")
        try write(lines(finishedTurn), to: two, at: 5)
        await index.refresh(changed: [two.path])
        var ids = await index.digests.map(\.sessionId)
        XCTAssertEqual(Set(ids), ["s-1", "s-2", "t-1", "t-2"])

        try FileManager.default.removeItem(at: one)
        await index.refresh(changed: [one.path])
        ids = await index.digests.map(\.sessionId)
        XCTAssertEqual(Set(ids), ["s-2", "t-1", "t-2"])
        let cached = Set((SessionDigestIndex.loadCache(in: cacheFolder) ?? [:]).keys)
        XCTAssertFalse(cached.contains(one.path))

        // A Codex log already known: only it is read.
        try append(lines([X.event("task_complete", at: 9)]), to: first, at: 3609)
        await index.refresh(changed: [first.path])
        var stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 1)
        // A new one: the folders are listed again.
        let third = codexRoot.appendingPathComponent("2026/12/08/rollout-t-3.jsonl")
        try write(lines([X.meta(["id": "t-3"]), X.event("task_complete", at: 7)]), to: third, at: 3607)
        await index.refresh(changed: [third.path])
        stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 3)
        ids = await index.digests.map(\.sessionId)
        XCTAssertEqual(Set(ids), ["s-2", "t-1", "t-2", "t-3"])
    }

    func test_a_changed_subagent_log_keeps_its_session_working() async throws {
        clock.now = Self.base.addingTimeInterval(600)
        try FileManager.default.removeItem(at: liveFolder)
        try write(lines([C.user("go", at: 1), C.assistant([C.toolUse("Agent")], stop: "tool_use", at: 2)]), to: claudeLog("s-1"), at: 2)
        let index = await started(settings())
        await index.refresh()
        var digests = await index.digests
        XCTAssertEqual(digests.first?.state, .toolOrApproval)

        let subagent = claudeRoot.appendingPathComponent("-tmp-demo-project/s-1/subagents/workflows/w-1/agent-1.jsonl")
        try write(lines([C.user("sub task", at: 3), C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 595)]), to: subagent, at: 595)
        await index.refresh(changed: [subagent.path])
        digests = await index.digests
        XCTAssertEqual(digests.first?.state, .working)
        XCTAssertEqual(digests.count, 1)
    }

    func test_changed_paths_elsewhere_are_not_read() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.refresh()
        let notes = claudeRoot.appendingPathComponent("-tmp-demo-project/notes.txt")
        let hidden = claudeRoot.appendingPathComponent(".hidden/s-9.jsonl")
        let results = claudeRoot.appendingPathComponent("-tmp-demo-project/s-1/tool-results/r.jsonl")
        let outside = folder.appendingPathComponent("elsewhere/s-8.jsonl")
        for url in [notes, hidden, results, outside] { try write("{}\n", to: url, at: 6) }
        await index.refresh(changed: Set([notes, hidden, results, outside].map(\.path)))
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 0)
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.sessionId), ["s-1"])
    }

    func test_a_change_reported_through_the_real_folder_is_found() async throws {
        // Logs found through a linked folder; a watcher reports the real path.
        let realClaude = folder.appendingPathComponent("real-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: realClaude, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: claudeRoot)
        try FileManager.default.createSymbolicLink(at: claudeRoot, withDestinationURL: realClaude)
        try write(lines(Array(finishedTurn.prefix(3))), to: claudeLog("s-1"), at: 2)
        let index = await started(settings())
        await index.refresh()

        try append(lines(Array(finishedTurn.suffix(2))), to: claudeLog("s-1"), at: 4)
        // As FSEvents names it: every link resolved and `/private` kept,
        // where `resolvingSymlinksInPath` would drop it.
        let reported = try XCTUnwrap(realpath(claudeLog("s-1").path, nil))
        defer { free(reported) }
        let path = String(cString: reported)
        XCTAssertTrue(path.hasPrefix("/private/") && path.contains("/real-projects/"), path)
        await index.refresh(changed: [path])
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.appendReads, 1)
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.logPaths), [[claudeLog("s-1").path]], "kept under the path the folder was listed by")
        XCTAssertEqual(digests.first?.lastAssistantText, "Fixed it.")
    }

    func test_a_known_codex_log_reported_through_the_real_folder_is_the_only_one_read() async throws {
        let first = codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl")
        let second = codexRoot.appendingPathComponent("2026/12/08/rollout-t-2.jsonl")
        try write(lines([X.meta(), X.event("task_started", at: 1)]), to: first, at: 3601)
        try write(lines([X.meta(["id": "t-2"]), X.event("task_complete", at: 6)]), to: second, at: 3606)
        let index = await started(settings())
        await index.refresh()

        try append(lines([X.event("task_complete", at: 9)]), to: first, at: 3609)
        let reported = try XCTUnwrap(realpath(first.path, nil))
        defer { free(reported) }
        let path = String(cString: reported)
        XCTAssertTrue(path.hasPrefix("/private/"), path)
        await index.refresh(changed: [path])
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 1, "found in the listing, not listed again")
    }

    func test_a_refresh_of_changed_paths_drops_what_left_the_window() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.refresh()
        clock.now = Self.base.addingTimeInterval(SessionDigestIndex.window + 60)
        await index.refresh(changed: [])
        let digests = await index.digests
        XCTAssertEqual(digests, [])
        let cached = Set((SessionDigestIndex.loadCache(in: cacheFolder) ?? [:]).keys)
        XCTAssertEqual(cached, Set<String>())
    }

    func test_paths_changed_during_a_scan_are_read_after_it() async throws {
        let one = claudeLog("s-1"), two = claudeLog("s-2")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        try write(lines(Array(finishedTurn.prefix(3))), to: two, at: 2)
        let index = await started(settings())
        await index.refresh()
        let finish = lines(Array(finishedTurn.suffix(2)))
        try append(finish, to: one, at: 4)
        try append(finish, to: two, at: 4)
        await index.setBeforeCommit { [index] in
            await index.setBeforeCommit(nil)
            await index.refresh(changed: [two.path])
        }
        await index.refresh(changed: [one.path])
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.lastAssistantText), ["Fixed it.", "Fixed it."])
    }

    func test_a_folder_allowed_again_is_listed_by_the_next_refresh() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.forget(root: claudeRoot)
        await index.refresh()
        var digests = await index.digests
        XCTAssertEqual(digests, [])
        await index.allow(root: claudeRoot)
        await index.refresh(changed: [])
        digests = await index.digests
        XCTAssertEqual(digests.map(\.sessionId), ["s-1"])
    }

    func test_a_scan_thrown_away_leaves_its_paths_to_the_next() async throws {
        let one = claudeLog("s-1")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        let index = await started(settings())
        await index.refresh()
        try append(lines(Array(finishedTurn.suffix(2))), to: one, at: 4)
        // Another folder's grant taken back while the change is read.
        let root = codexRoot
        await index.setBeforeCommit { [index] in
            await index.setBeforeCommit(nil)
            await index.forget(root: root)
        }
        await index.refresh(changed: [one.path])
        await index.refresh(changed: [])
        let digests = await index.digests
        XCTAssertEqual(digests.first?.lastAssistantText, "Fixed it.")
    }

    func test_forgetting_a_folder_again_keeps_the_scan() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.forget(root: codexRoot)
        // Grants are applied again at every change: the same folder again
        // must not throw the running scan away.
        let commits = HookCounter()
        let root = codexRoot
        await index.setBeforeCommit { [index] in
            guard commits.increment() <= 3 else { return }
            await index.forget(root: root)
        }
        await index.refresh()
        XCTAssertEqual(commits.value, 1)
        let ids = await index.digests.map(\.sessionId)
        XCTAssertEqual(ids, ["s-1"])
    }

    func test_a_folder_named_twice_is_read_once() async throws {
        let one = claudeLog("s-1")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        let alias = folder.appendingPathComponent("config-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: claudeRoot)
        var settings = settings()
        settings.sources.claudeProjectsRoots = [claudeRoot, alias]
        let index = await started(settings)
        await index.refresh()
        var digests = await index.digests
        XCTAssertEqual(digests.map(\.logPaths), [[one.path]])

        try append(lines(Array(finishedTurn.suffix(2))), to: one, at: 4)
        await index.refresh(changed: [one.path])
        digests = await index.digests
        XCTAssertEqual(digests.map(\.logPaths), [[one.path]])
        XCTAssertEqual(digests.first?.lastAssistantText, "Fixed it.")
    }

    func test_a_log_removed_with_its_folder_is_dropped() async throws {
        let one = claudeLog("s-1", project: "-tmp-gone-project")
        try write(lines(finishedTurn), to: one, at: 4)
        try write(lines(finishedTurn), to: claudeLog("s-2"), at: 5)
        let index = await started(settings())
        await index.refresh()
        // FSEvents names it with `/private`, which nothing can resolve now.
        let reported = try XCTUnwrap(realpath(one.path, nil))
        defer { free(reported) }
        let path = String(cString: reported)
        XCTAssertTrue(path.hasPrefix("/private/"), path)
        try FileManager.default.removeItem(at: one.deletingLastPathComponent())
        await index.refresh(changed: [path])
        let ids = await index.digests.map(\.sessionId)
        XCTAssertEqual(ids, ["s-2"])
    }

    func test_a_forgotten_folder_stays_forgotten_in_scans_of_changed_paths() async throws {
        let one = claudeLog("s-1")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        let index = await started(settings())
        await index.refresh()
        await index.forget(root: claudeRoot)
        try append(lines(Array(finishedTurn.suffix(2))), to: one, at: 4)
        await index.refresh(changed: [one.path])
        let digests = await index.digests
        XCTAssertEqual(digests, [])
    }

    func test_scans_of_changed_paths_end_where_a_full_scan_would() async throws {
        var random = SeededRandom(seed: 1208)
        // Two Claude folders. No live records: nothing is known about the
        // processes, so subagents still writing count.
        let otherRoot = folder.appendingPathComponent("claude-other/projects", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: liveFolder)
        // Past every step's writes (at most second 10 + 2 x 80).
        clock.now = Self.base.addingTimeInterval(600)
        var settings = settings()
        settings.sources.claudeProjectsRoots = [claudeRoot, otherRoot]
        let index = await started(settings)
        await index.refresh()
        var fresh = settings
        fresh.cacheDirectory = nil
        var claude: [URL] = []
        var codex: [URL] = []
        var subagents: [URL] = []
        var sawWorking = false
        var most = 0
        var second = 10
        // Half the time as FSEvents names it: `/private` kept.
        func reported(_ url: URL, _ random: inout SeededRandom) -> String {
            random.next() % 2 == 0 && url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        }
        for step in 0..<80 {
            var changed: [URL] = []
            for _ in 0..<(1 + Int(random.next() % 2)) {
                second += 1
                // New sessions most often, so the run holds enough of them.
                let kinds = [0, 0, 0, 1, 2, 3, 3, 4, 5, 6, 6, 7, 8]
                switch kinds[Int(random.next() % UInt64(kinds.count))] {
                case 0:
                    let project = ["-tmp-demo-project", "-tmp-other-project"][Int(random.next() % 2)]
                    let root = [claudeRoot, otherRoot][Int(random.next() % 2)]
                    let url = root.appendingPathComponent(project, isDirectory: true)
                        .appendingPathComponent("s-\(step)-\(second).jsonl")
                    try write(lines(Array(finishedTurn.prefix(3))), to: url, at: second)
                    claude.append(url)
                    changed.append(url)
                case 1:
                    guard let url = claude.randomElement(using: &random) else { continue }
                    try append(lines([C.assistant([C.text("step \(step)")], stop: "end_turn", at: second)]), to: url, at: second)
                    changed.append(url)
                case 2:
                    guard !claude.isEmpty else { continue }
                    let url = claude.remove(at: Int(random.next() % UInt64(claude.count)))
                    try FileManager.default.removeItem(at: url)
                    changed.append(url)
                case 3:
                    let url = codexRoot.appendingPathComponent("2026/12/08/rollout-t-\(step)-\(second).jsonl")
                    try write(lines([X.meta(["id": "t-\(step)-\(second)"]), X.event("task_started", at: second)]), to: url, at: second)
                    codex.append(url)
                    changed.append(url)
                case 4:
                    guard let url = codex.randomElement(using: &random), url.pathExtension == "jsonl" else { continue }
                    try append(lines([X.event("task_complete", at: second, ["last_agent_message": "step \(step)"])]), to: url, at: second)
                    changed.append(url)
                case 5:
                    // Codex compresses a finished rollout next to it.
                    guard let index = codex.firstIndex(where: { $0.pathExtension == "jsonl" }) else { continue }
                    let plain = codex[index]
                    let archived = plain.appendingPathExtension("zst")
                    try ZstdTestFrames.write(Data(contentsOf: plain), to: archived)
                    try date(archived, second)
                    try FileManager.default.removeItem(at: plain)
                    codex[index] = archived
                    changed += [plain, archived]
                case 6:
                    // A subagent of a session, still writing.
                    guard let log = claude.randomElement(using: &random) else { continue }
                    let url = log.deletingPathExtension().appendingPathComponent("subagents/agent-\(second).jsonl")
                    try write(lines([C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 595)]), to: url, at: 595)
                    subagents.append(url)
                    changed.append(url)
                case 7:
                    guard !subagents.isEmpty else { continue }
                    let url = subagents.remove(at: Int(random.next() % UInt64(subagents.count)))
                    try? FileManager.default.removeItem(at: url)
                    changed.append(url)
                default:
                    // Out of the window.
                    guard let url = (claude + codex).randomElement(using: &random) else { continue }
                    try date(url, -Int(SessionDigestIndex.window) - 60)
                    changed.append(url)
                }
            }
            await index.refresh(changed: Set(changed.map { reported($0, &random) }))
            let full = SessionDigestIndex(settings: fresh)
            await full.start(role: .owner)
            await full.refresh()
            let targeted = await index.digests
            let expected = await full.digests
            XCTAssertEqual(targeted, expected, "step \(step)")
            if targeted != expected { return }
            if targeted.contains(where: { $0.state == .working }) { sawWorking = true }
            most = max(most, targeted.count)
        }
        XCTAssertGreaterThan(most, 10, "the run held enough sessions to mean something")
        XCTAssertTrue(sawWorking, "a subagent still writing kept a session working at some step")
    }

    // MARK: - Sessions

    func test_continued_logs_fold_into_the_newest() async throws {
        func derived(_ id: String) -> String { C.json(["type": "derived-from", "sessions": [["id": id]]]) }
        try write(lines([C.user("first", at: 1), C.assistant([C.text("one")], stop: "end_turn", at: 2)]), to: claudeLog("s-a"), at: 2)
        try write(lines([derived("s-a"), C.user("second", at: 3), C.assistant([C.text("two")], stop: "end_turn", at: 4)]),
                  to: claudeLog("s-b"), at: 4)
        try write(lines([derived("s-b"), C.user("third", at: 5), C.assistant([C.text("three")], stop: "end_turn", at: 6)]),
                  to: claudeLog("s-c"), at: 6)
        // Two logs that name each other are both kept.
        try write(lines([derived("s-y"), C.user("x", at: 1)]), to: claudeLog("s-x"), at: 1)
        try write(lines([derived("s-x"), C.user("y", at: 1)]), to: claudeLog("s-y"), at: 1)

        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.key), ["claude:-tmp-demo-project/s-c", "claude:-tmp-demo-project/s-x", "claude:-tmp-demo-project/s-y"])
        XCTAssertEqual(digests[0].aliasKeys, ["claude:-tmp-demo-project/s-a", "claude:-tmp-demo-project/s-b"])
        XCTAssertEqual(digests[0].logPaths, [claudeLog("s-c").path, claudeLog("s-a").path, claudeLog("s-b").path])
        XCTAssertEqual(digests[0].lastAssistantText, "three")
    }

    func test_a_continued_log_that_is_gone_still_gives_its_key() async throws {
        func derived(_ id: String) -> String { C.json(["type": "derived-from", "sessions": [["id": id]]]) }
        try write(lines([derived("s-gone"), C.user("second", at: 3)]), to: claudeLog("s-b"), at: 4)
        let index = await started(settings())
        await index.refresh()
        let alone = await index.digests
        XCTAssertEqual(alone.map(\.aliasKeys), [["claude:-tmp-demo-project/s-gone"]])
        XCTAssertEqual(alone.map(\.logPaths), [[claudeLog("s-b").path]])

        // Continued again: both keys go to the newest.
        try write(lines([derived("s-b"), C.user("third", at: 5)]), to: claudeLog("s-c"), at: 6)
        await index.refresh()
        let chain = await index.digests
        XCTAssertEqual(chain.map(\.sessionId), ["s-c"])
        XCTAssertEqual(chain.first?.aliasKeys, ["claude:-tmp-demo-project/s-b", "claude:-tmp-demo-project/s-gone"])
    }

    func test_only_the_window_and_the_newest_sessions_count() async throws {
        for (offset, id) in ["s-1", "s-2", "s-3"].enumerated() {
            try write(lines([C.user("hi", at: offset)]), to: claudeLog(id), at: offset)
        }
        // Newer scheduled runs do not push out what a person started.
        for (offset, id) in ["a-1", "a-2", "a-3"].enumerated() {
            try write(lines([C.user(C.scheduled, at: 10 + offset)]), to: claudeLog(id), at: 10 + offset)
        }
        try write(lines([C.user("old", at: 0)]), to: claudeLog("s-old"), at: -31 * 86_400)
        let index = await started(settings(maxSessions: 2))
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.sessionId), ["a-3", "a-2", "s-3", "s-2"])
        XCTAssertEqual(digests.map(\.origin), [.automated, .automated, .terminal, .terminal])
        let stats = await index.lastScanStats
        XCTAssertEqual(stats.files, 6, "a file older than the window is not looked at")
    }

    func test_a_subagent_still_writing_keeps_its_session_working() async throws {
        clock.now = Self.base.addingTimeInterval(600)
        // Nothing is known about the process (with it gone, its subagents are too).
        try FileManager.default.removeItem(at: liveFolder)
        // The parent waits on its Agent call; its subagent wrote 5 s ago.
        try write(lines([C.user("go", at: 1), C.assistant([C.toolUse("Agent")], stop: "tool_use", at: 2)]), to: claudeLog("s-1"), at: 2)
        let subagent = claudeRoot.appendingPathComponent("-tmp-demo-project/s-1/subagents/agent-1.jsonl")
        try write(lines([C.user("sub task", at: 3), C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 595)]), to: subagent, at: 595)
        let index = await started(settings())
        await index.refresh()
        let v16 = await index.digests
        let digest = try XCTUnwrap(v16.first)
        XCTAssertEqual(digest.state, .working)
        XCTAssertEqual(digest.key, "claude:-tmp-demo-project/s-1", "the subagent is not a session of its own")
        let v17 = await index.digests
        XCTAssertEqual(v17.count, 1)

        // Quiet for longer than a tool may run unseen.
        clock.now = Self.base.addingTimeInterval(640)
        await index.refresh()
        let v18 = await index.digests
        XCTAssertEqual(v18.first?.state, .toolOrApproval)
    }

    func test_the_live_folder_decides_whether_a_session_has_a_process() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines([C.user("go", at: 1), C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 30)]), to: claudeLog("s-1"), at: 30)
        let index = await started(settings())
        await index.refresh()
        let v19 = await index.digests
        XCTAssertEqual(v19.first?.state, .idle, "the folder lists no process for it")

        try FileManager.default.removeItem(at: liveFolder)
        let unknown = await started(settings())
        await unknown.refresh()
        let v20 = await unknown.digests
        XCTAssertEqual(v20.first?.state, .toolOrApproval, "nothing is known about its process")
    }

    func test_each_projects_folder_has_its_own_live_records() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        let toolCall = lines([C.user("go", at: 1), C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 30)])
        // Another config folder ($CLAUDE_CONFIG_DIR): its process's record is
        // beside its own projects folder.
        let otherRoot = folder.appendingPathComponent("other-config/projects", isDirectory: true)
        let otherLive = folder.appendingPathComponent("other-config/sessions", isDirectory: true)
        try write(toolCall, to: otherRoot.appendingPathComponent("-tmp-demo-project/s-2.jsonl"), at: 30)
        try FileManager.default.createDirectory(at: otherLive, withIntermediateDirectories: true)
        let record: [String: Any] = ["pid": 102, "sessionId": "s-2", "cwd": "/tmp/demo-project", "procStart": "Mon Dec  7 17:10:26 2026",
                                     "entrypoint": "cli", "status": "busy", "statusUpdatedAt": 1_796_691_650_000,
                                     "kind": "interactive", "startedAt": 1_796_663_427_737]
        try JSONSerialization.data(withJSONObject: record).write(to: otherLive.appendingPathComponent("102.json"))
        // One with no live folder: nothing is known about its processes.
        let thirdRoot = folder.appendingPathComponent("third-config/projects", isDirectory: true)
        try write(toolCall, to: thirdRoot.appendingPathComponent("-tmp-demo-project/s-3.jsonl"), at: 30)
        var settings = settings(processStart: { $0 == 102 ? 1_796_663_426 : nil })
        settings.sources.claudeProjectsRoots += [otherRoot, thirdRoot]

        let index = await started(settings)
        await index.refresh()
        let digests = await index.digests
        let states = Dictionary(uniqueKeysWithValues: digests.map { ($0.sessionId, $0.state) })
        XCTAssertEqual(states["s-2"], .working, "its process is busy")
        XCTAssertEqual(states["s-3"], .toolOrApproval, "nothing is known about its process")
    }

    func test_a_running_process_names_and_drives_its_session() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let record: [String: Any] = ["pid": 101, "sessionId": "s-1", "cwd": "/tmp/live-folder", "procStart": "Mon Dec  7 17:10:26 2026",
                                     "entrypoint": "claude-desktop", "hostSessionId": "local_0000-demo", "name": "live name",
                                     "status": "busy", "statusUpdatedAt": 1_796_691_650_000, "kind": "interactive",
                                     "startedAt": 1_796_663_427_737]
        try JSONSerialization.data(withJSONObject: record).write(to: liveFolder.appendingPathComponent("101.json"))
        let index = await started(settings(processStart: { $0 == 101 ? 1_796_663_426 : nil }))
        await index.refresh()
        let v21 = await index.digests
        let digest = try XCTUnwrap(v21.first)
        XCTAssertEqual(digest.state, .working)
        XCTAssertEqual(digest.title, "live name")
        XCTAssertEqual(digest.titleSource, .liveName)
        XCTAssertEqual(digest.hostSessionId, "local_0000-demo")
        XCTAssertEqual(digest.cwd, "/tmp/live-folder")
        XCTAssertEqual(digest.origin, .desktop)
    }

    func test_a_claude_session_at_a_permission_prompt_says_so() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines([C.user("go", at: 1), C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 30)]), to: claudeLog("s-1"), at: 30)
        let since = Self.base.addingTimeInterval(31)
        let record: [String: Any] = ["pid": 101, "sessionId": "s-1", "cwd": "/tmp/demo-project", "procStart": "Mon Dec  7 17:10:26 2026",
                                     "entrypoint": "cli", "status": "waiting", "waitingFor": "permission prompt",
                                     "statusUpdatedAt": Int(since.timeIntervalSince1970 * 1000), "kind": "interactive"]
        try JSONSerialization.data(withJSONObject: record).write(to: liveFolder.appendingPathComponent("101.json"))
        let index = await started(settings(processStart: { $0 == 101 ? 1_796_663_426 : nil }))
        await index.refresh()
        let digests = await index.digests
        let digest = try XCTUnwrap(digests.first)
        XCTAssertEqual(digest.state, .needsYou)
        XCTAssertEqual(digest.waitReason, .approval)
        XCTAssertEqual(digest.stateSince, since, "since the record's status")
        XCTAssertFalse(digest.startedByHelper)

        var settings = settings(processStart: { $0 == 101 ? 1_796_663_426 : nil })
        settings.parentName = { $0 == 101 ? "cli_pulse_helper" : nil }
        let helpers = await started(settings)
        await helpers.refresh()
        let started = await helpers.digests
        XCTAssertEqual(started.first?.startedByHelper, true, "started from CLI Pulse")
    }

    func test_a_codex_turn_that_ends_with_an_open_question_asked_one() async throws {
        clock.now = Self.base.addingTimeInterval(3600 + 60)
        let rollout = codexRoot.appendingPathComponent("2026/12/08/rollout-a-t-1.jsonl")
        try write(lines([X.meta(), X.event("task_started", at: 1), X.userMessage("add a test", at: 1),
                         X.agentMessage("Unit or integration?", at: 5, questions: [["title": "Kind", "options": ["unit", "integration"]]])]),
                  to: rollout, at: 3605)
        let index = await started(settings())
        await index.refresh()
        let justAsked = await index.digests
        XCTAssertEqual(justAsked.first?.state, .working, "Codex thinks on, or runs a command that isn't logged until it ends")
        XCTAssertNil(justAsked.first?.waitReason)

        try append(lines([X.item("CommandExecution", at: 8)]), to: rollout, at: 3608)
        await index.refresh()
        let working = await index.digests
        XCTAssertEqual(working.first?.state, .working, "Codex goes on with the question open")
        XCTAssertNil(working.first?.waitReason)

        try append(lines([X.event("task_complete", at: 10)]), to: rollout, at: 3610)
        await index.refresh()
        let asked = await index.digests
        XCTAssertEqual(asked.first?.state, .needsYou)
        XCTAssertEqual(asked.first?.waitReason, .question)
        XCTAssertEqual(asked.first?.stateSince, Self.base.addingTimeInterval(3610), "since the turn ended")

        try append(lines([X.event("task_started", at: 20),
                          X.userMessage("<send_user_message_question_reply>unit</send_user_message_question_reply>", at: 20),
                          X.agentMessage("Added.", at: 25), X.event("task_complete", at: 26)]), to: rollout, at: 3626)
        await index.refresh()
        let answered = await index.digests
        XCTAssertEqual(answered.first?.waitReason, .finished)
    }

    func test_codex_subagents_join_their_parent() async throws {
        // The parent's last event is past the model's turn limit; its
        // subagent wrote 5 s ago.
        clock.now = Self.base.addingTimeInterval(3600 + 1860)
        let day = codexRoot.appendingPathComponent("2026/12/08", isDirectory: true)
        try write(lines([X.meta(), X.event("task_started", at: 1), X.userMessage("review it", at: 1),
                         X.item("CommandExecution", at: 2)]), to: day.appendingPathComponent("rollout-a-t-1.jsonl"), at: 3602)
        // A subagent's rollout names its parent's session.
        let subagent = X.meta(originator: "codex_cli_rs", source: ["subagent": ["thread_spawn": [:] as [String: Any]]],
                              sessionId: "t-1", ["id": "t-2", "parent_thread_id": "t-1"])
        try write(lines([subagent, X.event("task_started", at: 3), X.item("Reasoning", at: 1855)]),
                  to: day.appendingPathComponent("rollout-b-t-2.jsonl"), at: 3600 + 1855)
        // Not a rollout.
        try write("{\"type\":\"other\"}\n", to: day.appendingPathComponent("rollout-c.jsonl"), at: 3600)

        let index = await started(settings())
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.key), ["codex:t-1"])
        XCTAssertEqual(digests.first?.lastUserInput, "review it")
        XCTAssertEqual(digests.first?.logPaths.first.map { URL(fileURLWithPath: $0).lastPathComponent }, "rollout-a-t-1.jsonl", "the parent's own rollout first")
        XCTAssertEqual(digests.first?.logPaths.count, 2)
        XCTAssertEqual(digests.first?.state, .working)
        clock.now = Self.base.addingTimeInterval(3600 + 1900)
        await index.refresh()
        let v22 = await index.digests
        XCTAssertEqual(v22.first?.state, .idle, "the subagent went quiet too")
    }

    // MARK: - A closed terminal (1.68)

    /// The processes that run now, by pid, with their start. The test changes
    /// it between two scans.
    private final class Kernel: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [Int32: Int]
        init(_ value: [Int32: Int]) { self.value = value }
        var running: [Int32: Int] {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// "Mon Dec  7 17:10:26 2026", before `finishedTurn`.
    private let processStart = 1_796_663_426

    /// Claude Code's record for a process, idle since the end of
    /// `finishedTurn`. `start`: seconds since 1970.
    private func writeRecord(
        pid: Int = 101, session: String = "s-1", start: Int = 1_796_663_426, idleSince second: Int = 5,
        _ more: [String: Any?] = [:], in folder: URL? = nil
    ) throws {
        let procStart = DateFormatter()
        procStart.locale = Locale(identifier: "en_US_POSIX")
        procStart.timeZone = TimeZone(identifier: "UTC")
        procStart.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        var record: [String: Any] = [
            "pid": pid, "sessionId": session, "cwd": "/tmp/demo-project",
            "procStart": procStart.string(from: Date(timeIntervalSince1970: TimeInterval(start))),
            "entrypoint": "cli", "kind": "interactive", "status": "idle",
            "statusUpdatedAt": Int(Self.base.addingTimeInterval(TimeInterval(second)).timeIntervalSince1970 * 1000),
        ]
        for (key, value) in more { record[key] = value }
        try JSONSerialization.data(withJSONObject: record)
            .write(to: (folder ?? liveFolder).appendingPathComponent("\(pid).json"))
    }

    private func removeRecord(_ pid: Int = 101) throws {
        try FileManager.default.removeItem(at: liveFolder.appendingPathComponent("\(pid).json"))
    }

    /// `finishedTurn` in "s-1" a minute ago, looked at once with its process
    /// `more` running. The states change after that with an empty refresh, as
    /// on the monitor's timer.
    private func seenFinished(_ more: [String: Any?] = [:]) async throws -> (SessionDigestIndex, Kernel) {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        try writeRecord(more)
        let kernel = Kernel([101: processStart])
        let index = await started(settings(processStart: { kernel.running[$0] }))
        await index.refresh()
        let first = try await digest("s-1", index)
        XCTAssertEqual(first.state, .needsYou, "its process runs")
        XCTAssertEqual(first.waitReason, .finished)
        return (index, kernel)
    }

    private func digest(_ session: String, _ index: SessionDigestIndex) async throws -> SessionDigest {
        let digests = await index.digests
        return try XCTUnwrap(digests.first { $0.sessionId == session })
    }

    private func assertIdle(_ index: SessionDigestIndex, _ message: String, line: UInt = #line) async throws {
        await index.refresh(changed: [])
        let digest = try await digest("s-1", index)
        XCTAssertEqual(digest.state, .idle, message, line: line)
        XCTAssertEqual(digest.stateSince, Self.base.addingTimeInterval(4), message, line: line)
        XCTAssertNil(digest.waitReason, message, line: line)
        XCTAssertEqual(digest.lastAssistantText, "Fixed it.", "the card keeps its last exchange", line: line)
    }

    private func assertWaits(_ index: SessionDigestIndex, _ message: String, line: UInt = #line) async throws {
        await index.refresh(changed: [])
        let digest = try await digest("s-1", index)
        XCTAssertEqual(digest.state, .needsYou, message, line: line)
        XCTAssertEqual(digest.waitReason, .finished, message, line: line)
    }

    /// Another turn of "s-1", asked at 40 and ended at 45, and read.
    private func endNextTurn(_ index: SessionDigestIndex) async throws {
        try append(lines([C.user("and the tests", at: 40), C.assistant([C.text("Added.")], stop: "end_turn", at: 45)]),
                   to: claudeLog("s-1"), at: 45)
        await index.refresh(changed: [claudeLog("s-1").path])
    }

    func test_a_closed_terminal_no_longer_waits() async throws {
        let (index, kernel) = try await seenFinished()
        try await assertWaits(index, "nothing changed")
        kernel.running = [:]
        try await assertIdle(index, "killed: its record is left behind")
        try removeRecord()
        try await assertIdle(index, "closed: its record is gone too")
        await index.refresh()
        try await assertIdle(index, "after a full scan")
    }

    func test_a_pid_somebody_else_has_now_is_a_closed_terminal() async throws {
        let (index, kernel) = try await seenFinished()
        kernel.running = [101: processStart + 3600]
        try await assertIdle(index, "the pid was reused")
    }

    func test_a_terminal_that_runs_another_session_now_left_this_one() async throws {
        let (index, _) = try await seenFinished()
        try write(lines([C.user("something else", at: 20)]), to: claudeLog("s-2"), at: 20)
        try writeRecord(session: "s-2", idleSince: 19)
        await index.refresh()
        try await assertIdle(index, "`/clear` or `/resume` in the same terminal")
    }

    func test_a_terminal_that_still_runs_waits_whatever_its_record_says() async throws {
        let (index, kernel) = try await seenFinished()
        try Data("{\"pid\": 1".utf8).write(to: liveFolder.appendingPathComponent("101.json"))
        try await assertWaits(index, "its record is being rewritten")
        // The grant taken back: the folder cannot be listed.
        try FileManager.default.removeItem(at: liveFolder)
        try await assertWaits(index, "the records cannot be read")
        kernel.running = [:]
        try await assertIdle(index, "the kernel still says when it ends")
    }

    func test_a_session_no_process_was_seen_for_waits_as_before() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        // Of another Mac: the record is synced, its process is not here.
        try writeRecord()
        let index = await started(settings())
        await index.refresh()
        try await assertWaits(index, "a record whose process does not run here")
        try removeRecord()
        try await assertWaits(index, "no record")
        clock.now = Self.base.addingTimeInterval(4 + SessionStateClassifier.waitingLimit)
        await index.refresh(changed: [])
        let later = try await digest("s-1", index)
        XCTAssertEqual(later.state, .idle)
        XCTAssertEqual(later.stateSince, clock.now, "after four hours")
    }

    /// The Claude app and editors end processes of sessions that can still be
    /// answered, and a background session has no terminal to close.
    func test_only_a_terminals_process_ends_the_wait() async throws {
        let others: [(String, [String: Any?])] = [
            ("the Claude app", ["entrypoint": "claude-desktop"]), ("an editor", ["entrypoint": "claude-vscode"]),
            ("an unknown one", ["entrypoint": nil]),
            ("in the background", ["kind": "bg"]), ("a daemon's", ["kind": "daemon-worker"]),
        ]
        for (name, record) in others {
            let (index, kernel) = try await seenFinished(record)
            kernel.running = [:]
            try await assertWaits(index, "\(name), gone")
            // Started again by itself.
            kernel.running = [101: processStart + 86_400]
            try writeRecord(start: processStart + 86_400, record)
            try await assertWaits(index, "\(name), started again")
        }
        let (index, kernel) = try await seenFinished(["kind": nil])
        kernel.running = [:]
        try await assertIdle(index, "a record that does not say its kind is a terminal's")
    }

    func test_a_session_opened_again_waits_only_after_its_next_turn() async throws {
        let again = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished()
        kernel.running = [102: again]
        try removeRecord()
        try writeRecord(pid: 102, start: again, idleSince: 31)
        try await assertIdle(index, "`claude --resume`, nothing typed yet")

        try append(lines([C.user("and the tests", at: 40), C.assistant([C.text("Added.")], stop: "end_turn", at: 45)]),
                   to: claudeLog("s-1"), at: 45)
        try writeRecord(pid: 102, start: again, idleSince: 46)
        await index.refresh(changed: [claudeLog("s-1").path])
        try await assertWaits(index, "its own turn has ended")
        kernel.running = [:]
        await index.refresh(changed: [])
        let closed = try await digest("s-1", index)
        XCTAssertEqual(closed.state, .idle, "closed as well")

        // Never seen before it was opened again.
        kernel.running = [102: again]
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        try writeRecord(pid: 102, start: again, idleSince: 31)
        let new = await started(settings(processStart: { kernel.running[$0] }))
        await new.refresh()
        try await assertIdle(new, "the turn is from before this process")
    }

    /// `/resume` in a terminal that was open before the turn ended in another:
    /// its start says nothing.
    func test_a_session_resumed_in_an_older_terminal_waits_only_after_its_next_turn() async throws {
        let older = processStart - 60
        // Whether a scan saw the session with no terminal, and since when the
        // older one is idle: `/resume` need not touch its status.
        for (seenClosed, idleSince) in [(true, 30), (true, 2), (false, 30), (false, 2)] {
            let name = "seen closed \(seenClosed), idle since \(idleSince)"
            let (index, kernel) = try await seenFinished()
            kernel.running = [102: older]
            try removeRecord()
            if seenClosed {
                try writeRecord(pid: 102, session: "s-2", start: older, idleSince: 2)
                try await assertIdle(index, "closed, \(name)")
            }
            try writeRecord(pid: 102, start: older, idleSince: idleSince)
            try await assertIdle(index, "nothing typed yet, \(name)")
            try await assertIdle(index, "nor at the next look, \(name)")

            try await endNextTurn(index)
            try writeRecord(pid: 102, start: older, idleSince: 46)
            try await assertWaits(index, "its own turn has ended, \(name)")
            try removeRecord(102)
        }
        // Its next turn ended before the first look at it.
        let (index, kernel) = try await seenFinished()
        kernel.running = [102: older]
        try removeRecord()
        try writeRecord(pid: 102, start: older, idleSince: 46)
        try await endNextTurn(index)
        try await assertWaits(index, "a new turn, whoever was seen before")
    }

    func test_a_terminal_that_comes_back_to_a_session_waits_only_after_its_next_turn() async throws {
        let (index, _) = try await seenFinished()
        try writeRecord(session: "s-2", idleSince: 19)
        try await assertIdle(index, "`/clear`")
        try writeRecord(idleSince: 30)
        try await assertIdle(index, "`/resume` in the terminal that ended the turn")
        try await endNextTurn(index)
        try writeRecord(idleSince: 46)
        try await assertWaits(index, "its next turn has ended")
    }

    func test_a_session_a_terminal_left_stays_idle_when_the_record_cannot_be_read() async throws {
        let (index, _) = try await seenFinished()
        try writeRecord(session: "s-2", idleSince: 19)
        try await assertIdle(index, "`/clear`")
        try Data("{\"pid\": 1".utf8).write(to: liveFolder.appendingPathComponent("101.json"))
        try await assertIdle(index, "its record is being rewritten")
        try FileManager.default.removeItem(at: liveFolder)
        try await assertIdle(index, "the records cannot be read")
    }

    /// The other terminal's status is the newer one, so it speaks for "s-2".
    func test_a_terminal_that_joined_another_in_its_session_left_this_one() async throws {
        let (index, kernel) = try await seenFinished()
        kernel.running = [101: processStart, 102: processStart]
        try writeRecord(session: "s-2", idleSince: 19)
        try writeRecord(pid: 102, session: "s-2", idleSince: 30)
        try await assertIdle(index, "both run the other session")
    }

    /// Opened a second time while its own terminal still waits.
    func test_a_session_open_twice_waits_as_long_as_its_own_terminal_does() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        for entrypoint in ["cli", "claude-desktop"] {
            let (index, kernel) = try await seenFinished()
            kernel.running = [101: processStart, 102: later]
            try writeRecord(pid: 102, start: later, idleSince: 31, ["entrypoint": entrypoint])
            try await assertWaits(index, "\(entrypoint): both are open")
            let new = await started(settings(processStart: { kernel.running[$0] }))
            await new.refresh()
            try await assertWaits(new, "\(entrypoint): both are open at the first look")
            kernel.running = [101: processStart]
            try removeRecord(102)
            try await assertWaits(index, "\(entrypoint): the second one was closed")
            try await assertWaits(new, "\(entrypoint): the second one was closed after the first look")
            kernel.running = [:]
            try await assertIdle(index, "\(entrypoint): its own was closed too")
        }
        let (index, kernel) = try await seenFinished()
        kernel.running = [101: processStart, 102: later]
        try writeRecord(pid: 102, start: later, idleSince: 31)
        try await assertWaits(index, "both are open")
        kernel.running = [102: later]
        try removeRecord()
        try await assertIdle(index, "the one left has no turn of its own")
    }

    /// Its next turn ended in a terminal no scan has seen yet: the process that
    /// had left says nothing about it.
    func test_a_turn_of_a_process_not_seen_yet_waits() async throws {
        let again = Int(Self.base.timeIntervalSince1970) + 30
        for entrypoint in ["cli", "claude-desktop"] {
            let (index, kernel) = try await seenFinished(["entrypoint": entrypoint])
            kernel.running = [:]
            try removeRecord()
            // The app was quit after the last look.
            if entrypoint == "cli" { try await assertIdle(index, "closed") }
            kernel.running = [102: again]
            try await endNextTurn(index)
            try await assertWaits(index, "\(entrypoint): no record of its process")
            try writeRecord(pid: 102, start: again, idleSince: 46)
            try await assertWaits(index, "\(entrypoint): its record is there")
            try await assertWaits(index, "\(entrypoint): and at the next look")
            kernel.running = [:]
            await index.refresh(changed: [])
            let closed = try await digest("s-1", index)
            XCTAssertEqual(closed.state, .idle, "\(entrypoint): closed as well")
            try removeRecord(102)
        }
    }

    /// Opened again, its next turn ended, and closed, all since the last look.
    func test_a_terminal_closed_right_after_its_first_turn_no_longer_waits() async throws {
        let again = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished()
        kernel.running = [102: again]
        try removeRecord()
        try writeRecord(pid: 102, start: again, idleSince: 31)
        try await assertIdle(index, "nothing typed yet")
        kernel.running = [:]
        try removeRecord(102)
        try await endNextTurn(index)
        let closed = try await digest("s-1", index)
        XCTAssertEqual(closed.state, .idle)
        XCTAssertNil(closed.waitReason)
    }

    func test_a_second_terminal_does_not_hide_what_the_first_asks_for() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished()
        kernel.running = [101: processStart, 102: later]
        try writeRecord(idleSince: 20, ["status": "waiting", "waitingFor": "permission prompt"])
        try writeRecord(pid: 102, start: later, idleSince: 31)
        await index.refresh(changed: [])
        let asks = try await digest("s-1", index)
        XCTAssertEqual(asks.state, .needsYou)
        XCTAssertEqual(asks.waitReason, .approval)

        try writeRecord(pid: 102, start: later, idleSince: 46)
        try await endNextTurn(index)
        try await assertWaits(index, "the second has ended a turn")
        // Asked since then, with nothing of it in the log yet.
        try writeRecord(idleSince: 50, ["status": "waiting", "waitingFor": "permission prompt"])
        await index.refresh(changed: [])
        let again = try await digest("s-1", index)
        XCTAssertEqual(again.waitReason, .approval)
    }

    /// The first asks for something and the second, whose status is the newer
    /// one, is idle or shows a question. Only the end of a turn or a question
    /// makes the second the one that speaks: another tool of the first's turn
    /// can end after it asked, and `/compact` ends no turn.
    func test_which_last_event_lets_the_second_terminal_speak() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 33
        let menu = ["status": "waiting", "waitingFor": "dialog open"]
        let cases: [(last: String, second: [String: Any], waits: SessionWaitReason)] = [
            (C.assistant([C.text("Done.")], stop: "end_turn", at: 35), [:], .finished),
            (C.assistant([C.toolUse("AskUserQuestion")], stop: "tool_use", at: 35), menu, .question),
            (C.user("[Request interrupted by user]", at: 35), [:], .interrupted),
            (C.assistant([C.text("no")], stop: "refusal", at: 35), [:], .error),
            (C.toolResult(at: 35), [:], .approval),
            (C.system("compact_boundary", at: 35), [:], .approval),
        ]
        for (last, second, waits) in cases {
            let (index, kernel) = try await seenFinished()
            kernel.running = [101: processStart, 102: later]
            try writeRecord(idleSince: 30, ["status": "waiting", "waitingFor": "permission prompt"])
            try writeRecord(pid: 102, start: later, idleSince: 36, second)
            try append(lines([C.assistant([C.toolUse("Bash")], stop: "tool_use", at: 29), last]),
                       to: claudeLog("s-1"), at: 36)
            await index.refresh(changed: [claudeLog("s-1").path])
            let digest = try await digest("s-1", index)
            XCTAssertEqual(digest.waitReason, waits, last)
            try removeRecord(102)
        }
    }

    /// A terminal left at a prompt or a menu, or stopped at work, while the
    /// session went on in another.
    func test_a_turn_that_ended_in_the_second_terminal_waits() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let first: [[String: Any?]] = [
            ["status": "waiting", "waitingFor": "permission prompt"], ["status": "waiting", "waitingFor": "dialog open"],
            ["status": "busy"],
        ]
        for status in first {
            for closed in [101, 102] {
                let (index, kernel) = try await seenFinished()
                kernel.running = [101: processStart, 102: later]
                try writeRecord(idleSince: 20, status)
                try writeRecord(pid: 102, start: later, idleSince: 31)
                await index.refresh(changed: [])
                try writeRecord(pid: 102, start: later, idleSince: 46)
                try await endNextTurn(index)
                try await assertWaits(index, "\(status)")
                // The first is through with it: that says nothing about the turn.
                try writeRecord(idleSince: 50)
                try await assertWaits(index, "\(status), then idle")
                kernel.running[Int32(closed)] = nil
                try removeRecord(closed)
                if closed == 101 {
                    try await assertWaits(index, "\(status): the second is open")
                    try removeRecord(102)
                } else {
                    await index.refresh(changed: [])
                    let digest = try await digest("s-1", index)
                    XCTAssertEqual(digest.state, .idle, "\(status): the second was closed")
                }
            }
        }
    }

    /// Escape: the status usually changes some milliseconds before the time
    /// of the line that says so.
    func test_an_interruption_dated_just_after_the_status_is_its_own_terminals() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let escaped = Int(Self.base.addingTimeInterval(45).timeIntervalSince1970 * 1000) - 8
        let first: [[String: Any?]] = [
            ["status": "waiting", "waitingFor": "permission prompt"], ["status": "waiting", "waitingFor": "dialog open"],
            ["status": "busy"],
        ]
        for status in first {
            for other in [101, 102] {
                let (index, kernel) = try await seenFinished()
                kernel.running = [101: processStart, 102: later]
                let starts = [101: processStart, 102: later], own = 203 - other
                try writeRecord(pid: other, start: starts[other]!, idleSince: 31, status)
                try writeRecord(pid: own, start: starts[own]!, ["statusUpdatedAt": escaped])
                try append(lines([C.user("and the tests", at: 40), C.user("[Request interrupted by user]", at: 45)]),
                           to: claudeLog("s-1"), at: 45)
                await index.refresh(changed: [claudeLog("s-1").path])
                let both = try await digest("s-1", index)
                XCTAssertEqual(both.waitReason, .interrupted, "\(status) in \(other)")
                kernel.running[Int32(other)] = nil
                try removeRecord(other)
                await index.refresh(changed: [])
                let alone = try await digest("s-1", index)
                XCTAssertEqual(alone.waitReason, .interrupted, "\(status) in \(other), which was closed")
                kernel.running = [:]
                try removeRecord(own)
                await index.refresh(changed: [])
                let closed = try await digest("s-1", index)
                XCTAssertEqual(closed.state, .idle, "\(status) in \(other): both were closed")
            }
        }
    }

    /// The other terminal was opened a moment before Escape: its status is
    /// older than the one that goes with the interruption.
    func test_an_interruption_is_not_that_of_a_terminal_opened_just_before_it() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 44
        let line = Int(Self.base.addingTimeInterval(45).timeIntervalSince1970 * 1000)
        for closed in [102, 101] {
            let (index, kernel) = try await seenFinished()
            kernel.running = [101: processStart, 102: later]
            try writeRecord(["statusUpdatedAt": line - 8])
            try writeRecord(pid: 102, start: later, ["statusUpdatedAt": line - 200])
            try append(lines([C.user("and the tests", at: 40), C.user("[Request interrupted by user]", at: 45)]),
                       to: claudeLog("s-1"), at: 45)
            await index.refresh(changed: [claudeLog("s-1").path])
            let both = try await digest("s-1", index)
            XCTAssertEqual(both.waitReason, .interrupted, "both are open")
            kernel.running[Int32(closed)] = nil
            try removeRecord(closed)
            await index.refresh(changed: [])
            let one = try await digest("s-1", index)
            XCTAssertEqual(one.waitReason, closed == 102 ? .interrupted : nil, "\(closed) was closed")
            XCTAssertEqual(one.state, closed == 102 ? .needsYou : .idle, "\(closed) was closed")
            try removeRecord(203 - closed)
        }
    }

    /// Its record says that it works until its hooks have run.
    func test_a_second_terminal_whose_hooks_still_run_ended_the_turn() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        // The first asks since before the second went to work, or since then.
        for (asked, meanwhile) in [(20, SessionDigestState.working), (42, .needsYou)] {
            let (index, kernel) = try await seenFinished()
            kernel.running = [101: processStart, 102: later]
            try writeRecord(idleSince: asked, ["status": "waiting", "waitingFor": "permission prompt"])
            try writeRecord(pid: 102, start: later, idleSince: 40, ["status": "busy"])
            try await endNextTurn(index)
            let hooks = try await digest("s-1", index)
            XCTAssertEqual(hooks.state, meanwhile, "\(asked): its hooks run")
            try writeRecord(pid: 102, start: later, idleSince: 47)
            try await assertWaits(index, "\(asked): its turn has ended")
            // Not the old request again, or each turn would announce it anew.
            try writeRecord(pid: 102, start: later, idleSince: 48, ["status": "busy"])
            await index.refresh(changed: [])
            let next = try await digest("s-1", index)
            XCTAssertEqual(next.state, .working, "\(asked): its next turn")
            try writeRecord(pid: 102, start: later, idleSince: 49)
            kernel.running = [102: later]
            try removeRecord()
            try await assertWaits(index, "\(asked): the first was closed")
            try removeRecord(102)
        }
    }

    /// The turn was from before the first look: the terminal whose status
    /// changed next ended it, not the one whose status is the newest.
    func test_a_turn_from_before_the_first_look_is_that_of_the_terminal_that_ended_it() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        for closed in [101, 102] {
            try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
            try writeRecord()
            try writeRecord(pid: 102, start: processStart - 60, idleSince: 31)
            let kernel = Kernel([101: processStart, 102: processStart - 60])
            let index = await started(settings(processStart: { kernel.running[$0] }))
            await index.refresh()
            try await assertWaits(index, "both are open")
            kernel.running[Int32(closed)] = nil
            try removeRecord(closed)
            if closed == 102 { try await assertWaits(index, "it only opened the session") } else { try await assertIdle(index, "it ended the turn") }
        }
    }

    /// The second ended its turn, left the session and came back to it.
    func test_a_terminal_that_came_back_does_not_hide_what_the_first_asks_for() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished()
        kernel.running = [101: processStart, 102: later]
        try writeRecord(idleSince: 20, ["status": "waiting", "waitingFor": "permission prompt"])
        try writeRecord(pid: 102, start: later, idleSince: 46)
        try await endNextTurn(index)
        try await assertWaits(index, "its turn has ended")
        for session in ["s-2", "s-1"] {
            try writeRecord(pid: 102, session: session, start: later, idleSince: 50)
            await index.refresh(changed: [])
            let digest = try await digest("s-1", index)
            XCTAssertEqual(digest.state, .needsYou, session)
            XCTAssertEqual(digest.waitReason, .approval, session)
        }
    }

    /// Only a terminal's own turn waits there: the app's is not announced as
    /// one of the terminal that opened it.
    func test_a_session_of_the_app_opened_in_a_terminal_waits_only_in_the_app() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished(["entrypoint": "claude-desktop"])
        kernel.running = [101: processStart, 102: later]
        try writeRecord(pid: 102, start: later, idleSince: 31)
        let new = await started(settings(processStart: { kernel.running[$0] }))
        await new.refresh()
        let first = try await digest("s-1", new)
        XCTAssertEqual(first.state, .idle, "at the first look")
        for (name, index) in [("seen before", index), ("first look", new)] {
            try await assertIdle(index, "\(name): nothing typed in the terminal")
        }
        kernel.running = [101: processStart]
        try removeRecord(102)
        for (name, index) in [("seen before", index), ("first look", new)] {
            try await assertWaits(index, "\(name): the terminal was closed, the app is there")
        }
    }

    /// The terminal was open too, but the app ended the turn.
    func test_a_turn_of_the_app_is_not_that_of_a_terminal_opened_before_it() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let (index, kernel) = try await seenFinished(["entrypoint": "claude-desktop"])
        kernel.running = [101: processStart, 102: later]
        try writeRecord(pid: 102, start: later, idleSince: 31)
        try writeRecord(idleSince: 46, ["entrypoint": "claude-desktop"])
        try await endNextTurn(index)
        try await assertWaits(index, "in the app")
        kernel.running = [102: later]
        try removeRecord()
        await index.refresh(changed: [])
        let terminal = try await digest("s-1", index)
        XCTAssertEqual(terminal.state, .idle, "the terminal ended no turn")
    }

    func test_an_interruption_in_the_app_is_not_that_of_a_terminal_opened_before_it() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 30
        let escaped = Int(Self.base.addingTimeInterval(45).timeIntervalSince1970 * 1000) - 8
        let (index, kernel) = try await seenFinished(["entrypoint": "claude-desktop"])
        kernel.running = [101: processStart, 102: later]
        try writeRecord(pid: 102, start: later, idleSince: 31)
        try writeRecord(["entrypoint": "claude-desktop", "statusUpdatedAt": escaped])
        try append(lines([C.user("and the tests", at: 40), C.user("[Request interrupted by user]", at: 45)]),
                   to: claudeLog("s-1"), at: 45)
        await index.refresh(changed: [claudeLog("s-1").path])
        let app = try await digest("s-1", index)
        XCTAssertEqual(app.waitReason, .interrupted, "in the app")
        kernel.running = [102: later]
        try removeRecord()
        await index.refresh(changed: [])
        let terminal = try await digest("s-1", index)
        XCTAssertEqual(terminal.state, .idle, "the terminal was not interrupted")
    }

    /// Only an interruption is dated after its status: a turn that ended while
    /// its own terminal asked is not that of a terminal opened since.
    func test_a_turn_that_ended_behind_its_own_request_is_not_that_of_a_later_terminal() async throws {
        let later = Int(Self.base.timeIntervalSince1970) + 43
        let opened = Int(Self.base.addingTimeInterval(45).timeIntervalSince1970 * 1000) - 100
        for (asked, waits) in [("permission prompt", SessionWaitReason.approval), ("dialog open", nil)] {
            let (index, kernel) = try await seenFinished()
            kernel.running = [101: processStart, 102: later]
            try writeRecord(idleSince: 42, ["status": "waiting", "waitingFor": asked])
            try writeRecord(pid: 102, start: later, ["statusUpdatedAt": opened])
            try await endNextTurn(index)
            let both = try await digest("s-1", index)
            XCTAssertEqual(both.state, .needsYou, asked)
            XCTAssertEqual(both.waitReason, waits, asked)
            kernel.running = [102: later]
            try removeRecord()
            await index.refresh(changed: [])
            let closed = try await digest("s-1", index)
            XCTAssertEqual(closed.state, .idle, "\(asked): its terminal was closed")
            try removeRecord(102)
        }
    }

    func test_a_process_seen_before_the_first_turn_is_that_turns() async throws {
        for closed in [false, true] {
            clock.now = Self.base.addingTimeInterval(60)
            try write(lines([C.title("demo title")]), to: claudeLog("s-1"), at: 0)
            try writeRecord(idleSince: 0)
            let kernel = Kernel([101: processStart])
            let index = await started(settings(processStart: { kernel.running[$0] }))
            await index.refresh()
            let first = try await digest("s-1", index)
            XCTAssertEqual(first.state, .idle, "nothing happened yet")
            try append(lines(Array(finishedTurn.dropFirst())), to: claudeLog("s-1"), at: 4)
            if closed { kernel.running = [:] }
            await index.refresh()
            // At the first look, or a banner could come up.
            let ended = try await digest("s-1", index)
            XCTAssertEqual(ended.state, closed ? .idle : .needsYou, "its turn has ended, closed \(closed)")
            XCTAssertEqual(ended.waitReason, closed ? nil : .finished, "closed \(closed)")
        }
    }

    /// A turn dated in the future by a clock that was wrong counts from when
    /// its log was written, as its state does.
    func test_a_turn_dated_in_the_future_is_from_before_a_later_process() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines([C.title("demo title"), C.user("please fix the parser", at: 1),
                         C.assistant([C.text("Fixed it.")], stop: "end_turn", at: 3000)]), to: claudeLog("s-1"), at: 4)
        let again = Int(Self.base.timeIntervalSince1970) + 30
        try writeRecord(pid: 102, start: again, idleSince: 31)
        let index = await started(settings(processStart: { $0 == 102 ? again : nil }))
        await index.refresh()
        try await assertIdle(index, "opened again after it")
        // A line that is no event moves the time it is read as.
        try append(lines([C.title("demo title")]), to: claudeLog("s-1"), at: 40)
        await index.refresh()
        let later = try await digest("s-1", index)
        XCTAssertEqual(later.state, .idle, "still the same turn")
    }

    func test_a_turn_in_the_second_its_process_started_is_its_own() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let start = Int(Self.base.timeIntervalSince1970) + 4
        try writeRecord(start: start)
        let index = await started(settings(processStart: { $0 == 101 ? start : nil }))
        await index.refresh()
        try await assertWaits(index, "whole seconds, rounded down")
    }

    /// The Claude app ends its process later.
    func test_a_terminal_session_opened_in_the_app_waits_again() async throws {
        let (index, kernel) = try await seenFinished()
        kernel.running = [102: processStart + 60]
        try removeRecord()
        try writeRecord(pid: 102, start: processStart + 60, ["entrypoint": "claude-desktop"])
        try await assertWaits(index, "the app runs it")
        kernel.running = [:]
        try removeRecord(102)
        try await assertWaits(index, "the last process seen was the app's")

        // Also when a scan saw it closed in between.
        let (closed, processes) = try await seenFinished()
        processes.running = [:]
        try await assertIdle(closed, "closed")
        processes.running = [102: processStart + 60]
        try removeRecord()
        try writeRecord(pid: 102, start: processStart + 60, ["entrypoint": "claude-desktop"])
        try await assertWaits(closed, "the app runs it")
    }

    func test_clearing_forgets_which_process_ran_a_session() async throws {
        let (index, kernel) = try await seenFinished()
        kernel.running = [:]
        try await assertIdle(index, "closed")
        await index.clear()
        await index.start(role: .owner)
        await index.refresh()
        try await assertWaits(index, "nothing was seen since")
    }

    /// A grant taken back for one folder, or a scan thrown away, does not
    /// bring back the closed terminals of another.
    func test_forgetting_one_folder_keeps_what_was_seen_in_another() async throws {
        clock.now = Self.base.addingTimeInterval(60)
        let otherRoot = folder.appendingPathComponent("other-config/projects", isDirectory: true)
        try write(lines(finishedTurn), to: otherRoot.appendingPathComponent("-tmp-other/s-2.jsonl"), at: 4)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        try writeRecord()
        let kernel = Kernel([101: processStart])
        var settings = settings(processStart: { kernel.running[$0] })
        settings.sources.claudeProjectsRoots = [otherRoot, claudeRoot]
        let index = await started(settings)
        await index.refresh()
        try await assertWaits(index, "its process runs")
        kernel.running = [:]
        try await assertIdle(index, "closed")

        await index.forget(root: otherRoot)
        await index.refresh()
        let left = await index.digests
        XCTAssertEqual(left.map(\.sessionId), ["s-1"])
        try await assertIdle(index, "the other folder was taken back")
        await index.setBeforeCommit { [index] in
            await index.setBeforeCommit(nil)
            await index.stopScan()
        }
        await index.refresh()
        try await assertIdle(index, "a stopped scan")
    }

    // MARK: - Cache, clearing, roles

    func test_a_new_index_reads_nothing_that_did_not_change() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let first = await started(settings())
        await first.refresh()
        let before = await first.digests

        let second = await started(settings())
        await second.refresh()
        let stats = await second.lastScanStats
        XCTAssertEqual(stats.files, 1)
        XCTAssertEqual(stats.headReads + stats.tailReads + stats.appendReads, 0)
        let v23 = await second.digests
        XCTAssertEqual(v23, before)
    }

    func test_the_cache_is_private_and_not_backed_up() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        for _ in 0..<2 {
            await index.refresh()
            try append(lines([C.user("more", at: 5)]), to: claudeLog("s-1"), at: 6)
        }
        let file = cacheFolder.appendingPathComponent(SessionDigestIndex.cacheFileName)
        let fm = FileManager.default
        XCTAssertEqual((try fm.attributesOfItem(atPath: cacheFolder.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600,
                       "still 0600 after being written over")
        XCTAssertEqual(try cacheFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: cacheFolder.path), [SessionDigestIndex.cacheFileName], "no temporary file left")
    }

    func test_the_cache_is_written_when_something_changed_at_most_every_interval() async throws {
        let url = claudeLog("s-1")
        try write(lines(finishedTurn), to: url, at: 4)
        var settings = settings()
        settings.saveInterval = 30
        let index = await started(settings)
        let file = cacheFolder.appendingPathComponent(SessionDigestIndex.cacheFileName)
        await index.refresh()
        let first = try Data(contentsOf: file)

        try append(lines([C.user("more", at: 5)]), to: url, at: 5)
        clock.now = clock.now.addingTimeInterval(10)
        await index.refresh()
        XCTAssertEqual(try Data(contentsOf: file), first, "too soon")

        clock.now = clock.now.addingTimeInterval(30)
        await index.refresh()
        XCTAssertNotEqual(try Data(contentsOf: file), first, "the change waiting since the last scan")

        // Nothing changed: not written.
        try FileManager.default.removeItem(at: file)
        clock.now = clock.now.addingTimeInterval(60)
        await index.refresh()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_loading_removes_every_other_cache_file() throws {
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: cacheFolder.appendingPathComponent("v0.json"))
        try Data("x".utf8).write(to: cacheFolder.appendingPathComponent(".v1.json.stale"))
        try Data("not json".utf8).write(to: cacheFolder.appendingPathComponent(SessionDigestIndex.cacheFileName))
        try Data("x".utf8).write(to: cacheFolder.appendingPathComponent("notes.txt"))
        XCTAssertNil(SessionDigestIndex.loadCache(in: cacheFolder))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path).sorted(),
                       ["notes.txt", SessionDigestIndex.cacheFileName], "only the cache's own files")
    }

    func test_a_cache_another_build_wrote_is_not_used() throws {
        let entry = SessionDigestFile(kind: .claude, stamp: FileStamp(inode: 1, size: 2, modified: Self.base))
        SessionDigestIndex.saveCache(["/tmp/demo.jsonl": entry], in: cacheFolder, build: "100")
        XCTAssertEqual(SessionDigestIndex.loadCache(in: cacheFolder, build: "100"), ["/tmp/demo.jsonl": entry])
        XCTAssertNil(SessionDigestIndex.loadCache(in: cacheFolder, build: "101"))
    }

    /// What the version before cached lacks the first prompt: its logs are
    /// read again, though none of them changed.
    func test_a_log_the_version_before_cached_gets_its_new_fields() async throws {
        try write(lines([X.meta(), X.event("task_started", at: 1), X.userMessage("add a parser", at: 1), X.event("task_complete", at: 2)]),
                  to: codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl"), at: 3602)
        var older = settings()
        older.build = "100"
        await started(older).refresh()
        var cached = try XCTUnwrap(SessionDigestIndex.loadCache(in: cacheFolder, build: "100"))
        for path in cached.keys { cached[path]?.codexHead?.firstPrompt = nil }
        SessionDigestIndex.saveCache(cached, in: cacheFolder, build: "100")

        var newer = settings()
        newer.build = "101"
        let index = await started(newer)
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests.map(\.title), ["add a parser"])
    }

    func test_clear_forgets_everything_and_reads_nothing_until_started() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.refresh()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFolder.path))

        await index.clear()
        let v24 = await index.digests
        XCTAssertEqual(v24, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFolder.path))
        await index.refresh()
        let v25 = await index.digests
        XCTAssertEqual(v25, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFolder.path), "not written back")

        await index.start(role: .owner)
        await index.refresh()
        let v26 = await index.digests
        XCTAssertEqual(v26.count, 1)
    }

    func test_a_scan_cleared_while_it_ran_keeps_nothing() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.setBeforeCommit { [index] in await index.clear() }
        await index.refresh()
        let v27 = await index.digests
        XCTAssertEqual(v27, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFolder.path))
    }

    func test_a_stopped_scan_is_not_kept_and_the_next_reads_what_it_was_to() async throws {
        let one = claudeLog("s-1")
        try write(lines(Array(finishedTurn.prefix(3))), to: one, at: 2)
        let index = await started(settings())
        await index.refresh()
        try append(lines(Array(finishedTurn.suffix(2))), to: one, at: 4)
        // Stopped, then a grant change that was under way.
        let root = codexRoot
        await index.setBeforeCommit { [index] in
            await index.setBeforeCommit(nil)
            await index.stopScan()
            await index.forget(root: root)
        }
        await index.refresh(changed: [one.path])
        let stopped = await index.digests
        XCTAssertNotEqual(stopped.first?.lastAssistantText, "Fixed it.", "neither kept nor read again")
        await index.refresh(changed: [])
        let next = await index.digests
        XCTAssertEqual(next.first?.lastAssistantText, "Fixed it.")
    }

    /// The scan asks for the process's start while it runs: it waits there
    /// until it is cancelled.
    func test_clearing_stops_the_scan_that_runs() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let record: [String: Any] = ["pid": 101, "sessionId": "s-1", "cwd": "/tmp/demo-project", "procStart": "Mon Dec  7 17:10:26 2026",
                                     "entrypoint": "cli", "status": "busy", "statusUpdatedAt": 1_796_691_650_000,
                                     "kind": "interactive", "startedAt": 1_796_663_427_737]
        try JSONSerialization.data(withJSONObject: record).write(to: liveFolder.appendingPathComponent("101.json"))
        let running = expectation(description: "the scan runs")
        let stopped = expectation(description: "the scan was cancelled")
        let index = await started(settings(processStart: { _ in
            running.fulfill()
            let end = Date().addingTimeInterval(10)
            while !Task.isCancelled, Date() < end { usleep(1000) }
            if Task.isCancelled { stopped.fulfill() }
            return nil
        }))
        let refresh = Task { await index.refresh() }
        await fulfillment(of: [running], timeout: 10)
        await index.clear()
        await fulfillment(of: [stopped], timeout: 5)
        await refresh.value
    }

    func test_a_cancelled_scan_opens_no_log() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        try write(lines([C.json(["id": "t-1", "thread_name": "demo"])]), to: codexIndex, at: 4)
        let input = SessionDigestScan.Input(settings: settings(), files: [:])
        let scan = Task { () -> SessionDigestScan.Output in
            while !Task.isCancelled { await Task.yield() }
            return SessionDigestScan.run(input)
        }
        scan.cancel()
        let stats = await scan.value.stats
        XCTAssertEqual(stats, SessionDigestScanStats())
        let whole = SessionDigestScan.run(input).stats
        XCTAssertEqual([whole.files, whole.codexIndexReads], [1, 1], "not cancelled, it reads both")
    }

    func test_a_scan_from_before_a_clear_is_not_kept_after_a_new_start() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        await index.setBeforeCommit { [index] in
            await index.clear()
            await index.start(role: .owner)
        }
        await index.refresh()
        let digests = await index.digests
        XCTAssertEqual(digests, [], "read before the clear")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFolder.path))
    }

    func test_forgetting_a_root_drops_its_sessions() async throws {
        // Claude's logs are found through a linked folder; the grant names
        // the real one.
        let realClaude = folder.appendingPathComponent("real-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: realClaude, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: claudeRoot)
        try FileManager.default.createSymbolicLink(at: claudeRoot, withDestinationURL: realClaude)
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        try write(lines([X.meta(), X.event("task_complete", at: 6)]),
                  to: codexRoot.appendingPathComponent("2026/12/08/rollout-t-1.jsonl"), at: 3606)
        let index = await started(settings())
        await index.refresh()
        let both = await index.digests
        XCTAssertEqual(both.count, 2)

        await index.forget(root: realClaude.resolvingSymlinksInPath())
        let codexOnly = await index.digests
        XCTAssertEqual(codexOnly.map(\.tool), [.codex])
        let cached = try XCTUnwrap(SessionDigestIndex.loadCache(in: cacheFolder))
        XCTAssertEqual(cached.values.map(\.kind), [.codex])

        // Codex's files are listed as /private/var/…, the root given as /var/….
        await index.forget(root: codexRoot)
        let remaining = await index.digests
        XCTAssertEqual(remaining, [])
        XCTAssertEqual(SessionDigestIndex.loadCache(in: cacheFolder), [:])

        // Nor read by a later scan.
        await index.refresh()
        let later = await index.digests
        XCTAssertEqual(later, [])
    }

    func test_a_root_taken_back_during_a_scan_stays_forgotten_until_allowed() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        let root = claudeRoot
        await index.setBeforeCommit { [index] in
            await index.setBeforeCommit(nil)
            await index.forget(root: root)
        }
        await index.refresh()
        var digests = await index.digests
        XCTAssertEqual(digests, [], "what the scan read is not kept")
        XCTAssertTrue((SessionDigestIndex.loadCache(in: cacheFolder) ?? [:]).isEmpty)

        await index.refresh()
        digests = await index.digests
        XCTAssertEqual(digests, [])

        await index.allow(root: root)
        await index.refresh()
        digests = await index.digests
        XCTAssertEqual(digests.map(\.sessionId), ["s-1"])
    }

    func test_the_helper_reads_nothing() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = SessionDigestIndex(settings: settings())
        await index.start(role: .reader)
        await index.refresh()
        let v30 = await index.digests
        XCTAssertEqual(v30, [])
        let v31 = await index.lastScanStats
        XCTAssertEqual(v31.files, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFolder.path))
    }

    func test_updates_follow_every_change() async throws {
        try write(lines(finishedTurn), to: claudeLog("s-1"), at: 4)
        let index = await started(settings())
        var iterator = await index.updates().makeAsyncIterator()
        let v32 = await iterator.next()
        XCTAssertEqual(v32?.digests.count, 0)
        XCTAssertEqual(v32?.scanned, false, "not read yet")
        await index.refresh()
        let v33 = await iterator.next()
        XCTAssertEqual(v33?.digests.count, 1)
        XCTAssertEqual(v33?.scanned, true)
        await index.clear()
        let v34 = await iterator.next()
        XCTAssertEqual(v34?.digests.count, 0)
        XCTAssertEqual(v34?.scanned, false, "cleared: not read since")
    }

    /// A first scan that finds nothing is still handed out, so a view can
    /// tell "no sessions" from "not read yet".
    func test_updates_say_when_a_scan_found_nothing() async throws {
        let index = await started(settings())
        let (log, reader) = await handedOut(by: index)
        defer { reader.cancel() }
        // The stream keeps only the newest value: each one is read before the
        // next step, and a value never handed out fails rather than hangs.
        let subscribed = await log.reach(1)
        XCTAssertTrue(subscribed)
        await index.refresh()
        let scannedNothing = await log.reach(2)
        XCTAssertTrue(scannedNothing, "the first scan is handed out though it found nothing")
        await index.clear()
        let cleared = await log.reach(3)
        XCTAssertTrue(cleared)
        let updates = await log.updates
        XCTAssertEqual(updates, [
            SessionDigestIndex.Update(digests: [], scanned: false),
            SessionDigestIndex.Update(digests: [], scanned: true),
            SessionDigestIndex.Update(digests: [], scanned: false),
        ], "subscribed, the first scan found nothing, then cleared")
    }

    /// Started again after a stop, what the index holds was not watched in
    /// between: it counts as read again only once the next scan is kept.
    func test_a_restart_counts_as_read_only_after_its_next_scan() async throws {
        let index = await started(settings())
        await index.refresh()
        await index.start(role: .owner)
        let (log, reader) = await handedOut(by: index)
        defer { reader.cancel() }
        let subscribed = await log.reach(1)
        XCTAssertTrue(subscribed)
        await index.refresh()
        let rescanned = await log.reach(2)
        XCTAssertTrue(rescanned, "the scan after the restart is handed out though nothing changed")
        let updates = await log.updates
        XCTAssertEqual(updates.map(\.scanned), [false, true])
    }

    /// The LoginItem helper's start does nothing, not even that.
    func test_a_readers_start_leaves_what_was_read() async throws {
        let index = await started(settings())
        await index.refresh()
        await index.start(role: .reader)
        let (log, reader) = await handedOut(by: index)
        defer { reader.cancel() }
        let subscribed = await log.reach(1)
        XCTAssertTrue(subscribed)
        let updates = await log.updates
        XCTAssertEqual(updates.map(\.scanned), [true])
    }

    /// What `index` hands out, read as it comes, until the task is cancelled.
    private func handedOut(by index: SessionDigestIndex) async -> (HandedOut, Task<Void, Never>) {
        let log = HandedOut()
        let stream = await index.updates()
        let reader = Task { for await update in stream { await log.add(update) } }
        return (log, reader)
    }

    /// The digest never travels: what is uploaded keeps its fields.
    func test_session_record_keeps_its_fields() throws {
        let record = SessionRecord(
            id: "r", name: "n", provider: "Claude", project: "p", device_name: "d",
            started_at: "2026-12-08T01:00:00Z", last_active_at: "2026-12-08T01:00:00Z", status: "Running",
            total_usage: 1, estimated_cost: 0, cost_status: "Estimated", requests: 1, error_count: 0,
            collection_confidence: nil, project_hash: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "name", "provider", "project", "device_name", "started_at", "last_active_at",
                                          "status", "total_usage", "estimated_cost", "cost_status", "requests", "error_count"])
    }

    // MARK: - Scale

    func test_two_thousand_logs_are_indexed_quickly() async throws {
        for n in 0..<2000 {
            try write(lines([C.title("t\(n)"), C.user("prompt \(n)", at: 1), C.toolResult(at: 2),
                             C.assistant([C.text("answer \(n)")], stop: "end_turn", at: 3)]),
                      to: claudeLog(String(format: "s-%04d", n), project: "-tmp-p\(n % 40)"), at: 3)
        }
        let index = await started(settings())
        let start = Date()
        await index.refresh()
        let cold = Date().timeIntervalSince(start)
        let v35 = await index.digests
        XCTAssertEqual(v35.count, SessionDigestIndex.maxSessions)
        XCTAssertLessThan(cold, 15, "cold: \(cold) s")

        let warmStart = Date()
        await index.refresh()
        XCTAssertLessThan(Date().timeIntervalSince(warmStart), 5)
        let v36 = await index.lastScanStats
        XCTAssertEqual(v36.tailReads, 0)
    }
}

/// A count shared with a `@Sendable` hook.
private final class HookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() -> Int { lock.withLock { count += 1; return count } }
}

/// A seeded generator, so a failing run can be repeated.
private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The updates an index handed out, in order.
private actor HandedOut {
    private(set) var updates: [SessionDigestIndex.Update] = []

    func add(_ update: SessionDigestIndex.Update) { updates.append(update) }

    /// Waits up to five seconds for `count` updates; false if they never come.
    func reach(_ count: Int) async -> Bool {
        for _ in 0..<500 {
            if updates.count >= count { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }
}
#endif
