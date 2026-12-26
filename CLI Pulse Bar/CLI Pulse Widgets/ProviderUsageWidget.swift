import WidgetKit
import SwiftUI
import CLIPulseCore

// MARK: - Single Provider Widget (Small circular gauge)

struct ProviderUsageWidget: Widget {
    let kind = "ProviderUsageWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SingleProviderTimelineProvider()) { entry in
            ProviderUsageWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName(L10n.widget.usageTitle)
        .description(L10n.widget.providerUsageDescription)
        .supportedFamilies([.systemSmall])
    }
}

// MARK: - View

struct ProviderUsageWidgetView: View {
    let entry: SingleProviderEntry

    var body: some View {
        // v1.30 — home-screen widgets are Pro-only (fail-open on nil).
        if entry.isPro == false {
            WidgetProLockedView()
        } else if let provider = entry.provider {
            content(provider)
        } else {
            WidgetNoDataView()
        }
    }

    private func content(_ provider: WidgetProviderData) -> some View {
        VStack(spacing: 8) {
            ZStack {
                // Background ring
                Circle()
                    .stroke(Color.gray.opacity(0.15), lineWidth: 8)
                    .frame(width: 72, height: 72)

                // 1.65: a ring and a share only with a quota. A provider without
                // one (a row read from this Mac's logs, a local model) drew 0%.
                // The timeline picks the first provider with a quota
                // (`WidgetData.shownProvider`), so this is when none has one.
                if provider.hasQuota {
                    // The quota alert's rule: "93" for a window its alert calls 93%.
                    let usedPercent = QuotaPercent.usedAndLeft(usedFraction: provider.usagePercent).used

                    // Usage ring
                    Circle()
                        .trim(from: 0, to: min(provider.usagePercent, 1.0))
                        .stroke(
                            WidgetTheme.providerGradient(provider.name),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round)
                        )
                        .frame(width: 72, height: 72)
                        .rotationEffect(.degrees(-90))

                    // Warning ring overlay
                    if provider.usagePercent > 0.9 {
                        Circle()
                            .trim(from: 0, to: min(provider.usagePercent, 1.0))
                            .stroke(
                                Color.red.opacity(0.6),
                                style: StrokeStyle(lineWidth: 8, lineCap: .round)
                            )
                            .frame(width: 72, height: 72)
                            .rotationEffect(.degrees(-90))
                    }

                    // Center content
                    VStack(spacing: 0) {
                        Image(systemName: provider.iconName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WidgetTheme.providerColor(provider.name))
                        Text("\(usedPercent)%")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                        Text(L10n.widget.used)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    // One element that says whose share this is and that it is
                    // USED. The "used" under the name belongs to the token count.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.a11y.percentUsed(provider.name, usedPercent))
                } else {
                    Image(systemName: provider.iconName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(WidgetTheme.providerColor(provider.name))
                        // The name below is hidden from VoiceOver; this names it.
                        .accessibilityLabel(provider.name)
                }
            }

            Text(provider.name)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                // The ring's label already names the provider.
                .accessibilityHidden(true)

            HStack(spacing: 4) {
                Text(provider.formattedUsage)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                if provider.hasQuota {
                    Text(L10n.widget.used)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            // "120K" is a bare abbreviation, and "used" follows it only with a
            // quota: one element that names the count either way.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.a11y.tokenUsage(provider.formattedUsage,
                                                     showsUsed: provider.hasQuota))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Preview

#Preview(as: .systemSmall) {
    ProviderUsageWidget()
} timeline: {
    SingleProviderEntry(date: .now, provider: WidgetData.preview.providers[0])
    SingleProviderEntry(date: .now, provider: nil)
}
