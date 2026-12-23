import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.67: a Claude response found in several logs counts in one of them.
///
/// Branching a conversation starts a new log with a copy of the original's
/// lines, and a subagent's log can start with its parent's. The copies keep the
/// message and request ids, so they are the same response. The log that counted
/// it first keeps it (the oldest file, on a first read), and the others add only
/// what is their own, in tokens, cost and messages.
///
/// Every id, folder and count here is invented.
final class ClaudeCopiedResponsesTests: XCTestCase {

    private var tmpRoot: URL!
    private var projects: URL!
    private var cacheRoot: URL!
    private let now = Date()

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipulse-claude-copies-\(UUID().uuidString)", isDirectory: true)
        projects = tmpRoot.appendingPathComponent("claude-projects", isDirectory: true)
        cacheRoot = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
        tmpRoot = nil
    }

    // MARK: - Fixtures

    private func ago(days: Double = 0, minutes: Double = 0) -> Date {
        now.addingTimeInterval(-days * 86_400 - minutes * 60)
    }

    private func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func prompt(_ text: String, at: Date? = nil) -> String {
        json(["type": "user", "timestamp": stamp(at ?? ago(minutes: 90)), "sessionId": "s",
              "message": ["role": "user", "content": text]])
    }

    /// One line of the response `id`: 3 input tokens, 1,000 cache reads and
    /// `output`.
    private func answer(
        _ id: String, output: Int, at: Date? = nil, session: String = "s", hasRequest: Bool = true,
        model: String = "claude-sonnet-4-5", speed: String? = nil
    ) -> String {
        var usage: [String: Any] = ["input_tokens": 3, "cache_creation_input_tokens": 0,
                                    "cache_read_input_tokens": 1_000, "output_tokens": output]
        usage["speed"] = speed
        var line: [String: Any] = [
            "type": "assistant", "timestamp": stamp(at ?? ago(minutes: 90)), "sessionId": session,
            "message": ["id": "msg-\(id)", "model": model, "stop_reason": "end_turn", "usage": usage] as [String: Any],
        ]
        if hasRequest { line["requestId"] = "req-\(id)" }
        return json(line)
    }

    private func url(_ path: String) -> URL { projects.appendingPathComponent(path) }

    /// Writes a log, last written at `modified` (an hour ago) and made at
    /// `created`. In that order: an older modification date takes the creation
    /// date back with it.
    private func write(_ lines: [String], to path: String, created: Date, modified: Date? = nil) throws {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified ?? ago(minutes: 60)], ofItemAtPath: url.path)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        let made = try XCTUnwrap(URL(fileURLWithPath: url.path).resourceValues(forKeys: [.creationDateKey]).creationDate)
        XCTAssertEqual(made.timeIntervalSince(created), 0, accuracy: 1, "the fixture depends on the creation date")
    }

    private func append(_ lines: [String], to path: String, modified: Date? = nil) throws {
        let handle = try FileHandle(forWritingTo: url(path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified ?? ago(minutes: 30)], ofItemAtPath: url(path).path)
    }

    /// Changes a log's bytes without changing its size or date, so that the
    /// change shows only if the log is read again.
    private func changeInPlace(_ path: String, _ old: String, _ new: String) throws {
        XCTAssertEqual(old.utf8.count, new.utf8.count)
        let file = url(path).path
        let before = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date)
        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(text.contains(old), "nothing to change")
        try text.replacingOccurrences(of: old, with: new).write(toFile: file, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: file)
    }

    @discardableResult
    private func scan(at: Date? = nil, force: Bool = false) -> CostUsageScanResult {
        var options = CostUsageScanner.Options(claudeProjectsRoots: [projects], cacheRoot: cacheRoot)
        options.providers = [.claude]
        options.refreshMinIntervalSeconds = 0
        options.homeDirectory = "/Users/sample"
        options.now = at ?? now
        options.forceRescan = force
        return CostUsageScanner.scan(options: options)
    }

    /// The output tokens of a scan; each test gives its answers counts whose
    /// sums tell which of them were counted.
    private func output(_ result: CostUsageScanResult) -> Int {
        result.entries.reduce(0) { $0 + $1.outputTokens }
    }

    private func messages(_ result: CostUsageScanResult) -> Int {
        result.entries.reduce(0) { $0 + $1.messageCount }
    }

    /// Output tokens by session, named as in the log's path.
    private func sessions(_ result: CostUsageScanResult) -> [String: Int] {
        result.sessions.reduce(into: [:]) {
            $0[String($1.session.split(separator: "/").last ?? ""), default: 0] += $1.outputTokens
        }
    }

    /// The cache entry of the log at `path`. (The scanner keys it by the
    /// enumerated path, which is `/private/var/…` for `/var/…`.)
    private func cached(_ path: String) -> CostUsageFileUsage? {
        CostUsageCacheIO.load(provider: "claude", cacheRoot: cacheRoot).files
            .first { $0.key.hasSuffix("/" + path) }?.value
    }

    private func entry(_ path: String) throws -> CostUsageFileUsage {
        try XCTUnwrap(cached(path), path)
    }

    private func responseHash(_ id: String) -> UInt64 {
        CostUsageClaudeLogState.stableHash(CostUsageAccountingRules.claudeResponseKey(
            messageId: "msg-\(id)", requestId: "req-\(id)", sessionId: nil)!)
    }

    private let original = "-tmp-demo/original.jsonl"
    private let fork = "-tmp-demo/fork.jsonl"

    /// The original: two prompts and two answers (1 and 20 output tokens).
    private var firstTwo: [String] {
        [prompt("one"), answer("1", output: 1), prompt("two"), answer("2", output: 20)]
    }

    // MARK: - First read

    func test_aForkAddsOnlyWhatFollowsIt() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        XCTAssertEqual(output(scan()), 21)

        try write(firstTwo + [prompt("three"), answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        let both = scan(force: true)
        XCTAssertEqual(output(both), 321)
        XCTAssertEqual(both.entries.reduce(0) { $0 + $1.inputTokens }, 9)
        XCTAssertEqual(both.entries.reduce(0) { $0 + $1.cachedTokens }, 3_000)
        let cost = try [1, 20, 300].reduce(0.0) {
            try $0 + XCTUnwrap(CostUsageScanner.Pricing.claudeCostUSD(
                model: "claude-sonnet-4-5", inputTokens: 3, cacheReadInputTokens: 1_000,
                cacheCreationInputTokens: 0, outputTokens: $1))
        }
        XCTAssertEqual(both.entries.reduce(0) { $0 + ($1.costUSD ?? 0) }, cost, accuracy: 1e-9)
    }

    /// The fork's name sorts first, and it is still the original, the older
    /// file, that keeps its usage.
    func test_theOriginalKeepsItsUsageWhateverTheNames() throws {
        try write(firstTwo, to: "-tmp-demo/z-original.jsonl", created: ago(minutes: 80))
        try write(firstTwo + [answer("3", output: 300)], to: "-tmp-demo/a-fork.jsonl", created: ago(minutes: 70))
        XCTAssertEqual(sessions(scan()), ["z-original": 21, "a-fork": 300])
    }

    /// A subagent's log starts with its parent's answers and goes on with its
    /// own.
    func test_aSubagentThatStartsWithItsParentsAnswersCountsItsOwn() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(firstTwo + [answer("3", output: 300)],
                  to: "-tmp-demo/original/subagents/agent-1.jsonl", created: ago(minutes: 70))
        try write(firstTwo, to: "-tmp-demo/original/subagents/agent-2.jsonl", created: ago(minutes: 65))
        let result = scan()
        XCTAssertEqual(sessions(result), ["original": 321])
        XCTAssertEqual(result.sessionDetails.map(\.subagentLastDays.count), [1],
                       "a log that only repeats its parent's is no subagent with usage")
        // Read alone, the subagent's log counts whole.
        try FileManager.default.removeItem(at: url(original))
        XCTAssertEqual(output(scan(force: true)), 321)
    }

    // MARK: - Messages

    func test_copiedMessagesCountOnce() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        XCTAssertEqual(messages(scan()), 4)
        // "three" comes before the fork's first own answer and counts with it.
        try write(firstTwo + [prompt("three"), answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        XCTAssertEqual(messages(scan()), 6)
        // A prompt with no answer yet counts when it is read, and its answer
        // when that is.
        try append([prompt("four")], to: fork, modified: ago(minutes: 40))
        XCTAssertEqual(messages(scan()), 7)
        try append([answer("4", output: 4_000)], to: fork, modified: ago(minutes: 30))
        XCTAssertEqual(messages(scan()), 8)
        XCTAssertEqual(messages(scan(force: true)), 8)
    }

    /// A message copied after the last copied answer (an interruption, a
    /// command) has no copied answer to go with, so it counts in both logs, on
    /// every read. Known, and left so on purpose. The answers still count once.
    func test_aMessageCopiedAfterTheLastCopiedAnswerCountsInBoth() throws {
        let copied = firstTwo + [prompt("interrupted")]
        try write(copied, to: original, created: ago(minutes: 80))
        XCTAssertEqual(messages(scan()), 5)
        try write(copied + [prompt("three"), answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        for force in [false, true] {
            let result = scan(force: force)
            XCTAssertEqual(messages(result), 8)
            XCTAssertEqual(output(result), 321)
        }
    }

    /// A fork read while its copy is still being written: the last prompt read
    /// counts until the log is next read from the start.
    func test_aPromptReadBeforeItsCopiedAnswerCountsUntilTheNextFullRead() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(Array(firstTwo.prefix(3)), to: fork, created: ago(minutes: 70))
        XCTAssertEqual(messages(scan()), 5)
        try append([firstTwo[3]], to: fork)
        XCTAssertEqual(messages(scan()), 5)
        XCTAssertEqual(messages(scan(force: true)), 4)
        XCTAssertEqual(output(scan()), 21)
    }

    // MARK: - Later scans

    /// The fork is made after a scan counted the original, and its file claims
    /// to be the older one: the log that counted a response keeps it.
    func test_aForkMadeAfterAScanAddsNothing() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        XCTAssertEqual(output(scan()), 21)
        try write(firstTwo, to: fork, created: ago(minutes: 85))
        XCTAssertEqual(sessions(scan()), ["original": 21])
        XCTAssertEqual(messages(scan()), 4)
        XCTAssertEqual(output(scan(force: true)), 21)
    }

    /// After a day without a write the original keeps no state for its own
    /// lines (`CostUsageFileUsage.claude`). It still counts its responses.
    func test_ownershipOutlivesADayIdle() throws {
        let idle = ago(days: 3)
        try write([prompt("one", at: idle), answer("1", output: 1, at: idle)], to: original,
                  created: ago(days: 4), modified: idle)
        XCTAssertEqual(output(scan()), 1)
        XCTAssertNil(try entry(original).claude, "the original must be idle, or this checks the simple case")
        try write([prompt("one", at: idle), answer("1", output: 1, at: idle), answer("2", output: 20)],
                  to: fork, created: ago(days: 5))
        XCTAssertEqual(sessions(scan()), ["original": 1, "fork": 20])
    }

    /// The fork is made while the original's answer is still being written: it
    /// holds the first line, the original gets the last.
    func test_anAnswerStillStreamingInTheOriginalCountsItsLastLine() throws {
        let start = [prompt("one"), answer("1", output: 1)]
        try write(start, to: original, created: ago(minutes: 80))
        XCTAssertEqual(output(scan()), 1)
        try write(start + [answer("2", output: 20)], to: fork, created: ago(minutes: 70))
        XCTAssertEqual(output(scan()), 21)
        try append([answer("1", output: 500)], to: original)
        XCTAssertEqual(sessions(scan()), ["original": 500, "fork": 20])
        XCTAssertEqual(sessions(scan(force: true)), ["original": 500, "fork": 20])
    }

    /// A log that grows is read from where the last read ended, and keeps what
    /// it counted and what it repeats.
    func test_aGrowingForkIsReadFromItsOffset() throws {
        // Enough later answers (of 0 output tokens) that "3" is none of the
        // newest few, which every read counts anew.
        let forked = firstTwo + [answer("3", output: 300)]
            + (0...CostUsageScanner.claudeOpenRowLimit).map { answer("later-\($0)", output: 0) }
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(forked, to: fork, created: ago(minutes: 70))
        XCTAssertEqual(output(scan()), 321)

        // Its earlier bytes change, which only a read from the start would see.
        try changeInPlace(fork, #""output_tokens":300"#, #""output_tokens":999"#)
        // Claude Code can write an earlier line again: here a copied one.
        try append([answer("2", output: 20)], to: fork, modified: ago(minutes: 40))
        XCTAssertEqual(sessions(scan()), ["original": 21, "fork": 300])
        try append([answer("4", output: 4_000)], to: fork, modified: ago(minutes: 30))
        XCTAssertEqual(sessions(scan()), ["original": 21, "fork": 4_300])
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url(fork).path)[.size] as? Int64)
        XCTAssertEqual(try entry(fork).parsedBytes, size)
        try changeInPlace(fork, #""output_tokens":999"#, #""output_tokens":300"#)

        // What the first read counted is still this log's: a fork of the fork
        // repeats it.
        try write(forked + [answer("5", output: 50_000)], to: "-tmp-demo/fork-2.jsonl", created: ago(minutes: 60))
        XCTAssertEqual(sessions(scan()), ["original": 21, "fork": 4_300, "fork-2": 50_000])
        // And so is what it repeats: it takes over when the original goes.
        try FileManager.default.removeItem(at: url(original))
        XCTAssertEqual(sessions(scan()), ["fork": 4_321, "fork-2": 50_000])
    }

    // MARK: - When the log that counts a response goes

    func test_deletingTheOriginalMovesItsAnswersToOneCopy() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(firstTwo + [answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        try write(firstTwo + [answer("4", output: 4_000)], to: "-tmp-demo/fork-2.jsonl", created: ago(minutes: 65))
        let before = scan()
        XCTAssertEqual(sessions(before), ["original": 21, "fork": 300, "fork-2": 4_000])

        try FileManager.default.removeItem(at: url(original))
        let after = scan()
        XCTAssertEqual(sessions(after), ["fork": 321, "fork-2": 4_000])
        XCTAssertEqual(output(after), output(before))
        XCTAssertEqual(messages(after), messages(before))
        XCTAssertEqual(sessions(scan(force: true)), ["fork": 321, "fork-2": 4_000])
    }

    /// The same when the copy has grown since the last scan: it is read from the
    /// start, not from where that scan ended.
    func test_deletingTheOriginalOfACopyThatHasGrown() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(firstTwo + [answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        XCTAssertEqual(sessions(scan()), ["original": 21, "fork": 300])
        XCTAssertNotNil(try entry(fork).claude, "the fork must be one an incremental read can resume")
        try append([answer("4", output: 4_000)], to: fork)
        try FileManager.default.removeItem(at: url(original))
        XCTAssertEqual(sessions(scan()), ["fork": 4_321])
    }

    /// An original last written before the window is dropped too, but what was
    /// copied from it is as old: its copies are left alone.
    func test_anOriginalThatLeftTheWindowCausesNoReread() throws {
        let old = ago(days: 29), start = ago(minutes: 60)
        for (name, id) in [("leaves", "1"), ("deleted", "2")] {
            let lines = [answer(id, output: 1, at: old)]
            try write(lines, to: "-tmp-\(name)/original.jsonl", created: ago(days: 29.5), modified: name == "leaves" ? old : start)
            try write(lines + [answer("own-\(id)", output: 300)], to: "-tmp-\(name)/fork.jsonl", created: ago(days: 28), modified: start)
        }
        XCTAssertEqual(output(scan()), 602)
        for name in ["leaves", "deleted"] {
            XCTAssertEqual(try entry("-tmp-\(name)/fork.jsonl").copiesFrom?.count, 1)
            try changeInPlace("-tmp-\(name)/fork.jsonl", #""output_tokens":300"#, #""output_tokens":999"#)
        }
        // Three days on, both answers of that day are outside the window.
        let later = scan(at: now.addingTimeInterval(3 * 86_400))
        XCTAssertNil(cached("-tmp-leaves/original.jsonl"), "the original must have left the window")
        XCTAssertEqual(output(later), 600, "neither fork was read again")

        // Positive control: an original that still counts in the window goes,
        // and its fork is read again.
        try append([answer("late", output: 5)], to: "-tmp-deleted/original.jsonl")
        XCTAssertEqual(output(scan(at: now.addingTimeInterval(3 * 86_400))), 605)
        try FileManager.default.removeItem(at: url("-tmp-deleted/original.jsonl"))
        XCTAssertEqual(output(scan(at: now.addingTimeInterval(3 * 86_400))), 1_299)
    }

    /// An answer cut from the log that counted it counts from the copy, in the
    /// same scan, whichever of the two is read first.
    func test_aRewrittenOriginalGivesUpAnAnswer() throws {
        for (name, forkMade) in [("fork read second", 70.0), ("fork read first", 90.0)] {
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: url(fork))
            try write(firstTwo, to: original, created: ago(minutes: 80))
            scan()
            try write(firstTwo + [answer("3", output: 300)], to: fork, created: ago(minutes: forkMade))
            XCTAssertEqual(sessions(scan()), ["original": 21, "fork": 300], name)

            try write(Array(firstTwo.prefix(2)), to: original, created: ago(minutes: 80), modified: ago(minutes: 40))
            let result = scan()
            XCTAssertEqual(sessions(result), ["original": 1, "fork": 320], name)
            XCTAssertEqual(messages(result), 5, name)
            for detail in result.sessionDetails {
                XCTAssertGreaterThan(detail.lastActivity, ago(days: 1), "\(name): \(detail.key)")
            }
            XCTAssertEqual(output(scan()), 321, name)
        }
    }

    // MARK: - What the split adds up to

    func test_daysProjectsAndSessionsAddUpWithAFork() throws {
        let copied = [answer("1", output: 1, at: ago(days: 2)), answer("2", output: 20)]
        try write(copied, to: "-tmp-demo-a/original.jsonl", created: ago(days: 2.5))
        try write(copied + [answer("3", output: 300)], to: "-tmp-demo-b/fork.jsonl", created: ago(minutes: 70))
        let result = scan()

        struct Sum: Equatable { var tokens = 0, nanodollars = 0 }
        func add(_ sums: inout [String: Sum], _ date: String, _ tokens: Int, _ cost: Double?) {
            sums[date, default: Sum()].tokens += tokens
            sums[date, default: Sum()].nanodollars += Int(((cost ?? 0) * 1e9).rounded())
        }
        var days: [String: Sum] = [:], byProject: [String: Sum] = [:], bySession: [String: Sum] = [:]
        for row in result.entries where row.model != CostUsageScanner.claudeMsgBucketModel {
            add(&days, row.date, row.inputTokens + row.cachedTokens + row.outputTokens, row.costUSD)
        }
        for row in result.projects { add(&byProject, row.date, row.inputTokens + row.cachedTokens + row.outputTokens, row.costUSD) }
        for row in result.sessions { add(&bySession, row.date, row.inputTokens + row.cachedTokens + row.outputTokens, row.costUSD) }
        XCTAssertEqual(days.values.reduce(0) { $0 + $1.tokens }, 3 * 1_003 + 321)
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(byProject, days)
        XCTAssertEqual(bySession, days)
        XCTAssertEqual(Set(result.projects.map(\.project)).count, 2)
    }

    // MARK: - Whose line is priced

    /// The original's answer turns out to have run in Fast mode when a later
    /// scan reads its last line, after the answer left the newest few and was
    /// copied. The original is read again from the start, and the fork's copy,
    /// at the standard price, stays out of it.
    func test_aCopyDoesNotHoldBackTheOriginalsPrice() throws {
        let lines = [answer("1", output: 500, model: "claude-opus-5-5")]
            + (0...CostUsageScanner.claudeOpenRowLimit).map { answer("later-\($0)", output: 1) }
        func opusCost(_ result: CostUsageScanResult) -> Double {
            result.entries.filter { $0.model == "claude-opus-5-5" }.reduce(0) { $0 + ($1.costUSD ?? 0) }
        }
        try write(lines, to: original, created: ago(minutes: 80))
        let standard = opusCost(scan())
        XCTAssertGreaterThan(standard, 0)
        try write(lines + [answer("2", output: 20)], to: fork, created: ago(minutes: 70))
        XCTAssertEqual(opusCost(scan()), standard, accuracy: 1e-9)

        try append([answer("1", output: 500, model: "claude-opus-5-5", speed: "fast")], to: original)
        XCTAssertEqual(opusCost(scan()), standard * 2, accuracy: 1e-9)
        XCTAssertEqual(opusCost(scan(force: true)), standard * 2, accuracy: 1e-9)
    }

    /// The cache keeps a response, and the fingerprint of its line, only with
    /// the log that counts it.
    func test_aCopyIsNotRecordedAsTheForksOwn() throws {
        try write(firstTwo, to: original, created: ago(minutes: 80))
        try write(firstTwo + [answer("3", output: 300)], to: fork, created: ago(minutes: 70))
        scan()
        XCTAssertEqual(Set(CostUsageClaudeResponses.hashes(in: try entry(original).responses)), [responseHash("1"), responseHash("2")])
        XCTAssertNil(try entry(original).copiesFrom)
        XCTAssertEqual(CostUsageClaudeResponses.hashes(in: try entry(fork).responses), [responseHash("3")])
        XCTAssertEqual(try entry(fork).copiesFrom?.map { ($0 as NSString).lastPathComponent }, ["original.jsonl"])
        let state = try XCTUnwrap(entry(fork).claude)
        XCTAssertEqual(Set(state.countedFingerprints().keys), [responseHash("3")])
        XCTAssertEqual(state.openRows.map(\.packed[3]), [300])
    }

    // MARK: - What does not own a response

    /// A proxy's preliminary estimate is not billed, so the log that holds it
    /// does not keep the real answer in another log from counting.
    func test_anEstimateDoesNotOwnAnAnswer() throws {
        let estimate = json([
            "type": "assistant", "timestamp": stamp(ago(minutes: 90)), "sessionId": "s", "requestId": "req-1",
            "message": ["id": "msg-1", "model": "claude-sonnet-4-5", "stop_reason": NSNull(),
                        "usage": ["input_tokens": 1_612, "output_tokens": 0]] as [String: Any],
        ])
        try write([estimate], to: original, created: ago(minutes: 80))
        XCTAssertEqual(scan().entries.reduce(0) { $0 + $1.inputTokens }, 0)
        try write([estimate, answer("1", output: 1)], to: fork, created: ago(minutes: 70))
        for force in [false, true] {
            let result = scan(force: force)
            XCTAssertEqual(sessions(result), ["fork": 1])
            XCTAssertEqual(result.entries.reduce(0) { $0 + $1.inputTokens }, 3)
        }
    }

    /// Without a request id a response is identified by its session and message
    /// id (proxies reuse message ids), so a copy that names another session is
    /// taken for another response. Known, and left so on purpose.
    func test_answersWithoutARequestIdInAnotherSessionStayApart() throws {
        try write([answer("1", output: 1, hasRequest: false)], to: original, created: ago(minutes: 80))
        try write([answer("1", output: 1, hasRequest: false)], to: fork, created: ago(minutes: 70))
        XCTAssertEqual(output(scan()), 1, "the same session: a copy")
        try write([answer("1", output: 1, session: "s-2", hasRequest: false)],
                  to: "-tmp-demo/fork-2.jsonl", created: ago(minutes: 65))
        XCTAssertEqual(output(scan()), 2)
    }
}

#endif
