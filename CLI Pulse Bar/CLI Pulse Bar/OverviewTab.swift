import SwiftUI
import CLIPulseCore
#if canImport(AppKit)
import AppKit
#endif

struct OverviewTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState
    /// 1.65: what the rows of "Finish setup" follow beside `state`. While it
    /// has one, the local-mode card waits.
    @ObservedObject private var setup = MacSetupController.shared
    @ObservedObject private var privacy = PrivacySettings.shared
    /// v1.58: Top Projects names projects "Project N" with it on, and shows
    /// no path; since P1-6 the exports follow it too.
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    /// 1.68: what macOS says about notifications (nil until it was looked up),
    /// and "Not now" on the line that offers to have it ask.
    @State private var notificationAnswer: MacNotificationPermission.Answer?
    @AppStorage("cli_pulse_notifications_not_now") private var notificationsDismissed = false
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.dashboard.title)
                            .font(.system(size: 14, weight: .bold))
                        if let lastRefresh = state.lastRefresh {
                            Text(L10n.dashboard.updated(RelativeTime.format(ISO8601DateFormatter().string(from: lastRefresh))))
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Spacer()
                    exportMenu
                    serverStatus
                    refreshButton
                }

                // 1.65 (A3): what still stands between this Mac and its first
                // numbers, with a button for each. Above everything else, and
                // nothing at all once nothing is missing. It replaces the
                // folder-access banner, which came only after the collectors.
                MacSetupSection(surface: .overview)

                // iter18 (2026-04-29): when the user is in unauthenticated
                // local mode, show the LocalModeGuideCard at the TOP of
                // the Overview content — regardless of whether
                // collector data has populated `dashboard` yet. iter17
                // had only an empty-state replacement, so once data
                // started flowing the guide disappeared and the user
                // had no reminder they were in local-only mode (or that
                // they could sign in to sync to iPhone). The card is
                // compact (~80–100pt) and slots above the metrics grid
                // without crowding it.
                //
                // v1.59 (59-15 F5): not after "Not now". The card says usage
                // is being collected, and the declined card below says the
                // scan is off. 1.65: nor while the card above asks for what the
                // collecting still needs.
                if LocalCollectionPolicy.showsLocalModeGuide(
                    isAuthenticated: state.isAuthenticated,
                    isLocalMode: state.isLocalMode,
                    consent: state.localScanConsent,
                    setupPending: !state.setupRows(on: .overview, privacy: privacy, settled: setup.settled).isEmpty
                ) {
                    LocalModeGuideCard()
                        .environmentObject(state)
                }

                // v1.50 W-C: "Not now" is sticky, so it needs somewhere to live
                // that is neither a re-shown sheet nor a silent nothing. This
                // card is why an empty Overview reads as a choice the user made
                // rather than as an app that failed to find anything. 1.65: signed
                // in too. "Not now" holds there as well, and nothing said so.
                if state.showsLocalScanDeclined {
                    LocalScanDeclinedCard()
                        .environmentObject(state)
                }

                // v1.44 W5: shown once, right after the app registers its own
                // login item at first value. The registration is silent
                // without this card, and a background app making itself
                // permanent without saying so is the version of the feature
                // that deserves to be rejected — by App Review and by the user.
                if state.showLaunchAtLoginNotice {
                    launchAtLoginNotice
                }

                if offersNotifications { notificationsLine }

                // Codex figures changed on this Mac, and why, with the date.
                // Only for a Mac that had shown Codex figures counted the old
                // way; gone after "Got it" or a month (CodexEstimateChangeNote).
                CodexEstimateChangeNoteCard(hidden: state.isDemoMode)

                // Metric Grid
                if let dash = state.dashboard {
                    metricsGrid(dash)

                    // v1.40 PR-5: compact year-heatmap card → opens the full
                    // Usage Dashboard window (Claude + Codex local history).
                    CompactUsageCard()

                    // Activity timeline sparkline
                    if !dash.trend.isEmpty {
                        activityTimeline(dash.trend)
                    }

                    // Cost summary
                    if state.showCost {
                        costSection

                        // Cost forecast
                        if let forecast = state.costForecast {
                            forecastCard(forecast)
                        }

                        // Yield score (cost-to-code); draws nothing where it
                        // has nothing to show (YieldScoreCardContent).
                        YieldScoreCard(installer: state.helperInstaller)
                    }

                    providerBreakdown(dash)
                    topProjects
                    riskSignals(dash)
                } else if state.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 30)
                } else if state.isLocalMode && !state.isAuthenticated {
                    // iter18: the card above ("Finish setup", or
                    // LocalModeGuideCard once nothing is left to set
                    // up) already explains "what now", so no separate
                    // empty-state card is needed here. Show a
                    // minimal "waiting…" placeholder so the screen
                    // doesn't feel completely blank below the guide.
                    Text(L10n.dashboard.noData)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                } else if !state.isAuthenticated {
                    // iter19 (2026-04-29): unauthenticated user who
                    // hasn't picked local mode either. Pre-iter19 this
                    // fell through to the generic
                    // "No Data Yet / Start using AI tools…" empty
                    // state, which gave the user no path forward —
                    // they couldn't tell whether to sign in, install
                    // something, or wait. The mode-choice card
                    // surfaces the two real options as explicit big
                    // buttons (per user feedback: 直接就让人登陆 或者
                    // 选择 localmode 还是同步模式).
                    WelcomeModeChoice()
                        .environmentObject(state)
                } else {
                    EmptyStateView(
                        icon: "chart.bar.xaxis",
                        title: L10n.dashboard.noData,
                        subtitle: L10n.dashboard.connectHelper
                    )
                }
            }
            .padding(12)
        }
        // Again when the popover comes back to the front, as in Settings.
        .task(id: controlActiveState) { notificationAnswer = await state.notificationAnswer() }
    }

    // MARK: - Notifications

    /// 1.68: only once there is a limit to warn about, and while neither
    /// "Finish setup" nor the launch-at-login notice is there.
    private var offersNotifications: Bool {
        state.offersToAsk(notificationAnswer) && !notificationsDismissed
            && providerState.providers.contains(where: AlertGenerator.hasLimitToWarnAbout)
            && state.setupRows(on: .overview, privacy: privacy, settled: setup.settled).isEmpty
            && !state.showLaunchAtLoginNotice
    }

    private var notificationsLine: some View {
        MissingPermissionLine(
            text: L10n.settings.notificationsNotAsked, button: L10n.settings.allowNotifications,
            action: { Task { notificationAnswer = await MacNotificationPermission.ask() } },
            onNotNow: { notificationsDismissed = true })
            .padding(10)
            .background(PulseTheme.accent.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Server Status

    private var serverStatus: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(state.serverOnline ? .green : .red)
                .frame(width: 6, height: 6)
            Text(state.serverOnline ? L10n.common.online : L10n.common.offline)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }

    private var exportMenu: some View {
        Menu {
            Button {
                saveCSV(named: "cli-pulse-cost-report", title: L10n.dashboard.exportCostReport) {
                    ExportService.exportCostReportCSV(
                        dashboard: state.dashboard,
                        counts: state.dashboardCounts(),
                        providers: providerState.providers,
                        sessions: state.sessions,
                        hidePersonalInfo: hidePersonalInfo,
                        projectNumbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo)
                    )
                }
            } label: {
                Label(L10n.dashboard.exportCostReport, systemImage: "doc.text")
            }
            Button {
                saveCSV(named: "cli-pulse-sessions", title: L10n.dashboard.exportSessions) {
                    ExportService.exportSessionsCSV(
                        sessions: state.sessions,
                        hidePersonalInfo: hidePersonalInfo,
                        projectNumbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo)
                    )
                }
            } label: {
                Label(L10n.dashboard.exportSessions, systemImage: "list.bullet")
            }
            Button {
                saveCSV(named: "cli-pulse-providers", title: L10n.dashboard.exportProviders) {
                    ExportService.exportProviderSummaryCSV(providers: providerState.providers)
                }
            } label: {
                Label(L10n.dashboard.exportProviders, systemImage: "chart.bar")
            }

            Divider()

            #if canImport(PDFKit) && !os(watchOS)
            Button {
                exportPDFReportWithSavePanel()
            } label: {
                Label(L10n.dashboard.exportPdf, systemImage: "doc.richtext")
            }
            #endif
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 10))
        }
        .accessibilityLabel(L10n.dashboard.export)
        .menuStyle(.borderlessButton)
    }

    /// iter23: present `NSSavePanel` defaulting to
    /// `~/Downloads/cli-pulse-report-YYYY-MM-DD.pdf`. The panel's
    /// security-scoped URL grants the App Store sandbox enough
    /// access to write directly to the chosen Downloads location;
    /// without it the iter22 fallback silently lands in
    /// `~/Library/Containers/.../Data/tmp` which the user can't see
    /// in Finder. `NSSavePanel` natively handles overwrite
    /// confirmation, so we don't need our own collision logic in
    /// the user-driven path.
    private func exportPDFReportWithSavePanel() {
        #if canImport(AppKit)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(PDFReportGenerator.reportBaseName(for: Date())).pdf"
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.directoryURL = downloads
        panel.canCreateDirectories = true
        panel.title = L10n.dashboard.exportPdf

        // .modal blocks until the user picks. Cancel → return early
        // so we don't fall through to a silent temp write.
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if let saved = ExportService.exportPDFReport(
            dashboard: state.dashboard,
            counts: state.dashboardCounts(),
            providers: providerState.providers,
            sessions: state.sessions,
            dailyUsage: state.dailyUsage,
            costForecast: state.costForecast,
            hidePersonalInfo: hidePersonalInfo,
            projectNumbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo),
            destinationURL: url
        ) {
            NSWorkspace.shared.activateFileViewerSelecting([saved])
        }
        #endif
    }

    /// 1.68: a CSV goes where the user says, as the PDF does. Finder used to
    /// open the temporary folder instead, on a name that starts with a UUID.
    /// The file is written after the panel, so Cancel leaves nothing.
    private func saveCSV(named name: String, title: String, export: () -> URL?) {
        #if canImport(AppKit)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "\(name)-\(DayKey.string(from: Date(), in: .current)).csv"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        panel.title = title

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try ExportService.save(export(), to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            NSAlert(error: error).runModal()
        }
        #endif
    }

    private var refreshButton: some View {
        Button {
            state.requestManualRefresh()
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 10))
        }
        .accessibilityLabel(L10n.common.refresh)
        .buttonStyle(.plain)
        .disabled(state.isLoading)
    }

    // MARK: - Metrics Grid

    /// v1.44 W5 notice. Two buttons, both terminal: "Got it" dismisses and
    /// leaves the login item, "Undo" removes it and records that the user has
    /// made an explicit choice, so the automatic path never fires again.
    private var launchAtLoginNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "power")
                .foregroundStyle(PulseTheme.accent)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.launchAtLoginNotice.title)
                    .font(.system(size: 11, weight: .semibold))
                Text(L10n.launchAtLoginNotice.body)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L10n.launchAtLoginNotice.keep) {
                        state.showLaunchAtLoginNotice = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button(L10n.launchAtLoginNotice.undo) {
                        state.undoLaunchAtLogin()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(PulseTheme.accent.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func metricsGrid(_ dash: DashboardSummary) -> some View {
        // Top-aligned: Cost Today carries an extra status line, and a centred
        // row lifted its title and value 8-12 pt above its neighbours'.
        LazyVGrid(columns: [
            GridItem(.flexible(), spacing: 6, alignment: .top),
            GridItem(.flexible(), spacing: 6, alignment: .top),
            GridItem(.flexible(), spacing: 6, alignment: .top),
        ], spacing: 6) {
            MetricCard(
                title: L10n.dashboard.usageToday,
                value: CostFormatter.formatUsage(dash.total_usage_today),
                icon: "chart.bar.fill",
                color: PulseTheme.accent
            )
            // Same as iOS: the status line carries "estimated", so the title
            // does not. The status is a server token; this line is plain text, so
            // it gets the sentence-case words, not the badge's capsule text.
            MetricCard(
                title: L10n.dashboard.costToday,
                // v1.56: "≈" when this is the local scan's today total (see
                // `completeRefresh`) and part of it was priced at a borrowed
                // rate, so it matches the cost card's Today figure below.
                value: CostFormatter.format(
                    dash.total_estimated_cost_today,
                    approximate: providerState.costSummary.todayFigureIsApproximate(dash.total_estimated_cost_today)
                ),
                subtitle: L10n.cost.statusLabel(dash.cost_status),
                icon: "dollarsign.circle",
                color: .green
            )
            // Only on the local refresh route (local mode, or signed in with no
            // paired helper yet), which counts requests, and only when a
            // listed session has a count its row shows. The cloud route's
            // dashboard has no request count and always said 0 here.
            if OverviewFormatters.showsRequestsMetric(route: state.refreshRoute, sessions: state.sessions) {
                MetricCard(
                    title: L10n.dashboard.requests,
                    value: DisplayFormat.count(dash.total_requests_today),
                    icon: "arrow.up.arrow.down",
                    color: .purple
                )
            }
            // 1.60 (59-05): counted from the rows now (`DashboardCounts`): the
            // Sessions tab's Active rows, and the devices seen within the
            // grace. The dashboard's own figures were fixed at the refresh,
            // and the session one was raised to the list and never lowered.
            let counts = state.dashboardCounts()
            MetricCard(
                title: L10n.tab.sessions,
                value: DisplayFormat.count(counts.activeSessions),
                icon: "terminal",
                color: .cyan
            )
            MetricCard(
                title: L10n.dashboard.onlineDevices,
                value: DisplayFormat.count(counts.onlineDevices),
                icon: "desktopcomputer",
                color: .blue
            )
            MetricCard(
                title: L10n.dashboard.unresolvedAlerts,
                value: DisplayFormat.count(dash.unresolved_alerts),
                icon: "bell.badge",
                color: dash.unresolved_alerts > 0 ? .orange : .gray
            )
        }
    }

    // MARK: - Cost Section

    private var costSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(title: L10n.dashboard.costSummary, icon: "dollarsign.circle")
                Spacer()
                // v1.51 — three states, not two. `isPrecise` says where the
                // number came from; the old badge used it to make a claim about
                // how accurate the number is. A local scan that priced 20% of
                // its tokens is still a local scan, and this said "Exact"
                // directly above the line admitting it was 20%. 1.56 adds a
                // fourth, "Approximate", for a rate borrowed from another model.
                let fidelity = providerState.costSummary.fidelity
                let fidelityColor: Color = fidelity == .exact ? .green : .orange
                Text(L10n.cost.fidelityLabel(fidelity))
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(fidelityColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(fidelityColor.opacity(0.15))
                    .clipShape(Capsule())
            }

            // 1.63.4: the two amounts with their token counts beside them need
            // about 350 points in English once the amounts grow (a two-digit
            // day beside a four-digit month; about 430 in Spanish, which
            // writes "US$" after the number) and the card has 336 at most, so
            // SwiftUI broke the amount itself across two lines. The first
            // layout that fits: counts beside their amounts; each count on a
            // line of its own under its amount; and, for amounts too long even
            // for that, the 30-day figure under today's.
            ViewThatFits(in: .horizontal) {
                costFigures(stacksTokens: false)
                costFigures(stacksTokens: true)
                VStack(alignment: .leading, spacing: 6) {
                    todayCostFigure(stacksTokens: false)
                    thirtyDayCostFigure(stacksTokens: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Per-provider breakdown (use 30-day data for richer view when precise)
            let breakdownData = providerState.costSummary.isPrecise
                ? providerState.costSummary.thirtyDayByProvider
                : providerState.costSummary.todayByProvider
            if !breakdownData.isEmpty {
                ForEach(Array(breakdownData.sorted(by: { $0.cost > $1.cost }).prefix(5)), id: \.provider) { item in
                    HStack {
                        Circle()
                            .fill(PulseTheme.providerColor(item.provider))
                            .frame(width: 6, height: 6)
                        Text(item.provider)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        if let sub = providerState.costSummary.subscriptionByProvider.first(where: { $0.provider == item.provider }) {
                            Text(sub.plan)
                                .font(.system(size: 7, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 3)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        Spacer()
                        // Only the 30-day breakdown (a local scan) can know;
                        // `approximateProviders` is empty for a server figure.
                        Text(CostFormatter.format(
                            item.cost,
                            approximate: providerState.costSummary.providerFigureIsApproximate(item.provider)
                        ))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
            }

            // Subscriptions section
            if !providerState.costSummary.subscriptionByProvider.isEmpty {
                Divider().padding(.vertical, 2)

                HStack {
                    Image(systemName: "creditcard")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Text(L10n.dashboard.subscriptions)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(CostFormatter.format(providerState.costSummary.subscriptionTotal) + L10n.subscription.perMonth)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.orange)
                }

                ForEach(providerState.costSummary.subscriptionByProvider, id: \.provider) { item in
                    HStack {
                        Text("\(item.provider) \(item.plan)")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Text(CostFormatter.format(item.monthlyCost))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                }

                // Subscription Utilization (API equivalent cost vs subscription price)
                if !providerState.costSummary.utilization.isEmpty {
                    Divider().padding(.vertical, 2)

                    HStack {
                        Image(systemName: "chart.bar")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                        Text(L10n.dashboard.subscriptionUtilization)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    ForEach(providerState.costSummary.utilization, id: \.provider) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("\(item.provider) \(item.plan)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                // v1.56: the API-equivalent half is the same
                                // 30-day scan sum as the provider's row above,
                                // so it carries the same "≈".
                                Text(CostFormatter.format(
                                    item.apiEquivCost,
                                    approximate: providerState.costSummary.providerFigureIsApproximate(item.provider)
                                ) + " / " + CostFormatter.format(item.subscriptionCost))
                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            GeometryReader { geo in
                                let fraction = min(item.utilizationPercent / 100.0, 1.0)
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(Color.gray.opacity(0.2))
                                        .frame(height: 4)
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(utilizationColor(item.utilizationPercent))
                                        .frame(width: geo.size.width * CGFloat(fraction), height: 4)
                                }
                            }
                            .frame(height: 4)
                            HStack {
                                Text(L10n.dashboard.utilizedPercent(item.utilizationPercent))
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                if !item.valueMultiplier.isEmpty {
                                    Text(L10n.dashboard.valueMultiplier(item.valueMultiplier))
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(utilizationColor(item.utilizationPercent))
                                }
                                Spacer()
                            }
                        }
                    }
                }

                Divider().padding(.vertical, 2)

                // Codex review on PR #17 manual verify: "Total
                // Monthly" was confusing because it summed two
                // unrelated values (API-equivalent 30-day cost +
                // subscription monthly cost) under a label that
                // could be misread as "your real monthly bill".
                // Render the two halves explicitly + a help
                // tooltip so the composition is clear.
                VStack(spacing: 2) {
                    HStack {
                        Text(L10n.dashboard.apiEquivalent30d)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(CostFormatter.format(
                            providerState.costSummary.thirtyDayTotal,
                            approximate: providerState.costSummary.coverage.hasApproximatePrices
                        ))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.green)
                    }

                    // v1.51 — say how much of that number we could actually
                    // price. An unpriced model contributes $0 and leaves no
                    // trace, so the total above looks complete whether or not
                    // it is; `claude-opus-5` was missing from it for 25 days
                    // across 15.47 billion tokens and nothing said so.
                    //
                    // Renders ONLY when we scanned locally AND something was
                    // unpriced. A cloud-estimate figure reports nothing rather
                    // than "100%" — we cannot see its composition, and a
                    // confident wrong label is worse than silence.
                    //
                    // Not gated on tier: the app already says "NOT a real bill"
                    // right below, so admitting which part of it is unpriced is
                    // baseline honesty, not a paid feature.
                    if providerState.costSummary.coverage.shouldDisclose,
                       let percent = providerState.costSummary.coverage.pricedPercent {
                        let coverage = providerState.costSummary.coverage
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 8))
                                .foregroundStyle(.orange)
                            Text(L10n.cost.coverageSummary(percent, coverage.unpricedModels.count))
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                            Spacer()
                        }
                        .help(L10n.cost.coverageHelp(
                            CostCoverage.tooltipList(coverage.unpricedModels)
                        ))
                    }

                    // v1.56 — the same honesty for a borrowed rate. A model
                    // with no price entry is priced at a related model's rate;
                    // that keeps it out of "$0", and until now nothing said
                    // the rate was not its own. The figures above carry "≈";
                    // this line says why, and the help names the models.
                    if providerState.costSummary.coverage.hasApproximatePrices {
                        let coverage = providerState.costSummary.coverage
                        HStack(spacing: 4) {
                            Text(L10n.cost.approximateSummary(coverage.approximateModels.count))
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                            Spacer()
                        }
                        .help(L10n.cost.approximateHelp(
                            CostCoverage.tooltipList(coverage.approximateModels)
                        ))
                    }

                    HStack {
                        Text(L10n.dashboard.subscriptions)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(CostFormatter.format(providerState.costSummary.subscriptionTotal) + L10n.subscription.perMonth)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Text(L10n.dashboard.allInMonthlyEst)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("~" + CostFormatter.format(providerState.costSummary.grandTotal))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                    }
                    .help(L10n.dashboard.allInMonthlyHelp)
                }
            }

            // Model-level cost breakdown with bar chart
            if !providerState.costSummary.costByModel.isEmpty {
                DisclosureGroup {
                    let sorted = providerState.costSummary.costByModel.sorted { $0.cost > $1.cost }
                    let maxCost = sorted.first?.cost ?? 1
                    ForEach(sorted.prefix(10)) { item in
                        VStack(spacing: 2) {
                            HStack {
                                Text(item.model)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text(L10n.cost.tokensValue(TokenFormatter.format(item.totalTokens)))
                                    .font(.system(size: 8))
                                    .foregroundStyle(.tertiary)
                                Text(CostFormatter.format(
                                    item.cost,
                                    approximate: providerState.costSummary.coverage.approximateModels.contains(item.model)
                                ))
                                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.green)
                                    // "≈" makes a 5-digit figure 11 characters,
                                    // which can be more than 55 pt holds at
                                    // 9 pt; shrink it rather than wrap or cut it.
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .frame(width: 55, alignment: .trailing)
                            }
                            GeometryReader { geo in
                                Capsule()
                                    .fill(Color.green.opacity(0.3))
                                    .frame(width: maxCost > 0 ? geo.size.width * CGFloat(item.cost / maxCost) : 0, height: 3)
                            }
                            .frame(height: 3)
                        }
                    }
                } label: {
                    // v1.57: the rows are this Mac's alone. When a 30-day
                    // figure above is the account's (another device's usage
                    // is in it), they do not add up to it, so they say whose
                    // they are.
                    HStack(spacing: 4) {
                        Text(L10n.cost.byModel)
                        if providerState.costSummary.thirtyDayIncludesOtherDevices {
                            Text("· " + UsageDataScope.thisMac.label)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .glassCard(cornerRadius: 8, elevated: false)
    }

    /// Today's and the 30-day figure side by side, each count of I/O tokens
    /// beside its amount, or with `stacksTokens` under it.
    ///
    /// No trailing spacer: `ViewThatFits` compares ideal widths, and the
    /// stack's spacing before a spacer would count against this layout. The
    /// caller's frame takes the rest of the row.
    private func costFigures(stacksTokens: Bool) -> some View {
        HStack(alignment: .top, spacing: 16) {
            todayCostFigure(stacksTokens: stacksTokens)
            thirtyDayCostFigure(stacksTokens: stacksTokens)
        }
    }

    private func todayCostFigure(stacksTokens: Bool) -> some View {
        costFigure(
            label: L10n.dashboard.today,
            // v1.56: "≈" when part of today's figure was charged at
            // a rate borrowed from a neighbouring model.
            amount: CostFormatter.format(
                providerState.costSummary.todayTotal,
                approximate: providerState.costSummary.todayCoverage.hasApproximatePrices
            ),
            tokens: providerState.costSummary.todayTokens,
            stacksTokens: stacksTokens
        )
    }

    private func thirtyDayCostFigure(stacksTokens: Bool) -> some View {
        costFigure(
            label: providerState.costSummary.isPrecise ? L10n.cost.thirtyDayPrecise : L10n.dashboard.thirtyDayEst,
            amount: CostFormatter.format(
                providerState.costSummary.thirtyDayTotal,
                approximate: providerState.costSummary.coverage.hasApproximatePrices
            ),
            tokens: providerState.costSummary.thirtyDayTokens,
            stacksTokens: stacksTokens
        )
    }

    private func costFigure(label: String, amount: String, tokens: Int, stacksTokens: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            if stacksTokens {
                costAmount(amount)
                if tokens > 0 {
                    // The count on its own line reads without the "· " that
                    // joins it to the amount on one.
                    costTokens(L10n.cost.tokensValue(TokenFormatter.format(tokens)))
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    costAmount(amount)
                    if tokens > 0 {
                        costTokens(L10n.cost.tokensSuffix(TokenFormatter.format(tokens)))
                    }
                }
            }
        }
    }

    /// One line, always: if even the last layout is too wide (`ViewThatFits`
    /// uses it whether it fits or not), the amount shrinks rather than split
    /// its digits across two lines.
    private func costAmount(_ amount: String) -> some View {
        Text(amount)
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundStyle(.green)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    /// "I/O tokens" is input + output as each provider counts it: Claude's
    /// input leaves cache out, Codex's already holds cached input. The help
    /// says which. It used to compare this figure with another app's and say
    /// the costs matched; they did not.
    private func costTokens(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
            .help(L10n.cost.ioTokensHelp)
    }

    private func utilizationColor(_ percent: Double) -> Color {
        OverviewFormatters.utilizationColor(percent)
    }

    // MARK: - Provider Breakdown

    // MARK: - Cost Forecast

    private func forecastCard(_ forecast: CostForecast) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionHeader(title: L10n.forecast.title, icon: "chart.line.uptrend.xyaxis")
                Spacer()
                Text(L10n.forecast.estimate)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.15))
                    .clipShape(Capsule())
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.forecast.monthEnd)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(CostFormatter.format(forecast.predictedMonthTotal))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.blue)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.forecast.soFar)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(CostFormatter.format(forecast.actualToDate))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.green)
                }
                Spacer()
            }

            // Confidence range
            if forecast.isReliable {
                HStack(spacing: 4) {
                    Text(L10n.forecast.confidence)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text("\(CostFormatter.format(forecast.lowerBound)) – \(CostFormatter.format(forecast.upperBound))")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(L10n.forecast.insufficientData)
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
            }

            // Progress bar: days elapsed
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.blue.opacity(0.1))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.blue)
                        .frame(width: geo.size.width * CGFloat(forecast.currentDayOfMonth) / CGFloat(forecast.daysInMonth), height: 4)
                }
            }
            .frame(height: 4)

            Text(L10n.cost.dayProgress(forecast.currentDayOfMonth, forecast.daysInMonth))
                .font(.system(size: 8))
                .foregroundStyle(.quaternary)
        }
        .padding(10)
        .background(.background.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func providerBreakdown(_ dash: DashboardSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L10n.dashboard.providerUsage, icon: "cpu")

            // v1.10.7: shared ranking + cost-scaled bars (see iOS counterpart).
            let enabledProviders = OverviewFormatters.rankedProviderBreakdown(
                dash.provider_breakdown,
                enabledNames: providerState.enabledProviderNames)

            ForEach(enabledProviders) { provider in
                let fraction = OverviewFormatters.providerUsageBarFraction(
                    provider, in: enabledProviders)

                UsageBar(
                    label: provider.provider,
                    value: fraction,
                    color: PulseTheme.providerColor(provider.provider),
                    detail: OverviewFormatters.providerUsageDetail(provider)
                )

                if let kind = ProviderKind(
                    rawValue: provider.provider
                ) {
                    let configs = providerState.configs(for: kind)
                    if configs.count > 1 {
                        ProviderAccountQuotaSummaryView(
                            provider: kind,
                            configs: configs,
                            usages:
                                providerState.providerAccounts.filter {
                                    $0.provider == kind
                                },
                            outcome: state.collectorOutcomes[kind],
                            showProviderCostNote: true,
                            showsToggles: false,
                            onToggle: { _, _ in }
                        )
                    }
                }
            }

            if enabledProviders.isEmpty {
                Text(L10n.dashboard.noEnabledWithData)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .glassCard(cornerRadius: 8, elevated: false)
    }

    // MARK: - Top Projects

    /// v1.58 (P1-4): this Mac's top projects over the last 30 days, Codex and
    /// Claude together, from its session-log scan
    /// (`CostUsageScanResult.projects`), in input + output tokens as the Cost
    /// Summary above counts its 30 days (`ProjectUsageList.overview`). The
    /// card's first real data: `dashboard_summary` has no project column, so
    /// the account's `top_projects` stays empty and the iPhone and Watch still
    /// draw no card. Drawn only with a project to list, so a Mac that does not
    /// scan (the scan declined, or no folder access) shows none, as before;
    /// the empty card told everyone "No projects tracked yet". When the App
    /// Store build may read one provider's log folder and not the other's,
    /// the card says whose projects it cannot list.
    @ViewBuilder
    private var topProjects: some View {
        let list = ProjectUsageList.overview(
            state.costUsageScanResult?.projects ?? [],
            todayKey: DayKey.string(from: Date()),
            showsCost: state.showCost, hidePersonalInfo: hidePersonalInfo)
        if !list.isEmpty {
            TopProjectsCard(list: list, folderNote: ProjectUsageList.overviewFolderNote(
                unreadable: CostUsageScanner.logProvidersWithoutFolderAccess()))
        }
    }

    // MARK: - Activity Timeline

    /// Titled "Hourly activity": the usage card right above it is titled
    /// Activity, and the two read as the same card twice.
    private func activityTimeline(_ trend: [UsagePoint]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: L10n.dashboard.hourlyActivity, icon: "chart.bar.fill")
            ActivityTimelineChart(trend: trend, style: .macOS)
        }
        .padding(10)
        .glassCard(cornerRadius: 8, elevated: false)
    }

    // MARK: - Risk Signals

    @ViewBuilder
    private func riskSignals(_ dash: DashboardSummary) -> some View {
        if dash.showsRiskSignalsCard {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader(title: L10n.dashboard.riskSignals, icon: "exclamationmark.shield")
                RiskSignalsList(signals: dash.risk_signals, style: .macOS)
            }
            .padding(10)
            .background(Color.orange.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
