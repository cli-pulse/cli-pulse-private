import XCTest
@testable import CLIPulseCore

final class ApprovalRequestViewTests: XCTestCase {

    private func approval(_ summary: String, title: String = "Bash") -> PendingApproval {
        PendingApproval(
            approvalId: "a-1", sessionId: "s-1", type: "Bash", title: title, summary: summary,
            toolMetadata: [:], status: "pending", createdAt: Date(timeIntervalSince1970: 0), expiresAt: nil)
    }

    func testAnOrdinaryCommandIsShownAsItIs() {
        XCTAssertEqual(approval("$ rm -rf build/日本語 café").requestText, "$ rm -rf build/日本語 café")
        XCTAssertEqual(approval("").requestText, "Bash")
    }

    /// A second command after a line break must not look like an argument of
    /// the first, and blank lines must not push the buttons off the row.
    func testLineBreaksAreVisibleAndTakeNoLines() {
        XCTAssertEqual(approval("$ ls\n\n\nrm -rf x").requestText, "$ ls⏎⏎⏎rm -rf x")
        XCTAssertEqual(approval("$ ls\u{2028}a\u{2029}b\tc").requestText, "$ ls⏎a⏎b c")
    }

    /// U+202E turns the text after it around; U+200B, ESC, U+034F (a combining
    /// mark) and U+3164 (a Hangul letter) cannot be seen.
    func testInvisibleCharactersAreVisible() {
        XCTAssertEqual(
            approval("$ a\u{202E}b\u{200B}c\u{1B}d").requestText, "$ a\u{FFFD}b\u{FFFD}c\u{FFFD}d")
        XCTAssertEqual(
            approval("$ rm report\u{034F}.txt \u{3164}x").requestText, "$ rm report\u{FFFD}.txt \u{FFFD}x")
    }

    func testAShortenedSummarySaysSo() {
        XCTAssertTrue(approval("$ echo aaaa…").isCutShort)
        XCTAssertFalse(approval("$ echo aaaa").isCutShort)
    }

    /// The Mac row had the two buttons without a word about what they answer.
    func testBothPlacesWithTheButtonsShowTheRequest() throws {
        let bar = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for file in ["CLI Pulse Bar/SessionsTab.swift", "CLIPulseCore/Sources/CLIPulseCore/LANRemoteScreens.swift"] {
            let source = try String(contentsOf: bar.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(source.contains("ApprovalRequestView(approval:"), file)
        }
    }
}
