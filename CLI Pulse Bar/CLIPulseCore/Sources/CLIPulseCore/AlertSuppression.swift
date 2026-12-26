import Foundation

/// v1.10 P2-3 slice 1: AppState-debloat. Moved out of `AppState.swift`:
/// the `SuppressionEntry` type, pure `prunedSuppressions` helper, and
/// the persistence keys / retention constant. `AppState` re-exports
/// `SuppressionEntry` as a nested alias so the public API is unchanged.
///
/// Zero behavior change — this is organizational cleanup so the eventual
/// P2-3 `AlertState` child ObservableObject has a clean place to live.
public enum AlertSuppression {

    public static let legacyKey  = "cli_pulse_suppressed_alert_ids_v1"
    public static let currentKey = "cli_pulse_suppressed_alert_ids_v2"

    /// Permanent suppressions (i.e. `Date.distantFuture`) are recycled this
    /// long after the user dismissed them, so stale IDs don't pile up forever
    /// in UserDefaults. Time-boxed snoozes expire naturally via their `until`
    /// date and ignore this constant. 1.68: a resolved quota alert is permanent
    /// only while its limit has no reset time (`bindingPermanent`).
    public static let permanentRetentionDays: Double = 180

    public struct Entry: Equatable, Sendable {
        public let until: Date
        public let dismissedAt: Date
        public init(until: Date, dismissedAt: Date) {
            self.until = until
            self.dismissedAt = dismissedAt
        }
        /// Heuristic: anything suppressed for more than 50 years is a
        /// `Date.distantFuture` sentinel ("permanent"). Those entries
        /// are recycled after `permanentRetentionDays` instead of their
        /// bogus far-future `until`.
        public var isPermanent: Bool {
            until.timeIntervalSince(dismissedAt) > 50 * 365 * 24 * 3600
        }
    }

    /// 1.68: until when a quota alert resolved at `dismissedAt` stays away: its
    /// limit's reset. Five minutes more, because a muted alert is not kept as
    /// seen: a mute that ends seconds before the provider's reset would bring a
    /// banner for the period that is ending. A reset may be a yearly plan's;
    /// not longer than a permanent entry lasts.
    static func end(ofPeriodThatResetsAt reset: Date, dismissedAt: Date) -> Date {
        min(reset.addingTimeInterval(5 * 60), dismissedAt.addingTimeInterval(permanentRetentionDays * 24 * 3600))
    }

    /// 1.68: `entries`, in which the permanent ones of quota alerts end with
    /// what has been read of their limits (`AlertGenerator.quotaReadings`).
    /// Permanent is what was resolved up to 1.67, which said nothing about a
    /// period, and an alert without a reset time.
    ///
    /// Usage below the alert's threshold ends the entry now, a reset time ends
    /// it then. Without either, or if the limit was not read, it stays.
    static func bindingPermanent(
        _ entries: [String: Entry], to readings: [String: (used: Int, reset: Date?)]
    ) -> [String: Entry] {
        var bound = entries
        for (id, entry) in entries where entry.isPermanent && id.hasPrefix("quota-") {
            // "quota-<provider>-<limit>-<threshold>"; a name may have a "-" too.
            guard let dash = id.lastIndex(of: "-"), let threshold = Int(id[id.index(after: dash)...]),
                  let reading = readings[String(id[...dash])] else { continue }
            if reading.used < threshold {
                bound[id] = nil
            } else if let reset = reading.reset {
                bound[id] = Entry(
                    until: end(ofPeriodThatResetsAt: reset, dismissedAt: entry.dismissedAt), dismissedAt: entry.dismissedAt)
            }
        }
        return bound
    }

    /// Pure prune logic — no `UserDefaults` or `AppState` instance needed.
    /// Returns the surviving entry map plus the set of still-active IDs
    /// (those whose suppression has not yet expired).
    public static func prune(
        _ entries: [String: Entry],
        now: Date,
        retentionDays: Double = AlertSuppression.permanentRetentionDays
    ) -> (active: Set<String>, kept: [String: Entry]) {
        let permanentCutoff = now.addingTimeInterval(-retentionDays * 24 * 3600)
        var active = Set<String>()
        var kept = [String: Entry]()
        for (id, entry) in entries {
            let stillActive: Bool
            if entry.isPermanent {
                stillActive = entry.dismissedAt > permanentCutoff
            } else {
                stillActive = entry.until > now
            }
            if stillActive {
                active.insert(id)
                kept[id] = entry
            }
        }
        return (active, kept)
    }
}
