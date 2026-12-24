#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: Antigravity's limits, read with Antigravity's own command when the
/// user clicks, and at no other time.
///
/// Every answer is invented and every gate is given: Antigravity's tool, the
/// keychain, the home folder and the network are not reached.
final class AntigravityUsageReaderTests: XCTestCase {

    // MARK: - What the tool prints

    private static func answer(_ buckets: String) -> Data {
        Data("""
        {"conversation_id":"invented","status":"completed","num_turns":0,
         "command":{"name":"usage","data":{"groups":[
           {"name":"Gemini","description":"Invented","buckets":[\(buckets)]}]}}}
        """.utf8)
    }

    private static let fourLimits = """
        {"id":"gemini-5h","name":"5h","window":"5h","remaining_fraction":1},
        {"id":"gemini-weekly","name":"Weekly","window":"weekly","remaining_fraction":0.61,
         "reset_time":"2030-01-06T00:00:00Z"},
        {"id":"3p-5h","name":"5h","window":"5h","remaining_fraction":0.25,"reset_time":"2030-01-01T05:00:00.5Z"},
        {"id":"3p-weekly","name":"Weekly","window":"weekly","remaining_fraction":0}
        """

    func testAgysAnswerIsRead() {
        XCTAssertEqual(GeminiCollector.AntigravityQuota(agyUsage: Self.answer(Self.fourLimits))?.buckets, [
            .init(group: .gemini, window: .fiveHour, remainingFraction: 1, resetTime: nil),
            .init(group: .gemini, window: .weekly, remainingFraction: 0.61, resetTime: "2030-01-06T00:00:00Z"),
            .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 0.25,
                  resetTime: "2030-01-01T05:00:00.5Z"),
            .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0, resetTime: nil),
        ])
    }

    func testUnknownBucketsAndMissingFractionsAreLeftOut() {
        let quota = GeminiCollector.AntigravityQuota(agyUsage: Self.answer("""
            {"id":"video-daily","remaining_fraction":0.5},
            {"remaining_fraction":0.5},
            {"id":"gemini-5h"},
            {"id":"gemini-weekly","remaining_fraction":"0.5"},
            {"id":"3p-5h","remaining_fraction":1.7,"reset_time":"soon"},
            {"id":"3p-weekly","remaining_fraction":-1,"reset_time":17}
            """))
        XCTAssertEqual(quota?.buckets, [
            .init(group: .claudeAndGPT, window: .fiveHour, remainingFraction: 1, resetTime: nil),
            .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 0, resetTime: nil),
        ])
    }

    // MARK: - The click

    private let entry = ProviderConfig(kind: .gemini)

    /// A Mac on which a click reads four limits, until the test changes it.
    private final class Mac: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var isSandboxed = false
        var antigravityIsUsed = true
        var hasTheLogin = true
        var dialogUp = false
        var screenLocked: Bool? = false
        var keychainUnlocked = true
        var otherCopyRuns = false
        var tool: String? = "/invented/agy"
        var version: Data? = Data("1.6.2\n".utf8)
        var usage: Data? = AntigravityUsageReaderTests.answer(AntigravityUsageReaderTests.fourLimits)
        /// While the tool says its version.
        var duringVersion: () -> Void = {}
        /// While the tool runs.
        var during: () async -> Void = {}

        private(set) var runs: [[String]] = []
        private(set) var limits: [TimeInterval] = []
        private(set) var stops = 0
        private(set) var locksHeld = 0
        private(set) var told: [(quota: GeminiCollector.AntigravityQuota, at: Date)] = []
        let defaults: UserDefaults
        init() {
            let suite = "AntigravityUsageReaderTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
        }

        private(set) lazy var reader = AntigravityUsageReader(environment: .init(
            now: { self.now }, isSandboxed: { self.isSandboxed }, antigravityIsUsed: { self.antigravityIsUsed },
            hasTheLogin: { !$0.isEmpty && self.hasTheLogin }, isKeychainDialogUp: { self.dialogUp },
            isScreenLocked: { self.screenLocked }, isKeychainUnlocked: { self.keychainUnlocked },
            acquireInstanceLock: {
                if self.otherCopyRuns { return nil }
                self.locksHeld += 1
                return { self.locksHeld -= 1 }
            },
            findTool: { self.tool },
            run: { tool, arguments, limit in
                XCTAssertEqual(tool, self.tool)
                XCTAssertEqual(self.locksHeld, 1)
                self.runs.append(arguments)
                self.limits.append(limit)
                guard arguments == ["usage", "--json"] else {
                    self.duringVersion()
                    return self.version
                }
                await self.during()
                return self.usage
            },
            stop: { self.stops += 1 }, defaults: defaults))

        /// As it is stored, for the next launch too.
        var kept: AntigravityReading? {
            defaults.data(forKey: AntigravityUsageReader.key)
                .flatMap { try? JSONDecoder().decode(AntigravityReading.self, from: $0) }
        }

        func launch() -> AntigravityUsageReader {
            reader.enableInThisProcess { self.told.append(($0, $1)) }
            return reader
        }
    }

    func testAClickReadsTheLimitsAndKeepsThem() async throws {
        let mac = Mac()
        let reader = mac.launch()
        XCTAssertEqual(reader.reading, AntigravityReading(), "nothing was read before the first click")
        let answer = await reader.read(for: [entry])
        XCTAssertEqual(answer, .read)
        XCTAssertEqual(mac.runs, [["--version"], ["usage", "--json"]])
        XCTAssertEqual(mac.limits, [5, 20])
        XCTAssertEqual(mac.locksHeld, 0)
        let kept = try XCTUnwrap(reader.reading)
        XCTAssertEqual(kept.readAt, mac.now)
        XCTAssertEqual(kept.attemptedAt, mac.now)
        XCTAssertFalse(kept.failed)
        XCTAssertEqual(kept.buckets.count, 4)

        // Percentages and dates, and nothing else the tool printed.
        let stored = try XCTUnwrap(mac.defaults.data(forKey: "cli_pulse_antigravity_limits"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["attemptedAt", "readAt", "failed", "buckets"])
        let buckets = try XCTUnwrap(json["buckets"] as? [[String: Any]])
        XCTAssertEqual(buckets.reduce(into: Set()) { $0.formUnion($1.keys) },
                       ["group", "window", "remainingFraction", "resetTime"])
    }

    /// Antigravity HUD dates the limits by when it gets them.
    func testAStoredReadingIsNotGivenToTheHUD() async {
        let mac = Mac()
        let reader = mac.launch()
        _ = await reader.read(for: [entry])
        XCTAssertEqual(mac.told.map(\.at), [mac.now])
        XCTAssertEqual(mac.told.first?.quota.buckets.count, 4)
        _ = await reader.read(for: [entry])
        mac.now += 3600
        mac.usage = nil
        _ = await reader.read(for: [entry])
        _ = reader.reading
        XCTAssertEqual(mac.told.count, 1, "told of limits that are not new")
    }

    /// Each reason alone, and nothing is started or kept for it.
    func testEachGateStartsNothing() async {
        let closed: [(AntigravityReadObstacle, (Mac) -> Void)] = [
            (.notHere, { $0.isSandboxed = true }),
            (.notHere, { $0.antigravityIsUsed = false }),
            (.keychainDialog, { $0.dialogUp = true }),
            (.screenLocked, { $0.screenLocked = true }),
            (.screenLocked, { $0.screenLocked = nil }),
            (.keychainLocked, { $0.keychainUnlocked = false }),
            (.noAccount, { $0.hasTheLogin = false }),
            (.alreadyStarted, { $0.otherCopyRuns = true }),
        ]
        XCTAssertEqual(Set(closed.map(\.0)), Set(AntigravityReadObstacle.allCases), "a gate without a test")
        for (obstacle, close) in closed {
            let mac = Mac()
            let reader = mac.launch()
            close(mac)
            let answer = await reader.read(for: [entry])
            XCTAssertEqual(answer, .notStarted(obstacle))
            XCTAssertEqual(mac.runs, [], "\(obstacle): started")
            XCTAssertEqual(reader.reading, AntigravityReading(), "\(obstacle): counted as an attempt")
        }
        // A process that has not turned it on: the background helper, a QA build.
        let mac = Mac()
        let answer = await mac.reader.read(for: [entry])
        XCTAssertEqual(answer, .notStarted(.notHere))
        XCTAssertNil(mac.reader.reading)
        XCTAssertEqual(mac.runs, [])
    }

    /// Saying its version can take the tool five seconds. A gate that closes in
    /// that time holds the reading back as a closed one does at the click, and
    /// is no failure: what was kept before the click stays.
    func testAGateThatClosesBeforeTheReadingStartsNothing() async {
        let closing: [(AntigravityReadObstacle, (Mac) -> Void)] = [
            (.keychainDialog, { $0.dialogUp = true }),
            (.screenLocked, { $0.screenLocked = true }),
            (.screenLocked, { $0.screenLocked = nil }),
            (.keychainLocked, { $0.keychainUnlocked = false }),
            // The app begins to quit.
            (.notHere, { $0.reader.appWillTerminate() }),
        ]
        for (obstacle, close) in closing {
            // Nothing read before, a good reading, and a failure after one.
            for clicksBefore in 0...2 {
                let mac = Mac()
                let reader = mac.launch()
                for click in 0..<clicksBefore {
                    mac.usage = click == 0 ? Self.answer(Self.fourLimits) : nil
                    _ = await reader.read(for: [entry])
                    mac.now += 3600
                }
                let (kept, runs) = (mac.kept ?? AntigravityReading(), mac.runs.count)
                XCTAssertEqual(kept.failed, clicksBefore == 2, "control")
                mac.usage = Self.answer(Self.fourLimits)
                mac.duringVersion = { close(mac) }
                let answer = await reader.read(for: [entry])
                XCTAssertEqual(answer, .notStarted(obstacle))
                XCTAssertEqual(Array(mac.runs.dropFirst(runs)), [["--version"]], "\(obstacle): the reading was started")
                XCTAssertEqual(mac.kept, kept, "\(obstacle): counted as an attempt")
                XCTAssertEqual(mac.locksHeld, 0)
            }
        }
    }

    /// Which entries have this Mac's login is the collector's own question.
    func testWhoseLoginItIs() throws {
        try isolateSharedCredentialOwner()
        let antigravity = GeminiCollector(environment: .init(ownTokens: { _, _ in nil }, antigravityIsUsed: { true }))
        XCTAssertTrue(antigravity.standsForAntigravity(entry))
        XCTAssertFalse(antigravity.standsForAntigravity(ProviderConfig(kind: .gemini)), "the login is the first one's")
        var disconnected = entry
        disconnected.sharedCredentialFallbackDisabled = true
        XCTAssertFalse(antigravity.standsForAntigravity(disconnected))
        // Gemini switched off is asked about before any of that.
        var off = entry
        off.isEnabled = false
        XCTAssertFalse(AntigravityUsageReader.Environment.live.hasTheLogin([off]))
    }

    func testTenMinutesAreKept() async {
        // A reading, minutes later a click, and whether that starts the tool.
        for (minutes, starts) in [(0.0, false), (9.9, false), (10, true), (600, true), (-1, true)] {
            let mac = Mac()
            let reader = mac.launch()
            _ = await reader.read(for: [entry])
            mac.now += minutes * 60
            let answer = await reader.read(for: [entry])
            XCTAssertEqual(answer, starts ? .read : .stillRecent, "\(minutes) minutes")
            XCTAssertEqual(mac.runs.count, starts ? 4 : 2, "\(minutes) minutes")
        }
        // Not once a limit has reset: the card no longer shows it.
        let mac = Mac()
        let reader = mac.launch()
        let soon = sharedISO8601Formatter.string(from: mac.now.addingTimeInterval(120))
        mac.usage = Self.answer(#"{"id":"gemini-5h","remaining_fraction":0,"reset_time":"\#(soon)"}"#)
        _ = await reader.read(for: [entry])
        mac.now += 119
        let before = await reader.read(for: [entry])
        mac.now += 1
        let after = await reader.read(for: [entry])
        XCTAssertEqual([before, after], [.stillRecent, .read])
    }

    func testAnAnswerWithoutLimitsIsAFailure() async {
        let answers: [Data?] = [
            nil, Data(), Data("not signed in".utf8), Data("[]".utf8), Self.answer(""),
            Data(#"{"command":{"name":"usage"}}"#.utf8),
            Data(#"{"command":{"name":"help","data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":1}]}]}}}"#.utf8),
        ]
        for usage in answers {
            let mac = Mac()
            let reader = mac.launch()
            _ = await reader.read(for: [entry])
            let good = reader.reading
            mac.now += 3600
            mac.usage = usage
            let answer = await reader.read(for: [entry])
            XCTAssertEqual(answer, .failed)
            XCTAssertTrue(reader.lastTryFailed)
            XCTAssertEqual(reader.reading?.attemptedAt, mac.now)
            // What was read before is still what is known.
            XCTAssertEqual(reader.reading?.readAt, good?.readAt)
            XCTAssertEqual(reader.reading?.buckets, good?.buckets)
            // A failure does not hold the next click back.
            mac.usage = Self.answer(Self.fourLimits)
            let next = await reader.read(for: [entry])
            XCTAssertEqual(next, .read)
            XCTAssertFalse(reader.lastTryFailed)
        }
    }

    /// 1.6.1 left an empty conversation behind and could open a terminal.
    func testAnOldAgyIsNotAskedForUsage() async {
        for version in ["1.6.1", "1.5.9", "0.9.0", "agy", ""] {
            let mac = Mac()
            mac.version = Data((version + "\n").utf8)
            let answer = await mac.launch().read(for: [entry])
            XCTAssertEqual(answer, .failed, version)
            XCTAssertEqual(mac.runs, [["--version"]], version)
        }
        for version in ["1.6.2", "1.6.10", "1.10.0", "agy version 2.0.0 (invented)"] {
            XCTAssertTrue(AntigravityUsageReader.isNewEnough(version), version)
        }
        let without = Mac()
        without.tool = nil
        let answer = await without.launch().read(for: [entry])
        XCTAssertEqual(answer, .failed)
        XCTAssertEqual(without.runs, [])
    }

    func testASecondClickStartsNoSecondTool() async {
        let mac = Mac()
        let reader = mac.launch()
        mac.during = {
            let second = await reader.read(for: [self.entry])
            XCTAssertEqual(second, .notStarted(.alreadyStarted))
        }
        let first = await reader.read(for: [entry])
        XCTAssertEqual(first, .read)
        XCTAssertEqual(mac.runs.count, 2)
    }

    /// The start is kept as a failure, so that a crash leaves one. While the
    /// tool runs it is none, and a refresh meanwhile must not say so.
    func testNoFailureIsShownWhileTheToolRuns() async throws {
        try isolateSharedCredentialOwner()
        let mac = Mac()
        let reader = mac.launch()
        let gemini = collector { reader.reading }
        func refreshed() async -> CollectorNotReadyReason? {
            do {
                _ = try await gemini.collect(config: entry)
                return nil
            } catch { return (error as? CollectorNotReadyFailure)?.reason }
        }
        var said: [CollectorNotReadyReason?] = []
        mac.usage = nil
        mac.during = {
            XCTAssertEqual(reader.reading?.failed, false)
            XCTAssertFalse(reader.lastTryFailed)
            XCTAssertEqual(mac.kept?.failed, true, "a crash would leave no failure")
            said.append(await refreshed())
        }
        // The second click comes after a failure that was one.
        for _ in 0..<2 {
            let answer = await reader.read(for: [entry])
            XCTAssertEqual(answer, .failed)
            XCTAssertEqual(reader.reading?.failed, true)
            said.append(await refreshed())
        }
        XCTAssertEqual(said, [.antigravityWaiting, .antigravityFailed, .antigravityWaiting, .antigravityFailed])
    }

    func testQuittingStopsTheToolAndStartsNoOther() async {
        let mac = Mac()
        let reader = mac.launch()
        reader.appWillTerminate()
        XCTAssertEqual(mac.stops, 1)
        let answer = await reader.read(for: [entry])
        XCTAssertEqual(answer, .notStarted(.notHere))
        XCTAssertEqual(mac.runs, [])
    }

    // MARK: - Only a click

    /// The refresh, a launch, the timer and the Test button all come to
    /// `collect`. However often, and whatever was read, it starts nothing.
    func testARefreshNeverStartsTheTool() async throws {
        try isolateSharedCredentialOwner()
        let mac = Mac()
        let reader = mac.launch()
        let gemini = collector { reader.reading }
        for _ in 0..<3 { _ = try? await gemini.collect(config: entry) }
        XCTAssertEqual(mac.runs, [])
        _ = await reader.read(for: [entry])
        for hours in [1, 5, 192] as [Double] {
            mac.now.addTimeInterval(hours * 3600)
            _ = try? await gemini.collect(config: entry)
        }
        // One started on the side has had its time.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mac.runs.count, 2, "only the click's own start")
    }

    /// The one call that starts the tool is the button's, and the one place
    /// that turns it on is the Mac app's launch.
    func testOnlyTheMainAppsButtonMayStartAgy() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String: [String]] = [:]
        var seen = 0
        for root in ["Sources/CLIPulseCore", "../CLI Pulse Bar", "../CLIPulseHelper"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: package.appendingPathComponent(root), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                seen += 1
                for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    for call in ["AntigravityUsageReader.shared.read(", "AntigravityUsageReader.enableForThisApp(",
                                 "AntigravityUsageProcess.run(", "AntigravityLimitsButton.shared", "button.click(for:"]
                    where line.contains(call) {
                        found[call, default: []].append(url.lastPathComponent)
                    }
                }
            }
        }
        XCTAssertGreaterThan(seen, 300, "the sources were not found")
        XCTAssertEqual(found, [
            "AntigravityUsageReader.shared.read(": ["AntigravityLimitsRow.swift"],
            "AntigravityUsageReader.enableForThisApp(": ["CLIPulseBarApp.swift"],
            "AntigravityUsageProcess.run(": ["AntigravityUsageReader.swift"],
            "AntigravityLimitsButton.shared": ["AntigravityLimitsRow.swift"],
            "button.click(for:": ["AntigravityLimitsRow.swift"],
        ])
    }

    /// The helper login item runs the registry's collector, which knows of no
    /// reading even in a process where the button is on.
    func testOnlyTheMainAppsCollectorKnowsTheReading() throws {
        let registry = try XCTUnwrap(CollectorRegistry.collectors.first { $0.kind == .gemini } as? GeminiCollector)
        let main = try XCTUnwrap(
            DataRefreshManager.LocalRefreshRuntime.mainAppCollector(for: entry) as? GeminiCollector)
        XCTAssertNil(main.environment.antigravityReading(), "not turned on: an App Store app, or a QA build")
        AntigravityUsageReader.shared.enableInThisProcess { _, _ in }
        defer { AntigravityUsageReader.shared.appWillTerminate() }
        XCTAssertNotNil(main.environment.antigravityReading())
        XCTAssertNil(registry.environment.antigravityReading())
    }

    func testOfferedOnlyInTheDeveloperIDBuild() {
        defer { AntigravityUsageReader.shared.appWillTerminate() }
        XCTAssertFalse(AntigravityUsageReader.enableForThisApp(allowsLiveCollection: false))
        XCTAssertFalse(AntigravityUsageReader.shared.canRead)
        #if DEVID_BUILD
        XCTAssertEqual(AntigravityUsageReader.isOfferedInThisBuild, !MASSandboxGate.isSandboxed)
        #else
        XCTAssertFalse(AntigravityUsageReader.isOfferedInThisBuild)
        XCTAssertFalse(AntigravityUsageReader.enableForThisApp(allowsLiveCollection: true))
        XCTAssertFalse(AntigravityUsageReader.shared.canRead)
        #endif
    }

    // MARK: - What the refresh makes of a reading

    private func collector(
        login: Data? = nil, _ reading: @escaping @Sendable () -> AntigravityReading?
    ) -> GeminiCollector {
        GeminiCollector(environment: .init(
            ownTokens: { _, _ in nil },
            read: { $0.hasSuffix("/.gemini/oauth_creds.json") ? login : nil },
            antigravityIsUsed: { true },
            antigravityReading: reading,
            load: { request in
                let url = try XCTUnwrap(request.url)
                let body = url.path.hasSuffix("loadCodeAssist")
                    ? #"{"currentTier":{"id":"standard-tier"}}"#
                    : #"{"buckets":[{"modelId":"gemini-3-pro","remainingFraction":0.4}]}"#
                return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }))
    }

    private static func time(_ hours: Double) -> String {
        sharedISO8601Formatter.string(from: Date().addingTimeInterval(hours * 3600))
    }

    /// Read two hours ago: a five-hour limit, a weekly one and a full one.
    private static func reading(fiveHour: Double = 3, weekly: Double = 40, failed: Bool = false) -> AntigravityReading {
        AntigravityReading(
            attemptedAt: Date(), failed: failed, readAt: Date().addingTimeInterval(-7200),
            buckets: [
                .init(group: .gemini, window: .fiveHour, remainingFraction: 0.7, resetTime: time(fiveHour)),
                .init(group: .gemini, window: .weekly, remainingFraction: 0.4, resetTime: time(weekly)),
                .init(group: .claudeAndGPT, window: .weekly, remainingFraction: 1, resetTime: nil),
            ])
    }

    func testAStoredReadingIsShownWithItsDate() async throws {
        try isolateSharedCredentialOwner()
        for failed in [false, true] {
            let reading = Self.reading(failed: failed)
            let shown = try await collector { reading }.collect(config: entry)
            XCTAssertEqual(shown.readAt, reading.readAt)
            XCTAssertEqual(shown.dataKind, .quota)
            XCTAssertEqual(shown.usage.tiers.map(\.name),
                           ["Gemini (5h)", "Gemini (Weekly)", "Claude & GPT (Weekly)"])
            XCTAssertEqual(shown.usage.remaining, 40)
        }
    }

    /// What has reset is gone, as on every device; then the card says how to
    /// read them again.
    func testAStoredReadingEndsWithItsLimits() async throws {
        try isolateSharedCredentialOwner()
        let half = try await collector { Self.reading(fiveHour: -1) }.collect(config: entry)
        XCTAssertEqual(half.usage.tiers.map(\.name), ["Gemini (Weekly)"])

        // "Full" has no date: it ends with its own window, read on its own.
        func full(_ window: GeminiCollector.AntigravityQuota.Window, hoursAgo: Double) -> Bool {
            AntigravityReading(
                readAt: Date().addingTimeInterval(-hoursAgo * 3600),
                buckets: [.init(group: .gemini, window: window, remainingFraction: 1, resetTime: nil)]
            ).result(at: Date()) != nil
        }
        XCTAssertTrue(full(.fiveHour, hoursAgo: 4.9))
        XCTAssertFalse(full(.fiveHour, hoursAgo: 5))
        XCTAssertTrue(full(.weekly, hoursAgo: 167))
        XCTAssertFalse(full(.weekly, hoursAgo: 168))

        let said: [(AntigravityReading?, CollectorNotReadyReason)] = [
            (nil, .antigravityNotShown),
            (AntigravityReading(), .antigravityWaiting),
            (AntigravityReading(attemptedAt: Date(), failed: true), .antigravityFailed),
            (Self.reading(fiveHour: -30, weekly: -1), .antigravityWaiting),
            (Self.reading(fiveHour: -30, weekly: -1, failed: true), .antigravityFailed),
        ]
        for (reading, reason) in said {
            do {
                _ = try await collector { reading }.collect(config: entry)
                XCTFail("\(reason): there is nothing to show")
            } catch let error as CollectorNotReadyFailure {
                XCTAssertEqual(error.reason, reason)
            }
        }
    }

    func testAWorkingGeminiCLILoginStillWins() async throws {
        try isolateSharedCredentialOwner()
        let live = Data(
            #"{"access_token":"invented","refresh_token":"invented","expiry_date":4102444800000}"#.utf8)
        let shown = try await collector(login: live) { Self.reading() }.collect(config: entry)
        XCTAssertEqual(shown.usage.tiers.map(\.name), ["Pro"])
        XCTAssertNil(shown.readAt)
    }

    // MARK: - Around it

    /// Kept, in its group, and beside a sibling, as the App Store app's line is.
    func testTheTwoReasonsBehaveAsTheOneBeforeThem() {
        let tiers = AntigravityLimits.tierNames.map { TierDTO(name: $0, quota: 100, remaining: 40) }
        for reason in [CollectorNotReadyReason.antigravityWaiting, .antigravityFailed] {
            let outcome = CollectorOutcome.notReady(reason)
            XCTAssertTrue(outcome.keepsTheCard)
            XCTAssertLessThanOrEqual(reason.rawValue.count, 24)
            XCTAssertFalse(ProviderCardUsage.warnsOfMissingQuota(supportsQuota: true, collectorOutcome: outcome))
            XCTAssertFalse(ProviderCardUsage.outcomeFits(outcome, tiers: tiers), "above limits it says are not there")
            XCTAssertTrue(ProviderCardUsage.outcomeFits(outcome, tiers: []))
            for (other, wins) in [(CollectorOutcome.producedData, true), (.failed(.network), true),
                                  (.notReady(.sharedCredentialTaken), false)] {
                for runs in [[outcome, other], [other, outcome]] {
                    let shown = CollectorRunner.providerOutcomeMap(runs.map { CollectorRun(kind: .gemini, outcome: $0) })
                    XCTAssertEqual(shown[.gemini], wins ? other : outcome)
                }
            }
        }
        func status(_ outcome: CollectorOutcome, connected: Bool = false) -> ProviderAccountRowStatus {
            .of(.gemini, isConnected: connected, loginIsTaken: false, outcome: outcome)
        }
        XCTAssertEqual(status(.notReady(.antigravityWaiting)), .antigravityWaiting)
        XCTAssertEqual(status(.notReady(.antigravityFailed)), .antigravityFailed)
        XCTAssertEqual(status(.notReady(.antigravityFailed), connected: true), .connected)
    }
}
#endif
