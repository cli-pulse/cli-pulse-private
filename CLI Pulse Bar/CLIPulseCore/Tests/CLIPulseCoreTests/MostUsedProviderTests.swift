// Whose quota the menu bar shows: the provider used most, not the one closest
// to its limit.
import XCTest
@testable import CLIPulseCore

final class MostUsedProviderTests: XCTestCase {
    private func row(
        _ kind: ProviderKind, left: Int?, quota: Int? = 100, week: Double = 0, status: String = "Estimated",
        reset: String? = nil, tiers: [TierDTO] = []
    ) -> ProviderUsage {
        ProviderUsage(
            provider: kind.rawValue,
            today_usage: 0, week_usage: 0,
            estimated_cost_today: 0, estimated_cost_week: week,
            cost_status_today: status, cost_status_week: status,
            quota: quota, remaining: left, reset_time: reset, tiers: tiers,
            status_text: "", trend: [], recent_sessions: [], recent_errors: [])
    }

    private func mostUsed(
        _ rows: [ProviderUsage], _ costs: [(provider: String, cost: Double)] = [], needsQuota: Bool = true
    ) -> String? {
        AppState.mostUsed(among: rows, thirtyDayCosts: costs, needsQuota: needsQuota)?.provider
    }

    private func shown(_ row: ProviderUsage, _ mode: MenuBarDisplayMode = .percent) -> String {
        MenuBarReadout.resolve(
            isSignedIn: true, unresolvedAlertCount: 0, mode: mode, mostUsedProvider: row).visibleText
    }

    /// The reported case: Codex near its limit, but Claude used far more.
    func testTheHighestCostWinsOverTheHighestShareUsed() {
        let rows = [row(.codex, left: 8, week: 10), row(.claude, left: 60, week: 80)]
        XCTAssertEqual(mostUsed(rows, [("Codex", 40), ("Claude", 300)]), "Claude")
        XCTAssertEqual(mostUsed(rows.reversed(), [("Claude", 300), ("Codex", 40)]), "Claude")
        // Without costs, or with equal ones, the share used decides, as before 1.67.
        XCTAssertEqual(mostUsed(rows), "Codex")
        XCTAssertEqual(mostUsed(rows, [("Codex", 40), ("Claude", 40)]), "Codex")
        XCTAssertNil(mostUsed([]))
    }

    /// A week's cost ranks by where it comes from no longer: a total its vendor
    /// names (all OpenRouter was ever paid) is in no row since 1.68, so an
    /// "Exact" cost is a week's like any other.
    func testACostCountsWhateverItsStatus() {
        let rows = [row(.openRouter, left: 10, week: 90, status: "Exact"), row(.claude, left: 60, week: 80)]
        let costs: [(provider: String, cost: Double)] = [("OpenRouter", 387), ("Claude", 300)]
        XCTAssertEqual(mostUsed(rows, costs), "OpenRouter")
        // The row as it is now: its week is empty, and so are its 30 days.
        let cleared = row(.openRouter, left: 10, status: "Unavailable")
        XCTAssertEqual(mostUsed([cleared, rows[1]], [("Claude", 300)]), "Claude")
        XCTAssertEqual(mostUsed([cleared, rows[1]], [("Claude", 300)], needsQuota: false), "Claude")
    }

    /// A tool nobody used this week does not keep the menu bar for its old cost,
    /// also when the one used now has no cost estimate.
    func testAToolLeftAWeekAgoGoes() {
        let left = row(.claude, left: 100, reset: "2026-12-25T00:00:00Z")
        XCTAssertEqual(mostUsed([left, row(.gemini, left: 10)], [("Claude", 5)]), "Gemini")
        XCTAssertEqual(mostUsed([left, row(.codex, left: 90, week: 1)], [("Claude", 500), ("Codex", 1)]), "Codex")
        // Nobody used anything: the one used most before.
        let codex = row(.codex, left: 100, reset: "2026-12-25T00:00:00Z")
        XCTAssertEqual(mostUsed([codex, left], [("Claude", 5), ("Codex", 1)]), "Claude")
    }

    /// Right after its reset the most used provider is at 0% used, which used to
    /// give the menu bar to another one, or blank it when all were at 0%.
    func testAFullLimitIsShown() {
        let window = TierDTO(name: "5h Window", quota: 100, remaining: 100, reset_time: nil, role: .primary)
        let claude = row(.claude, left: 100, week: 80, tiers: [window])
        XCTAssertEqual(mostUsed([row(.codex, left: 8, week: 1), claude], [("Claude", 300), ("Codex", 40)]), "Claude")
        XCTAssertEqual(shown(claude), "100%")
        XCTAssertEqual(shown(row(.claude, left: 100, reset: "2026-12-25T00:00:00Z")), "100%")
        XCTAssertEqual(shown(claude, .pace), "0%", "Pace shows the share used until there is a pace")
    }

    /// A 100 of 100 that nobody measured is no "100%".
    func testAFullLimitWithoutAReadingBehindItIsNotShown() {
        let credits = TierDTO(name: "Credits", quota: 0, remaining: 12, reset_time: nil, role: .credits)
        let sonnetOnly = TierDTO(name: "Sonnet only", quota: 100, remaining: 30, reset_time: nil)
        // What a refresh kept of the account's row for a reply without windows.
        let older = TierDTO(name: "5h Window", quota: 100, remaining: 8, reset_time: nil, role: .primary)
        let kept = "2026-12-25T00:00:00Z"
        let costs: [(provider: String, cost: Double)] = [("Codex", 300), ("Claude", 200)]
        let gemini = row(.gemini, left: 40)
        for unread in [row(.codex, left: 100, week: 80),
                       row(.codex, left: 100, week: 80, tiers: [credits]),
                       row(.codex, left: 100, week: 80, reset: kept, tiers: [credits]),
                       row(.codex, left: 100, week: 80, reset: kept, tiers: [older]),
                       row(.claude, left: 100, week: 80, tiers: [sonnetOnly]),
                       row(.claude, left: nil, quota: nil, week: 80)] {
            XCTAssertEqual(mostUsed([unread, gemini], costs), "Gemini")
            XCTAssertEqual(shown(unread), "")
            // "Most Used" shows a name, which needs no limit.
            XCTAssertEqual(mostUsed([unread, gemini], costs, needsQuota: false), unread.provider)
        }
    }

    /// The headline of an Alibaba plan without a 5-hour limit is its month, which
    /// comes after the week in the list. The first row was asked, so a month
    /// just begun, in a week already used, showed nothing.
    func testAFullLimitIsAskedOfTheRowItIsTakenFrom() {
        func tier(_ name: String, _ left: Int, of quota: Int) -> TierDTO {
            TierDTO(name: name, quota: quota, remaining: left, reset_time: nil)
        }
        let month = row(.alibaba, left: 1000, quota: 1000,
                        tiers: [tier("Weekly", 300, of: 500), tier("Monthly", 1000, of: 1000)])
        XCTAssertEqual(shown(month), "100%")
        // And not of any full row: this month's own row says otherwise.
        let unread = row(.alibaba, left: 1000, quota: 1000,
                         tiers: [tier("5h Window", 200, of: 200), tier("Monthly", 400, of: 1000)])
        XCTAssertEqual(shown(unread), "")
    }

    #if os(macOS)
    /// Through the app's own state: a provider that is off is not asked, and
    /// each display mode gets its answer, with that provider's icon.
    @MainActor
    func testTheMenuBarFollowsTheAppsOwnCosts() throws {
        try isolateSharedCredentialOwner()
        let state = AppState(
            runtimeEnvironment: HelperRegisteringTestRuntime.runtime,
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.isAuthenticated = true
        state.isPaired = true
        state.providers = [row(.codex, left: 8, week: 10), row(.claude, left: 60, week: 80),
                           row(.gemini, left: nil, quota: nil, week: 90)]
        state.costSummary = CostSummary(thirtyDayByProvider: [("Codex", 40), ("Claude", 300), ("Gemini", 500)])
        let savedMode = state.menuBarDisplayMode
        defer { state.menuBarDisplayMode = savedMode }
        for (mode, want) in [(MenuBarDisplayMode.percent, ProviderKind.claude), (.pace, .claude), (.mostUsed, .gemini)] {
            state.menuBarDisplayMode = mode
            XCTAssertEqual(state.mostUsedProvider?.provider, want.rawValue, "\(mode)")
            XCTAssertEqual(state.menuBarReadout.iconName(serverOnline: true), want.iconName, "\(mode)")
        }
        state.menuBarDisplayMode = .percent
        for index in state.providerConfigs.indices where state.providerConfigs[index].kind == .claude {
            state.providerConfigs[index].isEnabled = false
        }
        XCTAssertEqual(state.mostUsedProvider?.provider, "Codex")
        XCTAssertEqual(state.menuBarReadout.iconName(serverOnline: true), ProviderKind.codex.iconName)
    }
    #endif
}
