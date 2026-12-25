import SwiftUI
import StoreKit
import CLIPulseCore

struct ProvidersTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState
    @State private var showDisabled = false
    @State private var searchText = ""
    /// 1.67: `@State`, not `@StateObject`: a pointer move is not to redraw the page.
    @State private var cardDrag = ProviderCardDrag()

    private var sortedDetails: [ProviderDetail] {
        providerState.providerDetails.filter { showDisabled || $0.config.isEnabled }
    }

    /// `sortedDetails` narrowed by the search field (name match). Empty query =
    /// all, so search is purely additive over the show-disabled filter.
    private var filteredDetails: [ProviderDetail] {
        sortedDetails.filter {
            ProviderSearchFilter.matches(providerName: $0.provider.provider, query: searchText)
        }
    }

    /// 1.67: the cards that can be put in another order, top to bottom. None
    /// while the search hides some: the card above on screen would not be the
    /// one above in the list.
    private var movableKinds: [ProviderKind] {
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return isSearching || sortedDetails.count < 2 ? [] : sortedDetails.map(\.config.kind)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                // Header
                HStack {
                    Text(L10n.providers.title)
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    Button {
                        showDisabled.toggle()
                    } label: {
                        Text(showDisabled ? L10n.providers.hideDisabled : L10n.providers.showAll)
                            .font(.system(size: 9))
                            .foregroundStyle(PulseTheme.accent)
                    }
                    .buttonStyle(.plain)
                    Text(L10n.providers.trackedCount(providerState.enabledProviderCount))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                // Provider name search (CodexBar 0.32 parity) — filters the
                // visible cards as you type.
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    // The prompt carries its own colour. With the default one,
                    // a plain field on macOS 27 that is not being edited draws
                    // its placeholder as if twice over (a 50% gray lands at
                    // 75%, #3C3C3C), so it read as typed text; `prompt:`
                    // without a colour draws the same. Tertiary comes out gray
                    // whether or not the field is being edited. An overlay
                    // Text instead would sit on top of IME marked text.
                    TextField(
                        text: $searchText,
                        prompt: Text(L10n.providers.searchPlaceholder)
                            .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                    ) {
                        Text(L10n.providers.searchPlaceholder)
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.common.clearSearch)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))

                // 1.65 (A3): what still stands between this Mac and its first
                // numbers, with a button for each. Claude's login is left to the
                // Claude card while there is one (`ClaudeOutcomeRow`).
                MacSetupSection(surface: .providers)

                // Cost summary bar
                if state.showCost {
                    costSummaryBar
                }

                if sortedDetails.isEmpty && providerState.providers.isEmpty {
                    EmptyStateView(
                        icon: "cpu",
                        title: L10n.providers.noProviders,
                        // After "Not now" using a tool changes nothing here.
                        subtitle: state.showsLocalScanDeclined
                            ? L10n.localScanConsent.declinedBody : L10n.providers.emptyHint
                    )
                } else if sortedDetails.isEmpty {
                    EmptyStateView(
                        icon: "eye.slash",
                        title: L10n.providers.allHidden,
                        subtitle: L10n.providers.showAllHint
                    )
                } else if filteredDetails.isEmpty {
                    EmptyStateView(
                        icon: "magnifyingglass",
                        title: L10n.providers.noSearchMatch,
                        subtitle: ""
                    )
                } else {
                    let movableKinds = movableKinds
                    ForEach(filteredDetails) { detail in
                        let configs = providerState.configs(
                            for: detail.config.kind
                        )
                        EnhancedProviderCard(
                            detail: detail,
                            showCost: state.showCost,
                            accountConfigs: configs,
                            accountUsages:
                                providerState.providerAccounts.filter {
                                    $0.provider == detail.config.kind
                                },
                            onAccountToggle: {
                                accountID,
                                isEnabled in
                                state.setProviderAccountEnabled(
                                    accountID,
                                    isEnabled: isEnabled
                                )
                            },
                            movableKinds: movableKinds,
                            drag: cardDrag
                        )
                        .providerCardDragItem(detail.config.kind, drag: cardDrag)
                    }
                }
            }
            .padding(12)
            // 10: the stack's spacing.
            .providerCardDragList(cardDrag, spacing: 10) { kind, place in
                withAnimation(.easeInOut(duration: 0.2)) {
                    _ = state.moveProviderCard(kind, to: place)
                }
            }
        }
    }

    private var costSummaryBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.dashboard.today)
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
                Text(CostFormatter.format(
                    providerState.costSummary.todayTotal,
                    approximate: providerState.costSummary.todayCoverage.hasApproximatePrices
                ))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.green)
            }
            Divider().frame(height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.dashboard.thirtyDayEst)
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
                Text(CostFormatter.format(
                    providerState.costSummary.thirtyDayTotal,
                    approximate: providerState.costSummary.coverage.hasApproximatePrices
                ))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.green)
            }
            Spacer()
        }
        .padding(8)
        .background(PulseTheme.cardBackground.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct ProviderAccountQuotaSummaryView: View {
    let provider: ProviderKind
    let configs: [ProviderConfig]
    let usages: [ProviderAccountUsage]
    /// `AppState.collectorOutcomes` for `provider`.
    let outcome: CollectorOutcome?
    let showProviderCostNote: Bool
    let showsToggles: Bool
    let onToggle: (UUID, Bool) -> Void

    @EnvironmentObject private var providerState: ProviderState
    @State private var isExpanded = false
    /// Read here rather than through `AppState`, so the rows redraw the
    /// moment the switch changes (see `PersonalInfoMask`).
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    private var scopedUsages: [ProviderAccountUsage] {
        // 1.67: up to 1.66 a Codex account without the login got the other
        // one's limits, and the server may still have them.
        let accountIDs = Set(configs.map(\.accountID))
            .subtracting(providerState.codexAccountsWithoutTheLogin)
        return usages.filter {
            $0.provider == provider
                && accountIDs.contains($0.id)
        }
    }

    private var mostConstrained: ProviderAccountUsage? {
        ProviderState.mostConstrainedAccount(
            in: scopedUsages,
            enabledAccountIDs: Set(
                configs.filter(\.isEnabled).map(\.accountID)
            )
        )
    }

    var body: some View {
        DisclosureGroup(
            isExpanded: $isExpanded
        ) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(configs) { config in
                    accountQuotaRow(config)
                }

                if showProviderCostNote {
                    Label(
                        L10n.providers.providerLevelCost,
                        systemImage: "info.circle"
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(
                        horizontal: false,
                        vertical: true
                    )
                }
            }
            .padding(.top, 7)
            .padding(.leading, 6)
        } label: {
            HStack(spacing: 6) {
                Text(
                    L10n.providers.accountsCount(
                        configs.count
                    )
                )
                .font(.caption.weight(.semibold))

                if let mostConstrained,
                   let fraction =
                    ProviderState.remainingFraction(
                        for: mostConstrained
                    ) {
                    Text(L10n.providers.mostConstrained)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(
                        "\(accountDisplayLabel(for: mostConstrained.id)) · "
                        + L10n.providers.remainingPercent(
                            // The tier rows' rule, so this is the "42% left"
                            // they show for the same window, not 43.
                            QuotaPercent.usedAndLeft(
                                usedFraction: 1 - fraction
                            ).left
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func accountQuotaRow(
        _ config: ProviderConfig
    ) -> some View {
        let usage = scopedUsages.first {
            $0.id == config.accountID
        }
        let plan =
            usage?.planEvidence.displayValue.map(L10n.providers.planDisplay)
            ?? config.planOverride
            ?? L10n.providers.planUnconfirmed

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(accountDisplayLabel(for: config.accountID))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(plan)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if mostConstrained?.id == config.accountID {
                    Text(L10n.providers.mostConstrained)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.1))
                        .clipShape(Capsule())
                }

                if !config.isEnabled {
                    Text(L10n.providers.disabledBadge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if showsToggles {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { config.isEnabled },
                            set: { isEnabled in
                                onToggle(
                                    config.accountID,
                                    isEnabled
                                )
                            }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .accessibilityLabel(
                        L10n.providers.monitorAccount(
                            accountDisplayLabel(
                                for: config.accountID
                            )
                        )
                    )
                }
            }

            accountQuotaContent(usage, accountID: config.accountID)
        }
        .padding(7)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func accountQuotaContent(
        _ usage: ProviderAccountUsage?,
        accountID: UUID
    ) -> some View {
        let status = ProviderAccountRowStatus.line(
            provider,
            usage: usage,
            loginIsTaken: providerState.codexAccountsWithoutTheLogin.contains(accountID),
            outcome: outcome
        )
        if let status {
            Text(status.label)
                .font(.caption2)
                .foregroundStyle(status == .needsReconnect ? .orange : .secondary)
            if let hint = status.hint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if let usage {
            let validTiers = CodexCreditsBalance.displayedTiers(
                usage.tiers,
                provider: usage.provider.rawValue
            )
            if !validTiers.isEmpty {
                ForEach(
                    Array(validTiers.enumerated()),
                    id: \.offset
                ) { _, tier in
                    if let creditsLeft = CodexCreditsBalance.leftText(
                        for: tier,
                        provider: usage.provider.rawValue
                    ) {
                        BalanceRow(
                            label: L10n.quotaTier.localized(tier.name),
                            detail: creditsLeft
                        )
                    } else {
                        let fraction = remainingFraction(
                            remaining: tier.remaining,
                            quota: tier.quota
                        )
                        UsageBar(
                            label: L10n.quotaTier.localized(tier.name),
                            value: fraction,
                            color: quotaColor(fraction),
                            detail:
                                "\(tier.remaining) / \(tier.quota)"
                        )
                    }
                }
            } else if let quota = usage.quota,
                      quota > 0,
                      let remaining = usage.remaining {
                let fraction = remainingFraction(
                    remaining: remaining,
                    quota: quota
                )
                UsageBar(
                    label: L10n.providers.quota,
                    value: fraction,
                    color: quotaColor(fraction),
                    detail: "\(remaining) / \(quota)"
                )
            } else if status == nil {
                Text(L10n.providers.localizedStatusText(usage.statusText))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The labels are read inside the mask's call on purpose:
    /// `scripts/check_personal_info_mask.py` fails a label read anywhere else.
    private func accountDisplayLabel(
        for accountID: UUID
    ) -> String {
        PersonalInfoMask.accountName(
            // The usage's label when it has one, else the one in Settings.
            label: [
                scopedUsages.first { $0.id == accountID }?.accountLabel,
                configs.first { $0.accountID == accountID }?.accountLabel,
            ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty },
            index: configs.firstIndex { $0.accountID == accountID },
            accountCount: configs.count,
            hidePersonalInfo: hidePersonalInfo
        )
    }

    private func remainingFraction(
        remaining: Int,
        quota: Int
    ) -> Double {
        min(max(Double(remaining) / Double(quota), 0), 1)
    }

    private func quotaColor(
        _ remainingFraction: Double
    ) -> Color {
        if remainingFraction <= 0.1 {
            return .red
        }
        if remainingFraction <= 0.25 {
            return .orange
        }
        return PulseTheme.providerColor(provider.rawValue)
    }
}

// MARK: - Enhanced Provider Card

/// v1.57 P1-3: the Codex card's limit-reset-credits line, read on this Mac's
/// latest pass with the same credential as the quota
/// (`CodexResetCreditsCardState`). The only view that observes the reading,
/// so a new one redraws this line, not every provider card.
private struct CodexResetCreditsCardRow: View {
    /// The card's CLI Pulse accounts; the first with a reading is shown.
    let accountIDs: [UUID]

    @EnvironmentObject private var state: AppState
    @ObservedObject private var store = CodexResetCreditsStore.shared

    var body: some View {
        let rowState = CodexResetCreditsCardState.resolve(
            snapshot: store.snapshot(forAnyOf: accountIDs),
            latestOutcome: state.collectorOutcomes[.codex],
            isSandboxed: MASSandboxGate.isSandboxed,
            // Nothing is asked for after "Not now" (`MacSetupController`): the
            // link would do nothing.
            hasCodexFolderAccess: { CodexResetCreditsFolder.hasAccess || !state.setupInputs().mayReadThisMac },
            isDemoMode: state.isDemoMode,
            now: Date()
        )
        // Nothing at all when hidden, not even the spacing, so the card of an
        // account without credits (most of them) does not grow.
        if rowState != .hidden {
            // A little apart from the tier bars, so it does not read as a
            // third tier.
            CodexResetCreditsRow(state: rowState, onAllowCodexFolder: allowCodexFolder)
                .padding(.top, 2)
        }
    }

    /// 1.65: through the setup window, like every folder CLI Pulse asks for.
    private func allowCodexFolder() {
        MacSetupController.shared.chooseFolder(.directory(CodexResetCreditsFolder.directory), state.setupActions())
    }
}

/// What one collector outcome says: its label and one next step. Its own view
/// (1.65) so that several outcomes can be drawn in one picture; the card
/// decides whether to draw it.
struct CollectorOutcomeRow: View {
    let outcome: CollectorOutcome
    let providerName: String
    /// 1.65 (A3): "Connect Claude Code" under the text, where that is the next
    /// step (`ClaudeOutcomeRow`). nil: no button.
    var onConnectClaude: (() -> Void)?
    /// 1.67: when this Mac last read the limits, under the text, for an outcome
    /// that waits for the tool (`CodexLimitsReading`). nil: not known, no line.
    var lastRead: Date?

    var body: some View {
        let presentation = CollectorOutcomePresentation.of(outcome, providerName: providerName)
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: outcomeIcon(presentation.severity))
                .font(.system(size: 9))
                .foregroundStyle(outcomeTint(presentation.severity))
            VStack(alignment: .leading, spacing: 1) {
                Text(presentation.label)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(outcomeTint(presentation.severity))
                if let step = presentation.nextStep {
                    Text(step)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let lastRead {
                    Text(L10n.collectorStatus.lastRead(RelativeTime.format(lastRead, now: Date())))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                if let onConnectClaude {
                    Button(L10n.providerConfig.connectClaudeCode) { onConnectClaude() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(outcomeTint(presentation.severity).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func outcomeTint(_ severity: CollectorOutcomePresentation.Severity) -> Color {
        switch severity {
        case .normal: return .secondary
        case .attention: return .orange
        case .problem: return .red
        }
    }

    private func outcomeIcon(_ severity: CollectorOutcomePresentation.Severity) -> String {
        switch severity {
        case .normal: return "info.circle"
        case .attention: return "exclamationmark.triangle"
        case .problem: return "xmark.octagon"
        }
    }
}

/// 1.65 (A3): the Claude card's reason line. While macOS has to ask before
/// CLI Pulse can read Claude Code's login, it has the button of the "Finish
/// setup" card, under that card's own rule: not after "Not now", and not while
/// a switch in Settings › Privacy keeps the app away from the login. The
/// outcome itself says "approval needed" until the next pass. Its own view, so
/// that the other cards do not follow the switches and the running step.
private struct ClaudeOutcomeRow: View {
    let outcome: CollectorOutcome

    @EnvironmentObject private var state: AppState
    @ObservedObject private var setup = MacSetupController.shared
    @ObservedObject private var privacy = PrivacySettings.shared

    var body: some View {
        let inputs = state.setupInputs(privacy: privacy, settled: setup.settled)
        CollectorOutcomeRow(
            outcome: outcome,
            providerName: ProviderKind.claude.rawValue,
            onConnectClaude: MacSetupChecklist.claudeLoginDeclined(inputs) == nil ? nil : {
                setup.connectClaude(state.setupActions(privacy: privacy))
            })
    }
}

struct EnhancedProviderCard: View {
    let detail: ProviderDetail
    let showCost: Bool
    let accountConfigs: [ProviderConfig]
    let accountUsages: [ProviderAccountUsage]
    let onAccountToggle: (UUID, Bool) -> Void
    /// 1.67: the cards this one can be moved among. Empty, it has no handle and
    /// no Move items: during a search, and outside the Providers page.
    var movableKinds: [ProviderKind] = []
    var drag: ProviderCardDrag?

    @EnvironmentObject var state: AppState
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    private var provider: ProviderUsage { detail.provider }
    private var config: ProviderConfig { detail.config }

    /// The label under a single-account provider's name, masked by "Hide
    /// personal information". A provider with several accounts has none here
    /// (`computedProviderDetails` clears it); its rows below name them.
    private var accountLabel: String? {
        PersonalInfoMask.accountLabel(
            detail.accountEmail,
            index: accountConfigs.firstIndex {
                $0.accountID == config.accountID
            },
            hidePersonalInfo: hidePersonalInfo
        )
    }

    /// v1.9.4: for quota providers (Claude / Codex / Cursor / ...), the raw
    /// `today_usage` / `week_usage` int fields on `ProviderUsage` carry the
    /// utilization % (0-100), not tokens. Displaying that raw number next to
    /// the label "Today" is misleading — "37" looked like a token count.
    /// Prefer real token counts from the JSONL scan when available.
    /// 1.67: the same for a provider that only has a running process. Its 0 is
    /// no count (`ProviderUsage.countsItsOwnTokens`).
    private var isQuotaProvider: Bool { !provider.countsItsOwnTokens }

    /// v1.57: the chart measures what the usage panel was last set to.
    @AppStorage(UsageChartMetric.defaultsKey) private var chartMetricRaw = UsageChartMetric.tokens.rawValue
    /// The pointer is over the small chart, which opens the usage panel.
    @State private var isChartHovered = false
    /// v1.57: the sections hidden on each provider's card. Read once a
    /// redraw, in `body`.
    @AppStorage(ProviderCardVisibility.defaultsKey) private var hiddenSectionsRaw = ""

    /// v1.57: Today, This Week and 30 Days, and the chart, under one rule
    /// (`ProviderCardUsageBuilder`): this Mac's own count signed out; signed
    /// in, day by day the larger of it and the account's synced one, which
    /// is what the Providers tab's cost bar and the Overview add up as well.
    private var cardUsage: ProviderCardUsage {
        ProviderCardUsageBuilder.build(
            provider: provider.provider,
            usage: provider,
            scanEntries: state.costUsageScanResult?.entries ?? [],
            cloudRows: state.dailyUsage,
            readsCloud: state.isAuthenticated,
            usesProviderTokenCounts: !isQuotaProvider
        )
    }

    /// One of the usage row's three figures. `fixed` keeps it at its natural
    /// width (the layouts `usageSection` tries first); the last layout lets
    /// it shrink its headline instead of running past the card's edge.
    ///
    /// `stacksUnits` (v1.58) draws the headline's unit on a line of its own
    /// under the number ("289" over "メッセージ"), which narrows the column to
    /// its longest line: the layout that keeps the chart beside figures whose
    /// units are long (Claude's messages in Japanese or Spanish).
    @ViewBuilder
    private func usageColumn(
        header: String, cell: ProviderCardUsage.Cell, fixed: Bool = true, stacksUnits: Bool = false
    ) -> some View {
        let metric = metric(for: cell)
        VStack(alignment: .leading, spacing: 2) {
            Text(header)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            if stacksUnits, let value = metric.value,
               let unit = ProviderCardUsage.headlineUnit(metric.primary, value: value) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(value)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .lineLimit(1)
                    Text(unit)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // One element, as the one-line headline is: VoiceOver reads
                // "12.4K メッセージ", not the number and the unit apart.
                .accessibilityElement(children: .combine)
                .help(metric.breakdownTooltip)
            } else {
                Text(metric.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(fixed ? 1 : 0.7)
                    .help(metric.breakdownTooltip)
            }
            if let sub = metric.secondary {
                Text(sub)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(metric.breakdownTooltip)
            }
            if showCost {
                // v1.56: "≈" when part of the cost was charged at a rate
                // borrowed from a neighbouring model. v1.57: "—" when nothing
                // reports a cost for this provider, rather than a "$0.00"
                // that reads as "free"; a figure says on hover that it is an
                // estimate, as the cost bar's "Est." and the panel's do.
                Text(cell.cost.map { CostFormatter.format($0, approximate: cell.costIsApproximate) } ?? "—")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(cell.cost == nil ? Color.secondary : Color.green)
                    .lineLimit(1)
                    .help(cell.cost == nil ? "" : L10n.usageDashboard.costDisclaimer)
            }
        }
        .fixedSize(horizontal: fixed, vertical: false)
        // One VoiceOver stop a figure: "Today, 85.9K I/O, $1.03".
        .accessibilityElement(children: .combine)
    }

    /// v1.9.4 display model:
    /// - `primary`: the headline number + unit label shown big.
    /// - `secondary`: optional smaller line below (e.g. I/O token count for Claude).
    /// - `breakdownTooltip`: long-form hover help text.
    ///
    /// Claude leads with deduped assistant-message count because Claude Code's
    /// own UI does and raw tokens are drowned in cache_read noise.
    /// Codex leads with I/O tokens, counted as OpenAI counts them: Codex's
    /// `input` already includes cached input, so this figure includes cache
    /// for Codex and not for Claude. Each help text says which.
    private struct CardMetric {
        let primary: String           // e.g. "234 msgs" or "3.1M I/O"
        /// The number inside `primary` ("234", "3.1M"), drawn larger than
        /// the words around it, which is what lets three figures and the
        /// chart share one row. nil draws all of `primary` large ("—").
        var value: String? = nil
        let secondary: String?        // e.g. "320K I/O"
        let breakdownTooltip: String

        /// `primary`, the number in the headline size and the unit around
        /// it (in whichever order the language puts them) smaller.
        var headline: AttributedString {
            var text = AttributedString(primary)
            text.font = .system(size: 14, weight: .bold, design: .rounded)
            guard let value, let range = text.range(of: value), value != primary else { return text }
            text.font = .system(size: 10, weight: .semibold, design: .rounded)
            text.foregroundColor = .secondary
            text[range].font = .system(size: 14, weight: .bold, design: .rounded)
            text[range].foregroundColor = .primary
            return text
        }
    }

    private var isClaude: Bool { provider.provider == "Claude" }

    private func metric(for cell: ProviderCardUsage.Cell) -> CardMetric {
        let tokens = cell.ioTokens

        if isClaude {
            if let msgs = cell.messages {
                return CardMetric(
                    primary: L10n.providers.messagesShort(msgs),
                    value: CostFormatter.formatUsage(msgs),
                    // The panel's words for the unit ("I/O", Spanish "E/S").
                    secondary: tokens.map { ProviderCardUsage.tokenBasis.tokensText($0) },
                    breakdownTooltip: L10n.providers.claudeMetricHelp
                )
            }
            // Signed in on a Mac that does not scan, the account's tokens are
            // all there is: shown, rather than a dash beside a cost.
            if isQuotaProvider, tokens == nil {
                return CardMetric(primary: "—", secondary: nil,
                                  breakdownTooltip: L10n.providers.claudeNoScanHelp)
            }
        }

        // Codex and other quota providers: lead with I/O tokens. Only Codex
        // and Claude are scanned today; the general text covers anything else.
        if isQuotaProvider || isClaude {
            if let tokens {
                return CardMetric(
                    primary: ProviderCardUsage.tokenBasis.tokensText(tokens),
                    value: CostFormatter.formatUsage(tokens),
                    secondary: nil,
                    // What this provider's input holds, naming no other.
                    breakdownTooltip: ProviderUsageDays.ioTokensHelp(provider: provider.provider)
                )
            }
            return CardMetric(primary: "—", secondary: nil,
                              breakdownTooltip: L10n.providers.noScanHelp)
        }

        // Non-quota providers: the collector's own token count (today_usage /
        // week_usage), joined by the rule above.
        return CardMetric(
            primary: tokens.map(CostFormatter.formatUsage) ?? "—",
            secondary: nil,
            breakdownTooltip: L10n.providers.apiTokenCountHelp
        )
    }

    /// The scope of the usage row and its chart, top right of the row: the
    /// panel's name for it, and on hover what it means. Nothing for figures
    /// that come from no scope the panel shows (`ProviderCardUsage.hasScope`:
    /// an API key's own count), where "This Mac" or "All devices" would not
    /// be true; the figure's own hover says where it comes from.
    @ViewBuilder
    private func scopeLabel(_ usage: ProviderCardUsage) -> some View {
        if usage.hasScope {
            Text(usage.scope.label)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .help(ProviderCardUsage.scopeHelp(usage.scope))
        }
    }

    /// Opens this provider's last 30 days in the usage panel (#667's
    /// provider mode), in the scope the card names and counting tokens as the
    /// card does, so the panel's days and total are the figures clicked.
    private func openPanel(_ usage: ProviderCardUsage) {
        DashboardPanelController.shared.toggle(
            provider: provider.provider, state: state, scope: usage.scope, basis: ProviderCardUsage.tokenBasis)
    }

    /// The small chart. Clicking it opens this provider's last 30 days in
    /// the usage panel (#667's provider mode), in the scope the card names,
    /// as CodexBar's chart does: the card's one way into the panel while the
    /// chart is drawn (`ProviderCardUsage.panelEntry`).
    private func sparkline(_ usage: ProviderCardUsage, chart: ProviderCardUsage.Chart) -> some View {
        let help = ProviderCardUsage.chartHelp(chart)
        return Button {
            openPanel(usage)
        } label: {
            ProviderUsageSparkline(days: chart.bars, metric: chart.metric, accent: providerColor)
                .frame(height: 28)
                // A faint plate under the pointer says the bars can be
                // clicked; it takes no room, so no layout moves.
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(isChartHovered ? 0.07 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isChartHovered = $0 }
        .help(help + "\n" + L10n.providerPanel.open)
        // Every card has one: VoiceOver names whose it is, then reads the
        // chart.
        .accessibilityLabel(L10n.providerPanel.openFor(provider.provider))
        .accessibilityValue(help)
    }

    /// The usage row's three figures.
    private func usageCells(_ usage: ProviderCardUsage, fixed: Bool, stacksUnits: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            usageColumn(header: L10n.dashboard.today, cell: usage.today, fixed: fixed, stacksUnits: stacksUnits)
            usageColumn(header: L10n.providers.thisWeek, cell: usage.week, fixed: fixed, stacksUnits: stacksUnits)
            usageColumn(header: L10n.providerCard.thirtyDays, cell: usage.thirtyDays, fixed: fixed,
                        stacksUnits: stacksUnits)
        }
    }

    /// v1.57 P1-1: Today · This Week · 30 Days, each with tokens (Claude:
    /// messages first) and cost, and the 30-day chart beside them, which
    /// replace v1.30's two figures and the 90-point chart under the card.
    ///
    /// Four layouts, the first that fits: the chart beside the figures, so
    /// the row is no taller than the two figures it replaced; v1.58, the
    /// chart still beside them with each figure's unit under its number, one
    /// line taller, when long units leave the chart too little room (a month
    /// of Claude messages in Japanese or Spanish: "12.4K メッセージ"); the
    /// chart under them; and, when even the figures and the scope do not fit
    /// side by side, the scope on a line of its own, or beside the messages
    /// note when there is one, and the figures' headlines free to shrink
    /// rather than run past the card.
    @ViewBuilder
    private func usageSection(
        _ usage: ProviderCardUsage, chart: ProviderCardUsage.Chart, chartVisible: Bool, totalsVisible: Bool
    ) -> some View {
        // A provider nothing counts usage for (Gemini's quota alone) has no
        // row: three dashes and three more say nothing the quota bars do not.
        let showsTotals = totalsVisible && usage.hasAnyFigure
        // Claude's messages are this Mac's alone; beside tokens and cost from
        // every device the card has to say so.
        let notesMessages = isClaude && usage.messagesAreThisMacOnly
        if showsTotals, chartVisible {
            ViewThatFits(in: .horizontal) {
                usageChartBeside(usage, chart: chart, notesMessages: notesMessages)
                usageChartBeside(usage, chart: chart, notesMessages: notesMessages, stacksUnits: true)
                usageChartBelow(usage, chart: chart, notesMessages: notesMessages)
                usageNarrow(usage, chart: chart, notesMessages: notesMessages)
            }
        } else if showsTotals {
            ViewThatFits(in: .horizontal) {
                usageChartBeside(usage, chart: nil, notesMessages: notesMessages)
                usageNarrow(usage, chart: nil, notesMessages: notesMessages)
            }
        } else if chartVisible {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    // With the figures hidden, the caption says what the bars
                    // measure; the colour alone (green for cost) does not.
                    Text(L10n.providerCard.sectionDailyChart + " · " + chart.metric.label)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    scopeLabel(usage)
                }
                sparkline(usage, chart: chart)
            }
        }
    }

    /// Layout 1: the figures, and the scope over the chart beside them
    /// (`chart` nil: no chart, the scope alone). Layout 2 (v1.58) is the
    /// same with `stacksUnits`: each unit under its number.
    ///
    /// The chart asks for its minimum width, 72 points, as its ideal:
    /// `ViewThatFits` picks a layout by ideal size, so an ideal of 120 moved
    /// the chart under a month of Codex's I/O figures in Spanish, 32 points
    /// taller than 1.54's card. Laid out, it still takes up to 160 points
    /// where the figures leave the room.
    private func usageChartBeside(
        _ usage: ProviderCardUsage, chart: ProviderCardUsage.Chart?, notesMessages: Bool, stacksUnits: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 8) {
                usageCells(usage, fixed: true, stacksUnits: stacksUnits)
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 3) {
                    scopeLabel(usage)
                        .fixedSize()
                    if let chart {
                        sparkline(usage, chart: chart)
                            .frame(minWidth: 72, idealWidth: 72, maxWidth: 160)
                    }
                }
            }
            if notesMessages { messagesNote }
        }
    }

    /// Layout 3: the figures and the scope on a row, the chart under them.
    private func usageChartBelow(
        _ usage: ProviderCardUsage, chart: ProviderCardUsage.Chart, notesMessages: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 8) {
                usageCells(usage, fixed: true)
                Spacer(minLength: 0)
                scopeLabel(usage)
                    .fixedSize()
            }
            sparkline(usage, chart: chart)
            if notesMessages { messagesNote }
        }
    }

    /// Layout 4: the scope on a line of its own (beside the messages note
    /// when there is one), the figures free to shrink to the card's width.
    private func usageNarrow(
        _ usage: ProviderCardUsage, chart: ProviderCardUsage.Chart?, notesMessages: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !notesMessages, usage.hasScope {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    scopeLabel(usage)
                }
            }
            usageCells(usage, fixed: false)
            if let chart {
                sparkline(usage, chart: chart)
            }
            if notesMessages {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    messagesNote
                    scopeLabel(usage)
                        .fixedSize()
                }
            }
        }
    }

    /// "Messages are counted on this Mac only." Wraps to the card's width;
    /// its ideal width is none, so it never decides which layout fits.
    private var messagesNote: some View {
        Text(L10n.providerCard.messagesThisMac)
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    /// The plan-and-source row: the account (`showsAccount`), the plan
    /// badge and the source line while Plan and Source is shown, and the
    /// quota badge at its end while the card shows a quota.
    @ViewBuilder
    private func planAndSourceRow(
        showsPlanAndSource: Bool, showsAccount: Bool, sourceLine: String, showsBadge: Bool
    ) -> some View {
        HStack(spacing: 8) {
            if showsPlanAndSource {
                if showsAccount, let accountLabel {
                    accountLabelView(accountLabel)
                }
                if let plan = detail.planType {
                    StatusBadge(text: L10n.providers.planDisplay(plan), color: plan == "Paid" ? .green : .orange)
                }
                Text(sourceLine)
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if showsBadge {
                quotaBadge
            }
        }
    }

    private func accountLabelView(_ label: String) -> some View {
        Label(label, systemImage: "envelope")
            .font(.system(size: 8))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
    }

    /// v1.44 W3: collector outcome + one next step, or nothing at all.
    ///
    /// Deliberately silent for `.producedData`: a provider that is working
    /// should not spend a line of a dense card saying so. `.disabled` is
    /// silent too — the DISABLED badge in the header already covers it, and
    /// repeating it here would nag the user about their own deliberate choice.
    @ViewBuilder
    private var collectorOutcomeRow: some View {
        if let kind = ProviderKind(rawValue: provider.provider),
           let outcome = state.collectorOutcomes[kind],
           outcome != .producedData,
           outcome != .disabled,
           ProviderCardUsage.outcomeFits(outcome, tiers: provider.tiers) {
            if kind == .claude {
                ClaudeOutcomeRow(outcome: outcome)
            } else {
                CollectorOutcomeRow(
                    outcome: outcome,
                    providerName: provider.provider,
                    lastRead: outcome == .notReady(.loginExpired) ? CodexLimitsReading.lastRead() : nil)
            }
        }
    }

    var body: some View {
        // v1.57: the usage row, its chart and the hidden sections, worked out
        // once a redraw.
        let usage = cardUsage
        let visibility = ProviderCardVisibility(storedValue: hiddenSectionsRaw)
        let kind = config.kind
        let chartMetric = ProviderCardUsage.chartMetric(storedMetric: chartMetricRaw, showsCost: showCost)
        let chart = usage.chart(chartMetric)
        let chartVisible = visibility.isVisible(.dailyChart, for: kind) && chart.hasData
        // 1.66: hidden, it is not asked for either: nothing else shows it.
        let showsAntigravityHUD = config.isEnabled
            && ProviderCardSection.antigravityHUD.applies(to: kind)
            && visibility.isVisible(.antigravityHUD, for: kind)
        // The usage panel opens from the chart while the card draws it, else
        // from a button in the header: one way in at a time.
        let chartDrawn = config.isEnabled && chartVisible
        let panelEntry = ProviderCardUsage.panelEntry(
            chartDrawn: chartDrawn,
            // Asked only when the answer matters: a drawn chart has usage.
            panelHasHistory: !chartDrawn && UsagePanelModel.hasHistory(
                provider: provider.provider, scan: state.costUsageScanResult, cloud: state.dailyUsage))
        VStack(alignment: .leading, spacing: 8) {
            // Header row
            HStack(spacing: 8) {
                if let drag, !movableKinds.isEmpty {
                    ProviderCardDragHandle(kind: config.kind, drag: drag)
                }
                providerIcon
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(provider.provider)
                            .font(.system(size: 12, weight: .bold))
                        if !config.isEnabled {
                            Text(L10n.providers.disabledBadge)
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.gray.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                    HStack(spacing: 4) {
                        // Status indicator
                        Circle()
                            .fill(statusColor)
                            .frame(width: 5, height: 5)
                        Text(statusText)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                        if let src = detail.version {
                            Text("v\(src)")
                                .font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                        }
                        // Provider service-status (incident/maintenance) — renders
                        // nothing unless this provider's status page reports an issue.
                        if let kind = ProviderKind(rawValue: provider.provider) {
                            ServiceStatusBadge(provider: kind)
                        }
                    }
                }
                Spacer()

                // v1.57 (P1-2): this provider's last 30 days by day and
                // model, in the panel that slides out of the popover. Only
                // where there is usage to show, and only while the card draws
                // no chart (hidden, or nothing in it): the chart itself opens
                // the panel otherwise. Adds no height to the card.
                if panelEntry == .headerButton {
                    Button {
                        openPanel(usage)
                    } label: {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.providerPanel.open)
                    // Every card has one: VoiceOver names whose it is.
                    .accessibilityLabel(L10n.providerPanel.openFor(provider.provider))
                }

                if accountConfigs.count == 1,
                   let accountID = accountConfigs.first?.accountID {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { config.isEnabled },
                            set: { newValue in
                                onAccountToggle(
                                    accountID,
                                    newValue
                                )
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .animation(
                        .easeInOut(duration: 0.15),
                        value: config.isEnabled
                    )
                    .accessibilityLabel(
                        L10n.providers.monitorAccount(
                            PersonalInfoMask.accountLabel(
                                accountConfigs.first?.accountLabel,
                                index: 0,
                                hidePersonalInfo: hidePersonalInfo
                            )
                                ?? config.kind.rawValue
                        )
                    )
                }
                // More than one account: no count badge here. The accounts row
                // below (`ProviderAccountQuotaSummaryView`) is shown in exactly
                // that case and already opens with "2 accounts", so a badge said
                // it twice, one line apart.
            }

            // v1.44 W3: what actually happened to this provider's collector.
            //
            // Renders nothing when it produced data — a working provider needs
            // no explanation and the card is already dense. Everything else
            // gets a label and one concrete next step, because the previous
            // behaviour (render nothing, whatever happened) reads to the user
            // as "this tool isn't supported", which is usually false and is
            // the single most expensive wrong conclusion available here.
            collectorOutcomeRow

            // Provider status page — an expandable "Service Status" row listing
            // this provider's service components (● name · Operational) + an
            // "Open Status Page" link. Renders nothing for providers without a
            // known status page; fetches only when expanded.
            if let kind = ProviderKind(rawValue: provider.provider), visibility.isVisible(.serviceStatus, for: config.kind) {
                ProviderStatusComponentsView(provider: kind)
            }

            if accountConfigs.count > 1 {
                ProviderAccountQuotaSummaryView(
                    provider: config.kind,
                    configs: accountConfigs,
                    usages: accountUsages,
                    outcome: state.collectorOutcomes[config.kind],
                    showProviderCostNote: showCost,
                    showsToggles: true,
                    onToggle: onAccountToggle
                )
            }

            if config.isEnabled {
                // Source + Plan row. The quota badge at its end belongs to
                // the Quota section: it stays while Plan and Source is
                // hidden, and goes with the quota bars.
                let showsPlanAndSource = visibility.isVisible(.planAndSource, for: kind)
                let showsQuota = visibility.isVisible(.quota, for: kind)
                let showsResetCredits = visibility.showsResetCredits(
                    for: kind, hasQuotaTiers: !detail.tiers.isEmpty)
                if showsPlanAndSource || showsQuota {
                    // v1.58: on a card with a quota, the line names what it
                    // is the source of, the quota, and calls this Mac "This
                    // Mac", so it is not read against the usage figures'
                    // scope ("All devices") just below it. With no quota on
                    // the card (no quota source, a quota that did not load)
                    // the line is neutral and the quota badge goes, as it
                    // goes with the quota bars: "OK" beside "No quota
                    // source" said the opposite.
                    let cardShowsQuota = ProviderCardUsage.cardShowsQuota(
                        quotaVisible: showsQuota, tierCount: detail.tiers.count,
                        overallQuota: provider.quota, provider: provider.provider,
                        collectorOutcome: ProviderKind(rawValue: provider.provider)
                            .flatMap { state.collectorOutcomes[$0] })
                    let sourceLine = ProviderCardUsage.sourceLineText(
                        detail.sourceType, cardShowsQuota: cardShowsQuota)
                    // One row when it fits. Otherwise the account label on a
                    // line of its own, so a long one is not cut short to
                    // make room for the source line ("Fuente de la cuota:
                    // API" wrapped beside it in Spanish).
                    ViewThatFits(in: .horizontal) {
                        planAndSourceRow(
                            showsPlanAndSource: showsPlanAndSource, showsAccount: true,
                            sourceLine: sourceLine, showsBadge: cardShowsQuota)
                        VStack(alignment: .leading, spacing: 4) {
                            if showsPlanAndSource, let accountLabel {
                                accountLabelView(accountLabel)
                            }
                            planAndSourceRow(
                                showsPlanAndSource: showsPlanAndSource, showsAccount: false,
                                sourceLine: sourceLine, showsBadge: cardShowsQuota)
                        }
                    }
                }

                // Usage — v1.57 layout (P1-1):
                //   Today        This Week     30 Days       All devices
                //   234 msgs     1,840 msgs    7.1K msgs     ▁▃▅▂▇▆▃▁ (chart)
                //   320K I/O     2.4M I/O      9.1M I/O
                //   $7.40        $46.20        $201.10
                // Claude leads with messages; Codex and other quota providers
                // with I/O tokens. Hover a figure for what it includes.
                usageSection(
                    usage, chart: chart, chartVisible: chartVisible,
                    totalsVisible: visibility.isVisible(.usageTotals, for: kind))
                    // 1.59 (59-16): a cost on this card counts towards the
                    // App Store build's rating prompt (MacReviewPrompt).
                    .modifier(ReviewPromptOnCostShown(showsCost: MacReviewPromptPolicy.cardShowsCost(
                        usage, showsCost: showCost,
                        totalsVisible: visibility.isVisible(.usageTotals, for: kind),
                        isDemoMode: state.isDemoMode)))

                // Usage tiers
                if !showsQuota {
                    // Hidden from this card (Settings › Providers, or the
                    // card's menu): nothing drawn, nothing else changes.
                    // Codex's reset credits are a section of their own and
                    // stay unless they are hidden too.
                    if showsResetCredits {
                        resetCreditsRow
                    }
                } else if !detail.tiers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(detail.tiers) { tier in
                            if let creditsLeft = tier.creditsLeftText {
                                BalanceRow(
                                    label: L10n.quotaTier.localized(tier.name),
                                    detail: creditsLeft
                                )
                            } else {
                                UsageBar(
                                    label: L10n.quotaTier.localized(tier.name),
                                    value: 1.0 - tier.usagePercent,
                                    color: tierColor(tier),
                                    detail: tierDetail(tier),
                                    markers: paceMarkers(for: tier)
                                )
                            }
                        }
                        if showsResetCredits {
                            resetCreditsRow
                        }
                    }
                } else if let quota = provider.quota,
                          quota > 0,
                          // v1.9.3: never synthesise an overall bar for Claude
                          // here either — its three-tier model means an empty
                          // tier list signals "data unavailable", not "use the
                          // overall quota" (matches AppState.buildProviderDetails).
                          provider.provider != "Claude" {
                    // Filled to the share left, like the tier bars above and
                    // the "remaining" figure beside it.
                    UsageBar(
                        label: L10n.providers.quota,
                        value: 1.0 - provider.usagePercent,
                        color: usageColor,
                        detail: remainingText
                    )
                } else if ProviderCardUsage.warnsOfMissingQuota(
                    supportsQuota: provider.metadata?.supports_quota == true,
                    collectorOutcome: state.collectorOutcomes[config.kind]) {
                    // Quota provider with no captured data — surface honestly
                    // rather than rendering a misleading "100% left" bar. Use
                    // the collector-supplied `status_text` when it's more
                    // specific than the generic fallback (Claude provides
                    // "Signed in as X — Connect Claude Code in Settings" etc.,
                    // which is more actionable than "/usage in the CLI").
                    let detailText: String = {
                        // iter14: status_text is non-optional `String`,
                        // so `?? ""` was a redundant coalesce that Swift
                        // warns about. Keep the empty-string semantics
                        // (the downstream `s.isEmpty` check handles the
                        // collector-omitted case) by reading directly.
                        let s = provider.status_text
                        // Treat generic / stale placeholders as "no guidance";
                        // fall back to a provider-agnostic line. Avoid the old
                        // "/usage in the CLI" hint — that command was removed
                        // in Claude CLI v2.x.
                        // The three tests below read the RAW `s` on purpose —
                        // they are token comparisons, not display. Only the
                        // value that survives them is localized, and the other
                        // branch returns an already-localized line, so
                        // `Text(detailText)` must not be wrapped again.
                        if !s.isEmpty && s != "Operational" &&
                           !s.lowercased().contains("try `/usage`") {
                            return L10n.providers.localizedStatusText(s)
                        }
                        return L10n.providers.quotaDataUnavailable
                    }()
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange.opacity(0.7))
                        Text(detailText)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }

                // 1.67: Antigravity's limits are read when the user clicks here.
                if kind == .gemini {
                    AntigravityLimitsCardRow(
                        outcome: state.collectorOutcomes[.gemini],
                        tiers: provider.tiers,
                        configs: accountConfigs)
                }

                // 1.66: Antigravity HUD's current session, under the limits.
                if showsAntigravityHUD {
                    AntigravityHUDCardRow()
                }

                // Recent sessions
                if !provider.recent_sessions.isEmpty, visibility.isVisible(.recentSessions, for: kind) {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                        Text(provider.recent_sessions.prefix(3).joined(separator: ", "))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                // v1.23 G4: CodexBar-parity usage-pace forecast
                // ("12% in deficit · runs out in 3d"). Engine-gated to
                // Codex/Claude with a valid future reset anchor; nil ⇒
                // the row is simply absent. Safe in this vertically-
                // stacked card list (Gemini R1 CRITICAL applies only to
                // equal-height grids/HStacks — verified inapplicable).
                if visibility.isVisible(.pace, for: kind), let paceSummary = provider.paceSummary() {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.needle")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                        Text(paceSummary)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                // v1.30 F3's 90-point usage chart under the card is now the
                // small chart in the usage row above (v1.57 P1-1). The panel
                // that slides out of the popover is where a day is read.
            }
        }
        .padding(10)
        .background { if showsAntigravityHUD { AntigravityHUDFollower() } }
        .background(PulseTheme.cardBackground.opacity(config.isEnabled ? 0.5 : 0.2))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(providerColor.opacity(config.isEnabled ? 0.2 : 0.05), lineWidth: 1)
        )
        .opacity(config.isEnabled ? 1.0 : 0.6)
        // v1.57 P1-1b: right-click a card to choose what it shows. The same
        // choice is in Settings › Providers.
        .contextMenu {
            if !movableKinds.isEmpty {
                Section {
                    moveItem(L10n.providerCard.moveUp, to: .up(config.kind, in: movableKinds))
                    moveItem(L10n.providerCard.moveDown, to: .down(config.kind, in: movableKinds))
                    moveItem(
                        L10n.providerCard.moveToTop,
                        to: movableKinds.first == config.kind ? nil : .top)
                }
            }
            // The toggles at the menu's first level, under its name.
            Section(L10n.providerCard.sectionsMenu) {
                ProviderCardSectionsMenuItems(kind: config.kind)
            }
        }
        // v1.10 P3-3: VoiceOver summary when the card is focused.
        // `.contain` so nested UsageBars keep their own drill-in accessibility.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
    }

    /// 1.67: the way to move a card without dragging it. Off without a place.
    private func moveItem(_ title: String, to place: ProviderCardPlace?) -> some View {
        Button(title) {
            guard let place else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                _ = state.moveProviderCard(config.kind, to: place)
            }
        }
        .disabled(place == nil)
    }

    /// v1.57: Codex's limit reset credits (#666), a section of the card's
    /// own (`ProviderCardSection.resetCredits`), under the quota bars.
    private var resetCreditsRow: some View {
        CodexResetCreditsCardRow(
            accountIDs: accountConfigs.map(\.accountID) + [config.accountID]
        )
    }

    private var accessibilitySummary: String {
        var parts: [String] = [provider.provider]
        parts.append(config.isEnabled ? L10n.common.enabled : L10n.common.disabled)
        parts.append(L10n.providers.localizedStatusText(provider.status_text))
        if let quota = provider.quota, quota > 0 {
            let pct = QuotaPercent.usedAndLeft(usedFraction: provider.usagePercent).used
            parts.append(L10n.providers.percentUsed(pct))
        }
        return parts.joined(separator: ", ")
    }

    private var providerColor: Color {
        PulseTheme.providerColor(provider.provider)
    }

    private var statusColor: Color {
        switch detail.operationalStatus {
        case .operational: return .green
        case .degraded: return .orange
        case .down: return .red
        }
    }

    private var statusText: String {
        if !config.isEnabled { return L10n.status.disabled }
        switch detail.operationalStatus {
        case .operational: return L10n.status.operational
        case .degraded: return L10n.status.degraded
        case .down: return L10n.status.down
        }
    }

    private var providerIcon: some View {
        Image(systemName: config.kind.iconName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(providerColor)
            .frame(width: 28, height: 28)
            .background(providerColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var usageColor: Color {
        if provider.usagePercent > 0.9 { return .red }
        if provider.usagePercent > 0.7 { return .orange }
        return providerColor
    }

    /// v1.30 F2 — expected-pace marker + configured warning-threshold ticks for
    /// a tier bar. Tier bars render `value: 1 - usagePercent`
    /// (remaining-oriented), so every as-used fraction is placed via
    /// `onRemainingBar: true`.
    private func paceMarkers(for tier: UsageTier) -> [BarMarker] {
        var markers: [BarMarker] = []
        if let used = QuotaBarMarkers.expectedPaceFraction(tier: tier) {
            markers.append(BarMarker(position: QuotaBarMarkers.place(used, onRemainingBar: true), kind: .pace))
        }
        let thresholds = QuotaBarMarkers.warningFractions(
            thresholdsPercent: AlertThresholdsStore.load().asArray)
        markers += thresholds.map {
            BarMarker(position: QuotaBarMarkers.place($0, onRemainingBar: true), kind: .threshold)
        }
        return markers
    }

    private func tierColor(_ tier: UsageTier) -> Color {
        if tier.usagePercent > 0.9 { return .red }
        if tier.usagePercent > 0.7 { return .orange }
        return providerColor
    }

    private func tierDetail(_ tier: UsageTier) -> String? {
        guard let remaining = tier.remaining, let quota = tier.quota,
              let percent = QuotaPercent.usedAndLeft(quota: quota, remaining: remaining) else { return nil }
        // The quota alert's rule, so "8% left" here matches its "(8% remaining)".
        var result = L10n.watch.percentLeft(percent.left)
        if let reset = tier.resetTime,
           let resetText = RelativeTime.formatReset(reset) {
            result += " · " + L10n.providers.resetsIn(resetText)
        }
        return result
    }

    private var remainingText: String? {
        guard let remaining = provider.remaining else { return nil }
        return L10n.detail.remainingValue(CostFormatter.formatUsage(remaining))
    }

    private var quotaBadge: some View {
        Group {
            if provider.usagePercent > 0.9 {
                StatusBadge(text: L10n.quota.low, color: .red)
            } else if provider.usagePercent > 0.7 {
                StatusBadge(text: L10n.quota.moderate, color: .orange)
            } else {
                StatusBadge(text: L10n.quota.ok, color: .green)
            }
        }
    }
}

// MARK: - Card sections (v1.57 P1-1b)

/// The checkable list of a provider card's sections, and "Show All
/// Sections". The card's right-click menu and Settings › Providers both show
/// it, and both write the one stored choice (`ProviderCardVisibility`), so
/// the card redraws the moment either changes it.
struct ProviderCardSectionsMenuItems: View {
    let kind: ProviderKind
    @AppStorage(ProviderCardVisibility.defaultsKey) private var hiddenSectionsRaw = ""

    var body: some View {
        let visibility = ProviderCardVisibility(storedValue: hiddenSectionsRaw)
        ForEach(ProviderCardSection.sections(for: kind)) { section in
            Toggle(
                section.title,
                isOn: Binding(
                    get: { visibility.isVisible(section, for: kind) },
                    set: { isVisible in
                        var updated = ProviderCardVisibility(storedValue: hiddenSectionsRaw)
                        updated.setVisible(isVisible, section, for: kind)
                        hiddenSectionsRaw = updated.storedValue
                    }
                )
            )
        }
        Divider()
        Button(L10n.providerCard.showAllSections) {
            var updated = ProviderCardVisibility(storedValue: hiddenSectionsRaw)
            updated.restoreDefaults(for: kind)
            hiddenSectionsRaw = updated.storedValue
        }
        .disabled(!visibility.hasHiddenSections(for: kind))
    }
}

/// 1.59 (59-16): a provider card that shows a cost counts the day towards the
/// App Store build's rating prompt, and asks for the rating when
/// `MacReviewPrompt` says it is time (at least three days with a cost, never
/// in the first session, once a version, App Store build only).
///
/// It asks a moment after the card appears, so the prompt does not open over
/// the menu while it is still drawing; the system decides whether the prompt
/// is shown at all.
private struct ReviewPromptOnCostShown: ViewModifier {
    let showsCost: Bool
    @Environment(\.requestReview) private var requestReview

    func body(content: Content) -> some View {
        content
            .onAppear { costShown(showsCost) }
            .onChange(of: showsCost) { costShown($0) }
    }

    private func costShown(_ shows: Bool) {
        guard shows, MacReviewPrompt.shared.costShown(onDay: DayKey.string(from: Date())) else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            requestReview()
        }
    }
}
