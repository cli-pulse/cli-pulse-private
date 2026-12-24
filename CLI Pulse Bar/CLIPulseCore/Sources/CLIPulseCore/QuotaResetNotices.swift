#if os(macOS)
import Foundation

/// 1.67: a notification for the moment a limit past the user's highest
/// threshold should be back. Nothing reads the limit at that moment, so it
/// claims no more than that, and names no percentage.
///
/// macOS gets it as soon as the reset time is known and shows it also when CLI
/// Pulse is not running. What macOS still has to show is the only record of
/// what was planned.
@MainActor
final class QuotaResetNotices {
    struct Notice: Equatable {
        let id: String
        let provider: String
        let tier: String
        let fireAt: Date
    }

    private let notices: any MacNotices
    private let now: () -> Date
    private(set) var work: Task<Void, Never>?

    init(notices: any MacNotices, now: @escaping () -> Date = { Date() }) {
        self.notices = notices
        self.now = now
    }

    /// - Parameters:
    ///   - rows: what a refresh read; none, to withdraw only what is turned off.
    ///   - enabled: the providers that may have a notice, by name.
    func update(_ rows: [ProviderUsage], enabled: Set<String>, critical: Int) {
        run { [notices, now] in
            let pending = await notices.pending(prefix: MacNotificationRouter.quotaResetPrefix)
            let step = Self.plan(rows: rows, enabled: enabled, critical: critical, pending: pending, now: now())
            notices.withdraw(step.remove)
            for notice in step.add {
                notices.show(
                    id: notice.id, title: L10n.quotaReset.title(notice.provider),
                    body: L10n.quotaReset.body(L10n.quotaTier.localized(notice.tier)), at: notice.fireAt)
            }
        }
    }

    func withdrawAll() {
        run { [notices] in
            let prefix = MacNotificationRouter.quotaResetPrefix
            let ids = await notices.delivered(prefix: prefix).union(notices.pending(prefix: prefix).keys)
            notices.withdraw(ids.sorted())
        }
    }

    /// One after another, so that a sign-out also withdraws what the refresh
    /// before it is still planning.
    private func run(_ step: @escaping @MainActor () async -> Void) {
        let before = work
        work = Task {
            await before?.value
            await step()
        }
    }

    // MARK: - What to plan

    /// After the reset, so that a clock a little ahead does not announce it early.
    static let delay: TimeInterval = 60
    /// Some providers' reset times move by a second at every read.
    static let sameTime: TimeInterval = 60
    /// A refresh at the reset reads 0% before the notice is due. That is no
    /// reason to withdraw it.
    static let almostDue: TimeInterval = 5 * 60

    static func plan(
        rows: [ProviderUsage], enabled: Set<String>, critical: Int, pending: [String: Date], now: Date
    ) -> (add: [Notice], remove: [String]) {
        var wanted: [String: Notice] = [:]
        var remove = Set(pending.keys.filter { id in !enabled.contains { id.hasPrefix(prefix(of: $0)) } })
        for row in rows where enabled.contains(row.provider) {
            let known = prefix(of: row.provider)
            for (id, fireAt) in pending where id.hasPrefix(known)
                && isWeekUsedUp(in: row, at: fireAt, besides: String(id.dropFirst(known.count)), now: now) {
                remove.insert(id)
            }
            // A window that is not here was not read. Its notice stays, but for
            // a week that is used up.
            for window in windows(of: row) {
                let id = known + window.name
                let used = QuotaPercent.usedAndLeft(quota: window.quota, remaining: window.remaining)?.used ?? 0
                let reset = used < critical ? nil : window.reset.flatMap(sharedISO8601Parse).flatMap { $0 > now ? $0 : nil }
                guard let fireAt = reset?.addingTimeInterval(delay) ?? pending[id] else { continue }
                if isWeekUsedUp(in: row, at: fireAt, besides: window.name, now: now) {
                    remove.insert(id)
                } else if reset != nil {
                    wanted[id] = wanted[id] ?? Notice(id: id, provider: row.provider, tier: window.name, fireAt: fireAt)
                } else if used < critical, fireAt.timeIntervalSince(now) > almostDue {
                    remove.insert(id)
                }
            }
        }
        let add = wanted.values.filter { notice in
            pending[notice.id].map { abs($0.timeIntervalSince(notice.fireAt)) >= sameTime } ?? true
        }
        return (
            add.sorted { $0.id < $1.id },
            remove.filter { pending[$0] != nil && wanted[$0] == nil }.sorted()
        )
    }

    private static func prefix(of provider: String) -> String {
        MacNotificationRouter.quotaResetPrefix + provider + "."
    }

    /// The windows the quota alerts look at, without those the notice would be
    /// false for: Warp's bonus credits and Alibaba's token plan expire at their
    /// time, and Zed's row counts the days of the month. A Claude quota without
    /// its limits is not on the card (`AppState.computedProviderDetails`).
    private static func windows(of row: ProviderUsage) -> [AlertGenerator.QuotaWindow] {
        let windows = AlertGenerator.quotaWindows(of: row)
        switch row.provider {
        case ProviderKind.warp.rawValue: return windows.filter { $0.name != "Bonus Credits" }
        case ProviderKind.alibabaTokenPlan.rawValue: return []
        case ProviderKind.zed.rawValue: return windows.filter { $0.name != "Billing Cycle" }
        case ProviderKind.claude.rawValue where row.tiers.isEmpty: return []
        default: return windows
        }
    }

    /// Whether the account's week is used up at `date`. Codex and Claude then
    /// refuse everything, so none of the other limits is back.
    private static func isWeekUsedUp(
        in row: ProviderUsage, at date: Date, besides window: String, now: Date
    ) -> Bool {
        row.tiers.contains { tier in
            let isWeek: Bool
            switch row.provider {
            case ProviderKind.codex.rawValue: isWeek = CodexQuotaWindows.resolved(tier, now: now).role == .secondary
            case ProviderKind.claude.rawValue: isWeek = tier.name == "Weekly"
            default: isWeek = false
            }
            guard isWeek, tier.name != window, tier.quota > 0, tier.remaining <= 0 else { return false }
            guard let reset = tier.reset_time.flatMap(sharedISO8601Parse) else { return true }
            return reset > date
        }
    }
}
#endif
