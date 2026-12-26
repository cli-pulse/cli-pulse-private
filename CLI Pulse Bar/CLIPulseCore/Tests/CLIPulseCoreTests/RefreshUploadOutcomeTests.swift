// 59-01 (1.59): every refresh on a Mac ends in exactly one logged
// `UploadOutcome`, and it is the right one.
//
// Each case drives a real `refreshAll` down one route to one of its exits and
// reads the tracker's log: one line, naming the reason. The route bodies
// return the outcome, so an exit without one does not compile; these cases
// pin that each exit returns the reason that explains it.
//
// macOS-gated: the local route and the upload are macOS-only.

#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

@MainActor
final class RefreshUploadOutcomeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UploadOutcomeStubProtocol.reset()
    }

    override func tearDown() {
        UploadOutcomeStubProtocol.reset()
        super.tearDown()
    }

    // MARK: - No route

    func testSignedOutAndDemoSayWhyNothingRan() async {
        let harness = await Harness()
        await harness.manager.refreshAll(
            context: Self.context(isAuthenticated: false, isLocalMode: false),
            callbacks: harness.callbacks())
        await harness.manager.refreshAll(
            context: Self.context(isAuthenticated: true, isDemoMode: true),
            callbacks: harness.callbacks())
        XCTAssertEqual(harness.reasons, [.signedOut, .demo])
        XCTAssertEqual(harness.routes, ["none", "none"])
    }

    // MARK: - Local route

    func testLocalModeWithoutAnAnswerOrWithNotNowReadsNothing() async {
        let harness = await Harness()
        await harness.refresh(Self.context(isAuthenticated: false, consent: .undecided))
        await harness.refresh(Self.context(isAuthenticated: false, consent: .declined))
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: false, consent: .declined))
        XCTAssertEqual(harness.reasons, [.consentUnanswered, .consentDeclined, .consentDeclined])
        XCTAssertEqual(harness.uploads.count, 0)
    }

    func testLocalModeSignedOutHasNoAccountToUploadTo() async {
        let harness = await Harness(costEntries: Self.rows)
        await harness.refresh(Self.context(isAuthenticated: false, consent: .granted))
        XCTAssertEqual(harness.reasons, [.signedOut])
        XCTAssertEqual(harness.uploads.count, 0)
    }

    func testSignedInLocalRouteReportsTheUploadsOwnOutcome() async {
        let harness = await Harness(costEntries: Self.rows, upload: .rejected(status: 403))
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: false))
        XCTAssertEqual(harness.outcomes, [.rejected(status: 403)])
        XCTAssertEqual(harness.routes, ["local"])
        XCTAssertEqual(harness.uploads.count, 1)
    }

    func testAnEmptyScanSaysWhetherAFolderGrantIsMissing() async {
        for isPaired in [true, false] {
            Self.answerCloudReads()
            // 1.65: one unreadable log provider is enough for "missing": the
            // usage may be that one's. Only with both readable is an empty
            // scan a Mac without usage.
            for unreadable: Set<String> in [["Claude", "Codex"], ["Codex"]] {
                let missing = await Harness(unreadableLogs: unreadable)
                await missing.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                XCTAssertEqual(missing.reasons, [.folderAccessMissing], "isPaired=\(isPaired) \(unreadable)")
            }
            let empty = await Harness()
            await empty.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertEqual(empty.reasons, [.scanEmpty], "isPaired=\(isPaired)")
        }
    }

    // MARK: - 1.65 (A4): a quota that arrived

    /// The daily usage and the quotas are two uploads, and an account can live
    /// on the second alone. On both routes it counts as synced, and "Nothing to
    /// upload" is not said of a refresh that has just sent one.
    func testAQuotaThatArrivedIsKeptForTheBadge() async {
        for isPaired in [true, false] {
            for quotas in [QuotaAnswers(legacy: true), QuotaAnswers(accounts: true)] {
                Self.answerCloudReads()
                let harness = await Harness(quotas: quotas)
                await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                XCTAssertEqual(harness.reasons, [.scanEmpty], "isPaired=\(isPaired): control: no days to send")
                XCTAssertTrue(harness.statusStore.status.hasUploaded, "isPaired=\(isPaired)")
                XCTAssertNotNil(harness.statusStore.status.lastQuotaSuccess)
                XCTAssertNil(harness.statusStore.status.idleText, "isPaired=\(isPaired): a quota was uploaded")

                // The next one sends nothing at all.
                quotas.legacy = false
                quotas.accounts = false
                await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                XCTAssertEqual(harness.statusStore.status.lastIdle, .scanEmpty)
                XCTAssertTrue(harness.statusStore.status.hasUploaded, "what arrived has arrived")
            }
            Self.answerCloudReads()
            let neither = await Harness()
            await neither.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertFalse(neither.statusStore.status.hasUploaded, "isPaired=\(isPaired)")
            XCTAssertEqual(neither.statusStore.status.lastIdle, .scanEmpty)
        }
    }

    /// Signed out, or in to another account, while the quotas are out: they were
    /// the other account's.
    func testAQuotaOfTheAccountBeforeIsNotThisOnes() async {
        for isPaired in [true, false] {
            Self.answerCloudReads()
            let quotas = QuotaAnswers(legacy: true, accounts: true)
            let harness = await Harness(quotas: quotas)
            quotas.whileOut = { harness.statusStore.reset() }
            await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertEqual(harness.statusStore.status, CloudUploadStatus(), "isPaired=\(isPaired)")
        }
    }

    // MARK: - 1.65 (A3): the folder question does not wait

    /// Whether a folder must be granted is known from the grants alone. Both
    /// routes used to say it after the collector pass, up to 240 s later.
    func testTheFolderFlagIsSetBeforeTheCollectorPassReturns() async {
        for isPaired in [true, false] {
            Self.answerCloudReads()
            for unreadable: Set<String> in [["Claude", "Codex"], ["Claude"], []] {
                let gate = RefreshOutcomeGate()
                let harness = await Harness(unreadableLogs: unreadable, collectorGate: gate)
                let refresh = Task { @MainActor in
                    await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                }
                await gate.waitUntilEntered()
                // One readable provider is enough for a first number.
                XCTAssertEqual(harness.folderFlags, [unreadable.count == 2], "isPaired=\(isPaired) \(unreadable)")
                await gate.open()
                await refresh.value
                XCTAssertEqual(harness.folderFlags, Array(repeating: unreadable.count == 2, count: 2),
                               "asked again after the scan, which can remove a grant that no longer opens")
            }
        }
    }

    /// A Mac that is offline, or whose cloud read fails, still asks.
    func testTheFolderFlagIsSetWhenTheServerCannotBeReached() async {
        UploadOutcomeStubProtocol.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        let harness = await Harness(unreadableLogs: ["Claude", "Codex"])
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(harness.reasons, [.offline], "control: the refresh stopped at the health check")
        XCTAssertEqual(harness.folderFlags, [true])
    }

    func testNotNowIsNeverAskedForAFolder() async {
        Self.answerCloudReads()
        let harness = await Harness(unreadableLogs: ["Claude", "Codex"])
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true, consent: .declined))
        await harness.refresh(Self.context(isAuthenticated: false, consent: .declined))
        XCTAssertFalse(harness.folderFlags.contains(true))
    }

    // MARK: - 1.65: what the scan found, for the status reports

    /// `_scan`'s word, on both routes: said once, after the scan and before
    /// the outcomes it is reported with. An unreadable folder matters only
    /// when nothing was found, and one is then enough, while the folder
    /// request above waits until no log folder can be read.
    func testTheScansVerdictIsToldBeforeTheOutcomes() async {
        let cases: [([CostUsageScanResult.DailyEntry], Set<String>, LocalScanVerdict)] = [
            (Self.todaysClaude, [], .found),
            (Self.todaysClaude, ["Codex"], .found),
            ([], ["Claude", "Codex"], .folderAccessMissing),
            ([], ["Codex"], .folderAccessMissing),
            ([], [], .empty),
        ]
        for isPaired in [true, false] {
            Self.answerCloudReads()
            for (entries, unreadable, verdict) in cases {
                let harness = await Harness(costEntries: entries, unreadableLogs: unreadable)
                await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                XCTAssertEqual(harness.statusEvents, [.scan(verdict), .outcomes],
                               "isPaired=\(isPaired) rows=\(entries.count) \(unreadable)")
            }
        }
    }

    // MARK: - 1.65 (A3): log figures before the quota pass

    private static let today = DateRange.ymd(Date())
    private static let todaysClaude: [CostUsageScanResult.DailyEntry] = [
        .init(date: today, provider: "Claude", model: "claude-opus-5",
              inputTokens: 1_000, cachedTokens: 0, outputTokens: 200, costUSD: 1.5),
    ]

    /// With nothing on screen the scan is handed out while the collectors are
    /// still out, uploads nothing by itself, and is not run a second time.
    func testTheLogScanIsPublishedWhileTheCollectorPassStillWaits() async {
        for isPaired in [true, false] {
            Self.answerCloudReads()
            let gate = RefreshOutcomeGate()
            let harness = await Harness(costEntries: Self.todaysClaude, collectorGate: gate)
            let published = expectation(description: "isPaired=\(isPaired): the scan was shown")
            harness.onScanPublished = { published.fulfill() }
            let refresh = Task { @MainActor in
                await harness.refresh(Self.context(
                    isAuthenticated: true, isPaired: isPaired, configs: [ProviderConfig(kind: .claude)]))
            }
            await gate.waitUntilEntered()
            await fulfillment(of: [published], timeout: 5)

            XCTAssertEqual(harness.publishedScans.map { $0.entries.map(\.provider) }, [["Claude"]])
            XCTAssertEqual(harness.payloads.count, 0, "isPaired=\(isPaired): control: the pass still waits")
            XCTAssertEqual(harness.uploads, [], "isPaired=\(isPaired): showing the scan uploaded something")
            XCTAssertTrue(harness.isLoading)

            await gate.open()
            await refresh.value
            XCTAssertEqual(harness.payloads.map { $0.providers.map(\.provider) }, [["Claude"]], "isPaired=\(isPaired)")
            XCTAssertEqual(harness.uploads, ["syncDailyUsage"])
            XCTAssertEqual(harness.uploadLog.scans, 1, "isPaired=\(isPaired): the logs were read twice")
            XCTAssertEqual(harness.publishedScans.count, 1)
        }
    }

    /// A refresh with something on screen scans after its pass, as before, and
    /// an empty scan is never shown ahead of the payload.
    func testTheScanComesFirstOnlyWhenNothingIsOnScreen() async throws {
        for isPaired in [true, false] {
            Self.answerCloudReads()
            let shown = await Harness(costEntries: Self.todaysClaude)
            let row = try XCTUnwrap(DataRefreshManager.scanBackedProviders(
                scan: CostUsageScanResult(entries: Self.todaysClaude), excluding: [],
                enabledKinds: [.claude], now: Date()).first)
            await shown.refresh(Self.context(
                isAuthenticated: true, isPaired: isPaired, providers: [row], configs: [ProviderConfig(kind: .claude)]))
            XCTAssertEqual(shown.publishedScans.count, 0)
            XCTAssertEqual(shown.uploadLog.scans, 1)

            let empty = await Harness()
            await empty.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertEqual(empty.publishedScans.count, 0)
            XCTAssertEqual(empty.payloads.count, 1)
        }
    }

    /// Nothing is on screen after any launch. Over an account that has data,
    /// this Mac's logs alone would show too little usage, no devices and no
    /// alerts until the pass ends. A quota nobody measured is not data.
    func testTheScanDoesNotComeFirstOverAnAccountWithData() async {
        for (remaining, first) in [(40, 0), (100, 1)] {
            Self.answerCloudReads(providerSummary: #"[{"provider":"Codex","quota":100,"remaining":\#(remaining)}]"#)
            let harness = await Harness(costEntries: Self.todaysClaude)
            await harness.refresh(Self.context(
                isAuthenticated: true, isPaired: true, configs: [ProviderConfig(kind: .claude), ProviderConfig(kind: .codex)]))
            // The refresh waits for its early scan, and the scan is handed out
            // before that, so nothing can come after this line.
            XCTAssertEqual(harness.publishedScans.count, first, "remaining \(remaining)")
            XCTAssertEqual(harness.payloads.map { Set($0.providers.map(\.provider)) }, [["Claude", "Codex"]])
            XCTAssertEqual(harness.uploadLog.scans, 1, "the logs were not read, or twice")
        }
    }

    /// 1.65: a paired Mac whose logs were read and whose quotas were not has a
    /// card too. Until 1.64 only the local route gave it one.
    func testTheCloudRouteShowsAProviderOnlyTheLogsHave() async throws {
        Self.answerCloudReads()
        let harness = await Harness(costEntries: Self.todaysClaude)
        await harness.refresh(Self.context(
            isAuthenticated: true, isPaired: true, configs: [ProviderConfig(kind: .claude), ProviderConfig(kind: .codex)]))
        let payload = try XCTUnwrap(harness.payloads.first)
        XCTAssertEqual(harness.routes, ["cloud"])
        XCTAssertEqual(payload.providers.map(\.provider), ["Claude"])
        XCTAssertEqual(payload.providers.first?.today_usage, 1_200)
        XCTAssertEqual(payload.providers.first?.estimated_cost_today ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertNil(payload.providers.first?.quota)
        XCTAssertEqual(payload.locallySupplementedProviders, ["Claude"], "the card would say its figures are the API's")

        // Switched off: no card, as on the local route.
        let off = await Harness(costEntries: Self.todaysClaude)
        await off.refresh(Self.context(
            isAuthenticated: true, isPaired: true, configs: [ProviderConfig(kind: .claude, isEnabled: false)]))
        XCTAssertEqual(off.payloads.first?.providers.count, 0)
    }

    // MARK: - Cloud route

    func testCloudRouteReportsTheUploadsOwnOutcome() async {
        Self.answerCloudReads()
        let harness = await Harness(costEntries: Self.rows)
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(harness.outcomes, [.uploaded(rows: 1, status: 200, afterTokenRefresh: false)])
        XCTAssertEqual(harness.routes, ["cloud"])
        XCTAssertEqual(harness.uploads.count, 1)
    }

    func testCloudRouteWithNotNowOrAnEmptyScan() async {
        Self.answerCloudReads()
        let declined = await Harness(costEntries: Self.rows)
        await declined.refresh(Self.context(isAuthenticated: true, isPaired: true, consent: .declined))
        XCTAssertEqual(declined.reasons, [.consentDeclined])
        XCTAssertEqual(declined.uploads.count, 0)

        let empty = await Harness(unreadableLogs: ["Claude", "Codex"])
        await empty.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(empty.reasons, [.folderAccessMissing])
    }

    /// Mode 3 of the sync investigation: any one of the five reads failing
    /// skipped every upload, and said nothing about it.
    func testAFailedCloudReadSkipsTheUploadAndSaysWhich() async {
        Self.answerCloudReads(failing: "/rest/v1/devices", status: 500)
        let harness = await Harness(costEntries: Self.rows)
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(harness.outcomes, [.cloudReadFailed(status: 500)])
        XCTAssertEqual(harness.uploads.count, 0)
    }

    func testAnUnreachableServerSaysSoAndNoNetworkIsOffline() async {
        UploadOutcomeStubProtocol.respond { _ in .fail(URLError(.cannotConnectToHost)) }
        let harness = await Harness(costEntries: Self.rows)
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))

        UploadOutcomeStubProtocol.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))

        // A health check that times out is a Mac with no network as often as
        // a server that never answered: the line claims neither.
        UploadOutcomeStubProtocol.respond { _ in .fail(URLError(.timedOut)) }
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(harness.reasons, [.serverUnreachable, .offline, .noAnswer])
    }

    // MARK: - A refresh behind one that has not finished

    /// Mode 2: a refresh that never returns keeps `isLoading` true, and every
    /// later tick used to return without a word. Now each says how long the
    /// one in front of it has been running.
    func testARefreshSkippedBehindAnotherSaysForHowLong() async {
        let gate = RefreshOutcomeGate()
        let harness = await Harness(collectorGate: gate)
        let first = Task { @MainActor in
            await harness.refresh(Self.context(isAuthenticated: true, isPaired: false))
        }
        await gate.waitUntilEntered()

        await harness.refresh(Self.context(isAuthenticated: true, isPaired: false, isLoading: true))
        guard case .refreshInFlight(let seconds)? = harness.outcomes.first else {
            return XCTFail("expected refresh_in_flight first, got \(harness.outcomes)")
        }
        XCTAssertNotNil(seconds, "the refresh in flight started here, so its age is known")

        await gate.open()
        await first.value
        XCTAssertEqual(harness.reasons, [.refreshInFlight, .scanEmpty])

        // Not started by this manager: the age is unknown, not zero.
        let other = await Harness()
        await other.refresh(Self.context(isAuthenticated: true, isPaired: true, isLoading: true))
        XCTAssertEqual(other.outcomes, [.refreshInFlight(seconds: nil)])
    }

    /// The age is time the Mac was awake. A lid close catches a refresh in
    /// flight; on wake it is still loading and the next tick is skipped
    /// behind it. On wall time that tick would count the whole night and
    /// call it `refresh_stuck`. Here the night passes (wall time moves on, as
    /// it does while this test runs) and the awake clock moves only by what
    /// the test gives it, which is all the age may say.
    func testTheInFlightAgeLeavesOutTimeTheMacSlept() async {
        let gate = RefreshOutcomeGate()
        let clock = AwakeClock(start: 86_400)
        let harness = await Harness(collectorGate: gate, uptime: { clock.now })
        let first = Task { @MainActor in
            await harness.refresh(Self.context(isAuthenticated: true, isPaired: false))
        }
        await gate.waitUntilEntered()

        // Asleep overnight, then 42 s awake.
        clock.advance(42)
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: false, isLoading: true))
        // Then ten minutes awake, still not back: that is stuck.
        clock.advance(Double(UploadOutcome.stuckRefreshSeconds))
        await harness.refresh(Self.context(isAuthenticated: true, isPaired: false, isLoading: true))
        XCTAssertEqual(Array(harness.outcomes.prefix(2)), [
            .refreshInFlight(seconds: 42),
            .refreshInFlight(seconds: 42 + UploadOutcome.stuckRefreshSeconds),
        ])
        XCTAssertEqual(Array(harness.reasons.prefix(2)), [.refreshInFlight, .refreshStuck])

        await gate.open()
        await first.value
    }

    /// The clock the manager uses unless a test gives it one.
    func testTheDefaultClockIsTheAwakeClock() {
        XCTAssertEqual(DataRefreshManager.systemUptime(), ProcessInfo.processInfo.systemUptime, accuracy: 1)
        XCTAssertLessThan(DataRefreshManager.systemUptime(), Date().timeIntervalSince1970 / 2,
                          "that is wall time, which counts sleep")
    }

    // MARK: - 59-01a: a rejected refresh token found by the upload

    func testAnExpiredSessionFoundByTheUploadSignsOutOnce() async {
        Self.answerCloudReads()
        for isPaired in [true, false] {
            let harness = await Harness(costEntries: Self.rows, upload: .sessionExpired)
            await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertEqual(harness.reasons, [.sessionExpired])
            XCTAssertEqual(harness.signOuts, 1, "isPaired=\(isPaired): exactly one sign-out")
        }
        // And only then.
        let rejected = await Harness(costEntries: Self.rows, upload: .unauthorized(afterRetry: true))
        await rejected.refresh(Self.context(isAuthenticated: true, isPaired: true))
        XCTAssertEqual(rejected.signOuts, 0, "a 401 after the retry is not a sign-out")
    }

    // MARK: - 1.68: a sign-out during the last checks

    /// A sign-out comes in where the refresh waits. Here one is queued behind
    /// each "is somebody signed in?" in turn: nothing is applied after it.
    func testNothingIsAppliedAfterASignOut() async {
        Self.answerCloudReads()
        for isPaired in [true, false] {
            let undisturbed = await Harness(costEntries: Self.rows)
            await undisturbed.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
            XCTAssertEqual(undisturbed.payloads.count, 1, "control: isPaired=\(isPaired)")
            XCTAssertGreaterThan(undisturbed.questions, 1, "control: isPaired=\(isPaired)")
            for question in 1...max(1, undisturbed.questions) {
                let harness = await Harness(costEntries: Self.rows)
                harness.signsOutAfterQuestion = question
                await harness.refresh(Self.context(isAuthenticated: true, isPaired: isPaired))
                XCTAssertEqual(harness.payloadsAfterSignOut, 0, "isPaired=\(isPaired), question \(question)")
            }
        }
    }

    // MARK: - Fixtures

    private static let rows: [CostUsageScanResult.DailyEntry] = [
        .init(date: "2026-10-26", provider: "Codex", model: "gpt-5.5",
              inputTokens: 10, cachedTokens: 0, outputTokens: 1, costUSD: 0.01),
    ]

    static func context(
        isAuthenticated: Bool,
        isDemoMode: Bool = false,
        isPaired: Bool = false,
        isLoading: Bool = false,
        isLocalMode: Bool = true,
        consent: LocalScanConsent = .granted,
        providers: [ProviderUsage] = [],
        configs: [ProviderConfig] = [],
        userID: String = "user-a"
    ) -> DataRefreshManager.Context {
        DataRefreshManager.Context(
            isAuthenticated: isAuthenticated,
            isDemoMode: isDemoMode,
            isPaired: isPaired,
            isLoading: isLoading,
            notificationsEnabled: false,
            sessionQuotaNotificationsEnabled: true,
            authenticatedUserID: isAuthenticated ? userID : "",
            providerConfigs: configs,
            providers: providers,
            maxProviders: 100,
            currentTierName: "Pro",
            tierResolutionState: .resolvedConfirmed,
            isLocalMode: isLocalMode && !isAuthenticated,
            localScanConsent: consent,
            localScanConsentV2: .undecided
        )
    }

    /// The five reads and the budget evaluation of the cloud route, all
    /// answered, except `failing`.
    static func answerCloudReads(
        failing: String? = nil, status: Int = 500, dashboardSummary: String = "{}",
        providerSummary: String = "[]", accountSummary: String = "[]"
    ) {
        UploadOutcomeStubProtocol.respond { request in
            let path = request.url?.path ?? ""
            if path == failing { return .status(status, #"{"message":"boom"}"#) }
            switch path {
            case "/auth/v1/health": return .status(200, "{}")
            case "/rest/v1/rpc/dashboard_summary": return .status(200, dashboardSummary)
            case "/rest/v1/rpc/evaluate_budget_alerts": return .status(200, #"{"alerts_created":0}"#)
            case "/rest/v1/rpc/provider_summary": return .status(200, providerSummary)
            case "/rest/v1/rpc/provider_account_summary": return .status(200, accountSummary)
            default: return .status(200, "[]")
            }
        }
    }

    /// A manager wired to a recording tracker and a runtime that touches
    /// nothing on this Mac.
    @MainActor
    final class Harness {
        let manager: DataRefreshManager
        let uploadLog: UploadCallLog
        private(set) var signOuts = 0
        /// 1.64 (SEN-1): every `setLoading` the refreshes made, in order, and
        /// the flag they leave, as `AppState.isLoading` would hold it.
        private(set) var loading: [Bool] = []
        private(set) var isLoading = false
        /// 1.64 (SEN-1): how many times a refresh published collector outcomes.
        private(set) var outcomePublications = 0
        /// 1.65 (A3): every "is a folder needed", every scan shown ahead of
        /// its payload, and every payload, in order.
        private(set) var folderFlags: [Bool] = []
        /// 1.65: what a status report is made of, in the order it was told.
        enum StatusEvent: Equatable { case scan(LocalScanVerdict?), outcomes }
        private(set) var statusEvents: [StatusEvent] = []
        private(set) var publishedScans: [CostUsageScanResult] = []
        private(set) var payloads: [DataRefreshManager.RefreshPayload] = []
        var onScanPublished: () -> Void = {}
        /// 1.68: the user signs out right after this "is somebody signed in?"
        /// was answered, as soon as the main thread is free.
        var signsOutAfterQuestion: Int?
        private(set) var questions = 0
        private(set) var payloadsAfterSignOut = 0
        private var isSignedIn = true
        /// 1.65 (A4): what Settings reads of these refreshes.
        let statusStore: CloudUploadStatusStore
        private let box: LineBox

        /// - Parameters:
        ///   - collectorPassDeadline: 1.64 (SEN-1): the manager's wait for
        ///     its collector pass; nil for the default.
        ///   - passProbe: 1.64 (SEN-1): what the pass sees, and how it ends.
        ///   - scanGate: 1.64 (SEN-1): holds the cost scan, which every refresh
        ///     that reads this Mac reaches after its pass.
        ///   - quotas: 1.65 (A4): what the two quota uploads answer.
        ///   - readsAccounts: 1.67: the server's rows come account by account.
        init(
            costEntries: [CostUsageScanResult.DailyEntry] = [],
            unreadableLogs: Set<String> = [],
            upload: UploadOutcome = .uploaded(rows: 1, status: 200, afterTokenRefresh: false),
            collectorGate: RefreshOutcomeGate? = nil,
            uptime: (() -> TimeInterval)? = nil,
            collectorPassDeadline: TimeInterval? = nil,
            passProbe: PassProbe? = nil,
            scanGate: RefreshOutcomeGate? = nil,
            quotas: QuotaAnswers = QuotaAnswers(),
            readsAccounts: Bool = false
        ) async {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [UploadOutcomeStubProtocol.self]
            let api = APIClient(
                supabaseURL: "https://refresh-outcome.test",
                supabaseAnonKey: "anon",
                session: URLSession(configuration: config),
                providerAccountFlags: .init(readV2: readsAccounts, writeV2: false)
            )
            _ = await api.beginExternalAuthorizationTransition(generation: 1)
            _ = await api.installExternalAuthenticatedSession(
                accessToken: "token-a", refreshToken: "refresh-a",
                userID: "user-a", transitionGeneration: 1)

            let box = LineBox()
            let uploadLog = UploadCallLog()
            self.box = box
            self.uploadLog = uploadLog
            let tracker = UploadOutcomeTracker(
                reporter: RecordingUploadReporter(),
                defaults: UploadOutcomeTests.freshDefaults(),
                log: { box.lines.append($0) }
            )
            statusStore = tracker.statusStore
            manager = DataRefreshManager(
                api: api,
                localRuntime: .outcomeTest(
                    costEntries: costEntries,
                    unreadableLogs: unreadableLogs,
                    upload: upload,
                    uploadLog: uploadLog,
                    collectorGate: collectorGate,
                    passProbe: passProbe,
                    scanGate: scanGate,
                    quotas: quotas
                ),
                hostIdentity: HostIdentity(provider: { "test-mac" }),
                uploadOutcomes: tracker,
                uptime: uptime ?? { DataRefreshManager.systemUptime() },
                collectorPassDeadline: collectorPassDeadline ?? DataRefreshManager.defaultCollectorPassDeadline
            )
        }

        /// 1.64 (SEN-1): what `AppState.applySignedOutState` does to the flag
        /// when the user signs out.
        func clearLoadingAsTheSignOutDoes() {
            isLoading = false
        }

        private func answersIfSignedIn() -> Bool {
            questions += 1
            if questions == signsOutAfterQuestion {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.isSignedIn = false } }
            }
            return isSignedIn
        }

        func callbacks() -> DataRefreshManager.Callbacks {
            DataRefreshManager.Callbacks(
                isAuthenticated: { [weak self] in self?.answersIfSignedIn() ?? false },
                setLoading: { [weak self] isLoading in
                    self?.loading.append(isLoading)
                    self?.isLoading = isLoading
                },
                setLastError: { _ in },
                setServerOnline: { _ in },
                applyPayload: { [weak self] in
                    self?.payloads.append($0)
                    if self?.isSignedIn == false { self?.payloadsAfterSignOut += 1 }
                },
                sendNotification: { _ in },
                afterRefresh: {},
                handleTokenExpired: { [weak self] _ in self?.signOuts += 1 },
                activeSuppressedAlertIDs: { [] },
                setNeedsFolderAccess: { @MainActor [weak self] in self?.folderFlags.append($0) },
                setScanVerdict: { @MainActor [weak self] in self?.statusEvents.append(.scan($0)) },
                publishScanFirst: { [weak self] in
                    self?.publishedScans.append($0)
                    self?.onScanPublished()
                },
                setCollectorOutcomes: { [weak self] _ in
                    self?.outcomePublications += 1
                    self?.statusEvents.append(.outcomes)
                }
            )
        }

        func refresh(_ context: DataRefreshManager.Context) async {
            await manager.refreshAll(context: context, callbacks: callbacks())
        }

        var uploads: [String] { uploadLog.calls }

        /// The reasons logged, one per refresh, in order.
        var reasons: [UploadOutcome.Reason] {
            box.lines.compactMap { line in
                line.split(separator: " ").first { $0.hasPrefix("outcome=") }
                    .flatMap { UploadOutcome.Reason(rawValue: String($0.dropFirst("outcome=".count))) }
            }
        }

        var routes: [String] {
            box.lines.compactMap { line in
                line.split(separator: " ").first { $0.hasPrefix("route=") }.map { String($0.dropFirst(6)) }
            }
        }

        /// The outcomes, rebuilt from the log for the cases whose numbers
        /// matter. Every line must be one of these or a test fails.
        var outcomes: [UploadOutcome] {
            box.lines.map { line in
                let fields = Dictionary(
                    line.split(separator: " ").compactMap { pair -> (String, String)? in
                        let parts = pair.split(separator: "=", maxSplits: 1)
                        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
                    },
                    uniquingKeysWith: { first, _ in first })
                let status = fields["status"].flatMap(Int.init)
                switch UploadOutcome.Reason(rawValue: fields["outcome"] ?? "") {
                case .uploaded?:
                    return .uploaded(rows: Int(fields["rows"] ?? "") ?? -1, status: status ?? -1,
                                     afterTokenRefresh: fields["token_refreshed"] == "1")
                case .rejected?: return .rejected(status: status ?? -1)
                case .cloudReadFailed?: return .cloudReadFailed(status: status)
                case .refreshInFlight?, .refreshStuck?:
                    return .refreshInFlight(seconds: fields["in_flight_s"].flatMap(Int.init))
                case .unauthorizedAfterRetry?: return .unauthorized(afterRetry: true)
                case .unauthorized?: return .unauthorized(afterRetry: false)
                default:
                    XCTFail("rebuild not written for: \(line)")
                    return .cancelled
                }
            }
        }
    }
}

/// 1.65 (A4): whether each of a refresh's two quota uploads arrived, and what
/// happens while they are out.
final class QuotaAnswers: @unchecked Sendable {
    var legacy: Bool
    var accounts: Bool
    var whileOut: @MainActor () -> Void = {}

    init(legacy: Bool = false, accounts: Bool = false) {
        self.legacy = legacy
        self.accounts = accounts
    }
}

final class LineBox: @unchecked Sendable {
    var lines: [String] = []
}

/// A stand-in for `systemUptime` that moves only when told.
final class AwakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    init(start: TimeInterval) { current = start }
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}

/// Which uploads the runtime was asked for, and how often it read the logs.
final class UploadCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    private var scanCount = 0

    func noteScan() { lock.lock(); scanCount += 1; lock.unlock() }
    var scans: Int { lock.lock(); defer { lock.unlock() }; return scanCount }

    func append(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        stored.append(name)
    }

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

/// Holds the collector pass until opened, and says when it got there.
actor RefreshOutcomeGate {
    private var entered = false
    private var isOpen = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func open() {
        isOpen = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

extension DataRefreshManager.LocalRefreshRuntime {
    /// Touches nothing on this Mac: the scan returns `costEntries`, the folder
    /// check answers `unreadableLogs`, the upload answers `upload`.
    static func outcomeTest(
        costEntries: [CostUsageScanResult.DailyEntry] = [],
        unreadableLogs: Set<String> = [],
        upload: UploadOutcome = .uploaded(rows: 1, status: 200, afterTokenRefresh: false),
        uploadLog: UploadCallLog = UploadCallLog(),
        collectorGate: RefreshOutcomeGate? = nil,
        passProbe: PassProbe? = nil,
        scanGate: RefreshOutcomeGate? = nil,
        quotas: QuotaAnswers = QuotaAnswers(),
        pass: AccountCollectorPass = .empty,
        helperSnapshot: HelperCollectorSnapshot = .empty,
        emptyAntigravityLimits: @escaping @Sendable (APIAuthorizationLease) async -> APIClient.AntigravityRowAnswer
            = { _ in .noneThere },
        syncLegacyQuotas: (@Sendable ([CollectorResult], APIAuthorizationLease) async -> Bool)? = nil,
        syncAccountQuotas: (@Sendable ([ProviderAccountUsage], APIAuthorizationLease) async -> Bool)? = nil,
        isSandboxed: Bool = false
    ) -> Self {
        Self(
            prepareCredentials: {},
            collectAccountPass: { _ in
                if let passProbe { await passProbe.run(interaction: RefreshInteraction.current) }
                if let collectorGate { await collectorGate.wait() }
                return pass
            },
            readHelperSnapshot: { _ in helperSnapshot },
            scanLocal: {
                LocalScanResult(sessions: [], providers: [], totalUsage: 0, activeSessionCount: 0)
            },
            scanCostUsage: {
                uploadLog.noteScan()
                if let scanGate { await scanGate.wait() }
                return CostUsageScanResult(entries: costEntries)
            },
            logProvidersWithoutAccess: { unreadableLogs },
            syncLegacyQuotas: { results, lease in
                if let syncLegacyQuotas { return await syncLegacyQuotas(results, lease) }
                await quotas.whileOut()
                return quotas.legacy
            },
            syncDailyUsage: { _, _ in
                uploadLog.append("syncDailyUsage")
                return upload
            },
            syncAccountQuotas: { accounts, lease in
                if let syncAccountQuotas { return await syncAccountQuotas(accounts, lease) }
                return quotas.accounts
            },
            emptyAntigravityLimits: emptyAntigravityLimits,
            isSandboxed: { isSandboxed },
            recordLocalHistory: { _, _, _ in }
        )
    }
}
#endif
