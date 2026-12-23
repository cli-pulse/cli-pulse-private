import XCTest
@testable import CLIPulseCore

final class YieldScoreTests: XCTestCase {

    // MARK: - YieldScoreSummary.costPerCommit

    func testCostPerCommitWithCommits() throws {
        let s = makeSummary(totalCost: 10.0, weighted: 5.0, raw: 5)
        XCTAssertEqual(try XCTUnwrap(s.costPerCommit), 2.0, accuracy: 0.001)
    }

    func testCostPerCommitNilWhenNoCommits() {
        let s = makeSummary(totalCost: 5.0, weighted: 0.0, raw: 0)
        XCTAssertNil(s.costPerCommit)
    }

    /// Commits of a provider whose cost is not known have no price. "$0.00 /
    /// commit" was the lowest one, so the card drew it in green, first.
    func testCommitsWithoutACostHaveNoPrice() {
        XCTAssertNil(makeSummary(totalCost: 0, weighted: 3, raw: 3).costPerCommit)
        let now = fixedNow()
        let summaries = YieldScoreAggregator.summarize(
            rows: [
                row(provider: "Cursor", daysAgo: 1, weighted: 9, raw: 9, ambig: 0, now: now),
                row(provider: "Gemini", daysAgo: 1, weighted: 2, raw: 2, ambig: 0, now: now),
                row(provider: "Claude", daysAgo: 1, weighted: 1, raw: 1, ambig: 0, now: now),
            ],
            costs: [cost(provider: "Claude", daysAgo: 1, 40, now: now)],
            range: .thirtyDays, now: now)
        XCTAssertEqual(summaries.map(\.provider), ["Claude", "Cursor", "Gemini"],
                       "the priced one first, then the others by name")
        XCTAssertEqual(summaries.map(\.costPerCommit), [40, nil, nil])
        XCTAssertEqual(summaries.map(\.rawCommits), [1, 9, 2], "the commits stay")
    }

    func testCostPerCommitWithFractionalWeights() {
        // Co-attributed commits produce fractional weight totals
        let s = makeSummary(totalCost: 6.0, weighted: 1.5, raw: 3)
        XCTAssertEqual(s.costPerCommit ?? 0, 4.0, accuracy: 0.001)
    }

    // MARK: - YieldScoreRange

    func testRangeDays() {
        XCTAssertEqual(YieldScoreRange.sevenDays.days, 7)
        XCTAssertEqual(YieldScoreRange.thirtyDays.days, 30)
        XCTAssertEqual(YieldScoreRange.ninetyDays.days, 90)
    }

    func testRangeAllCasesUnique() {
        let ids = YieldScoreRange.allCases.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    // MARK: - YieldScoreAggregator.summarize

    func testAggregatorEmptyInputProducesEmptyOutput() {
        let result = YieldScoreAggregator.summarize(
            rows: [], costs: [cost(provider: "Claude", daysAgo: 1, 5, now: Date())], range: .thirtyDays)
        XCTAssertTrue(result.isEmpty, "a cost without a rollup row lists no provider")
    }

    func testAggregatorBucketsByProvider() {
        let now = fixedNow()
        let rows = [
            row(provider: "Claude", daysAgo: 1, weighted: 5, raw: 5, ambig: 0, now: now),
            row(provider: "Claude", daysAgo: 2, weighted: 2, raw: 2, ambig: 1, now: now),
            row(provider: "Cursor", daysAgo: 1, weighted: 4, raw: 5, ambig: 0, now: now),
        ]
        let costs = [
            cost(provider: "Claude", daysAgo: 1, 10, now: now),
            cost(provider: "Claude", daysAgo: 2, 4, now: now),
            cost(provider: "Cursor", daysAgo: 1, 8, now: now),
        ]
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: costs, range: .thirtyDays, now: now)
        XCTAssertEqual(summaries.count, 2)
        let claude = summaries.first { $0.provider == "Claude" }
        XCTAssertEqual(claude?.totalCost ?? 0, 14, accuracy: 0.001)
        XCTAssertEqual(claude?.weightedCommits ?? 0, 7, accuracy: 0.001)
        XCTAssertEqual(claude?.rawCommits, 7)
        XCTAssertEqual(claude?.ambiguousCommits, 1)
    }

    func testAggregatorExcludesRowsOutsideRange() {
        let now = fixedNow()
        let rows = [
            row(provider: "Claude", daysAgo: 5, weighted: 5, raw: 5, ambig: 0, now: now),
            row(provider: "Claude", daysAgo: 25, weighted: 999, raw: 999, ambig: 0, now: now),
        ]
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: [], range: .sevenDays, now: now)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.weightedCommits ?? 0, 5, accuracy: 0.001,
                       "Row from 25 days ago must be excluded from a 7-day window")
    }

    /// The dollars are cut to the same window as the commits.
    func testCostsOutsideTheWindowAreLeftOut() {
        let now = fixedNow()
        let rows = [row(provider: "Claude", daysAgo: 1, weighted: 2, raw: 2, ambig: 0, now: now)]
        let costs = [
            cost(provider: "Claude", daysAgo: 0, 1, now: now),
            cost(provider: "Claude", daysAgo: 6, 3, now: now),
            cost(provider: "Claude", daysAgo: 25, 999, now: now),
            cost(provider: "Claude", daysAgo: -2, 999, now: now),
            DailyUsage(date: "not-a-date", provider: "Claude", model: "m",
                       inputTokens: 0, cachedTokens: 0, outputTokens: 0, cost: 999),
        ]
        func total(_ range: YieldScoreRange) -> Double? {
            YieldScoreAggregator.summarize(rows: rows, costs: costs, range: range, now: now).first?.totalCost
        }
        XCTAssertEqual(total(.sevenDays) ?? 0, 4, accuracy: 0.001)
        XCTAssertEqual(total(.thirtyDays) ?? 0, 1_003, accuracy: 0.001, "a longer window takes the older day in")
    }

    /// The rollup's own `total_cost` adds up what each session was given, and
    /// a session found by a process scan was given its running time at a flat
    /// rate. The dollars are the account's daily rows, every model of them.
    func testTheDollarsComeFromTheAccountsDailyRows() throws {
        let rows = try JSONDecoder().decode([YieldScoreRow].self, from: Data("""
        [{"provider":"Claude","day":"2026-04-16","total_cost":777,"weighted_commit_count":4,
          "raw_commit_count":4,"ambiguous_commit_count":0}]
        """.utf8))
        let now = fixedNow()
        let costs = [
            cost(provider: "Claude", daysAgo: 1, 6, model: "a", now: now),
            cost(provider: "Claude", daysAgo: 1, 2, model: "b", now: now),
            cost(provider: "Codex", daysAgo: 1, 50, now: now),
        ]
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: costs, range: .sevenDays, now: now)
        XCTAssertEqual(summaries.map(\.provider), ["Claude"], "a provider without a rollup row is not listed")
        XCTAssertEqual(summaries.first?.totalCost ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(summaries.first?.costPerCommit ?? 0, 2, accuracy: 0.001)
    }

    func testAggregatorIncludesAllRowsForLargestRange() {
        let now = fixedNow()
        let rows = [
            row(provider: "Claude", daysAgo: 1, weighted: 1, raw: 1, ambig: 0, now: now),
            row(provider: "Claude", daysAgo: 89, weighted: 1, raw: 1, ambig: 0, now: now),
        ]
        let costs = [1, 89].map { cost(provider: "Claude", daysAgo: $0, 1, now: now) }
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: costs, range: .ninetyDays, now: now)
        XCTAssertEqual(summaries.first?.weightedCommits ?? 0, 2, accuracy: 0.001)
        XCTAssertEqual(summaries.first?.totalCost ?? 0, 2, accuracy: 0.001)
    }

    func testAggregatorRanksByCostPerCommitAscending() {
        // Cursor: $8 / 4 commits = $2.00 (better)
        // Claude: $10 / 2 commits = $5.00 (worse)
        let now = fixedNow()
        let rows = [
            row(provider: "Cursor", daysAgo: 1, weighted: 4, raw: 4, ambig: 0, now: now),
            row(provider: "Claude", daysAgo: 1, weighted: 2, raw: 2, ambig: 0, now: now),
        ]
        let costs = [
            cost(provider: "Cursor", daysAgo: 1, 8, now: now), cost(provider: "Claude", daysAgo: 1, 10, now: now),
        ]
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: costs, range: .thirtyDays, now: now)
        XCTAssertEqual(summaries.first?.provider, "Cursor")
        XCTAssertEqual(summaries.last?.provider, "Claude")
    }

    func testAggregatorPushesNoCommitProvidersToBottom() {
        let now = fixedNow()
        let rows = [
            row(provider: "Claude", daysAgo: 1, weighted: 5, raw: 5, ambig: 0, now: now),
            row(provider: "Cursor", daysAgo: 1, weighted: 0, raw: 0, ambig: 0, now: now),
        ]
        let costs = [
            cost(provider: "Claude", daysAgo: 1, 5, now: now), cost(provider: "Cursor", daysAgo: 1, 5, now: now),
        ]
        let summaries = YieldScoreAggregator.summarize(rows: rows, costs: costs, range: .thirtyDays, now: now)
        XCTAssertEqual(summaries.first?.provider, "Claude",
                       "Provider with commits should rank ahead of provider with none")
        XCTAssertNil(summaries.last?.costPerCommit)
    }

    // MARK: - YieldScoreRow.dayDate parsing

    func testRowDateParsing() {
        let row = YieldScoreRow(
            provider: "Claude", day: "2026-04-17",
            weighted_commit_count: 1, raw_commit_count: 1,
            ambiguous_commit_count: 0
        )
        XCTAssertNotNil(row.dayDate)
    }

    func testRowDateParsingInvalid() {
        let row = YieldScoreRow(
            provider: "Claude", day: "not-a-date",
            weighted_commit_count: 1, raw_commit_count: 1,
            ambiguous_commit_count: 0
        )
        XCTAssertNil(row.dayDate)
    }

    // MARK: - YieldScoreCardContent.resolve

    /// The Mac App Store build in local mode: not paired, no helper, tracking
    /// off. The prompt would send people to a Settings › Advanced switch this
    /// Mac does not show, for data nothing here could collect.
    func testCardIsHiddenInAppStoreLocalMode() {
        XCTAssertEqual(resolve(paired: false, helper: false), .hidden)
        // Paired without a helper, or a helper without pairing: still no prompt.
        XCTAssertEqual(resolve(paired: true, helper: false), .hidden)
        XCTAssertEqual(resolve(paired: false, helper: true), .hidden)
    }

    /// A paired Mac with a helper is where the switch and the collector both
    /// are, so that is where the prompt appears.
    func testCardPromptsOnAPairedMacWithTheHelper() {
        XCTAssertEqual(resolve(paired: true, helper: true), .turnOnTracking)
        XCTAssertEqual(resolve(paired: true, helper: true, tracking: true), .noAttribution)
        XCTAssertEqual(resolve(paired: true, helper: true, tracking: true, rows: true), .summaries)
    }

    /// Demo mode pairs its sample account (`DemoDataProvider` sets `isPaired`)
    /// and has no yield data: the card is hidden whatever the rest says. Its
    /// Overview is what the Mac App Store screenshots draw.
    func testCardIsHiddenInDemoMode() {
        XCTAssertEqual(resolve(demo: true, paired: true, helper: true), .hidden)
        XCTAssertEqual(resolve(demo: true, paired: true, helper: true, tracking: true, rows: true), .hidden)
        XCTAssertEqual(resolve(demo: true, paired: false, helper: false), .hidden)
    }

    /// Nobody who tracked loses the numbers they have, on a Mac where the
    /// prompt would not appear.
    func testCardKeepsExistingDataWhereThePromptWouldNotShow() {
        XCTAssertEqual(resolve(paired: false, helper: false, tracking: true), .noAttribution)
        XCTAssertEqual(resolve(paired: false, helper: false, tracking: true, rows: true), .summaries)
        XCTAssertEqual(resolve(paired: false, helper: false, rows: true), .summaries)
    }

    #if os(macOS)
    /// The card's own call. Which flag means "paired" and which means "a
    /// helper" used to be chosen in `YieldScoreCard`, where no test runs, so
    /// swapping `isThisMacSyncing` for the account's `isPaired`, or dropping
    /// the installer, passed everything (review of #610).
    @MainActor
    func testCardReadsThisMacsPairingAndTheInstallersHelper() async {
        let suite = "YieldScoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(
            runtimeEnvironment: .current, defaults: defaults, performLaunchSetup: false)
        XCTAssertFalse(state.isDemoMode)
        let auth = AuthState()

        let hello = SessionControlHello(
            protocolVersion: 1, supportedMethods: ["hello"],
            capabilities: SessionControlCapabilities(
                sendInput: true, subscribeEvents: false, approvals: false),
            helperVersion: "1.30.0", implementation: "swift-bundled")
        let installer = makeProbeOnlyHelperInstaller {
            ScriptedHelloClient(reply: hello, delayNanoseconds: 0)
        }
        await installer.refreshIfStale()
        XCTAssertTrue(installer.helperPresent)
        let noHelper = makeProbeOnlyHelperInstaller {
            ScriptedHelloClient(reply: nil, delayNanoseconds: 0)
        }
        await noHelper.refreshIfStale()
        XCTAssertFalse(noHelper.helperPresent)

        func card(_ installer: HelperInstaller) -> YieldScoreCardContent {
            YieldScoreCardContent.resolve(state: state, auth: auth, installer: installer)
        }

        // The account is paired through another device; this Mac is not.
        auth.isPaired = true
        auth.thisMacPairing = .notSetUp
        XCTAssertEqual(card(installer), .hidden)

        // This Mac is paired: the prompt, but only where a helper answered.
        auth.thisMacPairing = .notNeeded
        XCTAssertEqual(card(installer), .turnOnTracking)
        XCTAssertEqual(card(noHelper), .hidden)

        // The account's opt-in and rows come from the app state.
        state.gitTrackingEnabled = true
        XCTAssertEqual(card(noHelper), .noAttribution)

        state.isDemoMode = true
        XCTAssertEqual(card(installer), .hidden)
    }
    #endif

    private func resolve(
        demo: Bool = false, paired: Bool, helper: Bool,
        tracking: Bool = false, rows: Bool = false
    ) -> YieldScoreCardContent {
        YieldScoreCardContent.resolve(
            isDemoMode: demo, thisMacIsPaired: paired, helperPresent: helper,
            trackingEnabled: tracking, hasSummaries: rows
        )
    }

    // MARK: - Helpers

    private func fixedNow() -> Date {
        // Pin to a known UTC midnight so daysAgo arithmetic is stable
        var components = DateComponents()
        components.year = 2026; components.month = 4; components.day = 17
        components.hour = 12; components.minute = 0; components.second = 0
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    private func row(
        provider: String, daysAgo: Int, weighted: Double,
        raw: Int, ambig: Int, now: Date
    ) -> YieldScoreRow {
        YieldScoreRow(
            provider: provider, day: dayKey(daysAgo: daysAgo, now: now),
            weighted_commit_count: weighted,
            raw_commit_count: raw, ambiguous_commit_count: ambig
        )
    }

    /// One of the account's daily usage rows.
    private func cost(
        provider: String, daysAgo: Int, _ cost: Double, model: String = "m", now: Date
    ) -> DailyUsage {
        DailyUsage(date: dayKey(daysAgo: daysAgo, now: now), provider: provider, model: model,
                   inputTokens: 1, cachedTokens: 0, outputTokens: 1, cost: cost)
    }

    private func dayKey(daysAgo: Int, now: Date) -> String {
        let day = Calendar(identifier: .gregorian).date(byAdding: .day, value: -daysAgo, to: now)!
        // The server's `day` column is a Gregorian date. A bare formatter follows
        // the device calendar and wrote 0008-04-… under Japanese numbering.
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: day)
    }

    private func makeSummary(totalCost: Double, weighted: Double, raw: Int) -> YieldScoreSummary {
        YieldScoreSummary(
            provider: "TestProvider", totalCost: totalCost,
            weightedCommits: weighted, rawCommits: raw, ambiguousCommits: 0,
            rangeStart: Date(timeIntervalSince1970: 0),
            rangeEnd: Date(timeIntervalSince1970: 86400)
        )
    }
}
