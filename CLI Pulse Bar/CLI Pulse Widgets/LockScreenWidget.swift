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
        let topProvider = entry.data.providers.first
        // The quota alert's rule: "93" for a window its alert calls 93%.
        let usedPercent = topProvider.map { QuotaPercent.usedAndLeft(usedFraction: $0.usagePercent).used }

        return ZStack {
            AccessoryWidgetBackground()

            if let topProvider, let usedPercent {
                Gauge(value: min(topProvider.usagePercent, 1.0)) {
                    Image(systemName: topProvider.iconName)
                        .font(.system(size: 10))
                } currentValueLabel: {
                    Text("\(usedPercent)")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                // No gauge: at 0 it states a share nobody measured.
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        // The gauge's only label is a provider icon, so VoiceOver read a bare
        // number: say whose it is and that it is the USED share. With no
        // provider it says "No data".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.a11y.percentUsedOrNoData(topProvider?.name, usedPercent ?? 0))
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
                    let usedPercent = QuotaPercent.usedAndLeft(usedFraction: p.usagePercent).used
                    HStack(spacing: 4) {
                        Text(p.name)
                            .font(.caption2)
                            .lineLimit(1)
                        Spacer()
                        Text("\(usedPercent)%")
                            .font(.caption2.weight(.bold).monospacedDigit())

                        Gauge(value: min(p.usagePercent, 1.0)) {
                            EmptyView()
                        }
                        .gaugeStyle(.accessoryLinear)
                        .frame(width: 40)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.a11y.percentUsed(p.name, usedPercent))
                }
            }
        }
    }

    // MARK: - Inline: Text summary

    @ViewBuilder
    private var inlineView: some View {
        if let topProvider = entry.data.providers.first {
            let percent = QuotaPercent.usedAndLeft(usedFraction: topProvider.usagePercent).used
            Text(verbatim: "\(topProvider.name) \(percent)% • \(L10n.watch.sessionsCount(entry.activeSessions))")
                // The terse line says neither that the share is used (the circular
                // and rectangular families do) nor what the count is; VoiceOver
                // gets the whole clauses instead.
                .accessibilityLabel(L10n.a11y.usageAndSessions(
                    topProvider.name, percentUsed: percent, activeSessions: entry.activeSessions))
        } else {
            Text(verbatim: "\(L10n.auth.title) • \(L10n.widget.noData)")
        }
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
