import XCTest
@testable import CLIPulseCore

/// 1.65: with nothing to show, a widget says "No data". Up to 1.64 the Usage
/// widget drew the gallery's sample Claude figures on the Home Screen, others
/// drew 0%, and all of them (and Siri) kept the last account's figures, or
/// Demo's, after a sign-out.
///
/// SwiftPM does not build the widget target, so its half is read from the
/// source, as in `WidgetSessionWindowTests`.
@MainActor
final class WidgetNoDataTests: XCTestCase {

    private static let appDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// A source file's lines, trimmed, without blank and comment lines.
    private func code(_ path: String) throws -> [String] {
        try String(contentsOf: Self.appDirectory.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
    }

    /// The lines from the first that contains `opening` to the one that closes
    /// its brace.
    private func block(_ opening: String, in lines: [String],
                       file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let start = try XCTUnwrap(lines.firstIndex { $0.contains(opening) }, "no \(opening)", file: file, line: line)
        var depth = 0
        for index in start..<lines.count {
            depth += lines[index].filter { $0 == "{" }.count - lines[index].filter { $0 == "}" }.count
            if depth == 0, lines[index].contains("}") { return Array(lines[start...index]) }
        }
        XCTFail("\(opening) is not closed", file: file, line: line)
        return []
    }

    // MARK: - The single-provider widget

    func testSampleFiguresAreForThePlaceholderAndTheGalleryOnly() throws {
        let file = try code("CLI Pulse Widgets/WidgetDataProvider.swift")
        let provider = try block("struct SingleProviderTimelineProvider", in: file)

        let timeline = try block("func getTimeline(", in: provider).joined(separator: "\n")
        XCTAssertTrue(timeline.contains("provider: data.shownProvider,"), timeline)
        for word in ["preview", "fallback"] {
            XCTAssertFalse(timeline.lowercased().contains(word), "the timeline draws sample figures: \(timeline)")
        }

        let uses = provider.indices.filter { provider[$0].contains("Self.previewProvider") }
        XCTAssertEqual(uses.count, 2, "\(uses.map { provider[$0] })")
        XCTAssertTrue(try block("func placeholder(", in: provider).contains { $0.contains("Self.previewProvider") })
        XCTAssertTrue(uses.contains { provider[$0 - 1] == "if context.isPreview {" },
                      "the snapshot draws the sample outside the gallery")

        let entry = try block("struct SingleProviderEntry", in: file)
        XCTAssertTrue(entry.contains("let provider: WidgetProviderData?"), "an entry cannot say there is no provider")
    }

    /// The Pro lock comes first, as before; then a provider, or "No data".
    func testTheUsageWidgetSaysNoData() throws {
        let body = try block("var body: some View", in: code("CLI Pulse Widgets/ProviderUsageWidget.swift")
            .drop { !$0.hasPrefix("struct ProviderUsageWidgetView") }.map { $0 })
        XCTAssertEqual(body, [
            "var body: some View {",
            "if entry.isPro == false {",
            "WidgetProLockedView()",
            "} else if let provider = entry.provider {",
            "content(provider)",
            "} else {",
            "WidgetNoDataView()",
            "}",
            "}",
        ])
        let view = try block("struct WidgetNoDataView", in: code("CLI Pulse Widgets/WidgetTheme.swift"))
            .joined(separator: "\n")
        XCTAssertTrue(view.contains("Text(L10n.widget.noData)"), view)
    }

    // MARK: - The Lock Screen and the small Overview widget

    /// No share is made up for a provider that is not there.
    func testNoProviderIsNotDrawnAsZeroPercent() throws {
        for name in ["LockScreenWidget", "UsageOverviewWidget"] {
            let source = try code("CLI Pulse Widgets/\(name).swift").joined(separator: "\n")
            XCTAssertFalse(source.contains("usagePercent ?? 0"), "\(name) draws 0% without a provider")
            XCTAssertFalse(source.contains("} ?? 0"), "\(name) draws 0% without a provider")
        }

        let lockScreen = try code("CLI Pulse Widgets/LockScreenWidget.swift")
        let circular = try block("private var circularView", in: lockScreen)
        let gauge = try XCTUnwrap(circular.firstIndex { $0.hasPrefix("Gauge(") })
        XCTAssertEqual(circular[gauge - 1], "if let gaugeProvider, let usedPercent {",
                       "the gauge is drawn without a provider")
        XCTAssertEqual(circular.filter { $0.hasPrefix("Gauge(") }.count, 1)
        XCTAssertTrue(circular.contains(#"Image(systemName: "waveform.path.ecg")"#))

        let inline = try block("private var inlineView", in: lockScreen)
        XCTAssertEqual(inline.suffix(4), [
            "} else {", #"Text(verbatim: "\(L10n.auth.title) • \(L10n.widget.noData)")"#, "}", "}",
        ])

        let small = try block("private var smallView", in: code("CLI Pulse Widgets/UsageOverviewWidget.swift"))
        let number = try XCTUnwrap(small.firstIndex(of: #"Text("\(usedPercent)%")"#))
        let condition = try XCTUnwrap(small.firstIndex(of: "if let gaugeProvider, let usedPercent {"))
        let otherwise = try XCTUnwrap(small[number...].firstIndex(of: "} else {"))
        XCTAssertTrue(condition < number, "the number is drawn without a provider")
        XCTAssertEqual(Array(small[otherwise...].prefix(5)), [
            "} else {",
            #"Image(systemName: "waveform.path.ecg")"#,
            ".font(.system(size: 20, weight: .semibold))",
            ".foregroundStyle(WidgetTheme.accent)",
            "}",
        ], "more than the symbol is drawn without a provider")
        let tokens = try XCTUnwrap(small.firstIndex(of: "Text(formatUsage(entry.data.totalUsageToday))"))
        XCTAssertEqual(small[tokens - 1], "if gaugeProvider != nil {", "the token line is drawn without a provider")
    }

    // MARK: - A provider without a quota

    /// 1.65: a row read from this Mac's logs has usage and no quota. It is
    /// published, as its usage is real, and without a quota, which is how the
    /// widgets know to draw no share for it (`testNoShareIsDrawnWithoutAQuota`).
    func testAProviderWithoutAQuotaIsPublishedWithoutOne() throws {
        let now = Date()
        let scanned = try XCTUnwrap(DataRefreshManager.scanBackedProviders(
            scan: CostUsageScanResult(entries: [
                .init(date: DateRange.ymd(now), provider: "Codex", model: "gpt-5.5",
                      inputTokens: 1_000, cachedTokens: 0, outputTokens: 200, costUSD: 0.01),
            ]), excluding: [], enabledKinds: [.codex], now: now).first)
        XCTAssertNil(scanned.quota)
        XCTAssertFalse(scanned.isPlaceholderQuota)
        let measured = ProviderUsage(
            provider: "Claude", today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Estimated", cost_status_week: "Estimated", quota: 100, remaining: 40,
            status_text: "Operational", trend: [], recent_sessions: [], recent_errors: [])

        let state = makeState()
        state.providers = [scanned, measured]
        let payload = state.widgetPayload()
        // The one with a share to draw comes first (1.68).
        XCTAssertEqual(payload.providers.map(\.name), ["Claude", "Codex"])
        let codex = try XCTUnwrap(payload.providers.last)
        XCTAssertEqual(codex.usage, 1_200)
        XCTAssertNil(codex.quota)
        // `ProviderUsage.usagePercent` without a quota: a 0 nobody measured,
        // which no widget may draw.
        XCTAssertEqual(codex.percent, 0)
        // Nor a window: the weekly share is that 0 too. False rather than nil,
        // which only a payload from before the field has.
        XCTAssertEqual(codex.hasWeeklyWindow, false)
        XCTAssertNil(codex.sessionPercent)
        XCTAssertEqual(payload.providers.first?.quota, 100)

        // Under the widget's keys (`WidgetProviderData`, which SwiftPM does not
        // build): no quota, so `hasQuota` is false and the gauge goes to Claude.
        struct WidgetSide: Decodable {
            struct Provider: Decodable { var name: String; var usage: Int; var quota: Int? }
            var providers: [Provider]
        }
        let decoded = try JSONDecoder().decode(WidgetSide.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(decoded.providers.map(\.name), ["Claude", "Codex"])
        XCTAssertEqual(decoded.providers.last?.usage, 1_200)
        XCTAssertNil(decoded.providers.last?.quota)
        XCTAssertEqual(decoded.providers.first?.quota, 100)
    }

    /// 1.65: a provider can measure a window and no headline quota: Codebuff's
    /// subscription week without a credit cap, Kimi's 5-hour limit alone. Each
    /// window is published as measured, so the bars draw it
    /// (`WidgetProviderData.measuresWeek`, `measuresSession`), and the other
    /// as not, as its share would be the headline's 0.
    func testAWindowWithoutAQuotaIsPublishedAsMeasured() throws {
        func usage(_ name: String, _ tiers: [TierDTO]) -> ProviderUsage {
            ProviderUsage(
                provider: name, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "Unavailable", cost_status_week: "Unavailable", quota: nil, remaining: nil,
                tiers: tiers, status_text: "Connected", trend: [], recent_sessions: [], recent_errors: [])
        }
        let state = makeState()
        state.providers = [
            usage("Codebuff", [TierDTO(name: "Weekly", quota: 5_000, remaining: 4_000)]),
            usage("Kimi", [TierDTO(name: "5h Rate Limit", quota: 100, remaining: 80)]),
        ]
        let payload = state.widgetPayload()
        XCTAssertEqual(payload.providers.map(\.name), ["Codebuff", "Kimi"])

        let codebuff = try XCTUnwrap(payload.providers.first)
        XCTAssertNil(codebuff.quota)
        XCTAssertEqual(codebuff.hasWeeklyWindow, true)
        XCTAssertEqual(try XCTUnwrap(codebuff.weeklyPercent), 0.2, accuracy: 1e-9)
        XCTAssertEqual(codebuff.hasSessionWindow, false)
        XCTAssertNil(codebuff.sessionPercent)

        let kimi = try XCTUnwrap(payload.providers.last)
        XCTAssertNil(kimi.quota)
        XCTAssertEqual(kimi.hasSessionWindow, true)
        XCTAssertEqual(try XCTUnwrap(kimi.sessionPercent), 0.2, accuracy: 1e-9)
        // Its weekly share is the headline it falls back to, a 0 nobody
        // measured; the flag keeps it off the widgets.
        XCTAssertEqual(kimi.hasWeeklyWindow, false)
        XCTAssertEqual(kimi.weeklyPercent, 0)

        // Under the widget's key (`WidgetProviderData`, which SwiftPM does not build).
        struct WidgetSide: Decodable {
            struct Provider: Decodable { var hasWeeklyWindow: Bool? }
            var providers: [Provider]
        }
        let decoded = try JSONDecoder().decode(WidgetSide.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(decoded.providers.map(\.hasWeeklyWindow), [true, false])
    }

    /// No widget draws a share, a bar or a gauge that was not measured. Each
    /// read of a provider's share in the widget views is checked on its own
    /// line, or in a block opened by a line that checks it: the headline
    /// (`usagePercent`) by `hasQuota` or `gaugeProvider` (the first provider
    /// with a quota); the week (`weeklyUsed`) by those or `measuresWeek`; the
    /// 5-hour window (`sessionUsed`) by `measuresSession` only, as a quota does
    /// not say there is one (a weekly-only Claude plan).
    func testNoShareIsDrawnWithoutAQuota() throws {
        let model = try code("CLI Pulse Widgets/WidgetDataProvider.swift")
        // Computed from `quota`, which every payload has carried: no new key.
        XCTAssertTrue(model.contains("var hasQuota: Bool { (quota ?? 0) > 0 }"), "the quota rule changed")
        XCTAssertTrue(model.contains(#"var gaugeProvider: WidgetProviderData? { providers.first(where: \.hasQuota) }"#))
        XCTAssertTrue(model.contains("var shownProvider: WidgetProviderData? { gaugeProvider ?? providers.first }"))
        // The windows: the headline's as before with a quota, else only what
        // the app says it measured.
        XCTAssertTrue(model.contains("var hasWeeklyWindow: Bool? = nil"), "the widget no longer reads hasWeeklyWindow")
        XCTAssertTrue(model.contains("var measuresWeek: Bool { hasQuota || hasWeeklyWindow == true }"),
                      "the weekly rule changed")
        XCTAssertTrue(model.contains("var measuresSession: Bool { sessionPercent != nil || (hasQuota && showsSessionRow) }"),
                      "the 5-hour rule changed")
        XCTAssertTrue(model.contains("var hasShare: Bool { measuresWeek || measuresSession }"))

        var reads: [String: Int] = [:]
        for name in ["UsageOverviewWidget", "ProviderUsageWidget", "LockScreenWidget", "WatchComplicationWidget"] {
            let lines = try code("CLI Pulse Widgets/\(name).swift")
            let found = Self.sharesWithoutAQuota(in: lines)
            reads.merge(found.reads, uniquingKeysWith: +)
            XCTAssertEqual(found.unguarded, [], "\(name) draws a share that was not measured")
            for line in lines where line.hasPrefix("let gaugeProvider =") {
                XCTAssertEqual(line, "let gaugeProvider = entry.data.gaugeProvider", name)
            }
        }
        // Control: the scan finds the shares the widgets draw (the bars, and
        // the Lock Screen's and the watch's rows, read each window).
        XCTAssertGreaterThanOrEqual(reads["usagePercent", default: 0], 12, "\(reads)")
        XCTAssertGreaterThanOrEqual(reads["weeklyUsed", default: 0], 3, "\(reads)")
        XCTAssertGreaterThanOrEqual(reads["sessionUsed", default: 0], 3, "\(reads)")

        // Negative controls: 1.64's small ring, an else branch, and a branch
        // taken when there is no gauge provider are all found.
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "if let topProvider, let usedPercent {",
            "Circle()",
            ".trim(from: 0, to: min(topProvider.usagePercent, 1.0))",
            "}",
        ]).unguarded, [".trim(from: 0, to: min(topProvider.usagePercent, 1.0))"])
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "if p.hasQuota {", "EmptyView()", "} else {", "Gauge(value: p.weeklyUsed) {", "}", "}",
        ]).unguarded, ["Gauge(value: p.weeklyUsed) {"])
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "if entry.data.gaugeProvider == nil, let shown = entry.data.shownProvider {",
            "Gauge(value: shown.sessionUsed) {", "}", "}",
        ]).unguarded, ["Gauge(value: shown.sessionUsed) {"])
        // And the window rules: a weekly bar drawn because some share was
        // measured (Kimi's 5-hour limit, whose week is the headline's 0); a
        // 5-hour bar drawn because there is a quota (a weekly-only plan, whose
        // headline is the week); a check that is negated; and a headline read
        // under a window's check, which says nothing of a quota.
        let weekly = "countdownRow(L10n.widget.windowWeekly, spokenName: L10n.quotaTier.weekly, used: provider.weeklyUsed)"
        XCTAssertEqual(Self.sharesWithoutAQuota(in: ["if provider.hasShare {", weekly, "}"]).unguarded, [weekly])
        let fiveHour = "countdownRow(L10n.widget.window5h, spokenName: L10n.quotaTier.window5h, used: provider.sessionUsed)"
        XCTAssertEqual(Self.sharesWithoutAQuota(in: ["if provider.hasQuota {", fiveHour, "}"]).unguarded, [fiveHour])
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "if !p.measuresWeek {", "Gauge(value: p.weeklyUsed) {", "}", "}",
        ]).unguarded, ["Gauge(value: p.weeklyUsed) {"])
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "} else if p.measuresSession {", "shareRow(p, used: p.usagePercent, window: nil)", "}",
        ]).unguarded, ["shareRow(p, used: p.usagePercent, window: nil)"])
        // ...while the same reads under their own checks pass.
        XCTAssertEqual(Self.sharesWithoutAQuota(in: [
            "if provider.hasShare {", "if provider.measuresSession {", fiveHour, "}",
            "if provider.measuresWeek {", weekly, "}", "}",
        ]).unguarded, [])
    }

    /// The lines that read a provider's share (`usagePercent`, `sessionUsed`,
    /// `weeklyUsed`) where neither the line nor a block around it checks that
    /// it was measured, and how many reads of each there were.
    private static func sharesWithoutAQuota(in lines: [String]) -> (reads: [String: Int], unguarded: [String]) {
        let share = try! NSRegularExpression(pattern: #"\.(usagePercent|sessionUsed|weeklyUsed)\b"#)
        // The checks that say each share was measured.
        let checksFor = [
            "usagePercent": ["hasQuota", "gaugeProvider"],
            "weeklyUsed": ["hasQuota", "gaugeProvider", "measuresWeek"],
            "sessionUsed": ["measuresSession"],
        ]
        // Whether a line makes one of those checks: not when it takes the branch
        // for no such provider ("== nil"), or negates the check ("!p.hasQuota").
        func checks(_ line: String, any names: [String]) -> Bool {
            guard !line.contains("== nil"), !line.contains("== false") else { return false }
            return names.contains { name in
                line.contains(name) && line.range(of: #"![\w.]*"# + name, options: .regularExpression) == nil
            }
        }
        var openers: [String] = []
        var reads: [String: Int] = [:]
        var unguarded: [String] = []
        for line in lines {
            let matches = share.matches(in: line, range: NSRange(line.startIndex..., in: line))
            let names = matches.compactMap { match in
                Range(match.range(at: 1), in: line).map { String(line[$0]) }
            }
            for name in names { reads[name, default: 0] += 1 }
            let measured = names.allSatisfy { name in
                let accepted = checksFor[name] ?? []
                return checks(line, any: accepted) || openers.contains { checks($0, any: accepted) }
            }
            if !measured { unguarded.append(line) }
            for character in line {
                if character == "{" { openers.append(line) }
                if character == "}" { _ = openers.popLast() }
            }
        }
        return (reads, unguarded)
    }

    // MARK: - Which provider, and which are left out

    /// A quota partly used unless `left` says otherwise, and what was spent.
    private func row(_ name: String, left: Int = 60, week: Double = 0, thirtyDays: Double = 0,
                     tiers: [TierDTO] = []) -> ProviderUsage {
        ProviderUsage(
            provider: name, today_usage: 100, week_usage: 700, estimated_cost_today: 0, estimated_cost_week: week,
            estimated_cost_30_day: thirtyDays, cost_status_today: "Estimated", cost_status_week: "Estimated",
            quota: 100, remaining: left, tiers: tiers,
            status_text: "", trend: [], recent_sessions: [], recent_errors: [])
    }

    private func setEnabled(_ kind: ProviderKind, _ isEnabled: Bool, in state: AppState) {
        for index in state.providerConfigs.indices where state.providerConfigs[index].kind == kind {
            state.providerConfigs[index].isEnabled = isEnabled
        }
    }

    /// 1.68: the first row is the one a widget about one provider shows. Up to
    /// 1.67 only the first ten were sent, in the order they came.
    func testTheProviderUsedMostIsFirstAndNoneIsCut() {
        let state = makeState()
        let names = ProviderKind.offered.prefix(12).map(\.rawValue)
        XCTAssertEqual(names.count, 12)
        state.providers = names.enumerated().map { index, name in
            row(name, left: 10, week: index == 11 ? 80 : 1, thirtyDays: index == 11 ? 300 : 5)
        }
        state.updateCostSummary()
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), [names[11]] + names.prefix(11))
        XCTAssertTrue(state.widgetPayload().providers.allSatisfy { $0.isSwitchedOff == nil })
    }

    /// 1.68: a provider switched off is sent with a flag, for Siri, and is not
    /// the first while another is on.
    func testAProviderSwitchedOffIsSentWithAFlag() {
        let state = makeState()
        state.providers = [row("Codex", week: 80, thirtyDays: 300), row("Claude", week: 10, thirtyDays: 40)]
        state.updateCostSummary()
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), ["Codex", "Claude"], "control")

        setEnabled(.codex, false, in: state)
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), ["Claude", "Codex"])
        XCTAssertEqual(state.widgetPayload().providers.map(\.isSwitchedOff), [nil, true])

        // All off: the widgets have none left, Siri has them all.
        setEnabled(.claude, false, in: state)
        XCTAssertEqual(state.widgetPayload().providers.map(\.isSwitchedOff), [true, true])
    }

    /// A saved list of accounts gains no provider that came with a later
    /// version, and has no switch for it. Nobody switched that one off.
    func testAProviderWithoutASwitchIsNotSwitchedOff() {
        let state = makeState()
        state.providers = [row("Codex", week: 30, thirtyDays: 100), row("Claude", week: 10, thirtyDays: 40),
                           row("Grok", week: 80, thirtyDays: 300)]
        state.providerConfigs.removeAll { $0.kind == .grok }
        setEnabled(.codex, false, in: state)
        state.updateCostSummary()
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), ["Grok", "Codex", "Claude"])
        XCTAssertEqual(state.widgetPayload().providers.map(\.isSwitchedOff), [nil, true, nil])
    }

    /// 1.68: 100 of 100 that no window backs is a limit that could not be read
    /// (`hasQuotaReading`). The widgets drew it as 0% used. A full window is a
    /// reading, and the windows measured beside such a limit stay.
    func testALimitThatWasNotReadIsSentAsNone() throws {
        let state = makeState()
        let sonnetOnly = TierDTO(name: "Sonnet only", quota: 100, remaining: 30, reset_time: nil)
        let week = TierDTO(name: "Weekly", quota: 100, remaining: 30, reset_time: nil)
        state.providers = [row("Claude", left: 100, week: 80, thirtyDays: 300, tiers: [sonnetOnly, week]), row("Codex")]
        state.updateCostSummary()
        let payload = state.widgetPayload().providers
        XCTAssertEqual(payload.map(\.name), ["Codex", "Claude"], "one with a share to draw comes first")
        let claude = try XCTUnwrap(payload.last)
        XCTAssertNil(claude.quota)
        XCTAssertEqual(claude.usage, 100)
        XCTAssertEqual(claude.hasWeeklyWindow, true)
        XCTAssertEqual(try XCTUnwrap(claude.weeklyPercent), 0.7, accuracy: 1e-9)

        let fiveHours = TierDTO(name: "5h Window", quota: 100, remaining: 100, reset_time: nil, role: .primary)
        state.providers = [row("Claude", left: 100, week: 80, thirtyDays: 300, tiers: [fiveHours]), row("Codex")]
        state.updateCostSummary()
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), ["Claude", "Codex"])
        XCTAssertEqual(state.widgetPayload().providers.first?.quota, 100)
    }

    /// 1.68: a tool nobody prices has the card's "—" in the large Overview
    /// widget too (`ProviderUsage.hasCostSource`), and VoiceOver reads no cost
    /// for it. Up to 1.67 the widget said "$0.00", in green.
    func testACostNobodyCountsIsADashInTheLargeWidget() throws {
        // Its settings are a file in a folder that goes with the test.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WidgetNoDataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("settings").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let state = makeState(defaults: defaults)
        // Each "Estimated", as the account marks every row, and $0 today.
        state.providers = [row("Gemini"), row("Codex"), row("Claude"), row("Cursor", thirtyDays: 0.01)]
        let payload = state.widgetPayload()
        XCTAssertEqual(payload.providers.map(\.costToday), [0, 0, 0, 0], "control")

        // Under the widget's key (`WidgetProviderData`, which SwiftPM does not build).
        struct WidgetSide: Decodable {
            struct Provider: Decodable { var name: String; var hasNoCost: Bool? }
            var providers: [Provider]
        }
        let decoded = try JSONDecoder().decode(WidgetSide.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(decoded.providers.filter { $0.hasNoCost == true }.map(\.name), ["Gemini"])
        XCTAssertEqual(decoded.providers.filter { $0.hasNoCost == nil }.map(\.name).sorted(), ["Claude", "Codex", "Cursor"])

        let model = try code("CLI Pulse Widgets/WidgetDataProvider.swift")
        XCTAssertTrue(model.contains("var hasNoCost: Bool? = nil"), "the widget no longer reads hasNoCost")
        XCTAssertEqual(try block("var formattedCost: String", in: model), [
            "var formattedCost: String {",
            "hasNoCost == true ? ProviderUsageDays.unknownCostText : CostFormatter.format(costToday)",
            "}",
        ])
        let bars = try block("struct ProviderCountdownBars", in: code("CLI Pulse Widgets/UsageOverviewWidget.swift"))
        let cost = try XCTUnwrap(bars.firstIndex(of: "Text(provider.formattedCost)"))
        XCTAssertEqual(bars[cost + 2], ".foregroundStyle(provider.hasNoCost == true ? Color.secondary : Color.green)")
        let spoken = try XCTUnwrap(bars.firstIndex(of: ".accessibilityLabel(compact || provider.hasNoCost == true"))
        XCTAssertEqual(bars[spoken + 1], "? provider.name")
        // The row on screen and its spoken label; no other widget says a provider's cost.
        for (name, count) in [("UsageOverviewWidget", 2), ("ProviderUsageWidget", 0), ("LockScreenWidget", 0),
                              ("WatchComplicationWidget", 0)] {
            let reads = try code("CLI Pulse Widgets/\(name).swift").filter { $0.contains(".formattedCost") }
            XCTAssertEqual(reads.count, count, "\(name): \(reads)")
        }
    }

    /// The widget's half. Only `load` reads the payload, so every widget
    /// follows; and the Smart Stack score is of the share the app measured, not
    /// of today's tokens over a percentage.
    func testTheWidgetsLeaveOutAProviderSwitchedOffAndScoreTheShare() throws {
        let file = try code("CLI Pulse Widgets/WidgetDataProvider.swift")
        XCTAssertTrue(file.contains("var isSwitchedOff: Bool? = nil"), "the widget no longer reads isSwitchedOff")
        let load = try block("static func load() -> WidgetData {", in: file)
        let drop = try XCTUnwrap(load.firstIndex(of: "decoded.providers.removeAll { $0.isSwitchedOff == true }"),
                                 "the widgets show a provider that is switched off")
        XCTAssertLessThan(drop, try XCTUnwrap(load.firstIndex(of: "return decoded")))
        XCTAssertEqual(file.filter { $0.contains("decode(WidgetData.self") }.count, 1)

        let score = try block("var relevance: TimelineEntryRelevance?", in: file)
        XCTAssertTrue(score.contains(
            #"let topUsageRatio = data.providers.filter(\.hasQuota).map { Float($0.usagePercent) }.max() ?? 0"#), "\(score)")
        XCTAssertFalse(score.contains { $0.contains(".usage)") }, "\(score)")
    }

    /// 1.68: the two rings say that they show the share used, as the Mac's menu
    /// bar shows the same provider's share that is left.
    func testTheRingsSayUsed() throws {
        for name in ["UsageOverviewWidget", "ProviderUsageWidget"] {
            let lines = try code("CLI Pulse Widgets/\(name).swift")
            let number = try XCTUnwrap(lines.firstIndex(of: #"Text("\(usedPercent)%")"#), name)
            XCTAssertEqual(lines[number + 2], "Text(L10n.widget.used)", name)
        }
    }

    // MARK: - Signing out, and leaving Demo

    /// Not the app's bundle, so quarantined: nothing is written to the real
    /// widgets' data, or removed from it.
    private func makeState() -> AppState {
        let suite = "WidgetNoDataTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return makeState(defaults: defaults)
    }

    private func makeState(defaults: UserDefaults) -> AppState {
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(
                infoDictionary: ["CFBundleIdentifier": "com.example.clipulse"], environment: [:]),
            defaults: defaults,
            performLaunchSetup: false)
        XCTAssertFalse(state.runtimeEnvironment.capabilities.allowsWidgetPublishing)
        return state
    }

    /// A quota nobody measured ("100 of 100" from a helper up to 1.64) comes
    /// without usage: a widget would list a tool with nothing to show.
    func testAQuotaNobodyMeasuredIsNotPublished() {
        func row(_ name: String, remaining: Int) -> ProviderUsage {
            ProviderUsage(
                provider: name, today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "Estimated", cost_status_week: "Estimated", quota: 100, remaining: remaining,
                status_text: "Operational", trend: [], recent_sessions: [], recent_errors: [])
        }
        let state = makeState()
        state.providers = [row("Ollama", remaining: 100)]
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), [])
        state.providers = [row("Ollama", remaining: 100), row("Codex", remaining: 40)]
        XCTAssertEqual(state.widgetPayload().providers.map(\.name), ["Codex"])
    }

    /// Left set, the dedupe would skip the next account's first payload when
    /// it equals the one taken back, and the widgets would stay empty.
    func testASignedOutAppForgetsWhatItPublished() {
        let state = makeState()
        state.lastPublishedWidgetData = state.widgetPayload()
        state.applySignedOutState()
        XCTAssertNil(state.lastPublishedWidgetData)
    }

    /// The other half writes to the app group, which a test must not.
    func testThePublishedCopyIsRemovedOnTheQueueThatWritesIt() throws {
        let core = "CLIPulseCore/Sources/CLIPulseCore/"
        let refresh = try code(core + "DataRefreshManager.swift")
        XCTAssertEqual(try block("func clearWidgetData()", in: refresh), [
            "func clearWidgetData() {",
            "lastPublishedWidgetData = nil",
            "guard runtimeEnvironment.capabilities.allowsWidgetPublishing else {",
            "return",
            "}",
            "let store = storeWidgetData",
            "Self.widgetWriteQueue.async { store(nil) }",
            "}",
        ])
        // The same suite, key and queue as the write.
        let publish = try block("func publishWidgetData()", in: refresh)
        XCTAssertTrue(publish.contains("let store = storeWidgetData"), "\(publish)")
        XCTAssertTrue(publish.contains("Self.widgetWriteQueue.async { store(encoded) }"), "\(publish)")
        XCTAssertEqual(try block("var storeWidgetData:", in: code(core + "AppState.swift")), [
            "var storeWidgetData: @Sendable (Data?) -> Void = { encoded in",
            #"let group = UserDefaults(suiteName: "group.yyh.CLI-Pulse")"#,
            "if let encoded {",
            #"group?.set(encoded, forKey: "widgetData")"#,
            "} else {",
            #"group?.removeObject(forKey: "widgetData")"#,
            "}",
            "#if canImport(WidgetKit)",
            "WidgetCenter.shared.reloadAllTimelines()",
            "#endif",
            "}",
        ])
        // A read still out at the sign-out publishes nothing after the removal.
        let payload = try XCTUnwrap(publish.firstIndex(of: "let data = widgetPayload()"))
        XCTAssertEqual(publish[payload - 1], "guard isAuthenticated || isLocalMode else { return }",
                       "a signed-out app publishes")
        // Leaving Demo is a sign-out: Demo ends nowhere else.
        let auth = try code(core + "AuthManager.swift")
        XCTAssertTrue(try block("func signOut(onItsOwn: Bool)", in: auth).contains("applySignedOutState()"))
        XCTAssertEqual(auth.filter { $0 == "isDemoMode = false" }.count, 1)
    }

    /// An iPhone that signed out, or left Demo, under an earlier version
    /// starts signed out with those figures still in the widgets. Only when
    /// there is no session: an unreadable Keychain is not a sign-out, and a
    /// launch offline (`applyDeferredSessionRestore`) keeps them too.
    func testAnIPhoneThatStartsSignedOutEmptiesItsWidgets() throws {
        let auth = try code("CLIPulseCore/Sources/CLIPulseCore/AuthManager.swift")
        let restore = try block("public func restoreSession() async {", in: auth)
        let clears = restore.indices.filter { restore[$0].contains("clearWidgetData()") }
        XCTAssertEqual(clears.map { restore[$0] }, ["if accessRead == .absent { clearWidgetData() }"])
        let clear = try XCTUnwrap(clears.first)
        XCTAssertEqual(restore[(clear - 2)...(clear + 2)],
                       ["#else", "selectedTab = Self.signedOutLandingTab",
                        "if accessRead == .absent { clearWidgetData() }", "#endif", "case .failed:"])
        XCTAssertFalse(try block("func applyDeferredSessionRestore()", in: auth)
            .contains { $0.contains("clearWidgetData") })
        // Launched locked, it learns that after the unlock, and not from here.
        let deferred = try block("private func runDeferredSessionRestore() async {", in: auth)
        let late = try XCTUnwrap(deferred.firstIndex { $0.contains("clearWidgetData()") },
                                 "an iPhone launched locked keeps them")
        XCTAssertEqual(deferred[(late - 2)...(late + 2)], [
            "guard !isAuthenticated, !isDemoMode, !isLocalMode, mayHaveSession else {", "#if os(iOS)",
            "if read == .absent, !isAuthenticated, !isDemoMode, !isLocalMode { clearWidgetData() }",
            "#endif", "cancelDeferredSessionRestore()",
        ])
        // 1.65: and not while a sign-in is on its way.
        let waits = try XCTUnwrap(deferred.firstIndex(of: "guard !isSignInOut else { return postponeSessionRestore() }"))
        XCTAssertLessThan(waits, try XCTUnwrap(deferred.firstIndex(of: "let read = storedTokenRead")))
    }
}
