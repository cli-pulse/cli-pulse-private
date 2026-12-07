import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.66 (A1): the text the session digest keeps is one line, redacted, then
/// cut.
final class SessionDigestTextTests: XCTestCase {
    func test_one_line_and_cut_with_an_ellipsis() {
        XCTAssertEqual(SessionDigestText.snippet("  fix\n\n the   parser\t now ", limit: 50), "fix the parser now")
        XCTAssertEqual(SessionDigestText.snippet("abcdefghij", limit: 5), "abcd…")
        XCTAssertEqual(SessionDigestText.snippet("abcde", limit: 5), "abcde")
        XCTAssertNil(SessionDigestText.snippet(" \n\t ", limit: 5))
        XCTAssertNil(SessionDigestText.snippet("text", limit: 0))
    }

    func test_counts_characters_not_bytes() {
        XCTAssertEqual(SessionDigestText.snippet("会话记事本很好用", limit: 5), "会话记事…")
        XCTAssertEqual(SessionDigestText.snippet("👍🏽👍🏽👍🏽", limit: 3), "👍🏽👍🏽👍🏽")
    }

    func test_a_secret_cut_by_the_limit_is_redacted_whole() {
        // Each key starts 1, 5 or 10 characters before the limit, so cutting
        // first would keep a piece of it too short for the redactor to know.
        let keys: [(key: String, fragments: [String])] = [
            ("sk-ant-" + String(repeating: "B", count: 30), ["sk-", "BBB"]),
            ("ghp_" + String(repeating: "C", count: 30), ["ghp", "CCC"]),
            ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJlLXNpZ25hdHVyZQ", ["eyJ"]),
        ]
        for (key, fragments) in keys {
            for keep in [1, 5, 10] {
                let text = String(repeating: "x", count: 40 - keep) + key + " tail"
                let out = SessionDigestText.snippet(text, limit: 40) ?? ""
                for fragment in fragments where key.hasPrefix(fragment) || keep >= 5 {
                    XCTAssertFalse(out.contains(fragment), "\(key.prefix(6)) keep \(keep): \(out)")
                }
            }
        }
    }

    func test_a_word_the_window_cuts_is_dropped_even_after_long_whitespace() {
        // Whitespace collapses, so a key the window cuts through can end up
        // inside the limit, too short for the redactor to know.
        let key = "sk-ant-" + String(repeating: "E", count: 30)
        let window = 40 + SessionDigestText.redactionMargin
        for keep in [1, 4, 9, 13] {
            let text = "hi" + String(repeating: " ", count: window - 2 - keep) + key + " tail"
            XCTAssertEqual(SessionDigestText.snippet(text, limit: 40), "hi…", "keep \(keep)")
        }
    }

    func test_a_long_text_without_spaces_keeps_its_start() {
        let chinese = String(repeating: "长", count: 5000)
        XCTAssertEqual(SessionDigestText.snippet(chinese, limit: 40), String(repeating: "长", count: 39) + "…")
        let blob = String(repeating: "Zm9v", count: 2000)
        XCTAssertEqual(SessionDigestText.snippet("see " + blob, limit: 40), "see " + String(blob.prefix(35)) + "…")
        // Only leading whitespace, then a short piece the window cuts: nothing.
        let text = String(repeating: " ", count: 40 + SessionDigestText.redactionMargin - 9) + "sk-ant-abcdefghijk"
        XCTAssertNil(SessionDigestText.snippet(text, limit: 40))
    }

    func test_fields_are_kept_whole_or_not_at_all() {
        XCTAssertEqual(SessionDigestText.field("/tmp/demo", max: 20), "/tmp/demo")
        XCTAssertNil(SessionDigestText.field(String(repeating: "a", count: 21), max: 20))
        XCTAssertNil(SessionDigestText.field("", max: 20))
        XCTAssertNil(SessionDigestText.field(nil, max: 20))
    }

    func test_text_far_past_the_limit_is_not_redacted_but_still_marks_the_cut() {
        let text = "short start " + String(repeating: " ", count: 10_000) + "end"
        XCTAssertEqual(SessionDigestText.snippet(text, limit: 100), "short start…")
    }
}

#endif
