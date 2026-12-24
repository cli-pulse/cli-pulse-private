import Foundation

extension ProviderUsage {
    /// 1.67: this row without the limits whose reset time has passed by `now`.
    ///
    /// A provider this Mac cannot read at the moment keeps the figures of its
    /// last good read. A limit that has reset since says nothing any more, and
    /// an alert on it would be false, so it goes. One without a reset time (a
    /// credits balance) stays. The row's own quota is one of those limits: when
    /// it has reset, the tightest one left takes its place, or none does.
    func withoutPastLimits(now: Date) -> ProviderUsage {
        func hasReset(_ resetTime: String?) -> Bool {
            guard let date = resetTime.flatMap(sharedISO8601Parse) else { return false }
            return date <= now
        }
        let left = tiers.filter { !hasReset($0.reset_time) }
        let dropped = left.count < tiers.count
        // Without a reset time of its own, the row's quota is taken for the
        // limit that went.
        let headlineHasReset = reset_time == nil ? dropped : hasReset(reset_time)
        guard dropped || headlineHasReset else { return self }

        func share(_ tier: TierDTO) -> Double { Double(tier.remaining) / Double(tier.quota) }
        let headline = left
            .filter { $0.quota > 0 && $0.reset_time.flatMap(sharedISO8601Parse) != nil }
            .min { share($0) < share($1) }
        return ProviderUsage(
            provider: provider,
            today_usage: today_usage,
            week_usage: week_usage,
            estimated_cost_today: estimated_cost_today,
            estimated_cost_week: estimated_cost_week,
            estimated_cost_30_day: estimated_cost_30_day,
            cost_status_today: cost_status_today,
            cost_status_week: cost_status_week,
            quota: headlineHasReset ? headline?.quota : quota,
            remaining: headlineHasReset ? headline?.remaining : remaining,
            plan_type: plan_type,
            reset_time: headlineHasReset ? headline?.reset_time : reset_time,
            tiers: left,
            // "35% used" is about the row's own quota too.
            status_text: headlineHasReset ? "" : status_text,
            trend: trend,
            recent_sessions: recent_sessions,
            recent_errors: recent_errors,
            metadata: metadata
        )
    }
}

extension ProviderAccountUsage {
    /// The same rule for the row of one of a provider's accounts.
    func withoutPastLimits(now: Date) -> ProviderAccountUsage {
        let row = ProviderUsage(
            provider: provider.rawValue,
            today_usage: 0,
            week_usage: 0,
            estimated_cost_today: 0,
            estimated_cost_week: 0,
            cost_status_today: "",
            cost_status_week: "",
            quota: quota,
            remaining: remaining,
            reset_time: resetTime,
            tiers: tiers,
            status_text: statusText,
            trend: [],
            recent_sessions: [],
            recent_errors: []
        ).withoutPastLimits(now: now)
        return ProviderAccountUsage(
            id: id,
            provider: provider,
            accountLabel: accountLabel,
            planEvidence: planEvidence,
            quota: row.quota,
            remaining: row.remaining,
            tiers: row.tiers,
            resetTime: row.reset_time,
            observedAt: observedAt,
            sourceDeviceID: sourceDeviceID,
            statusText: row.status_text
        )
    }
}

/// 1.67: when this Mac last read Codex's limits, for the card that waits for
/// Codex (`CollectorNotReadyReason.loginExpired`). Only a read by this version
/// or later is known; without one the card says nothing about it.
public enum CodexLimitsReading {
    static let key = "cli_pulse_codex_limits_read_at"

    static func note(
        _ outcomes: [ProviderKind: CollectorOutcome],
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        guard outcomes[.codex] == .producedData else { return }
        defaults.set(now.timeIntervalSince1970, forKey: key)
    }

    public static func lastRead(defaults: UserDefaults = .standard) -> Date? {
        (defaults.object(forKey: key) as? Double).map(Date.init(timeIntervalSince1970:))
    }
}
