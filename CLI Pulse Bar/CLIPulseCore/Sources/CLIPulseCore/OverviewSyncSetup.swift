import Foundation

// The iPhone's and iPad's setup card (`iOSSyncOnboardingCard`, in the iOS
// target): when it is drawn, and what it has to say.
//
// 1.59. Up to 1.58 the Overview drew the card only while it had no dashboard
// at all, that is before the first cloud refresh or after a failed one. But
// `dashboard_summary` answers an account with nothing synced with zeros, so
// after any refresh that worked the dashboard is there. A signed-in iPhone
// whose account had nothing synced opened on zero tiles, "No synced usage
// history yet" and "No enabled providers with data": no reason, and no step
// to take on the Mac. The card now draws above those zeros as well, until
// anything synced arrives.
//
// 1.65. The card asks one question more: is there a Mac among the account's
// devices (`MacStep`)? No: how to get CLI Pulse onto one and sign in there.
// Yes: which Mac has sent nothing. Settings' badge and the empty tabs answer
// from the same rule.

public enum OverviewSyncSetup {
    /// Whether the account behind a dashboard that has arrived has nothing
    /// synced, so the Overview draws the setup card above its zeros.
    ///
    /// Anything synced hides the card:
    /// - a provider row that is more than `isPlaceholderQuota`.
    ///   `provider_summary` returns one for every provider with a daily row in
    ///   the last 30 days or a quota row, and none for an account with neither;
    /// - a provider account;
    /// - a daily row in the fetched window (`dailyUsage`), or a day in the
    ///   year's archive (`archive`, which the Activity card loads);
    /// - a figure for today on the dashboard itself, its own or a provider's.
    ///   Not a provider's name alone: `applyCostSummaryToDashboard` copies
    ///   every provider row there, the placeholder ones too.
    ///
    /// An online Mac, an alert or a running session does not hide it: no usage
    /// has arrived. A Mac that is paired and online but uploads nothing is the
    /// account the card is for. And each app holds another list of sessions
    /// (those of the last five minutes, or the last fifty), so by them one
    /// account would get different answers.
    ///
    /// Never in Demo: it is not an account, and every screenshot is drawn
    /// from it.
    public static func accountHasNothingSynced(
        isDemoMode: Bool,
        dashboard: DashboardSummary,
        providers: [ProviderUsage],
        providerAccounts: [ProviderAccountUsage],
        dailyUsage: [DailyUsage],
        archive: DailyUsageArchive
    ) -> Bool {
        guard !isDemoMode else { return false }
        let dashboardHasData = dashboard.total_usage_today > 0
            || dashboard.total_estimated_cost_today > 0
            || dashboard.total_requests_today > 0
            || dashboard.provider_breakdown.contains { $0.usage > 0 || $0.estimated_cost > 0 }
        return !dashboardHasData
            && providers.allSatisfy(\.isPlaceholderQuota)
            && providerAccounts.isEmpty
            && dailyUsage.isEmpty
            && archive.days.isEmpty
    }

    // MARK: - The next step (1.65)

    /// A Mac in the account's device list.
    public struct SeenMac: Equatable, Sendable {
        public let id: String
        /// What its owner called it. Show it through `PersonalInfoMask.deviceName`.
        public let name: String
        public let lastSeenAt: Date?

        public init(id: String, name: String, lastSeenAt: Date?) {
            self.id = id
            self.name = name
            self.lastSeenAt = lastSeenAt
        }

        /// "Last seen 5m ago"; nil when it never reported. The server's clock
        /// can be ahead of this device's: a time in the future is now.
        public func lastSeenText(now: Date) -> String? {
            lastSeenAt.map { L10n.macSetup.lastSeen(RelativeTime.format(min($0, now), now: now)) }
        }
    }

    /// What an account with nothing synced has to do next.
    public enum MacStep: Equatable, Sendable {
        /// No Mac among its devices. A Mac that is signed in but not paired has
        /// no device row, so it is this one too.
        case noMac
        /// A Mac is paired and nothing from it has arrived: the one seen last.
        case nothingSent(SeenMac)
    }

    /// Only Macs count: an Android phone registers itself as a device. One Mac,
    /// not a list: reinstalling the helper adds a second row with the same name.
    public static func macStep(devices: [DeviceRecord]) -> MacStep {
        let macs = devices.filter(\.isMac).map {
            SeenMac(id: $0.id, name: $0.name, lastSeenAt: $0.last_sync_at.flatMap(sharedISO8601Parse))
        }
        // Equal times: the smaller id, so the name does not change between
        // refreshes that list the devices in another order.
        let latest = macs.max {
            let (a, b) = ($0.lastSeenAt ?? .distantPast, $1.lastSeenAt ?? .distantPast)
            return a == b ? $0.id > $1.id : a < b
        }
        return latest.map(MacStep.nothingSent) ?? .noMac
    }

    /// Settings' badge: from what arrived, not from `profiles.paired`, which a
    /// Mac that only signed in never sets. Synced: something arrived, from a
    /// paired Mac or not. Connected: a Mac is paired and nothing has arrived.
    /// Not synced: neither.
    public enum SyncStatus: Equatable, Sendable { case synced, connected, notSynced }

    /// Nil until a refresh has answered.
    public static func syncStatus(hasDashboard: Bool, macStep: MacStep?) -> SyncStatus? {
        guard hasDashboard else { return nil }
        switch macStep {
        case nil: return .synced
        case .nothingSent: return .connected
        case .noMac: return .notSynced
        }
    }

    /// Why a tab has no rows.
    public enum NoRows: Equatable, Sendable {
        case loading
        case failed(String)
        case needsMac
        /// The account has data; this list is simply empty.
        case nothingToList
    }

    /// With a dashboard, `lastError` is a later refresh's: what is on screen is
    /// still the account's.
    public static func noRows(hasDashboard: Bool, lastError: String?, macStep: MacStep?) -> NoRows {
        guard hasDashboard else { return lastError.map(NoRows.failed) ?? .loading }
        return macStep == nil ? .nothingToList : .needsMac
    }

    /// Whether Nearby Macs keeps its place above the dashboard. Under the setup
    /// card otherwise: it looks like the way to connect a Mac, asks for the
    /// local network, and most Macs do not offer it.
    public static func nearbyMacsLead(macStep: MacStep?, hasPairedMacs: Bool) -> Bool {
        macStep == nil || hasPairedMacs
    }
}

public extension ProviderUsage {
    /// A quota nobody measured. Helpers up to 1.64 sent "100 of 100 left" for a
    /// tool that had reported a status and no numbers
    /// (`HelperAPIClient.legacyProviderTiers`), and those rows are still
    /// stored. Nothing else comes with one: no window, no reset time, no usage.
    /// They are not data. Counted as data, one of them hides the setup card
    /// and calls the account synced for good.
    ///
    /// The Android app's rule must stay the same: same name, same cases.
    var isPlaceholderQuota: Bool {
        quota == 100 && remaining == 100
            && tiers.isEmpty && reset_time == nil
            && today_usage == 0 && week_usage == 0
            && estimated_cost_today == 0 && estimated_cost_week == 0 && estimated_cost_30_day == 0
    }
}

public extension AppState {
    /// `OverviewSyncSetup.accountHasNothingSynced` for this state's account.
    /// False while no dashboard has arrived: nothing is known about the account
    /// yet (`noRows`).
    var overviewAccountHasNothingSynced: Bool {
        guard let dashboard else { return false }
        return OverviewSyncSetup.accountHasNothingSynced(
            isDemoMode: isDemoMode,
            dashboard: dashboard,
            providers: providers,
            providerAccounts: providerAccounts,
            dailyUsage: dailyUsage,
            archive: usageArchive
        )
    }

    /// The setup card's step; nil when the account has anything synced, in
    /// Demo, and until a refresh has answered.
    var macSetupStep: OverviewSyncSetup.MacStep? {
        overviewAccountHasNothingSynced ? OverviewSyncSetup.macStep(devices: devices) : nil
    }

    var accountSyncStatus: OverviewSyncSetup.SyncStatus? {
        OverviewSyncSetup.syncStatus(hasDashboard: dashboard != nil, macStep: macSetupStep)
    }

    var noRows: OverviewSyncSetup.NoRows {
        OverviewSyncSetup.noRows(hasDashboard: dashboard != nil, lastError: lastError, macStep: macSetupStep)
    }
}
