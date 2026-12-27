import XCTest
import SwiftUI
@testable import CLIPulseCore

/// P2-1 pilot: pin behavior of the formatter helpers shared by macOS
/// `OverviewTab` and iOS `iOSOverviewTab` so de-duplication can't change
/// a platform's observable rendering.
///
/// Note on timezone: the hour-label formatter intentionally uses the
/// device's local timezone (pre-existing behavior from both platforms).
/// The parsed-path tests therefore assert the locale's clock words rather
/// than a specific hour, which would only hold in UTC.
final class OverviewFormattersTests: XCTestCase {

    override func tearDown() {
        LocaleOverrideStore.shared.set(nil)
        super.tearDown()
    }

    // MARK: - utilizationColor

    func testUtilizationColorThresholds() {
        XCTAssertEqual(OverviewFormatters.utilizationColor(0),   .gray)
        XCTAssertEqual(OverviewFormatters.utilizationColor(49),  .gray)
        XCTAssertEqual(OverviewFormatters.utilizationColor(50),  .green)
        XCTAssertEqual(OverviewFormatters.utilizationColor(99),  .green)
        XCTAssertEqual(OverviewFormatters.utilizationColor(100), .blue)
        XCTAssertEqual(OverviewFormatters.utilizationColor(199), .blue)
        XCTAssertEqual(OverviewFormatters.utilizationColor(200), .purple)
        XCTAssertEqual(OverviewFormatters.utilizationColor(500), .purple)
    }

    func testUtilizationColorNegativeTreatedAsGray() {
        XCTAssertEqual(OverviewFormatters.utilizationColor(-5), .gray)
    }

    // MARK: - hourLabel — the reader's clock, parse-path vs fallback-path

    /// The axis read "3pm" under Japanese, Chinese, Korean and Spanish
    /// headings: the formatter was pinned to POSIX "ha". Asserted in locales
    /// whose hour words cannot be mistaken for English.
    func testHourLabelUsesTheLocalesOwnHourWords() {
        let ts = "2026-04-21T15:30:45.123Z"
        let ja = OverviewFormatters.hourLabel(ts, locale: Locale(identifier: "ja_JP"))
        XCTAssertTrue(ja.hasSuffix("時"), "ja: \(ja)")
        let zh = OverviewFormatters.hourLabel(ts, locale: Locale(identifier: "zh-Hans_CN"))
        XCTAssertTrue(zh.hasSuffix("时"), "zh-Hans: \(zh)")
        let ko = OverviewFormatters.hourLabel(ts, locale: Locale(identifier: "ko_KR"))
        XCTAssertTrue(ko.hasSuffix("시"), "ko: \(ko)")
        for label in [ja, zh, ko] {
            XCTAssertFalse(label.lowercased().contains("am") || label.lowercased().contains("pm"),
                           "English day period in \(label)")
        }
    }

    /// Spain's hour skeleton is the bare number, so the Spanish axis read
    /// "22 10 21". An hour with no word or day period gets its minutes, which is
    /// how Spain writes a time of day; locales whose hour already says what it
    /// is keep their form. Read in UTC so the hours are exact.
    func testHourLabelWithoutAnHourWord_showsMinutes() {
        let spain = Locale(identifier: "es_ES")
        let ten = Date(timeIntervalSince1970: 22 * 3600)
        let morning = Date(timeIntervalSince1970: 9 * 3600)
        XCTAssertEqual(DisplayFormat.hour(ten, locale: spain, timeZone: DisplayFormat.utc), "22:00")
        XCTAssertEqual(DisplayFormat.hour(morning, locale: spain, timeZone: DisplayFormat.utc), "9:00")
        XCTAssertEqual(OverviewFormatters.hourLabel("2026-04-21T14junk", locale: spain), "14:00",
                       "the fallback path formats the same way")
        XCTAssertEqual(DisplayFormat.hour(ten, locale: Locale(identifier: "ja_JP"), timeZone: DisplayFormat.utc), "22時")
        XCTAssertEqual(DisplayFormat.hour(ten, locale: Locale(identifier: "zh-Hans_CN"), timeZone: DisplayFormat.utc), "22时")
        let korea = DisplayFormat.hour(ten, locale: Locale(identifier: "ko_KR"), timeZone: DisplayFormat.utc)
        XCTAssertTrue(korea.hasPrefix("오후") && korea.hasSuffix("10시"), korea)
        let mexico = DisplayFormat.hour(ten, locale: Locale(identifier: "es_MX"), timeZone: DisplayFormat.utc)
        // ICU spells Mexico's day period "p.m." on some OS versions and "pm" on others.
        XCTAssertTrue(mexico.hasPrefix("10") && !mexico.contains(":")
                      && mexico.range(of: #"p\.?\s?m\.?$"#, options: [.regularExpression, .caseInsensitive]) != nil,
                      "es_MX keeps its day period: \(mexico)")
        let us = DisplayFormat.hour(ten, locale: Locale(identifier: "en_US"), timeZone: DisplayFormat.utc)
        XCTAssertTrue(us.hasPrefix("10") && us.hasSuffix("PM") && !us.contains(":"), "en_US unchanged: \(us)")
    }

    /// Callers that pass no locale get the app's display language.
    func testHourLabelDefaultsToTheDisplayLanguage() {
        LocaleOverrideStore.shared.set("ja")
        let label = OverviewFormatters.hourLabel("2026-04-21T09:00:00Z")
        XCTAssertTrue(label.hasSuffix("時"), "the in-app language did not reach the axis: \(label)")
    }

    /// Same input in both formats must produce the same label (both paths
    /// normalize to the same moment-in-time).
    func testHourLabelFractionalAndNonFractionalAgree() {
        let ja = Locale(identifier: "ja_JP")
        let a = OverviewFormatters.hourLabel("2026-04-21T12:00:00.000Z", locale: ja)
        let b = OverviewFormatters.hourLabel("2026-04-21T12:00:00Z", locale: ja)
        XCTAssertEqual(a, b)
    }

    /// Unparseable timestamp ≥ 13 chars → the HH digits, as that hour in the
    /// same locale's words (it used to append an English "h").
    func testHourLabelFallsBackToTheSubstringHourInTheLocale() {
        XCTAssertEqual(OverviewFormatters.hourLabel("2026-04-21T14junk", locale: Locale(identifier: "ja_JP")), "14時")
        // ICU separates "2" and "PM" with a narrow no-break space on some OS versions.
        let en = OverviewFormatters.hourLabel("2026-04-21T14junk", locale: Locale(identifier: "en_US"))
        XCTAssertTrue(en.hasPrefix("2") && en.hasSuffix("PM"), "en: \(en)")
        XCTAssertEqual(OverviewFormatters.hourLabel("2026-04-21Txxjunk", locale: Locale(identifier: "ja_JP")),
                       "2026-04-21Txxjunk", "non-digits are not an hour")
    }

    func testHourLabelReturnsRawWhenTooShort() {
        XCTAssertEqual(OverviewFormatters.hourLabel("nope"), "nope")
        XCTAssertEqual(OverviewFormatters.hourLabel(""),     "")
    }

    /// Cached formatters must yield identical output across many calls.
    /// This is the main correctness guarantee the static caches provide
    /// over the old "alloc-per-call" iOS implementation.
    func testHourLabelIdempotentAcrossManyCalls() {
        let input = "2026-04-21T03:00:00Z"
        let expected = OverviewFormatters.hourLabel(input)
        for _ in 0..<100 {
            XCTAssertEqual(OverviewFormatters.hourLabel(input), expected)
        }
    }

    // MARK: - rankedProviderBreakdown

    private func row(_ name: String, usage: Int = 0, cost: Double = 0) -> ProviderBreakdown {
        ProviderBreakdown(
            provider: name, usage: usage, estimated_cost: cost,
            cost_status: "Estimated", remaining: nil
        )
    }

    func testRankedDropsDisabledProviders() {
        let input = [row("Claude", usage: 10, cost: 5), row("Codex", usage: 10, cost: 5)]
        let out = OverviewFormatters.rankedProviderBreakdown(input, enabledNames: ["Claude"])
        XCTAssertEqual(out.map(\.provider), ["Claude"])
    }

    func testRankedDropsZeroActivityRows() {
        let input = [
            row("Claude", usage: 100, cost: 2),
            row("Gemini", usage: 0,   cost: 0),   // drop — inactive
            row("Codex",  usage: 50,  cost: 0),   // keep — nonzero usage
            row("Ollama", usage: 0,   cost: 0.5), // keep — nonzero cost (paid)
        ]
        let out = OverviewFormatters.rankedProviderBreakdown(
            input, enabledNames: ["Claude", "Gemini", "Codex", "Ollama"])
        XCTAssertEqual(Set(out.map(\.provider)), ["Claude", "Codex", "Ollama"])
    }

    /// 1.68: the one tool used today is switched off, so Provider Usage has no
    /// row, while the tiles above count it. The line there says that nothing is
    /// listed: "No tokens or cost counted today" denied the tiles' figures.
    func testTheEmptyProviderUsageDeniesNoFigureOfTheTiles() {
        XCTAssertTrue(OverviewFormatters.rankedProviderBreakdown(
            [row("Claude", usage: 1_200, cost: 3)], enabledNames: ["Codex", "Gemini"]).isEmpty)
        let ofWhatWasCounted = ["token", "cost", "count", "contado", "トークン", "コスト", "記録",
                                "토큰", "비용", "집계", "费用", "统计", "費用", "統計"]
        for language in ["en", "es", "ja", "ko", "zh-Hans", "zh-Hant"] {
            LocaleOverrideStore.shared.set(language)
            let line = L10n.dashboard.noEnabledWithData
            XCTAssertFalse(line.contains("no_enabled_with_data"), "\(language): no text")
            XCTAssertEqual(ofWhatWasCounted.filter(line.lowercased().contains), [], "\(language): \(line)")
        }
    }

    func testRankedSortsByCostDescThenUsageThenName() {
        let input = [
            row("Gemini", usage: 5,   cost: 10),
            row("Claude", usage: 100, cost: 10),   // same cost as Gemini → higher usage wins
            row("Codex",  usage: 100, cost: 100),  // highest cost → first
            row("Amp",    usage: 100, cost: 10),   // same cost+usage as Claude → name asc
        ]
        let out = OverviewFormatters.rankedProviderBreakdown(
            input, enabledNames: ["Claude", "Codex", "Gemini", "Amp"])
        XCTAssertEqual(out.map(\.provider), ["Codex", "Amp", "Claude", "Gemini"])
    }

    /// A cost without tokens: "—", as on the provider's card. Both Overviews
    /// draw it.
    func testUsageDetailHasADashWhereNothingWasCounted() throws {
        let cost = CostFormatter.format(0.5)
        XCTAssertEqual(OverviewFormatters.providerUsageDetail(row("Claude", usage: 420, cost: 0.5)), "420 · \(cost)")
        XCTAssertEqual(OverviewFormatters.providerUsageDetail(row("Claude", usage: 0, cost: 0.5)), "— · \(cost)")
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for view in ["CLI Pulse Bar/OverviewTab.swift", "CLI Pulse Bar iOS/iOSOverviewTab.swift"] {
            let source = try String(contentsOf: app.appendingPathComponent(view), encoding: .utf8)
            XCTAssertTrue(source.contains("detail: OverviewFormatters.providerUsageDetail(provider)"), view)
        }
    }

    // MARK: - providerUsageBarFraction

    func testBarFractionScalesByCost() {
        let ranked = [
            row("Claude", usage: 500, cost: 10),
            row("Codex",  usage: 100, cost: 2.5),
        ]
        XCTAssertEqual(
            OverviewFormatters.providerUsageBarFraction(ranked[0], in: ranked),
            1.0, accuracy: 0.001,
            "highest-cost provider anchors the scale at 1.0")
        XCTAssertEqual(
            OverviewFormatters.providerUsageBarFraction(ranked[1], in: ranked),
            0.25, accuracy: 0.001,
            "Codex $2.5 / Claude $10 = 0.25 — NOT usage-based (100/500 would be 0.2)")
    }

    func testBarFractionGivesMinimumToNonzeroUsageZeroCost() {
        let ranked = [
            row("Claude", usage: 100, cost: 5),
            row("FreeTier", usage: 42, cost: 0),
        ]
        let fraction = OverviewFormatters.providerUsageBarFraction(ranked[1], in: ranked)
        XCTAssertEqual(fraction, OverviewFormatters.minVisibleCostBarFraction, accuracy: 0.001,
                       "provider with usage but no cost must stay visible, not collapse to 0")
        XCTAssertGreaterThan(fraction, 0, "minimum must be strictly > 0 so the bar renders")
    }

    func testBarFractionZeroWhenTrulyInactive() {
        // rankedProviderBreakdown would normally drop this row, but the
        // helper must still do the right thing if a caller passes one in.
        let ranked = [row("Claude", usage: 100, cost: 5), row("Ghost", usage: 0, cost: 0)]
        XCTAssertEqual(
            OverviewFormatters.providerUsageBarFraction(ranked[1], in: ranked), 0,
            accuracy: 0.001)
    }

    func testBarFractionAllZeroCostList() {
        let ranked = [
            row("A", usage: 100, cost: 0),
            row("B", usage: 50,  cost: 0),
        ]
        // No cost anywhere → every nonzero-usage row gets the minimum.
        for r in ranked {
            XCTAssertEqual(
                OverviewFormatters.providerUsageBarFraction(r, in: ranked),
                OverviewFormatters.minVisibleCostBarFraction,
                accuracy: 0.001)
        }
    }
}
