#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: what is in the account of Antigravity's limits. The App Store app
/// shows none of them, and a signed-in Mac of either edition empties the row an
/// earlier version left, once for each account. What the Developer ID app reads
/// on a click takes that row's place, and is sent once.
///
/// Whole refreshes against an invented account; nothing on this Mac is read.
@MainActor
final class AntigravityRowTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UploadOutcomeStubProtocol.reset()
        UploadOutcomeStubProtocol.respond { [account] in account.answer($0) }
    }

    override func tearDown() {
        UploadOutcomeStubProtocol.reset()
        super.tearDown()
    }

    private let account = Account()
    private let defaults = UploadOutcomeTests.freshDefaults()

    /// The account's `provider_quotas`, as the server has them.
    private final class Account: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [[String: Any]] = []
        private var written: [[String: Any]] = []
        private var writtenAccounts: [[String: Any]] = []
        private var reads = 0
        private var refusal: UploadOutcomeStubProtocol.Answer?

        /// Every row sent, taken or not.
        var writes: [[String: Any]] { lock.withLock { written } }
        /// The same of the account-by-account upload.
        var accountWrites: [[String: Any]] { lock.withLock { writtenAccounts } }
        var summaryReads: Int { lock.withLock { reads } }

        func holds(_ tiers: [TierDTO], provider: String = "Gemini") {
            let tiers: [[String: Any]] = tiers.map {
                ["name": $0.name, "quota": $0.quota, "remaining": $0.remaining, "reset_time": $0.reset_time ?? NSNull()]
            }
            lock.withLock {
                rows = [[
                    "provider": provider, "quota": 100, "remaining": 2, "plan_type": "Demo plan",
                    "reset_time": tiers.first?["reset_time"] ?? NSNull(), "tiers": tiers, "total_usage": 98,
                ]]
            }
        }

        func refuseWrites(_ answer: UploadOutcomeStubProtocol.Answer?) { lock.withLock { refusal = answer } }

        func answer(_ request: URLRequest) -> UploadOutcomeStubProtocol.Answer {
            lock.withLock {
                switch request.url?.path ?? "" {
                case "/auth/v1/health", "/rest/v1/rpc/dashboard_summary": return .status(200, "{}")
                case "/rest/v1/rpc/evaluate_budget_alerts": return .status(200, #"{"alerts_created":0}"#)
                case "/rest/v1/rpc/provider_summary":
                    reads += 1
                    let body = (try? JSONSerialization.data(withJSONObject: rows)) ?? Data()
                    return .status(200, String(decoding: body, as: UTF8.self))
                case "/rest/v1/provider_quotas":
                    let sent = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
                    written += sent
                    if let refusal { return refusal }
                    rows = sent
                    return .status(201, "")
                case "/rest/v1/rpc/upsert_provider_account_quotas":
                    let body = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let sent = body?["p_rows"] as? [[String: Any]] ?? []
                    writtenAccounts += sent
                    return .status(200, "{\"accounts_synced\":\(sent.count)}")
                default: return .status(200, "[]")
                }
            }
        }
    }

    private nonisolated static func time(_ hours: Double) -> String {
        sharedISO8601Formatter.string(from: Date().addingTimeInterval(hours * 3600))
    }

    /// What 1.66 left: nearly used up, so a Mac that shows them also warns.
    private nonisolated static func antigravity(resets hours: Double = 30) -> [TierDTO] {
        AntigravityLimits.tierNames.map { TierDTO(name: $0, quota: 100, remaining: 2, reset_time: time(hours)) }
    }

    private nonisolated static let gemini = ProviderConfig(kind: .gemini)

    /// The Gemini entry as `user`'s: what it reads is sent to that account only.
    private nonisolated static func entry(of user: String) -> ProviderConfig {
        var config = gemini
        config.syncOwnerUserID = user
        return config
    }

    private nonisolated static func pass(_ outcome: CollectorOutcome, result: Bool = false) -> AccountCollectorPass {
        let usage = ProviderUsage(
            provider: "Gemini", today_usage: 60, week_usage: 60, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: 100, remaining: 40,
            tiers: [TierDTO(name: "Pro", quota: 100, remaining: 40)], status_text: "60% used",
            trend: [], recent_sessions: [], recent_errors: [])
        return AccountCollectorPass(runs: [AccountCollectorRun(
            config: gemini, outcome: outcome,
            scopedResult: result ? AccountScopedCollectorResult(
                accountID: gemini.accountID, config: gemini, result: CollectorResult(usage: usage, dataKind: .quota)) : nil)])
    }

    /// The four limits, each with how much is left and in how many hours it
    /// resets. A full one has no reset time.
    private nonisolated static func limits(_ limits: [(left: Double, hours: Double?)]) -> [GeminiCollector.AntigravityQuota.Bucket] {
        zip(GeminiCollector.antigravityRows, limits).map { row, limit in
            .init(group: row.group, window: row.window, remainingFraction: limit.left, resetTime: limit.hours.map(time))
        }
    }

    private nonisolated static let allFull = limits([(1, nil), (1, nil), (1, nil), (1, nil)])

    /// What a refresh finds after a click: the limits read then, `minutes` ago.
    private nonisolated static func reading(
        _ minutes: Double, _ buckets: [GeminiCollector.AntigravityQuota.Bucket] = [
            .init(group: .gemini, window: .weekly, remainingFraction: 0.4, resetTime: time(30)),
        ]
    ) -> AccountCollectorPass {
        let readAt = Date().addingTimeInterval(-minutes * 60)
        let made = GeminiCollector.buildAntigravityResult(.init(buckets: buckets))
        return AccountCollectorPass(runs: [AccountCollectorRun(
            config: gemini, outcome: .producedData,
            scopedResult: AccountScopedCollectorResult(
                accountID: gemini.accountID, config: gemini,
                result: CollectorResult(usage: made.usage, dataKind: made.dataKind, readAt: readAt),
                observedAt: readAt))])
    }

    /// One launch of the app, signed in to `user`.
    @MainActor
    private final class Launch {
        let manager: DataRefreshManager
        private(set) var payloads: [DataRefreshManager.RefreshPayload] = []
        private let user: String
        private let owner: String

        /// - Parameters:
        ///   - owner: whose the Gemini entry is, when not `user`'s.
        ///   - sendsQuotas: whether what the pass read is sent, as the app does.
        ///   - byAccount: whether it is sent account by account.
        init(
            user: String, owner: String? = nil, defaults: UserDefaults, sandboxed: Bool = false,
            pass: AccountCollectorPass = AntigravityRowTests.pass(.notReady(.antigravityNotShown)),
            sendsQuotas: Bool = false, byAccount: Bool = false,
            passDeadline: TimeInterval = DataRefreshManager.defaultCollectorPassDeadline,
            collectorGate: RefreshOutcomeGate? = nil
        ) async {
            self.user = user
            self.owner = owner ?? user
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [UploadOutcomeStubProtocol.self]
            let api = APIClient(
                supabaseURL: "https://antigravity-row.test", supabaseAnonKey: "anon",
                session: URLSession(configuration: config), providerAccountFlags: .init(readV2: false, writeV2: byAccount))
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "token", refreshToken: "refresh", userID: user, transitionGeneration: 1)
            let send: @Sendable ([CollectorResult], APIAuthorizationLease) async -> Bool = { results, lease in
                await api.syncProviderQuotas(results, authorizationLease: lease)
            }
            let sendAccounts: @Sendable ([ProviderAccountUsage], APIAuthorizationLease) async -> Bool = { accounts, lease in
                await api.syncProviderAccountQuotas(accounts, authorizationLease: lease)
            }
            manager = DataRefreshManager(
                api: api,
                localRuntime: .outcomeTest(
                    collectorGate: collectorGate, pass: pass,
                    emptyAntigravityLimits: { await api.emptyAntigravityLimits(authorizationLease: $0) },
                    syncLegacyQuotas: sendsQuotas ? send : nil,
                    syncAccountQuotas: sendsQuotas ? sendAccounts : nil,
                    isSandboxed: sandboxed),
                hostIdentity: HostIdentity(provider: { "test-mac" }),
                uploadOutcomes: UploadOutcomeTracker(
                    reporter: RecordingUploadReporter(), defaults: UploadOutcomeTests.freshDefaults(), log: { _ in }),
                collectorPassDeadline: passDeadline,
                antigravityRowDefaults: defaults)
        }

        func refresh(isPaired: Bool, consent: LocalScanConsent = .granted) async {
            await manager.refreshAll(
                context: RefreshUploadOutcomeTests.context(
                    isAuthenticated: true, isPaired: isPaired, consent: consent,
                    configs: [AntigravityRowTests.entry(of: owner)], userID: user),
                callbacks: DataRefreshManager.Callbacks(
                    isAuthenticated: { true }, setLoading: { _ in }, setLastError: { _ in }, setServerOnline: { _ in },
                    applyPayload: { [weak self] in self?.payloads.append($0) }, sendNotification: { _ in },
                    afterRefresh: {}, handleTokenExpired: { _ in }, activeSuppressedAlertIDs: { [] },
                    setNeedsFolderAccess: { _ in }, setScanVerdict: { _ in }, publishScanFirst: { _ in },
                    setCollectorOutcomes: { _ in }))
        }
    }

    private func assertEmptied(_ row: [String: Any], user: String, line: UInt = #line) {
        XCTAssertEqual(row["provider"] as? String, "Gemini", line: line)
        XCTAssertEqual(row["user_id"] as? String, user, line: line)
        for key in ["quota", "plan_type", "reset_time"] {
            XCTAssertTrue(row[key] is NSNull, "\(key): \(String(describing: row[key]))", line: line)
        }
        XCTAssertEqual((row["tiers"] as? [Any])?.count, 0, line: line)
    }

    // MARK: - What the App Store app shows

    func testTheAppStoreMacLeavesAntigravitysLimitsOut() async throws {
        for sandboxed in [true, false] {
            account.holds(Self.antigravity())
            let mac = await Launch(user: "user-a", defaults: UploadOutcomeTests.freshDefaults(), sandboxed: sandboxed)
            await mac.refresh(isPaired: true)
            let payload = try XCTUnwrap(mac.payloads.first)
            let gemini = try XCTUnwrap(payload.providers.first { $0.provider == "Gemini" })
            let warnings = payload.alerts.filter { $0.id.lowercased().contains("gemini") }
            if sandboxed {
                XCTAssertEqual(gemini.tiers, [])
                XCTAssertNil(gemini.quota)
                XCTAssertNil(gemini.plan_type)
                XCTAssertEqual(warnings.map(\.id), [], "a warning about limits that are not shown")
            } else {
                // Control: another Mac's reading, on the build that may have one.
                XCTAssertEqual(gemini.tiers.count, 4)
                XCTAssertFalse(warnings.isEmpty)
            }
        }
    }

    // MARK: - The row an earlier version left

    /// Paired, and signed in without pairing.
    func testTheOldRowIsEmptiedOnce() async throws {
        for isPaired in [true, false] {
            for sandboxed in [true, false] {
                let defaults = UploadOutcomeTests.freshDefaults()
                let before = account.writes.count
                account.holds(Self.antigravity())
                let mac = await Launch(user: "user-a", defaults: defaults, sandboxed: sandboxed)
                await mac.refresh(isPaired: isPaired)
                let sent = Array(account.writes.dropFirst(before))
                XCTAssertEqual(sent.count, 1, "isPaired=\(isPaired) sandboxed=\(sandboxed)")
                assertEmptied(try XCTUnwrap(sent.first), user: "user-a")

                // Another Mac's reading since then stays, now and after a launch.
                account.holds(Self.antigravity())
                await mac.refresh(isPaired: isPaired)
                let next = await Launch(user: "user-a", defaults: defaults, sandboxed: sandboxed)
                await next.refresh(isPaired: isPaired)
                XCTAssertEqual(account.writes.count, before + 1, "isPaired=\(isPaired): emptied again")
            }
        }
    }

    /// The row is judged as the server has it: a limit that has reset is not
    /// shown here, and is still there for a device without 1.67.
    func testALimitThatHasResetIsEmptiedToo() async {
        account.holds(Self.antigravity(resets: -40))
        let mac = await Launch(user: "user-a", defaults: defaults)
        await mac.refresh(isPaired: true)
        XCTAssertEqual(account.writes.count, 1)
    }

    func testAnotherAccountIsEmptiedToo() async throws {
        for user in ["user-a", "user-b", "user-a"] {
            account.holds(Self.antigravity())
            let mac = await Launch(user: user, defaults: defaults)
            await mac.refresh(isPaired: false)
        }
        XCTAssertEqual(account.writes.map { $0["user_id"] as? String }, ["user-a", "user-b"])
        assertEmptied(try XCTUnwrap(account.writes.last), user: "user-b")
    }

    func testAFailedWriteIsTriedAgain() async {
        let refusals: [UploadOutcomeStubProtocol.Answer] = [
            .status(503), .status(401), .status(403), .fail(URLError(.networkConnectionLost)),
        ]
        for isPaired in [true, false] {
            for refusal in refusals {
                let defaults = UploadOutcomeTests.freshDefaults()
                let before = account.writes.count
                account.holds(Self.antigravity())
                let mac = await Launch(user: "user-a", defaults: defaults)
                account.refuseWrites(refusal)
                await mac.refresh(isPaired: isPaired)
                XCTAssertGreaterThan(account.writes.count, before, "control: it was tried")
                XCTAssertFalse(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults), "\(refusal)")

                account.refuseWrites(nil)
                let refused = account.writes.count
                await mac.refresh(isPaired: isPaired)
                XCTAssertEqual(account.writes.count, refused + 1, "isPaired=\(isPaired) \(refusal): not tried again")
                XCTAssertTrue(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults))
            }
        }
    }

    /// A Gemini CLI login that works here: its own limits take the row's place.
    func testAGeminiResultIsNotEmptied() async {
        for isPaired in [true, false] {
            account.holds(Self.antigravity())
            let mac = await Launch(user: "user-a", defaults: defaults, pass: Self.pass(.producedData, result: true))
            await mac.refresh(isPaired: isPaired)
        }
        XCTAssertEqual(account.writes.count, 0)
        XCTAssertFalse(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults))
    }

    /// The entry is another CLI Pulse account's: what it reads is not sent to
    /// this one, so nothing else would ever take the old row's place.
    func testAResultOfAnotherAccountsEntryDoesNotKeepTheRow() async throws {
        for isPaired in [true, false] {
            let before = account.writes.count
            account.holds(Self.antigravity())
            let mac = await Launch(
                user: "user-b", owner: "user-a", defaults: UploadOutcomeTests.freshDefaults(),
                pass: Self.pass(.producedData, result: true))
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, before + 1, "isPaired=\(isPaired)")
            assertEmptied(try XCTUnwrap(account.writes.last), user: "user-b")
        }
    }

    // MARK: - This Mac's own reading

    /// Paired, and signed in without pairing. Every refresh shows it, and one
    /// sends it: sent again, it would put itself in the place of what another
    /// Mac has read since.
    func testAReadingIsSentOnceAndShownAtEveryRefresh() async throws {
        for isPaired in [true, false] {
            let defaults = UploadOutcomeTests.freshDefaults()
            let before = account.writes.count
            account.holds(Self.antigravity())
            let pass = Self.reading(1)
            let mac = await Launch(user: "user-a", defaults: defaults, pass: pass, sendsQuotas: true)
            await mac.refresh(isPaired: isPaired)
            let sent = Array(account.writes.dropFirst(before))
            XCTAssertEqual(sent.count, 1, "isPaired=\(isPaired)")
            XCTAssertEqual(sent.first?["remaining"] as? Int, 40)
            XCTAssertTrue(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults))

            // Another Mac's reading since: neither replaced nor emptied.
            account.holds(Self.antigravity())
            await mac.refresh(isPaired: isPaired)
            let next = await Launch(user: "user-a", defaults: defaults, pass: pass, sendsQuotas: true)
            await next.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, before + 1, "isPaired=\(isPaired): sent again")
            for payload in mac.payloads + next.payloads {
                let gemini = try XCTUnwrap(payload.providers.first { $0.provider == "Gemini" })
                XCTAssertEqual(gemini.remaining, 40, "isPaired=\(isPaired): the card lost the reading")
            }

            // The next click's reading is another one.
            let clicked = await Launch(user: "user-a", defaults: defaults, pass: Self.reading(0), sendsQuotas: true)
            await clicked.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, before + 2)
        }
    }

    func testAReadingTheServerRefusedIsSentAgain() async {
        for isPaired in [true, false] {
            let defaults = UploadOutcomeTests.freshDefaults()
            let mac = await Launch(user: "user-a", defaults: defaults, pass: Self.reading(1), sendsQuotas: true)
            account.refuseWrites(.status(503))
            await mac.refresh(isPaired: isPaired)
            account.refuseWrites(nil)
            let refused = account.writes.count
            XCTAssertGreaterThan(refused, 0, "control: it was tried")
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, refused + 1, "isPaired=\(isPaired)")
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, refused + 1, "isPaired=\(isPaired)")
        }
    }

    /// A full limit has no reset time: another device could not tell when it
    /// ends, and would show it as full for good. This Mac knows when it was
    /// read, and shows it.
    func testOnlyLimitsWithAResetTimeAreSent() async throws {
        let halfFull = Self.limits([(1, nil), (0.4, 30), (0.25, 2), (1, nil)])
        let geminiFull = Self.limits([(1, nil), (1, nil), (0.25, 2), (0.7, 60)])
        for (buckets, names, remaining, shown) in [
            (halfFull, ["Gemini (Weekly)", "Claude & GPT (5h)"], 40, 40),
            // The row's own quota is one of the limits that are sent.
            (geminiFull, ["Claude & GPT (5h)", "Claude & GPT (Weekly)"], 25, 100),
        ] {
            let resetTime = buckets.first { $0.remainingFraction == Double(remaining) / 100 }?.resetTime
            for isPaired in [true, false] {
                for byAccount in [false, true] {
                    let what = "\(names) isPaired=\(isPaired) byAccount=\(byAccount)"
                    account.holds(Self.antigravity())
                    let (rows, accounts) = (account.writes.count, account.accountWrites.count)
                    let mac = await Launch(
                        user: "user-a", defaults: UploadOutcomeTests.freshDefaults(), pass: Self.reading(1, buckets),
                        sendsQuotas: true, byAccount: byAccount)
                    await mac.refresh(isPaired: isPaired)
                    let sent = Array(byAccount ? account.accountWrites.dropFirst(accounts) : account.writes.dropFirst(rows))
                    XCTAssertEqual(sent.count, 1, what)
                    let row = try XCTUnwrap(sent.first)
                    XCTAssertEqual((row["tiers"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, names, what)
                    XCTAssertEqual(row["quota"] as? Int, 100, what)
                    XCTAssertEqual(row["remaining"] as? Int, remaining, what)
                    XCTAssertEqual((row["reset_time"] as? String).flatMap(sharedISO8601Parse),
                                   resetTime.flatMap(sharedISO8601Parse), what)

                    // The card, also once the account's row has fewer limits.
                    await mac.refresh(isPaired: isPaired)
                    XCTAssertEqual(mac.payloads.count, 2)
                    for payload in mac.payloads {
                        let gemini = try XCTUnwrap(payload.providers.first { $0.provider == "Gemini" })
                        XCTAssertEqual(gemini.tiers.count, 4, what)
                        XCTAssertEqual(gemini.remaining, shown, what)
                        XCTAssertEqual(gemini.reset_time, shown == 100 ? nil : resetTime, "\(what): another limit's")
                    }
                }
            }
        }
    }

    /// Every limit full: nothing another device could show. The older reading
    /// does not stay, and the empty row counts as sent, like any other.
    func testAReadingOfFullLimitsEmptiesTheRowOnce() async throws {
        for isPaired in [true, false] {
            let defaults = UploadOutcomeTests.freshDefaults()
            let mac = await Launch(
                user: "user-a", defaults: defaults, pass: Self.reading(1, Self.allFull), sendsQuotas: true)
            account.holds(Self.antigravity())
            account.refuseWrites(.status(503))
            await mac.refresh(isPaired: isPaired)
            account.refuseWrites(nil)
            let refused = account.writes.count
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, refused + 1, "isPaired=\(isPaired): not sent again after a refusal")
            assertEmptied(try XCTUnwrap(account.writes.last), user: "user-a")
            XCTAssertTrue(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults))

            // Another Mac's reading since: neither replaced nor emptied.
            account.holds(Self.antigravity())
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.writes.count, refused + 1, "isPaired=\(isPaired): sent twice")
            for payload in mac.payloads {
                let gemini = try XCTUnwrap(payload.providers.first { $0.provider == "Gemini" })
                XCTAssertEqual(gemini.tiers.map(\.remaining), [100, 100, 100, 100], "isPaired=\(isPaired)")
            }
        }
    }

    /// The same account by account.
    func testAReadingOfFullLimitsEmptiesTheAccountsEntry() async throws {
        for isPaired in [true, false] {
            let mac = await Launch(
                user: "user-a", defaults: UploadOutcomeTests.freshDefaults(), pass: Self.reading(1, Self.allFull),
                sendsQuotas: true, byAccount: true)
            let before = account.accountWrites.count
            await mac.refresh(isPaired: isPaired)
            XCTAssertEqual(account.accountWrites.count, before + 1, "isPaired=\(isPaired)")
            let entry = try XCTUnwrap(account.accountWrites.last)
            XCTAssertEqual(entry["provider"] as? String, "Gemini")
            XCTAssertEqual((entry["tiers"] as? [Any])?.count, 0)
            for key in ["quota", "remaining", "reset_time"] {
                XCTAssertTrue(entry[key] == nil || entry[key] is NSNull, "\(key): \(String(describing: entry[key]))")
            }
        }
        XCTAssertEqual(account.writes.count, 0, "control: only account by account")
    }

    /// Ten minutes later it is no news, and the clock can have been set back.
    func testAnOldReadingIsNotSent() async {
        for minutes in [10.5, 600, -5] {
            for isPaired in [true, false] {
                let mac = await Launch(
                    user: "user-a", defaults: UploadOutcomeTests.freshDefaults(), pass: Self.reading(minutes),
                    sendsQuotas: true)
                await mac.refresh(isPaired: isPaired)
                XCTAssertEqual(mac.payloads.count, 1)
            }
        }
        XCTAssertEqual(account.writes.count, 0)
    }

    /// Read with an entry of another CLI Pulse account: not this one's to have.
    func testAReadingOfAnotherAccountsEntryIsNotSent() async {
        let defaults = UploadOutcomeTests.freshDefaults()
        let mac = await Launch(
            user: "user-b", owner: "user-a", defaults: defaults, pass: Self.reading(1), sendsQuotas: true)
        await mac.refresh(isPaired: true)
        await mac.refresh(isPaired: false)
        XCTAssertEqual(account.writes.count, 0)
        XCTAssertFalse(AntigravityRowCleanup.isDone(for: "user-b", defaults: defaults))
    }

    // MARK: - The cleanup's limits

    /// Any other Gemini row is somebody's current reading. It is asked about
    /// once in a launch, not at every refresh.
    func testARowWithoutThemIsLeftAloneAndAskedAboutOnce() async {
        account.holds([TierDTO(name: "Pro", quota: 100, remaining: 2, reset_time: Self.time(3))])
        let mac = await Launch(user: "user-a", defaults: defaults)
        for _ in 0..<3 { await mac.refresh(isPaired: false) }
        XCTAssertEqual(account.writes.count, 0)
        XCTAssertEqual(account.summaryReads, 1)
        XCTAssertFalse(AntigravityRowCleanup.isDone(for: "user-a", defaults: defaults), "a Mac on 1.66 can still fill it")
    }

    /// What another Mac read on a click stays, also at the next launches of a
    /// Mac that has never emptied a row: it is sent only once, so nothing would
    /// bring it back.
    func testAnotherMacsNewReadingIsNotTheOldRow() async throws {
        let reader = await Launch(
            user: "user-a", defaults: UploadOutcomeTests.freshDefaults(), pass: Self.reading(1), sendsQuotas: true)
        await reader.refresh(isPaired: true)
        XCTAssertEqual(account.writes.count, 1)
        let sent = try XCTUnwrap(account.writes.first)
        XCTAssertTrue(sent["plan_type"] is NSNull, "what tells it from the old row")

        for isPaired in [true, false] {
            let other = await Launch(user: "user-a", defaults: defaults)
            await other.refresh(isPaired: isPaired)
        }
        XCTAssertEqual(account.writes.count, 1, "nothing emptied")
        XCTAssertEqual(account.summaryReads, 4, "control: each launch read the account's row")

        account.holds(Self.antigravity())
        await Launch(user: "user-a", defaults: defaults).refresh(isPaired: true)
        XCTAssertEqual(account.writes.count, 2, "a Mac on 1.66 filled it again")
        assertEmptied(try XCTUnwrap(account.writes.last), user: "user-a")
    }

    /// After "Not now" nothing is sent, and a pass that has not returned says
    /// nothing about Gemini.
    func testNothingIsSentWithoutAPass() async {
        account.holds(Self.antigravity())
        let declined = await Launch(user: "user-a", defaults: defaults)
        await declined.refresh(isPaired: true, consent: .declined)
        await declined.refresh(isPaired: false, consent: .declined)

        let gate = RefreshOutcomeGate()
        let slow = await Launch(user: "user-a", defaults: defaults, passDeadline: 0.05, collectorGate: gate)
        await slow.refresh(isPaired: true)
        XCTAssertEqual(slow.payloads.count, 1, "control: the refresh went on without its pass")
        await gate.open()
        XCTAssertEqual(account.writes.count, 0)
    }

    /// With the account-by-account upload on, the plain one sends nothing.
    /// That is not the server's yes.
    func testNothingSentIsNotDone() async throws {
        account.holds(Self.antigravity())
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadOutcomeStubProtocol.self]
        let api = APIClient(
            token: "token", supabaseURL: "https://antigravity-row.test", supabaseAnonKey: "anon",
            session: URLSession(configuration: config), providerAccountFlags: .init(readV2: true, writeV2: true))
        _ = await api.beginExternalAuthorizationTransition(generation: 1)
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "token", refreshToken: "refresh", userID: "user-a", transitionGeneration: 1)
        let current = await api.authorizationLease()
        let answer = await api.emptyAntigravityLimits(authorizationLease: try XCTUnwrap(current))
        XCTAssertEqual(answer, .failed)
        XCTAssertEqual(account.writes.count, 0)
    }

    /// The seam these tests fill is filled in the app.
    func testTheAppsOwnRuntimeAsksTheAccount() async throws {
        account.holds(Self.antigravity())
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadOutcomeStubProtocol.self]
        let api = APIClient(
            supabaseURL: "https://antigravity-row.test", supabaseAnonKey: "anon",
            session: URLSession(configuration: config), providerAccountFlags: .init(readV2: false, writeV2: false))
        _ = await api.beginExternalAuthorizationTransition(generation: 1)
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "token", refreshToken: "refresh", userID: "user-a", transitionGeneration: 1)
        let current = await api.authorizationLease()
        let runtime = DataRefreshManager.LocalRefreshRuntime.live(api: api)
        let first = await runtime.emptyAntigravityLimits(try XCTUnwrap(current))
        let second = await runtime.emptyAntigravityLimits(try XCTUnwrap(current))
        XCTAssertEqual([first, second], [.emptied, .noneThere])
        XCTAssertEqual(runtime.isSandboxed(), MASSandboxGate.isSandboxed)
    }
}
#endif
