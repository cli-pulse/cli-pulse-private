import WidgetKit
import SwiftUI
import CLIPulseCore

// MARK: - watchOS Complication Widget

/// WidgetKit complication for watchOS showing remaining quota % or unresolved alert count.
/// Uses the same WidgetStorage app group data as iOS widgets.
@available(watchOSApplicationExtension 10.0, *)
struct WatchComplicationWidget: Widget {
    let kind = "WatchComplicationWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CLIPulseTimelineProvider()) { entry in
            WatchComplicationView(entry: entry)
        }
        .configurationDisplayName("CLI Pulse")
        .description(L10n.widget.complicationDescription)
        #if os(watchOS)
        .supportedFamilies([
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryCorner,
            .accessoryInline,
        ])
        #endif
    }
}

// MARK: - Complication Views

@available(watchOSApplicationExtension 10.0, *)
struct WatchComplicationView: View {
    @Environment(\.widgetFamily) var family
    let entry: CLIPulseEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            circularView
        case .accessoryRectangular:
            rectangularView
        case .accessoryCorner:
            cornerView
        case .accessoryInline:
            inlineView
        default:
            circularView
        }
    }

    // MARK: - Circular: Gauge with quota %

    private var circularView: some View {
        // 1.65: the first provider with a quota (`WidgetData.gaugeProvider`). A
        // row without one read "100" left of a quota nobody measured.
        let gaugeProvider = entry.data.gaugeProvider

        return ZStack {
            AccessoryWidgetBackground()

            if entry.data.providers.isEmpty {
                // Unauthenticated / no data: lock icon
                Image(systemName: "lock.fill")
                    .font(.system(size: 16))
            } else if entry.data.unresolvedAlerts > 0 {
                // Show alert count, around the quota's share when there is one.
                // 1.65: without one the ring stood at a 0 nobody measured.
                if let gaugeProvider {
                    Gauge(value: min(gaugeProvider.usagePercent, 1.0)) {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 9))
                    } currentValueLabel: {
                        Text("\(entry.data.unresolvedAlerts)")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                    }
                    .gaugeStyle(.accessoryCircular)
                } else {
                    VStack(spacing: 0) {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 9))
                        Text("\(entry.data.unresolvedAlerts)")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                    }
                }
            } else if let gaugeProvider {
                // Show remaining %
                Gauge(value: max(0, 1.0 - gaugeProvider.usagePercent)) {
                    Image(systemName: gaugeProvider.iconName)
                        .font(.system(size: 9))
                } currentValueLabel: {
                    Text("\(WatchRingMath.remainingPercentInt(usagePercent: gaugeProvider.usagePercent))")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
                // P6: align the circular gauge tint to the provider's brand
                // colour so the complication matches the in-app Quota rings.
                .tint(PulseTheme.providerColor(gaugeProvider.name))
            } else {
                // No quota to count down.
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 16))
            }
        }
    }

    // MARK: - Rectangular: Provider + remaining + alerts

    private var rectangularView: some View {
        let providers = Array(entry.data.providers.prefix(2))

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 8))
                Text("CLI Pulse")
                    .font(.caption2.weight(.bold))
                Spacer()
                if entry.data.unresolvedAlerts > 0 {
                    Text("\(entry.data.unresolvedAlerts)")
                        .font(.caption2.weight(.bold))
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 8))
                }
            }

            if providers.isEmpty {
                Text(L10n.widget.signInToView)
                    .font(.caption2)
            } else {
                ForEach(providers) { p in
                    HStack(spacing: 4) {
                        Text(p.name)
                            .font(.caption2)
                            .lineLimit(1)
                        Spacer()
                        // 1.65: "% left" only of what was measured: the
                        // quota's; without one, a window the provider measured
                        // (its week, else its 5-hour window: Codebuff's week,
                        // Kimi's limit); else what it used.
                        if p.hasQuota {
                            remainingShare(used: p.usagePercent, window: nil)
                        } else if p.measuresWeek {
                            remainingShare(used: p.weeklyUsed, window: L10n.quotaTier.weekly)
                        } else if p.measuresSession {
                            remainingShare(used: p.sessionUsed, window: L10n.quotaTier.window5h)
                        } else {
                            Text(p.formattedUsage)
                                .font(.caption2.weight(.bold).monospacedDigit())
                        }
                    }
                }
            }
        }
    }

    /// A rectangular row's "% left" and its gauge. `window` names the window
    /// for VoiceOver when it is not the quota's ("5h Window, 80% remaining");
    /// the screen has no room to.
    private func remainingShare(used: Double, window: String?) -> some View {
        let remainingPercent = WatchRingMath.remainingPercentInt(usagePercent: used)
        return HStack(spacing: 4) {
            Text("\(remainingPercent)%")
                .font(.caption2.weight(.bold).monospacedDigit())

            Gauge(value: max(0, 1.0 - used)) {
                EmptyView()
            }
            .gaugeStyle(.accessoryLinear)
            .frame(width: 36)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.a11y.percentRemaining(window, remainingPercent))
    }

    // MARK: - Corner: Arc gauge with remaining %

    @ViewBuilder
    private var cornerView: some View {
        // 1.65: "% left" only of a quota; with none, what the first provider
        // used; with no provider at all (signed out, nothing measured yet), no
        // figure. Up to 1.64 that said "100%" left of a quota nobody had.
        if let gaugeProvider = entry.data.gaugeProvider {
            let remaining = max(0, 1.0 - gaugeProvider.usagePercent)

            Text("\(WatchRingMath.remainingPercentInt(remainingFraction: remaining))%")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .widgetLabel {
                    Gauge(value: remaining) {
                        Text(gaugeProvider.name)
                    }
                    .gaugeStyle(.accessoryLinear)
                }
        } else if let shownProvider = entry.data.shownProvider {
            Text(shownProvider.formattedUsage)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .widgetLabel {
                    Text(shownProvider.name)
                }
        } else {
            Image(systemName: "lock.fill")
                .font(.system(size: 14))
                .widgetLabel {
                    Text(L10n.widget.noData)
                }
        }
    }

    // MARK: - Inline: Text summary

    private var inlineView: some View {
        let alerts = entry.data.unresolvedAlerts
        if alerts > 0 {
            return Text(L10n.widget.alertsSummary(alerts))
        }
        // 1.65: "% left" only of a quota; with none, what the first provider
        // used; with no provider at all, "No data" (1.64: "Quota 100% left").
        if let gaugeProvider = entry.data.gaugeProvider {
            let remaining = WatchRingMath.remainingPercentInt(usagePercent: gaugeProvider.usagePercent)
            return Text(L10n.widget.percentLeft(gaugeProvider.name, remaining))
        }
        if let shownProvider = entry.data.shownProvider {
            return Text(verbatim: "\(shownProvider.name) \(shownProvider.formattedUsage)")
        }
        return Text(L10n.widget.noData)
    }
}
