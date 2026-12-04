import SwiftUI
import CLIPulseCore

struct iOSOverviewTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState
    /// v1.58 (P1-6): the exports follow "Hide personal information" (no
    /// project numbers: the iPhone has no scan).
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Whether this iPhone has a paired Remote Control Mac. Read when the tab
    /// appears, pairing included: the list is in the keychain, not for `body`.
    @State private var hasPairedMacs = false
    @State private var showsNearbyMacs = false

    private var isIPad: Bool { horizontalSizeClass == .regular }
    private var accountGroups: [ProviderAccountGroup] {
        ProviderAccountPresentation.groups(
            providerState.providerAccounts
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Server status
                    HStack {
                        Circle()
                            .fill(state.serverOnline ? .green : .red)
                            .frame(width: 8, height: 8)
                        Text(state.serverOnline ? L10n.dashboard.serverOnline : L10n.dashboard.serverOffline)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let lastRefresh = state.lastRefresh {
                            Text(L10n.dashboard.updated(RelativeTime.format(ISO8601DateFormatter().string(from: lastRefresh))))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal)

                    if showsDemoHint {
                        demoHint
                    }

                    // System Monitor S5: read-only device-health summary for any
                    // paired Mac that reports sensors. Independent of the cost
                    // dashboard so it shows even before/without dashboard data.
                    deviceHealthSection
                    if OverviewSyncSetup.nearbyMacsLead(macStep: state.macSetupStep, hasPairedMacs: hasPairedMacs) {
                        nearbyMacsSection
                    }

                    if !accountGroups.isEmpty {
                        providerAccountSummary
                    }

                    if let dash = state.dashboard {
                        // 1.59: an account with nothing synced gets zeros from
                        // the cloud, so its dashboard arrives all the same.
                        // Above those zeros, say why they are zeros and what
                        // to do on the Mac (`OverviewSyncSetup`).
                        if let step = state.macSetupStep {
                            iOSSyncOnboardingCard(step: step)
                                .padding(.horizontal)
                            if !OverviewSyncSetup.nearbyMacsLead(macStep: step, hasPairedMacs: hasPairedMacs) {
                                nearbyMacsSection
                            }
                        }

                        metricsGrid(dash)

                        // v1.41: GitHub-style usage-activity heatmap (year of
                        // daily cost/token intensity), cloud-hydrated. Mirrors
                        // the macOS Overview's CompactUsageCard; taps drill into
                        // the full iOSUsageDashboardView.
                        iOSUsageHeatmapCard()
                            #if DEBUG
                            .id(ScreenshotLaunch.ScrollTarget.activity)
                            #endif

                        // Activity timeline sparkline
                        if !dash.trend.isEmpty {
                            activityTimeline(dash.trend)
                        }

                        if state.showCost {
                            costSection

                            // v1.14 (2026-05-08): cross-platform parity with macOS
                            // Overview. The forecast is computed from cloud
                            // `daily_usage_metrics` + (where present) the local
                            // CostUsageScanner override; iOS only has the cloud
                            // path so its bounds are looser, but the data shape
                            // is identical — `state.costForecast` is populated
                            // from the same `refreshCostForecast()` that macOS
                            // uses (DataRefreshManager.swift:~1786).
                            if let forecast = state.costForecast {
                                forecastSection(forecast)
                            }
                        }

                        providerBreakdown(dash)
                        topProjects(dash)
                        riskSignals(dash)
                    } else if state.isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else if accountGroups.isEmpty {
                        // No refresh has answered, so nothing is known about
                        // the account: loading, or why it failed. Up to 1.64
                        // the setup card stood here, also for someone whose Mac
                        // has synced for months.
                        iOSNoRowsView(title: L10n.dashboard.title, systemImage: "gauge.with.dots.needle.33percent")
                    } else {
                        // Account snapshots can arrive before the broader
                        // dashboard aggregation. The summary above is valid
                        // content, so do not replace it with a Mac setup card.
                        EmptyView()
                    }
                }
                .padding(.vertical)
                #if DEBUG
                .modifier(ScreenshotLaunch.ScrollToTarget())
                #endif
            }
            .onAppear(perform: readPairedMacs)
            // Here and not in the section's button: the section changes place
            // when the first data arrives, and a link that goes away can take
            // the screen it opened with it.
            .navigationDestination(isPresented: $showsNearbyMacs) {
                if RemoteControlFeature.isAvailable() {
                    LANNearbyMacsView()
                }
            }
            .navigationTitle(L10n.dashboard.title)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        state.requestRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(state.isLoading)
                    .accessibilityLabel(L10n.common.refresh)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Menu {
                        if let url = ExportService.exportCostReportCSV(
                            dashboard: state.dashboard, counts: state.dashboardCounts(),
                            providers: providerState.providers, sessions: state.sessions,
                            hidePersonalInfo: hidePersonalInfo, projectNumbers: .none
                        ) {
                            ShareLink(item: url) { Label(L10n.dashboard.exportCostReport, systemImage: "doc.text") }
                        }
                        if let url = ExportService.exportSessionsCSV(
                            sessions: state.sessions, hidePersonalInfo: hidePersonalInfo, projectNumbers: .none
                        ) {
                            ShareLink(item: url) { Label(L10n.dashboard.exportSessions, systemImage: "list.bullet") }
                        }
                        if let url = ExportService.exportProviderSummaryCSV(providers: providerState.providers) {
                            ShareLink(item: url) { Label(L10n.dashboard.exportProviders, systemImage: "chart.bar") }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel(L10n.dashboard.export)
                }
            }
            .refreshable {
                await state.refreshAll()
            }
        }
    }

    private var providerAccountSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PulseTheme.accent)
                Text(L10n.providers.accountConfiguration)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Text(
                    L10n.providers.accountsCount(
                        providerState.providerAccounts.count
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if let latest =
                ProviderAccountPresentation
                    .latestFreshnessTimestamp(
                        in: providerState.providerAccounts
                    ) {
                Text(
                    L10n.dashboard.updated(
                        RelativeTime.format(latest)
                    )
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            ForEach(accountGroups) { group in
                HStack(spacing: 10) {
                    Image(systemName: group.provider.iconName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(
                            PulseTheme.providerColor(
                                group.provider.rawValue
                            )
                        )
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.provider.rawValue)
                            .font(.subheadline.weight(.medium))
                        Text(
                            L10n.providers.accountsCount(
                                group.accounts.count
                            )
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let freshest =
                        ProviderAccountPresentation
                            .latestFreshnessTimestamp(
                                in: group.accounts
                            ) {
                        Text(RelativeTime.format(freshest))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }

            Button {
                state.selectedTab = .providers
            } label: {
                Label(
                    L10n.tab.providers,
                    systemImage: "chevron.right"
                )
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(PulseTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    // MARK: - Metrics Grid

    private struct MetricTile: Identifiable {
        let id: String
        let title: String
        let value: String
        let icon: String
        let color: Color
        var badge: String? = nil
    }

    private func metricTiles(_ dash: DashboardSummary) -> [MetricTile] {
        var tiles = [
            MetricTile(id: "usage", title: L10n.dashboard.usageToday, value: CostFormatter.formatUsage(dash.total_usage_today), icon: "chart.bar.fill", color: PulseTheme.accent),
            // "Cost Today", not "Est. Cost": the badge already says Estimated (or Exact,
            // which the old title contradicted), so the title does not repeat it.
            MetricTile(id: "cost", title: L10n.dashboard.costToday, value: CostFormatter.format(dash.total_estimated_cost_today), icon: "dollarsign.circle", color: .green, badge: dash.cost_status),
        ]
        // Requests only where something counts them (the Mac's local refresh
        // route, which the iPhone and iPad never take): the cloud dashboard
        // always says 0.
        if OverviewFormatters.showsRequestsMetric(route: state.refreshRoute, sessions: state.sessions) {
            tiles.append(MetricTile(id: "requests", title: L10n.dashboard.requests, value: "\(dash.total_requests_today)", icon: "arrow.up.arrow.down", color: .purple))
        }
        // v1.58: the rows the Sessions tab lists under Active, so the tile and
        // the tab agree; 1.60 (59-05): and the devices seen within the grace,
        // both counted now (`DashboardCounts`), not `dashboard_summary`'s
        // figures from the refresh.
        let counts = state.dashboardCounts()
        tiles += [
            MetricTile(id: "sessions", title: L10n.tab.sessions,
                       value: "\(counts.activeSessions)", icon: "terminal", color: .cyan),
            MetricTile(id: "devices", title: L10n.dashboard.onlineDevices, value: "\(counts.onlineDevices)", icon: "desktopcomputer", color: .blue),
            MetricTile(id: "alerts", title: L10n.tab.alerts, value: "\(dash.unresolved_alerts)", icon: "bell.badge", color: dash.unresolved_alerts > 0 ? .orange : .gray),
        ]
        return tiles
    }

    private func metricCard(_ tile: MetricTile) -> some View {
        iOSMetricCard(title: tile.title, value: tile.value, icon: tile.icon, color: tile.color, badge: tile.badge)
    }

    private func metricsGrid(_ dash: DashboardSummary) -> some View {
        let tiles = metricTiles(dash)
        return Group {
            if isIPad {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 10)], spacing: 10) {
                    ForEach(tiles) { metricCard($0) }
                }
            } else {
                // Two across; with an odd count the last row takes three, so
                // no tile sits alone next to an empty slot.
                VStack(spacing: 10) {
                    ForEach(OverviewFormatters.metricRows(count: tiles.count), id: \.self) { row in
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(tiles[row]) { metricCard($0) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Device Health (System Monitor S5)

    @ViewBuilder
    private var deviceHealthSection: some View {
        let healthy = state.devices.filter { $0.hasDeviceHealth }
        let numbers = state.deviceNameNumbers
        if !healthy.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: L10n.machine.deviceHealth, icon: "waveform.path.ecg")
                ForEach(healthy) { device in
                    // v1.41: drill into the full read-only Machine view (System /
                    // Sensors / Battery / Power). Closure-destination form (matches
                    // the Remote Approvals banner) — DeviceRecord isn't Hashable.
                    NavigationLink {
                        iOSMachineView(deviceID: device.id)
                    } label: {
                        DeviceHealthCard(device: device, name: PersonalInfoMask.deviceName(
                            device.name, id: device.id, numbers: numbers,
                            hidePersonalInfo: hidePersonalInfo) ?? "")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    // MARK: - Demo (1.65)

    /// Not in a screenshot capture: every App Store panel is drawn from Demo.
    private var showsDemoHint: Bool {
        #if DEBUG
        guard ScreenshotLaunch.activeRequest == nil else { return false }
        #endif
        return state.isDemoMode
    }

    /// Demo looks like an account with data, and the only way out of it was
    /// Settings › Sign Out. This does the same: back to the sign-in screen.
    private var demoHint: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                demoHintText
                Spacer(minLength: 0)
                demoSignInButton
            }
            VStack(alignment: .leading, spacing: 10) {
                demoHintText
                demoSignInButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(PulseTheme.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private var demoHintText: some View {
        Text(L10n.auth.demoHint)
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var demoSignInButton: some View {
        Button(L10n.settings.signIn) {
            state.signOut()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(PulseTheme.accent)
    }

    // MARK: - Nearby Macs (remote-control M0)

    /// Entry to the LAN remote-control list. A button that opens it, not an
    /// auto-started browser: Bonjour starts when the destination appears,
    /// which is when the local-network prompt is allowed to fire.
    @ViewBuilder
    private var nearbyMacsSection: some View {
        // M3 dark-ship: no entry point when the build does not offer it.
        if RemoteControlFeature.isAvailable() {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: L10n.remote.nearbyMacs, icon: "desktopcomputer")
                Button {
                    showsNearbyMacs = true
                } label: {
                    HStack {
                        Image(systemName: "iphone.and.arrow.forward")
                        Text(L10n.remote.title)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
        }
    }

    /// For `OverviewSyncSetup.nearbyMacsLead`. No keychain read in a build
    /// that does not offer the feature.
    private func readPairedMacs() {
        hasPairedMacs = RemoteControlFeature.isAvailable() && !LANPairingStore.peers().isEmpty
    }

    // MARK: - Cost Section

    private var costSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "dollarsign.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                Text(L10n.dashboard.costSummary)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                // v1.51 — three states, not two. See `CostSummary.fidelity`:
                // `isPrecise` says where the number came from, and the old badge
                // used it to make a claim about how accurate the number is.
                let fidelity = providerState.costSummary.fidelity
                let fidelityColor: Color = fidelity == .exact ? .green : .orange
                Text(L10n.cost.fidelityLabel(fidelity))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(fidelityColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(fidelityColor.opacity(0.15))
                    .clipShape(Capsule())
            }

            // The two amounts side by side outgrow the card when they are
            // long: a display currency with a wide symbol on a small iPhone,
            // any amount at the larger text sizes, and Demo mode, the one
            // place this card has token counts to put beside them. SwiftUI
            // then broke the amount itself across two lines. As on the Mac
            // (1.63.4), the first layout that fits: the two figures side by
            // side; each count on a line of its own under its amount; the
            // 30-day figure under today's.
            ViewThatFits(in: .horizontal) {
                costFigures(stacksTokens: false)
                costFigures(stacksTokens: true)
                VStack(alignment: .leading, spacing: 8) {
                    todayCostFigure(stacksTokens: false)
                    thirtyDayCostFigure(stacksTokens: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Per-provider breakdown — always use 30-day to match the header.
            // v1.10.6: prior code fell back to `todayByProvider` when not precise,
            // which rendered all-zero rows under the "30 Day Est." label because
            // the server didn't emit per-provider today cost. The new
            // `provider_summary` RPC returns a real 30-day sum, so clients
            // without a local scan can show consistent numbers here.
            let breakdownData = providerState.costSummary.thirtyDayByProvider
            // Say which figure the rows split: right under Today's total, a
            // provider's 30-day cost read as more than the whole day's.
            if !breakdownData.isEmpty {
                Text(providerState.costSummary.isPrecise ? L10n.cost.thirtyDayPrecise : L10n.dashboard.thirtyDayEst)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            ForEach(Array(breakdownData.sorted(by: { $0.cost > $1.cost }).prefix(5)), id: \.provider) { item in
                HStack {
                    Circle()
                        .fill(PulseTheme.providerColor(item.provider))
                        .frame(width: 8, height: 8)
                    Text(item.provider)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let sub = providerState.costSummary.subscriptionByProvider.first(where: { $0.provider == item.provider }) {
                        Text(sub.plan)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    Spacer()
                    Text(CostFormatter.format(item.cost))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.green)
                }
            }

            // Subscriptions
            if !providerState.costSummary.subscriptionByProvider.isEmpty {
                Divider()
                HStack {
                    Image(systemName: "creditcard")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(L10n.dashboard.subscriptions)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(CostFormatter.format(providerState.costSummary.subscriptionTotal) + L10n.subscription.perMonth)
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.orange)
                }

                ForEach(providerState.costSummary.subscriptionByProvider, id: \.provider) { item in
                    HStack {
                        Text("\(item.provider) \(item.plan)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Text(CostFormatter.format(item.monthlyCost))
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                }
            }

            // Subscription Utilization
            if !providerState.costSummary.utilization.isEmpty {
                Divider()
                HStack {
                    Image(systemName: "chart.bar")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(L10n.dashboard.subscriptionUtilization)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                ForEach(providerState.costSummary.utilization.prefix(2), id: \.provider) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(item.provider) \(item.plan)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(CostFormatter.format(item.apiEquivCost) + " / " + CostFormatter.format(item.subscriptionCost))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        GeometryReader { geo in
                            let fraction = min(item.utilizationPercent / 100.0, 1.0)
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.gray.opacity(0.2))
                                    .frame(height: 6)
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(iOSUtilizationColor(item.utilizationPercent))
                                    .frame(width: geo.size.width * CGFloat(fraction), height: 6)
                            }
                        }
                        .frame(height: 6)
                        HStack {
                            Text(L10n.dashboard.utilizedPercent(item.utilizationPercent))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            if !item.valueMultiplier.isEmpty {
                                Text(L10n.dashboard.valueMultiplier(item.valueMultiplier))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(iOSUtilizationColor(item.utilizationPercent))
                            }
                            Spacer()
                        }
                    }
                }
            }

            // Grand total
            if !providerState.costSummary.subscriptionByProvider.isEmpty {
                Divider()
                HStack {
                    Text(L10n.dashboard.totalMonthly)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("~" + CostFormatter.format(providerState.costSummary.grandTotal))
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding()
        .background(PulseTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    /// Today's and the 30-day figure side by side, each token count beside
    /// its amount, or with `stacksTokens` under it.
    ///
    /// No trailing spacer: `ViewThatFits` compares ideal widths, and the
    /// stack's spacing before a spacer would count against this layout. The
    /// caller's frame takes the rest of the row.
    private func costFigures(stacksTokens: Bool) -> some View {
        HStack(alignment: .top, spacing: 24) {
            todayCostFigure(stacksTokens: stacksTokens)
            thirtyDayCostFigure(stacksTokens: stacksTokens)
        }
    }

    private func todayCostFigure(stacksTokens: Bool) -> some View {
        costFigure(
            label: L10n.dashboard.today,
            amount: CostFormatter.format(providerState.costSummary.todayTotal),
            tokens: providerState.costSummary.todayTokens,
            stacksTokens: stacksTokens
        )
    }

    private func thirtyDayCostFigure(stacksTokens: Bool) -> some View {
        costFigure(
            label: providerState.costSummary.isPrecise ? L10n.cost.thirtyDayPrecise : L10n.dashboard.thirtyDayEst,
            amount: CostFormatter.format(providerState.costSummary.thirtyDayTotal),
            tokens: providerState.costSummary.thirtyDayTokens,
            stacksTokens: stacksTokens
        )
    }

    private func costFigure(label: String, amount: String, tokens: Int, stacksTokens: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if stacksTokens {
                costAmount(amount)
                if tokens > 0 {
                    // On a line of its own the count names its unit; beside
                    // the amount there is room for the number alone.
                    costTokens(L10n.cost.tokensValue(TokenFormatter.format(tokens)))
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    costAmount(amount)
                    if tokens > 0 {
                        costTokens(L10n.cost.tokensShortSuffix(TokenFormatter.format(tokens)))
                    }
                }
            }
        }
    }

    /// One line, always: if even the last layout is too wide (`ViewThatFits`
    /// uses it whether it fits or not), the amount shrinks rather than split
    /// its digits across two lines.
    private func costAmount(_ amount: String, color: Color = .green) -> some View {
        Text(amount)
            .font(.title3.weight(.bold).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private func costTokens(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    /// One of the forecast card's two amounts under its label.
    private func forecastFigure(label: String, amount: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            costAmount(CostFormatter.format(amount), color: color)
        }
    }

    private func iOSUtilizationColor(_ percent: Double) -> Color {
        OverviewFormatters.utilizationColor(percent)
    }

    // MARK: - Cost Forecast (v1.14 iOS parity)

    /// Mirrors macOS `OverviewTab.forecastCard(_:)` (CLI Pulse Bar/OverviewTab.swift)
    /// at iOS-friendly type sizes. Same `CostForecast` data shape, same labels.
    private func forecastSection(_ forecast: CostForecast) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
                Text(L10n.forecast.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(L10n.forecast.estimate)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.15))
                    .clipShape(Capsule())
            }

            // Side by side while both amounts fit; the amount so far under
            // the forecast when they do not, so neither is broken across two
            // lines (see the Cost Summary's figures above).
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    forecastFigure(label: L10n.forecast.monthEnd, amount: forecast.predictedMonthTotal, color: .blue)
                    forecastFigure(label: L10n.forecast.soFar, amount: forecast.actualToDate, color: .green)
                }
                VStack(alignment: .leading, spacing: 8) {
                    forecastFigure(label: L10n.forecast.monthEnd, amount: forecast.predictedMonthTotal, color: .blue)
                    forecastFigure(label: L10n.forecast.soFar, amount: forecast.actualToDate, color: .green)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if forecast.isReliable {
                HStack(spacing: 4) {
                    Text(L10n.forecast.confidence)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text("\(CostFormatter.format(forecast.lowerBound)) – \(CostFormatter.format(forecast.upperBound))")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(L10n.forecast.insufficientData)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            // Progress bar: days elapsed in month
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.blue.opacity(0.1))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.blue)
                        .frame(
                            width: geo.size.width
                                * CGFloat(forecast.currentDayOfMonth)
                                / CGFloat(max(forecast.daysInMonth, 1)),
                            height: 4
                        )
                }
            }
            .frame(height: 4)

            Text(L10n.cost.dayProgress(forecast.currentDayOfMonth, forecast.daysInMonth))
                .font(.caption2)
                .foregroundStyle(.quaternary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.blue.opacity(0.04))
        )
        .padding(.horizontal)
    }

    // MARK: - Provider Breakdown

    private func providerBreakdown(_ dash: DashboardSummary) -> some View {
        // v1.10.7: the server's `dashboard_summary` RPC returns
        // `provider_breakdown: []` for cloud-only clients, so fall back to
        // the fully-populated `providerState.providers` list (the same data
        // that drives the Providers tab) when the dashboard has nothing.
        // DataRefreshManager.completeRefresh() also synthesises this into
        // `dashboard.provider_breakdown`; this UI-level fallback is a belt-
        // and-braces guard in case the dashboard is read before the refresh
        // completes.
        let source: [ProviderBreakdown] = {
            if !dash.provider_breakdown.isEmpty { return dash.provider_breakdown }
            return providerState.providers.map {
                ProviderBreakdown(
                    provider: $0.provider,
                    usage: $0.today_usage,
                    estimated_cost: $0.estimated_cost_today,
                    cost_status: $0.cost_status_today,
                    remaining: $0.remaining
                )
            }
        }()
        // v1.10.7: rank by cost desc + drop 0-activity rows + scale bars by
        // cost. See `OverviewFormatters.rankedProviderBreakdown` for why —
        // `usage` semantics vary by provider (quota %, billable tokens,
        // cache-read counts) so bars scaled by usage gave Claude a full bar
        // and crushed Codex to a sliver.
        let enabledProviders = OverviewFormatters.rankedProviderBreakdown(
            source, enabledNames: providerState.enabledProviderNames)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PulseTheme.accent)
                Text(L10n.dashboard.providerUsage)
                    .font(.subheadline.weight(.semibold))
            }

            ForEach(enabledProviders) { provider in
                let fraction = OverviewFormatters.providerUsageBarFraction(
                    provider, in: enabledProviders)

                UsageBar(
                    label: provider.provider,
                    value: fraction,
                    color: PulseTheme.providerColor(provider.provider),
                    detail: "\(CostFormatter.formatUsage(provider.usage)) \u{00B7} \(CostFormatter.format(provider.estimated_cost))"
                )
            }

            if enabledProviders.isEmpty {
                Text(L10n.dashboard.noEnabledWithData)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(PulseTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    // MARK: - Top Projects

    /// Only with projects to list, like the Mac and Watch
    /// (`showsTopProjectsCard`): nothing fills them yet, and the empty card
    /// told everyone "No projects tracked yet".
    @ViewBuilder
    private func topProjects(_ dash: DashboardSummary) -> some View {
        if dash.showsTopProjectsCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PulseTheme.accent)
                    Text(L10n.dashboard.topProjects)
                        .font(.subheadline.weight(.semibold))
                }
                TopProjectsList(projects: dash.top_projects, style: .iOS, hidePersonalInfo: hidePersonalInfo)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(PulseTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
        }
    }

    // MARK: - Risk Signals

    @ViewBuilder
    private func riskSignals(_ dash: DashboardSummary) -> some View {
        if dash.showsRiskSignalsCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.shield")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(L10n.dashboard.riskSignals)
                        .font(.subheadline.weight(.semibold))
                }
                RiskSignalsList(signals: dash.risk_signals, style: .iOS)
            }
            // Full width like every other card; without it the card hugged
            // its two short lines and stopped halfway across the screen.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color.orange.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
        }
    }

    // MARK: - Activity Timeline

    private func activityTimeline(_ trend: [UsagePoint]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "chart.bar.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PulseTheme.accent)
                // Its own title: the heatmap card above is "Activity" too.
                Text(L10n.dashboard.hourlyActivity)
                    .font(.subheadline.weight(.semibold))
            }
            ActivityTimelineChart(trend: trend, style: .iOS)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(PulseTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }
}

// MARK: - Sync Onboarding Card

/// The setup card: `iOSMacSetupGuide` on a card of its own, for the Overview
/// and the Providers tab. Settings draws the guide in a form row.
struct iOSSyncOnboardingCard: View {
    let step: OverviewSyncSetup.MacStep

    var body: some View {
        iOSMacSetupGuide(step: step)
            .padding()
            .background(PulseTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(PulseTheme.accent.opacity(0.2), lineWidth: 1)
            )
    }
}

/// What to do on the Mac while the account has nothing synced
/// (`OverviewSyncSetup.MacStep`): install CLI Pulse there and sign in with this
/// account, or look at the Mac that is paired and has sent nothing.
struct iOSMacSetupGuide: View {
    let step: OverviewSyncSetup.MacStep

    @EnvironmentObject var state: AppState
    @EnvironmentObject var authState: AuthState
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch step {
            case .noMac:
                header(title: L10n.macSetup.title) { caption(L10n.macSetup.intro) }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    iOSSetupStepRow(number: 1, icon: "arrow.down.app", text: L10n.macSetup.stepInstall)
                    iOSSetupStepRow(number: 2, icon: "person.crop.circle", text: L10n.macSetup.stepSignIn)
                    signInWays
                    iOSSetupStepRow(number: 3, icon: "terminal", text: L10n.macSetup.stepUse)
                }
                shareButton
                checkButton.buttonStyle(.bordered)
            case .nothingSent(let mac):
                header(title: L10n.macSetup.silentTitle) {
                    if let name = PersonalInfoMask.deviceName(
                        mac.name, id: mac.id, numbers: state.deviceNameNumbers,
                        hidePersonalInfo: hidePersonalInfo) {
                        caption(name)
                    }
                    if let lastSeen = mac.lastSeenText(now: Date()) {
                        caption(lastSeen)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    iOSSetupStepRow(number: 1, icon: "desktopcomputer", text: L10n.macSetup.stepOpen)
                    iOSSetupStepRow(number: 2, icon: "terminal", text: L10n.macSetup.stepUse)
                }
                checkButton.buttonStyle(.borderedProminent)
            }
            lastCheck
        }
        .tint(PulseTheme.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Which sign-in methods the account has, for the lines under step 2.
        // Keyed by the step too: the Mac may be removed while this is open.
        // And by the last refresh: a read that failed is tried again after it,
        // one that worked is not (`loadLinkedIdentitiesIfNeeded`).
        .task(id: step == .noMac ? "\(authState.userId) \(state.lastRefresh?.timeIntervalSince1970 ?? 0)" : "") {
            if step == .noMac { await state.loadLinkedIdentitiesIfNeeded() }
        }
    }

    private func header<Details: View>(title: String, @ViewBuilder details: () -> Details) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(PulseTheme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                details()
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Signing in to this account on the Mac

    @ViewBuilder
    private var signInWays: some View {
        let ways = MacSignInGuide.ways(
            identities: state.linkedIdentities, accountEmail: authState.userEmail,
            hidePersonalInfo: hidePersonalInfo)
        if !ways.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(ways) { way in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: icon(way.method))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(way.method))
                                .font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if way.method == .apple {
                                caption(L10n.macSetup.sameAppleAccount)
                            } else if let address = way.address {
                                // A long press copies it, for the Mac.
                                caption(address).textSelection(.enabled)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if MacSignInGuide.onlyApple(ways, identities: state.linkedIdentities) {
                    caption(L10n.macSetup.otherAppleAccount(L10n.account.linkedAccounts))
                        .padding(.leading, 30)
                }
            }
            // Under the step's icon: its number and the gap. The method's name
            // then lines up with the step's text.
            .padding(.leading, 32)
        }
    }

    private func title(_ method: MacSignInGuide.Method) -> String {
        switch method {
        case .apple: return L10n.auth.signInApple
        case .google: return L10n.auth.signInGoogle
        case .github: return L10n.auth.signInGithub
        case .email: return L10n.settings.email
        }
    }

    /// As in Settings › Linked Accounts.
    private func icon(_ method: MacSignInGuide.Method) -> String {
        switch method {
        case .apple: return "apple.logo"
        case .google: return "globe"
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .email: return "envelope"
        }
    }

    // MARK: Buttons

    // Each has a button style of its own: in Settings' form, a button without
    // one takes the taps of the whole row.

    private var shareButton: some View {
        ShareLink(item: AppStoreListing.url, subject: Text(L10n.auth.title),
                  message: Text(L10n.macSetup.shareMessage)) {
            Label(L10n.macSetup.sendLink, systemImage: "square.and.arrow.up")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
    }

    private var checkButton: some View {
        Button {
            state.requestRefresh()
        } label: {
            HStack {
                if state.isLoading {
                    ProgressView()
                }
                Label(L10n.onboarding.checkSync, systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .disabled(state.isLoading)
    }

    /// What the last check said. Without it the button appears to do nothing.
    @ViewBuilder
    private var lastCheck: some View {
        if let error = state.lastError {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if let lastRefresh = state.lastRefresh {
            caption(L10n.macSetup.checked(RelativeTime.format(min(lastRefresh, Date()), now: Date())))
        }
    }
}

// MARK: - No Rows

/// What a tab with no rows says before its own empty text
/// (`OverviewSyncSetup.NoRows`): still loading, could not load, or nothing
/// synced yet. Nothing for an account with data: the tab has its own words.
struct iOSNoRowsView: View {
    /// What the tab has none of, while nothing is synced.
    let title: String
    let systemImage: String

    @EnvironmentObject var state: AppState

    var body: some View {
        switch state.noRows {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
        case .failed(let message):
            ContentUnavailableView {
                Label(L10n.watch.couldntLoadData, systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button(L10n.common.retry) {
                    state.requestRefresh()
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.isLoading)
            }
            .padding(.vertical, 40)
        case .needsMac:
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                Text(L10n.macSetup.emptyHint)
            } actions: {
                Button(L10n.macSetup.showSteps) {
                    state.selectedTab = .overview
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 40)
        case .nothingToList:
            EmptyView()
        }
    }
}

// MARK: - iOS Metric Card

struct iOSMetricCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color
    var badge: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                if let badge {
                    CostStatusBadge(status: badge)
                }
            }
            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(PulseTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
