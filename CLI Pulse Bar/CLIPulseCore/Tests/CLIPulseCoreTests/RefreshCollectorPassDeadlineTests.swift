// 1.64 (SEN-1): a refresh waits for its collector pass at most
// `collectorPassDeadline`, starts no pass while an abandoned one runs, and a
// refresh a sign-out cancelled does not clear the loading flag of the one
// after it.
//
// On 2026-12-01 one step of a pass blocked on a keychain dialog nobody
// answered. The refresh awaited the pass with no limit and held `isLoading`
// for 1 h 57 min: every timer tick and helper notice was skipped, and nothing
// uploaded. Each case drives a real `refreshAll` through the harness of
// `RefreshUploadOutcomeTests`, with a pass that never returns, returns late,
// or sleeps until cancelled. Every wait in a test is bounded, and every gate
// is opened before the test ends.
//
// macOS-gated: the local route and the upload are macOS-only.

#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

@MainActor
final class RefreshCollectorPassDeadlineTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UploadOutcomeStubProtocol.reset()
    }

    override func tearDown() {
        UploadOutcomeStubProtocol.reset()
        super.tearDown()
    }

    private static let rows: [CostUsageScanResult.DailyEntry] = [
        .init(date: "2026-12-01", provider: "Codex", model: "gpt-5.5",
              inputTokens: 10, cachedTokens: 0, outputTokens: 1, costUSD: 0.01),
    ]

    private static let uploaded = UploadOutcome.uploaded(rows: 1, status: 200, afterTokenRefresh: false)

    /// A signed-in Mac's local route (`isPaired: false`), or its cloud route.
    /// `providers`: what is on screen. With nothing there the log scan runs
    /// beside the pass (1.65), not after it.
    private func context(
        cloud: Bool = false, isLoading: Bool = false, providers: [ProviderUsage] = []
    ) -> DataRefreshManager.Context {
        RefreshUploadOutcomeTests.context(
            isAuthenticated: true, isPaired: cloud, isLoading: isLoading, providers: providers)
    }

    private static let onScreen = DataRefreshManager.scanBackedProviders(
        scan: CostUsageScanResult(entries: [
            .init(date: DateRange.ymd(Date()), provider: "Codex", model: "gpt-5.5",
                  inputTokens: 10, cachedTokens: 0, outputTokens: 1, costUSD: 0.01),
        ]), excluding: [], enabledKinds: [.codex], now: Date())

    /// Runs `body` and fails, instead of hanging, when it has not returned
    /// within `timeout` seconds.
    private func bounded(
        _ name: String,
        timeout: TimeInterval = 5,
        _ body: @escaping @MainActor () async -> Void
    ) async {
        let done = expectation(description: name)
        Task { @MainActor in
            await body()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: timeout)
    }

    /// Polls `condition` on the main actor for up to `timeout` seconds.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    // MARK: - The deadline

    func testAPassThatNeverReturns_letsGoOfLoadingAtItsDeadline_andTheRefreshStillUploads() async {
        for cloud in [false, true] {
            if cloud { RefreshUploadOutcomeTests.answerCloudReads() }
            let gate = RefreshOutcomeGate()
            let harness = await RefreshUploadOutcomeTests.Harness(
                costEntries: Self.rows, collectorGate: gate, collectorPassDeadline: 0.3)
            let route = cloud ? "cloud" : "local"

            await bounded("\(route) refresh") { await harness.refresh(self.context(cloud: cloud)) }

            XCTAssertEqual(harness.routes, [route])
            XCTAssertEqual(harness.outcomes, [Self.uploaded], route)
            XCTAssertEqual(harness.uploads, ["syncDailyUsage"], route)
            XCTAssertEqual(harness.loading, [true, false], "\(route): the refresh kept loading")
            XCTAssertEqual(harness.outcomePublications, 0,
                           "\(route): a refresh without its pass published outcomes, which blanks every row")
            XCTAssertTrue(harness.manager.collectorPassInFlight, "\(route): control: the pass has not returned")
            await gate.open()
        }
    }

    func testWhileAnAbandonedPassRuns_noRefreshStartsAnother() async {
        let gate = RefreshOutcomeGate()
        let probe = PassProbe(hold: .gate(gate))
        let harness = await RefreshUploadOutcomeTests.Harness(
            costEntries: Self.rows, collectorPassDeadline: 0.3, passProbe: probe)

        await bounded("first refresh") { await harness.refresh(self.context()) }
        await bounded("second refresh") { await harness.refresh(self.context()) }
        let callsWhileStuck = await probe.calls
        XCTAssertEqual(callsWhileStuck, 1, "a second pass started while the first had not returned")
        XCTAssertEqual(harness.uploads, ["syncDailyUsage", "syncDailyUsage"], "a refresh without its pass did not upload")
        XCTAssertEqual(harness.outcomePublications, 0)

        await gate.open()
        let returned = await waitUntil { !harness.manager.collectorPassInFlight }
        XCTAssertTrue(returned, "the pass returned and the flag stayed set")

        await bounded("third refresh") { await harness.refresh(self.context()) }
        let callsAfter = await probe.calls
        XCTAssertEqual(callsAfter, 2, "no pass started once the abandoned one had returned")
        XCTAssertEqual(harness.outcomePublications, 1)
    }

    /// 1.65: nobody looked, so "No AI tools detected" would be a guess, beside
    /// the rows of the last pass that did.
    func testARefreshWithoutItsPassDoesNotSayThatToolsAreMissing() async {
        let gate = RefreshOutcomeGate()
        let harness = await RefreshUploadOutcomeTests.Harness(collectorGate: gate, collectorPassDeadline: 0.3)
        await bounded("local refresh") { await harness.refresh(self.context()) }
        XCTAssertEqual(harness.payloads.map(\.dashboard.risk_signals), [[]])
        await gate.open()
    }

    /// 1.67: a refresh without its pass goes by what the last pass said. The
    /// card of a Codex that waits for its sign-in stays, without the limits of
    /// its last good read that have reset since. 1.68: those raise no alert on
    /// any card.
    func testAWaitingCodexKeepsItsCardWithoutThePass() async throws {
        let configs = [ProviderConfig(kind: .codex)]
        let reset = sharedISO8601Formatter.string(from: Date().addingTimeInterval(-3600))
        let summary = #"[{"provider":"Codex","quota":100,"remaining":2,"reset_time":"\#(reset)","#
            + #""tiers":[{"name":"5h Window","quota":100,"remaining":2,"reset_time":"\#(reset)"}]}]"#

        for (cloud, outcomes) in [(false, [:]), (false, [.codex: .notReady(.loginExpired)]),
                                  (true, [:]), (true, [.codex: .notReady(.loginExpired)])]
            as [(Bool, [ProviderKind: CollectorOutcome])] {
            if cloud { RefreshUploadOutcomeTests.answerCloudReads(providerSummary: summary) }
            let gate = RefreshOutcomeGate()
            let harness = await RefreshUploadOutcomeTests.Harness(collectorGate: gate, collectorPassDeadline: 0.3)
            var context = RefreshUploadOutcomeTests.context(isAuthenticated: true, isPaired: cloud, configs: configs)
            context.collectorOutcomes = outcomes
            await bounded("refresh") { await harness.refresh(context) }

            let what = "cloud: \(cloud), \(outcomes)"
            let payload = try XCTUnwrap(harness.payloads.last, what)
            XCTAssertEqual(harness.outcomePublications, 0, "control: the pass came back")
            if outcomes.isEmpty {
                // Controls: nothing is known, so nothing is kept or left out.
                XCTAssertEqual(payload.providers.map(\.remaining), cloud ? [2] : [], what)
                XCTAssertEqual(payload.providers.map { $0.tiers.map(\.name) }, cloud ? [["5h Window"]] : [], what)
            } else {
                XCTAssertEqual(payload.providers.map(\.provider), ["Codex"], what)
                XCTAssertEqual(payload.providers.map(\.quota), [nil], what)
                XCTAssertEqual(payload.providers.map { $0.tiers.map(\.name) }, [[]], what)
            }
            XCTAssertTrue(payload.alerts.isEmpty, "\(what): an alert about a limit that has reset")
            await gate.open()
        }
    }

    /// 1.67: the account's own row, too, where the server sends one: it still
    /// has the limits a paired Mac uploaded while the sign-in worked.
    func testAWaitingCodexAccountLosesTheLimitsThatHaveReset() async throws {
        let account = UUID()
        func time(_ hours: Double) -> String {
            sharedISO8601Formatter.string(from: Date().addingTimeInterval(hours * 3600))
        }
        let accounts = #"[{"provider":"Codex","accounts":[{"id":"\#(account)","provider":"Codex","#
            + #""quota":100,"remaining":2,"reset_time":"\#(time(-1))","observed_at":"\#(time(-6))","tiers":["#
            + #"{"name":"5h Window","quota":100,"remaining":2,"reset_time":"\#(time(-1))"},"#
            + #"{"name":"Weekly","quota":100,"remaining":60,"reset_time":"\#(time(30))"}]}]}]"#
        RefreshUploadOutcomeTests.answerCloudReads(accountSummary: accounts)

        for waiting in [false, true] {
            let gate = RefreshOutcomeGate()
            let harness = await RefreshUploadOutcomeTests.Harness(
                collectorGate: gate, collectorPassDeadline: 0.3, readsAccounts: true)
            var context = RefreshUploadOutcomeTests.context(
                isAuthenticated: true, isPaired: true, configs: [ProviderConfig(kind: .codex, accountID: account)])
            context.collectorOutcomes = waiting ? [.codex: .notReady(.loginExpired)] : [:]
            await bounded("refresh") { await harness.refresh(context) }

            let row = try XCTUnwrap(harness.payloads.last?.providerAccounts.first, "waiting: \(waiting)")
            XCTAssertEqual(row.id, account)
            XCTAssertEqual(row.tiers.map(\.name), waiting ? ["Weekly"] : ["5h Window", "Weekly"])
            // What "Most constrained" goes by.
            XCTAssertEqual(ProviderState.remainingFraction(for: row), waiting ? 0.6 : 0.02)
            await gate.open()
        }
    }

    func testAPassThatReturnsInTime_isUsed() async {
        let gate = RefreshOutcomeGate()
        let harness = await RefreshUploadOutcomeTests.Harness(
            costEntries: Self.rows, collectorGate: gate, collectorPassDeadline: 5)
        Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            await gate.open()
        }

        await bounded("refresh") { await harness.refresh(self.context()) }

        XCTAssertEqual(harness.outcomes, [Self.uploaded])
        XCTAssertEqual(harness.outcomePublications, 1, "a pass that came back in time was not used")
        XCTAssertFalse(harness.manager.collectorPassInFlight)
    }

    func testThePassCarriesTheRefreshInteraction() async {
        let probe = PassProbe(hold: .atOnce)
        let harness = await RefreshUploadOutcomeTests.Harness(passProbe: probe)

        await harness.manager.requestRefresh(.userInitiated) { await harness.refresh(self.context()) }.value
        await harness.manager.requestRefresh { await harness.refresh(self.context()) }.value

        let seen = await probe.interactions
        XCTAssertEqual(seen, [.userInitiated, .background],
                       "the pass lost the refresh's interaction: a keychain read there could not tell Refresh from a tick")
    }

    // MARK: - Cancellation

    func testCancellingTheRefresh_cancelsItsPass() async {
        let probe = PassProbe(hold: .sleep(30))
        let harness = await RefreshUploadOutcomeTests.Harness(collectorPassDeadline: 60, passProbe: probe)
        let refresh = harness.manager.requestRefresh { await harness.refresh(self.context()) }
        await bounded("the pass started") { await probe.waitUntilEntered() }

        let start = Date()
        harness.manager.cancelInFlightRefresh()
        await bounded("the cancelled refresh") { await refresh.value }

        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the pass was not told the refresh was cancelled")
        XCTAssertEqual(harness.reasons, [.cancelled])
        let sawCancellation = await probe.sawCancellation
        XCTAssertTrue(sawCancellation)
    }

    /// 1.65: a refresh cancelled in its pass leaves its early log scan behind.
    /// The next one waits for that scan instead of reading the same logs beside
    /// it; once it has returned, a refresh reads them again.
    func testTheEarlyScanOfACancelledRefreshIsNotReadASecondTime() async {
        for cloud in [false, true] {
            if cloud { RefreshUploadOutcomeTests.answerCloudReads() }
            let route = cloud ? "cloud" : "local"
            let scanGate = RefreshOutcomeGate()
            let probe = PassProbe(hold: .sleep(30))
            let harness = await RefreshUploadOutcomeTests.Harness(
                costEntries: Self.rows, passProbe: probe, scanGate: scanGate)

            let first = harness.manager.requestRefresh { await harness.refresh(self.context(cloud: cloud)) }
            await bounded("\(route): the first scan and pass") {
                await scanGate.waitUntilEntered()
                await probe.waitUntilEntered()
            }
            harness.manager.cancelInFlightRefresh()
            await bounded("\(route): the cancelled refresh") { await first.value }
            XCTAssertEqual(harness.publishedScans.count, 0, "\(route): control: the scan is still reading")

            let second = harness.manager.requestRefresh { await harness.refresh(self.context(cloud: cloud)) }
            await bounded("\(route): the second pass") {
                while await probe.calls < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
            }
            await scanGate.open()
            let shown = await waitUntil { harness.publishedScans.count == 2 }
            XCTAssertTrue(shown, "\(route): a refresh did not show the scan it waited for")
            XCTAssertEqual(harness.uploadLog.scans, 1, "\(route): two refreshes read the same logs side by side")
            harness.manager.cancelInFlightRefresh()
            await bounded("\(route): the second refresh") { await second.value }

            let third = harness.manager.requestRefresh { await harness.refresh(self.context(cloud: cloud)) }
            let readAgain = await waitUntil { harness.uploadLog.scans == 2 }
            XCTAssertTrue(readAgain, "\(route): a scan that had returned was shown again as a new one")
            harness.manager.cancelInFlightRefresh()
            await bounded("\(route): the third refresh") { await third.value }
        }
    }

    /// As today: a refresh a newer request cancels holds `isLoading` while its
    /// pass winds down, so the next tick is skipped rather than run with no pass.
    /// Now that wait has an end. A deadline of 1 s leaves the check at 100 ms
    /// room on a loaded runner.
    func testACancelledRefresh_keepsLoadingUntilItsPassReturns_atMostTheDeadline() async {
        let gate = RefreshOutcomeGate()
        let harness = await RefreshUploadOutcomeTests.Harness(collectorGate: gate, collectorPassDeadline: 1.0)
        let start = Date()
        let refresh = harness.manager.requestRefresh { await harness.refresh(self.context()) }
        await bounded("the pass started") { await gate.waitUntilEntered() }

        // What `requestRefresh` does to the refresh in flight when a newer one comes.
        refresh.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(harness.loading, [true], "the cancelled refresh let go before its pass returned")

        await bounded("the cancelled refresh") { await refresh.value }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.8, "the refresh did not wait for its pass")
        XCTAssertLessThan(elapsed, 3, "the refresh waited past its deadline")
        XCTAssertEqual(harness.reasons, [.cancelled])
        XCTAssertEqual(harness.loading.last, false)
        await gate.open()
    }

    /// A sign-out cancels the refresh in flight and clears the flag itself
    /// (`AuthManager.signOut`, `applySignedOutState`). The cancelled refresh
    /// still waits for its pass, up to the deadline; when it wakes, the flag
    /// may belong to the refresh after signing in again, and is not its to clear.
    func testASignOutDuringAStuckPass_doesNotLetTheOldRefreshClearTheNewOnesLoading() async {
        let passGate = RefreshOutcomeGate()
        let scanGate = RefreshOutcomeGate()
        let harness = await RefreshUploadOutcomeTests.Harness(
            costEntries: Self.rows, collectorGate: passGate, collectorPassDeadline: 0.5, scanGate: scanGate)

        XCTAssertFalse(Self.onScreen.isEmpty, "control: the scan must come after the pass here")
        // A: its pass never returns.
        let old = harness.manager.requestRefresh { await harness.refresh(self.context(providers: Self.onScreen)) }
        await bounded("A's pass started") { await passGate.waitUntilEntered() }

        // The sign-out.
        harness.manager.cancelInFlightRefresh()
        harness.clearLoadingAsTheSignOutDoes()

        // B: signed in again. A's pass is still running, so B runs without
        // one, and is held in its scan.
        let new = Task { @MainActor in await harness.refresh(self.context(isLoading: harness.isLoading, providers: Self.onScreen)) }
        await bounded("B reached its scan") { await scanGate.waitUntilEntered() }
        XCTAssertTrue(harness.isLoading, "control: B holds the flag")

        // A reaches its deadline and ends.
        await bounded("the cancelled refresh") { await old.value }
        XCTAssertTrue(harness.isLoading, "the cancelled refresh cleared the flag of the refresh after it")

        // A tick now is skipped behind B, not run beside it. Bounded: run
        // beside it, it would wait at the scan gate.
        await bounded("a tick behind B") { await harness.refresh(self.context(isLoading: harness.isLoading, providers: Self.onScreen)) }

        await scanGate.open()
        await bounded("the new refresh") { await new.value }
        XCTAssertFalse(harness.isLoading, "B did not let go of the flag it holds")
        XCTAssertEqual(harness.reasons, [.cancelled, .refreshInFlight, .uploaded])
        await passGate.open()
    }

    // MARK: - The numbers

    func testTheDeadlineSitsUnderTheStuckAge_andAboveTwoDialogWaits() {
        XCTAssertLessThanOrEqual(DataRefreshManager.defaultCollectorPassDeadline * 2,
                                 Double(UploadOutcome.stuckRefreshSeconds),
                                 "a refresh cut off at the deadline would first be reported as stuck")
        XCTAssertLessThan(KeychainDialogGate.refreshWait * 2 + 60, DataRefreshManager.defaultCollectorPassDeadline,
                          "a manual refresh with a Claude and a Chrome dialog would not fit in the deadline")
    }
}

/// 1.64 (SEN-1): what a collector pass saw, and how it ends: at once, at a
/// `RefreshOutcomeGate`, or after a sleep that ends early when the pass is
/// cancelled.
actor PassProbe {
    enum Hold: Sendable {
        case atOnce
        case gate(RefreshOutcomeGate)
        case sleep(TimeInterval)
    }

    private let hold: Hold
    /// `RefreshInteraction.current` in each pass, in order.
    private(set) var interactions: [RefreshInteraction] = []
    /// Whether a pass's sleep ended because the pass was cancelled.
    private(set) var sawCancellation = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    init(hold: Hold) {
        self.hold = hold
    }

    var calls: Int { interactions.count }

    /// The pass: notes `interaction`, then holds as told.
    func run(interaction: RefreshInteraction) async {
        interactions.append(interaction)
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        switch hold {
        case .atOnce:
            break
        case .gate(let gate):
            await gate.wait()
        case .sleep(let seconds):
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                sawCancellation = true
            }
        }
    }

    func waitUntilEntered() async {
        guard interactions.isEmpty else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
}
#endif
