#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: the Gemini card's button. A click either brings limits, or says on
/// the card why it did not. No test starts anything.
@MainActor
final class AntigravityLimitsButtonTests: XCTestCase {

    private let entry = ProviderConfig(kind: .gemini)
    private let antigravitys = [TierDTO(name: "Gemini (Weekly)", quota: 100, remaining: 40)]
    private let geminis = [TierDTO(name: "Pro", quota: 100, remaining: 40)]

    func testWhereTheButtonIs() {
        func offered(_ outcome: CollectorOutcome?, _ tiers: [TierDTO] = []) -> Bool {
            AntigravityLimitsButton.isOffered(outcome: outcome, tiers: tiers)
        }
        for tiers in [[], antigravitys] {
            XCTAssertTrue(offered(.notReady(.antigravityWaiting), tiers))
            XCTAssertTrue(offered(.notReady(.antigravityFailed), tiers))
            XCTAssertFalse(offered(.notReady(.antigravityNotShown), tiers), "this process starts nothing")
        }
        XCTAssertTrue(offered(.producedData, antigravitys), "to read them again")
        XCTAssertFalse(offered(.producedData, geminis), "a Gemini login gives the limits")
        XCTAssertFalse(offered(.producedData), "the card hides its limits")
        XCTAssertFalse(offered(nil, antigravitys))
        for outcome in [CollectorOutcome.failed(.network), .notReady(.sharedCredentialTaken), .ranButEmpty] {
            XCTAssertFalse(offered(outcome, antigravitys), "\(outcome)")
        }
    }

    /// A click that did nothing and says nothing is what must not happen.
    func testEveryAnswerThatBringsNothingSaysWhyInEveryLanguage() {
        let previous = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(previous) }
        let answers = [AntigravityReadAnswer.stillRecent] + AntigravityReadObstacle.allCases.map { .notStarted($0) }
        LocaleOverrideStore.shared.set("en")
        let english = answers.map { AntigravityLimitsButton.message(for: $0) }
        XCTAssertEqual(Set(english).count, answers.count, "two reasons with one sentence")
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            for (answer, english) in zip(answers, english) {
                let said = AntigravityLimitsButton.message(for: answer) ?? ""
                XCTAssertFalse(said.isEmpty || said.hasPrefix("antigravity_limits."), "\(localization) \(answer)")
                if localization != "en" { XCTAssertNotEqual(said, english, "\(localization) \(answer)") }
            }
        }
        // The card has the limits then, or its line that they could not be read.
        XCTAssertNil(AntigravityLimitsButton.message(for: .read))
        XCTAssertNil(AntigravityLimitsButton.message(for: .failed))
    }

    /// The two lines above the button, and what it says it starts.
    func testWhatTheCardSaysInEveryLanguage() throws {
        let previous = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(previous) }
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let waiting = CollectorOutcomePresentation.of(.notReady(.antigravityWaiting), providerName: "Gemini")
            let hint = try XCTUnwrap(waiting.nextStep)
            XCTAssertEqual(waiting.severity, .normal)
            XCTAssertTrue(waiting.label.contains("Antigravity"), localization)
            XCTAssertTrue(hint.contains(L10n.antigravityLimits.read), "\(localization): not the button's name: \(hint)")
            XCTAssertFalse(hint.contains(L10n.common.refresh), "\(localization): Refresh reads nothing")

            let failed = CollectorOutcomePresentation.of(.notReady(.antigravityFailed), providerName: "Gemini")
            XCTAssertEqual(failed.severity, .attention)
            XCTAssertTrue(try XCTUnwrap(failed.nextStep).contains("agy usage"), localization)

            let starts = L10n.antigravityLimits.whatItStarts
            for word in ["Antigravity", "agy", "MCP"] { XCTAssertTrue(starts.contains(word), "\(localization): \(word)") }
            let hooks = ["ja": "フック", "ko": "훅"][localization] ?? "hook"
            XCTAssertTrue(starts.contains(hooks), localization)
        }
    }

    /// Where the card has limits, its line about the failure is not drawn.
    func testALastTryThatFailedIsSaidOnce() {
        func unsaid(_ failed: Bool, _ outcome: CollectorOutcome, _ tiers: [TierDTO]) -> Bool {
            AntigravityLimitsButton.failureIsUnsaid(lastTryFailed: failed, outcome: outcome, tiers: tiers)
        }
        XCTAssertTrue(unsaid(true, .producedData, antigravitys), "the earlier reading is still shown")
        XCTAssertTrue(unsaid(true, .notReady(.antigravityFailed), antigravitys), "another Mac's are")
        XCTAssertFalse(unsaid(true, .notReady(.antigravityFailed), []), "the line above says it")
        XCTAssertFalse(unsaid(false, .producedData, antigravitys))
    }

    /// One click for each answer.
    func testAClick() async {
        for (answer, refreshes) in [
            (AntigravityReadAnswer.read, 1), (.failed, 1), (.stillRecent, 1), (.notStarted(.screenLocked), 0),
        ] {
            let entries = [entry]
            var refreshed = 0
            let wait = Wait()
            let button = AntigravityLimitsButton(
                read: {
                    XCTAssertEqual($0.map(\.accountID), entries.map(\.accountID))
                    return answer
                },
                sleep: { await wait.passes($0) })
            wait.button = button
            await button.click(for: entries) {
                XCTAssertTrue(button.isReading, "\(answer): the button is back before the card is")
                refreshed += 1
            }
            XCTAssertEqual(refreshed, refreshes, "\(answer)")
            XCTAssertFalse(button.isReading)
            let said = AntigravityLimitsButton.message(for: answer)
            XCTAssertEqual(wait.shown, said.map { [$0] } ?? [], "\(answer)")
            XCTAssertNil(button.message, "what was true at the click is said for good")
        }
    }

    /// What the card shows while the half minute passes.
    @MainActor
    private final class Wait {
        var button: AntigravityLimitsButton?
        private(set) var shown: [String?] = []
        func passes(_ seconds: TimeInterval) {
            XCTAssertEqual(seconds, 30)
            shown.append(button?.message)
        }
    }

    func testAClickWhileReadingIsIgnored() async {
        let gate = RefreshOutcomeGate()
        let button = AntigravityLimitsButton(
            read: { _ in
                await gate.wait()
                return .read
            }, sleep: { _ in })
        let entries = [entry]
        var refreshed = 0
        let first = Task { await button.click(for: entries) { refreshed += 1 } }
        await gate.waitUntilEntered()
        XCTAssertTrue(button.isReading)
        await button.click(for: entries) { XCTFail("a second reading") }
        XCTAssertTrue(button.isReading)
        await gate.open()
        await first.value
        XCTAssertEqual(refreshed, 1)
    }

    /// Antigravity HUD gets limits only from a build that reads them, and its
    /// two texts say which build this is.
    func testTheHUDsTextsNameTheLimitsOnlyWhereTheyAreRead() throws {
        let previous = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(previous) }
        let limits = ["en": "limits", "ja": "上限", "ko": "한도", "zh-Hans": "限额", "zh-Hant": "限額", "es": "límites"]
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let word = try XCTUnwrap(limits[localization])
            XCTAssertTrue(L10n.antigravityHUD.connectHelpWithLimits.contains(word), localization)
            XCTAssertFalse(L10n.antigravityHUD.connectHelp.contains(word), localization)
            XCTAssertTrue(L10n.antigravityHUD.sharesNoteWithLimits.contains(word), localization)
            XCTAssertNotEqual(L10n.antigravityHUD.sharesNoteWithLimits, L10n.antigravityHUD.sharesNote, localization)
        }
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/AntigravityHUD")
        for (file, text) in [("AntigravityHUDRow", "connectHelp"), ("AntigravityHUDSettings", "sharesNote")] {
            let source = try String(contentsOf: views.appendingPathComponent(file + ".swift"), encoding: .utf8)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            XCTAssertTrue(source.contains(
                "AntigravityUsageReader.isOfferedInThisBuild ? L10n.antigravityHUD.\(text)WithLimits"
                    + " : L10n.antigravityHUD.\(text))"), file)
        }
    }
}
#endif
