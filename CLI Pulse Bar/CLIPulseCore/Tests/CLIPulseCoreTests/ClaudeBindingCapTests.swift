#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// Claude refuses every request once its week is used up, as Codex does, and
/// went on reading its 5-hour window: "60% left" on the card, in the menu bar,
/// in the widgets and on the Watch (`QuotaBindingCap`).
final class ClaudeBindingCapTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let hour: TimeInterval = 3600
    private let day: TimeInterval = 86_400

    private func stamp(_ seconds: TimeInterval) -> String {
        sharedISO8601Formatter.string(from: now.addingTimeInterval(seconds))
    }

    private var sessionReset: String { stamp(2 * hour) }
    private var weekReset: String { stamp(3 * day) }

    /// The rows as this app writes them, by the builder that names them.
    private func claude(
        session: Int? = 40, week: Int?, sessionReset: String? = nil, weekReset: String?,
        scoped: [ClaudeUsageLimits.Scoped] = []
    ) -> ProviderUsage {
        ClaudeResultBuilder.build(from: ClaudeSnapshot(
            sessionUsed: session, weeklyUsed: week, sessionReset: sessionReset ?? self.sessionReset, weeklyReset: weekReset,
            sourceLabel: "oauth", scopedWeekly: scoped)).usage
    }

    /// The rows as the Companion uploads them, without a length. The 5-hour
    /// window's reset is the one it reads from "resets in 45m".
    private func companion(week: Int, weekReset: String?, besides other: [TierDTO] = []) -> ProviderUsage {
        let reset = stamp(45 * hour)
        return ProviderUsage(
            provider: ProviderKind.claude.rawValue, today_usage: 40, week_usage: week,
            estimated_cost_today: 0, estimated_cost_week: 0, cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: 100, remaining: 60, reset_time: reset,
            tiers: [TierDTO(name: "5h Window", quota: 100, remaining: 60, reset_time: reset),
                    TierDTO(name: "Weekly", quota: 100, remaining: 100 - week, reset_time: weekReset)] + other,
            status_text: "40% used", trend: [], recent_sessions: [], recent_errors: [])
    }

    private func shown(_ usage: ProviderUsage) -> ProviderUsage {
        QuotaBindingCap.projectedForDisplay(usage, now: now)
    }

    private func assertAsWritten(_ raw: ProviderUsage, _ message: String = "", line: UInt = #line) {
        let shown = shown(raw)
        XCTAssertEqual(shown.tiers, raw.tiers, message, line: line)
        XCTAssertEqual(shown.remaining, raw.remaining, message, line: line)
        XCTAssertEqual(shown.reset_time, raw.reset_time, message, line: line)
        XCTAssertEqual(shown.status_text, raw.status_text, message, line: line)
    }

    // MARK: - The week is used up

    func testAUsedUpWeekCapsTheFiveHourWindowAndTheHeadline() {
        let raw = claude(week: 100, weekReset: weekReset)
        XCTAssertEqual([raw.remaining, raw.tiers[0].remaining, raw.tiers[1].remaining], [60, 60, 0], "control")
        let shown = shown(raw)
        XCTAssertEqual(shown.remaining, 0)
        XCTAssertEqual(shown.reset_time, weekReset)
        XCTAssertEqual(shown.status_text, "100% used")
        // The row's role stays as it was written: none.
        XCTAssertEqual(shown.tiers, [
            TierDTO(name: "5h Window", quota: 100, remaining: 0, reset_time: weekReset, windowMinutes: 300),
            raw.tiers[1],
        ])
        XCTAssertEqual(WatchRingMath.fiveHourTier(shown)?.remaining, 0)
    }

    func testAnAccountOfItsOwnIsCappedToo() {
        let raw = claude(week: 100, weekReset: weekReset)
        let account = ProviderAccountUsage(
            id: UUID(), provider: .claude, accountLabel: "Work",
            planEvidence: ProviderPlanEvidence(
                rawValue: "max", displayValue: "Max", source: .providerAPI, confidence: .high, observedAt: now),
            quota: raw.quota, remaining: raw.remaining, tiers: raw.tiers, resetTime: raw.reset_time,
            observedAt: stamp(0), sourceDeviceID: nil, statusText: raw.status_text)
        let shown = QuotaBindingCap.projectedForDisplay([account], now: now)[0]
        XCTAssertEqual(shown.tiers.map(\.remaining), [0, 0])
        XCTAssertEqual(shown.remaining, 0)
        XCTAssertEqual(shown.resetTime, weekReset)
        XCTAssertEqual(shown.statusText, "100% used")
    }

    /// With both used up, whatever comes back last. Never a reset it cannot know.
    func testTheResetIsTheOneThatUnblocksLast() {
        let sessionLast = stamp(4 * hour)
        XCTAssertEqual(shown(claude(session: 100, week: 100, sessionReset: sessionLast, weekReset: stamp(hour))).reset_time,
                       sessionLast)
        let unknown = shown(claude(week: 100, weekReset: nil))
        XCTAssertEqual(unknown.tiers.map(\.remaining), [0, 0])
        XCTAssertEqual(unknown.remaining, 0)
        XCTAssertNil(unknown.reset_time)
        XCTAssertNil(unknown.tiers[0].reset_time)
    }

    /// The Watch projects again what the iPhone has projected.
    func testProjectingTwiceChangesNothing() {
        for raw in [claude(week: 100, weekReset: weekReset), companion(week: 100, weekReset: weekReset)] {
            let once = shown(raw)
            XCTAssertEqual(once.remaining, 0, "control")
            assertAsWritten(once)
        }
    }

    // MARK: - Nothing else changes

    func testAWeekWithRoomLeavesEveryRowAsWritten() {
        assertAsWritten(claude(week: 70, weekReset: weekReset))
        assertAsWritten(companion(week: 70, weekReset: weekReset))
        assertAsWritten(claude(week: 100, weekReset: stamp(-hour)), "its reset has passed")
        assertAsWritten(claude(session: nil, week: 100, weekReset: weekReset), "no 5-hour window: the headline is the week")
    }

    /// One model's week, or a limit of another kind, stops only itself.
    func testNoOtherLimitCapsOrIsChanged() {
        let names = ["Opus (Weekly)", "Sonnet (Weekly)", "Opus only", "Sonnet only", "Daily Routines", "Designs", "Extra Usage"]
        for name in names {
            let other = TierDTO(name: name, quota: 100, remaining: 0, reset_time: weekReset)
            assertAsWritten(companion(week: 70, weekReset: weekReset, besides: [other]), name)
            XCTAssertEqual(shown(companion(week: 100, weekReset: weekReset, besides: [other])).tiers.last, other)
        }
        let fable = ClaudeUsageLimits.Scoped(modelName: "Fable", used: 100, resetsAt: weekReset)
        let raw = claude(week: 70, weekReset: weekReset, scoped: [fable])
        XCTAssertEqual(raw.tiers.last?.name, "Fable only", "control")
        assertAsWritten(raw)
    }

    /// A 5-hour window that says it resets in 45 hours is still that, not the
    /// week, as an older Codex row's would be.
    func testACompanionRowIsReadByItsNameNotByItsReset() {
        let room = shown(companion(week: 70, weekReset: weekReset))
        XCTAssertEqual(WatchRingMath.weeklyTier(room)?.name, "Weekly")
        XCTAssertEqual(WatchRingMath.fiveHourTier(room)?.name, "5h Window")
        let used = shown(companion(week: 100, weekReset: weekReset))
        XCTAssertEqual(used.tiers.map(\.remaining), [0, 0])
        XCTAssertEqual(used.reset_time, weekReset)
    }

    /// The empty 5-hour bar has the week's reset, and no week's pace mark.
    func testACappedRowWithoutALengthGetsNoPaceMark() {
        let capped = shown(companion(week: 100, weekReset: stamp(day))).tiers[0]
        XCTAssertEqual(capped.reset_time, stamp(day), "control")
        XCTAssertNil(QuotaBarMarkers.expectedPaceFraction(tier: capped, now: now))
    }

    // MARK: - Where it shows, and where it must not

    @MainActor
    func testTheMenuBarReadsTheCappedHeadline() {
        let saved = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("ja")
        defer { LocaleOverrideStore.shared.set(saved) }
        let top = shown(claude(week: 100, weekReset: weekReset))
        func readout(_ mode: MenuBarDisplayMode) -> MenuBarReadout {
            MenuBarReadout.resolve(isSignedIn: true, unresolvedAlertCount: 0, mode: mode, mostUsedProvider: top, now: now)
        }
        XCTAssertEqual(readout(.percent).visibleText, "0%")
        XCTAssertEqual(readout(.percent).accessibilityLabel(serverOnline: true), "CLI\u{00A0}Pulse、Claude、残り 0%")
        // No pace with nothing left: the share used.
        XCTAssertEqual(readout(.pace), .percentUsed(provider: "Claude", percent: 100))
        XCTAssertEqual(readout(.pace).iconName(serverOnline: true), ProviderKind.claude.iconName)
    }

    /// The quota warnings go by what was read: one for the week, none for a
    /// 5-hour window that has room.
    func testTheQuotaWarningsAreAboutTheWeekAlone() {
        func warned(_ usage: ProviderUsage) -> [String] {
            AlertGenerator.evaluateQuotaAlerts(providers: [usage], thresholds: [80, 95], now: now).compactMap { $0["id"] as? String }
        }
        let raw = claude(week: 100, weekReset: weekReset)
        XCTAssertEqual(warned(raw), ["quota-Claude-Weekly-95"])
        XCTAssertEqual(warned(shown(raw)).count, 2, "control: the card's rows would warn twice")
    }
}
#endif
