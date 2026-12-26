import SwiftUI
import CLIPulseCore

struct AlertsTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var alertState: AlertState
    @State private var filter: AlertFilter = .open
    /// v1.58 (P1-6): numbers the projects the rows name
    /// (`AppState.projectNameNumbers`) while "Hide personal information" is on.
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    enum AlertFilter: String, CaseIterable {
        case open = "Open"
        case resolved = "Resolved"
        case all = "All"

        var label: String {
            switch self {
            case .open: return L10n.alerts.open
            case .resolved: return L10n.alerts.resolved
            case .all: return L10n.alerts.all
            }
        }
    }

    private var filteredAlerts: [AlertRecord] {
        switch filter {
        case .open: return alertState.alerts.filter { !$0.is_resolved }
        case .resolved: return alertState.alerts.filter { $0.is_resolved }
        case .all: return alertState.alerts
        }
    }

    var body: some View {
        alertsContent
            // Notification authorization is asked for here, when a switch in
            // Settings › Notifications is turned on, and by "Allow
            // Notifications…" there and on Overview
            // (`MacNotificationPermission.ask`). Opening Alerts is foreground
            // and unambiguously *about* the thing the notification would
            // carry. See `AppState.alertsTabDidAppear()` for why it is no
            // longer attached to the Remote Control switch.
            .task { state.alertsTabDidAppear() }
    }

    private var alertsContent: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                // Header
                HStack {
                    Text(L10n.alerts.title)
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    alertSummary
                }

                // Filter + Resolve All
                HStack {
                    // Titled for VoiceOver only (`.labelsHidden()`).
                    Picker(L10n.alerts.filter, selection: $filter) {
                        ForEach(AlertFilter.allCases, id: \.self) { f in
                            Text(f.label)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()

                    if filter == .open && !filteredAlerts.isEmpty {
                        Button {
                            let toResolve = filteredAlerts.filter { !$0.is_resolved }
                            Task {
                                // v1.10.6: batched resolve (single terminal refresh).
                                await state.resolveAlerts(toResolve)
                            }
                        } label: {
                            Text(L10n.alerts.resolveAll)
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.1))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Alert List
                if filteredAlerts.isEmpty {
                    EmptyStateView(
                        icon: filter == .open ? "checkmark.shield" : "bell.slash",
                        title: filter == .open ? L10n.alerts.allClear : L10n.alerts.noAlerts,
                        subtitle: filter == .open ? L10n.alerts.noUnresolved : L10n.alerts.noMatching
                    )
                } else {
                    let numbers = state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo)
                    ForEach(filteredAlerts) { alert in
                        AlertRow(alert: alert, projectNumbers: numbers, deviceNumbers: state.deviceNameNumbers) {
                            await state.acknowledgeAlert(alert)
                        } onResolve: {
                            await state.resolveAlert(alert)
                        } onSnooze: { minutes in
                            await state.snoozeAlert(alert, minutes: minutes)
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private var alertSummary: some View {
        let open = alertState.alerts.filter { !$0.is_resolved }
        let critical = open.filter { $0.severity == "Critical" }.count
        let warning = open.filter { $0.severity == "Warning" }.count

        HStack(spacing: 6) {
            if critical > 0 {
                StatusBadge(text: L10n.alerts.criticalCountBadge(critical), color: .red)
            }
            if warning > 0 {
                StatusBadge(text: L10n.alerts.warningCountBadge(warning), color: .orange)
            }
        }
    }
}

// MARK: - Alert Row

struct AlertRow: View {
    let alert: AlertRecord
    /// v1.58 (P1-6): the numbers "Project N" gives this Mac's projects.
    let projectNumbers: ProjectNameNumbers
    /// 1.60 (C9): the account's devices, numbered for "Device N".
    let deviceNumbers: DeviceNameNumbers
    let onAcknowledge: () async -> Void
    let onResolve: () async -> Void
    let onSnooze: (Int) async -> Void

    @State private var showSnooze = false
    /// With it on, a session the alert names is its provider, its project is
    /// masked, and its session chip says "Session" (`PersonalInfoMask`).
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    var body: some View {
        // The stored title/message stay English (they are also the webhook
        // payload and neighbours of the suppression key); only this rendering
        // is translated. An unrecognized template returns the stored text.
        let shown = PersonalInfoMask.alertText(alert, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo)
        VStack(alignment: .leading, spacing: 6) {
            // Header. On the first line's baseline, so a title that wraps
            // (Spanish, often) keeps the dot and the time beside its first
            // line instead of centring them between the two. The dot has no
            // text, so its baseline is its bottom edge, which puts its centre
            // near the middle of the capitals.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SeverityDot(severity: alert.severity)
                Text(shown.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(2)
                Spacer()
                Text(RelativeTime.format(alert.created_at))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            // Message
            Text(shown.message)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(3)

            // Related entity chips
            HStack(spacing: 4) {
                if let provider = alert.related_provider {
                    chipView(icon: "cpu", text: provider)
                }
                if let project = PersonalInfoMask.alertProject(
                    alert, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo) {
                    chipView(icon: "folder", text: project)
                }
                if let session = PersonalInfoMask.alertSessionName(alert, hidePersonalInfo: hidePersonalInfo) {
                    chipView(icon: "terminal", text: session)
                }
                if let device = PersonalInfoMask.deviceName(
                    alert.related_device_name, numbers: deviceNumbers, hidePersonalInfo: hidePersonalInfo) {
                    chipView(icon: "desktopcomputer", text: device)
                }
            }

            // Actions
            if !alert.is_resolved {
                HStack(spacing: 6) {
                    if !alert.is_read {
                        Button(L10n.alerts.ack) {
                            Task { await onAcknowledge() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.1))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                    }

                    Button(L10n.alerts.resolve) {
                        Task { await onResolve() }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.1))
                    .foregroundStyle(.green)
                    .clipShape(Capsule())

                    Button(showSnooze ? L10n.common.cancel : L10n.alerts.snooze) {
                        showSnooze.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.1))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())

                    Spacer()
                }

                if showSnooze {
                    HStack(spacing: 6) {
                        ForEach([15, 30, 60, 120], id: \.self) { min in
                            Button(L10n.alerts.snoozeShort(min)) {
                                Task {
                                    await onSnooze(min)
                                    showSnooze = false
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.08))
                            .clipShape(Capsule())
                        }
                    }
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.green)
                    Text(L10n.alerts.resolved)
                        .font(.system(size: 9))
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(8)
        .background(severityBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(PulseTheme.severityColor(alert.severity).opacity(0.2), lineWidth: 1)
        )
    }

    private var severityBackground: Color {
        PulseTheme.severityColor(alert.severity).opacity(alert.is_resolved ? 0.02 : 0.05)
    }

    private func chipView(icon: String, text: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 7))
            Text(text)
                .lineLimit(1)
        }
        .font(.system(size: 8))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Color.gray.opacity(0.08))
        .clipShape(Capsule())
    }
}
