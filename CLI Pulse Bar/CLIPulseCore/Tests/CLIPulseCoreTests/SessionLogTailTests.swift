import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A1): the bounded reads of a session log (`SessionLogTail`). All
/// content is made up here.
final class SessionLogTailTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionLogTailTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(_ content: Data) throws -> URL {
        let url = folder.appendingPathComponent("\(UUID().uuidString).jsonl")
        try content.write(to: url)
        return url
    }

    private func backwardLines(_ url: URL, chunk: Int = 16, cap: Int = 1 << 20, maxLine: Int = 64) throws -> ([String], SessionLogTail.BackwardResult) {
        var lines: [String] = []
        let result = try SessionLogTail.backward(url: url, chunk: chunk, cap: cap, maxLine: maxLine) { line in
            lines.append(String(decoding: line, as: UTF8.self))
            return false
        }
        return (lines, result)
    }

    func test_backward_gives_complete_lines_newest_first_across_chunk_boundaries() throws {
        let url = try file(Data("alpha\nbravo-bravo\ncharlie\ndelta-delta-delta\n".utf8))
        for chunk in [1, 2, 3, 5, 7, 16, 1024] {
            let (lines, result) = try backwardLines(url, chunk: chunk)
            XCTAssertEqual(lines, ["delta-delta-delta", "charlie", "bravo-bravo", "alpha"], "chunk \(chunk)")
            XCTAssertTrue(result.reachedStart)
        }
    }

    func test_backward_never_gives_the_unterminated_last_line() throws {
        let url = try file(Data("one\ntwo\nthree-being-writ".utf8))
        for chunk in [1, 4, 1024] {
            XCTAssertEqual(try backwardLines(url, chunk: chunk).0, ["two", "one"], "chunk \(chunk)")
        }
        // A file that is one unterminated line gives nothing.
        XCTAssertEqual(try backwardLines(try file(Data("partial".utf8))).0, [])
    }

    func test_backward_says_where_a_read_of_what_comes_next_starts() throws {
        // Ends with a newline: the end of the file. Small chunks, so the
        // newline is found in a later block than the first one read.
        let whole = try file(Data("a\nbb\nccc\n".utf8))
        XCTAssertEqual(try SessionLogTail.backward(url: whole, chunk: 2) { _ in false }.completeEnd, 9)
        // A line still being written: just after the newline before it, also
        // when the read stops early.
        let partial = try file(Data("a\nbb\ncc".utf8))
        XCTAssertEqual(try SessionLogTail.backward(url: partial, chunk: 3) { _ in false }.completeEnd, 5)
        XCTAssertEqual(try SessionLogTail.backward(url: partial) { _ in true }.completeEnd, 5)
        // No newline at all.
        XCTAssertNil(try SessionLogTail.backward(url: try file(Data("abc".utf8))) { _ in false }.completeEnd)
    }

    func test_backward_skips_a_line_longer_than_the_limit_and_keeps_the_rest() throws {
        let long = String(repeating: "x", count: 200)
        let url = try file(Data("before\n\(long)\nafter\n".utf8))
        for chunk in [3, 16, 64, 1024] {
            XCTAssertEqual(try backwardLines(url, chunk: chunk, maxLine: 64).0, ["after", "before"], "chunk \(chunk)")
        }
        // Also when the long line is the first or the unterminated last one.
        XCTAssertEqual(try backwardLines(try file(Data("\(long)\nend\n".utf8)), maxLine: 64).0, ["end"])
        XCTAssertEqual(try backwardLines(try file(Data("start\n\(long)".utf8)), maxLine: 64).0, ["start"])
    }

    func test_backward_stops_at_the_cap_and_drops_the_line_it_cuts() throws {
        // 10 lines of 9 bytes + newline. A cap of 35 reads the last 35 bytes:
        // three whole lines and half of a fourth, which is not given.
        let content = (0..<10).map { "line-\($0)xyz" }.joined(separator: "\n") + "\n"
        let url = try file(Data(content.utf8))
        let (lines, result) = try backwardLines(url, chunk: 8, cap: 35)
        XCTAssertEqual(lines, ["line-9xyz", "line-8xyz", "line-7xyz"])
        XCTAssertEqual(result.bytesRead, 35)
        XCTAssertFalse(result.reachedStart)
    }

    func test_backward_stops_when_the_visitor_says_so() throws {
        let url = try file(Data("a\nb\nc\nd\n".utf8))
        var seen: [String] = []
        let result = try SessionLogTail.backward(url: url, chunk: 2) { line in
            seen.append(String(decoding: line, as: UTF8.self))
            return seen.count == 2
        }
        XCTAssertEqual(seen, ["d", "c"])
        XCTAssertTrue(result.stoppedByVisitor)
        XCTAssertLessThan(result.bytesRead, 8)
    }

    /// The case the cap exists for: a title before and after a multi-MB line,
    /// read with the production sizes.
    func test_backward_with_production_sizes_finds_lines_around_a_5_MB_line() throws {
        var data = Data("{\"type\":\"custom-title\",\"customTitle\":\"old\"}\n".utf8)
        data.append(Data(repeating: 0x61, count: 5 * 1024 * 1024))
        data.append(Data("\n{\"type\":\"custom-title\",\"customTitle\":\"new\"}\n{\"type\":\"x\"}\n".utf8))
        let url = try file(data)
        var lines: [String] = []
        let result = try SessionLogTail.backward(url: url) { line in
            lines.append(String(decoding: line, as: UTF8.self))
            return false
        }
        XCTAssertEqual(lines, ["{\"type\":\"x\"}", "{\"type\":\"custom-title\",\"customTitle\":\"new\"}"])
        XCTAssertEqual(result.bytesRead, SessionLogTail.tailCap, "reads no more than the cap")
        XCTAssertFalse(result.reachedStart)
    }

    /// With the production sizes, a line past the line limit but inside the cap
    /// is skipped across chunk boundaries and the line before it still found.
    func test_backward_with_production_sizes_finds_the_only_title_before_a_1_MB_line() throws {
        var data = Data("{\"type\":\"custom-title\",\"customTitle\":\"only\"}\n".utf8)
        data.append(Data(repeating: 0x62, count: 1024 * 1024))
        data.append(Data("\n{\"type\":\"x\"}\n".utf8))
        let url = try file(data)
        var lines: [String] = []
        let result = try SessionLogTail.backward(url: url) { line in
            lines.append(String(decoding: line, as: UTF8.self))
            return false
        }
        XCTAssertEqual(lines, ["{\"type\":\"x\"}", "{\"type\":\"custom-title\",\"customTitle\":\"only\"}"])
        XCTAssertTrue(result.reachedStart)
    }

    func test_a_line_of_exactly_the_limit_is_kept_and_one_byte_more_is_not() throws {
        let url = try file(Data("123456789\n12345678\nend\n".utf8))
        let (lines, _) = try backwardLines(url, chunk: 3, maxLine: 8)
        XCTAssertEqual(lines, ["end", "12345678"])
        var forward: [String] = []
        _ = try SessionLogTail.forward(url: url, from: 0, chunk: 3, maxLine: 8) { forward.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(forward, ["12345678", "end"])
    }

    func test_characters_split_across_chunks_come_out_whole() throws {
        let url = try file(Data("aé\n漢字\n😀x\n".utf8))
        let (lines, _) = try backwardLines(url, chunk: 1)
        XCTAssertEqual(lines, ["😀x", "漢字", "aé"])
        var forward: [String] = []
        _ = try SessionLogTail.forward(url: url, from: 0, chunk: 1) { forward.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(forward, ["aé", "漢字", "😀x"])
    }

    func test_forward_past_the_end_of_a_shorter_file_reads_nothing_and_returns_its_size() throws {
        let url = try file(Data("abc\n".utf8))
        var lines: [String] = []
        XCTAssertEqual(try SessionLogTail.forward(url: url, from: 100) { lines.append(String(decoding: $0, as: UTF8.self)) }, 4)
        XCTAssertEqual(lines, [])
    }

    func test_all_reads_every_line_of_a_finished_log_front_to_back() throws {
        func lines(_ text: String, chunk: Int, maxLine: Int = 64) throws -> [String] {
            var out: [String] = []
            try SessionLogTail.all(LogByteReader(data: Data(text.utf8)), chunk: chunk, maxLine: maxLine) {
                out.append(String(decoding: $0, as: UTF8.self))
            }
            return out
        }
        for chunk in [1, 2, 3, 7, 64] {
            XCTAssertEqual(try lines("one\ntwo\n\nthree", chunk: chunk), ["one", "two", "three"], "chunk \(chunk)")
            XCTAssertEqual(try lines("aé\n漢字\n", chunk: chunk), ["aé", "漢字"], "chunk \(chunk)")
            // A line over the limit is skipped, the ones around it kept, and
            // an overlong last line without a newline is skipped too.
            XCTAssertEqual(try lines("ok\n123456789\n12345678\n123456789", chunk: chunk, maxLine: 8), ["ok", "12345678"], "chunk \(chunk)")
        }
        XCTAssertEqual(try lines("", chunk: 4), [])
    }

    func test_all_stops_when_its_task_is_cancelled() async {
        let read = Task { () -> Int in
            while !Task.isCancelled { await Task.yield() }
            var count = 0
            do {
                try SessionLogTail.all(LogByteReader(data: Data("one\ntwo\n".utf8))) { _ in count += 1 }
                return -1
            } catch {
                return error is CancellationError ? count : -2
            }
        }
        read.cancel()
        let count = await read.value
        XCTAssertEqual(count, 0)
    }

    func test_forward_reads_appended_lines_and_resumes_after_a_partial_one() throws {
        let url = try file(Data("one\ntwo\nthr".utf8))
        var lines: [String] = []
        var next = try SessionLogTail.forward(url: url, from: 0, chunk: 3) { lines.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(lines, ["one", "two"])
        XCTAssertEqual(next, 8, "stops after the last newline")

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("ee\nfour\n".utf8))
        try handle.close()
        lines = []
        next = try SessionLogTail.forward(url: url, from: next, chunk: 3) { lines.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(lines, ["three", "four"])
        XCTAssertEqual(next, 19)

        lines = []
        XCTAssertEqual(try SessionLogTail.forward(url: url, from: next) { lines.append(String(decoding: $0, as: UTF8.self)) }, 19)
        XCTAssertEqual(lines, [], "nothing new, nothing read")
    }

    func test_forward_skips_an_overlong_line_and_reads_it_again_while_it_is_unterminated() throws {
        let long = String(repeating: "y", count: 100)
        let url = try file(Data("a\n\(long)\nb\n\(long)".utf8))
        var lines: [String] = []
        let next = try SessionLogTail.forward(url: url, from: 0, chunk: 7, maxLine: 64) { lines.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(lines, ["a", "b"])
        XCTAssertEqual(next, UInt64(2 + 101 + 2), "the unterminated long line is read again next time")
    }
}

#endif
