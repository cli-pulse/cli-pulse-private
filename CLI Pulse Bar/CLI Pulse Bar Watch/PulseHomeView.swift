import SwiftUI
import CLIPulseCore

/// Pulse home — the glance-first landing page of the redesign. Replaces
/// the standalone Overview list: the signature ECG waveform, a hero today
/// number, a row of stat chips that jump to the other pages, and the
/// Overview's unique data (server status, requests, top projects, risk
/// signals) folded in below as crown-scroll sections.
///
/// Presentation-only — reads `state.*`, never mutates the data layer.
/// Owns a single `ScrollView` so the Crown scrolls content and the page
/// only paginates at the scroll edge (review R1).
struct PulseHomeView: View {
    @EnvironmentObject var state: WatchAppState
    /// The paired iPhone's "Hide personal information" (`PersonalInfoMask`).
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    @Binding var selectedTab: WatchTab

    private var activity: Double {
        WatchPulseFormat.activityLevel(activeSessions: activeSessions)
    }

    /// 1.60 (59-05): the sessions the iPhone's Sessions tab lists under
    /// Active, counted now (`DashboardCounts`), not the dashboard's figure
    /// from the last refresh. Since 1.61 (B4) the Live page lists the same
    /// rows (`WatchLivePage`), so the chip and the page agree.
    private var activeSessions: Int {
        DashboardCounts.activeSessions(state.sessions, now: state.sessionsClock())
    }

    /// 1.61 (B4): the account's online devices, counted by the Watch on the
    /// same rule and clock (`DashboardCounts`), from every device's status and
    /// last-seen time. The server's figure only when no list has arrived (an
    /// iPhone before 1.61, before the Watch's own first device fetch).
    private func onlineDevices(_ dash: DashboardSummary) -> Int {
        DashboardCounts.watchOnlineDevices(
            presence: state.devicePresence, presenceAt: state.devicePresenceAt,
            dashboardFigure: dash.online_devices, dashboardAt: state.lastRefresh, now: state.sessionsClock())
    }

    private var visibleProviders: [ProviderUsage] { state.visibleProviders }

    /// Uses the same pressure order as Rings and provider cards.
    private var mainQuotaSnapshot:
        WatchProviderQuotaSnapshot?
    {
        WatchRingMath.orderedQuotaSnapshots(
            visibleProviders,
            accounts: state.enabledProviderAccounts
        )
        .first
    }

    private var weekCost: Double {
        WatchPulseFormat.weekToDateCost(visibleProviders)
    }

    var body: some View {
        ScrollView {
            // Lazy: this glance has grown long (waveform + hero + sparkline +
            // chips + quota teaser + several cards) — defer off-screen rows.
            LazyVStack(spacing: 10) {
                header
                PulseWaveform(activityLevel: activity)

                if state.providerDataLoaded,
                   visibleProviders.isEmpty,
                   state.enabledProviderAccounts.isEmpty {
                    providerSetupCard
                }

                if let dash = state.dashboard {
                    hero(dash)
                    sparkline(dash)
                    chips(dash)
                    tightestQuota()
                    folded(dash)
                    recentActivity(dash)
                    if let last = state.lastRefresh {
                        HStack(spacing: 4) {
                            Image(systemName: "clock").font(.system(size: 9))
                            Text(last, style: .relative)
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 2)
                    }
                } else if state.isLoading {
                    WatchLoadingState()
                } else if let err = state.lastError {
                    WatchErrorState(title: L10n.watch.couldntLoadData, message: err) {
                        Task { await state.refreshAll() }
                    }
                } else {
                    emptyState
                }

                // v1.41: machine health is independent of the dashboard aggregate,
                // so render it even when the dashboard fetch failed / is loading.
                machineSection
            }
            .padding(.horizontal, 2)
        }
        .refreshable { await state.refreshAll() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PulseTheme.accent)
            Text(L10n.auth.title)
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Circle()
                .fill(state.serverOnline ? Color.green : Color.red)
                .frame(width: 7, height: 7)
                .accessibilityLabel(state.serverOnline ? L10n.dashboard.serverOnline : L10n.dashboard.serverOffline)
        }
    }

    private var providerSetupCard: some View {
        WatchCard {
            VStack(spacing: 5) {
                Image(systemName: "laptopcomputer")
                    .font(.title3)
                    .foregroundStyle(PulseTheme.accent)
                    .accessibilityHidden(true)
                Text(L10n.providers.noData)
                    .font(.caption.weight(.semibold))
                // Not when every provider is only switched off on the Mac.
                if state.nothingSynced {
                    Text(L10n.macSetup.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(
                            horizontal: false,
                            vertical: true
                        )
                }
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Hero

    @ViewBuilder
    private func hero(_ dash: DashboardSummary) -> some View {
        Button {
            state.showCost.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                if state.showCost {
                    BigMetric(
                        full: CostFormatter.format(dash.total_estimated_cost_today),
                        abbreviated: WatchPulseFormat.abbreviatedCost(dash.total_estimated_cost_today),
                        color: .green
                    )
                    Text(L10n.watch.todayTokens(CostFormatter.formatUsage(dash.total_usage_today)))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    let usage = CostFormatter.formatUsage(dash.total_usage_today)
                    BigMetric(full: usage, abbreviated: usage)
                    Text(L10n.dashboard.today)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Redact the spend/usage figure under Always-On / lock
            // (system applies .privacy redaction to privacySensitive views).
            .privacySensitive()
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(L10n.watch.toggleCostHint)
    }

    // MARK: - Usage trend sparkline

    @ViewBuilder
    private func sparkline(_ dash: DashboardSummary) -> some View {
        if dash.trend.count >= 2 {
            ActivityTimelineChart(trend: dash.trend, style: .watch, showLabels: false)
                .accessibilityHidden(true) // decorative; the hero states the number
        }
    }

    // MARK: - Tightest quota teaser (jumps to Quota)

    @ViewBuilder
    private func tightestQuota() -> some View {
        if let quotaSnapshot = mainQuotaSnapshot {
            let p = quotaSnapshot.provider
            let accounts = state.accounts(for: p.provider)
            let constrainedAccount =
                accounts.first {
                    $0.id == quotaSnapshot.accountID
                }
                ?? ProviderAccountPresentation
                    .mostConstrainedEnabledAccount(in: accounts)
            let color: Color =
                quotaSnapshot.isStale
                    ? .gray
                    : WatchTheme.tierColor(
                        WatchRingMath.tier(
                            usagePercent:
                                quotaSnapshot.usagePercent
                        ),
                        base:
                            PulseTheme.providerColor(
                                p.provider
                            )
                    )
            Button {
                selectedTab = .quota
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: L10n.providers.quota, icon: "gauge.with.needle")
                    HStack(spacing: 6) {
                        Circle()
                            .fill(PulseTheme.providerColor(p.provider))
                            .frame(width: 8, height: 8)
                        Text(
                            accounts.count > 1
                                ? "\(p.provider) · "
                                    + L10n.providers.accountsCount(
                                        accounts.count
                                    )
                                : p.provider
                        )
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: 4)
                        Text(
                            L10n.watch.percentLeft(
                                quotaSnapshot.remainingPercent
                            )
                        )
                            .font(WatchTheme.monoNumber(size: 12))
                            .foregroundStyle(color)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    if accounts.count > 1,
                       let constrainedAccount {
                        Text(
                            L10n.watch.tightestAccount(
                                watchAccountLabel(
                                    constrainedAccount,
                                    in: accounts,
                                    hidePersonalInfo: hidePersonalInfo
                                )
                            )
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    if let freshnessAccount =
                        constrainedAccount ?? accounts.first {
                        WatchAccountFreshnessLabel(
                            account: freshnessAccount
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(WatchTheme.cardFill, in: RoundedRectangle(cornerRadius: WatchTheme.cardRadius))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Recent activity

    @ViewBuilder
    private func recentActivity(_ dash: DashboardSummary) -> some View {
        if !dash.recent_activity.isEmpty {
            WatchCard {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: L10n.dashboard.activity, icon: "clock.arrow.circlepath")
                    ForEach(Array(dash.recent_activity.prefix(3))) { item in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.caption)
                                .lineLimit(1)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    // MARK: - Stat chips

    private func chips(_ dash: DashboardSummary) -> some View {
        let devicesOnline = onlineDevices(dash)
        // The Alerts page's own count, not the cloud's `unresolved_alerts`:
        // the list the iPhone relays also holds its quota alerts, which are
        // never uploaded (WatchAlertSort.open).
        let openAlertCount = WatchAlertSort.open(state.alerts).count
        return HStack(spacing: 6) {
            StatChip(
                icon: "terminal",
                value: "\(activeSessions)",
                tint: .blue,
                accessibilityText: L10n.watch.sessionsCount(activeSessions),
                action: { selectedTab = .live }
            )
            StatChip(
                icon: "desktopcomputer",
                value: "\(devicesOnline)",
                tint: .cyan,
                accessibilityText: L10n.watch.devicesCount(devicesOnline)
            )
            if openAlertCount > 0 {
                StatChip(
                    icon: "bell.badge",
                    value: "\(openAlertCount)",
                    tint: .red,
                    emphasized: true,
                    accessibilityText: L10n.watch.alertsCount(openAlertCount),
                    action: { selectedTab = .alerts }
                )
            }
        }
    }

    // MARK: - Folded Overview data (crown-scroll)

    @ViewBuilder
    private func folded(_ dash: DashboardSummary) -> some View {
        // Requests + this-week cost. Requests only under the Overview rule:
        // the Watch only ever holds the cloud dashboard (its own
        // dashboard_summary fetch or the iPhone's relay), whose request count
        // is always 0 (APIClient.dashboardSummary(from:)), so on the Watch the
        // card holds the week cost alone, and nothing when costs are hidden.
        if OverviewFormatters.showsRequestsMetric(route: state.refreshRoute, sessions: state.sessions) || state.showCost {
            WatchCard {
                VStack(spacing: 6) {
                    if OverviewFormatters.showsRequestsMetric(route: state.refreshRoute, sessions: state.sessions) {
                        WatchMetricRow(
                            label: L10n.dashboard.requests,
                            value: "\(dash.total_requests_today)",
                            icon: "arrow.up.arrow.down"
                        )
                    }
                    if state.showCost {
                        WatchMetricRow(
                            label: L10n.providers.thisWeek,
                            value: CostFormatter.format(weekCost),
                            icon: "calendar",
                            valueColor: .green
                        )
                    }
                }
            }
        }

        if dash.showsTopProjectsCard {
            WatchCard {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: L10n.dashboard.topProjects, icon: "folder")
                    ForEach(Array(dash.top_projects.prefix(3))) { proj in
                        HStack(spacing: 6) {
                            // v1.58 (P1-6): no scan here to number it by.
                            Text(PersonalInfoMask.projectName(
                                proj.name, numbers: .none, hidePersonalInfo: hidePersonalInfo) ?? "")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(CostFormatter.formatUsage(proj.usage))
                                .font(.caption.weight(.semibold).monospacedDigit())
                        }
                    }
                }
            }
        }

        if dash.showsRiskSignalsCard {
            WatchCard {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: L10n.dashboard.riskSignals, icon: "exclamationmark.triangle.fill")
                    ForEach(dash.risk_signals, id: \.self) { signal in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                            Text(signal)
                                .font(.caption2)
                                .lineLimit(2)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Machine section (v1.41)

    /// Read-only per-device Machine cards, each drilling into a detail List. No
    /// controls (by design). Rendered INDEPENDENTLY of the dashboard fetch (a
    /// dashboard failure must not hide fresh machine-health data).
    @ViewBuilder
    private var machineSection: some View {
        if !state.devices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader(title: L10n.machine.deviceHealth, icon: "desktopcomputer")
                ForEach(state.devices) { d in
                    NavigationLink {
                        WatchMachineDetailView(device: d)
                    } label: {
                        WatchMachineCard(device: d, now: state.sessionsClock(), numbers: state.deviceNameNumbers)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.clockwise")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text(L10n.watch.pullToRefresh)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}
