import Foundation
import SwiftUI

/// v1.9.7 P2-1: shared pure helpers for the Overview tab, extracted so iOS
/// and macOS don't drift. Logic lives here; platform-specific styling stays
/// in each tab view.
public enum OverviewFormatters {

    /// Map a utilization percentage (0-200+) to the card/ring color used
    /// across both Overview tabs. Reference thresholds:
    /// - ≥ 200%: purple (wildly over-quota)
    /// - ≥ 100%: blue   (at or past quota — subscription tier resetting)
    /// - ≥  50%: green  (healthy-busy)
    /// -  < 50%: gray   (idle / low)
    public static func utilizationColor(_ percent: Double) -> Color {
        switch percent {
        case 200...: return .purple
        case 100...: return .blue
        case 50...:  return .green
        default:     return .gray
        }
    }

    // Cached formatters — avoid allocating per call from a 12-cell timeline.
    //
    // `nonisolated(unsafe)` is safe here ONLY because each instance is
    // configuration-immutable after the initializer closure runs (no
    // subsequent property mutation anywhere), and Foundation's
    // `ISO8601DateFormatter.date(from:)` + `DateFormatter.string(from:)`
    // have been documented thread-safe for reads since iOS 7 / macOS 10.9.
    // Do not mutate `formatOptions` / `dateFormat` / timezone on these
    // statics post-init — if you need different settings, add another
    // `static let`, don't reconfigure these.
    nonisolated(unsafe) private static let isoFormatterFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoFormatterBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Whether the Overview's Requests figure has a count to show. Only the
    /// local refresh fills one (`requestCount(in:)` over the sessions it
    /// lists). The cloud route's dashboard comes from `dashboard_summary`,
    /// which has no request column, so `APIClient.dashboardSummary(from:)`
    /// carries 0 on purpose and the tile read "0" on every iPhone, iPad,
    /// Watch and paired Mac.
    ///
    /// Keyed on the route, not on being signed in: `.localOnly` is a signed-out
    /// Mac in local mode AND a signed-in Mac whose account has no paired helper
    /// yet, and both fill the count. Demo is `.noOp`; the iPhone, iPad and
    /// Watch are never `.localOnly`.
    ///
    /// And on the sessions: on that route the tile shows only when a listed
    /// session has a count its own row shows. A Developer ID Mac lists
    /// LocalScanner's rows whenever an AI tool runs, and their `requests` is
    /// runtime / 45, which no row shows; summed, Claude.app open 8 hours put
    /// an unlabelled "640" on the Overview.
    public static func showsRequestsMetric(route: RefreshRoute, sessions: [SessionRecord]) -> Bool {
        route == .localOnly && requestCount(in: sessions) != nil
    }

    /// The local refresh's Requests figure: the sum of the counts the
    /// sessions' rows show (`SessionRecord.hasMeaningfulRequestCount`), or nil
    /// when no row shows one. A process-scan row's count is its runtime
    /// through a formula, and a Codex log row's is a floor of 1; the rows hide
    /// both, so the Overview does not add them up.
    public static func requestCount(in sessions: [SessionRecord]) -> Int? {
        let counted = sessions.filter(\.hasMeaningfulRequestCount)
        guard !counted.isEmpty else { return nil }
        return counted.reduce(0) { $0 + $1.requests }
    }

    /// The iPhone Overview's rows of metric tiles, as index ranges: two across,
    /// and with an odd count the last row takes three, so no tile sits alone
    /// next to an empty slot (five tiles: 2 + 3; six: 2 + 2 + 2).
    public static func metricRows(count: Int) -> [Range<Int>] {
        guard count > 0 else { return [] }
        guard count > 1 else { return [0..<1] }
        var rows: [Range<Int>] = []
        var start = 0
        let pairedEnd = count % 2 == 0 ? count : count - 3
        while start < pairedEnd {
            rows.append(start..<(start + 2))
            start += 2
        }
        if start < count { rows.append(start..<count) }
        return rows
    }

    /// v1.10.7: minimum bar fraction given to providers with nonzero token
    /// usage but zero cost (free tiers, promo periods, or providers whose
    /// `estimated_cost_today` hasn't rolled up server-side yet). Keeps them
    /// visible in the cost-scaled Provider Usage bar without implying
    /// meaningful dollar activity. Raised here if the bar width changes.
    public static let minVisibleCostBarFraction: Double = 0.04

    /// v1.10.7: rank + filter the Provider Usage bars for the Overview card.
    ///
    /// Shared between iOS `iOSOverviewTab` and macOS `OverviewTab` to keep
    /// the two platforms' cards in sync. Behavior:
    ///
    /// 1. Drop rows where the provider is not in `enabledNames` (user-disabled
    ///    providers don't belong on the Overview).
    /// 2. Drop rows where both `usage == 0` and `estimated_cost == 0` — those
    ///    are "enabled but inactive today" and only contribute an empty track
    ///    to the card. The Providers tab still shows them.
    /// 3. Sort by `estimated_cost` descending, tie-break by `usage` descending,
    ///    then by provider name ascending so refresh cycles don't jitter ties.
    public static func rankedProviderBreakdown(
        _ breakdown: [ProviderBreakdown],
        enabledNames: Set<String>
    ) -> [ProviderBreakdown] {
        breakdown
            .filter { enabledNames.contains($0.provider) }
            .filter { $0.usage != 0 || $0.estimated_cost != 0 }
            .sorted { lhs, rhs in
                if lhs.estimated_cost != rhs.estimated_cost {
                    return lhs.estimated_cost > rhs.estimated_cost
                }
                if lhs.usage != rhs.usage {
                    return lhs.usage > rhs.usage
                }
                return lhs.provider < rhs.provider
            }
    }

    /// v1.10.7: compute the Provider Usage bar fraction for `provider`
    /// relative to the max cost in `ranked` (caller passes the already-
    /// filtered+sorted list from `rankedProviderBreakdown`).
    ///
    /// Scaling by cost is more honest than scaling by `usage` because
    /// what a token holds and costs varies across providers (the account's
    /// count has Claude's cache reads in it — see v1.10.7 investigation). Cost
    /// is the one cross-provider comparable metric.
    ///
    /// A provider with nonzero `usage` but zero `estimated_cost` (free tier,
    /// unreliable server cost) is given `minVisibleCostBarFraction` so it
    /// still renders — hiding it would misrepresent activity, but letting
    /// it compute to 0 would drop it behind the background track.
    public static func providerUsageBarFraction(
        _ provider: ProviderBreakdown,
        in ranked: [ProviderBreakdown]
    ) -> Double {
        let maxCost = ranked.map(\.estimated_cost).max() ?? 0
        if maxCost > 0, provider.estimated_cost > 0 {
            return min(1.0, provider.estimated_cost / maxCost)
        }
        if provider.usage > 0 {
            return minVisibleCostBarFraction
        }
        return 0
    }

    /// 1.68: what a Provider Usage row says beside its bar, "320K · $7.40".
    /// A cost without tokens has the provider card's "—" for them: they are
    /// not counted yet (the account's daily rows are still to come, or hold
    /// cached tokens only), and "0" would say they were.
    public static func providerUsageDetail(_ provider: ProviderBreakdown) -> String {
        let tokens = provider.usage > 0 ? CostFormatter.formatUsage(provider.usage) : "—"
        return "\(tokens) · \(CostFormatter.format(provider.estimated_cost))"
    }

    /// Convert an ISO-8601 timestamp to a short hour label in `locale`:
    /// "3 PM", "15時", "오후 3시", "下午3时". The hour is the device's local one.
    ///
    /// These labels used to be a fixed English "3pm" in every language. That
    /// was a workaround: the fixed `ha` pattern put the day period after the
    /// hour ("3下午") under Chinese, and pinning it to POSIX traded that for
    /// English. `DisplayFormat.hour` asks each locale for its own order.
    ///
    /// Falls back to the timestamp's HH digits read as that hour, then to the
    /// raw timestamp. Matches the behavior both macOS `OverviewTab.hourLabel`
    /// and iOS `iOSOverviewTab.hourLabel` were duplicating before v1.9.7.
    public static func hourLabel(
        _ timestamp: String,
        locale: Locale = LocaleOverrideStore.shared.displayLocale
    ) -> String {
        if let date = isoFormatterFractional.date(from: timestamp) ?? isoFormatterBasic.date(from: timestamp) {
            return DisplayFormat.hour(date, locale: locale)
        }
        if timestamp.count >= 13 {
            let hourStart = timestamp.index(timestamp.startIndex, offsetBy: 11)
            let hourEnd = timestamp.index(hourStart, offsetBy: 2)
            // The digits are already a wall-clock hour, so they are shown in
            // UTC on the epoch day rather than converted to the device's zone.
            if let hour = Int(timestamp[hourStart..<hourEnd]), (0..<24).contains(hour) {
                return DisplayFormat.hour(Date(timeIntervalSince1970: TimeInterval(hour * 3600)),
                                          locale: locale, timeZone: DisplayFormat.utc)
            }
        }
        return timestamp
    }
}
