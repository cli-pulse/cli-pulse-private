#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// v1.44 W5 — pin when the app is allowed to make itself a login item.
///
/// This is the most intrusive thing in the release: a background app adding
/// itself to the user's startup without being asked. The tests exist because
/// every guard below is the difference between "reasonable default" and
/// "behaves like adware", and three of them are invisible until they fail on
/// someone's actual Mac.
final class FirstValueLaunchAtLoginTests: XCTestCase {

    private func decide(
        producedValue: Bool = true,
        loginItem: FirstValueLaunchAtLogin.LoginItemState = .notRegistered,
        alreadyAutoEnabled: Bool = false,
        userTouchedToggle: Bool = false
    ) -> FirstValueLaunchAtLogin.Decision {
        FirstValueLaunchAtLogin.decide(
            producedValue: producedValue,
            loginItem: loginItem,
            alreadyAutoEnabled: alreadyAutoEnabled,
            userTouchedToggle: userTouchedToggle
        )
    }

    /// The one case that should fire: we just showed them real numbers, and
    /// they have expressed no preference either way.
    func testEnablesOnceAfterTheAppHasActuallyShownSomething() {
        XCTAssertEqual(decide(), .enableAndNotify)
    }

    /// The guard that matters most. Re-enabling something a person deliberately
    /// switched off is how an app earns a one-star review, and it is the exact
    /// behaviour users mean when they call software "sneaky".
    func testAUserWhoTurnedItOffIsNeverOverridden() {
        XCTAssertEqual(decide(userTouchedToggle: true), .skip)
    }

    /// Also true when they turned it ON themselves — we must not then claim
    /// credit with a notice for something they did.
    func testAUserWhoTurnedItOnThemselvesGetsNoNotice() {
        XCTAssertEqual(decide(loginItem: .enabled, userTouchedToggle: true), .skip)
    }

    /// One-shot for the lifetime of the install. Without this the notice
    /// reappears on every launch that produces data, which is nagging.
    func testItOnlyEverHappensOnce() {
        XCTAssertEqual(decide(alreadyAutoEnabled: true), .skip)
    }

    /// No value, no login item. An app that has shown the user nothing has not
    /// earned a permanent slot on their machine, and this is the guard that
    /// keeps the feature defensible: a user who never gets data never gets a
    /// login item they'd have to go hunting for.
    func testNothingHappensBeforeTheAppHasProvedUseful() {
        XCTAssertEqual(decide(producedValue: false), .skip)
    }

    /// Idempotence against reality: if the item is already registered there is
    /// nothing to do and nothing to announce.
    func testAlreadyRegisteredIsLeftAlone() {
        XCTAssertEqual(decide(loginItem: .enabled), .skip)
    }

    /// THE REGRESSION THIS FILE EXISTS FOR NOW.
    ///
    /// `SMAppService.Status.requiresApproval` means the item IS registered and
    /// the user switched it off in System Settings. Reading only `== .enabled`
    /// gives the same answer as "never registered", so the app re-enables the
    /// thing they just turned off.
    ///
    /// The v1.44 `userTouchedToggle` key cannot save us here: it did not exist
    /// in v1.43, so nobody upgrading has it. Exactly the shape of #382 — a new
    /// flag cannot speak for the install base that predates it.
    func testAUserWhoDisabledItInSystemSettingsIsNotOverridden() {
        XCTAssertEqual(
            decide(loginItem: .userDisabled),
            .skipAndRememberUserChoice,
            "they turned it off in System Settings — turning it back on is not ours to do"
        )
    }

    /// And the answer must be made permanent, or every refresh pass re-asks the
    /// system and the user's choice depends on us reading it right forever.
    func testTheUserDisabledAnswerIsRecordedNotJustSkipped() {
        XCTAssertNotEqual(
            decide(loginItem: .userDisabled), .skip,
            "a bare skip would re-evaluate on every pass instead of settling it"
        )
    }

    /// Mapping is separate from the decision so it is testable without a live
    /// SMAppService. All three arms pinned — a constant would fail two.
    func testStatusMapping() {
        XCTAssertEqual(
            FirstValueLaunchAtLogin.loginItemState(isEnabled: true, requiresApproval: false), .enabled
        )
        XCTAssertEqual(
            FirstValueLaunchAtLogin.loginItemState(isEnabled: false, requiresApproval: true), .userDisabled
        )
        XCTAssertEqual(
            FirstValueLaunchAtLogin.loginItemState(isEnabled: false, requiresApproval: false), .notRegistered
        )
    }

    // MARK: - what counts as "value"

    func testRealNumbersCountAsValue() {
        XCTAssertTrue(FirstValueLaunchAtLogin.producedValue([.codex: .producedData]))
    }

    /// `ranButEmpty` is the silent-zero case — a collector that ran and
    /// returned nothing. Counting it would mean adding a login item for an app
    /// that is showing the user a blank screen, which is precisely backwards.
    func testAnEmptyRunIsNotValue() {
        XCTAssertFalse(FirstValueLaunchAtLogin.producedValue([.codex: .ranButEmpty]))
    }

    func testFailuresAndNotReadyAreNotValue() {
        XCTAssertFalse(FirstValueLaunchAtLogin.producedValue([
            .codex: .failed(.auth),
            .claude: .notReady(.missingCredentials),
            .gemini: .disabled,
            .cursor: .unsupported,
        ]))
    }

    /// One working provider is enough — the user is seeing numbers.
    func testOneWorkingProviderAmongFailuresIsStillValue() {
        XCTAssertTrue(FirstValueLaunchAtLogin.producedValue([
            .codex: .failed(.network),
            .claude: .producedData,
        ]))
    }

    func testNoProvidersAtAllIsNotValue() {
        XCTAssertFalse(FirstValueLaunchAtLogin.producedValue([:]))
    }

    // MARK: - 1.65: figures from the usage logs

    /// An entry from the week a row shows, with tokens or a cost, for a
    /// provider whose row is on screen.
    func testUsageFromTheLogsCountsOnceItIsOnScreen() throws {
        let now = Date()
        func day(_ back: Int) throws -> String {
            DateRange.ymd(try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -back, to: now)))
        }
        func entry(
            _ provider: String = "Claude", date: String, input: Int = 0, output: Int = 0,
            cost: Double? = nil, messages: Int = 0
        ) -> CostUsageScanResult.DailyEntry {
            .init(date: date, provider: provider, model: "model", inputTokens: input, cachedTokens: 0,
                  outputTokens: output, costUSD: cost, messageCount: messages)
        }
        let cases: [(String, CostUsageScanResult.DailyEntry, Bool)] = [
            ("tokens today", entry(date: try day(0), input: 10), true),
            ("output alone", entry(date: try day(0), output: 10), true),
            ("tokens six days ago", entry(date: try day(6), input: 10), true),
            ("tokens seven days ago", entry(date: try day(7), input: 10), false),
            ("a cost alone", entry(date: try day(0), cost: 0.2), true),
            ("a cost of zero", entry(date: try day(0), cost: 0), false),
            ("messages alone", entry(date: try day(0), messages: 40), false),
            ("a provider with no row", entry("Codex", date: try day(0), input: 10), false),
        ]
        for (what, entry, counts) in cases {
            XCTAssertEqual(
                FirstValueLaunchAtLogin.showsScannedUsage(
                    CostUsageScanResult(entries: [entry]), in: [Self.claudeRow], now: now),
                counts, what)
        }
        XCTAssertFalse(FirstValueLaunchAtLogin.showsScannedUsage(nil, in: [Self.claudeRow], now: now), "this Mac was not read")
        XCTAssertFalse(FirstValueLaunchAtLogin.showsScannedUsage(
            CostUsageScanResult(entries: [entry(date: try day(0), input: 10)]), in: [], now: now), "nothing is on screen")
    }

    /// The refresh asks it, of its own scan and of the rows it has just put on
    /// screen. Read from the source: the login item cannot be driven here.
    func testTheRefreshAsksAfterItsRowsAreOnScreen() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let callbacks = try XCTUnwrap(source.range(of: "func refreshCallbacks() -> DataRefreshManager.Callbacks {"))
        let start = try XCTUnwrap(source.range(
            of: "applyPayload: { [weak self] payload in", range: callbacks.upperBound..<source.endIndex))
        let end = try XCTUnwrap(source.range(of: "sendNotification:", range: start.upperBound..<source.endIndex))
        let closure = source[start.upperBound..<end.lowerBound]
        let applied = try XCTUnwrap(closure.range(of: "self.applyRefreshPayload(payload,"))
        let asked = try XCTUnwrap(closure.range(
            of: "FirstValueLaunchAtLogin.showsScannedUsage(payload.costUsageScanResult, in: self.providers) {"),
            "figures from the logs no longer turn on starting at login")
        XCTAssertLessThan(applied.lowerBound, asked.lowerBound, "asked of the rows of the refresh before")
        XCTAssertTrue(closure[..<asked.lowerBound].contains("if self.mayRescanLogs,"),
                      "a refresh that began before \"Not now\" turns on starting at login after it")
        XCTAssertTrue(closure[asked.upperBound...].contains("self.enableLaunchAtLoginAtFirstValueIfNeeded(producedValue: true)"))
        XCTAssertTrue(source[end.upperBound...].contains(
            "producedValue: self.mayRescanLogs && FirstValueLaunchAtLogin.producedValue(outcomes))"),
            "a quota check that began before \"Not now\" turns on starting at login after it")
    }

    private static let claudeRow = ProviderUsage(
        provider: "Claude", today_usage: 10, week_usage: 10, estimated_cost_today: 0, estimated_cost_week: 0,
        cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: nil, remaining: nil,
        tiers: [], status_text: "", trend: [], recent_sessions: [], recent_errors: [],
        metadata: ProviderMetadata(display_name: "Claude", category: "cloud"))

    /// The two defaults keys must not collide, or recording "the user chose"
    /// would also mark "we already auto-enabled" and vice versa.
    func testTheTwoMarkersAreDistinct() {
        XCTAssertNotEqual(
            FirstValueLaunchAtLogin.didAutoEnableKey,
            FirstValueLaunchAtLogin.userTouchedToggleKey
        )
    }
}
#endif
