import Foundation

/// The plan for the QA build's offscreen renders of the macOS views: one run
/// per shipped language, each writing PNGs of the real views and a JSON
/// manifest, so a native speaker can review the Mac app without anyone
/// driving it on a screen.
///
/// Only the plan lives here — which launches may ask for it, which views are
/// drawn in what order, what the files are called, and what the manifest
/// says. The renderer that hosts the views is in the app target
/// (`QASnapshotRenderer.swift`), because the views live there, and it is
/// compiled only into the `Debug QA` configuration (`CLIPULSE_QA_RENDER`).
/// Nothing in this file draws, reads or writes a file, so a Release build
/// that carries it carries inert data.
///
/// How to run it: `docs/qa/macos-offscreen-renders.md`.
public enum QARenderSnapshot {

    // MARK: - Launch arguments

    /// `-CLIPulseRenderSnapshots <absolute output directory>` asks for a run.
    public static let outputArgument = "-CLIPulseRenderSnapshots"
    /// Optional `-CLIPulseRenderAppearance light|dark`; light by default.
    public static let appearanceArgument = "-CLIPulseRenderAppearance"
    /// The app's own language override, passed through the argument domain so
    /// the run never writes the choice into anyone's defaults.
    public static let localeOverrideArgument = "-" + LocaleOverrideStore.defaultsKey
    /// What AppKit and Foundation read the process language from.
    public static let appleLanguagesArgument = "-AppleLanguages"

    /// Optional `-CLIPulseRenderSet review|store`; `review` by default.
    public static let setArgument = "-CLIPulseRenderSet"

    public enum Appearance: String, CaseIterable, Codable, Sendable {
        case light
        case dark
    }

    /// Which surfaces a run draws.
    public enum RenderSet: String, CaseIterable, Codable, Sendable {
        /// Every surface in `catalog`, for native review of the Mac app.
        case review
        /// The Mac App Store screenshots: `storeCatalog` only, surfaces whose
        /// visible UI is the same in the QA render and in the Mac App Store
        /// build. See docs/qa/macos-offscreen-renders.md, "The store set".
        case store

        /// Pixels per point. The store set is drawn at 3x, so the App Store
        /// panel downscales it rather than blowing up a 2x render.
        public var scale: Int {
            switch self {
            case .review: return 2
            case .store: return 3
            }
        }

        /// The manifest's file name in the output directory.
        public var manifestFileName: String {
            switch self {
            case .review: return "manifest.json"
            case .store: return "render.json"
            }
        }
    }

    public struct Request: Equatable, Sendable {
        public let outputDirectory: URL
        public let language: String
        public let appearance: Appearance
        public let set: RenderSet

        public init(
            outputDirectory: URL,
            language: String,
            appearance: Appearance,
            set: RenderSet = .review
        ) {
            self.outputDirectory = outputDirectory
            self.language = language
            self.appearance = appearance
            self.set = set
        }

        /// Every render of this run is drawn at this backing scale.
        public var scale: Int { self.set.scale }
    }

    public enum Resolution: Equatable, Sendable {
        /// No render was asked for: start the app as usual.
        case notRequested
        /// A render was asked for and cannot be honoured. The process must
        /// exit with the reason rather than start the app, so a mistyped
        /// argument never becomes an ordinary launch on someone's screen.
        case refused(String)
        case render(Request)
    }

    /// Decides what a launch with these arguments does.
    ///
    /// The checks are the contract the renderer relies on:
    /// * only the QA build, launched with its isolated home, may render —
    ///   the same `isQA && isLaunchSafe` test that guards every QA launch;
    /// * the language comes from BOTH the app's override and `AppleLanguages`,
    ///   and they must agree, so app strings (CLIPulseCore's catalogue) and
    ///   framework strings (AppKit, formatters) are in the same language;
    /// * each argument appears once, because which duplicate the argument
    ///   domain keeps is not something to depend on.
    public static func resolve(
        arguments: [String],
        runtime: CLIPulseRuntimeEnvironment
    ) -> Resolution {
        let parsed = ArgumentScan(arguments)
        guard parsed.count(of: outputArgument) > 0 else {
            return .notRequested
        }
        guard runtime.isQA, runtime.isLaunchSafe else {
            return .refused(
                "offscreen rendering exists only in the QA build, launched with "
                    + "CFFIXED_USER_HOME inside /private/tmp/clipulse-qa-home"
            )
        }
        for argument in [
            outputArgument, localeOverrideArgument,
            appleLanguagesArgument, appearanceArgument, setArgument,
        ] where parsed.count(of: argument) > 1 {
            return .refused("\(argument) is given more than once")
        }
        guard let output = parsed.value(of: outputArgument), !output.isEmpty else {
            return .refused("\(outputArgument) needs an output directory")
        }
        guard (output as NSString).isAbsolutePath else {
            return .refused("\(outputArgument) needs an absolute path, got \(output)")
        }
        guard let language = parsed.value(of: localeOverrideArgument) else {
            return .refused(
                "\(localeOverrideArgument) <language> is required, so the "
                    + "app's own strings are in the language being rendered"
            )
        }
        guard LocaleOverrideStore.shippedLocalizations.contains(language) else {
            return .refused(
                "\(language) is not a shipped localization ("
                    + LocaleOverrideStore.shippedLocalizations.joined(separator: ", ")
                    + ")"
            )
        }
        guard let rawLanguages = parsed.value(of: appleLanguagesArgument),
              let appleLanguages = appleLanguagesList(rawLanguages),
              let first = appleLanguages.first
        else {
            return .refused(
                "\(appleLanguagesArgument) \"(\(language))\" is required, so "
                    + "AppKit and formatters use the language being rendered"
            )
        }
        guard first == language else {
            return .refused(
                "\(appleLanguagesArgument) starts with \(first) but "
                    + "\(localeOverrideArgument) is \(language)"
            )
        }
        var appearance = Appearance.light
        if parsed.count(of: appearanceArgument) > 0 {
            guard let raw = parsed.value(of: appearanceArgument),
                  let chosen = Appearance(rawValue: raw)
            else {
                return .refused(
                    "\(appearanceArgument) must be one of "
                        + Appearance.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            appearance = chosen
        }
        var set = RenderSet.review
        if parsed.count(of: setArgument) > 0 {
            guard let raw = parsed.value(of: setArgument),
                  let chosen = RenderSet(rawValue: raw)
            else {
                return .refused(
                    "\(setArgument) must be one of "
                        + RenderSet.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            set = chosen
        }
        return .render(Request(
            outputDirectory: URL(fileURLWithPath: output, isDirectory: true)
                .standardizedFileURL,
            language: language,
            appearance: appearance,
            set: set
        ))
    }

    /// `AppleLanguages` as the argument domain reads it: an old-style
    /// property-list array such as `(zh-Hant)` or `("zh-Hant", en)`. A bare
    /// string is not an array, and the system does not treat it as a list.
    static func appleLanguagesList(_ raw: String) -> [String]? {
        guard let list = try? PropertyListSerialization.propertyList(
            from: Data(raw.utf8), options: [], format: nil
        ) as? [String], !list.isEmpty else {
            return nil
        }
        return list
    }

    /// `-key value` pairs in the order given. A value is the next argument
    /// unless that is another `-key`.
    private struct ArgumentScan {
        private var pairs: [(key: String, value: String?)] = []

        init(_ arguments: [String]) {
            var index = arguments.startIndex
            if index < arguments.endIndex { index += 1 }  // argv[0]
            while index < arguments.endIndex {
                let argument = arguments[index]
                guard argument.hasPrefix("-") else {
                    index += 1
                    continue
                }
                let next = index + 1
                if next < arguments.endIndex, !arguments[next].hasPrefix("-") {
                    pairs.append((argument, arguments[next]))
                    index += 2
                } else {
                    pairs.append((argument, nil))
                    index += 1
                }
            }
        }

        func count(of key: String) -> Int {
            pairs.filter { $0.key == key }.count
        }

        func value(of key: String) -> String? {
            pairs.first { $0.key == key }?.value
        }
    }

    // MARK: - What is drawn

    /// The production first-run wizard (`LegacyOnboardingWizardView`) has
    /// this many steps: welcome, features, privacy, sign-in, pair.
    public static let legacyOnboardingStepCount = 5

    /// The signed-out shell's tabs worth drawing: the ones whose empty state
    /// differs from the demo's. Machine and Pet do not depend on sign-in.
    public static let signedOutTabs: [AppState.Tab] = [
        .overview, .providers, .sessions, .alerts, .settings,
    ]

    /// The provider editor is drawn for the kinds the QA build seeds
    /// accounts for (`QAExperienceSeed`).
    public static let providerEditorKinds: [ProviderKind] = [.codex, .claude, .gemini]

    /// v1.57: the usage panel's provider mode is drawn for the two providers
    /// the scanner reads, Codex with its chart in tokens and Claude in cost
    /// (`providerPanelMetric`), from `DemoDataProvider.providerPanelSample`.
    public static let providerPanelKinds: [ProviderKind] = [.codex, .claude]

    /// v1.57: the usage panel as a Demo provider card's small chart opens it
    /// (`providerCardPanel`): the providers whose Demo cards draw a chart.
    public static let providerCardPanelKinds: [ProviderKind] = [.codex, .claude]

    /// The metric the provider panel of `kind` is drawn in, so the review set
    /// shows both.
    public static func providerPanelMetric(_ kind: ProviderKind) -> UsageChartMetric {
        kind == .claude ? .cost : .tokens
    }

    /// 30 days of scan rows for one provider, for the provider-panel renders:
    /// several models a day, idle days and quieter weekends. Deterministic
    /// (`DemoDataProvider.unit`, a SplitMix64 step), so every language draws
    /// the same figures. Demo mode never shows these: its Mac scan is its own
    /// (`DemoDataProvider.macScan`), the account's synced rows.
    ///
    /// Codex rows follow OpenAI's convention, input including the cached
    /// input. One Codex model is priced at a borrowed rate ("≈"), and Claude
    /// has a third-party model behind Claude Code that has no rate on a few
    /// days, so the renders show both marks and the coverage line.
    public static func providerPanelSample(
        _ kind: ProviderKind, days: Int = 30, today: Date = Date(), timeZone: TimeZone = .current
    ) -> [CostUsageScanResult.DailyEntry] {
        struct Model {
            let name: String
            let share: Double          // of the day's tokens
            let usdPerMillion: Double? // nil: no rate
            let approximate: Bool
        }
        let isCodex = kind == .codex
        let models: [Model] = isCodex
            ? [Model(name: "gpt-5.1-codex", share: 0.64, usdPerMillion: 0.30, approximate: false),
               Model(name: "gpt-5-codex", share: 0.27, usdPerMillion: 0.30, approximate: false),
               Model(name: "gpt-5.1-codex-mini", share: 0.09, usdPerMillion: 0.06, approximate: true)]
            : [Model(name: "claude-sonnet-4-5", share: 0.70, usdPerMillion: 0.55, approximate: false),
               Model(name: "claude-opus-4-1", share: 0.22, usdPerMillion: 2.70, approximate: false),
               Model(name: "claude-haiku-4-5", share: 0.08, usdPerMillion: 0.18, approximate: false),
               Model(name: "glm-4.6", share: 0.12, usdPerMillion: nil, approximate: false)]
        let salt: UInt64 = isCodex ? 40 : 60
        let peak = isCodex ? 21_000_000.0 : 34_000_000.0
        let calendar = DayKey.calendar(in: timeZone)
        var rows: [CostUsageScanResult.DailyEntry] = []
        for offset in 0..<max(1, days) {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = DayKey.string(from: date, in: timeZone)
            guard DemoDataProvider.unit(offset, salt + 1) < 0.86 else { continue }   // an idle day
            let weekday = calendar.component(.weekday, from: date)
            let weekend = weekday == 1 || weekday == 7
            let dayTokens = peak * (weekend ? 0.3 : 1) * (0.25 + 0.75 * DemoDataProvider.unit(offset, salt + 2))
            for (index, model) in models.enumerated() {
                // The third-party model only on some days; the cheaper ones not every day.
                let presence = DemoDataProvider.unit(offset, salt + 10 + UInt64(index))
                if model.usdPerMillion == nil, presence > 0.25 { continue }
                if index > 0, presence > 0.8 { continue }
                let tokens = Int(dayTokens * model.share * (0.7 + 0.6 * DemoDataProvider.unit(offset, salt + 20 + UInt64(index))))
                guard tokens > 0 else { continue }
                let output = tokens / (isCodex ? 160 : 40)
                let cost = model.usdPerMillion.map { (Double(tokens) / 1e6 * $0 * 100).rounded() / 100 }
                if isCodex {
                    let input = tokens - output
                    rows.append(.init(date: key, provider: kind.rawValue, model: model.name,
                                      inputTokens: input, cachedTokens: input * 9 / 10, outputTokens: output,
                                      costUSD: cost, priceIsApproximate: model.approximate))
                } else {
                    let cached = (tokens - output) * 93 / 100
                    rows.append(.init(date: key, provider: kind.rawValue, model: model.name,
                                      inputTokens: tokens - output - cached, cachedTokens: cached,
                                      outputTokens: output, costUSD: cost, priceIsApproximate: model.approximate))
                }
            }
        }
        return rows
    }

    /// The provider-panel sample as the account syncs it (`get_daily_usage`):
    /// the cost each device uploaded, and a model with no rate arriving with a
    /// cost of 0 (`APIClient.syncDailyUsage`). What the iPhone card reads.
    public static func providerPanelSyncedSample(
        _ kind: ProviderKind, today: Date = Date(), timeZone: TimeZone = .current
    ) -> [DailyUsage] {
        providerPanelSample(kind, today: today, timeZone: timeZone).map {
            DailyUsage(date: $0.date, provider: $0.provider, model: $0.model,
                       inputTokens: $0.inputTokens, cachedTokens: $0.cachedTokens,
                       outputTokens: $0.outputTokens, cost: $0.costUSD ?? 0)
        }
    }

    /// v1.58: the synced Claude sample with two days whose every row arrived
    /// with a cost of 0, so nothing of their cost is known
    /// (`ProviderUsageDays.Day.costIsUnknown`): the latest day with usage
    /// before today, and the eighth before it. The `chart-cost-unknown-days`
    /// render draws the cost charts' grey stubs from it. Deterministic.
    public static func costUnknownSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> (rows: [DailyUsage], unknownDays: [String]) {
        let rows = providerPanelSyncedSample(.claude, today: today, timeZone: timeZone)
        let todayKey = DayKey.string(from: today, in: timeZone)
        let active = Array(Set(rows.map(\.date))).filter { $0 < todayKey }.sorted(by: >)
        let unknown = [active.first, active.count > 8 ? active[8] : nil].compactMap { $0 }
        let zeroed = rows.map { row -> DailyUsage in
            guard unknown.contains(row.date) else { return row }
            return DailyUsage(date: row.date, provider: row.provider, model: row.model,
                              inputTokens: row.inputTokens, cachedTokens: row.cachedTokens,
                              outputTokens: row.outputTokens, cost: 0)
        }
        return (zeroed, unknown)
    }

    /// v1.58: the synced Claude sample with every row arriving with a cost of
    /// 0, so no day's cost is known: the cost charts draw nothing but stubs,
    /// on an axis without figures (`chart-cost-unknown-every-day`).
    /// Deterministic.
    public static func costAllUnknownSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> [DailyUsage] {
        providerPanelSyncedSample(.claude, today: today, timeZone: timeZone).map {
            DailyUsage(date: $0.date, provider: $0.provider, model: $0.model,
                       inputTokens: $0.inputTokens, cachedTokens: $0.cachedTokens,
                       outputTokens: $0.outputTokens, cost: 0)
        }
    }

    /// v1.58: this Mac's Claude sample scan with one day none of whose models
    /// had a rate on this Mac (every row's cost missing): the latest day with
    /// usage before today. Its cost is "≥$0.00", and the provider panel's
    /// line for it, selected, says "cost unknown"
    /// (`panel-provider-no-rate-day-claude`). Deterministic.
    public static func noRateDaySample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> (rows: [CostUsageScanResult.DailyEntry], day: String?) {
        let rows = providerPanelSample(.claude, today: today, timeZone: timeZone)
        let todayKey = DayKey.string(from: today, in: timeZone)
        let day = Set(rows.map(\.date)).filter { $0 < todayKey }.max()
        let unpriced = rows.map { row -> CostUsageScanResult.DailyEntry in
            guard row.date == day else { return row }
            return CostUsageScanResult.DailyEntry(
                date: row.date, provider: row.provider, model: row.model,
                inputTokens: row.inputTokens, cachedTokens: row.cachedTokens,
                outputTokens: row.outputTokens, costUSD: nil)
        }
        return (unpriced, day)
    }

    /// v1.58: two sessions a Mac lists from its own session logs, beside
    /// Demo's process-scan rows (`demo-sessions-with-logs`): one written two
    /// minutes before `now` (Recent activity), one twelve (Recent). Demo has
    /// none, since every session the account holds is a process-scan row.
    /// Invented names.
    public static func logSessionsSample(now: Date) -> [SessionRecord] {
        let formatter = ISO8601DateFormatter()
        func row(_ id: String, _ name: String, _ provider: String, _ project: String,
                 ago: TimeInterval, usage: Int, cost: Double, requests: Int) -> SessionRecord {
            let at = formatter.string(from: now.addingTimeInterval(-ago))
            return SessionRecord(
                id: id, name: name, provider: provider, project: project, device_name: "MacBook Pro",
                started_at: formatter.string(from: now.addingTimeInterval(-ago - 1_800)), last_active_at: at,
                status: "Running", total_usage: usage, estimated_cost: cost, cost_status: "Estimated",
                requests: requests, error_count: 0)
        }
        return [
            row("jsonl-claude-qa-1", "Claude · demo-app", "Claude", "demo-app",
                ago: 120, usage: 184_000, cost: 0.62, requests: 14),
            row("jsonl-codex-qa-2", "Codex · sample-service", "Codex", "sample-service",
                ago: 720, usage: 52_300, cost: 0.11, requests: 5),
        ]
    }

    /// v1.58: this Mac's scan for the Claude card with message counts
    /// (`card-claude-this-mac-messages`): the provider-panel sample's Claude
    /// rows and, each day, the message-count bucket the scanner writes
    /// (`ScanEntry.messageBucketModel`), about one message per 40K tokens, a
    /// heavy month (a busy day near 850). Demo's own Claude card shows
    /// messages too, from its Mac's scan (`DemoDataProvider.macScan`); this
    /// sample's tokens and costs run wider than Demo's, so the card's usage
    /// layouts are reviewed with longer figures. Deterministic.
    public static func claudeMessagesScanSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> [CostUsageScanResult.DailyEntry] {
        let rows = providerPanelSample(.claude, today: today, timeZone: timeZone)
        var tokensByDay: [String: Int] = [:]
        for row in rows {
            tokensByDay[row.date, default: 0] += row.inputTokens + row.cachedTokens + row.outputTokens
        }
        let buckets = tokensByDay.keys.sorted().map { day in
            CostUsageScanResult.DailyEntry(
                date: day, provider: ProviderKind.claude.rawValue, model: ScanEntry.messageBucketModel,
                inputTokens: 0, cachedTokens: 0, outputTokens: 0, costUSD: nil,
                messageCount: max(1, (tokensByDay[day] ?? 0) / 40_000))
        }
        return rows + buckets
    }

    #if os(macOS)
    /// 1.68: a provider that bills by use and has no limits, as its collector
    /// and `combineCollectorSources` leave it (`card-source-lines`). Invented
    /// figures.
    public static func monthlyTotalSample() -> ProviderUsage {
        MistralCollector.buildResult(.init(
            totalCost: 1.2345, currency: "EUR", currencySymbol: "€", totalTokens: 1_234,
            startDate: nil, endDate: nil)).withoutVendorTotals.usage
    }
    #endif

    /// v1.58 (P1-4): the sample rows of `providerPanelSample`, split by
    /// project, for the provider-panel renders and the Top Projects states
    /// (`QARenderSurface.topProjectsStates`). Invented folders under
    /// `/Users/sample/Projects`, more than a list shows (so "Top 5 of 7"),
    /// a name long enough to be cut, and for Codex a share whose logs name
    /// no folder ("Unknown"). Each row is apportioned in whole tokens and
    /// cents, so the projects add up to the rows exactly; a model with no
    /// rate leaves its projects without one too. Deterministic, like the rows.
    public static func providerPanelProjectsSample(
        _ kind: ProviderKind, days: Int = 30, today: Date = Date(), timeZone: TimeZone = .current
    ) -> [CostUsageScanResult.ProjectEntry] {
        let shares: [(name: String?, share: Double)] = kind == .codex
            ? [("demo-app", 0.38), ("api-gateway", 0.19), ("customer-analytics-dashboard-monorepo", 0.13),
               (nil, 0.11), ("infra-scripts", 0.08), ("docs", 0.06), ("design-system", 0.05)]
            : [("demo-app", 0.30), ("api-gateway", 0.27), ("mobile-client", 0.18), ("design-system", 0.11),
               ("customer-analytics-dashboard-monorepo", 0.09), ("docs", 0.05)]
        let projects = shares.map { share in
            share.name.map { ProjectIdentity.folder(sampleProjectsFolder + "/" + $0) } ?? .unknown
        }
        let salt: UInt64 = kind == .codex ? 400 : 600
        var entries: [CostUsageScanResult.ProjectEntry] = []
        for (index, row) in providerPanelSample(kind, days: days, today: today, timeZone: timeZone).enumerated() {
            let weights = shares.enumerated().map { offset, share in
                share.share * (0.7 + 0.6 * DemoDataProvider.unit(index, salt + UInt64(offset)))
            }
            let inputs = DemoDataProvider.apportion(row.inputTokens, by: weights)
            let cached = DemoDataProvider.apportion(row.cachedTokens, by: weights)
            let outputs = DemoDataProvider.apportion(row.outputTokens, by: weights)
            let cents = row.costUSD.map { DemoDataProvider.apportion(Int(($0 * 100).rounded()), by: weights) }
            for offset in projects.indices
            where inputs[offset] > 0 || cached[offset] > 0 || outputs[offset] > 0 || (cents?[offset] ?? 0) > 0 {
                entries.append(.init(
                    provider: row.provider, project: projects[offset], date: row.date, model: row.model,
                    inputTokens: inputs[offset], cachedTokens: cached[offset], outputTokens: outputs[offset],
                    costUSD: cents.map { Double($0[offset]) / 100 }, priceIsApproximate: row.priceIsApproximate))
            }
        }
        return entries
    }

    /// Where the sample projects live. Invented.
    public static let sampleProjectsFolder = "/Users/sample/Projects"

    /// v1.58 (P1-4): three Codex projects for the states strips, the last
    /// of them run only on a model with no rate, so its line reads "No rate"
    /// (ranked last by cost, it never shows among the panel sample's top
    /// five). Over the last two days ending `today`.
    public static func projectsNoRateSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> [CostUsageScanResult.ProjectEntry] {
        let calendar = DayKey.calendar(in: timeZone)
        let days = [0, 1].map { offset -> String in
            let date = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
            return DayKey.string(from: date, in: timeZone)
        }
        let rows: [(name: String, model: String, input: Int, output: Int, cost: Double?)] = [
            ("demo-app", "gpt-5.5", 186_000, 14_200, 3.12),
            ("api-gateway", "gpt-5.5", 64_500, 5_100, 1.07),
            ("prototype-lab", "local-preview", 41_800, 2_600, nil),
        ]
        return days.flatMap { day in
            rows.map { row in
                CostUsageScanResult.ProjectEntry(
                    provider: ProviderKind.codex.rawValue,
                    project: .folder(sampleProjectsFolder + "/" + row.name), date: day, model: row.model,
                    inputTokens: row.input, cachedTokens: 0, outputTokens: row.output, costUSD: row.cost)
            }
        }
    }

    /// v1.58 (P1-5): the panel sample's project rows of `kind`
    /// (`providerPanelProjectsSample`) cut into sessions of four days each
    /// (`DemoDataProvider.sessions`), so they add up to the rows exactly:
    /// several sessions per project, some with more than one model, Claude's
    /// with up to four subagents and Codex's up to two, an "Unknown" Codex
    /// session, and the latest last active before `today`. Deterministic.
    public static func providerPanelSessionsSample(
        _ kind: ProviderKind, days: Int = 30, today: Date = Date(), timeZone: TimeZone = .current
    ) -> (entries: [CostUsageScanResult.SessionEntry], details: [CostUsageScanResult.SessionDetail]) {
        DemoDataProvider.sessions(
            from: providerPanelProjectsSample(kind, days: days, today: today, timeZone: timeZone),
            daysPerSession: 4, now: today, timeZone: timeZone, salt: kind == .codex ? 820 : 840)
    }

    /// v1.58 (P1-5): `projectsNoRateSample` as sessions, a session per
    /// project over its two days: the last of them has no rate.
    public static func sessionsNoRateSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> (entries: [CostUsageScanResult.SessionEntry], details: [CostUsageScanResult.SessionDetail]) {
        DemoDataProvider.sessions(
            from: projectsNoRateSample(today: today, timeZone: timeZone),
            daysPerSession: 2, now: today, timeZone: timeZone, salt: 860)
    }

    /// v1.58 (P1-5): the Sessions card's edge cases, from rows of their own
    /// over the last two days ending `today`: two Codex sessions, one in a
    /// folder whose name is too long for the line (cut in the middle) whose
    /// cost runs to four figures and is a lower bound (part of it ran on a
    /// model with no rate, "≥$1,234.56"); and a single Claude session, its
    /// list "1 session".
    public static func sessionsEdgeSample(
        today: Date = Date(), timeZone: TimeZone = .current
    ) -> (
        entries: [CostUsageScanResult.SessionEntry], details: [CostUsageScanResult.SessionDetail],
        projects: [CostUsageScanResult.ProjectEntry]
    ) {
        let calendar = DayKey.calendar(in: timeZone)
        let yesterday = DayKey.string(from: calendar.date(byAdding: .day, value: -1, to: today) ?? today, in: timeZone)
        let todayKey = DayKey.string(from: today, in: timeZone)
        let long = ProjectIdentity.folder(sampleProjectsFolder + "/customer-analytics-dashboard-monorepo-legacy-migration")
        let demo = ProjectIdentity.folder(sampleProjectsFolder + "/demo-app")
        let rows: [(session: String, provider: ProviderKind, project: ProjectIdentity, day: String, model: String,
                    input: Int, cached: Int, output: Int, cost: Double?)] = [
            ("codex:edge-long", .codex, long, yesterday, "gpt-5.5", 412_600_000, 371_300_000, 2_180_000, 1_034.56),
            ("codex:edge-long", .codex, long, todayKey, "gpt-5.5", 80_400_000, 72_100_000, 410_000, 200),
            ("codex:edge-long", .codex, long, todayKey, "local-preview", 1_250_000, 0, 42_000, nil),
            ("codex:edge-demo", .codex, demo, todayKey, "gpt-5.5", 3_400_000, 2_900_000, 61_000, 7.48),
            ("claude:edge-one", .claude, demo, todayKey, "claude-sonnet-4-5", 18_200, 2_410_000, 64_000, 3.27),
        ]
        let entries = rows.map {
            CostUsageScanResult.SessionEntry(
                provider: $0.provider.rawValue, session: $0.session, date: $0.day, model: $0.model,
                inputTokens: $0.input, cachedTokens: $0.cached, outputTokens: $0.output, costUSD: $0.cost)
        }
        let projects = rows.map {
            CostUsageScanResult.ProjectEntry(
                provider: $0.provider.rawValue, project: $0.project, date: $0.day, model: $0.model,
                inputTokens: $0.input, cachedTokens: $0.cached, outputTokens: $0.output, costUSD: $0.cost)
        }
        let details = [
            CostUsageScanResult.SessionDetail(
                provider: ProviderKind.codex.rawValue, key: "codex:edge-long", project: long,
                lastActivity: today.addingTimeInterval(-40 * 60), subagentLastDays: [todayKey, todayKey, yesterday]),
            CostUsageScanResult.SessionDetail(
                provider: ProviderKind.codex.rawValue, key: "codex:edge-demo", project: demo,
                lastActivity: today.addingTimeInterval(-3 * 3600)),
            CostUsageScanResult.SessionDetail(
                provider: ProviderKind.claude.rawValue, key: "claude:edge-one", project: demo,
                lastActivity: today.addingTimeInterval(-25 * 60), subagentLastDays: [todayKey]),
        ]
        return (entries, details, projects)
    }

    /// Every surface, in drawing order. The order is also the state order:
    /// everything signed out comes before Demo mode is entered, because the
    /// renderer, like the app, has no way back out of it.
    public static var catalog: [QARenderSurface] {
        var surfaces: [QARenderSurface] = [.firstLaunch]
        surfaces += (0..<legacyOnboardingStepCount).map { .legacyOnboarding(step: $0) }
        surfaces += AgentSetupStep.allCases
            .filter { $0 != .completed }
            .map { .onboarding($0) }
        surfaces += QARenderFinishMode.allCases.map { .onboardingFinished($0) }
        surfaces.append(.localScanConsent)
        surfaces.append(.setupOverview)
        surfaces.append(.localScanConsentOlderLogs)
        surfaces.append(.folderAccessScanOff)
        surfaces += signedOutTabs.map { .signedOut($0) }
        surfaces += [.signedOutPasswordSignIn, .signedOutDeveloperIDSignIn]
        surfaces += AppState.Tab.visibleCases
            .filter { $0 != .settings }
            .map { .demo($0) }
        surfaces += QARenderSettingsSection.allCases.map { .demoSettings($0) }
        surfaces += [.demoUpgradePrompt, .demoAgentSetupRerun, .demoRetiredProviderNotice]
        surfaces.append(.demoSettingsWebhookFilter)
        surfaces += [.about, .subscription]
        surfaces += providerEditorKinds.map { .providerEditor($0) }
        surfaces.append(.usageDashboardPanel)
        surfaces.append(.usageDashboardPanelCost)
        surfaces += providerPanelKinds.map { .providerUsagePanel($0) }
        surfaces += providerCardPanelKinds.map { .providerCardPanel($0) }
        surfaces += [.providerUsageCardHistory, .firstRunWelcome]
        surfaces.append(.setupStates)
        surfaces.append(.codexResetCreditsStates)
        surfaces.append(.antigravityHUDStates)
        surfaces.append(.collectorReasons)
        surfaces.append(.webhookEventFilterStates)
        surfaces.append(.signInWindowStates)
        surfaces += [.costUnknownDays, .claudeCardThisMacMessages]
        surfaces += [
            .costUnknownEveryDay, .providerPanelCostUnknown, .providerPanelNoRateDay,
            .usageDashboardPanelCostUnknown, .demoSessionsWithLogs, .cardSourceLines,
        ]
        surfaces.append(.topProjectsStates)
        surfaces.append(.panelProjectsStates)
        surfaces.append(.panelSessionsStates)
        surfaces += [.panelSessionsMoreStates, .providerUsagePanelLaptop]
        surfaces.append(.sessionNotebookStates)
        surfaces += QARenderPrivacySurface.allCases.map { .hidePersonalInfo($0) }
        return surfaces
    }

    /// `01-first-launch.png`, and `01-first-launch-p2.png` for the second
    /// page of a view taller than its window.
    public static func fileName(index: Int, surface: QARenderSurface, page: Int) -> String {
        let number = String(format: "%02d", index + 1)
        let suffix = page > 1 ? "-p\(page)" : ""
        return "\(number)-\(surface.id)\(suffix).png"
    }

    // MARK: - The store set

    /// The Mac App Store screenshots, in listing order. `id` is the file stem
    /// the App Store pipeline uses (`NN_<screen>`, scripts/appstore_screenshots.py
    /// MAC SCREENS names the same six in the same order).
    ///
    /// Only surfaces whose visible UI does not depend on anything that differs
    /// between the QA render (Debug, unsandboxed, channel `qa`) and the Mac App
    /// Store build (Release, sandboxed, production): `storeSurfaceProblem`
    /// says which, and why the others are left out.
    ///
    /// v1.58: `projects` is the Providers tab with the Codex card's usage
    /// panel beside it, the panel's provider mode, where this Mac's Projects
    /// and Sessions cards are (P1-4, P1-5). That mode is about 1,200 points
    /// tall with them, so it scrolls on every laptop screen; the panel is
    /// framed as one (`storeProviderPanel*`). The Overview's first page
    /// (`overview`, `usage_history`) is `.firstClear`: it ends inside the
    /// Cost Summary card, whose rows wrap differently in each language.
    public static var storeCatalog: [QARenderStoreShot] {
        let rows: [(String, QARenderSurface, QARenderStoreShot.Page, QARenderStoreShot.Panel?)] = [
            ("overview", .demo(.overview), .firstClear, nil),
            ("providers", .demo(.providers), .first, nil),
            ("usage_history", .demo(.overview), .firstClear, .usageDashboard),
            ("projects", .demo(.providers), .first, .provider(.codex)),
            ("cost", .demo(.overview), .lastAligned, nil),
            ("alerts", .demo(.alerts), .first, nil),
            ("pulse_cat", .demo(.pet), .first, nil),
        ]
        return rows.enumerated().map { offset, row in
            let number = offset + 1
            return QARenderStoreShot(
                id: (number < 10 ? "0" : "") + "\(number)_\(row.0)",
                screen: row.0,
                surface: row.1,
                page: row.2,
                panel: row.3
            )
        }
    }

    /// The tabs a store shot may show. Every other popover surface differs in
    /// the Mac App Store build, or sells something it does not have:
    /// * Sessions: offers helper control of Claude sessions and, unsandboxed,
    ///   the in-app terminal; the Mac App Store build ships neither.
    /// * Machine: reads a helper the QA build refuses, and shows another
    ///   affordance under the sandbox.
    /// * Settings: hides Companion CLI in QA (shown in the Mac App Store build),
    ///   and its account and helper rows are not the store build's.
    /// * setup and signed-out pages: the QA build turns setup v2 on.
    public static let storeTabs: Set<AppState.Tab> = [.overview, .providers, .alerts, .pet]

    /// Why `shot` may not be in the store set, or nil when it may. A
    /// diagnostic for the QA renderer's log and the tests, never shown in the
    /// app (hardcoded_ui_strings_baseline.json).
    public static func storeSurfaceProblem(_ shot: QARenderStoreShot) -> String? {
        guard case .demo(let tab) = shot.surface else {
            return "\(shot.id): \(shot.surface.id) is not a Demo-mode popover tab, and setup, signed-out, Settings, window and menu surfaces differ in the Mac App Store build"
        }
        guard storeTabs.contains(tab) else {
            return "\(shot.id): the \(tab.rawValue) tab differs in the Mac App Store build (helper, sandbox or QA-channel UI)"
        }
        if tab == .pet, shot.page != .first {
            return "\(shot.id): only the Pet tab's first page is free of the Debug build's test buttons at the bottom of the tab"
        }
        switch shot.panel {
        case .usageDashboard?:
            if tab != .overview {
                return "\(shot.id): the Usage Dashboard slides out of the Overview's Activity card"
            }
        case .provider?:
            if tab != .providers {
                return "\(shot.id): a provider's usage panel slides out of its card on the Providers tab"
            }
        case nil:
            break
        }
        return nil
    }

    /// The popover's size in points: `MenuBarView` is 380 wide, and 580 high
    /// unless the user dragged it (400–900). The store set pins the default,
    /// except for a `.lastAligned` page, which shortens it (`alignedTrim`),
    /// and a `.firstClear` page whose bottom edge would cut a line
    /// (`firstPageTrim`).
    public static let storePopoverWidth = 380.0
    public static let storePopoverHeight = 580.0
    /// The shortest popover `MenuBarView` lets the user drag it to.
    public static let storePopoverMinHeight = 400.0
    /// Points a `.lastAligned` page keeps between its top edge and the card
    /// it opens on: inside the 12 points the Overview's stack leaves between
    /// cards, so the edge cuts through neither.
    public static let storeAlignedClearance = 4.0
    /// The usage panel's see-through HUD backdrop has nothing behind it
    /// offscreen; the renderer blends it within the window, over the panel's
    /// dark fill, as it blends over a desktop. Relative luminance (0...1) of
    /// the backdrop above which that did not work and it drew as a flat gray
    /// slab (the #600 and first store renders measured about 0.36).
    public static let storePanelMaxBackdropLuminance = 0.25
    /// The usage panel's width: `DashboardPanelController` uses
    /// `min(520, max(440, room to the left of the popover))`, which is 520
    /// whenever the popover sits at the right of an ordinary screen.
    public static let storePanelWidth = 520.0
    /// v1.58: a provider's usage panel (`QARenderStoreShot.Panel.provider`)
    /// is about 1,200 points tall with its Projects and Sessions cards, and
    /// `DashboardPanelController` caps the panel at the screen's visible
    /// height less 24, so it scrolls on every laptop screen. The store shot
    /// frames it as one: drawn first in a panel as tall as a 900-point
    /// screen gives it (`storeProviderPanelLaptopHeight`, the review set's
    /// `panel-provider-usage-codex-laptop`), whose page scrolled to the end
    /// opens through the chart; then, as for the cost shot's popover
    /// (`alignedCard`), in a panel shortened so that page opens just above
    /// a card and cuts through nothing. A shorter screen, or the Dock along
    /// its bottom, gives the panel that height, down to
    /// `storeProviderPanelMinHeight`; render.json records it.
    public static let storeProviderPanelLaptopHeight = 876.0
    /// The shortest panel the provider shot may frame: what a screen with
    /// 624 points of visible height gives, as a laptop screen does at a
    /// larger-text resolution or with a large Dock along its bottom.
    public static let storeProviderPanelMinHeight = 600.0
    /// The panel is drawn no sooner than this after it appears. Its headline
    /// does not count up in a render (the renderer draws every view with
    /// `EnvironmentValues.countsUp` off); the wait is kept for everything
    /// else the panel loads.
    public static let storePanelSettleSeconds = 3.0

    // MARK: - The store set's local usage history

    /// What `CostUsageScanner` records, and so all the local-scan archive
    /// behind the Overview's Activity card and the usage panel can hold.
    public static let storeLocalScanProviders: Set<String> = ["Claude", "Codex"]
    public static let storeLocalScanDays = 365
    /// The home every QA render runs in (`CFFIXED_USER_HOME` below it). The
    /// store set writes its sample local history only inside it.
    public static let qaHomeRoot = "/private/tmp/clipulse-qa-home"

    /// A year of local usage history for the store set, in the shape the
    /// scanner produces: Claude and Codex only, per model, plus Claude's
    /// message-count bucket (`ScanEntry.messageBucketModel`), which is where
    /// the dashboard's MESSAGES count comes from. The days and the numbers are
    /// the Demo archive's (`DemoDataProvider.dailyUsage`) without Gemini, so
    /// today's Codex and Claude figures are the Demo dashboard's own (85.9K /
    /// $1.03 and 24.8K / $0.37). Deterministic: the same day renders the same.
    public static func storeLocalScanSample(
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> [ScanEntry] {
        var entries: [ScanEntry] = []
        for row in DemoDataProvider.dailyUsage(days: storeLocalScanDays, today: today, calendar: calendar)
        where storeLocalScanProviders.contains(row.provider) {
            entries.append(ScanEntry(
                date: row.date, provider: row.provider, model: row.model,
                inputTokens: row.inputTokens, cachedTokens: row.cachedTokens,
                outputTokens: row.outputTokens, cost: row.cost, messages: 0
            ))
            if row.provider == "Claude" {
                let tokens = row.inputTokens + row.cachedTokens + row.outputTokens
                entries.append(ScanEntry(
                    date: row.date, provider: "Claude", model: ScanEntry.messageBucketModel,
                    inputTokens: 0, cachedTokens: 0, outputTokens: 0, cost: 0,
                    messages: max(1, tokens / 190)
                ))
            }
        }
        return entries
    }

    /// The sample as the archive holds it after a scan merge.
    public static func storeLocalScanArchive(
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> DailyUsageArchive {
        var archive = DailyUsageArchive()
        archive.mergeScanEntries(storeLocalScanSample(today: today, calendar: calendar))
        return archive
    }

    /// Why `archive` is not a local-scan history the store set may show, or
    /// empty. The renderer checks the archive the app itself loaded, before
    /// and after drawing, so a provider the scanner never records (Gemini, in
    /// the Demo archive) cannot reach a panel captioned "Claude + Codex local
    /// history".
    public static func storeLocalScanProblems(_ archive: DailyUsageArchive) -> [String] {
        var problems: [String] = []
        if archive.days.isEmpty {
            problems.append("the local usage history is empty, so the Activity card says so")
        }
        let providers = Set(archive.days.values.flatMap { $0.perProvider.keys })
        let foreign = providers.subtracting(storeLocalScanProviders).sorted()
        if !foreign.isEmpty {
            problems.append(
                "the local usage history holds \(foreign.joined(separator: ", ")), which the "
                    + "scanner never records (only \(storeLocalScanProviders.sorted().joined(separator: " and ")))"
            )
        }
        if DailyUsageStats.totalMessages(archive) <= 0 {
            problems.append("the local usage history has no messages, so MESSAGES reads 0")
        }
        return problems
    }

    // MARK: - Scrolling

    /// A view taller than its window is drawn as at most this many pages.
    public static let maxPages = 12

    /// Consecutive pages overlap by this much, so a line cut at the bottom of
    /// one page is whole at the top of the next.
    public static let pageOverlap = 48.0

    /// Where the next page starts, measured from the top of the content, or
    /// nil when the page at `offset` already reaches the bottom. The last page
    /// ends flush with the bottom of the content.
    ///
    /// Asked again after every scroll, with the content height measured
    /// again, because a lazy stack grows as it is scrolled.
    public static func nextPageOffset(
        after offset: Double,
        contentHeight: Double,
        viewportHeight: Double,
        overlap: Double = pageOverlap
    ) -> Double? {
        guard viewportHeight > 0 else { return nil }
        let last = contentHeight - viewportHeight
        guard last > offset + 1 else { return nil }
        let step = max(viewportHeight - overlap, viewportHeight / 2)
        return min(offset + step, last)
    }

    /// Every page offset for content of a fixed height, capped at `maxPages`
    /// (the cap keeps the last page flush with the bottom).
    public static func pageOffsets(
        contentHeight: Double,
        viewportHeight: Double,
        overlap: Double = pageOverlap,
        maxPages: Int = QARenderSnapshot.maxPages
    ) -> [Double] {
        var offsets: [Double] = [0]
        while let next = nextPageOffset(
            after: offsets[offsets.count - 1],
            contentHeight: contentHeight,
            viewportHeight: viewportHeight,
            overlap: overlap
        ) {
            offsets.append(next)
        }
        guard offsets.count > maxPages, maxPages > 1 else {
            return offsets.count > maxPages ? [0] : offsets
        }
        return Array(offsets.prefix(maxPages - 1)) + [offsets[offsets.count - 1]]
    }

    // MARK: - Framing a page scrolled to the end

    /// How many whole points to take off the popover's height so that the
    /// page scrolled to the end opens `clearance` points above `alignedCard`:
    /// where the first page left off, so it neither repeats a card the first
    /// page already showed whole nor opens through the card, or the line of
    /// text, above that one.
    ///
    /// `cards` are the view's cards and `contentHeight` its scrolling
    /// content's height, all in points from the top of the content;
    /// `viewportHeight` is how much of it one page shows at the pinned
    /// popover height. The first page shows the content from 0 down to
    /// `viewportHeight`, and the last page ends flush with the content, so
    /// shortening the popover by `t` points moves its top edge `t` points down
    /// the content. 0 when the card already starts within `clearance` below
    /// the edge; nil when there is no such card.
    ///
    /// Cards, not pixels: the Overview's cards cast shadows that fill the
    /// 12 points between them, so no row of pixels there is plain background
    /// and a page cannot be split into cards and gaps by colour (1.55's
    /// Overview, whose last page opened on the bottom edge of the Activity
    /// card, read as a single card from the top edge down).
    public static func alignedTrim(
        cards: [QARenderSpan],
        contentHeight: Double,
        viewportHeight: Double,
        clearance: Double = storeAlignedClearance,
        maxTrim: Double = storePopoverHeight - storePopoverMinHeight
    ) -> Int? {
        guard let card = alignedCard(cards, contentHeight: contentHeight, viewportHeight: viewportHeight,
                                     clearance: clearance, maxTrim: maxTrim)
        else { return nil }
        return trim(toOpenAbove: card, contentHeight: contentHeight, viewportHeight: viewportHeight,
                    clearance: clearance)
    }

    /// The card a `.lastAligned` page opens on: the highest one that reaches
    /// below the first page (which shows the content from 0 down to
    /// `viewportHeight`) and starts at or below the last page's top edge,
    /// where a shorter popover can bring that edge.
    ///
    /// The popover shortens only as far as users can drag it (`maxTrim`, 180
    /// points off 580). When opening on that card needs more, the page would
    /// hold little else, so it opens on the card above it instead: the lowest
    /// reachable card that fits, which the first page did show whole. 1.55's
    /// cost shot is that case: once Gemini has no cost row, the first page
    /// shows the whole Cost Summary, and a page opening on Provider Usage
    /// would need a 276-point popover.
    ///
    /// nil when every card fits on the first page, or the last page already
    /// starts inside the last card.
    public static func alignedCard(
        _ cards: [QARenderSpan], contentHeight: Double, viewportHeight: Double,
        clearance: Double = storeAlignedClearance,
        maxTrim: Double = storePopoverHeight - storePopoverMinHeight
    ) -> QARenderSpan? {
        guard viewportHeight > 0 else { return nil }
        let lastTop = lastPageTop(contentHeight: contentHeight, viewportHeight: viewportHeight)
        let reachable = cards
            .filter { $0.top >= lastTop - spanTolerance }
            .sorted { $0.top < $1.top }
        guard let firstCutOff = reachable.first(where: { $0.bottom > viewportHeight + spanTolerance })
        else { return nil }
        let fits = { (card: QARenderSpan) in
            Double(trim(toOpenAbove: card, contentHeight: contentHeight, viewportHeight: viewportHeight,
                        clearance: clearance)) <= maxTrim
        }
        if fits(firstCutOff) { return firstCutOff }
        return reachable.last { $0.top < firstCutOff.top && fits($0) }
    }

    /// Whole points to take off the popover so the page scrolled to the end
    /// opens `clearance` points above `card`; 0 when it already does.
    static func trim(toOpenAbove card: QARenderSpan, contentHeight: Double, viewportHeight: Double,
                     clearance: Double) -> Int {
        let room = card.top - lastPageTop(contentHeight: contentHeight, viewportHeight: viewportHeight)
        return max(0, Int((room - clearance).rounded(.down)))
    }

    /// Where the page scrolled to the end starts, in points from the top of
    /// the content: it ends flush with the content.
    public static func lastPageTop(contentHeight: Double, viewportHeight: Double) -> Double {
        max(0, contentHeight - viewportHeight)
    }

    /// The drawn things a page's top edge, `top` points down the content,
    /// cuts through: each starts above it and ends below it.
    public static func cutByTopEdge(_ top: Double, spans: [QARenderSpan]) -> [QARenderSpan] {
        spans.filter { $0.top < top - spanTolerance && $0.bottom > top + spanTolerance }
    }

    /// v1.58: how the store shot frames a provider's usage panel
    /// (`storeProviderPanelLaptopHeight`): the card its page scrolled to the
    /// end opens on, and the panel's height for that, from the panel's
    /// content measured in a laptop-height panel. As `alignedCard` picks it
    /// for the cost shot's popover, with the panel shortening as far as
    /// `storeProviderPanelMinHeight`: the first card a laptop panel's last
    /// page reaches that runs past its first page, or the lowest one above it
    /// that a panel no shorter than the minimum can open on. The panel's own
    /// backdrop, which spans its whole content, is not a card
    /// (`coversContent`). Nil when the content fits a laptop panel, or no
    /// card can be framed.
    public static func providerPanelFrame(
        cards: [QARenderSpan], contentHeight: Double
    ) -> (card: QARenderSpan, height: Double)? {
        let laptop = storeProviderPanelLaptopHeight
        let ownCards = cards.filter { !coversContent($0, contentHeight: contentHeight) }
        guard let card = alignedCard(
            ownCards, contentHeight: contentHeight, viewportHeight: laptop,
            clearance: storeAlignedClearance, maxTrim: laptop - storeProviderPanelMinHeight)
        else { return nil }
        let cut = trim(toOpenAbove: card, contentHeight: contentHeight, viewportHeight: laptop,
                       clearance: storeAlignedClearance)
        return (card, laptop - Double(cut))
    }

    /// Whether `span` runs from the top of the content to its end: the
    /// panel's frosted backdrop, behind everything, which no page edge can
    /// avoid and which is not drawn as a line or a card.
    public static func coversContent(_ span: QARenderSpan, contentHeight: Double) -> Bool {
        span.top <= spanTolerance && span.bottom >= contentHeight - spanTolerance
    }

    /// v1.58: what a page's bottom edge, `bottom` points down the content,
    /// cuts through: each drawn layer that starts above it and ends below
    /// it, other than one that holds a whole card (the card's own backdrop,
    /// its shadow, the page's background), which runs on below the edge as
    /// the card does. What is left is a line of text, an icon, a bar:
    /// something a reader sees cut in half. Cards come from the layer tree,
    /// not pixels, for the reason `alignedTrim` gives.
    public static func cutByBottomEdge(
        _ bottom: Double, spans: [QARenderSpan], cards: [QARenderSpan]
    ) -> [QARenderSpan] {
        spans.filter { span in
            span.top < bottom - spanTolerance && span.bottom > bottom + spanTolerance
                && !cards.contains { span.top <= $0.top + spanTolerance && span.bottom >= $0.bottom - spanTolerance }
        }
    }

    /// v1.58: whole points to take off the popover so a `.firstClear` page,
    /// which shows the content from 0 down to `viewportHeight`, ends at
    /// least `clearance` points above everything its bottom edge would cut
    /// (`cutByBottomEdge`); 0 when it cuts nothing. Shortening the popover
    /// moves that edge up the content point for point. Each step moves the
    /// edge above the highest layer it cut, so this ends; the caller holds
    /// the result to the shortest popover users can drag it to.
    ///
    /// The Overview's first page ends inside the Cost Summary card. In
    /// Spanish its 30-day column takes two lines, which put the "By Model"
    /// row half under the popover's footer (1.58, #692); every other
    /// language ends a few points below that row.
    public static func firstPageTrim(
        spans: [QARenderSpan], cards: [QARenderSpan], viewportHeight: Double,
        clearance: Double = storeAlignedClearance
    ) -> Int {
        var trim = 0
        while Double(trim) < viewportHeight {
            let edge = viewportHeight - Double(trim)
            guard let top = cutByBottomEdge(edge, spans: spans, cards: cards).map(\.top).min() else { return trim }
            trim = Int((viewportHeight - top + clearance).rounded(.up))
        }
        return trim
    }

    /// What a framed provider panel's page edge, `top` points down the
    /// content, cuts through (`cutByTopEdge`), leaving out the panel's own
    /// backdrop (`coversContent`), which every edge crosses.
    public static func panelCutByTopEdge(_ top: Double, spans: [QARenderSpan], contentHeight: Double) -> [QARenderSpan] {
        cutByTopEdge(top, spans: spans.filter { !coversContent($0, contentHeight: contentHeight) })
    }

    /// Half a pixel at the store set's scale: layout rounds frames to pixels.
    static let spanTolerance = 0.5 / 3

    // MARK: - Checking a render

    /// Whether sampled pixels look like nothing was drawn: fewer than three
    /// distinct colours once each channel is reduced to five bits. Any line
    /// of anti-aliased text produces far more than that.
    public static func looksBlank(rgbaSamples: [UInt32]) -> Bool {
        var colours = Set<UInt32>()
        for pixel in rgbaSamples {
            colours.insert(pixel & 0xF8F8_F8F8)
            if colours.count >= 3 { return false }
        }
        return true
    }

    /// Catalogue keys whose value in the rendered language, next to English,
    /// shows the catalogue was really loaded: a missing `.lproj` falls back to
    /// English copy, which a picture of English text would not reveal.
    public static let probeKeys = [
        "tab.overview", "tab.settings", "language.title",
        "language.system_default", "onboarding_wizard.welcome_title",
    ]

    public static func localizationProbe() -> [QARenderManifest.Probe] {
        probeKeys.map { key in
            QARenderManifest.Probe(
                key: key,
                value: L10n.resolve(key),
                english: LocaleOverrideStore.englishBundle.map {
                    NSLocalizedString(key, bundle: $0, comment: "")
                } ?? key
            )
        }
    }

    /// True when the probes show the language is in effect: English trivially,
    /// any other language when at least one probe is not its English value.
    public static func localizationIsActive(
        language: String, probes: [QARenderManifest.Probe]
    ) -> Bool {
        language == "en" || probes.contains { $0.value != $0.english }
    }
}

/// Which completion text the setup wizard's last page shows.
public enum QARenderFinishMode: String, CaseIterable, Sendable {
    case localOnly = "local"
    case sync
}

/// The four Settings sections behind the segmented picker
/// (`SettingsTab.SettingsSection` in the app target). The renderer maps them
/// by raw value and reports any section this list does not name.
public enum QARenderSettingsSection: String, CaseIterable, Sendable {
    case general = "General"
    case display = "Display"
    case providers = "Providers"
    case advanced = "Advanced"
}

/// v1.58 (P1-6): what the renderer draws with "Hide personal information"
/// on, reading back the text of what it drew (`QARenderSurface.hidePersonalInfo`).
public enum QARenderPrivacySurface: String, CaseIterable, Sendable {
    /// The Overview: Top Projects.
    case overview
    /// The Sessions tab, with this Mac's log sessions and other devices'
    /// rows whose stored names carry a path (`privacySessionsSample`).
    case sessions
    /// Alerts, with the Companion CLI's and the desktop app's session alerts
    /// (`privacyAlertsSample`).
    case alerts
    /// The usage panel as the Demo Codex card opens it: Projects and
    /// Sessions.
    case panel = "panel-codex"
    /// The Export menu's files: the cost report, the sessions and alerts
    /// CSVs and the PDF report (its first page drawn).
    case exports
    /// 1.66: the session notebook's workbench at its window's width, from its
    /// made-up sample (`sessionWorkbenchSample`), a card opened and the
    /// sessions marked done shown. Checked against
    /// `sessionNotebookPersonalStrings`, not the Demo data the others draw.
    case notebook = "session-notebook"
}

/// One view the renderer draws.
public enum QARenderSurface: Hashable {
    /// What a new install shows the first time the menu is opened: the
    /// anonymous-statistics notice above the production setup wizard.
    case firstLaunch
    /// The production setup wizard, by step (0-based).
    case legacyOnboarding(step: Int)
    /// Setup v2, behind flags that are off in production and on in QA.
    case onboarding(AgentSetupStep)
    case onboardingFinished(QARenderFinishMode)
    /// Local mode before the user has said whether the Mac may be scanned.
    case localScanConsent
    /// 1.65 (A3): what the App Store build shows right after a yes: the
    /// Overview with the folder row of "Finish setup" on top, and no local-mode
    /// card while it is there. The QA build is not sandboxed, so the missing
    /// grant is set for the picture.
    case setupOverview
    /// v1.55: a v1 "yes" on file and no answer to disclosure v2 — the
    /// question about reading up to a year of older logs.
    case localScanConsentOlderLogs
    case signedOut(AppState.Tab)
    case signedOutPasswordSignIn
    /// 1.65: the sign-in form as the Developer ID build draws it, without
    /// Apple's button and with the note for people who signed up with Apple.
    case signedOutDeveloperIDSignIn
    case demo(AppState.Tab)
    case demoSettings(QARenderSettingsSection)
    /// Setup v2's prompt to existing users (QA flags only).
    case demoUpgradePrompt
    /// Settings with setup v2's "run agent setup again" card (QA flags only).
    case demoAgentSetupRerun
    /// 1.57: the Overview with the one-time notice that Kimi K2 and CrossModel
    /// are no longer supported (`AppState.showsRetiredProviderNotice`).
    case demoRetiredProviderNotice
    /// 1.58: Settings › General with webhooks on and the event filter open,
    /// as Demo mode shows it: no account, so no saved filter, and the chips
    /// cannot change.
    case demoSettingsWebhookFilter
    case about
    case subscription
    case providerEditor(ProviderKind)
    case usageDashboardPanel
    /// v1.57: the usage panel's provider mode, one provider's last 30 days.
    case providerUsagePanel(ProviderKind)
    /// v1.57: the same panel as clicking a Demo provider card's small chart
    /// opens it: the data that card reads, on the scope it names.
    case providerCardPanel(ProviderKind)
    /// v1.57: the iPhone provider card's history section with a day tapped,
    /// drawn on the Mac at an iPhone card's width.
    case providerUsageCardHistory
    case firstRunWelcome
    /// 1.65 (A3): "Finish setup" in each state it draws: the popover's card
    /// (`MacSetupCard`) with every row, message and running step, and the
    /// window (`MacSetupWindowBody`) in each phase. The QA build reads nothing
    /// of the Mac and is not sandboxed, so it reaches none of them.
    case setupStates
    /// v1.57: the Codex card's limit-reset-credits line in each state it
    /// draws (`CodexResetCreditsRow`), at the card's width. Demo mode shows
    /// only one of them, and the App Store build's folder-access state never
    /// appears in the QA build, which is not sandboxed.
    case codexResetCreditsStates
    /// 1.66: the Gemini card's Antigravity HUD line and Settings' section in
    /// each state (`AntigravityHUDRow`, `AntigravityHUDSettingsRows`). The QA
    /// build never looks for a HUD, so neither appears on another surface.
    case antigravityHUDStates
    /// 1.58: the webhook event filter in each state it draws, at the
    /// popover's content width: signed out (and Demo mode), before the saved
    /// filter is read, a saved filter this build cannot read, no filter saved,
    /// a saved filter, and a saved filter that holds the retired "Long
    /// session" type.
    case webhookEventFilterStates
    /// 1.65: the provider card's reason line for the reasons 1.65 tells
    /// apart (no folder access, not installed, needs a cookie, no browser
    /// sign-in). The QA build runs no collector, so no Demo card has one.
    case collectorReasons
    /// 1.65: Settings › Advanced › CLI Tool Access after "Not now", with the
    /// line that says nothing here is being scanned. The QA build draws the
    /// section nowhere else.
    case folderAccessScanOff
    /// 1.65: the window beside an Apple, Google or GitHub sign-in on the Mac
    /// (`MacSignInWindowView`), in every phase that has one.
    case signInWindowStates
    /// v1.58: the Usage Dashboard panel with its Trends chart in Cost, the
    /// choice the panel remembers (`UsageChartMetric.defaultsKey`).
    case usageDashboardPanelCost
    /// v1.58: the cost charts' grey stub for a day with usage and no known
    /// cost, on strips: the Mac card's small chart, the iPhone
    /// card's history (the panel's chart) with that day tapped, and the
    /// Usage Dashboard's Trends.
    case costUnknownDays
    /// v1.58: the Claude card with this Mac's message counts beside every
    /// device's tokens, as a signed-in Mac that scans its logs sees it, with
    /// longer figures than Demo's own Claude card, which has messages too
    /// (`DemoDataProvider.macScan`).
    case claudeCardThisMacMessages
    /// v1.58: the cost charts with no day's cost known: stubs only, on an
    /// axis without figures (the Mac card's small chart, the iPhone card's,
    /// Trends).
    case costUnknownEveryDay
    /// v1.58: the provider panel (dark) in Cost over synced rows with two
    /// unknown-cost days, the later one selected as hovering selects it.
    case providerPanelCostUnknown
    /// v1.58: the provider panel (dark) in Cost, This Mac, with a day none of
    /// whose models had a rate here selected: its line says "cost unknown".
    case providerPanelNoRateDay
    /// v1.58: the Usage Dashboard panel (dark) over synced rows with two
    /// unknown-cost days, Trends in Cost.
    case usageDashboardPanelCostUnknown
    /// v1.58: the Demo Sessions tab with two sessions from this Mac's own
    /// logs put in, so the legend explains all three badges.
    case demoSessionsWithLogs
    /// v1.58: provider cards' plan-and-source line in the states Demo does
    /// not show: signed in (API) with an account and a plan, merged, and a
    /// tool with no quota source.
    case cardSourceLines
    /// v1.58 (P1-4): the Mac Overview's Top Projects card in the states it
    /// draws, at the card's width: names with their figures, "Hide personal
    /// information" on, costs hidden, both, a project with no rate, and the
    /// App Store build's note for a provider whose log folder it may not
    /// read, which the unsandboxed QA build never reaches otherwise.
    case topProjectsStates
    /// v1.58 (P1-4): the usage panel's Projects card
    /// (`ProviderProjectsCard`) in the states the panel renders do not
    /// show: "Hide personal information" on (the only part of the panel the
    /// switch changes), with costs hidden too, a project with no rate, and
    /// the note in its place when the App Store build may not read the
    /// provider's log folder. Dark, at the 440-point panel's card width.
    case panelProjectsStates
    /// v1.58 (P1-5): the usage panel's Sessions card
    /// (`ProviderSessionsCard`) in the states the panel renders do not show:
    /// latest first, "Hide personal information" on (projects as "Project
    /// N"), costs hidden (ranked by tokens), and a session with no rate.
    /// Dark, at the 440-point panel's card width.
    case panelSessionsStates
    /// v1.58 (P1-5): more of the Sessions card's states: more rows shown
    /// ("Show 20 more" pressed) with "Hide personal information" on and an
    /// "Unknown" row; a long project name beside a four-figure cost; a
    /// single session. Dark, at the 440-point panel's card width.
    case panelSessionsMoreStates
    /// v1.58 (P1-5): the Codex panel at 440 points in a panel capped at a
    /// 900-point screen's 876 (`DashboardPanelController`: the screen's
    /// visible height less 24), drawn page by page as a laptop shows it: the
    /// panel scrolls, the Sessions card with it.
    case providerUsagePanelLaptop
    /// 1.66: the session notebook (`QARenderSnapshot.sessionWorkbenchSample`):
    /// its invitation; the workbench at the popover's width with a card
    /// opened and the sessions marked done shown; the same with "Hide
    /// personal information" on; the notes read-only with "only waiting" and
    /// nothing waiting; the workbench at its window's width; and its rows in
    /// Settings › Privacy.
    case sessionNotebookStates
    /// v1.58 (P1-6): a surface drawn with "Hide personal information" on,
    /// whose text the renderer reads back (accessibility, or the file's own
    /// text for an export) and checks against every project name, folder
    /// path and session name in what it drew (`QARenderSnapshot.privacyCheck`),
    /// after reading it with the switch off as the control.
    case hidePersonalInfo(QARenderPrivacySurface)

    public enum Kind: String, Codable, Sendable {
        /// The menu-bar popover (`MenuBarView`), 380 points wide.
        case popover
        /// A window scene of the app.
        case window
        /// A borderless panel the app slides out next to the popover.
        case panel
        /// A picture of a menu's items, drawn from the items (a menu cannot
        /// be drawn without opening it on screen).
        case menu
        /// A file the app writes (an export): its first page, drawn from
        /// the file.
        case document
    }

    public var kind: Kind {
        switch self {
        case .about, .subscription, .providerEditor, .firstRunWelcome, .codexResetCreditsStates,
             .antigravityHUDStates,
             .webhookEventFilterStates, .topProjectsStates, .collectorReasons, .folderAccessScanOff, .setupStates,
             .signInWindowStates,
             .costUnknownDays, .claudeCardThisMacMessages, .costUnknownEveryDay, .cardSourceLines,
             .sessionNotebookStates:
            return .window
        case .usageDashboardPanel, .usageDashboardPanelCost, .providerUsagePanel, .providerCardPanel,
             .providerPanelCostUnknown, .providerPanelNoRateDay, .usageDashboardPanelCostUnknown,
             .panelProjectsStates, .panelSessionsStates, .panelSessionsMoreStates, .providerUsagePanelLaptop:
            return .panel
        case .providerUsageCardHistory:
            return .window
        case .hidePersonalInfo(let which):
            switch which {
            case .overview, .sessions, .alerts: return .popover
            case .panel: return .panel
            case .exports: return .document
            case .notebook: return .window
            }
        default:
            return .popover
        }
    }

    /// File-name-safe, stable identifier.
    public var id: String {
        switch self {
        case .firstLaunch: return "first-launch"
        case .legacyOnboarding(let step): return "setup-step-\(step + 1)"
        case .onboarding(let step): return "setup-v2-\(Self.slug(step.rawValue))"
        case .onboardingFinished(let mode): return "setup-v2-finished-\(mode.rawValue)"
        case .localScanConsent: return "local-scan-consent"
        case .setupOverview: return "overview-finish-setup"
        case .localScanConsentOlderLogs: return "local-scan-consent-older-logs"
        case .signedOut(let tab): return "signed-out-\(Self.slug(tab.rawValue))"
        case .signedOutPasswordSignIn: return "signed-out-settings-password"
        case .signedOutDeveloperIDSignIn: return "signed-out-settings-developer-id"
        case .demo(let tab): return "demo-\(Self.slug(tab.rawValue))"
        case .demoSettings(let section): return "demo-settings-\(Self.slug(section.rawValue))"
        case .demoUpgradePrompt: return "demo-setup-v2-upgrade-prompt"
        case .demoAgentSetupRerun: return "demo-settings-setup-v2-rerun"
        case .demoRetiredProviderNotice: return "demo-retired-provider-notice"
        case .demoSettingsWebhookFilter: return "demo-settings-webhook-filter"
        case .about: return "window-about"
        case .subscription: return "window-subscription"
        case .providerEditor(let kind): return "window-provider-\(Self.slug(kind.rawValue))"
        case .usageDashboardPanel: return "panel-usage-dashboard"
        case .providerUsagePanel(let kind): return "panel-provider-usage-\(Self.slug(kind.rawValue))"
        case .providerCardPanel(let kind): return "panel-provider-card-\(Self.slug(kind.rawValue))"
        case .providerUsageCardHistory: return "component-provider-card-history"
        case .firstRunWelcome: return "window-first-run-welcome"
        case .setupStates: return "card-finish-setup"
        case .codexResetCreditsStates: return "card-codex-reset-credits"
        case .antigravityHUDStates: return "card-antigravity-hud"
        case .webhookEventFilterStates: return "card-webhook-event-filter"
        case .collectorReasons: return "card-collector-reasons"
        case .folderAccessScanOff: return "card-folder-access-scan-off"
        case .signInWindowStates: return "window-sign-in"
        case .usageDashboardPanelCost: return "panel-usage-dashboard-cost"
        case .costUnknownDays: return "chart-cost-unknown-days"
        case .claudeCardThisMacMessages: return "card-claude-this-mac-messages"
        case .costUnknownEveryDay: return "chart-cost-unknown-every-day"
        case .providerPanelCostUnknown: return "panel-provider-cost-unknown-claude"
        case .providerPanelNoRateDay: return "panel-provider-no-rate-day-claude"
        case .usageDashboardPanelCostUnknown: return "panel-usage-dashboard-cost-unknown"
        case .demoSessionsWithLogs: return "demo-sessions-with-logs"
        case .cardSourceLines: return "card-source-lines"
        case .topProjectsStates: return "card-top-projects"
        case .panelProjectsStates: return "card-panel-projects"
        case .panelSessionsStates: return "card-panel-sessions"
        case .panelSessionsMoreStates: return "card-panel-sessions-more"
        case .providerUsagePanelLaptop: return "panel-provider-usage-codex-laptop"
        case .sessionNotebookStates: return "session-notebook-states"
        case .hidePersonalInfo(let which): return "hide-personal-info-\(which.rawValue)"
        }
    }

    /// Lowercase ASCII words joined by hyphens: `syncMode` → `sync-mode`,
    /// `JetBrains AI` → `jet-brains-ai`, `z.ai` → `z-ai`.
    static func slug(_ raw: String) -> String {
        var slug = ""
        var previous: Character?
        for character in raw {
            guard character.isASCII, character.isLetter || character.isNumber else {
                if !slug.isEmpty, slug.last != "-" { slug.append("-") }
                previous = nil
                continue
            }
            if character.isUppercase,
               let previous, previous.isLowercase || previous.isNumber {
                slug.append("-")
            }
            slug.append(Character(character.lowercased()))
            previous = character
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug
    }
}

/// Where something drawn in a scrolling view lies, in points from the top of
/// the view's content (`QARenderSnapshot.alignedTrim`).
public struct QARenderSpan: Equatable, Sendable {
    public let top: Double
    public let bottom: Double

    public init(top: Double, bottom: Double) {
        self.top = top
        self.bottom = bottom
    }
}

/// One Mac App Store screenshot of the store set (`QARenderSnapshot.storeCatalog`).
public struct QARenderStoreShot: Equatable, Sendable {
    public enum Page: String, Codable, Sendable {
        /// The view as it opens.
        case first
        /// v1.58: the view as it opens, in a popover shortened when the
        /// page's bottom edge, above the footer, would cut through a line of
        /// text or an icon, so that the page ends `storeAlignedClearance`
        /// points above it (`QARenderSnapshot.firstPageTrim`); at the pinned
        /// height otherwise. A state the app really has, as `.lastAligned`'s
        /// is; render.json records a shortened height.
        case firstClear
        /// Scrolled to the end, flush with the bottom of the content.
        case last
        /// Scrolled to the end, in a popover shortened so that the top edge
        /// falls just above the first card the first page did not show whole,
        /// or the card above that one when the popover would otherwise have to
        /// be shorter than users can drag it (`QARenderSnapshot.alignedCard`):
        /// the page starts where the first one left off, or one card earlier,
        /// and cuts through nothing. Users drag the popover
        /// anywhere between 400 and 900 points high, so the shorter popover
        /// is a state the app really has; render.json records its height.
        case lastAligned
    }

    /// `01_overview`: the file stem.
    public let id: String
    /// `overview`: the screen name, as scripts/appstore_screenshots.py lists it.
    public let screen: String
    public let surface: QARenderSurface
    public let page: Page
    /// Which usage panel `DashboardPanelController` slides out to the left
    /// of the popover, the one surface only the Mac has, the shot also draws.
    public enum Panel: Equatable, Sendable {
        /// The Usage Dashboard, as the Overview's Activity card opens it,
        /// drawn whole: it is shorter than a laptop screen.
        case usageDashboard
        /// One provider's usage history with this Mac's Projects and
        /// Sessions (v1.58), as clicking the provider's card on the Providers
        /// tab opens it, framed as a laptop shows it, scrolled
        /// (`QARenderSnapshot.storeProviderPanelLaptopHeight`).
        case provider(ProviderKind)
    }

    /// The usage panel beside the popover, or nil for the popover alone.
    public let panel: Panel?

    public init(
        id: String, screen: String, surface: QARenderSurface,
        page: Page, panel: Panel?
    ) {
        self.id = id
        self.screen = screen
        self.surface = surface
        self.page = page
        self.panel = panel
    }

    /// Whether the shot draws a usage panel beside the popover.
    public var companionPanel: Bool { panel != nil }
    public var fileName: String { id + ".png" }
    public var panelFileName: String? { companionPanel ? id + ".panel.png" : nil }
}

/// What a run writes next to its PNGs, as `manifest.json` (the review set)
/// or `render.json` (the store set).
public struct QARenderManifest: Codable, Equatable, Sendable {
    public struct App: Codable, Equatable, Sendable {
        public var bundleIdentifier: String
        public var version: String
        public var build: String

        public init(bundleIdentifier: String, version: String, build: String) {
            self.bundleIdentifier = bundleIdentifier
            self.version = version
            self.build = build
        }
    }

    /// One PNG. What each `id` shows is listed in
    /// docs/qa/macos-offscreen-renders.md.
    public struct Render: Codable, Equatable, Sendable {
        public var id: String
        public var kind: QARenderSurface.Kind
        public var file: String
        public var page: Int
        public var pageCount: Int
        public var width: Double
        public var height: Double
        public var pixelWidth: Int
        public var pixelHeight: Int
        public var suspectBlank: Bool
        public var note: String?

        public init(
            id: String, kind: QARenderSurface.Kind, file: String,
            page: Int, pageCount: Int, width: Double, height: Double,
            pixelWidth: Int, pixelHeight: Int, suspectBlank: Bool, note: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.file = file
            self.page = page
            self.pageCount = pageCount
            self.width = width
            self.height = height
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.suspectBlank = suspectBlank
            self.note = note
        }
    }

    public struct MenuItem: Codable, Equatable, Sendable {
        public var title: String
        public var checked: Bool
        public var separator: Bool
        public var enabled: Bool

        public init(title: String, checked: Bool, separator: Bool, enabled: Bool) {
            self.title = title
            self.checked = checked
            self.separator = separator
            self.enabled = enabled
        }
    }

    public struct LanguageMenu: Codable, Equatable, Sendable {
        /// `nsmenu` when read from the menu the popover really builds;
        /// `languageOptions-fallback` when it could not be reached offscreen
        /// and the items were rebuilt the way `LanguagePickerMenu` builds them.
        public var source: String
        public var note: String
        public var items: [MenuItem]
        /// A picture of `items`, when one was drawn.
        public var image: String?
        /// The point size AppKit draws the real menu's items in (`NSMenu.font`),
        /// when the menu was read. The picture is drawn from the titles, so it
        /// cannot show this: a control size on the globe button once shrank the
        /// whole menu to 9 pt while every picture looked right.
        public var fontPointSize: Double?

        public init(source: String, note: String, items: [MenuItem], image: String? = nil,
                    fontPointSize: Double? = nil) {
            self.source = source
            self.note = note
            self.items = items
            self.image = image
            self.fontPointSize = fontPointSize
        }
    }

    public struct Probe: Codable, Equatable, Sendable {
        public var key: String
        public var value: String
        public var english: String

        public init(key: String, value: String, english: String) {
            self.key = key
            self.value = value
            self.english = english
        }
    }

    public struct Skipped: Codable, Equatable, Sendable {
        public var id: String
        public var reason: String

        public init(id: String, reason: String) {
            self.id = id
            self.reason = reason
        }
    }

    /// What the build that drew a store set is, measured by that build. The
    /// App Store compositor refuses a set whose facts are not the Mac App
    /// Store build's where they can change what is drawn.
    public struct Variant: Codable, Equatable, Sendable {
        /// Compiled with DEVID_BUILD (the Developer ID build). Must be false:
        /// the store set refuses to run in such a build at all.
        public var devidBuild: Bool
        /// Compiled with DEBUG, as `Debug QA` is. The store catalog holds no
        /// surface whose visible UI depends on it.
        public var debugBuild: Bool
        /// `MASSandboxGate.isSandboxed`. False in the QA build; the store
        /// catalog holds no surface whose visible UI depends on it.
        public var sandboxed: Bool
        public var channel: String
        /// `RemoteControlFeature.isAvailable()`: false in the Mac App Store
        /// build, and must be false here too.
        public var remoteControlAvailable: Bool
        public var popoverWidth: Double
        public var popoverHeight: Double
        public var panelWidth: Double
        /// Seconds the usage panel was left to settle before it was drawn.
        public var panelSettleSeconds: Double
        /// Two drawings of the panel half a second apart were identical.
        public var panelSettled: Bool
        /// The local usage history the app loaded (`DailyUsageArchiveManager`),
        /// read after the last shot was drawn.
        public var localScanDays: Int
        public var localScanProviders: [String]
        public var localScanMessages: Int
        /// `NSScroller.preferredScrollerStyle`: `overlay`, as on a Mac with a
        /// trackpad and the default "Show scroll bars" setting, or `legacy`.
        /// A legacy scroller reserves a gutter the offscreen drawing leaves
        /// empty, so every scrolling tab's content sat off-centre. Must be
        /// `overlay`.
        public var scrollerStyle: String
        /// Relative luminance (0...1) of the usage panel's backdrop as drawn
        /// (`QARenderSnapshot.storePanelMaxBackdropLuminance`).
        public var panelBackdropLuminance: Double

        public init(
            devidBuild: Bool, debugBuild: Bool, sandboxed: Bool, channel: String,
            remoteControlAvailable: Bool, popoverWidth: Double, popoverHeight: Double,
            panelWidth: Double, panelSettleSeconds: Double, panelSettled: Bool,
            localScanDays: Int, localScanProviders: [String], localScanMessages: Int,
            scrollerStyle: String, panelBackdropLuminance: Double
        ) {
            self.devidBuild = devidBuild
            self.debugBuild = debugBuild
            self.sandboxed = sandboxed
            self.channel = channel
            self.remoteControlAvailable = remoteControlAvailable
            self.popoverWidth = popoverWidth
            self.popoverHeight = popoverHeight
            self.panelWidth = panelWidth
            self.panelSettleSeconds = panelSettleSeconds
            self.panelSettled = panelSettled
            self.localScanDays = localScanDays
            self.localScanProviders = localScanProviders
            self.localScanMessages = localScanMessages
            self.scrollerStyle = scrollerStyle
            self.panelBackdropLuminance = panelBackdropLuminance
        }
    }

    /// One store-set PNG: the popover, and for the usage-history shot the
    /// panel beside it, each with its md5 so the compositor can tell that the
    /// committed file is the one this run wrote.
    public struct StoreShot: Codable, Equatable, Sendable {
        public var id: String
        public var surface: String
        public var page: QARenderStoreShot.Page
        /// Which page was drawn (1-based) of how many the view has.
        public var pageIndex: Int
        public var pageCount: Int
        public var file: String
        public var md5: String
        public var panelFile: String?
        public var panelMD5: String?
        /// The popover's height in points when it is not the pinned default:
        /// a `.lastAligned` page's shortened popover.
        public var popoverHeight: Double?
        /// v1.58: a framed provider panel (`QARenderStoreShot.Panel.provider`)
        /// only: which provider, the panel's height in points, and how far
        /// down its content the page drawn (scrolled to the end) opens. Nil
        /// for the Usage Dashboard, drawn whole.
        public var panelProvider: String?
        public var panelHeight: Double?
        public var panelScrolledTo: Double?

        public init(
            id: String, surface: String, page: QARenderStoreShot.Page,
            pageIndex: Int, pageCount: Int, file: String, md5: String,
            panelFile: String? = nil, panelMD5: String? = nil, popoverHeight: Double? = nil,
            panelProvider: String? = nil, panelHeight: Double? = nil, panelScrolledTo: Double? = nil
        ) {
            self.id = id
            self.surface = surface
            self.page = page
            self.pageIndex = pageIndex
            self.pageCount = pageCount
            self.file = file
            self.md5 = md5
            self.panelFile = panelFile
            self.panelMD5 = panelMD5
            self.popoverHeight = popoverHeight
            self.panelProvider = panelProvider
            self.panelHeight = panelHeight
            self.panelScrolledTo = panelScrolledTo
        }
    }

    public var schemaVersion = 1
    public var set: QARenderSnapshot.RenderSet
    /// The store set only.
    public var variant: Variant?
    /// The store set only, in listing order.
    public var shots: [StoreShot]?
    public var language: String
    public var appleLanguages: [String]
    public var localeOverride: String?
    /// The catalogue CLIPulseCore reads (`LocaleOverrideStore.resolvedLocalization`).
    public var resolvedLocalization: String?
    /// The localization AppKit chose for the app bundle.
    public var appKitLocalization: String?
    /// The locale numbers, money and dates are formatted with
    /// (`LocaleOverrideStore.displayLocale`): the rendered language on the
    /// region the run was given (`-AppleLocale`, render_macos_qa_views.sh),
    /// never the region of the Mac it ran on.
    public var displayLocale: String?
    public var localizationActive: Bool
    public var localizationProbe: [Probe]
    public var appearance: QARenderSnapshot.Appearance
    public var scale: Int
    /// The offscreen window's own backing scale, for comparison with `scale`.
    public var windowBackingScale: Double?
    public var app: App
    public var generatedAt: String
    public var dataSource: String
    /// Settings the run changed from their defaults, and why.
    public var forcedSettings: [String: String]
    public var renders: [Render]
    public var languageMenu: LanguageMenu?
    public var skipped: [Skipped]
    /// Requests made through `URLSession.shared` or
    /// `CredentialedURLSession.shared` that the renderer refused, as scheme,
    /// host and path. Empty when none were made that way. Another session
    /// built from its own configuration (APIClient's, for one) is not covered,
    /// so this is not proof that nothing left the process; watching its
    /// sockets (`lsof -i -p <pid>`) is.
    public var blockedRequests: [String]
    /// v1.58 (P1-6): what each `hide-personal-info-*` surface's text showed
    /// (`QARenderSnapshot.privacyCheck`). Nil in a run that drew none.
    public var privacyChecks: [PrivacyCheck]?
    public var warnings: [String]

    /// One `hide-personal-info-*` surface's text against the personal
    /// strings of what it drew.
    public struct PrivacyCheck: Codable, Equatable, Sendable {
        public var id: String
        /// Where the text was read: `accessibility` (every label, value,
        /// title and help text the drawn view exposes, hover text included),
        /// or an export's file name.
        public var source: String
        /// Strings read with the switch on.
        public var textsRead: Int
        /// Personal strings looked for (`QARenderSnapshot.personalStrings`).
        public var lookedFor: Int
        /// The control: those the same surface showed with the switch off.
        /// Empty means the check could not have seen a leak.
        public var shownWithSwitchOff: [String]
        /// Those it showed with the switch on. Must be empty.
        public var leaks: [String]

        public init(id: String, source: String, textsRead: Int, lookedFor: Int,
                    shownWithSwitchOff: [String], leaks: [String]) {
            self.id = id
            self.source = source
            self.textsRead = textsRead
            self.lookedFor = lookedFor
            self.shownWithSwitchOff = shownWithSwitchOff
            self.leaks = leaks
        }

        /// Text was read, the control saw personal strings with the switch
        /// off, and none showed with it on.
        public var passed: Bool { textsRead > 0 && !shownWithSwitchOff.isEmpty && leaks.isEmpty }
    }

    public init(
        set: QARenderSnapshot.RenderSet = .review,
        language: String,
        appleLanguages: [String],
        localeOverride: String?,
        resolvedLocalization: String?,
        appKitLocalization: String?,
        displayLocale: String? = nil,
        localizationActive: Bool,
        localizationProbe: [Probe],
        appearance: QARenderSnapshot.Appearance,
        scale: Int,
        windowBackingScale: Double?,
        app: App,
        generatedAt: String,
        dataSource: String,
        forcedSettings: [String: String],
        renders: [Render] = [],
        languageMenu: LanguageMenu? = nil,
        skipped: [Skipped] = [],
        blockedRequests: [String] = [],
        warnings: [String] = []
    ) {
        self.set = set
        self.language = language
        self.appleLanguages = appleLanguages
        self.localeOverride = localeOverride
        self.resolvedLocalization = resolvedLocalization
        self.appKitLocalization = appKitLocalization
        self.displayLocale = displayLocale
        self.localizationActive = localizationActive
        self.localizationProbe = localizationProbe
        self.appearance = appearance
        self.scale = scale
        self.windowBackingScale = windowBackingScale
        self.app = app
        self.generatedAt = generatedAt
        self.dataSource = dataSource
        self.forcedSettings = forcedSettings
        self.renders = renders
        self.languageMenu = languageMenu
        self.skipped = skipped
        self.blockedRequests = blockedRequests
        self.warnings = warnings
    }

    /// Pretty, key-sorted JSON, so two runs diff line by line.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
