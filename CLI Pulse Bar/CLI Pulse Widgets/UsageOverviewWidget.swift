import WidgetKit
import SwiftUI
import CLIPulseCore

// MARK: - Usage Overview Widget (Small + Medium + Large)

struct UsageOverviewWidget: Widget {
    let kind = "UsageOverviewWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CLIPulseTimelineProvider()) { entry in
            UsageOverviewWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName(L10n.widget.overviewTitle)
        .description(L10n.widget.overviewDescription)
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: - Widget View

struct UsageOverviewWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: CLIPulseEntry

    var body: some View {
        // v1.30 — home-screen widgets are Pro-only. Fail-open: only an
        // explicit `false` locks (nil legacy payload / paid user → content).
        if entry.data.isPro == false {
            WidgetProLockedView()
        } else {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            default:
                smallView
            }
        }
    }

    // MARK: - Small: Total usage ring

    private var smallView: some View {
        // 1.65: the ring is the share of a quota, so it is the first provider's
        // with one (`WidgetData.gaugeProvider`). A row read from this Mac's logs
        // has none, and its ring said 0% used.
        let gaugeProvider = entry.data.gaugeProvider
        // The quota alert's rule: "93" for a window its alert calls 93%.
        let usedPercent = gaugeProvider.map { QuotaPercent.usedAndLeft(usedFraction: $0.usagePercent).used }
        // Named under the ring. With no quota anywhere, the first provider,
        // with what it used.
        let shownProvider = entry.data.shownProvider

        return VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.gray.opacity(0.2), lineWidth: 6)
                    .frame(width: 60, height: 60)

                if let gaugeProvider, let usedPercent {
                    Circle()
                        .trim(from: 0, to: min(gaugeProvider.usagePercent, 1.0))
                        .stroke(
                            WidgetTheme.providerGradient(gaugeProvider.name),
                            style: StrokeStyle(lineWidth: 6, lineCap: .round)
                        )
                        .frame(width: 60, height: 60)
                        .rotationEffect(.degrees(-90))

                    // 1.68: "used" on screen too: the Mac's menu bar shows the
                    // same provider's share that is left.
                    VStack(spacing: 0) {
                        Text("\(usedPercent)%")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                        Text(L10n.widget.used)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(WidgetTheme.accent)
                }
            }
            // One element that says whose share this is and that it is
            // USED — the number and "used" are separate Texts, and the
            // medium widget's bars count the other way (what is left).
            // With no quota it names the provider and no share; with no
            // provider it says "No data".
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ringLabel(gaugeProvider, usedPercent: usedPercent, shown: shownProvider))

            Text(shownProvider?.name ?? L10n.widget.noData)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                // The ring's label already names the provider, or says "No
                // data"; reading this too would say it twice.
                .accessibilityHidden(true)

            if gaugeProvider != nil {
                Text(formatUsage(entry.data.totalUsageToday))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    // A bare "1.2M" on screen; say what it counts.
                    .accessibilityLabel(L10n.a11y.usageToday(formatUsage(entry.data.totalUsageToday)))
            } else if let shownProvider {
                // No share: what the provider named above used, rather than
                // the day's total under its name.
                Text(shownProvider.formattedUsage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.a11y.tokenUsage(shownProvider.formattedUsage, showsUsed: false))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The small ring's VoiceOver label: "Claude, 45% used". With no quota,
    /// only the provider named under it, as no share was measured; with no
    /// provider, "No data".
    private func ringLabel(_ gaugeProvider: WidgetProviderData?, usedPercent: Int?,
                           shown: WidgetProviderData?) -> String {
        if let gaugeProvider, let usedPercent {
            return L10n.a11y.percentUsed(gaugeProvider.name, usedPercent)
        }
        return shown?.name ?? L10n.widget.noData
    }

    // MARK: - Medium: 3 provider bars

    private var mediumView: some View {
        HStack(spacing: 12) {
            // Left: summary
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(WidgetTheme.accent)
                    Text(L10n.auth.title)
                        .font(.caption.weight(.bold))
                }

                // Bare "1.2M" and "$1.25" on screen; the large widget titles
                // them, this column has no room to, so only VoiceOver hears it.
                Text(formatUsage(entry.data.totalUsageToday))
                    .font(.title2.weight(.bold).monospacedDigit())
                    .accessibilityLabel(L10n.a11y.usageToday(formatUsage(entry.data.totalUsageToday)))

                Text(formatCost(entry.data.totalCostToday))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.green)
                    .accessibilityLabel(L10n.a11y.costToday(formatCost(entry.data.totalCostToday)))

                Spacer()

                HStack(spacing: 8) {
                    WidgetMiniStat(icon: "terminal", value: "\(entry.activeSessions)",
                                   accessibilityText: L10n.intents.activeSessions(entry.activeSessions),
                                   color: .blue)
                    if entry.data.unresolvedAlerts > 0 {
                        WidgetMiniStat(icon: "bell.badge", value: "\(entry.data.unresolvedAlerts)",
                                       accessibilityText: L10n.intents.openAlerts(entry.data.unresolvedAlerts),
                                       color: .red)
                    }
                    Spacer()
                    if #available(iOS 17.0, *) {
                        Button(intent: RefreshWidgetIntent()) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .tint(WidgetTheme.accent)
                        .accessibilityLabel(L10n.common.refresh)
                    }
                }
            }

            Divider()

            // Right: provider bars
            VStack(alignment: .leading, spacing: 6) {
                // Top 3 providers with dual countdown bars. Tightened spacing
                // + a Dynamic Type cap keep all three inside the ~130pt medium
                // column without clipping (the large widget shows up to 5).
                ForEach(Array(entry.data.providers.prefix(3))) { provider in
                    ProviderCountdownBars(provider: provider, compact: true)
                }

                if entry.data.providers.isEmpty {
                    Text(L10n.widget.noProviderData)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Large: Full dashboard

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(WidgetTheme.accent)
                    Text(L10n.auth.title)
                        .font(.caption.weight(.bold))
                }
                Spacer()
                Text(entry.date, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if #available(iOS 17.0, *) {
                    Button(intent: RefreshWidgetIntent()) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .tint(WidgetTheme.accent)
                    .accessibilityLabel(L10n.common.refresh)
                }
            }

            // Stats row
            HStack(spacing: 0) {
                WidgetMetricBox(title: L10n.widget.usageTitle, value: formatUsage(entry.data.totalUsageToday))
                WidgetMetricBox(title: L10n.dashboard.costToday, value: formatCost(entry.data.totalCostToday), color: .green)
                WidgetMetricBox(title: L10n.tab.sessions, value: "\(entry.activeSessions)")
                WidgetMetricBox(title: L10n.tab.alerts, value: "\(entry.data.unresolvedAlerts)", color: entry.data.unresolvedAlerts > 0 ? .red : .primary)
            }

            Divider()

            // Provider list
            Text(L10n.tab.providers)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(Array(entry.data.providers.prefix(5))) { provider in
                ProviderCountdownBars(provider: provider, compact: false)
            }

            if entry.data.providers.isEmpty {
                Text(L10n.widget.noProviderData)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatUsage(_ usage: Int) -> String {
        TokenFormatter.format(usage)
    }

    /// In the display currency the payload carried, like
    /// `WidgetProviderData.formattedCost`.
    private func formatCost(_ cost: Double) -> String {
        CostFormatter.format(cost)
    }
}

// MARK: - Subviews

struct WidgetMiniStat: View {
    let icon: String
    let value: String
    /// What the number counts, in words ("3 active sessions"). Only the icon
    /// says so on screen, and VoiceOver reads a bare "3".
    let accessibilityText: String
    let color: Color

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(color)
            Text(value)
                .font(.caption2.weight(.bold).monospacedDigit())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }
}

/// Per-provider countdown bars: two depleting bars (5h/session + weekly),
/// each filled with REMAINING headroom and labelled with the remaining %.
/// Matches the watch + macOS Quota redesign (count down, red/amber as the
/// budget nears exhaustion). `compact` = the medium widget's tight column;
/// non-compact = the roomier large widget (adds today's cost). Only measured
/// windows get a bar (`WidgetProviderData.hasShare`); a provider with none
/// gets its usage instead.
struct ProviderCountdownBars: View {
    let provider: WidgetProviderData
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 5) {
            HStack(spacing: 4) {
                Image(systemName: provider.iconName)
                    .font(.system(size: compact ? 9 : 11))
                    .foregroundStyle(WidgetTheme.providerColor(provider.name))
                Text(provider.name)
                    .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if !compact {
                    Text(provider.formattedCost)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(provider.hasNoCost == true ? Color.secondary : Color.green)
                }
            }
            // One element: the provider icon was read by its symbol name, and
            // the large widget's "$1.25" did not say it is today's cost. No cost
            // (its "—") is left out.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(compact || provider.hasNoCost == true
                ? provider.name
                : L10n.a11y.clauses([provider.name, L10n.a11y.costToday(provider.formattedCost)]))
            // The row labels are abbreviations ("5h", "Wk") sized for an 18pt
            // column; VoiceOver gets the full window names instead.
            // 1.65: a bar for each window that was measured, and no other. A
            // provider without a headline quota can still have a window of its
            // own (Kimi's 5-hour limit, Codebuff's week): that bar only, as the
            // other would draw the headline's 0. One with no window at all (a
            // row read from this Mac's logs, a local model) gets its usage.
            if provider.hasShare {
                if provider.measuresSession {
                    countdownRow(L10n.widget.window5h, spokenName: L10n.quotaTier.window5h, used: provider.sessionUsed)
                }
                if provider.measuresWeek {
                    countdownRow(L10n.widget.windowWeekly, spokenName: L10n.quotaTier.weekly, used: provider.weeklyUsed)
                }
            } else {
                usageRow
            }
        }
    }

    /// In place of the bars for a provider with no measured window: what it
    /// used, in the bars' type sizes.
    private var usageRow: some View {
        HStack(spacing: 4) {
            Text(L10n.widget.usageTitle)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(provider.formattedUsage)
                .font(.system(size: compact ? 9 : 10, weight: .bold).monospacedDigit())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.a11y.tokenUsage(provider.formattedUsage, showsUsed: false))
    }

    private func countdownRow(_ label: String, spokenName: String, used: Double) -> some View {
        let remaining = max(0, min(1, 1 - used))
        // Left is what the alert's rounded used leaves, not rounded on its own:
        // 57.5% used is "42%", as the app's tier row says, not "43%".
        let remainingPercent = QuotaPercent.usedAndLeft(usedFraction: used).left
        return HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.gray.opacity(0.2))
                    Capsule()
                        .fill(WidgetTheme.countdownColor(
                            used: used,
                            base: WidgetTheme.providerColor(provider.name)))
                        .frame(width: max(2, geo.size.width * remaining))
                }
            }
            .frame(height: compact ? 4 : 5)
            Text("\(remainingPercent)%")
                .font(.system(size: compact ? 9 : 10, weight: .bold).monospacedDigit())
                .frame(width: 30, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.a11y.percentRemaining(spokenName, remainingPercent))
    }
}

struct WidgetMetricBox: View {
    let title: String
    let value: String
    var color: Color = .primary

    var body: some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Preview

#Preview(as: .systemSmall) {
    UsageOverviewWidget()
} timeline: {
    CLIPulseEntry(date: .now, data: .preview)
}

#Preview(as: .systemMedium) {
    UsageOverviewWidget()
} timeline: {
    CLIPulseEntry(date: .now, data: .preview)
}

#Preview(as: .systemLarge) {
    UsageOverviewWidget()
} timeline: {
    CLIPulseEntry(date: .now, data: .preview)
}
