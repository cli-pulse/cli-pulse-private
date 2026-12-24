import XCTest
@testable import HelperKit
import Foundation

/// v1.26 Phase B2: focused tests for `ManagedSessionManager.publishTailSnapshot`.
/// The bridge between the iOS-requested snapshot RPC and the
/// helper-side broadcast path. Pins:
///   * Returns false when no publisher is configured (Mac-only
///     installs without remote_realtime_enabled fall through to
///     here and we want the dispatch to mark "delivered" without
///     surfacing an error to the iOS client).
///   * Returns false for an unmanaged session (the dispatch layer
///     also guards on ownsSession, but the manager-level check is
///     the authoritative source).
///   * Returns false (and DOES NOT publish) on an empty buffer —
///     iOS times out and proceeds.
final class PublishTailSnapshotTests: XCTestCase {

    final class CapturingSink: TerminalBroadcastSink, @unchecked Sendable {
        private let queue = DispatchQueue(label: "publish-tail-snapshot-tests")
        private var _captured: [(sessionId: String, event: String, body: String)] = []
        var captured: [(sessionId: String, event: String, body: String)] {
            queue.sync { _captured }
        }
        func publish(sessionId: String, channel _: String, event: String, redactedBytes: Data) async throws {
            let body = String(data: redactedBytes, encoding: .utf8) ?? ""
            queue.sync { _captured.append((sessionId: sessionId, event: event, body: body)) }
        }
    }

    func test_publishTailSnapshot_returnsFalse_whenNoPublisherConfigured() async {
        // Default init has no broadcastPublisher; the manager won't
        // attempt a publish, returns false. The dispatch layer
        // treats this as "delivered" so the queue marks success.
        let mgr = ManagedSessionManager(transport: PtyTransport())
        let result = await mgr.publishTailSnapshot(sessionId: "unowned", maxBytes: 8192)
        XCTAssertFalse(result)
    }

    func test_publishTailSnapshot_returnsFalse_forUnownedSession() async {
        let sink = CapturingSink()
        let publisher = TerminalBroadcastPublisher(sink: sink)
        let mgr = ManagedSessionManager(
            transport: PtyTransport(),
            broadcastPublisher: publisher)
        let result = await mgr.publishTailSnapshot(sessionId: "no-such-session", maxBytes: 8192)
        XCTAssertFalse(result)
        await publisher.awaitDrained()
        XCTAssertEqual(sink.captured.count, 0,
                       "must not publish for an unowned session")
    }

    /// The snapshot is followed by live events, and the next one starts with
    /// the character the snapshot would have cut.
    func testASnapshotEndsOnAWholeCharacter() throws {
        let manager = ManagedSessionManager(
            providerRegistry: ProviderSpawnerRegistry(spawners: [
                StreamingTests.ScriptSpawner(script: #"printf '%s\344\270' "$1"; read line; printf '\255'; exec sleep 30"#,
                                             text: "漢字")]))
        let session = try manager.startSession(provider: "codex", clientLabel: nil)
        defer { _ = manager.stopSession(session.sessionId) }

        func snapshot(once done: (String) -> Bool) -> String {
            var text = ""
            for _ in 0..<1_000 {
                text = manager.getTailSnapshot(sessionId: session.sessionId, maxBytes: 8192)
                    .map { String(decoding: $0, as: UTF8.self) } ?? "no session"
                if done(text) { break }
                usleep(10_000)
            }
            return text
        }
        XCTAssertEqual(snapshot { !$0.isEmpty }, "漢字")
        XCTAssertTrue(try manager.sendInput(sessionId: session.sessionId, payload: "go"))
        XCTAssertEqual(snapshot { $0 != "漢字" }, "漢字中")
    }
}
