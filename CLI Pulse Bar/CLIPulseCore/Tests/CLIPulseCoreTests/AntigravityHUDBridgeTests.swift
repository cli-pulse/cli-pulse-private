#if os(macOS)
import Combine
import XCTest
@testable import CLIPulseCore

/// 1.66: Pulse Bridge v1 with Antigravity HUD. Every request here ends in
/// `FakeHUD`; no test opens a connection, and the keychain is the in-memory one.
@MainActor
final class AntigravityHUDBridgeTests: XCTestCase {
    private var hud = FakeHUD()
    private var clock = HUDClock()

    override func setUp() async throws {
        hud = FakeHUD()
        clock = HUDClock()
        _ = KeychainHelper.delete(key: AntigravityHUDCredentialStore.key)
    }

    override func tearDown() async throws {
        KeychainHelper.lockedKeysForTesting = []
        _ = KeychainHelper.delete(key: AntigravityHUDCredentialStore.key)
    }

    private func makeBridge(
        antigravityIsUsed: Bool = false, mayRun: @escaping @MainActor () -> Bool = { true }
    ) -> AntigravityHUDBridge {
        let clock = clock
        return AntigravityHUDBridge(.init(
            client: client,
            antigravityIsUsed: { antigravityIsUsed },
            now: { clock.now },
            // Waiting moves the clock, unless a test holds it.
            sleep: { seconds in
                while clock.isHeld { try await Task.sleep(nanoseconds: 1_000_000) }
                try Task.checkCancellation()
                clock.advance(seconds)
            }), mayRun: mayRun)
    }

    private var client: AntigravityHUDClient {
        AntigravityHUDClient(load: { [hud] in try await hud.answer($0) })
    }

    private func quota(
        _ buckets: [GeminiCollector.AntigravityQuota.Bucket]? = nil
    ) -> GeminiCollector.AntigravityQuota {
        GeminiCollector.AntigravityQuota(buckets: buckets ?? [
            .init(group: .gemini, window: .fiveHour, remainingFraction: 0.71, resetTime: "2026-12-11T15:00:00Z"),
            .init(group: .gemini, window: .weekly, remainingFraction: 0.82, resetTime: "2026-12-16T00:00:00Z"),
            .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 0.38, resetTime: "2026-12-11T14:30:00Z"),
            .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0.66, resetTime: "2026-12-16T00:00:00Z"),
        ])
    }

    private func wait(for what: String, line: UInt = #line, _ done: () -> Bool) async {
        let limit = Date().addingTimeInterval(10)
        while !done(), Date() < limit { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(done(), "never: \(what)", line: line)
    }

    /// A pairing up to the code on screen, its HUD's user still to click: it
    /// stays there until the test lets go of the clock.
    private func showingItsCode(_ bridge: AntigravityHUDBridge, line: UInt = #line) async -> Task<Void, Never> {
        clock.isHeld = true
        let pairing = Task { await bridge.pair() }
        await wait(for: "the code", line: line) { bridge.link == .pairing(code: FakeHUD.code) }
        return pairing
    }

    private func paired() async -> AntigravityHUDBridge {
        let bridge = makeBridge()
        hud.decision = .approve
        await bridge.pair()
        XCTAssertEqual(bridge.link, .paired(running: true))
        hud.requests = []
        return bridge
    }

    private var storedToken: String? {
        KeychainHelper.load(key: AntigravityHUDCredentialStore.key)
            .flatMap { try? JSONDecoder().decode(AntigravityHUDCredential.self, from: Data($0.utf8)) }?.token
    }

    // MARK: - What CLI Pulse sends

    func testTheQuotaIsThePercentagesAndTheResetsAndNothingElse() throws {
        let readAt = try XCTUnwrap(sharedISO8601Parse("2026-12-11T12:00:00Z"))
        let payload = try XCTUnwrap(AntigravityHUDQuota(quota(), readAt: readAt))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(String(decoding: try encoder.encode(payload), as: UTF8.self), """
        {"pools":[\
        {"fiveHour":{"resetAt":"2026-12-11T14:30:00Z","usedPct":62},"id":"claude-gpt","label":"Claude & GPT",\
        "weekly":{"resetAt":"2026-12-16T00:00:00Z","usedPct":34}},\
        {"fiveHour":{"resetAt":"2026-12-11T15:00:00Z","usedPct":29},"id":"gemini","label":"Gemini",\
        "weekly":{"resetAt":"2026-12-16T00:00:00Z","usedPct":18}}],\
        "provider":"antigravity","updatedAt":"2026-12-11T12:00:00Z"}
        """)
    }

    func testAQuotaWithGapsLeavesThemOut() throws {
        let payload = try XCTUnwrap(AntigravityHUDQuota(quota([
            .init(group: .gemini, window: .fiveHour, remainingFraction: 1.0 / 3, resetTime: "2026-12-11T15:00:00.25+09:00"),
            .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0, resetTime: "soon"),
        ]), readAt: Date()))
        XCTAssertEqual(payload.pools.map(\.id), ["claude-gpt", "gemini"])
        XCTAssertNil(payload.pools[0].fiveHour)
        XCTAssertEqual(payload.pools[0].weekly, .init(usedPct: 100, resetAt: nil))
        XCTAssertEqual(payload.pools[1].fiveHour, .init(usedPct: 66.7, resetAt: "2026-12-11T06:00:00Z"))
        XCTAssertNil(AntigravityHUDQuota(quota([]), readAt: Date()), "nothing measured, nothing to send")
    }

    /// To 127.0.0.1, never with an `Origin`, and the token only where it is
    /// asked for.
    func testEveryRequestStaysOnThisMac() async {
        let bridge = makeBridge()
        hud.decision = .approve
        await bridge.quotaWasRead(quota(), at: clock.now)
        await bridge.pair()
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertFalse(hud.requests.isEmpty)
        for request in hud.requests {
            XCTAssertEqual(request.url?.host, "127.0.0.1")
            XCTAssertEqual(request.url?.scheme, "http")
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            let path = request.url?.path ?? ""
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           ["/api/bridge/quota", "/api/bridge/telemetry"].contains(path) ? "Bearer \(FakeHUD.token)" : nil,
                           path)
        }
    }

    // MARK: - Finding it

    func testTheHUDIsFoundOnAnyOfItsPorts() async {
        for port in AntigravityHUDClient.ports {
            hud.port = port
            let found = await client.findPort(tryingFirst: nil)
            XCTAssertEqual(found, port)
        }
    }

    func testSomethingElseOnThePortIsNotAHUD() async {
        for hello: [String: Any] in [
            ["product": "something-else", "bridgeVersion": 1],
            ["product": "antigravity-hud", "bridgeVersion": 2],
            ["product": "antigravity-hud"],
        ] {
            hud.hello = hello
            let found = await client.findPort(tryingFirst: nil)
            XCTAssertNil(found, "\(hello)")
        }
        // The HUD before Pulse Bridge answers 404.
        hud.hello = nil
        let found = await client.findPort(tryingFirst: nil)
        XCTAssertNil(found)
    }

    func testWithoutAHUDItLooksOnceInFiveMinutesAndSaysNothing() async {
        hud.port = nil
        let bridge = makeBridge()
        for _ in 0..<3 {
            await bridge.quotaWasRead(quota(), at: clock.now)
            await bridge.readTelemetry()
        }
        XCTAssertEqual(hud.requests.count, 3, "each port once")
        XCTAssertEqual(bridge.link, .notFound)
        XCTAssertNil(bridge.problem)
        clock.advance(AntigravityHUDBridge.probeInterval)
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(hud.requests.count, 6)
    }

    func testWithoutAntigravityNothingIsLookedFor() async {
        let bridge = makeBridge()
        await bridge.readTelemetry()
        XCTAssertEqual(hud.requests.count, 0)
        XCTAssertEqual(bridge.link, .unknown)
        XCTAssertFalse(bridge.hasSeenAntigravity)
    }

    /// 1.67: its limits are not read, on an App Store Mac or any other, and
    /// the card can offer to connect all the same.
    func testAnAppStoreMacCanStillFindTheHUD() async {
        let bridge = makeBridge(antigravityIsUsed: true)
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertTrue(bridge.hasSeenAntigravity, "Settings shows its row")
        hud.port = nil
        let without = makeBridge(antigravityIsUsed: true)
        hud.requests = []
        for _ in 0..<3 { await without.readTelemetry() }
        XCTAssertEqual(hud.requests.count, 3, "each port once")
        XCTAssertEqual(without.link, .notFound)
        XCTAssertNil(without.problem)
    }

    /// 1.67: connected as before, with the session, and the HUD is told no
    /// limits: neither at once nor with each look.
    func testNoLimitsAreSentWithoutAReading() async {
        let bridge = makeBridge(antigravityIsUsed: true)
        hud.decision = .approve
        await bridge.readTelemetry()
        await bridge.pair()
        for _ in 0..<3 {
            clock.advance(AntigravityHUDBridge.telemetryInterval)
            await bridge.readTelemetry()
        }
        XCTAssertEqual(bridge.link, .paired(running: true))
        XCTAssertEqual(bridge.telemetry?.contextPercent, 42.5)
        XCTAssertNil(hud.pushed)
        XCTAssertFalse(hud.requests.contains { $0.url?.path == "/api/bridge/quota" })
        // Control: a reading would have been sent.
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertNotNil(hud.pushed)
    }

    func testNothingIsLookedForAfterNotNow() async {
        let bridge = makeBridge(antigravityIsUsed: true, mayRun: { false })
        await bridge.quotaWasRead(quota(), at: clock.now)
        await bridge.readTelemetry()
        await bridge.pair()
        XCTAssertEqual(hud.requests.count, 0)
        XCTAssertFalse(bridge.hasSeenAntigravity)
    }

    func testAnUnpairedHUDThatQuitIsNoticed() async {
        let bridge = makeBridge()
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(bridge.link, .found)
        hud.port = nil
        clock.advance(AntigravityHUDBridge.probeInterval)
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .notFound)
    }

    // MARK: - Pairing

    func testAllowPairsSavesTheTokenAndSendsWhatWasRead() async throws {
        let bridge = makeBridge()
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertNil(hud.pushed, "not before its user said yes")
        let pairing = await showingItsCode(bridge)
        XCTAssertTrue(bridge.isConnecting)
        hud.decision = .approve
        clock.isHeld = false
        await pairing.value
        XCTAssertFalse(bridge.isConnecting)
        XCTAssertEqual(bridge.link, .paired(running: true))
        XCTAssertNil(bridge.problem)
        XCTAssertEqual(storedToken, FakeHUD.token)
        XCTAssertNotNil(hud.pushed, "the limits already read go at once")
        XCTAssertEqual(bridge.telemetry?.contextPercent, 42.5)

        let asked = try XCTUnwrap(hud.pairBody)
        XCTAssertEqual(asked["client"] as? String, "cli-pulse")
        XCTAssertEqual(asked["clientName"] as? String, "CLI Pulse")
        XCTAssertEqual(asked["scopes"] as? [String], ["read:telemetry", "write:quota"])
        XCTAssertEqual(Set(asked.keys), ["client", "clientName", "scopes", "nonce"])
    }

    func testEachWayPairingEndsWithoutAToken() async {
        let cases: [(FakeHUD.Decision, AntigravityHUDBridge.Problem)] = [
            (.deny, .denied), (.wait, .expired), (.expire, .expired), (.forget, .expired),
            (.approveWithoutToken, .failed), (.approveWithBadToken, .failed), (.forbid, .failed),
        ]
        for (decision, problem) in cases {
            hud.decision = decision
            let bridge = makeBridge()
            await bridge.pair()
            XCTAssertEqual(bridge.problem, problem, "\(decision)")
            XCTAssertEqual(bridge.link, .found, "\(decision)")
            XCTAssertNil(storedToken, "\(decision)")
        }
    }

    func testAPairingTheHUDDropsInTheMiddleGoesOn() async {
        hud.decision = .approve
        hud.pollsThatFail = 3
        let bridge = makeBridge()
        await bridge.pair()
        XCTAssertEqual(bridge.link, .paired(running: true))
    }

    func testConnectWithoutAHUDSaysSo() async {
        hud.port = nil
        let bridge = makeBridge()
        await bridge.pair()
        XCTAssertEqual(bridge.problem, .notFound)
        XCTAssertEqual(bridge.link, .notFound)
        // A click looks every time, not once in five minutes.
        hud.port = 3789
        hud.decision = .approve
        await bridge.pair()
        XCTAssertEqual(bridge.link, .paired(running: true))
    }

    func testAPairingCodeIsShownOnlyWhenItIsOne() async {
        for (id, code) in [("../quota", "4821"), ("abc", "<b>4821</b>"), ("", "4821"), ("abc\n", "4821")] {
            hud.requestID = id
            hud.code = code
            let bridge = makeBridge()
            await bridge.pair()
            XCTAssertEqual(bridge.problem, .failed, "\(id) \(code)")
        }
    }

    func testCancelEndsIt() async {
        let bridge = makeBridge()
        let pairing = await showingItsCode(bridge)
        hud.requests = []
        bridge.cancelConnecting()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertFalse(bridge.isConnecting)
        hud.decision = .approve
        clock.isHeld = false
        await pairing.value
        XCTAssertEqual(hud.requests.count, 0, "the HUD is not asked for its answer any more")
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(bridge.problem)
        XCTAssertNil(storedToken)
    }

    func testAnAnswerThatComesAfterCancelChangesNothing() async {
        let bridge = makeBridge()
        hud.decision = .approve
        hud.whileAnswering = { path in
            if path.hasPrefix("/api/bridge/pair/") { bridge.cancelConnecting() }
        }
        await bridge.pair()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(bridge.problem)
        XCTAssertNil(storedToken)
    }

    /// The old token's removal, held up by a dialog, must not take the new one.
    func testConnectingAgainRightAfterDisconnectKeepsTheNewToken() async {
        let bridge = await paired()
        AntigravityHUDCredentialStore.queue.suspend()
        let removal = Task { await bridge.disconnect() }
        await wait(for: "disconnected") { bridge.link == .found }
        hud.token = "aghud_second"
        let pairing = Task { await bridge.pair() }
        await wait(for: "paired again") { bridge.link == .paired(running: true) }
        XCTAssertEqual(storedToken, FakeHUD.token, "both changes wait their turn")
        AntigravityHUDCredentialStore.queue.resume()
        await removal.value
        await pairing.value
        XCTAssertEqual(storedToken, "aghud_second")
        XCTAssertNil(bridge.problem)
    }

    /// A request of the pairing before, failing late, says nothing about this one.
    func testALateFailureOfTheOldTokenLeavesTheNewPairingAlone() async {
        for status in [401, 500] {
            let bridge = await paired()
            hud.whileAnswering = { [hud] path in
                guard path == "/api/bridge/telemetry" else { return }
                hud.whileAnswering = nil
                await bridge.disconnect()
                hud.token = "aghud_new\(status)"
                await bridge.pair()
                hud.nextStatus = status
            }
            await bridge.readTelemetry()
            XCTAssertNil(hud.nextStatus, "the old request did fail")
            XCTAssertEqual(bridge.link, .paired(running: true), "\(status)")
            XCTAssertEqual(storedToken, "aghud_new\(status)")
        }
    }

    /// What a click came to is not said of a HUD looked at afresh.
    func testAProblemGoesWithTheNextLook() async {
        let bridge = makeBridge()
        hud.decision = .deny
        await bridge.pair()
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(bridge.problem, .denied, "still about this HUD")
        hud.port = nil
        clock.advance(AntigravityHUDBridge.probeInterval)
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(bridge.link, .notFound)
        XCTAssertNil(bridge.problem)
    }

    func testAKeychainThatRefusesLeavesItConnectedAndSaysSo() async {
        KeychainHelper.lockedKeysForTesting = [AntigravityHUDCredentialStore.key]
        hud.decision = .approve
        let bridge = makeBridge()
        await bridge.pair()
        XCTAssertEqual(bridge.link, .paired(running: true))
        XCTAssertEqual(bridge.problem, .keychain)
        hud.knowsToken = false
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(bridge.problem, "there is nothing left to keep")
    }

    // MARK: - Paired

    func testAPairingOutlivesARestart() async {
        _ = await paired()
        let next = makeBridge()
        await next.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(next.link, .paired(running: true))
        XCTAssertNotNil(hud.pushed)
    }

    /// A locked keychain says nothing about whether there is a pairing.
    func testALockedKeychainIsAskedAgain() async {
        _ = await paired()
        KeychainHelper.lockedKeysForTesting = [AntigravityHUDCredentialStore.key]
        let next = makeBridge()
        await next.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(next.link, .found)
        KeychainHelper.lockedKeysForTesting = []
        await next.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(next.link, .paired(running: true))
    }

    func testA401ForgetsTheTokenAndStops() async {
        let bridge = await paired()
        hud.knowsToken = false
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(hud.requests.map { $0.url?.path }, ["/api/bridge/quota"], "no second try")
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(bridge.telemetry)
        XCTAssertNil(storedToken)
        XCTAssertNil(bridge.problem, "nobody clicked anything")
        await bridge.quotaWasRead(quota(), at: clock.now)
        await bridge.readTelemetry()
        XCTAssertEqual(hud.requests.count, 1, "nothing is asked with no token")
    }

    func testA401OnTheTelemetryForgetsTheTokenToo() async {
        let bridge = await paired()
        hud.knowsToken = false
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(storedToken)
    }

    func testAHUDThatQuitKeepsThePairingAndIsFoundAgainOnAnotherPort() async {
        let bridge = await paired()
        hud.port = nil
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(bridge.link, .paired(running: false))
        XCTAssertNil(bridge.telemetry)
        XCTAssertEqual(storedToken, FakeHUD.token)
        hud.port = 3790
        clock.advance(1)
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(bridge.link, .paired(running: true))
        XCTAssertEqual(hud.requests.last?.url?.port, 3790)
        XCTAssertEqual(hud.requests.last?.url?.path, "/api/bridge/quota")
    }

    func testOnlyWhatTheHUDAllowedIsDone() async {
        hud.scopes = ["read:telemetry"]
        let bridge = await paired()
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertNil(hud.pushed)
        hud.scopes = ["write:quota"]
        let other = await paired()
        await other.readTelemetry()
        XCTAssertNil(other.telemetry)
        XCTAssertEqual(hud.requests.count, 0)
    }

    /// The HUD dates limits by when they reach it, so an hour-old reading
    /// would pass for a new one.
    func testOldLimitsAreNotSent() async {
        let bridge = makeBridge()
        await bridge.quotaWasRead(quota(), at: clock.now)
        clock.advance(3_600)
        hud.decision = .approve
        await bridge.pair()
        XCTAssertNil(hud.pushed)
    }

    func testDisconnectForgetsTheToken() async {
        let bridge = await paired()
        await bridge.disconnect()
        XCTAssertEqual(bridge.link, .found)
        XCTAssertNil(storedToken)
        XCTAssertNil(bridge.telemetry)
        XCTAssertNil(bridge.problem)
    }

    /// Settings shows its row, and the way to the HUD, once one was looked for.
    func testDisconnectingFromAHUDThatQuitLeavesTheRow() async {
        _ = await paired()
        let bridge = makeBridge()
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .paired(running: true))
        hud.port = nil
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.link, .paired(running: false))
        await bridge.disconnect()
        XCTAssertEqual(bridge.link, .notFound)
    }

    /// "Not now", Demo or signing out, whatever is on its way then. The app's
    /// answer changes first; the bridge is stopped with it or a moment later.
    func testNothingMoreIsAskedOnceCLIPulseMayNotReadThisMac() async {
        let paths = ["/api/bridge/hello", "/api/bridge/pair", "/api/bridge/pair/0a1b2c", "/api/bridge/quota"]
        for (last, atOnce) in paths.flatMap({ [($0, true), ($0, false)] }) {
            let what = "\(last) \(atOnce)"
            _ = KeychainHelper.delete(key: AntigravityHUDCredentialStore.key)
            hud = FakeHUD()
            hud.decision = .approve
            var isAllowed = true
            let bridge = makeBridge(mayRun: { isAllowed })
            hud.whileAnswering = { path in
                guard path == last else { return }
                isAllowed = false
                if atOnce { bridge.stop() }
            }
            await bridge.quotaWasRead(quota(), at: clock.now)
            await bridge.pair()
            XCTAssertEqual(hud.requests.last?.url?.path, last, what)
            XCTAssertEqual(hud.requests.filter { $0.url?.path == last }.count, 1, what)
            if !atOnce { bridge.stop() }
            XCTAssertFalse(bridge.isConnecting, what)
            XCTAssertNil(bridge.problem, what)
            XCTAssertNil(bridge.telemetry, what)
            XCTAssertFalse(bridge.hasSeenAntigravity, what)
            XCTAssertEqual(bridge.link, last == "/api/bridge/quota" ? .paired(running: false) : .unknown, what)
        }
    }

    func testItFollowsWhetherCLIPulseMayReadThisMac() async {
        _ = await paired()
        let changes = PassthroughSubject<Void, Never>()
        var isAllowed = false
        let bridge = makeBridge(mayRun: { false })
        bridge.start(changes: changes.eraseToAnyPublisher()) { isAllowed }
        await bridge.quotaWasRead(quota(), at: clock.now)
        XCTAssertEqual(hud.requests.count, 0)
        // Sent before the change, as `objectWillChange` is.
        changes.send()
        isAllowed = true
        await bridge.quotaWasRead(quota(), at: clock.now)
        await bridge.readTelemetry()
        XCTAssertNotNil(bridge.telemetry)
        changes.send()
        await wait(for: "the yes") { bridge.telemetry != nil }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNotNil(bridge.telemetry)
        changes.send()
        isAllowed = false
        await wait(for: "the stop") { bridge.telemetry == nil }
        XCTAssertFalse(bridge.hasSeenAntigravity)
        XCTAssertEqual(storedToken, FakeHUD.token)
    }

    /// Without this it would do nothing at all, and say nothing either.
    func testTheAppStartsIt() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(
            contentsOf: package.deletingLastPathComponent().appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "AntigravityHUDBridge.shared.start(state: state)").count, 2)
    }

    func testStopDropsWhatWasReadAndKeepsThePairing() async {
        let bridge = await paired()
        await bridge.quotaWasRead(quota(), at: clock.now)
        bridge.stop()
        XCTAssertNil(bridge.telemetry)
        XCTAssertFalse(bridge.hasSeenAntigravity)
        XCTAssertEqual(bridge.link, .paired(running: false))
        XCTAssertEqual(storedToken, FakeHUD.token)
    }

    // MARK: - What the HUD says

    private nonisolated static let noon = Date(timeIntervalSince1970: 1_797_000_000)

    private func telemetry(_ session: [String: Any]?, version: Int = 2, source: String = "antigravity-hud",
                           at now: Date = AntigravityHUDBridgeTests.noon) throws -> AntigravityHUDTelemetry? {
        let body: [String: Any] = [
            "schemaVersion": version, "source": source, "activeSession": session ?? NSNull(),
            "alerts": [["message": "Session \"a title\" is full"]],
        ]
        return AntigravityHUDTelemetry(try JSONSerialization.data(withJSONObject: body), receivedAt: now)
    }

    func testTheTelemetryIsRead() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let expiry = now.addingTimeInterval(240)
        let read = try XCTUnwrap(telemetry([
            "contextPct": 42.53, "burnRate": ["avgDeltaPerTurn": 3_120, "estTurnsToFull": NSNull()],
            "cacheExpiresAt": sharedISO8601FractionalString(from: expiry),
        ], at: now))
        XCTAssertEqual(read.contextPercent, 42.53)
        XCTAssertEqual(read.tokensPerTurn, 3_120)
        XCTAssertEqual(try XCTUnwrap(read.cacheExpiresAt).timeIntervalSince(expiry), 0, accuracy: 0.01)
    }

    func testTelemetryWithGapsAndNonsense() throws {
        XCTAssertEqual(try telemetry(nil)?.isEmpty(at: Self.noon), true, "no session")
        let odd = try XCTUnwrap(telemetry([
            "contextPct": 130, "burnRate": ["avgDeltaPerTurn": -40], "cacheExpiresAt": "2001-01-01T00:00:00Z",
        ]))
        XCTAssertEqual(odd.contextPercent, 100)
        XCTAssertNil(odd.tokensPerTurn, "a context that shrinks has no rate to show")
        XCTAssertNil(odd.cacheExpiresAt, "a cache that went cold")
        XCTAssertEqual(try telemetry(["contextPct": NSNull(), "burnRate": NSNull(), "cacheExpiresAt": NSNull()])?.isEmpty(at: Self.noon), true)
        XCTAssertNil(try telemetry([:], version: 1))
        XCTAssertNil(try telemetry([:], version: 3))
        XCTAssertNil(try telemetry([:], source: "other"))
        XCTAssertNil(AntigravityHUDTelemetry(Data("not json".utf8), receivedAt: Date()))
    }

    /// The HUD counts whole seconds from each request, so one moment comes
    /// back a little off every time.
    func testTheCountdownDoesNotJump() async throws {
        let bridge = await paired()
        let first = try XCTUnwrap(bridge.telemetry?.cacheExpiresAt)
        hud.cacheShift = 0.9
        await bridge.readTelemetry()
        XCTAssertEqual(bridge.telemetry?.cacheExpiresAt, first)
        hud.cacheShift = 60
        await bridge.readTelemetry()
        XCTAssertEqual(try XCTUnwrap(bridge.telemetry?.cacheExpiresAt).timeIntervalSince(first), 60, accuracy: 0.01)
    }

    // MARK: - The card

    func testWhatTheCardShows() {
        let now = Date()
        func state(_ link: AntigravityHUDBridge.Link, _ problem: AntigravityHUDBridge.Problem? = nil,
                   _ telemetry: AntigravityHUDTelemetry? = nil, isConnecting: Bool = false) -> AntigravityHUDCardState {
            .resolve(link: link, problem: problem, isConnecting: isConnecting, telemetry: telemetry, now: now)
        }
        let session = AntigravityHUDTelemetry(contextPercent: 40, tokensPerTurn: nil, cacheExpiresAt: nil, receivedAt: now)
        let old = AntigravityHUDTelemetry(
            contextPercent: 40, tokensPerTurn: nil, cacheExpiresAt: nil, receivedAt: now.addingTimeInterval(-600))
        let empty = AntigravityHUDTelemetry(contextPercent: nil, tokensPerTurn: nil, cacheExpiresAt: nil, receivedAt: now)
        XCTAssertEqual(state(.unknown), .hidden)
        XCTAssertEqual(state(.notFound, .notFound), .hidden, "no HUD, no line")
        XCTAssertEqual(state(.found), .canConnect)
        XCTAssertEqual(state(.found, isConnecting: true), .connecting)
        XCTAssertEqual(state(.found, .denied), .failed(.denied))
        XCTAssertEqual(state(.pairing(code: "4821")), .pairing(code: "4821"))
        XCTAssertEqual(state(.paired(running: true), nil, session), .session(session))
        XCTAssertEqual(state(.paired(running: true), nil, old), .hidden)
        XCTAssertEqual(state(.paired(running: true), nil, empty), .hidden)
        let warm = AntigravityHUDTelemetry(
            contextPercent: nil, tokensPerTurn: nil, cacheExpiresAt: now.addingTimeInterval(5), receivedAt: now)
        XCTAssertEqual(state(.paired(running: true), nil, warm), .session(warm))
        let cold = AntigravityHUDTelemetry(contextPercent: nil, tokensPerTurn: nil, cacheExpiresAt: now, receivedAt: now)
        XCTAssertEqual(state(.paired(running: true), nil, cold), .hidden, "no title with nothing after it")
        XCTAssertEqual(state(.paired(running: false)), .hidden)
    }
}

private final class HUDClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_797_000_000)
    private var held = false
    var now: Date { lock.withLock { date } }
    var isHeld: Bool {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// Antigravity HUD's side of Pulse Bridge v1, as its server.js and bridge.js
/// (0.3.0) answer.
@MainActor
private final class FakeHUD {
    enum Decision { case wait, approve, deny, expire, forget, forbid, approveWithoutToken, approveWithBadToken }

    static let token = "aghud_0123456789abcdef"
    nonisolated static let code = "4821"

    var port: Int? = 3789
    var hello: [String: Any]? = [
        "product": "antigravity-hud", "version": "0.3.0", "bridgeVersion": 1,
        "capabilities": ["read:telemetry", "write:quota"],
    ]
    var decision = Decision.wait
    var requestID = "0a1b2c"
    var code = FakeHUD.code
    var scopes = ["read:telemetry", "write:quota"]
    var knowsToken = true
    var pollsThatFail = 0
    var cacheShift: TimeInterval = 0
    var requests: [URLRequest] = []
    var pairBody: [String: Any]?
    var pushed: [String: Any]?
    var token = FakeHUD.token
    /// Runs with each request that arrived, before its answer.
    var whileAnswering: ((String) async -> Void)?
    /// The answer to the next request with a token, whatever it asks.
    var nextStatus: Int?
    private var nonce: String?

    func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard let url = request.url, url.port == port else { throw URLError(.cannotConnectToHost) }
        await whileAnswering?(url.path)
        if let status = nextStatus, request.value(forHTTPHeaderField: "Authorization") != nil {
            nextStatus = nil
            return reply(url, status, ["error": "late"])
        }
        switch (request.httpMethod ?? "GET", url.path) {
        case ("GET", "/api/bridge/hello"):
            return hello.map { reply(url, 200, $0) } ?? reply(url, 404, ["error": "Not found"])
        case ("POST", "/api/bridge/pair"):
            pairBody = object(request)
            nonce = pairBody?["nonce"] as? String
            return reply(url, 202, ["status": "pending", "requestId": requestID, "code": code, "scopes": scopes])
        case ("GET", "/api/bridge/pair/\(requestID)"):
            let given = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "nonce" }?.value
            guard given != nil, given == nonce else { return reply(url, 403, ["status": "forbidden"]) }
            if pollsThatFail > 0 {
                pollsThatFail -= 1
                throw URLError(.timedOut)
            }
            switch decision {
            case .wait: return reply(url, 200, ["status": "pending"])
            case .deny: return reply(url, 200, ["status": "denied"])
            case .expire: return reply(url, 200, ["status": "expired"])
            case .forget: return reply(url, 404, ["status": "not_found"])
            case .forbid: return reply(url, 403, ["status": "forbidden"])
            case .approve: return approved(url, token)
            case .approveWithoutToken: return approved(url, NSNull())
            case .approveWithBadToken: return approved(url, "aghud_0123\r\nX-Other: 1")
            }
        case ("POST", "/api/bridge/quota"):
            guard isAuthorized(request) else { return reply(url, 401, ["error": "Invalid or revoked token"]) }
            pushed = object(request)
            return reply(url, 200, ["ok": true])
        case ("GET", "/api/bridge/telemetry"):
            guard isAuthorized(request) else { return reply(url, 401, ["error": "Invalid or revoked token"]) }
            return reply(url, 200, [
                "schemaVersion": 2, "source": "antigravity-hud",
                "activeSession": [
                    "contextPct": 42.5, "burnRate": ["avgDeltaPerTurn": 3_100],
                    "cacheExpiresAt": sharedISO8601FractionalString(
                        from: Date(timeIntervalSince1970: 1_797_000_600 + cacheShift)),
                ] as [String: Any],
            ])
        default:
            return reply(url, 404, ["error": "Unknown bridge endpoint"])
        }
    }

    private func approved(_ url: URL, _ token: Any) -> (Data, URLResponse) {
        reply(url, 200, ["status": "approved", "clientId": "cli-pulse-1", "scopes": scopes, "token": token])
    }

    private func isAuthorized(_ request: URLRequest) -> Bool {
        knowsToken && request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)"
    }

    private func object(_ request: URLRequest) -> [String: Any]? {
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func reply(_ url: URL, _ status: Int, _ body: [String: Any]) -> (Data, URLResponse) {
        (try! JSONSerialization.data(withJSONObject: body),
         HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}
#endif
