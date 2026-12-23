#if os(macOS)
import XCTest

/// Temporary logging of the session stream shipped for many versions and wrote
/// session ids to the system log in clear text.
final class DebugOutputTests: XCTestCase {

    func testNoStreamDebugOutputShips() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for (file, known) in [
            ("CLIPulseCore/Sources/CLIPulseCore/LocalSessionControlState.swift", "func subscribeToLocalEvents(sessionId: String)"),
            ("CLI Pulse Bar/SessionsTab.swift", "state.subscribeToLocalEvents(sessionId: sid)"),
        ] {
            let source = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(source.contains(known), "\(file) is not the file this test means")
            XCTAssertFalse(source.contains("[stream-debug]"), file)
            XCTAssertFalse(source.contains("sessionId, privacy: .public"), "\(file) logs a session id in clear text")
        }
    }
}
#endif
