import Foundation

/// 1.67: the names Antigravity's limits have on a Gemini row. Versions before
/// 1.67 read them on a Mac and sent them to the account, where every device
/// finds them. `GeminiCollector.antigravityRows` gives the names; it is
/// compiled for macOS only, and a test keeps the two equal.
enum AntigravityLimits {
    static let geminiNames = ["Gemini (5h)", "Gemini (Weekly)"]
    static let tierNames = geminiNames + ["Claude & GPT (5h)", "Claude & GPT (Weekly)"]

    static func isOne(_ tier: TierDTO) -> Bool { tierNames.contains(tier.name) }
}

extension ProviderUsage {
    /// 1.67: this row without the limits whose reset time has passed by `now`.
    ///
    /// A provider this Mac cannot read at the moment keeps the figures of its
    /// last good read. A limit that has reset since says nothing any more, and
    /// an alert on it would be false, so it goes. One without a reset time (a
    /// credits balance) stays. The row's own quota is one of those limits: when
    /// it has reset, the tightest one left takes its place, or none does.
    ///
    /// Antigravity's four limits come from one reading. Once one of them has
    /// reset, that reading is old, and "full, no date" beside it says nothing
    /// any more, so it goes too. The row's own quota is Gemini's tightest limit
    /// while there is one, as on the card made from the reading.
    ///
    /// `resetStatus`: what the row says in place of a text about its own quota.
    func withoutPastLimits(now: Date, resetStatus: String = "") -> ProviderUsage {
        func hasReset(_ resetTime: String?) -> Bool {
            guard let date = resetTime.flatMap(sharedISO8601Parse) else { return false }
            return date <= now
        }
        let antigravitysReadingIsOld = tiers.contains { AntigravityLimits.isOne($0) && hasReset($0.reset_time) }
        let left = tiers.filter { tier in
            if antigravitysReadingIsOld, AntigravityLimits.isOne(tier),
               tier.reset_time.flatMap(sharedISO8601Parse) == nil { return false }
            return !hasReset(tier.reset_time)
        }
        let dropped = left.count < tiers.count
        // Without a reset time of its own, the row's quota is taken for the
        // limit that went.
        let headlineHasReset = reset_time == nil ? dropped : hasReset(reset_time)
        guard dropped || headlineHasReset else { return self }
        // "35% used" is about the row's own quota too.
        return with(left, newHeadline: headlineHasReset, status: headlineHasReset ? resetStatus : status_text)
    }

    /// 1.67: what of a reading of Antigravity's limits goes to the account: the
    /// limits with a reset time. A full one has none, and no other device could
    /// tell when it ends. Without any left this is an empty row, so that an
    /// older reading does not stay in its place. This Mac's own card shows the
    /// full ones too, for as long as their window (`AntigravityReading.result`).
    func withoutUndatedLimits() -> ProviderUsage {
        with(tiers.filter { $0.reset_time.flatMap(sharedISO8601Parse) != nil }, newHeadline: true, status: "")
    }

    /// This row with the limits `left` only. `newHeadline`: its own quota is the
    /// tightest of them with a reset time, Gemini's first, or none.
    private func with(_ left: [TierDTO], newHeadline: Bool, status: String) -> ProviderUsage {
        func share(_ tier: TierDTO) -> Double { Double(tier.remaining) / Double(tier.quota) }
        let dated = left.filter { $0.quota > 0 && $0.reset_time.flatMap(sharedISO8601Parse) != nil }
        let geminis = dated.filter { AntigravityLimits.geminiNames.contains($0.name) }
        let headline = (geminis.isEmpty ? dated : geminis).min { share($0) < share($1) }
        return ProviderUsage(
            provider: provider,
            today_usage: today_usage,
            week_usage: week_usage,
            estimated_cost_today: estimated_cost_today,
            estimated_cost_week: estimated_cost_week,
            estimated_cost_30_day: estimated_cost_30_day,
            cost_status_today: cost_status_today,
            cost_status_week: cost_status_week,
            quota: newHeadline ? headline?.quota : quota,
            remaining: newHeadline ? headline?.remaining : remaining,
            plan_type: plan_type,
            reset_time: newHeadline ? headline?.reset_time : reset_time,
            tiers: left,
            status_text: status,
            trend: trend,
            recent_sessions: recent_sessions,
            recent_errors: recent_errors,
            metadata: metadata
        )
    }

    /// This row with Antigravity's limits gone, when it has any. They come from
    /// one reading and are all the row has, so its quota and its plan go too.
    func withoutAntigravityLimits() -> ProviderUsage {
        guard tiers.contains(where: AntigravityLimits.isOne) else { return self }
        return ProviderUsage(
            provider: provider,
            today_usage: today_usage,
            week_usage: week_usage,
            estimated_cost_today: estimated_cost_today,
            estimated_cost_week: estimated_cost_week,
            estimated_cost_30_day: estimated_cost_30_day,
            cost_status_today: cost_status_today,
            cost_status_week: cost_status_week,
            quota: nil,
            remaining: nil,
            tiers: tiers.filter { !AntigravityLimits.isOne($0) },
            status_text: status_text,
            trend: trend,
            recent_sessions: recent_sessions,
            recent_errors: recent_errors,
            metadata: metadata
        )
    }
}

extension ProviderAccountUsage {
    /// The same rule for the row of one of a provider's accounts.
    func withoutPastLimits(now: Date, resetStatus: String = "") -> ProviderAccountUsage {
        withLimits { $0.withoutPastLimits(now: now, resetStatus: resetStatus) }
    }

    func withoutAntigravityLimits() -> ProviderAccountUsage {
        withLimits { $0.withoutAntigravityLimits() }
    }

    private func withLimits(_ change: (ProviderUsage) -> ProviderUsage) -> ProviderAccountUsage {
        let row = change(ProviderUsage(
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
        ))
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

/// 1.67: the accounts whose Gemini row this Mac has emptied of Antigravity's
/// limits (`DataRefreshManager.emptyAntigravityLimitsOnce`), by user ID: one
/// Mac can be signed in to one account after another. Once is enough: a Mac
/// that still runs an earlier version sends them again at its next refresh. An
/// account this Mac has read them for itself is done too: its own reading takes
/// the old one's place, and must not be emptied.
enum AntigravityRowCleanup {
    static let key = "cli_pulse_antigravity_row_cleared"

    static func isDone(for userID: String, defaults: UserDefaults) -> Bool {
        (defaults.stringArray(forKey: key) ?? []).contains(userID)
    }

    /// Once the server has taken the empty row, or at this Mac's first own
    /// reading for the account.
    static func markDone(for userID: String, defaults: UserDefaults) {
        guard !isDone(for: userID, defaults: defaults) else { return }
        defaults.set((defaults.stringArray(forKey: key) ?? []) + [userID], forKey: key)
    }
}

/// 1.67: a reading of Antigravity's limits goes to the account once. Every
/// refresh shows it again (`CollectorResult.readAt`); sent again, it would put
/// itself in the place of what another Mac has read since. It is sent until the
/// server has taken it, for as long as it counts as recent. Should another Mac
/// empty the account's old row in the same moment (`AntigravityRowCleanup`), it
/// is back there only after the next click.
enum AntigravityReadingUpload {
    static let key = "cli_pulse_antigravity_limits_sent"
    static let dueFor: TimeInterval = 10 * 60

    static func isDue(_ readAt: Date, now: Date, defaults: UserDefaults) -> Bool {
        let age = now.timeIntervalSince(readAt)
        return age >= 0 && age < dueFor && defaults.object(forKey: key) as? Double != readAt.timeIntervalSince1970
    }

    static func markSent(_ readAt: Date, defaults: UserDefaults) {
        defaults.set(readAt.timeIntervalSince1970, forKey: key)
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
