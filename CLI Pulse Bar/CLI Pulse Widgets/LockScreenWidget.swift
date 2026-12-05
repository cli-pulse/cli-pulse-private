import WidgetKit
import SwiftUI
import CLIPulseCore

// MARK: - Lock Screen Widget (iOS 17+)

@available(iOSApplicationExtension 17.0, *)
struct UsageLockScreenWidget: Widget {
    let kind = "UsageLockScreenWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CLIPulseTimelineProvider()) { entry in
            LockScreenWidgetView(entry: entry)
        }
        .configurationDisplayName(L10n.widget.usageTitle)
        .description(L10n.widget.usageDescription)
        #if os(iOS)
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
        #endif
    }
}

// MARK: - Lock Screen Views

@available(iOSApplicationExtension 17.0, *)
struct LockScreenWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: CLIPulseEntry

    var body: some View {
        // v1.30 — lock-screen widgets are Pro-only (fail-open on nil).
        if entry.data.isPro == false {
            switch family {
            case .accessoryInline:
                lockedInline
            case .accessoryRectangular:
                lockedRectangular
            default:
                lockedCircular
            }
        } else {
            switch family {
            case .accessoryCircular:
                circularView
            case .accessoryRectangular:
                rectangularView
            case .accessoryInline:
                inlineView
            default:
                circularView
            }
        }
    }

    // MARK: - Locked (free tier)

    private var lockedCircular: some View {
        ZStack {
            AccessoryWidgetBackground()
            Image(systemName: "lock.fill")
                .font(.system(size: 15, weight: .semibold))
        }
    }

    private var lockedRectangular: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 10))
            Text(L10n.widget.proLockedTitle)
                .font(.caption2.weight(.bold))
            Spacer(minLength: 0)
        }
    }

    private var lockedInline: some View {
        Label(L10n.widget.proLockedTitle, systemImage: "lock.fill")
    }

    // MARK: - Circular: Usage gauge

    private var circularView: some View {
        // 1.65: the gauge is the share of a quota, so it is the first
        // provider's with one (`WidgetData.gaugeProvider`). A row read from this
        // Mac's logs has none, and its gauge said 0% used.
        let gaugeProvider = entry.data.gaugeProvider
        // The quota alert's rule: "93" for a window its alert calls 93%.
        let usedPercent = gaugeProvider.map { QuotaPercent.usedAndLeft(usedFraction: $0.usagePercent).used }
        let shownProvider = entry.data.shownProvider

        return ZStack {
            AccessoryWidgetBackground()

            if let gaugeProvider, let usedPercent {
                Gauge(value: min(gaugeProvider.usagePercent, 1.0)) {
                    Image(systemName: gaugeProvider.iconName)
                        .font(.system(size: 10))
                } currentValueLabel: {
                    Text("\(usedPercent)")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            } else if let shownProvider {
                // No quota, so no gauge: the provider and what it used.
                VStack(spacing: 0) {
                    Image(systemName: shownProvider.iconName)
                        .font(.system(size: 10))
                    Text(shownProvider.formattedUsage)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            } else {
                // No gauge: at 0 it states a share nobody measured.
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        // The gauge's only label is a provider icon, so VoiceOver read a bare
        // number: say whose it is and that it is the USED share. Without a
        // quota, whose usage it is; with no provider, "No data".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gaugeLabel(gaugeProvider, usedPercent: usedPercent, shown: shownProvider))
    }

    /// "Claude, 45% used" for the gauge; "Claude, Usage, 120K" for a provider
    /// drawn without one, as no share was measured; "No data" with no provider.
    private func gaugeLabel(_ gaugeProvider: WidgetProviderData?, usedPercent: Int?,
                            shown: WidgetProviderData?) -> String {
        if let gaugeProvider, let usedPercent {
            return L10n.a11y.percentUsed(gaugeProvider.name, usedPercent)
        }
        guard let shown else { return L10n.widget.noData }
        return L10n.a11y.clauses([shown.name, L10n.a11y.tokenUsage(shown.formattedUsage, showsUsed: false)])
    }

    // MARK: - Rectangular: Provider summary

    private var rectangularView: some View {
        let providers = Array(entry.data.providers.prefix(2))

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 8))
                Text(L10n.auth.title)
                    .font(.caption2.weight(.bold))
            }

            if providers.isEmpty {
                Text(L10n.widget.noData)
                    .font(.caption2)
            } else {
                ForEach(providers) { p in
                    // 1.65: a share and a gauge only of what was measured: the
                    // quota's; without one, a window the provider measured
                    // (its week, else its 5-hour window: Codebuff's week,
                    // Kimi's limit); else what it used. A row read from this
                    // Mac's logs said 0%.
                    if p.hasQuota {
                        shareRow(p, used: p.usagePercent, window: nil)
                    } else if p.measuresWeek {
                        shareRow(p, used: p.weeklyUsed, window: L10n.quotaTier.weekly)
                    } else if p.measuresSession {
                        shareRow(p, used: p.sessionUsed, window: L10n.quotaTier.window5h)
                    } else {
                        HStack(spacing: 4) {
                            Text(p.name)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer()
                            Text(p.formattedUsage)
                                .font(.caption2.weight(.bold).monospacedDigit())
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(L10n.a11y.clauses([
                            p.name, L10n.a11y.tokenUsage(p.formattedUsage, showsUsed: false),
                        ]))
                    }
                }
            }
        }
    }

    /// A rectangular row's USED share and its gauge. `window` names the
    /// window for VoiceOver when it is not the quota's ("Kimi, 5h Window, 20%
    /// used"); the screen has no room to.
    private func shareRow(_ p: WidgetProviderData, used: Double, window: String?) -> some View {
        // The quota alert's rule: "93" for a window its alert calls 93%.
        let usedPercent = QuotaPercent.usedAndLeft(usedFraction: used).used
        return HStack(spacing: 4) {
            Text(p.name)
                .font(.caption2)
                .lineLimit(1)
            Spacer()
            Text("\(usedPercent)%")
                .font(.caption2.weight(.bold).monospacedDigit())

            Gauge(value: min(used, 1.0)) {
                EmptyView()
            }
            .gaugeStyle(.accessoryLinear)
            .frame(width: 40)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.map { L10n.a11y.clauses([p.name, L10n.a11y.percentUsed($0, usedPercent)]) }
            ?? L10n.a11y.percentUsed(p.name, usedPercent))
    }

    // MARK: - Inline: Text summary

    @ViewBuilder
    private var inlineView: some View {
        if let shownProvider = entry.data.shownProvider {
            // 1.65: a share only of a quota (`WidgetData.shownProvider` takes the
            // first provider with one); with none, what the provider used.
            let percent: Int? = shownProvider.hasQuota ? QuotaPercent.usedAndLeft(usedFraction: shownProvider.usagePercent).used : nil
            let figure = percent.map { "\($0)%" } ?? shownProvider.formattedUsage
            Text(verbatim: "\(shownProvider.name) \(figure) • \(L10n.watch.sessionsCount(entry.activeSessions))")
                // The terse line says neither that the share is used (the circular
                // and rectangular families do) nor what the count is; VoiceOver
                // gets the whole clauses instead.
                .accessibilityLabel(inlineLabel(shownProvider, percentUsed: percent, activeSessions: entry.activeSessions))
        } else {
            Text(verbatim: "\(L10n.auth.title) • \(L10n.widget.noData)")
        }
    }

    /// "Claude, 45% used, 3 active sessions"; with no quota, "Claude, Usage,
    /// 120K, 3 active sessions", as no share was measured.
    private func inlineLabel(_ provider: WidgetProviderData, percentUsed: Int?, activeSessions: Int) -> String {
        guard let percentUsed else {
            return L10n.a11y.clauses([
                provider.name, L10n.a11y.tokenUsage(provider.formattedUsage, showsUsed: false),
                L10n.intents.activeSessions(activeSessions),
            ])
        }
        return L10n.a11y.usageAndSessions(provider.name, percentUsed: percentUsed, activeSessions: activeSessions)
    }
}

// MARK: - Preview

#if os(iOS)
@available(iOSApplicationExtension 17.0, *)
#Preview(as: .accessoryCircular) {
    UsageLockScreenWidget()
} timeline: {
    CLIPulseEntry(date: .now, data: .preview)
}

@available(iOSApplicationExtension 17.0, *)
#Preview(as: .accessoryRectangular) {
    UsageLockScreenWidget()
} timeline: {
    CLIPulseEntry(date: .now, data: .preview)
}
#endif
