import CLIPulseCore
import Foundation
import WidgetKit

// MARK: - Shared Data

struct WidgetData: Codable {
    let totalUsageToday: Int
    let totalCostToday: Double
    let activeSessions: Int
    let unresolvedAlerts: Int
    var providers: [WidgetProviderData]
    let lastUpdated: Date
    /// v1.30 — iOS home-screen + lock-screen widgets are a Pro perk. The
    /// host app writes the resolved entitlement here; those widgets render a
    /// locked placeholder when this is `false`. Optional + fail-open: a
    /// legacy payload (nil) or a paid user shows content; only an explicit
    /// `false` locks. The watch complication ignores this (stays free).
    var isPro: Bool? = nil
    /// The app's display currency and the rate it converts with. This
    /// extension cannot read the app's defaults, so the app sends both;
    /// `WidgetStorage.load` applies them. A payload from before they existed
    /// has neither, and costs show in dollars as that app did here.
    var displayCurrency: String? = nil
    var fxRate: Double? = nil
    /// 1.60: when each session counted in `activeSessions` was last active
    /// (`PublishedWidgetData.activeSessionLastActiveAt`), so an entry counts
    /// again at its own date (`CLIPulseEntry.activeSessions`). Nil in a payload
    /// from before it, and in Demo's.
    var activeSessionLastActiveAt: [Date]? = nil

    /// 1.65: the provider a ring or gauge draws the share of: the first with a
    /// quota (`WidgetProviderData.hasQuota`). Nil when none has one. Since 1.68
    /// the app puts the one used most first, by the menu bar's rule
    /// (`AppState.widgetPayload`).
    var gaugeProvider: WidgetProviderData? { providers.first(where: \.hasQuota) }

    /// The provider a widget about one provider names: the gauge's, else the
    /// first, which is then drawn with its usage and no share.
    var shownProvider: WidgetProviderData? { gaugeProvider ?? providers.first }

    static let empty = WidgetData(
        totalUsageToday: 0,
        totalCostToday: 0,
        activeSessions: 0,
        unresolvedAlerts: 0,
        providers: [],
        lastUpdated: Date()
    )

    static let preview = WidgetData(
        totalUsageToday: 245_000,
        totalCostToday: 3.05,
        activeSessions: 3,
        unresolvedAlerts: 1,
        providers: [
            WidgetProviderData(name: "Claude", usage: 120_000, quota: 500_000, costToday: 1.85, iconName: "brain.head.profile"),
            WidgetProviderData(name: "Codex", usage: 85_000, quota: 200_000, costToday: 1.20, iconName: "chevron.left.forwardslash.chevron.right"),
            WidgetProviderData(name: "Gemini", usage: 40_000, quota: 300_000, costToday: 0, iconName: "sparkles", hasNoCost: true),
        ],
        lastUpdated: Date(),
    )
}

struct WidgetProviderData: Codable, Identifiable {
    let name: String
    let usage: Int
    let quota: Int?
    let costToday: Double
    let iconName: String
    /// Correct, already-clamped usage fraction (0...1) computed by the host
    /// app from `ProviderUsage.usagePercent` = (quota − remaining) / quota.
    /// Optional so payloads written before this field still decode (→ nil →
    /// the clamped fallback below). The widget MUST prefer this over
    /// recomputing `usage / quota`: for window-capped providers (e.g. Claude)
    /// `quota` is a percentage cap (~100), NOT a token count, so `usage /
    /// quota` mixes units and explodes — that was the "88,475,787%" bug.
    var percent: Double? = nil
    /// Weekly-window USED fraction (0...1), computed by the app via
    /// `WatchRingMath.weeklyUsagePercent` (which falls back to the primary
    /// window when a provider has no weekly tier). Optional for back-compat
    /// with payloads written before this field existed.
    var weeklyPercent: Double? = nil
    /// Whether the provider has a 5-hour window (nil: the payload predates
    /// the field, or the provider reports no tiers; the row stays), and that
    /// window's USED fraction. Written by `PublishedWidgetProviderData`.
    var hasSessionWindow: Bool? = nil
    var sessionPercent: Double? = nil
    /// 1.65: whether the provider has a weekly window, so `weeklyPercent` is
    /// that window's share and not the headline's (nil: the payload predates
    /// the field). Written by `PublishedWidgetProviderData`.
    var hasWeeklyWindow: Bool? = nil
    /// 1.68: true when the provider is switched off in the app. The app sends
    /// its row all the same, for Siri; `WidgetStorage.load` leaves it out.
    /// Written by `PublishedWidgetProviderData`.
    var isSwitchedOff: Bool? = nil
    /// 1.68: true when nothing counts a cost for the provider, so `costToday`
    /// is a 0 nobody counted (`formattedCost`). Written by
    /// `PublishedWidgetProviderData`.
    var hasNoCost: Bool? = nil

    var id: String { name }

    /// 1.65: whether the app measured a quota for this provider. A row read
    /// from this Mac's logs (`DataRefreshManager.scanBackedProviders`), or a
    /// provider with no quota model, has usage and no quota, and its `percent`
    /// is a 0 nobody measured. The widgets draw no ring or headline share for
    /// it; a window it measured still gets its bar (`hasShare`). Every payload
    /// has carried `quota`, so an old one reads the same way.
    var hasQuota: Bool { (quota ?? 0) > 0 }

    var usagePercent: Double {
        if let percent { return min(1, max(0, percent)) }
        // Legacy / missing percent: clamp the local estimate so a
        // token-count-over-percent-cap mismatch can never render as e.g.
        // 88,475,787% again.
        guard let quota = quota, quota > 0 else { return 0 }
        return min(1, max(0, Double(usage) / Double(quota)))
    }

    /// 5h / session-window USED fraction: the 5-hour tier's when the app
    /// sent it, else the headline (older payloads).
    var sessionUsed: Double {
        if let sessionPercent { return min(1, max(0, sessionPercent)) }
        return usagePercent
    }
    /// Draw the "5h" row unless the app said there is no 5-hour window.
    var showsSessionRow: Bool { hasSessionWindow ?? true }
    /// Weekly-window USED fraction. The app falls back to the headline when
    /// the provider has no weekly tier, and so does a payload without the
    /// value; `measuresWeek` says when it may be drawn.
    var weeklyUsed: Double { min(1, max(0, weeklyPercent ?? usagePercent)) }

    /// 1.65: whether a weekly share was measured: the headline's, which the
    /// "Wk" row draws for a provider with a quota and no weekly tier, as
    /// before, or a weekly window of the provider's own, with or without a
    /// headline quota (Codebuff's subscription week, a weekly-only Alibaba
    /// plan). Never the 0 a provider without a quota has for a headline.
    var measuresWeek: Bool { hasQuota || hasWeeklyWindow == true }

    /// 1.65: whether a 5-hour share was measured: the window's own, which the
    /// app sends with or without a headline quota (Kimi's "5h Rate Limit"
    /// alone has none), or the headline's, as the "5h" row drew it before,
    /// unless the app said there is no 5-hour window.
    var measuresSession: Bool { sessionPercent != nil || (hasQuota && showsSessionRow) }

    /// Whether any share was measured. The bars draw only the windows that
    /// were; a provider with none gets its usage instead.
    var hasShare: Bool { measuresWeek || measuresSession }

    var formattedUsage: String { TokenFormatter.format(usage) }

    /// Through the app's formatter, so a cost reads the same here as in the app:
    /// separators, "<$0.01", and the display currency the payload carried. A
    /// dash where the app's cards have one.
    var formattedCost: String {
        hasNoCost == true ? ProviderUsageDays.unknownCostText : CostFormatter.format(costToday)
    }
}

// MARK: - App Group Storage

enum WidgetStorage {
    static let suiteName = "group.yyh.CLI-Pulse"
    static let dataKey = "widgetData"

    static func save(_ data: WidgetData) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        if let encoded = try? JSONEncoder().encode(data) {
            defaults.set(encoded, forKey: dataKey)
        }
    }

    static func load() -> WidgetData {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: dataKey),
              var decoded = try? JSONDecoder().decode(WidgetData.self, from: data) else {
            return .empty
        }
        decoded.providers.removeAll { $0.isSwitchedOff == true }
        // Every widget in this process renders the payload loaded here, so the
        // shared converter that `CostFormatter` uses takes its currency.
        CurrencyConverter.shared.adopt(currencyCode: decoded.displayCurrency, rate: decoded.fxRate)
        return decoded
    }
}

// MARK: - Timeline Provider

struct CLIPulseTimelineProvider: TimelineProvider {
    typealias Entry = CLIPulseEntry

    func placeholder(in context: Context) -> CLIPulseEntry {
        CLIPulseEntry(date: Date(), data: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (CLIPulseEntry) -> Void) {
        if context.isPreview {
            completion(CLIPulseEntry(date: Date(), data: .preview))
        } else {
            completion(CLIPulseEntry(date: Date(), data: WidgetStorage.load()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CLIPulseEntry>) -> Void) {
        let data = WidgetStorage.load()
        let now = Date()
        // v1.21 D6: emit 3 timeline entries spanning the next 15 min instead
        // of one. WidgetKit will pick the most relevant one to render based
        // on the relevance score, and the staleness label rendered inside
        // the widget keeps reading sensibly as the entry timestamps advance.
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        var dates: [Date] = (0..<3).map { offset in
            Calendar.current.date(byAdding: .minute, value: offset * 5, to: now) ?? now.addingTimeInterval(TimeInterval(offset * 300))
        }
        // 1.60 (59-05): and one where each session stops counting
        // (`CLIPulseEntry.activeSessions`), so the figure drops then rather
        // than at the next five-minute entry.
        dates += DashboardCounts.countDrops(lastActiveAt: data.activeSessionLastActiveAt, after: now, until: nextUpdate)
        let entries = Array(Set(dates)).sorted().map { CLIPulseEntry(date: $0, data: data) }
        let timeline = Timeline(entries: entries, policy: .after(nextUpdate))
        completion(timeline)
    }
}

struct CLIPulseEntry: TimelineEntry {
    let date: Date
    let data: WidgetData

    /// The sessions active at this entry's date (1.60, 59-05). The payload's
    /// own figure was counted when the app published it; an entry drawn
    /// five or ten minutes later counted a session that had ended since.
    var activeSessions: Int {
        DashboardCounts.activeSessions(
            published: data.activeSessions, lastActiveAt: data.activeSessionLastActiveAt, now: date)
    }

    // v1.21 D6: relevance scoring for iOS 17+ Smart Stack. The widget rises
    // in the stack when (a) there are unresolved alerts, or (b) the provider
    // with the highest share used is approaching its quota cap. Score scales
    // linearly with both signals: 5 per open alert, and 0 up to 70% used to 9
    // at 100%. WidgetKit normalises across all widgets so absolute magnitude
    // matters less than direction.
    var relevance: TimelineEntryRelevance? {
        let alertWeight = Float(data.unresolvedAlerts) * 5.0
        // Only providers with a positive quota (self-hosted / Ollama-style
        // providers carry `quota = nil` and shouldn't contribute to the score).
        // The share the app measured: up to 1.67 this divided today's tokens by
        // a quota in percent, and every day of use was urgent.
        let topUsageRatio = data.providers.filter(\.hasQuota).map { Float($0.usagePercent) }.max() ?? 0
        let usageWeight = max(0, (topUsageRatio - 0.7)) * 30.0  // ramps once >70% of quota
        return TimelineEntryRelevance(score: alertWeight + usageWeight)
    }
}

// MARK: - Single Provider Timeline Provider

struct SingleProviderTimelineProvider: TimelineProvider {
    typealias Entry = SingleProviderEntry

    private static let fallbackProvider = WidgetProviderData(
        name: "Claude", usage: 0, quota: 100, costToday: 0, iconName: "brain.head.profile"
    )

    /// Sample figures, for the placeholder and the widget gallery only. Up to
    /// 1.64 a widget on the Home Screen with nothing to show drew them too.
    private static var previewProvider: WidgetProviderData {
        WidgetData.preview.providers.first ?? fallbackProvider
    }

    func placeholder(in context: Context) -> SingleProviderEntry {
        SingleProviderEntry(date: Date(), provider: Self.previewProvider)
    }

    func getSnapshot(in context: Context, completion: @escaping (SingleProviderEntry) -> Void) {
        if context.isPreview {
            completion(SingleProviderEntry(date: Date(), provider: Self.previewProvider))
        } else {
            let data = WidgetStorage.load()
            completion(SingleProviderEntry(date: Date(), provider: data.shownProvider, isPro: data.isPro))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SingleProviderEntry>) -> Void) {
        let data = WidgetStorage.load()
        // 1.65: the first provider with a quota, so the gauge has a share to
        // draw; the first provider, drawn without one, when none has a quota.
        // The app puts the one used most first (`WidgetData.gaugeProvider`).
        let entry = SingleProviderEntry(date: Date(), provider: data.shownProvider, isPro: data.isPro)
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 5, to: Date()) ?? Date().addingTimeInterval(300)
        let timeline = Timeline(entries: [entry], policy: .after(nextUpdate))
        completion(timeline)
    }
}

struct SingleProviderEntry: TimelineEntry {
    let date: Date
    /// Nil when the app has published no provider: the widget says "No data".
    let provider: WidgetProviderData?
    /// See WidgetData.isPro. Fail-open: nil/true → content, false → locked.
    var isPro: Bool? = nil
}
