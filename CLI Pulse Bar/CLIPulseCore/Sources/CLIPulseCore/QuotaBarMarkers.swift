import Foundation

/// v1.30 F2 — reference markers overlaid on a quota bar:
///   • the **expected-pace** position (where an even burn rate would put you,
///     from the shared `UsagePace` engine), and
///   • the configured **warning thresholds** (e.g. 80% / 95%).
///
/// All fractions are returned in **as-used orientation** (0 = empty, 1 = fully
/// used). CLI Pulse quota bars render *remaining* (they deplete as used), so a
/// renderer MUST convert via `place(_:onRemainingBar:)` — an as-used fraction
/// sits at `1 − f` on a remaining bar. Per the Codex/Gemini v1.30 review, the
/// macOS/iOS tier bars are remaining-oriented while the overall fallback bar is
/// used-oriented, so orientation is decided per call site and never assumed.
public enum QuotaBarMarkers {

    /// Expected-pace fraction (0...1, as-used) for one window, or `nil` when
    /// there's no usable future reset anchor (no quota, no/!future
    /// `resetTime`), the window's length is not known, or the pace engine
    /// can't derive a position.
    ///
    /// The length is the one sent with the row, else the one its `name` says.
    /// Neither: no mark, because the engine would take the window for a week.
    ///
    /// Builds a **per-window** `RateWindow` from the supplied `windowMinutes`
    /// and `resetTime`, so a 5-hour session marker and a weekly marker land on
    /// their respective bars instead of sharing the provider-level/default
    /// window (the review's C3 fix). The tier-typed overloads below feed this.
    public static func expectedPaceFraction(
        name: String, quota: Int?, remaining: Int?, windowMinutes: Int?, resetTime: String?,
        now: Date = .init()) -> Double?
    {
        guard let quota, quota > 0,
              let resetRaw = resetTime,
              let resetsAt = sharedISO8601Parse(resetRaw),
              resetsAt > now else { return nil }
        guard let minutes = windowMinutes ?? minutes(named: name) else { return nil }
        let usedPercent = WatchRingMath.usagePercent(quota: quota, remaining: remaining ?? 0) * 100
        let window = RateWindow(
            usedPercent: usedPercent,
            windowMinutes: minutes,
            resetsAt: resetsAt,
            resetDescription: resetRaw)
        guard let pace = UsagePace.weekly(window: window, now: now) else { return nil }
        return (pace.expectedUsedPercent / 100).clamped(to: 0...1)
    }

    /// The length a tier's stored English name stands for. Whole names and
    /// endings only: "Daily Routines" is a weekly limit. A name that does not
    /// say ("Monthly", "Billing Cycle", "Pro") has none.
    private static func minutes(named name: String) -> Int? {
        switch name {
        case "5h Window", "5h Rate Limit", "5-hour", "Session", "Rolling": return 5 * 60
        case "4-hour": return 4 * 60
        case "Daily": return 24 * 60
        case "Weekly", "Daily Routines": return 7 * 24 * 60
        default: break
        }
        if name.hasSuffix(" (5h)") { return 5 * 60 }
        // "Opus (Weekly)", "Fable only": one model's week.
        if name.hasSuffix(" (Weekly)") || name.hasSuffix(" only") { return 7 * 24 * 60 }
        return nil
    }

    /// Convenience for the API model tier (`ProviderUsage.tiers`).
    public static func expectedPaceFraction(tier: TierDTO, now: Date = .init()) -> Double? {
        expectedPaceFraction(name: tier.name, quota: tier.quota, remaining: tier.remaining,
                             windowMinutes: tier.windowMinutes, resetTime: tier.reset_time, now: now)
    }

    /// Convenience for the UI tier (`ProviderDetail.tiers`).
    public static func expectedPaceFraction(tier: UsageTier, now: Date = .init()) -> Double? {
        expectedPaceFraction(name: tier.name, quota: tier.quota, remaining: tier.remaining,
                             windowMinutes: tier.windowMinutes, resetTime: tier.resetTime, now: now)
    }

    /// Warning-threshold fractions (0...1, as-used) from configured percents
    /// (e.g. `[80, 95]`). Out-of-range values (≤0, ≥100) are dropped; the
    /// result is sorted ascending and de-duplicated.
    public static func warningFractions(thresholdsPercent: [Int]) -> [Double] {
        var seen = Set<Double>()
        return thresholdsPercent
            .map { Double($0) / 100.0 }
            .filter { $0 > 0 && $0 < 1 && seen.insert($0).inserted }
            .sorted()
    }

    /// Place an **as-used** fraction onto a bar. Remaining-oriented bars (fill
    /// = headroom left, deplete as used) put a used-fraction `f` at `1 − f`;
    /// used-oriented bars put it at `f`. The single conversion every renderer
    /// routes through — so a "90% used" critical marker correctly sits near
    /// the empty end of a countdown bar.
    public static func place(_ usedFraction: Double, onRemainingBar: Bool) -> Double {
        let f = usedFraction.clamped(to: 0...1)
        return onRemainingBar ? 1 - f : f
    }
}
