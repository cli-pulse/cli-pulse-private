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

    func test_text_far_past_the_limit_is_not_redacted_but_still_marks_the_cut() {
        let text = "short start " + String(repeating: " ", count: 10_000) + "end"
        XCTAssertEqual(SessionDigestText.snippet(text, limit: 100), "short start…")
    }
}

#endif
