import XCTest
@testable import HelperKit
import Foundation
import Darwin

/// End-to-end streaming test: spin up a real server with a real
/// broker, subscribe via UDS, publish from another thread, decode
/// frames on the client side. Pin the wire-shape invariants the
/// macOS app's `LocalSessionControlClient.subscribeEvents` decodes
/// against.
final class StreamingTests: XCTestCase {

    private var sockDir: URL!

    override func setUp() {
        super.setUp()
        let parent = FileManager.default.fileExists(atPath: "/tmp") ? "/tmp" : NSTemporaryDirectory()
        sockDir = URL(fileURLWithPath: parent)
            .appendingPathComponent("clipulse-stream-tests-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: sockDir)
        super.tearDown()
    }

    private func makeServer(broker: EventBroker, registry: ApprovalRegistry, manager: ManagedSessionManager? = nil)
        throws -> (LocalSessionServer, URL)
    {
        let sockPath = sockDir.appendingPathComponent("clipulse-helper.sock")
        let server = LocalSessionServer(
            config: LocalSessionServer.Configuration(socketPath: sockPath),
            hooks: LocalSessionServer.Hooks(
                getAuthToken: { "T" },
                isLocalControlEnabled: { true },
                setLocalControlEnabled: { _ in },
                sessionManager: manager,
                listDetectedSessions: { [] },
                approvalRegistry: registry,
                eventBroker: broker
            )
        )
        try server.start()
        usleep(50_000)
        return (server, sockPath)
    }

    private func clientConnect(_ sockPath: URL) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = (sockPath.path as NSString).fileSystemRepresentation
        let len = strlen(path)
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            memcpy(ptr.baseAddress!, path, len)
        }
        let r = withUnsafePointer(to: &addr) { ap -> Int32 in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(r, 0)
        return fd
    }

    func testSubscribeReturnsAckWithSnapshotThenStreamsLiveEvents() throws {
        let broker = EventBroker()
        let registry = ApprovalRegistry()
        let (server, sockPath) = try makeServer(broker: broker, registry: registry)
        defer { server.stop() }

        let fd = clientConnect(sockPath)
        defer { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }

        // Send subscribe_events.
        let req: [String: Any] = [
            "id": "1",
            "method": "subscribe_events",
            "auth_token": "T",
            "params": [:],
        ]
        let reqData = try JSONSerialization.data(withJSONObject: req)
        try Framing.writeFrame(to: fd, body: reqData)

        // Read the ack frame.
        guard let ack = try Framing.readFrame(from: fd) else {
            XCTFail("expected ack frame, got EOF"); return
        }
        let ackDict = try JSONSerialization.jsonObject(with: ack) as! [String: Any]
        XCTAssertEqual(ackDict["ok"] as? Bool, true)
        let result = ackDict["result"] as? [String: Any]
        XCTAssertEqual(result?["subscribed"] as? Bool, true)
        XCTAssertNotNil(result?["managed_sessions"])
        XCTAssertNotNil(result?["pending_approvals"])

        // Publish a couple events from the helper side.
        broker.publish([
            "event": "output_delta",
            "session_id": "S1",
            "payload": "hello",
            "ts": 1.0,
        ])
        broker.publishToAll([
            "event": "heartbeat",
            "ts": 2.0,
        ])

        // Read both frames; order is FIFO.
        guard let f1 = try Framing.readFrame(from: fd),
              let f2 = try Framing.readFrame(from: fd) else {
            XCTFail("expected 2 streamed events"); return
        }
        let e1 = try JSONSerialization.jsonObject(with: f1) as! [String: Any]
        let e2 = try JSONSerialization.jsonObject(with: f2) as! [String: Any]
        XCTAssertEqual(e1["event"] as? String, "output_delta")
        XCTAssertEqual(e1["session_id"] as? String, "S1")
        XCTAssertEqual(e2["event"] as? String, "heartbeat")
    }

    func testSubscribeRespectsSessionFilter() throws {
        let broker = EventBroker()
        let registry = ApprovalRegistry()
        let (server, sockPath) = try makeServer(broker: broker, registry: registry)
        defer { server.stop() }
        let fd = clientConnect(sockPath)
        defer { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        let req: [String: Any] = [
            "id": "1",
            "method": "subscribe_events",
            "auth_token": "T",
            "params": ["session_id": "WANTED"],
        ]
        try Framing.writeFrame(to: fd, body: try JSONSerialization.data(withJSONObject: req))
        _ = try Framing.readFrame(from: fd)   // ack

        // Publish to a different session — must NOT be delivered.
        broker.publish([
            "event": "output_delta",
            "session_id": "OTHER",
            "payload": "should not arrive",
            "ts": 1.0,
        ])
        // Then publish to the wanted session.
        broker.publish([
            "event": "output_delta",
            "session_id": "WANTED",
            "payload": "yes please",
            "ts": 2.0,
        ])

        // Read one frame; it should be the WANTED-session event,
        // NOT the OTHER one (filtering blocks it before it ever
        // hits the per-connection queue).
        let f = try Framing.readFrame(from: fd)
        XCTAssertNotNil(f)
        let e = try JSONSerialization.jsonObject(with: f!) as! [String: Any]
        XCTAssertEqual(e["session_id"] as? String, "WANTED")
        XCTAssertEqual(e["payload"] as? String, "yes please")
    }

    func testSubscribeRejectsMissingAuthToken() throws {
        let broker = EventBroker()
        let registry = ApprovalRegistry()
        let (server, sockPath) = try makeServer(broker: broker, registry: registry)
        defer { server.stop() }
        let fd = clientConnect(sockPath)
        defer { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        let req: [String: Any] = [
            "id": "1",
            "method": "subscribe_events",
            "params": [:],
        ]
        try Framing.writeFrame(to: fd, body: try JSONSerialization.data(withJSONObject: req))
        guard let ack = try Framing.readFrame(from: fd) else {
            XCTFail("expected error ack frame"); return
        }
        let dict = try JSONSerialization.jsonObject(with: ack) as! [String: Any]
        XCTAssertEqual(dict["ok"] as? Bool, false)
        XCTAssertEqual((dict["error"] as? [String: Any])?["code"] as? String, "unauthenticated")
    }

    // MARK: - characters cut by the end of a read

    /// A session that runs a shell script instead of a CLI. `$1` is the text.
    struct ScriptSpawner: ProviderSpawner {
        let name = "codex"
        let script: String
        var text = ""
        func isAvailable() -> Bool { true }
        func argv(extraEnv: [String: String], helperArgv0: String?) -> [String] {
            ["/bin/sh", "-c", "stty -echo; " + script, "sh", text]
        }
        func supportsRemoteApproval() -> Bool { false }
    }

    /// The events of one session, in the order they were published.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [[String: Any]] = []
        init(_ broker: EventBroker) {
            broker.subscribe(sessionFilter: nil) { [self] e in lock.lock(); events.append(e); lock.unlock() }
        }
        var names: [String] {
            lock.lock(); defer { lock.unlock() }
            return events.compactMap { $0["event"] as? String }
        }
        var payloads: [String] {
            lock.lock(); defer { lock.unlock() }
            return events.compactMap { $0["payload"] as? String }
        }
    }

    private func wait(_ timeout: TimeInterval = 10, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { usleep(10_000) }
    }

    func testACharacterSplitBetweenTwoReadsArrivesWhole() throws {
        let text = "漢字かな ┌──┐ 🧪 한글"
        var config = ManagedSessionManager.Config()
        config.drainIntervalMs = 1
        config.drainChunkBytes = 4      // three-byte characters: the first read cuts the second one
        let broker = EventBroker()
        let log = EventLog(broker)
        let sink = PublishTailSnapshotTests.CapturingSink()
        let publisher = TerminalBroadcastPublisher(sink: sink)
        let manager = ManagedSessionManager(
            broker: broker, config: config,
            providerRegistry: ProviderSpawnerRegistry(spawners: [
                ScriptSpawner(script: #"printf '%s' "$1"; exec sleep 30"#, text: text)]),
            broadcastPublisher: publisher)
        let session = try manager.startSession(provider: "codex", clientLabel: nil, realtimePrivate: false)
        defer { _ = manager.stopSession(session.sessionId) }

        wait { log.payloads.joined().utf8.count >= text.utf8.count }
        XCTAssertGreaterThan(log.payloads.count, 1, "the text must have come in several reads")
        XCTAssertEqual(log.payloads.joined(), text)

        // The live mirror gets the same whole characters.
        wait { sink.captured.map(\.body).joined().utf8.count >= text.utf8.count }
        XCTAssertEqual(sink.captured.map(\.body).sorted(), log.payloads.sorted())
    }

    func testHeldBytesAreSentBeforeTheSessionEnds() throws {
        let broker = EventBroker()
        let log = EventLog(broker)
        let manager = ManagedSessionManager(
            broker: broker,
            providerRegistry: ProviderSpawnerRegistry(spawners: [
                ScriptSpawner(script: #"printf 'ok\344\270'; read line"#)]))
        let session = try manager.startSession(provider: "codex", clientLabel: nil)
        defer { _ = manager.stopSession(session.sessionId) }

        wait { !log.payloads.isEmpty }
        XCTAssertEqual(log.payloads, ["ok"], "two of three bytes are not a character yet")
        XCTAssertTrue(try manager.sendInput(sessionId: session.sessionId, payload: "go"))
        wait(3) { log.names.contains("session_stopped") }       // the first empty read ends it
        XCTAssertEqual(log.names, ["session_started", "output_delta", "output_delta", "session_stopped"])
        XCTAssertEqual(log.payloads, ["ok", "\u{FFFD}"])
    }

    // MARK: - output still unread when the session ends

    private let mixedText = String(repeating: "漢字かな ┌──┐ 🧪 한글 ", count: 5)

    /// Four bytes a read, so the session is over long before its text is read.
    private var slowReads: ManagedSessionManager.Config {
        var config = ManagedSessionManager.Config()
        config.drainIntervalMs = 10
        config.drainChunkBytes = 4
        return config
    }

    func testOutputLeftByAnExitedSessionArrivesWhole() throws {
        let broker = EventBroker()
        let log = EventLog(broker)
        // The process left in the background keeps the terminal open. Without
        // one, macOS lets the shell exit only when all its output is read.
        let manager = ManagedSessionManager(
            broker: broker, config: slowReads,
            providerRegistry: ProviderSpawnerRegistry(spawners: [
                ScriptSpawner(script: #"sleep 5 & printf '%s' "$1""#, text: mixedText)]))
        let session = try manager.startSession(provider: "codex", clientLabel: nil)
        defer { _ = manager.stopSession(session.sessionId) }

        wait { log.names.contains("session_stopped") }
        XCTAssertEqual(log.payloads.joined(), mixedText)
        XCTAssertEqual(log.names.last, "session_stopped")
    }

    /// Attaches to a stand-in for tmux that prints `output` as one line of
    /// control-mode output. The session is gone as soon as the first piece of
    /// it has been read.
    private func attachToEndingTmuxSession(output: String, broker: EventBroker, log: EventLog) throws -> ManagedSessionManager {
        let gone = sockDir.appendingPathComponent("gone")
        let text = sockDir.appendingPathComponent("output")
        try Data("%output %0 \(output)\n".utf8).write(to: text)
        let tmux = sockDir.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        case "$3" in
        has-session) [ ! -e '\(gone.path)' ] ;;
        -C) cat '\(text.path)' ;;
        esac
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux.path)
        let manager = ManagedSessionManager(broker: broker, config: slowReads)
        XCTAssertTrue(manager.attachWrappedSession(
            sessionId: "wrapped", tmuxSessionName: "wrapped", tmuxBin: tmux.path,
            socketPath: sockDir.appendingPathComponent("tmux.sock").path))
        wait { !log.payloads.isEmpty }
        try Data().write(to: gone)
        return manager
    }

    func testOutputLeftByAnEndedTmuxSessionArrivesWhole() throws {
        let broker = EventBroker()
        let log = EventLog(broker)
        let manager = try attachToEndingTmuxSession(output: mixedText, broker: broker, log: log)
        defer { manager.shutdown() }

        wait { log.names.contains("session_stopped") }
        XCTAssertEqual(log.payloads.joined(), mixedText)
        XCTAssertEqual(log.names.last, "session_stopped")
    }

    /// A process left behind can go on writing for as long as it likes. Here a
    /// tmux backlog that would take minutes to read stands in for it. The limit
    /// cuts such a backlog too: what is beyond it is lost.
    func testEndlessOutputDoesNotKeepAnEndedSessionOpen() throws {
        let broker = EventBroker()
        let log = EventLog(broker)
        let output = String(repeating: "x", count: 100_000)
        let manager = try attachToEndingTmuxSession(output: output, broker: broker, log: log)
        defer { manager.shutdown() }

        wait { log.names.contains("session_stopped") }
        XCTAssertEqual(log.names.last, "session_stopped")
    }
}
