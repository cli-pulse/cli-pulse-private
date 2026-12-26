import XCTest
@testable import HelperKit
import Foundation

/// R0 `pterm:` producer. These tests are almost entirely about ONE failure:
/// a private session's output appearing on the public `term:` topic, which is
/// fanned out with no RLS and protected only by UUID secrecy. Every assertion
/// below is written so it would FAIL if that leak were reintroduced.
final class PrivateTerminalBroadcastTests: XCTestCase {

    final class CapturingSink: TerminalBroadcastSink, @unchecked Sendable {
        private let q = DispatchQueue(label: "cap")
        private var _topics: [String] = []
        private var _bytes: [Data] = []
        var topics: [String] { q.sync { _topics } }
        var bytes: [Data] { q.sync { _bytes } }
        func publish(sessionId _: String, channel: String, event _: String, redactedBytes: Data) async throws {
            q.sync { _topics.append(channel); _bytes.append(redactedBytes) }
        }
    }

    struct ThrowingSink: TerminalBroadcastSink {
        struct Boom: Error {}
        func publish(sessionId _: String, channel _: String, event _: String, redactedBytes _: Data) async throws {
            throw Boom()
        }
    }

    // MARK: - visibility → topic

    func test_visibilityPrefixesAreDisjoint() {
        XCTAssertEqual(TerminalBroadcastVisibility.publicTopic.topicPrefix, "term:")
        XCTAssertEqual(TerminalBroadcastVisibility.privateTopic.topicPrefix, "pterm:")
        // The load-bearing property: neither prefix is a prefix of the other,
        // so prefix-routing cannot confuse them. `pterm:` famously CONTAINS
        // `term:` as a substring — this pins that it does not START with it.
        XCTAssertFalse(
            TerminalBroadcastVisibility.privateTopic.topic(for: "s").hasPrefix("term:"),
            "a pterm: topic must never satisfy the public prefix test")
        XCTAssertFalse(
            TerminalBroadcastVisibility.publicTopic.topic(for: "s").hasPrefix("pterm:"))
        for v in TerminalBroadcastVisibility.allCases {
            XCTAssertTrue(v.topic(for: "abc").hasSuffix("abc"))
        }
    }

    func test_publisherStampsTheRequestedTopic() async {
        let sink = CapturingSink()
        let pub = TerminalBroadcastPublisher(sink: sink)
        await pub.submit(sessionId: "s1", chunk: Data("a".utf8), visibility: .privateTopic)
        await pub.submit(sessionId: "s2", chunk: Data("b".utf8), visibility: .publicTopic)
        await pub.awaitDrained()
        XCTAssertEqual(sink.topics, ["pterm:s1", "term:s2"])
    }

    func test_publisherDefaultsToPublicSoExistingCallSitesAreUnchanged() async {
        let sink = CapturingSink()
        let pub = TerminalBroadcastPublisher(sink: sink)
        await pub.submit(sessionId: "s1", chunk: Data("a".utf8))
        await pub.awaitDrained()
        XCTAssertEqual(sink.topics, ["term:s1"])
    }

    func test_privatePathStillRedactsBeforeTheSink() async {
        // The redact-at-write invariant must hold on the NEW path too — a sink
        // that only redacted the public branch would be the worst of both.
        let sink = CapturingSink()
        let pub = TerminalBroadcastPublisher(sink: sink)
        let secret = "export AWS_SECRET_ACCESS_KEY=AKIAIOSFODNN7EXAMPLEKEYDATA0123456789"
        await pub.submit(sessionId: "s1", chunk: Data(secret.utf8), visibility: .privateTopic)
        await pub.awaitDrained()
        let seen = String(decoding: sink.bytes.first ?? Data(), as: UTF8.self)
        XCTAssertEqual(sink.topics, ["pterm:s1"])
        XCTAssertEqual(seen, Redactor.redact(secret))
        XCTAssertFalse(seen.contains("AKIAIOSFODNN7EXAMPLEKEYDATA0123456789"))
    }

    // MARK: - the fail-closed gate

    private func vis(_ p: Bool?, localOnly: Bool = false, enabled: Bool = true)
        -> TerminalBroadcastVisibility?
    {
        ManagedSessionManager.broadcastVisibility(
            realtimePrivate: p, localOnly: localOnly, privateEnabled: enabled)
    }

    func test_unknownPrivacyIsMutedOnBothTopics() {
        XCTAssertNil(vis(nil))
        XCTAssertEqual(vis(true), .privateTopic)
        XCTAssertEqual(vis(false), .publicTopic)
        // The old gate keeps its exact meaning: PUBLIC only for `false`.
        XCTAssertTrue(ManagedSessionManager.allowsPublicBroadcast(realtimePrivate: false))
        XCTAssertFalse(ManagedSessionManager.allowsPublicBroadcast(realtimePrivate: true))
        XCTAssertFalse(ManagedSessionManager.allowsPublicBroadcast(realtimePrivate: nil))
    }

    // MARK: - the consent gate (M4.4d)

    func test_attachedSessionWithoutConsentIsMuted() {
        // THE regression this test exists for. An attached external session is
        // stamped realtimePrivate:true at attach time, BEFORE any consent —
        // privacy there means "never on the public topic", not "publish me".
        // Consent is `cloudShared`, surfaced here as `localOnly`.
        XCTAssertNil(vis(true, localOnly: true),
                     "an attached session the user has not shared must not publish")
        // And once the user opts in, it flows.
        XCTAssertEqual(vis(true, localOnly: false), .privateTopic)
    }

    func test_localOnlyMutesThePublicTopicToo() {
        XCTAssertNil(vis(false, localOnly: true))
    }

    func test_featureGateOffMeansTheDrainLoopNeverRoutesPrivate() {
        // "Ships dark" must mean the path is not taken — not that its last hop
        // is nil. With the gate off a private record yields NO visibility, so
        // no redaction, no queue entry, no drop accounting.
        XCTAssertNil(vis(true, enabled: false))
        XCTAssertNil(vis(true, localOnly: true, enabled: false))
        // The public path is unaffected by the private gate.
        XCTAssertEqual(vis(false, enabled: false), .publicTopic)
        XCTAssertNil(vis(nil, enabled: false))
    }

    func test_visibilityTruthTableIsExhaustive() {
        // All 12 combinations, written out, because this function is the whole
        // privacy boundary and a future edit should have to change a table.
        let cases: [(Bool?, Bool, Bool, TerminalBroadcastVisibility?)] = [
            (false, false, false, .publicTopic),  (false, false, true,  .publicTopic),
            (false, true,  false, nil),           (false, true,  true,  nil),
            (true,  false, false, nil),           (true,  false, true,  .privateTopic),
            (true,  true,  false, nil),           (true,  true,  true,  nil),
            (nil,   false, false, nil),           (nil,   false, true,  nil),
            (nil,   true,  false, nil),           (nil,   true,  true,  nil),
        ]
        for (p, lo, en, want) in cases {
            XCTAssertEqual(vis(p, localOnly: lo, enabled: en), want,
                           "private=\(String(describing: p)) localOnly=\(lo) enabled=\(en)")
        }
    }

    /// tmux, resolved once. The attach path needs a real tmux server — the
    /// same dependency `WrappedSessionVerbsTests` already carries — because
    /// `sessions` is private and `startSession` spawns a real CLI, so there is
    /// no way to a live record without it.
    private static let tmuxBin: String? = {
        for p in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }()

    func test_theInstanceGateIsWiredNotJustStored() throws {
        // The one test whose job is to prove `privateBroadcastEnabled` is
        // CONSULTED rather than merely stored, and two earlier attempts could
        // not do it. The first built a manager and discarded it, asserting only
        // the static function. The second drove `publishTailSnapshot` on an
        // UNKNOWN session, where both gate states return false before the gate
        // is ever read — mutating the call site to a hardcoded `true` left all
        // 794 tests green.
        //
        // This aims at `resolvedBroadcastVisibility`, the instance method
        // `publishTailSnapshot` uses, with a REAL attached record.
        //
        // ONE of the two gate call sites. The drain loop still calls the static
        // `broadcastVisibility` inline, and hardcoding ITS `privateEnabled:` to
        // true leaves the suite green — measured. Reaching it needs a live PTY
        // producing output. Do not read this test as covering the streaming
        // producer; it does not.
        guard let bin = Self.tmuxBin else {
            throw XCTSkip("tmux not available — this assertion needs a live record")
        }
        let sockDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gatewire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        // Registered FIRST so LIFO teardown runs it LAST — after the
        // `owner.close(oh)` blocks below. `TmuxTransport.close` kills the
        // session via `tmux -S <sock> kill-session`, so unlinking the socket
        // first makes that call fail silently (`try?`) and strands the `cat`
        // children. Between the two, `endTmuxServer` ends the server whatever
        // `close` did.
        addTeardownBlock { try? FileManager.default.removeItem(at: sockDir) }
        let sock = sockDir.appendingPathComponent("s.sock").path
        addTeardownBlock { endTmuxServer(bin, socket: sock) }

        func makeManager(gate: Bool, tmux: String) throws -> ManagedSessionManager {
            let m = ManagedSessionManager(
                transport: PtyTransport(),
                broadcastPublisher: TerminalBroadcastPublisher(sink: CapturingSink()),
                privateBroadcastEnabled: gate)
            let owner = TmuxTransport(socketPath: sock, tmuxBin: tmux)
            let oh = try owner.start(sessionId: "clipulse-claude-gate-\(gate)", argv: tmuxPane)
            addTeardownBlock { owner.close(oh) }
            // Attached => realtimePrivate: true, cloudShared: false (M4.4d).
            XCTAssertTrue(m.attachWrappedSession(
                sessionId: "s-gate",
                tmuxSessionName: "clipulse-claude-gate-\(gate)",
                tmuxBin: tmux, socketPath: sock))
            addTeardownBlock { m.shutdown() }
            return m
        }

        let on = try makeManager(gate: true, tmux: bin)
        let off = try makeManager(gate: false, tmux: bin)

        // Not yet consented: BOTH mute, for the consent reason.
        XCTAssertNil(on.resolvedBroadcastVisibility(sessionId: "s-gate"))
        XCTAssertNil(off.resolvedBroadcastVisibility(sessionId: "s-gate"))

        // Consent granted: the gate is now the ONLY difference between these
        // two managers, so this pair discriminates ON from OFF. Mutating the
        // call site's `privateEnabled:` to a constant makes it fail.
        _ = on.setCloudShared("s-gate", true)
        _ = off.setCloudShared("s-gate", true)
        XCTAssertEqual(on.resolvedBroadcastVisibility(sessionId: "s-gate"), .privateTopic,
                       "gate ON + consented => the private topic")
        XCTAssertNil(off.resolvedBroadcastVisibility(sessionId: "s-gate"),
                     "gate OFF must mute even a consented private session")

        // Revoking puts it back, so consent is re-read live rather than
        // captured at attach.
        _ = on.setCloudShared("s-gate", false)
        XCTAssertNil(on.resolvedBroadcastVisibility(sessionId: "s-gate"))
    }

    // MARK: - upgrade safety: 1.52.1 -> 1.53.0 with the gate off

    func test_gateOFF_isBehaviourallyIDENTICALtoThePreProducerGate() {
        // 1.53.0 shipped to real users via the auto-updater. Anyone who upgrades
        // and never touches a flag must get EXACTLY the pre-producer behaviour.
        //
        // Before the producer existed the only gate was
        // `allowsPublicBroadcast(realtimePrivate:)`. Pin that, with the gate
        // off, `broadcastVisibility` publishes on exactly the same records —
        // and on the same topic.
        for p in [true, false, nil] as [Bool?] {
            for localOnly in [true, false] {
                let now = ManagedSessionManager.broadcastVisibility(
                    realtimePrivate: p, localOnly: localOnly, privateEnabled: false)
                let before = ManagedSessionManager.allowsPublicBroadcast(realtimePrivate: p)

                // The ONE input pair where they differ is unreachable in
                // production — see the invariant test below — so it is excluded
                // here deliberately rather than silently.
                if p == false && localOnly { continue }

                XCTAssertEqual(now != nil, before,
                    "gate OFF must publish on exactly the pre-producer set "
                    + "(private=\(String(describing: p)) localOnly=\(localOnly))")
                if before {
                    XCTAssertEqual(now, .publicTopic,
                                   "and on the same topic it always used")
                }
            }
        }
    }

    func test_theOneDivergentInputPairIsUnreachable() {
        // The excluded pair above is (realtimePrivate == false, localOnly == true).
        // `localOnly` is `attached && !cloudShared`, so it needs an ATTACHED
        // record — and every attached record is stamped realtimePrivate: true.
        // If that ever stops being true, the exclusion above becomes a real
        // behaviour change for upgrading users, so pin the invariant itself.
        let src = try? String(
            contentsOfFile: "HelperSwift/Sources/HelperKit/ManagedSessionManager.swift",
            encoding: .utf8)
        // Fall back to a relative path when the test runs from the package dir.
        let text = src ?? (try? String(
            contentsOfFile: "Sources/HelperKit/ManagedSessionManager.swift",
            encoding: .utf8)) ?? ""
        guard !text.isEmpty else {
            // Source not reachable from the test's cwd — assert the behaviour
            // directly instead of the source, so this never silently passes.
            XCTAssertNil(ManagedSessionManager.broadcastVisibility(
                realtimePrivate: false, localOnly: true, privateEnabled: false))
            return
        }
        guard let attachRange = text.range(of: "public func attachWrappedSession") else {
            return XCTFail("attachWrappedSession moved — re-check the invariant")
        }
        let body = String(text[attachRange.lowerBound...].prefix(4000))
        XCTAssertTrue(body.contains("realtimePrivate: true"),
            "attachWrappedSession no longer stamps realtimePrivate:true, so "
            + "(private=false, localOnly=true) may now be reachable — the "
            + "gate-OFF equivalence above no longer holds")
    }

    // MARK: - routing

    func test_routerSendsPrivateTopicsToThePrivateSinkOnly() async throws {
        let pub = CapturingSink(), priv = CapturingSink()
        let router = PrivacyRoutingBroadcastSink(publicSink: pub, privateSink: priv)
        try await router.publish(sessionId: "s", channel: "pterm:s", event: "stdout", redactedBytes: Data("x".utf8))
        try await router.publish(sessionId: "s", channel: "term:s", event: "stdout", redactedBytes: Data("y".utf8))
        XCTAssertEqual(priv.topics, ["pterm:s"])
        XCTAssertEqual(pub.topics, ["term:s"])
    }

    func test_routerRefusesPrivateChunkWhenPrivateSinkIsAbsent() async {
        // The dark-ship state. A `pterm:` chunk with no private sink must be
        // REFUSED, never downgraded onto the public topic.
        let pub = CapturingSink()
        let router = PrivacyRoutingBroadcastSink(publicSink: pub, privateSink: nil)
        do {
            try await router.publish(
                sessionId: "s", channel: "pterm:s", event: "stdout", redactedBytes: Data("x".utf8))
            XCTFail("expected a refusal")
        } catch let e as PrivacyRoutingBroadcastSink.RouteError {
            XCTAssertEqual(e, .privateSinkUnavailable)
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertTrue(pub.topics.isEmpty, "a private chunk must never reach the public sink")
    }

    func test_routerRefusesUnknownPrefix() async {
        let pub = CapturingSink(), priv = CapturingSink()
        let router = PrivacyRoutingBroadcastSink(publicSink: pub, privateSink: priv)
        for bogus in ["", "sterm:s", "PTERM:s", "pterm", "x:pterm:s"] {
            do {
                try await router.publish(
                    sessionId: "s", channel: bogus, event: "stdout", redactedBytes: Data("x".utf8))
                XCTFail("expected refusal for \(bogus)")
            } catch let e as PrivacyRoutingBroadcastSink.RouteError {
                XCTAssertEqual(e, .unroutableTopic(bogus))
            } catch { XCTFail("wrong error for \(bogus): \(error)") }
        }
        XCTAssertTrue(pub.topics.isEmpty && priv.topics.isEmpty)
    }

    func test_publisherCountsARoutingRefusalAsADropAndKeepsGoing() async {
        // A refusal must not wedge the drain loop; the next chunk still flows.
        let pub = TerminalBroadcastPublisher(sink: ThrowingSink())
        await pub.submit(sessionId: "s", chunk: Data("a".utf8), visibility: .privateTopic)
        await pub.awaitDrained()
        let dropped = await pub.droppedSinceStart
        XCTAssertEqual(dropped, 1)
    }

    // MARK: - the relay sink

    func test_relaySinkRefusesAPublicTopic() async {
        // Defence in depth: even if the router were mis-wired, the private sink
        // itself will not publish a `term:` chunk.
        let sink = EdgeRelayPrivateBroadcastSink(
            configProvider: { .init(deviceId: "d", helperSecret: "s",
                                   supabaseURL: "https://x.example", supabaseAnonKey: "k") })
        do {
            try await sink.publish(
                sessionId: "s", channel: "term:s", event: "stdout", redactedBytes: Data("x".utf8))
            XCTFail("expected a refusal")
        } catch let e as EdgeRelayPrivateBroadcastSink.SinkError {
            XCTAssertEqual(e, .wrongTopic("term:s"))
        } catch { XCTFail("wrong error: \(error)") }
    }

    func test_relayBatchSplitPreservesOrderAndBoundsSize() {
        // DISTINGUISHABLE fixtures. An earlier version used four identical
        // 10-byte blobs, so it asserted the shape of the split and could not
        // have detected reordering at all — the one property whose violation
        // corrupts a terminal.
        let mk = { (i: Int, n: Int) in
            (event: "stdout", bytes: Data([UInt8(i)]) + Data(repeating: 0x41, count: n - 1))
        }
        let items = (1...4).map { mk($0, 10) }
        let out = EdgeRelayPrivateBroadcastSink.split(items, maxBytes: 25, maxCount: 64)
        XCTAssertEqual(out.map(\.count), [2, 2])
        XCTAssertEqual(out.flatMap { $0 }.map { $0.bytes.first! }, [1, 2, 3, 4],
                       "split must preserve order across batches")

        // A single oversized chunk becomes its own batch rather than vanishing.
        let big = EdgeRelayPrivateBroadcastSink.split(
            [mk(9, 100), mk(8, 1)], maxBytes: 25, maxCount: 64)
        XCTAssertEqual(big.map(\.count), [1, 1])
        XCTAssertEqual(big[0][0].bytes.count, 100)
        XCTAssertEqual(big.flatMap { $0 }.map { $0.bytes.first! }, [9, 8])
    }

    func test_relayBatchSplitBoundsCountToMatchTheRelay() {
        // The relay rejects >MAX_CHUNKS (64) WHOLESALE with 400, so a bound on
        // bytes alone would turn a burst of small chunks into total loss.
        let tiny = (0..<150).map { i in
            (event: "stdout", bytes: Data([UInt8(i % 251)]))
        }
        let out = EdgeRelayPrivateBroadcastSink.split(tiny, maxBytes: 64 * 1024, maxCount: 64)
        XCTAssertEqual(out.map(\.count), [64, 64, 22])
        XCTAssertTrue(out.allSatisfy { $0.count <= 64 })
        XCTAssertEqual(out.flatMap { $0 }.count, 150)
        XCTAssertEqual(out.flatMap { $0 }.map { $0.bytes.first! },
                       tiny.map { $0.bytes.first! }, "order preserved across count splits")
    }
}
