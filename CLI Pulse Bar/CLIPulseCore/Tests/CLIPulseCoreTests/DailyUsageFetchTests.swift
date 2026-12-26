// v1.57: reading the account's daily rows (`get_daily_usage`) for the Mac's
// provider cards and Cost Summary. A failed read must not look like an
// account with no rows, and the read must reach the user's oldest day.

import XCTest
@testable import CLIPulseCore

final class DailyUsageFetchTests: XCTestCase {

    override func setUp() {
        super.setUp()
        DailyUsageStubProtocol.reset()
    }

    override func tearDown() {
        DailyUsageStubProtocol.reset()
        super.tearDown()
    }

    private func api(signedIn: Bool) async -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DailyUsageStubProtocol.self]
        let api = APIClient(
            supabaseURL: "https://daily-usage.test",
            supabaseAnonKey: "anon",
            session: URLSession(configuration: config))
        if signedIn {
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "token-a", refreshToken: "refresh-a", userID: "user-a", transitionGeneration: 1)
        }
        return api
    }

    func test_rows_come_back_for_the_days_asked() async throws {
        DailyUsageStubProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/rest/v1/rpc/get_daily_usage")
            return (200, Data("""
            [{"metric_date":"2026-10-14","provider":"Codex","model":"gpt-5.5",
              "input_tokens":100,"cached_tokens":0,"output_tokens":20,"cost":1.5}]
            """.utf8))
        }
        let api = await api(signedIn: true)
        let rows = await api.fetchDailyUsageRows(days: AppState.dailyUsageFetchDays)
        XCTAssertEqual(rows?.map(\.id), ["2026-10-14-Codex-gpt-5.5"])
        let request = try XCTUnwrap(DailyUsageStubProtocol.recordedRequests().first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["days"] as? Int, 31, "the cards' 30 days and one for the server's UTC date")
    }

    func test_a_failed_read_is_nil_not_an_empty_account() async {
        DailyUsageStubProtocol.handler = { _ in (500, Data("{}".utf8)) }
        let api = await api(signedIn: true)
        let failed = await api.fetchDailyUsageRows(days: 31)
        XCTAssertNil(failed, "a failed read looked like an account with no rows")
        // The older entry point keeps its contract for its callers.
        let legacy = await api.fetchDailyUsage(days: 31)
        XCTAssertTrue(legacy.isEmpty)

        DailyUsageStubProtocol.handler = { _ in (200, Data("not json".utf8)) }
        let unreadable = await api.fetchDailyUsageRows(days: 31)
        XCTAssertNil(unreadable)
    }

    func test_signed_out_there_are_no_rows_and_nothing_is_asked() async {
        DailyUsageStubProtocol.handler = { _ in (200, Data("[]".utf8)) }
        let api = await api(signedIn: false)
        let rows = await api.fetchDailyUsageRows(days: 31)
        XCTAssertEqual(rows?.count, 0)
        XCTAssertTrue(DailyUsageStubProtocol.recordedRequests().isEmpty)
    }

    // MARK: - Yield Score's dollars

    /// The server's answers for a refresh of the Yield Score: `rollup` rows,
    /// the account's daily rows (nil: that read fails), and no settings.
    private func answerYieldRefresh(rollup: String, daily: String?) {
        DailyUsageStubProtocol.handler = { request in
            switch request.url?.path {
            case "/rest/v1/yield_score_daily": return (200, Data(rollup.utf8))
            case "/rest/v1/rpc/get_daily_usage": return daily.map { (200, Data($0.utf8)) } ?? (500, Data())
            default: return (200, Data("[]".utf8))
            }
        }
    }

    private static let rollup = #"[{"provider":"Claude","day":"2026-10-14","weighted_commit_count":2,"#
        + #""raw_commit_count":2,"ambiguous_commit_count":0}]"#
    private static let daily = #"[{"metric_date":"2026-10-14","provider":"Claude","model":"m","#
        + #""input_tokens":1,"cached_tokens":0,"output_tokens":1,"cost":1.5}]"#

    @MainActor
    private func state(api: APIClient) -> (AppState, () -> Void) {
        let suite = "DailyUsageFetchTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: defaults, api: api,
            providerAccountDeletionOutbox: ProviderAccountDeletionOutbox(defaults: defaults, storageKey: "outbox"),
            performLaunchSetup: false)
        state.isAuthenticated = true
        state.userId = "user-a"
        return (state, { defaults.removePersistentDomain(forName: suite) })
    }

    private func dailyUsageReads() throws -> [Int?] {
        try DailyUsageStubProtocol.recordedRequests()
            .filter { $0.url?.path == "/rest/v1/rpc/get_daily_usage" }
            .map { try JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any] }
            .map { $0?["days"] as? Int }
    }

    @MainActor
    func test_the_yield_refresh_reads_the_costs_when_there_are_rows() async throws {
        let (state, clean) = state(api: await api(signedIn: true))
        defer { clean() }

        // An account that never tracked commits: nothing to put a price on.
        answerYieldRefresh(rollup: "[]", daily: Self.daily)
        await state.refreshYieldScore()
        XCTAssertEqual(try dailyUsageReads(), [], "the costs were read for no row")

        answerYieldRefresh(rollup: Self.rollup, daily: Self.daily)
        await state.refreshYieldScore()
        XCTAssertEqual(try dailyUsageReads(), [91], "the longest range and one day more")
        XCTAssertEqual(state.yieldScoreDailyRows.map(\.provider), ["Claude"])
        XCTAssertEqual(state.yieldScoreCosts.map(\.cost), [1.5])
        let rollupRead = try XCTUnwrap(DailyUsageStubProtocol.recordedRequests()
            .last { $0.url?.path == "/rest/v1/yield_score_daily" }?.url?.absoluteString)
        XCTAssertFalse(rollupRead.contains("total_cost"), rollupRead)

        // A failed read keeps the dollars on the card.
        answerYieldRefresh(rollup: Self.rollup, daily: nil)
        await state.refreshYieldScore()
        XCTAssertEqual(state.yieldScoreCosts.map(\.cost), [1.5], "a failed read emptied the costs")
    }

    /// The dollars must be the account's whose commits are shown, and nobody's
    /// after a sign-out. A sign-out or a sign-in while a read is out ends the
    /// refresh, also when the first account is back before the read is.
    @MainActor
    func test_a_yield_refresh_that_outlives_its_session_is_dropped() async throws {
        let commits = "/rest/v1/yield_score_daily"
        let costs = "/rest/v1/rpc/get_daily_usage"
        let settings = "/rest/v1/user_settings"
        // `switches`: who signs in ("": a sign-out) while the read is out.
        let cases: [(name: String, switches: [String: [String]], reads: [String], shown: Bool, applied: Bool)] = [
            ("control: nobody", [:], [commits, costs, settings], true, true),
            ("a sign-out during the costs", [costs: [""]], [commits, costs], false, false),
            ("B during the commits, A again during the costs",
             [commits: ["user-b"], costs: ["user-a"]], [commits], false, false),
            ("B and A again during the commits", [commits: ["user-b", "user-a"]], [commits], false, false),
            ("B and A again during the costs", [costs: ["user-b", "user-a"]], [commits, costs], false, false),
            ("B during the settings", [settings: ["user-b"]], [commits, costs, settings], true, false),
        ]
        for (name, switches, reads, shown, applied) in cases {
            DailyUsageStubProtocol.reset()
            let (state, clean) = state(api: await api(signedIn: true))
            defer { clean() }
            DailyUsageStubProtocol.handler = { request in
                let path = request.url?.path ?? ""
                for user in switches[path] ?? [] {
                    // As `applySignedOutState` and `applyAuthenticatedState` do.
                    DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            state.beginSessionGeneration()
                            state.userId = user
                        }
                    }
                }
                switch path {
                case commits: return (200, Data(Self.rollup.utf8))
                case costs: return (200, Data(Self.daily.utf8))
                default: return (200, Data(#"[{"user_id":"user-a","track_git_activity":true}]"#.utf8))
                }
            }
            await state.refreshYieldScore()
            XCTAssertEqual(state.yieldScoreDailyRows.count, shown ? 1 : 0, "\(name): the commits")
            XCTAssertEqual(state.yieldScoreCosts.count, shown ? 1 : 0, "\(name): the costs")
            XCTAssertEqual(state.gitTrackingEnabled, applied, "\(name): the settings")
            XCTAssertEqual(DailyUsageStubProtocol.recordedRequests().compactMap(\.url?.path), reads,
                           "\(name): the reads")
        }
    }

    /// A message count, which the pet's ledger on this Mac does not take.
    private static let messages =
        #"[{"metric_date":"2026-10-14","provider":"Claude","model":"\#(ScanEntry.messageBucketModel)","#
        + #""input_tokens":1,"cached_tokens":0,"output_tokens":0,"cost":0}]"#

    /// The rows of an account that was signed out of must not stand in the next
    /// one's figures, or in Demo's.
    @MainActor
    func test_daily_rows_that_outlive_their_session_are_dropped() async throws {
        let cases: [(name: String, switches: (@MainActor (AppState) -> Void)?)] = [
            ("control: nobody", nil),
            ("a sign-out", { $0.applySignedOutState() }),
            ("Demo", { $0.enterDemoMode() }),
        ]
        for (name, switches) in cases {
            DailyUsageStubProtocol.reset()
            let (state, clean) = state(api: await api(signedIn: true))
            defer { clean() }
            state.costForecast = try XCTUnwrap(CostForecastEngine.forecast(from: []))
            DailyUsageStubProtocol.handler = { _ in
                DispatchQueue.main.sync { MainActor.assumeIsolated { switches?(state) } }
                return (200, Data(Self.messages.utf8))
            }
            await state.refreshCostForecast()
            XCTAssertEqual(try dailyUsageReads().count, 1, name)
            XCTAssertEqual(state.dailyUsage.contains { $0.date == "2026-10-14" }, switches == nil, "\(name): the rows")
            XCTAssertEqual(state.dailyUsage.isEmpty, name == "a sign-out", name)
            XCTAssertEqual(state.costForecast == nil, switches != nil, "\(name): the forecast")
        }
    }

    /// A refresh orders its reads, and they start a moment later. A sign-out in
    /// between leaves nothing to read, though the client still has the token.
    @MainActor
    func test_a_sign_out_before_the_reads_have_started_reads_nothing() async throws {
        for signsOut in [false, true] {
            DailyUsageStubProtocol.reset()
            answerYieldRefresh(rollup: Self.rollup, daily: Self.messages)
            let (state, clean) = state(api: await api(signedIn: true))
            defer { clean() }
            state.completeRefresh()
            if signsOut { state.applySignedOutState() }
            for read in state.readsAfterRefresh { await read.value }
            XCTAssertEqual(DailyUsageStubProtocol.recordedRequests().isEmpty, signsOut, "signs out: \(signsOut)")
            XCTAssertEqual(state.dailyUsage.isEmpty, signsOut, "signs out: \(signsOut)")
            XCTAssertEqual(state.yieldScoreDailyRows.isEmpty, signsOut, "signs out: \(signsOut)")
        }
    }
}

private final class DailyUsageStubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        handler = nil
        requests = []
    }

    static func recordedRequests() -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var recorded = request
        if recorded.httpBody == nil, let stream = recorded.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            stream.close()
            recorded.httpBodyStream = nil
            recorded.httpBody = data
        }
        Self.lock.lock()
        Self.requests.append(recorded)
        let handler = Self.handler
        Self.lock.unlock()

        let (status, body) = handler?(recorded) ?? (500, Data())
        let response = HTTPURLResponse(
            url: recorded.url ?? URL(string: "https://daily-usage.test")!,
            statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
