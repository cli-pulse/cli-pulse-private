import XCTest
@testable import CLIPulseCore

/// v1.56 — the Claude price table, with the rates a model had before.
///
/// Until 1.56 the Mac had no rows for Claude Opus 5.5, Fable 5.1 or Sonnet
/// 5.5, so they borrowed their family's newest row: Opus 5.5 was charged Opus
/// 5's $5 / $25 and $0.50 cache hits (its own are $4 / $20 and $0.20), and
/// Fable 5.1 Fable 5's $1 cache hits (its own are $0.25). Sonnet 5 was charged
/// $3 / $15, a rate it never had, and every cache write was charged at the
/// 5-minute rate although Claude Code writes much of its cache for an hour.
///
/// The rows are Anthropic's, checked against
/// https://platform.claude.com/docs/en/about-claude/pricing on 2026-12-23.
/// Dated rates: Opus 4.6 and Sonnet 4.6 paid the 200K long-context tier until
/// their 1M window went to standard pricing on 2026-03-13, and Sonnet 5.5's
/// cache hits cost $0.20 until 2026-10-07 (release notes).
final class ClaudePricingTableTests: XCTestCase {

    private typealias T = ClaudePricingTable
    private let million = 1_000_000

    private func iso(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    /// USD per million tokens of each kind at standard rates, in the page's
    /// column order: base input, 5-minute cache write, 1-hour cache write,
    /// cache hit, output. Measured on 100K-token requests, under every 200K
    /// tier and the last size at Haiku 5.5's lower price.
    private func perMillion(_ rates: T.Rates) -> [Double] {
        let n = 100_000
        return [
            T.requestCostUSD(rates: rates, inputTokens: n, cacheReadTokens: 0, cacheWriteTokens: 0, outputTokens: 0),
            T.requestCostUSD(rates: rates, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: n, outputTokens: 0),
            T.requestCostUSD(rates: rates, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: n,
                             cacheWrite1hTokens: n, outputTokens: 0),
            T.requestCostUSD(rates: rates, inputTokens: 0, cacheReadTokens: n, cacheWriteTokens: 0, outputTokens: 0),
            T.requestCostUSD(rates: rates, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, outputTokens: n),
        ].map { $0 * 10 }
    }

    // MARK: - Today's rates

    /// The "Model pricing" table on Anthropic's page, 2026-12-23, row by row.
    /// Every row of `current` has to be listed here, so a row added to the
    /// table without being read against the page fails.
    func test_publishedRatesPerMillionTokens() {
        let fable52 = [8, 10, 16, 0.2, 40]
        let fable51 = [10, 12.5, 20, 0.25, 50]
        let fable5 = [10, 12.5, 20, 1, 50]
        let opus55 = [4, 5, 8, 0.2, 20]
        let opus4 = [5, 6.25, 10, 0.5, 25]
        let opus41 = [15, 18.75, 30, 1.5, 75]
        let sonnet55 = [2, 2.5, 4, 0.1, 10]
        let sonnet5 = [2, 2.5, 4, 0.2, 10]
        let sonnet4 = [3, 3.75, 6, 0.3, 15]
        let haiku45 = [1, 1.25, 2, 0.1, 5]
        let expected: [String: [Double]] = [
            "claude-fable-5-2": fable52,
            "claude-mythos-5-2": fable52,
            "claude-fable-5-1": fable51,
            "claude-mythos-5-1": fable51,
            "claude-fable-5": fable5,
            "claude-mythos-5": fable5,
            "claude-opus-5-6": opus55,
            "claude-opus-5-5": opus55,
            "claude-opus-5": opus4,
            "claude-opus-4-8": opus4,
            "claude-opus-4-7": opus4,
            "claude-opus-4-6": opus4,
            "claude-opus-4-6-20260205": opus4,
            "claude-opus-4-5": opus4,
            "claude-opus-4-5-20251101": opus4,
            "claude-opus-4-1": opus41,
            "claude-opus-4-20250514": opus41,
            "claude-sonnet-5-6": sonnet55,
            "claude-sonnet-5-5": sonnet55,
            "claude-sonnet-5": sonnet5,
            "claude-sonnet-4-6": sonnet4,
            "claude-sonnet-4-5": sonnet4,
            "claude-sonnet-4-5-20250929": sonnet4,
            "claude-sonnet-4-20250514": sonnet4,
            "claude-haiku-5-5": [0.1, 0.125, 0.2, 0.01, 0.5],
            "claude-haiku-4-5": haiku45,
            "claude-haiku-4-5-20251001": haiku45,
        ]
        XCTAssertEqual(Set(T.current.keys), Set(expected.keys))
        for (model, prices) in expected {
            guard let rates = T.current[model] else { continue }
            let actual = perMillion(rates)
            for (index, column) in ["input", "5m write", "1h write", "cache hit", "output"].enumerated() {
                XCTAssertEqual(actual[index], prices[index], accuracy: 1e-9, "\(model) \(column)")
            }
        }
    }

    /// The page's caching multipliers: a 5-minute write is 1.25x input, a
    /// 1-hour write 2x, a cache hit 0.1x — except 0.05x on Opus 5.6 and 5.5
    /// and Sonnet 5.6 and 5.5, and 0.025x on Fable and Mythos 5.2 and 5.1.
    /// Cache hits are most of a Claude Code day's tokens, which is why the
    /// exceptions matter.
    func test_cacheRatesFollowThePagesMultipliers() {
        let hitMultiplier: [String: Double] = [
            "claude-opus-5-6": 0.05, "claude-opus-5-5": 0.05, "claude-sonnet-5-6": 0.05, "claude-sonnet-5-5": 0.05,
            "claude-fable-5-2": 0.025, "claude-mythos-5-2": 0.025, "claude-fable-5-1": 0.025, "claude-mythos-5-1": 0.025,
        ]
        for (model, rates) in T.current {
            let tiers: [(String, T.TokenRates?)] = [("standard", rates.standard), ("long context", rates.longContext)]
            for (tier, prices) in tiers {
                guard let prices else { continue }
                XCTAssertEqual(prices.cacheWrite5m, prices.input * 1.25, accuracy: 1e-15, "\(model) \(tier) 5m write")
                XCTAssertEqual(prices.cacheWrite1h, prices.input * 2, accuracy: 1e-15, "\(model) \(tier) 1h write")
                XCTAssertEqual(prices.cacheRead, prices.input * (hitMultiplier[model] ?? 0.1), accuracy: 1e-15,
                               "\(model) \(tier) cache hit")
            }
        }
    }

    /// "Claude 4.6 and later models (except Claude Haiku 5.5) ... include the
    /// full 1M token context window at standard pricing." Only Sonnet 4 and
    /// 4.5, whose 1M beta was retired on 2026-04-30, and Haiku 5.5 have a tier
    /// today: 2x input and 1.5x output above 200K, and 5x both above 100K.
    func test_onlySonnet4And45AndHaiku55HaveALongContextTierToday() {
        let tiers: [String: (threshold: Int, input: Double, output: Double)] = [
            "claude-sonnet-4-5": (200_000, 2, 1.5),
            "claude-sonnet-4-5-20250929": (200_000, 2, 1.5),
            "claude-sonnet-4-20250514": (200_000, 2, 1.5),
            "claude-haiku-5-5": (100_000, 5, 5),
        ]
        XCTAssertEqual(Set(T.current.filter { $0.value.longContextThreshold != nil }.keys), Set(tiers.keys))
        for (key, tier) in tiers {
            guard let rates = T.current[key] else { continue }
            XCTAssertEqual(rates.longContextThreshold, tier.threshold, key)
            XCTAssertEqual(rates.longContext?.input ?? 0, rates.standard.input * tier.input, accuracy: 1e-15, key)
            XCTAssertEqual(rates.longContext?.output ?? 0, rates.standard.output * tier.output, accuracy: 1e-15, key)
        }
    }

    /// Haiku 5.5: a prompt of 100,000 tokens is still at the lower price, and
    /// one more token moves the whole request, output included. The prompt
    /// counts cache reads and writes; output does not count toward it.
    func test_haiku55PaysTheHigherPriceOver100KPromptTokens() throws {
        let haiku = try XCTUnwrap(T.current["claude-haiku-5-5"])
        func cost(_ input: Int, read: Int = 0, write: Int = 0, output: Int) -> Double {
            T.requestCostUSD(rates: haiku, inputTokens: input, cacheReadTokens: read, cacheWriteTokens: write, outputTokens: output)
        }
        XCTAssertEqual(cost(100_000, output: 1_000), 100_000 * 1e-7 + 1_000 * 5e-7, accuracy: 1e-12)
        XCTAssertEqual(cost(100_001, output: 1_000), 100_001 * 5e-7 + 1_000 * 2.5e-6, accuracy: 1e-12)
        XCTAssertEqual(cost(1, read: 60_000, write: 39_999, output: 0),
                       1 * 1e-7 + 60_000 * 1e-8 + 39_999 * 1.25e-7, accuracy: 1e-12)
        XCTAssertEqual(cost(1, read: 60_000, write: 40_000, output: 0),
                       1 * 5e-7 + 60_000 * 5e-8 + 40_000 * 6.25e-7, accuracy: 1e-12)
        XCTAssertEqual(cost(1, output: 200_000), 1 * 1e-7 + 200_000 * 5e-7, accuracy: 1e-12)
    }

    // MARK: - Rates a model had before

    func test_theLongContextDateIsTheOneAnthropicPublished() {
        XCTAssertEqual(T.longContextAtStandardPricing, iso("2026-03-13T00:00:00Z"))
    }

    /// A 300K-token Sonnet 4.6 request paid $6 per 1M until 2026-03-13 and
    /// $3 from then on; Opus 4.6 $10 and $5.
    func test_the46ModelsPayTheTierUntilTheSecondItEnded() throws {
        let before = T.longContextAtStandardPricing.addingTimeInterval(-1)
        let from = T.longContextAtStandardPricing
        for (model, standard, long) in [("claude-sonnet-4-6", 3.0, 6.0), ("claude-opus-4-6", 5.0, 10.0),
                                        ("claude-opus-4-6-20260205", 5.0, 10.0)] {
            func cost(at date: Date) throws -> Double {
                let rates = try XCTUnwrap(T.rates(forKey: model, at: date), model)
                return T.requestCostUSD(rates: rates, inputTokens: 300_000, cacheReadTokens: 0,
                                        cacheWriteTokens: 0, outputTokens: 0)
            }
            XCTAssertEqual(try cost(at: before), 0.3 * long, accuracy: 1e-9, "\(model) before 03-13")
            XCTAssertEqual(try cost(at: from), 0.3 * standard, accuracy: 1e-9, "\(model) from 03-13")
        }
    }

    /// 1M Sonnet 5.5 cache hits cost $0.20 until 2026-10-07 and $0.10 from
    /// then on; the other rates did not change.
    func test_sonnet55CacheReadsCostHalfFromOctober7() throws {
        XCTAssertEqual(T.sonnet55CacheReadCut, iso("2026-10-07T00:00:00Z"))
        let before = try XCTUnwrap(T.rates(forKey: "claude-sonnet-5-5", at: T.sonnet55CacheReadCut.addingTimeInterval(-1)))
        let from = try XCTUnwrap(T.rates(forKey: "claude-sonnet-5-5", at: T.sonnet55CacheReadCut))
        for (rates, hit) in [(before, 0.2), (from, 0.1)] {
            for (actual, expected) in zip(perMillion(rates), [2, 2.5, 4, hit, 10]) {
                XCTAssertEqual(actual, expected, accuracy: 1e-9)
            }
        }
    }

    // MARK: - Fast mode

    /// Each multiple against the Fast price Anthropic listed for the model:
    /// the pricing page's "Fast mode pricing" on 2026-12-23 for the first five,
    /// archived pages for the models it no longer lists (see
    /// `ClaudePricingTable.fastMultipliers`).
    func test_fastMultipliersMatchThePublishedPrices() throws {
        let published: [String: (input: Double, output: Double)] = [
            "claude-fable-5-2": (16, 80), "claude-mythos-5-2": (16, 80),
            "claude-opus-5-6": (8, 40), "claude-opus-5-5": (8, 40), "claude-opus-5": (10, 50),
            "claude-opus-4-8": (10, 50), "claude-opus-4-7": (30, 150),
            "claude-opus-4-6": (30, 150), "claude-opus-4-6-20260205": (30, 150),
        ]
        XCTAssertEqual(Set(T.fastMultipliers.keys), Set(published.keys))
        for (model, fast) in published {
            let rates = try XCTUnwrap(T.current[model], "\(model) has a standard row to multiply").standard
            let multiplier = T.fastMultipliers[model] ?? 1
            XCTAssertEqual(rates.input * multiplier * 1e6, fast.input, accuracy: 1e-9, "\(model) input")
            XCTAssertEqual(rates.output * multiplier * 1e6, fast.output, accuracy: 1e-9, "\(model) output")
        }
        // Above 200K, while Opus 4.6 had a long-context tier: $60 / $225.
        let february = try XCTUnwrap(T.rates(forKey: "claude-opus-4-6", at: iso("2026-02-20T00:00:00Z"))?.longContext)
        let opus46 = try XCTUnwrap(T.fastMultipliers["claude-opus-4-6"])
        XCTAssertEqual(february.input * opus46 * 1e6, 60, accuracy: 1e-9)
        XCTAssertEqual(february.output * opus46 * 1e6, 225, accuracy: 1e-9)
    }

    func test_noDateMeansTodaysRate() {
        XCTAssertEqual(T.rates(forKey: "claude-sonnet-4-6", at: nil), T.current["claude-sonnet-4-6"])
        XCTAssertEqual(T.rates(forKey: "claude-opus-5-5", at: iso("2020-01-01T00:00:00Z")),
                       T.current["claude-opus-5-5"], "a model with no history is charged today's rate at any date")
    }

    /// A model with earlier rates and no row today would never be resolved to
    /// that key, so its history would never be read.
    func test_everyModelWithEarlierRatesHasARowToday() {
        for model in T.superseded.keys {
            XCTAssertNotNil(T.current[model], "\(model) has earlier rates and no row today")
        }
    }

    func test_eachModelsEarlierRatesRunOldestFirst() {
        for (model, history) in T.superseded {
            let ends = history.map(\.until)
            XCTAssertEqual(ends, ends.sorted(), model)
        }
    }

    // MARK: - Cost

    /// 1M tokens written to the 1-hour cache on Opus 5.5 cost $8; to the
    /// 5-minute cache, $5. The split is clamped to the writes it is part of.
    func test_oneHourCacheWritesCostTwiceInput() throws {
        let rates = try XCTUnwrap(T.current["claude-opus-5-5"])
        func writes(_ total: Int, oneHour: Int) -> Double {
            T.requestCostUSD(rates: rates, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: total,
                             cacheWrite1hTokens: oneHour, outputTokens: 0)
        }
        XCTAssertEqual(writes(million, oneHour: 0), 5, accuracy: 1e-9)
        XCTAssertEqual(writes(million, oneHour: million), 8, accuracy: 1e-9)
        XCTAssertEqual(writes(million, oneHour: million / 2), 6.5, accuracy: 1e-9)
        XCTAssertEqual(writes(million, oneHour: 2 * million), 8, accuracy: 1e-9, "never more 1-hour writes than writes")
        XCTAssertEqual(writes(million, oneHour: -5), 5, accuracy: 1e-9)
    }

    /// A sum of responses never takes the long-context tier: 300K tokens of
    /// Sonnet 4.5 as a day's sum cost $0.90, as one request $1.80.
    func test_aSumNeverTakesTheLongContextTier() throws {
        let rates = try XCTUnwrap(T.current["claude-sonnet-4-5"])
        XCTAssertEqual(T.aggregateCostUSD(rates: rates, inputTokens: 300_000, cacheReadTokens: 0,
                                          cacheWriteTokens: 0, outputTokens: 0), 0.9, accuracy: 1e-9)
        XCTAssertEqual(T.requestCostUSD(rates: rates, inputTokens: 300_000, cacheReadTokens: 0,
                                        cacheWriteTokens: 0, outputTokens: 0), 1.8, accuracy: 1e-9)
    }

    #if os(macOS)

    private typealias P = CostUsageScanner.Pricing

    // MARK: - Which row a model is charged

    /// The newer models are charged their own rows, not a borrowed one, in
    /// every spelling Claude Code or a cloud provider uses.
    func test_theNewModelsAreChargedTheirOwnRows() {
        let exact: [(name: String, key: String)] = [
            ("claude-opus-5-5", "claude-opus-5-5"),
            ("anthropic.claude-opus-5-5", "claude-opus-5-5"),
            ("claude-opus-5-5-20260922", "claude-opus-5-5"),
            ("claude-fable-5-1", "claude-fable-5-1"),
            ("claude-mythos-5-1", "claude-mythos-5-1"),
            ("claude-sonnet-5-5", "claude-sonnet-5-5"),
            ("us.anthropic.claude-sonnet-5-5-v1:0", "claude-sonnet-5-5"),
            ("claude-fable-5-2", "claude-fable-5-2"),
            ("claude-mythos-5-2", "claude-mythos-5-2"),
            ("claude-opus-5-6", "claude-opus-5-6"),
            ("claude-opus-5-6-20261221", "claude-opus-5-6"),
            ("claude-sonnet-5-6", "claude-sonnet-5-6"),
            ("anthropic.claude-haiku-5-5", "claude-haiku-5-5"),
        ]
        for (name, key) in exact {
            XCTAssertEqual(P.claudePriceResolution(name), P.PriceResolution(key: key, isApproximate: false), name)
        }
    }

    // MARK: - End to end

    private var tmpRoot: URL?

    override func tearDown() {
        if let tmpRoot { try? FileManager.default.removeItem(at: tmpRoot) }
        super.tearDown()
    }

    private func makeProjects() throws -> (projects: URL, project: URL, cache: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-pricing-\(UUID().uuidString)", isDirectory: true)
        tmpRoot = root
        let projects = root.appendingPathComponent("projects", isDirectory: true)
        let project = projects.appendingPathComponent("-Users-stub-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions", isDirectory: true),
                                                withIntermediateDirectories: true)
        return (projects, project, root.appendingPathComponent("cache", isDirectory: true))
    }

    /// One assistant line, shaped like Claude Code's. `oneHour` nil leaves out
    /// the `cache_creation` split, as older logs do, and `speed` nil the speed.
    private func line(_ id: String, model: String, at: Date, input: Int, cacheRead: Int,
                      cacheCreate: Int, oneHour: Int?, output: Int, speed: String? = nil) -> String {
        let ts = ISO8601DateFormatter().string(from: at)
        let split = oneHour.map {
            #","cache_creation":{"ephemeral_5m_input_tokens":\#(cacheCreate - $0),"ephemeral_1h_input_tokens":\#($0)}"#
        } ?? ""
        let ran = speed.map { #","speed":"\#($0)""# } ?? ""
        return #"{"type":"assistant","timestamp":"\#(ts)","requestId":"req-\#(id)","message":{"id":"msg-\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cacheRead),"cache_creation_input_tokens":\#(cacheCreate)\#(split),"output_tokens":\#(output)\#(ran)}}}"#
    }

    /// Scans `projects` with a window reaching back past February 2026: a
    /// full read, or with `force` false an incremental read of logs that grew
    /// since the last scan.
    private func scan(_ projects: URL, cache: URL, force: Bool = true) -> [CostUsageScanResult.DailyEntry] {
        let days = Int(Date().timeIntervalSince(iso("2026-02-01T00:00:00Z")) / 86_400) + 3
        var options = CostUsageScanner.Options(
            codexSessionsRoot: cache.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true),
            claudeProjectsRoots: [projects], cacheRoot: cache, daysToScan: max(days, 30)
        )
        options.forceRescan = force
        options.refreshMinIntervalSeconds = 0
        return CostUsageScanner.scan(options: options).entries
            .filter { $0.provider == "Claude" && $0.model != CostUsageScanner.claudeMsgBucketModel }
            .sorted { $0.date < $1.date }
    }

    /// One Opus 5.5 response: 1,000 input, 1M cache hits, 100K cache writes
    /// (60K of them for an hour), 10K output. At Opus 5.5's rates:
    /// 1,000 × $4 + 1M × $0.20 + 40K × $5 + 60K × $8 + 10K × $20 per 1M =
    /// $1.084. At the Opus 5 rates it used to borrow, with every write at the
    /// 5-minute rate, $1.38. A second, older log without the split is charged
    /// its writes at the 5-minute rate.
    func test_aScannedOpus55ResponseIsChargedItsOwnRates() throws {
        let (projects, project, cache) = try makeProjects()
        let now = Date().addingTimeInterval(-3_600)
        try (line("split", model: "claude-opus-5-5", at: now, input: 1_000, cacheRead: million,
                  cacheCreate: 100_000, oneHour: 60_000, output: 10_000) + "\n")
            .write(to: project.appendingPathComponent("split.jsonl"), atomically: true, encoding: .utf8)
        try (line("nosplit", model: "claude-sonnet-5-5", at: now, input: 0, cacheRead: 0,
                  cacheCreate: million, oneHour: nil, output: 0) + "\n")
            .write(to: project.appendingPathComponent("nosplit.jsonl"), atomically: true, encoding: .utf8)

        let entries = scan(projects, cache: cache)
        let opus = try XCTUnwrap(entries.first { $0.model == "claude-opus-5-5" })
        XCTAssertEqual(opus.costUSD ?? -1, 1.084, accuracy: 1e-9)
        XCTAssertFalse(opus.priceIsApproximate, "Opus 5.5 has its own row")
        let sonnet = try XCTUnwrap(entries.first { $0.model == "claude-sonnet-5-5" })
        XCTAssertEqual(sonnet.costUSD ?? -1, 2.5, accuracy: 1e-9, "1M 5-minute writes at $2.50")
        XCTAssertFalse(sonnet.priceIsApproximate)
    }

    /// Two Sonnet 4.6 requests of 301K prompt tokens (1K input, 300K cache
    /// hits), two days either side of 2026-03-13. The earlier one pays the
    /// long-context rates on every token ($0.186), the later one standard
    /// rates ($0.093).
    func test_aScannedSonnet46RequestPaysTheTierOnlyBeforeMarch13() throws {
        let (projects, project, cache) = try makeProjects()
        let twoDays: TimeInterval = 2 * 86_400
        let lines = [
            line("before", model: "claude-sonnet-4-6", at: T.longContextAtStandardPricing - twoDays,
                 input: 1_000, cacheRead: 300_000, cacheCreate: 0, oneHour: 0, output: 0),
            line("after", model: "claude-sonnet-4-6", at: T.longContextAtStandardPricing + twoDays,
                 input: 1_000, cacheRead: 300_000, cacheCreate: 0, oneHour: 0, output: 0),
        ]
        try (lines.joined(separator: "\n") + "\n")
            .write(to: project.appendingPathComponent("sonnet46.jsonl"), atomically: true, encoding: .utf8)

        let costs = scan(projects, cache: cache).filter { $0.model == "claude-sonnet-4-6" }.map { $0.costUSD ?? -1 }
        XCTAssertEqual(costs.count, 2)
        guard costs.count == 2 else { return }
        XCTAssertEqual(costs[0], 0.186, accuracy: 1e-9, "before 03-13: 1K × $6 + 300K × $0.60 per 1M")
        XCTAssertEqual(costs[1], 0.093, accuracy: 1e-9, "from 03-13: 1K × $3 + 300K × $0.30 per 1M")
    }

    /// The Opus 5.5 response above as Claude Code writes it: three lines with
    /// the same ids and rising output, only the last carrying the
    /// `cache_creation` split (60K of the 100K writes for an hour).
    private func opus55Lines(_ id: String, at start: Date) -> [String] {
        let steps: [(output: Int, oneHour: Int?)] = [(1, nil), (4_000, nil), (10_000, 60_000)]
        return steps.enumerated().map { index, step in
            line(id, model: "claude-opus-5-5", at: start.addingTimeInterval(Double(index)), input: 1_000,
                 cacheRead: million, cacheCreate: 100_000, oneHour: step.oneHour, output: step.output)
        }
    }

    /// Claude Code writes a response over several lines with the same message
    /// and request ids, each repeating the usage so far, and the last line
    /// counts. So nearly every real response is priced from a line that
    /// replaced an earlier one, and that line's 1-hour writes and time are
    /// the ones charged.
    ///
    /// The Opus 5.5 response above over three lines, only the last carrying
    /// the `cache_creation` split, still costs $1.084 (with the first line's
    /// pricing, every write at the 5-minute rate, $0.904). A two-line Sonnet
    /// 4.6 response with a 301K prompt, two days before 2026-03-13, pays the
    /// long-context rates: 1K × $6 + 300K × $0.60 + 2K × $22.50 per 1M =
    /// $0.231 (at today's rates $0.123).
    func test_aResponseWrittenOverSeveralLinesIsPricedFromItsLastLine() throws {
        let (projects, project, cache) = try makeProjects()
        try (opus55Lines("multi", at: Date().addingTimeInterval(-3_600)).joined(separator: "\n") + "\n")
            .write(to: project.appendingPathComponent("opus.jsonl"), atomically: true, encoding: .utf8)
        let before = T.longContextAtStandardPricing - 2 * 86_400
        let sonnet = [1, 2_000].map {
            line("multi46", model: "claude-sonnet-4-6", at: before, input: 1_000, cacheRead: 300_000,
                 cacheCreate: 0, oneHour: 0, output: $0)
        }
        try (sonnet.joined(separator: "\n") + "\n")
            .write(to: project.appendingPathComponent("sonnet46.jsonl"), atomically: true, encoding: .utf8)

        let entries = scan(projects, cache: cache)
        func total(_ model: String) -> Double {
            entries.filter { $0.model == model }.reduce(0) { $0 + ($1.costUSD ?? 0) }
        }
        XCTAssertEqual(entries.filter { $0.model == "claude-opus-5-5" }.reduce(0) { $0 + $1.outputTokens }, 10_000,
                       "the response counts once, from its last line")
        XCTAssertEqual(total("claude-opus-5-5"), 1.084, accuracy: 1e-9, "the last line's 1-hour writes")
        XCTAssertEqual(total("claude-sonnet-4-6"), 0.231, accuracy: 1e-9, "the last line's time, before 03-13")
    }

    /// The same when the last lines arrive in a later read: the response is
    /// then one of the log's open rows, priced from its first line ($0.704,
    /// every write at the 5-minute rate), and the line that replaces it is
    /// priced again from its own split ($1.084).
    func test_aResponseWhoseLastLinesArriveInALaterReadIsRepricedFromThem() throws {
        let (projects, project, cache) = try makeProjects()
        let lines = opus55Lines("later", at: Date().addingTimeInterval(-3_600))
        let log = project.appendingPathComponent("later.jsonl")
        func cost(_ entries: [CostUsageScanResult.DailyEntry]) -> Double {
            entries.filter { $0.model == "claude-opus-5-5" }.reduce(0) { $0 + ($1.costUSD ?? 0) }
        }

        try (lines[0] + "\n").write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(cost(scan(projects, cache: cache)), 0.70402, accuracy: 1e-9,
                       "the first line alone: 1K × $4 + 1M × $0.20 + 100K × $5 + 1 × $20 per 1M")
        let openRows = CostUsageCacheIO.load(provider: "claude", cacheRoot: cache).files.values.compactMap { $0.claude?.openRows }
        XCTAssertEqual(openRows.map(\.count), [1], "the first read must leave the response open, or the second is a full read")

        try (lines.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(cost(scan(projects, cache: cache, force: false)), 1.084, accuracy: 1e-9)
    }

    /// A response that ran in Fast mode costs the Fast multiple of all its
    /// tokens: the Opus 5.5 response of $1.084 above costs $2.168. "standard"
    /// and a log without the field are 1x. The line that counts, the last one,
    /// says which. A model at a borrowed rate takes no multiple: nothing says
    /// what its Fast price is.
    func test_aScannedFastResponseIsChargedTheFastRate() throws {
        let (projects, project, cache) = try makeProjects()
        let at = Date().addingTimeInterval(-3_600)
        func response(_ id: String, _ model: String, output: Int = 10_000, speed: String?) -> String {
            line(id, model: model, at: at, input: 1_000, cacheRead: million, cacheCreate: 100_000,
                 oneHour: 60_000, output: output, speed: speed)
        }
        let lines = [
            response("fast", "claude-opus-5-5", speed: "fast"),
            response("standard", "claude-opus-5-6", speed: "standard"),
            response("older-log", "claude-opus-5", speed: nil),
            response("three-lines", "claude-fable-5-2", output: 1, speed: nil),
            response("three-lines", "claude-fable-5-2", output: 4_000, speed: "standard"),
            response("three-lines", "claude-fable-5-2", speed: "fast"),
            response("borrowed", "claude-opus-6", speed: "fast"),
        ]
        try (lines.joined(separator: "\n") + "\n")
            .write(to: project.appendingPathComponent("fast.jsonl"), atomically: true, encoding: .utf8)

        let entries = scan(projects, cache: cache)
        func cost(_ model: String) throws -> Double {
            try XCTUnwrap(entries.first { $0.model == model }?.costUSD, model)
        }
        XCTAssertEqual(try cost("claude-opus-5-5"), 2.168, accuracy: 1e-9, "Fast: 2x")
        XCTAssertEqual(try cost("claude-opus-5-6"), 1.084, accuracy: 1e-9, "standard")
        XCTAssertEqual(try cost("claude-opus-5"), 1.605, accuracy: 1e-9,
                       "no speed: 1K × $5 + 1M × $0.50 + 40K × $6.25 + 60K × $10 + 10K × $25 per 1M")
        XCTAssertEqual(try cost("claude-fable-5-2"), 3.936, accuracy: 1e-9,
                       "the last line's speed: 2 × (1K × $8 + 1M × $0.20 + 40K × $10 + 60K × $16 + 10K × $40) per 1M")
        XCTAssertEqual(try cost("claude-opus-6"), 1.084, accuracy: 1e-9, "a borrowed rate, Opus 5.6's, at 1x")
        XCTAssertEqual(entries.filter(\.priceIsApproximate).map(\.model), ["claude-opus-6"])
    }

    /// The Opus 5.5 response of $1.084 above, first in a log and followed by
    /// enough others that it is no longer one of the log's open rows.
    private func opus55ThenOthers(at: Date, othersOutput: Int = 10_000) -> [String] {
        [opus55Response(at: at)] + (0...CostUsageScanner.claudeOpenRowLimit).map {
            line("other-\($0)", model: "claude-sonnet-5-5", at: at, input: 0, cacheRead: 0,
                 cacheCreate: 0, oneHour: 0, output: othersOutput)
        }
    }

    private func opus55Response(at: Date, oneHour: Int = 60_000, speed: String? = nil) -> String {
        line("first", model: "claude-opus-5-5", at: at, input: 1_000, cacheRead: million,
             cacheCreate: 100_000, oneHour: oneHour, output: 10_000, speed: speed)
    }

    private func assertOnlyTheOthersAreOpen(_ cache: URL) {
        let openRows = CostUsageCacheIO.load(provider: "claude", cacheRoot: cache).files.values.compactMap { $0.claude?.openRows }
        XCTAssertEqual(openRows.map { $0.map(\.model) },
                       [Array(repeating: "claude-sonnet-5-5", count: CostUsageScanner.claudeOpenRowLimit)],
                       "the first response must no longer be open, or this checks the simple case")
    }

    /// The last line of a response that is no longer open has the same tokens
    /// as the line counted, and only what they cost differs: it says the
    /// response ran in Fast mode, or splits the cache writes differently. The
    /// later read gives what a read of the whole log gives.
    func test_aLastLineThatChangesOnlyTheCostReachesAResponseNoLongerOpen() throws {
        let at = Date().addingTimeInterval(-3_600)
        let lastLines = [
            ("Fast mode", opus55Response(at: at, speed: "fast"), 2.168),
            ("every write at the 5-minute rate", opus55Response(at: at, oneHour: 0), 0.904),
        ]
        for (name, lastLine, expected) in lastLines {
            let (projects, project, cache) = try makeProjects()
            defer { try? FileManager.default.removeItem(at: projects.deletingLastPathComponent()) }
            let log = project.appendingPathComponent("log.jsonl")
            func cost(_ entries: [CostUsageScanResult.DailyEntry]) -> Double {
                entries.filter { $0.model == "claude-opus-5-5" }.reduce(0) { $0 + ($1.costUSD ?? 0) }
            }

            let lines = opus55ThenOthers(at: at)
            try (lines.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
            XCTAssertEqual(cost(scan(projects, cache: cache)), 1.084, accuracy: 1e-9, name)
            assertOnlyTheOthersAreOpen(cache)

            try ((lines + [lastLine]).joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
            XCTAssertEqual(cost(scan(projects, cache: cache, force: false)), expected, accuracy: 1e-9, "\(name), a later read")
            XCTAssertEqual(cost(scan(projects, cache: cache)), expected, accuracy: 1e-9, "\(name), the whole log")
        }
    }

    /// The same with a last line that says "standard", which is what no speed
    /// means: it is the same line again, and the log is not read again from
    /// its start for it. The other responses are changed in place after the
    /// first read, so a read from the start would show.
    func test_aStandardSpeedIsTheSameAsNoneForAResponseNoLongerOpen() throws {
        let (projects, project, cache) = try makeProjects()
        let at = Date().addingTimeInterval(-3_600)
        let log = project.appendingPathComponent("log.jsonl")
        func outputs(_ entries: [CostUsageScanResult.DailyEntry]) -> [String: Int] {
            entries.reduce(into: [:]) { $0[$1.model, default: 0] += $1.outputTokens }
        }
        let count = CostUsageScanner.claudeOpenRowLimit + 1

        try (opus55ThenOthers(at: at).joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        let first = ["claude-opus-5-5": 10_000, "claude-sonnet-5-5": count * 10_000]
        XCTAssertEqual(outputs(scan(projects, cache: cache)), first)
        assertOnlyTheOthersAreOpen(cache)

        let changed = opus55ThenOthers(at: at, othersOutput: 20_000) + [opus55Response(at: at, speed: "standard")]
        try (changed.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(outputs(scan(projects, cache: cache, force: false)), first, "only the new line is read")
        XCTAssertEqual(outputs(scan(projects, cache: cache)),
                       ["claude-opus-5-5": 10_000, "claude-sonnet-5-5": count * 20_000],
                       "a read from the start does see the change")
    }

    /// Claude day rows carry each response's cost, priced when it was read
    /// (slot 4, in nanodollars). So a change to this table reaches days
    /// already cached only through a bump of `costUsageCachePricingVersion`;
    /// the two tests below are what force that bump.
    func test_claudeCacheRowsCarryTheirResponsesCost() throws {
        let (projects, project, cache) = try makeProjects()
        try (line("row", model: "claude-fable-5-1", at: Date().addingTimeInterval(-3_600), input: 0,
                  cacheRead: million, cacheCreate: 0, oneHour: 0, output: 0) + "\n")
            .write(to: project.appendingPathComponent("row.jsonl"), atomically: true, encoding: .utf8)
        _ = scan(projects, cache: cache)
        let saved = CostUsageCacheIO.load(provider: "claude", cacheRoot: cache)
        let rows = saved.days.values.compactMap { $0["claude-fable-5-1"] }
        XCTAssertEqual(rows.count, 1, "the fixture must reach the cache, or this checks nothing")
        for packed in rows {
            XCTAssertEqual(Double(packed[4]) / 1e9, 0.25, accuracy: 1e-12, "1M Fable 5.1 cache hits at $0.25")
        }
    }

    /// A cached day row without a stored cost is priced from its sum, and a
    /// sum never takes the long-context tier: 300K Sonnet 4.5 input tokens in
    /// one day's row cost $0.90 (standard rate), not the $1.80 one 300K
    /// request would.
    func test_aCachedDayRowWithoutAStoredCostIsPricedAsASum() throws {
        let (projects, _, cache) = try makeProjects()
        let today = CostUsageScanner.DayRange.dayKey(from: Date())
        var saved = CostUsageCache()
        saved.lastScanUnixMs = Int64(Date().timeIntervalSince1970 * 1000)
        saved.days = [today: ["claude-sonnet-4-5": [300_000, 0, 0, 0, 0, 0]]]
        CostUsageCacheIO.save(provider: "claude", cache: saved, cacheRoot: cache)

        var options = CostUsageScanner.Options(
            codexSessionsRoot: cache.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true),
            claudeProjectsRoots: [projects], cacheRoot: cache, daysToScan: 30
        )
        options.refreshMinIntervalSeconds = 3_600   // read the saved cache as it is
        let row = try XCTUnwrap(CostUsageScanner.scan(options: options).entries.first {
            $0.provider == "Claude" && $0.model == "claude-sonnet-4-5"
        }, "the saved row must come back, or this checks nothing")
        XCTAssertEqual(row.costUSD ?? -1, 0.9, accuracy: 1e-9)
    }

    /// The same for a live session's total, which sums its log's day rows:
    /// a log whose cached rows hold no stored cost is priced as a sum.
    func test_aSessionWhoseRowsHoldNoStoredCostIsPricedAsASum() throws {
        let (projects, project, cache) = try makeProjects()
        let log = project.appendingPathComponent("live.jsonl")
        try "{}\n".write(to: log, atomically: true, encoding: .utf8)
        // The scanner keys a log by the path it enumerates, which is the real
        // one (/private/var/… for a temporary file, not /var/…).
        let path = try XCTUnwrap(log.path.withCString { pointer -> String? in
            guard let resolved = realpath(pointer, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        })
        let today = CostUsageScanner.DayRange.dayKey(from: Date())
        var saved = CostUsageCache()
        saved.lastScanUnixMs = Int64(Date().timeIntervalSince1970 * 1000)
        saved.files[path] = CostUsageFileUsage(
            mtimeUnixMs: saved.lastScanUnixMs, size: 3,
            days: [today: ["claude-sonnet-4-5": [300_000, 0, 0, 0, 0, 0]]]
        )
        CostUsageCacheIO.save(provider: "claude", cache: saved, cacheRoot: cache)

        var options = CostUsageScanner.Options(
            codexSessionsRoot: cache.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true),
            claudeProjectsRoots: [projects], cacheRoot: cache, daysToScan: 30
        )
        options.refreshMinIntervalSeconds = 3_600   // read the saved cache as it is
        let session = try XCTUnwrap(CostUsageScanner.scan(options: options).activeSessionCandidates.first {
            $0.provider == "Claude" && $0.sessionId == "live"
        }, "the fresh log must be a candidate, or this checks nothing")
        XCTAssertEqual(session.filePath, path, "the saved rows are keyed by this path")
        XCTAssertEqual(session.totalCost, 0.9, accuracy: 1e-9)
    }

    // MARK: - Rate changes reach stored costs only through a rules bump

    /// Each response's cost is stored when it is read, so a change to
    /// `ClaudePricingTable` (a rate, a tier, a dated rate, a row) — or to
    /// which row a model name resolves to — leaves every day already scanned
    /// at the old price unless `costUsageCachePricingVersion` is bumped. This
    /// pin fails when either changes; bump the version, then update both
    /// numbers here.
    func test_claude_rate_changes_come_with_a_rules_version_bump() {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in P.claudeRatesFingerprint().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        XCTAssertEqual(
            [UInt64(costUsageCachePricingVersion), hash],
            [13, 6_867_782_266_710_739_792],
            "Claude rates changed: bump costUsageCachePricingVersion, then pin the new version and hash"
        )
    }

    /// A repriced row, a new tier, a new row, a dated rate's end and a Fast
    /// multiple each move the fingerprint, so none of them can ship without the
    /// bump that makes every Mac read its Claude logs again.
    func test_aTableChangeChangesTheClaudeFingerprint() throws {
        let real = P.claudeRatesFingerprint()
        XCTAssertEqual(real, P.claudeRatesFingerprint(current: T.current, superseded: T.superseded,
                                                      fastMultipliers: T.fastMultipliers))

        let row = try XCTUnwrap(T.current["claude-opus-5-5"])
        func copy(_ r: T.Rates, input: Double? = nil, hit: Double? = nil) -> T.Rates {
            let s = r.standard
            return T.Rates(
                standard: T.TokenRates(input: input ?? s.input, cacheWrite5m: s.cacheWrite5m, cacheWrite1h: s.cacheWrite1h,
                                       cacheRead: hit ?? s.cacheRead, output: s.output),
                longContextThreshold: r.longContextThreshold, longContext: r.longContext
            )
        }
        XCTAssertEqual(P.claudeRatesFingerprint(current: T.current.merging(["claude-opus-5-5": copy(row)]) { $1 }), real,
                       "an unchanged copy is the same table")

        var changes: [(String, String)] = []
        changes.append(("a repriced row", P.claudeRatesFingerprint(
            current: T.current.merging(["claude-opus-5-5": copy(row, input: 5e-6)]) { $1 })))
        changes.append(("a repriced cache hit", P.claudeRatesFingerprint(
            current: T.current.merging(["claude-opus-5-5": copy(row, hit: 5e-7)]) { $1 })))
        changes.append(("a new tier", P.claudeRatesFingerprint(current: T.current.merging([
            "claude-opus-5-5": T.Rates(standard: row.standard, longContextThreshold: 200_000, longContext: row.standard),
        ]) { $1 })))
        changes.append(("a new row", P.claudeRatesFingerprint(current: T.current.merging(["claude-opus-6": row]) { $1 })))
        let sonnetBefore = try XCTUnwrap(T.superseded["claude-sonnet-4-6"]?.first)
        changes.append(("a dated rate's end", P.claudeRatesFingerprint(superseded: T.superseded.merging([
            "claude-sonnet-4-6": [T.DatedRates(until: sonnetBefore.until.addingTimeInterval(86_400), rates: sonnetBefore.rates)],
        ]) { $1 })))
        changes.append(("a Fast multiple", P.claudeRatesFingerprint(
            fastMultipliers: T.fastMultipliers.merging(["claude-opus-5-5": 2.5]) { $1 })))
        for (what, fingerprint) in changes {
            XCTAssertNotEqual(fingerprint, real, what)
        }
    }

    #endif
}
