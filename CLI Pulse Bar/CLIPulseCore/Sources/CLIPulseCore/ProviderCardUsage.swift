import Foundation

/// The three windows a provider card adds up: today, the rolling week (today
/// and the six days before it) and the last 30 days (today and the 29 before
/// it). The same windows the server's `provider_summary` uses
/// (`v_today - 6`, `v_today - 29`, from the day the app sends as
/// `p_user_today`).
///
/// `get_daily_usage` counts its days back from the server's own date, which
/// is UTC, not from the user's. West of UTC in the evening that date is
/// already tomorrow, and 30 days from it leave out the user's oldest day, so
/// the app asks for one day more (`AppState.dailyUsageFetchDays`) and keeps
/// the rows of these keys: a figure from either side then covers the same
/// days.
public enum ProviderUsageWindow: CaseIterable, Sendable {
    case today
    case week
    case thirtyDays

    public var dayCount: Int {
        switch self {
        case .today: return 1
        case .week: return 7
        case .thirtyDays: return 30
        }
    }
}

/// The day keys of those windows, ending at the day that holds `now` in
/// `timeZone`. Keys are Gregorian (`DayKey`), the scanner's and the server's.
///
/// The 30 keys are the usage panel's (`ProviderUsageDays.dayKeys`), so a day
/// on the card's chart is the same day in the panel it opens.
public struct ProviderUsageWindows: Sendable, Equatable {
    /// The 30 days the card covers, oldest first; the last one is today.
    public let dayKeys: [String]
    public let timeZone: TimeZone

    public var todayKey: String { dayKeys[dayKeys.count - 1] }

    public init(now: Date = Date(), timeZone: TimeZone = .current) {
        let days = ProviderUsageWindow.thirtyDays.dayCount
        let todayKey = DayKey.string(from: now, in: timeZone)
        let shared = ProviderUsageDays.dayKeys(count: days, endingAt: todayKey, timeZone: timeZone)
        if shared.count == days, shared.last == todayKey {
            self.dayKeys = shared
        } else {
            // The panel's keys start from today's midnight; in a zone where
            // that midnight does not exist they cannot be built, so count
            // back from `now` instead. Same keys on every other day.
            let calendar = DayKey.calendar(in: timeZone)
            self.dayKeys = (0..<days).reversed().map { offset in
                DayKey.string(from: calendar.date(byAdding: .day, value: -offset, to: now) ?? now, in: timeZone)
            }
        }
        self.timeZone = timeZone
    }

    /// The first day of `window`.
    public func startKey(_ window: ProviderUsageWindow) -> String {
        dayKeys[dayKeys.count - window.dayCount]
    }

    /// Whether the day `key` falls in `window`. Keys compare as text because
    /// they are zero-padded `yyyy-MM-dd`.
    public func contains(_ key: String, in window: ProviderUsageWindow) -> Bool {
        key >= startKey(window) && key <= todayKey
    }
}

/// What a provider card's usage row and its small chart show.
public struct ProviderCardUsage: Sendable, Equatable {

    public struct Cell: Sendable, Equatable {
        /// Estimated cost in USD. nil when nothing reports a cost for this
        /// provider at all (Gemini's quota-only figures), so the card says
        /// "—" instead of a "$0.00" that reads as "free".
        public let cost: Double?
        /// Part of this Mac's share of `cost` was priced at a rate borrowed
        /// from a neighbouring model ("≈"). It says nothing about other
        /// devices' share, which this Mac cannot see.
        public let costIsApproximate: Bool
        /// Input + output tokens, as each provider counts its input: Claude's
        /// leaves cache out, Codex's already holds its cached input. nil when
        /// there are none.
        public let ioTokens: Int?
        /// Claude's message count. Only this Mac's logs have it: no device
        /// uploads it.
        public let messages: Int?

        public init(cost: Double?, costIsApproximate: Bool, ioTokens: Int?, messages: Int?) {
            self.cost = cost
            self.costIsApproximate = costIsApproximate
            self.ioTokens = ioTokens
            self.messages = messages
        }
    }

    public let today: Cell
    public let week: Cell
    public let thirtyDays: Cell
    /// This Mac's last 30 days, built as the usage panel builds its This Mac
    /// view (`ProviderUsageDays.fromScan`), in input + output tokens: every
    /// day present, oldest first, a day with nothing there with nothing.
    public let thisMac: ProviderUsageDays
    /// The account's synced last 30 days, built as the panel's All devices
    /// view (`fromCloud`). nil when the card does not read the account
    /// (signed out).
    public let account: ProviderUsageDays?
    public let scope: UsageDataScope

    /// How the card counts tokens: input + output ("I/O"), as every figure
    /// on the card says. The usage panel a card opens counts the same way
    /// (`DashboardPanelController.toggle(provider:state:scope:basis:)`), so
    /// the click lands on the card's numbers.
    public static let tokenBasis: ProviderUsageDays.TokenBasis = .inputOutput

    public init(
        today: Cell, week: Cell, thirtyDays: Cell,
        thisMac: ProviderUsageDays, account: ProviderUsageDays?, scope: UsageDataScope
    ) {
        self.today = today
        self.week = week
        self.thirtyDays = thirtyDays
        self.thisMac = thisMac
        self.account = account
        self.scope = scope
    }

    public func cell(_ window: ProviderUsageWindow) -> Cell {
        switch window {
        case .today: return today
        case .week: return week
        case .thirtyDays: return thirtyDays
        }
    }

    /// The chart's bars for `metric`, oldest first: day by day, whichever of
    /// this Mac's day and the account's is larger in `metric`. The figures
    /// beside the chart are these bars added up (`ProviderCardUsageBuilder`),
    /// so This Week is the last seven bars and 30 Days all of them, and each
    /// bar is one source's day as the panel lists it, never a mix of two.
    public func chartDays(_ metric: UsageChartMetric) -> [ProviderUsageDays.Day] {
        Self.dailyMaxima(metric, thisMac: thisMac, account: account)
    }

    /// Day by day, the larger in `metric` of this Mac's day and the
    /// account's. The larger, never the sum: the account's day already holds
    /// what this Mac uploaded. A day this Mac has counted and not yet synced
    /// (today, or every day since an upload failed) is this Mac's; a day only
    /// the account has (another device's) is the account's.
    static func dailyMaxima(
        _ metric: UsageChartMetric, thisMac: ProviderUsageDays, account: ProviderUsageDays?
    ) -> [ProviderUsageDays.Day] {
        let local = thisMac.days
        guard let synced = account?.days, !synced.isEmpty else { return local }
        guard !local.isEmpty else { return synced }
        let byKey = Dictionary(synced.map { ($0.dateKey, $0) }, uniquingKeysWith: { first, _ in first })
        return local.map { day in
            guard let other = byKey[day.dateKey] else { return day }
            let (theirs, ours) = (other.value(metric), day.value(metric))
            if theirs != ours { return theirs > ours ? other : day }
            // Level (in Cost, both 0 when the account's day has usage and no
            // known cost and this Mac has nothing): the one with more usage,
            // so the chart draws that day's stub, not an empty slot.
            return other.tokens > day.tokens ? other : day
        }
    }

    /// Whether the figures come from days the usage panel can show: this
    /// Mac's scan or the account's synced rows. A card whose only figure is
    /// the account's own for a window (before its daily rows have arrived)
    /// has neither, and names no scope: the panel has nothing to show for it.
    public var hasScope: Bool {
        thisMac.hasUsage || (account?.hasUsage ?? false)
    }

    /// Whether any window has a figure. A card with none (a provider nothing
    /// counts usage for) has no scope to name.
    public var hasAnyFigure: Bool {
        [today, week, thirtyDays].contains {
            $0.cost != nil || $0.ioTokens != nil || $0.messages != nil
        }
    }

    /// What the card's small chart draws for one measure, worked out once a
    /// redraw: its bars, the tallest of them and whether there is one to
    /// draw at all.
    public struct Chart: Sendable, Equatable {
        /// `chartDays(metric)`.
        public let bars: [ProviderUsageDays.Day]
        public let metric: UsageChartMetric

        /// The tallest bar, for the chart's help text ("Highest day: …").
        public var highest: Double { bars.map { $0.value(metric) }.max() ?? 0 }
        /// v1.58: the chart draws a grey stub for a day with usage and no
        /// known cost (in Cost only), and its help says what those are.
        public var hasUnknownCostDays: Bool {
            bars.contains(where: metric.drawsUnknownCostStub)
        }
        /// Whether there is a bar to draw, a stub included. The card draws no
        /// chart without one.
        public var hasData: Bool { highest > 0 || hasUnknownCostDays }
    }

    /// The small chart for `metric`.
    public func chart(_ metric: UsageChartMetric) -> Chart {
        Chart(bars: chartDays(metric), metric: metric)
    }

    /// The messages a signed-in card shows are this Mac's alone, beside
    /// tokens and cost from every device, so the card has to say so.
    public var messagesAreThisMacOnly: Bool {
        scope == .allDevices && [today, week, thirtyDays].contains { $0.messages != nil }
    }

    /// What the card's chart measures: what the usage panel was last set to
    /// (`storedMetric`, the raw value under `UsageChartMetric.defaultsKey`),
    /// except that with costs hidden (Settings › Display) it is tokens. A
    /// cost bar, and its "highest day: $…" help, would show what that switch
    /// hides.
    public static func chartMetric(storedMetric: String?, showsCost: Bool) -> UsageChartMetric {
        showsCost ? UsageChartMetric.stored(storedMetric) : .tokens
    }

    /// What the card's scope label means, on hover. This Mac reads as the
    /// panel's This Mac does (one string). Signed in, the card takes this
    /// Mac's own day where it is larger than what has synced so far, which
    /// the panel's words for All devices do not say, so that one is the
    /// card's own.
    public static func scopeHelp(_ scope: UsageDataScope) -> String {
        switch scope {
        case .thisMac: return L10n.providerPanel.scopeThisMacHelp
        case .allDevices: return L10n.providerCard.scopeAllDevicesHelp
        }
    }

    /// v1.58: the words of a figure's headline around its number ("289
    /// msgs" → "msgs", "12.4 k mensajes" → "mensajes", "2.7K 条消息" →
    /// "条消息"), for the card layout that draws the unit under the number
    /// so the chart can stay beside the figures. nil when the headline is the
    /// number alone or does not contain it.
    public static func headlineUnit(_ headline: String, value: String) -> String? {
        guard !value.isEmpty, let range = headline.range(of: value) else { return nil }
        var rest = headline
        rest.removeSubrange(range)
        let unit = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return unit.isEmpty ? nil : unit
    }

    /// v1.58: the card's plan-and-source line. It used to read "Source:
    /// Local" right above the usage figures' scope, "All devices", and the
    /// two read as disagreeing: they are about different things. The quota
    /// (and plan) is read where the source says; the figures and chart count
    /// what their scope says. So, on a card that shows a quota
    /// (`cardShowsQuota`), the line names what it is the source of, "Quota
    /// source: This Mac". On a card with no quota (a tool with no quota API
    /// we can read, a quota that did not load) that would claim a quota the
    /// card does not have, next to "No quota source" or "Quota data
    /// unavailable", so the line stays neutral: "Source: This Mac".
    public static func sourceLineText(_ source: SourceType, cardShowsQuota: Bool) -> String {
        let name = sourceName(source)
        return cardShowsQuota ? L10n.providerCard.quotaSource(name) : L10n.providers.sourceLabel(name)
    }

    /// The card's name for a source: the name the provider editor's Data
    /// source picker gives it (`SourceType.localizedName`), which since 1.60
    /// calls this Mac by the usage scope's own name for it, "This Mac", in
    /// the merged source too ("Cloud + this Mac").
    public static func sourceName(_ source: SourceType) -> String {
        source.localizedName
    }

    /// v1.58: whether the card shows a quota whose source the line can name:
    /// quota tiers, or the one quota bar a provider without tiers gets (never
    /// Claude's, whose empty tier list means its data did not load), and a
    /// collector that exists for the provider. Mirrors what the card draws
    /// under the line (`EnhancedProviderCard`), and the card's own choice to
    /// hide the Quota section.
    public static func cardShowsQuota(
        quotaVisible: Bool, tierCount: Int, overallQuota: Int?, provider: String,
        collectorOutcome: CollectorOutcome?
    ) -> Bool {
        guard quotaVisible, collectorOutcome != .unsupported else { return false }
        if tierCount > 0 { return true }
        return (overallQuota ?? 0) > 0 && provider != ProviderKind.claude.rawValue
    }

    /// 1.67: whether a card without a quota warns "Quota data unavailable".
    /// Not where its collector line has just said that Antigravity's limits
    /// are not shown, not read yet or could not be read: that is the reason.
    public static func warnsOfMissingQuota(supportsQuota: Bool, collectorOutcome: CollectorOutcome?) -> Bool {
        supportsQuota && collectorOutcome?.lacksAntigravityLimits != true
    }

    /// 1.68: whether the card may say the text a provider reports: in its line,
    /// in the orange warning, in its accounts' rows and to VoiceOver. What a
    /// provider bills (`supports_exact_cost`) goes with the costs when they are
    /// switched off; the text of one that only has a balance, and LLM Proxy's
    /// estimate, stay.
    public static func maySayText(of provider: ProviderUsage, showsCost: Bool) -> Bool {
        showsCost || provider.metadata?.supports_exact_cost != true
    }

    /// 1.68: whether the card says, in a line under its limits, what the
    /// provider itself reports: a month's cost, all that was ever spent, a
    /// balance, what runs. The usage figures are counted by day and leave it
    /// out. Only on a row this Mac's collector wrote, of a provider without
    /// limits or with a total of its own; not where the text is a placeholder,
    /// repeats the bar ("40% used") or is in the orange warning already.
    public static func showsOwnText(
        _ provider: ProviderUsage, tierCount: Int, collectorOutcome: CollectorOutcome?, showsCost: Bool
    ) -> Bool {
        guard let metadata = provider.metadata, !metadata.supports_quota || metadata.supports_exact_cost,
              maySayText(of: provider, showsCost: showsCost) else { return false }
        let warns = tierCount == 0 && (provider.quota ?? 0) <= 0
            && warnsOfMissingQuota(supportsQuota: metadata.supports_quota, collectorOutcome: collectorOutcome)
        let text = provider.status_text
        return !warns && !["", "Operational", "Unknown"].contains(text)
            && text.range(of: #"^\d+% used$"#, options: .regularExpression) == nil
    }

    /// 1.67: whether the collector's line is true above the limits the card
    /// draws. "Antigravity's limits are not shown", or not read, is not while
    /// the account still holds some: what an earlier version left, until it is
    /// removed, or what another Mac has read.
    public static func outcomeFits(_ outcome: CollectorOutcome, tiers: [TierDTO]) -> Bool {
        !outcome.lacksAntigravityLimits || !tiers.contains(where: AntigravityLimits.isOne)
    }

    /// What the card's small chart says on hover and to VoiceOver: what the
    /// bars measure and the highest day, and, v1.58, in Cost with a day that
    /// has usage and no known cost, what its grey bar is. A chart of nothing
    /// but such days has no highest day to name, and says what it measures.
    public static func chartHelp(_ chart: Chart) -> String {
        var lines: [String] = []
        switch chart.metric {
        case .tokens:
            lines.append(L10n.providerCard.chartTokensHelp(CostFormatter.formatUsage(Int(chart.highest))))
        case .cost:
            lines.append(chart.highest > 0
                ? L10n.providerCard.chartCostHelp(CostFormatter.format(chart.highest))
                : L10n.providerCard.chartCostDescription)
            if chart.hasUnknownCostDays {
                lines.append(L10n.providerCard.chartCostUnknownHelp)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Where a card opens the usage panel's provider mode from: one place at
    /// a time.
    public enum PanelEntry: Equatable, Sendable {
        /// The small chart: click it.
        case chart
        /// The chart is not drawn (hidden from the card, or nothing in it for
        /// the measure it shows) while the panel has days to show: a button
        /// in the card's header.
        case headerButton
        /// The panel would have nothing to show.
        case none
    }

    /// `chartDrawn`: the card draws its chart. `panelHasHistory`: the panel
    /// has usage for the provider in the window
    /// (`UsagePanelModel.hasHistory`).
    public static func panelEntry(chartDrawn: Bool, panelHasHistory: Bool) -> PanelEntry {
        if chartDrawn { return .chart }
        return panelHasHistory ? .headerButton : .none
    }
}

/// Builds `ProviderCardUsage`, the card the Providers tab draws for a
/// provider. The Providers tab's cost bar and the Overview's Cost Summary add
/// up the same cards (`AppState.updateCostSummary`), so the same provider's
/// Today (and 30 days) reads the same on all three.
///
/// The rule: day by day, the larger of this Mac's own count and the account's
/// synced one (`ProviderCardUsage.dailyMaxima`), added up over each window.
/// Signed in, a synced day holds every device's usage, this Mac's earlier
/// uploads included, so the larger one is every device's usage with this
/// Mac's latest count in it; signed out there is no synced day and the rule
/// leaves this Mac's own. The larger is taken, never the sum, because the
/// synced day already contains what this Mac sent.
///
/// Tokens and cost each take their own larger source. The tokens of a day are
/// the larger of the two days' tokens and its cost the larger of the two
/// costs, picked separately, so on one day a figure's tokens can be this
/// Mac's and its cost the account's: this Mac has counted tokens it has not
/// synced yet, while another device's pricier model makes the account's day
/// cost more. Each is that measure's chart bars added up; a single bar is
/// still one source's day, as the panel lists it.
///
/// Day by day, not window by window: when this Mac has counted days the
/// account has not received yet (an upload failed, or the next sync has not
/// run) while the account holds more over the month, the larger window would
/// drop this Mac's unsynced days. The figures are the chart's bars added up,
/// so This Week is never less than its seven bars, in either measure.
///
/// The account's own window figures (`provider_summary`, the same rows
/// summed by the server) are a floor under each cost: they are what the card
/// shows before the daily rows arrive.
public enum ProviderCardUsageBuilder {

    /// - Parameters:
    ///   - provider: the provider's raw name ("Codex").
    ///   - usage: its `ProviderUsage`, whose cost fields already hold the
    ///     larger of this Mac's and the account's figures for today and the
    ///     week (`applyCostScan`) and the account's 30-day figure.
    ///   - scanEntries: this Mac's session-log scan, every provider.
    ///   - cloudRows: the account's synced daily rows (`get_daily_usage`).
    ///     Ignored unless `readsCloud`.
    ///   - readsCloud: whether the card reads the account (signed in).
    public static func build(
        provider: String,
        usage: ProviderUsage?,
        scanEntries: [CostUsageScanResult.DailyEntry],
        cloudRows: [DailyUsage],
        readsCloud: Bool,
        windows: ProviderUsageWindows = ProviderUsageWindows()
    ) -> ProviderCardUsage {
        let local = scanEntries.filter { $0.provider == provider }
        let cloud = readsCloud ? cloudRows.filter { $0.provider == provider } : []
        let thisMac = ProviderUsageDays.fromScan(
            local, provider: provider, basis: ProviderCardUsage.tokenBasis,
            days: ProviderUsageWindow.thirtyDays.dayCount,
            todayKey: windows.todayKey, timeZone: windows.timeZone)
        let account = readsCloud
            ? ProviderUsageDays.fromCloud(
                cloud, provider: provider, basis: ProviderCardUsage.tokenBasis,
                days: ProviderUsageWindow.thirtyDays.dayCount,
                todayKey: windows.todayKey, timeZone: windows.timeZone)
            : nil
        let tokenDays = ProviderCardUsage.dailyMaxima(.tokens, thisMac: thisMac, account: account)
        let costDays = ProviderCardUsage.dailyMaxima(.cost, thisMac: thisMac, account: account)
        let reportsCost = Self.reportsCost(usage: usage, localEntries: local, cloudRows: cloud, windows: windows)

        func cell(_ window: ProviderUsageWindow) -> ProviderCardUsage.Cell {
            let inWindow = local.filter { windows.contains($0.date, in: window) }
            let hasRows = !inWindow.isEmpty || cloud.contains { windows.contains($0.date, in: window) }
            let tokens = tokenDays
                .filter { windows.contains($0.dateKey, in: window) }
                .reduce(0) { $0 + $1.tokens }
            let summary = Self.summaryCost(window, usage: usage)
            let rowCost = costDays
                .filter { windows.contains($0.dateKey, in: window) }
                .reduce(0) { $0 + $1.cost }
            // Today and the week are in every row that has a cost; 30 days
            // only in this Mac's scan, the account's rows or the account's
            // 30-day figure. With none of them, a 30-day cost of $0.00 beside
            // a Today of $1.20 would be a figure nothing counted: "—".
            let coversWindow = window != .thirtyDays || hasRows || summary > 0
            let messages = inWindow.reduce(0) { $0 + $1.messageCount }
            return ProviderCardUsage.Cell(
                cost: reportsCost && coversWindow ? max(rowCost, summary) : nil,
                costIsApproximate: inWindow.contains { $0.priceIsApproximate },
                // Nothing counting the window is "—".
                ioTokens: tokens > 0 ? tokens : nil,
                messages: messages > 0 ? messages : nil
            )
        }

        return ProviderCardUsage(
            today: cell(.today),
            week: cell(.week),
            thirtyDays: cell(.thirtyDays),
            thisMac: thisMac,
            account: account,
            scope: readsCloud ? .allDevices : .thisMac
        )
    }

    /// The row's own figure for `window`: the account's, or this Mac's log
    /// scan's (`applyCostScan`).
    static func summaryCost(_ window: ProviderUsageWindow, usage: ProviderUsage?) -> Double {
        switch window {
        case .today: return usage?.estimated_cost_today ?? 0
        case .week: return usage?.estimated_cost_week ?? 0
        case .thirtyDays: return usage?.estimated_cost_30_day ?? 0
        }
    }

    /// Whether anything reports a cost for this provider: this Mac's logs
    /// within the 30 days, the account's rows with a cost, or the provider's
    /// own row (`ProviderUsage.hasCostSource`).
    static func reportsCost(
        usage: ProviderUsage?,
        localEntries: [CostUsageScanResult.DailyEntry],
        cloudRows: [DailyUsage],
        windows: ProviderUsageWindows
    ) -> Bool {
        if localEntries.contains(where: { windows.contains($0.date, in: .thirtyDays) }) { return true }
        if cloudRows.contains(where: { $0.cost > 0 && windows.contains($0.date, in: .thirtyDays) }) { return true }
        return usage?.hasCostSource ?? false
    }
}

public extension ProviderUsage {
    /// 1.68: whether anything counts a cost for this provider. When nothing
    /// does, no card shows "$0.00", which reads as free: the cost is "—", or
    /// left out with the whole usage row on a Mac card that has no figure at
    /// all. A cost status other than "Unavailable" (what every
    /// quota-only collector writes) says so, but the account's row says
    /// "Estimated" for every provider, so with every figure at zero that word
    /// counts only for the two priced from their logs
    /// (`CostUsageScanner.logProviders`, which only the Mac has).
    var hasCostSource: Bool {
        if estimated_cost_today > 0 || estimated_cost_week > 0 || estimated_cost_30_day > 0 { return true }
        let silent: Set<String> = ["Claude", "Codex"].contains(provider)
            ? ["", "Unavailable"] : ["", "Unavailable", "Estimated"]
        return !silent.contains(cost_status_today) || !silent.contains(cost_status_week)
    }
}

// MARK: - The iPhone and iPad card

/// v1.57: what the iPhone and iPad provider card's Today and This Week say
/// (`iOSEnhancedProviderCard`), and the days its chart draws.
///
/// The card's chart, and the day a tap lists by model, count the account's
/// synced rows (`get_daily_usage`) in I/O tokens. The two figures beside it
/// were `provider_summary`'s, which counts on another basis: until
/// migrate_v0.86 input + cached + output, which counted Codex's cached input
/// twice (its input already holds it); since v0.86 each token once
/// (`ArchiveTokenBasis`), Codex's cached input once. Either way Claude's
/// cache reads and writes, most of a Claude user's tokens, are in it. A real
/// account's Today read several times the chart's day.
///
/// So wherever the account has rows for the provider in the 30 days (the
/// chart is drawn), both figures are the chart's rows added up, under the Mac
/// card's rule (`ProviderCardUsageBuilder.build`, with no scan: an iPhone has
/// none): input + output tokens, labelled as the Mac card labels them
/// ("85.9K I/O"), and a cost whose floor is the summary's. The summary's
/// tokens never join them: they are only the same rows summed on another
/// basis. Without rows (a provider no device uploads rows for, or before the
/// rows have arrived) the card keeps the summary's figures, as it always has.
public struct ProviderCardAccountFigures: Sendable, Equatable {

    public struct Figure: Sendable, Equatable {
        /// "85.9K I/O" from the rows; the summary's own count, unlabelled
        /// ("85.9K"), without rows; "—" when there are rows and none in the
        /// window.
        public let tokensText: String
        /// The number inside `tokensText`, which the card draws larger than
        /// its unit. nil for "—".
        public let tokensValue: String?
        /// What the tokens count, for VoiceOver's hint (the Mac card's hover
        /// text): this provider's I/O when they are the rows', nothing for
        /// the summary's count.
        public let tokensHelp: String
        /// Estimated cost in USD. nil when nothing reports a cost for the
        /// provider: "—", as on the Mac card.
        public let cost: Double?
        /// The figure is the rows' I/O, not the summary's count.
        public let countsRows: Bool
    }

    /// The card's figures from the account's rows. nil when the account has
    /// none for the provider in the 30 days.
    public let rows: ProviderCardUsage?
    public let today: Figure
    public let week: Figure

    public init(
        provider: ProviderUsage,
        cloudRows: [DailyUsage],
        windows: ProviderUsageWindows = ProviderUsageWindows()
    ) {
        let card = ProviderCardUsageBuilder.build(
            provider: provider.provider, usage: provider,
            scanEntries: [], cloudRows: cloudRows, readsCloud: true,
            windows: windows)
        guard card.account?.hasUsage == true else {
            rows = nil
            let priced = provider.hasCostSource
            today = Self.summaryFigure(tokens: provider.today_usage, cost: priced ? provider.estimated_cost_today : nil)
            week = Self.summaryFigure(tokens: provider.week_usage, cost: priced ? provider.estimated_cost_week : nil)
            return
        }
        rows = card
        today = Self.rowsFigure(card.today, provider: provider.provider)
        week = Self.rowsFigure(card.week, provider: provider.provider)
    }

    /// The days the card's chart draws, the ones the figures add up: the
    /// account's 30, in I/O tokens. nil without rows, and the card draws no
    /// chart.
    public var chartDays: ProviderUsageDays? { rows?.account }

    static func rowsFigure(_ cell: ProviderCardUsage.Cell, provider: String) -> Figure {
        let help = ProviderUsageDays.ioTokensHelp(provider: provider)
        guard let tokens = cell.ioTokens else {
            // The Mac card's dash for a window nothing counted.
            return Figure(tokensText: "—", tokensValue: nil, tokensHelp: help, cost: cell.cost, countsRows: true)
        }
        return Figure(
            tokensText: ProviderCardUsage.tokenBasis.tokensText(tokens),
            tokensValue: CostFormatter.formatUsage(tokens),
            tokensHelp: help, cost: cell.cost, countsRows: true)
    }

    static func summaryFigure(tokens: Int, cost: Double?) -> Figure {
        let text = CostFormatter.formatUsage(tokens)
        return Figure(tokensText: text, tokensValue: text, tokensHelp: "", cost: cost, countsRows: false)
    }
}
