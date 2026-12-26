import SwiftUI
import CLIPulseCore

/// v1.10 P2-2 slice 5: extracted from SettingsTab.swift (pre-extraction
/// `generalSection` + `alertThresholdRow` + `filterChip` + `toggleFilterItem`
/// + `alertThresholds` state). Contains Connection/Notifications/CostTracking/
/// Integrations sub-sections plus the webhook event filter.
struct GeneralSection: View {
    @EnvironmentObject var state: AppState
    @State private var webhookFilterExpanded = false
    #if CLIPULSE_QA_RENDER
    @Environment(\.qaRenderViewState) private var qaRenderViewState
    #endif

    /// The fixed refresh intervals the picker offers, in minutes.
    static let refreshMinutes = [1, 2, 5, 10, 30]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L10n.settings.connection, icon: "server.rack")

            HStack {
                Text(L10n.settings.server)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                // Not monospaced: the name is translated ("Supabase (도쿄)",
                // "Supabase（东京）"), and in SF Mono the CJK falls back to another
                // font while the brackets stay fixed-width and look misplaced.
                Text(L10n.settings.serverName)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Text(L10n.settings.status)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Circle()
                    .fill(state.serverOnline ? .green : .red)
                    .frame(width: 6, height: 6)
                Text(state.serverOnline ? L10n.settings.connected : L10n.settings.disconnected)
                    .font(.system(size: 10))
                    .foregroundStyle(state.serverOnline ? .green : .red)
            }

            // 1.60: when this Mac's last upload reached the account, and
            // whether the last attempt since then failed. Signed in only:
            // local mode and Demo upload nothing.
            if state.isAuthenticated && !state.isDemoMode {
                LastCloudUploadRow(store: CloudUploadStatusStore.shared)
            }

            // 1.63.3: a menu, laid out like Currency below. The six-segment
            // picker this replaces measured 324-335 pt wide (en, es, zh) at
            // the small control size, against about 356 pt inside the
            // popover's insets, and ran past the right edge of the real
            // menu-bar window on 1.63.2. Its label had to sit above it.
            HStack {
                Text(L10n.settings.refreshCadence)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                // Titled for VoiceOver; `.labelsHidden()` hides the title from
                // sight only, since the Text beside it already shows it.
                Picker(L10n.settings.refreshCadence, selection: Binding(
                    get: { state.refreshInterval },
                    set: { state.updateRefreshInterval($0) }
                )) {
                    Text(L10n.settings.refreshAdaptive).tag(0)   // v1.40 PR-8: 2–30 min by usage
                    // Minutes in the reader's own abbreviation: a bare "1m"
                    // reads as a metre in Chinese and Japanese.
                    ForEach(Self.refreshMinutes, id: \.self) { minutes in
                        Text(L10n.settings.refreshMinutesShort(minutes)).tag(minutes * 60)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 120)
            }

            // v1.40 PR-7: display currency (costs convert at display time; storage stays USD).
            HStack {
                Text(L10n.settings.currency)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(L10n.settings.currency, selection: Binding(
                    get: { state.displayCurrency },
                    set: { state.setDisplayCurrency($0) }
                )) {
                    ForEach(DisplayCurrency.allCases, id: \.self) { currency in
                        Text(currency.rawValue).tag(currency)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 120)
            }

            Divider()

            NotificationSettingsRows()

            Divider()

            SectionHeader(title: L10n.settings.costTracking, icon: "dollarsign.circle")

            Toggle(isOn: $state.showCost) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.showCostSummary)
                        .font(.system(size: 11))
                    Text(L10n.settings.showCostSummaryHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: $state.checkProviderStatus) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.checkProviderStatus)
                        .font(.system(size: 11))
                    Text(L10n.settings.autoPollStatus)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider()

            SectionHeader(title: L10n.integrations.title, icon: "link")

            Toggle(isOn: Binding(
                get: { state.webhookEnabled },
                set: { state.webhookEnabled = $0; state.pushSettingsToServer() }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.integrations.webhookNotifications)
                        .font(.system(size: 11))
                    Text(L10n.integrations.webhookHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if state.webhookEnabled {
                TextField(L10n.integrations.webhookURLPlaceholder, text: $state.webhookURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .onSubmit { state.pushSettingsToServer() }

                HStack {
                    Button {
                        state.pushSettingsToServer()
                        Task { await state.testWebhook() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "paperplane")
                            Text(L10n.integrations.testWebhook)
                        }
                    }
                    .controlSize(.small)
                    .disabled(state.webhookURL.isEmpty)

                    Spacer()
                }

                WebhookEventFilterDisclosure(
                    filter: state.webhookEventFilter,
                    status: state.webhookEventFilterStatus,
                    // Demo mode reads as signed in but has no account: there
                    // is no saved filter to read, and a read would fail each
                    // time the filter opens.
                    isSignedIn: state.isAuthenticated && !state.isDemoMode,
                    isExpanded: $webhookFilterExpanded,
                    toggleSeverity: { severity in
                        state.editWebhookEventFilter { Self.toggle(severity, in: &$0.severities) }
                    },
                    toggleType: { type in
                        state.editWebhookEventFilter { Self.toggle(type, in: &$0.types) }
                    },
                    loadSaved: { await state.loadWebhookEventFilter() }
                )
            }
        }
        #if CLIPULSE_QA_RENDER
        .onAppear {
            // QA build only: the offscreen renderer opens the filter, as a
            // person would by clicking it.
            if qaRenderViewState?.webhookFilterExpanded == true { webhookFilterExpanded = true }
        }
        #endif
    }

    /// Selects `item` if it is not selected, deselects it if it is.
    static func toggle(_ item: String, in list: inout [String]) {
        if let index = list.firstIndex(of: item) {
            list.remove(at: index)
        } else {
            list.append(item)
        }
    }
}

/// Settings › Notifications: the switches and the quota alert thresholds. In
/// General for a paired account, on its own for every other Mac that reads
/// something (`SettingsAccountSections.notifications`).
struct NotificationSettingsRows: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var privacy = PrivacySettings.shared
    @State private var alertThresholds: AlertThresholds = AlertThresholdsStore.load()
    /// What macOS says; nil until it was looked up.
    @State private var answer: MacNotificationPermission.Answer?
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L10n.settings.notifications, icon: "bell")

            Toggle(isOn: asking($state.notificationsEnabled)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.desktopNotifications)
                        .font(.system(size: 11))
                    Text(L10n.settings.desktopNotificationsHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if state.notificationsEnabled && answer == .denied {
                MissingPermissionLine(
                    text: L10n.settings.notificationsDenied, color: .orange,
                    button: L10n.settings.openNotificationSettings,
                    action: {
                        if let url = AppPermissionMigrationChecker.systemSettingsURL(for: "Notifications") {
                            // Off-main: NSWorkspace.open does a blocking
                            // LaunchServices XPC round-trip.
                            Task.detached { NSWorkspace.shared.open(url) }
                        }
                    })
            }
            if state.offersToAsk(answer) {
                MissingPermissionLine(
                    text: L10n.settings.notificationsNotAsked, color: .orange,
                    button: L10n.settings.allowNotifications,
                    action: { Task { answer = await MacNotificationPermission.ask() } })
            }

            Toggle(isOn: asking($state.sessionQuotaNotifications)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.sessionQuotaNotifications)
                        .font(.system(size: 11))
                    Text(L10n.settings.sessionQuotaHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            sessionRows
            alertThresholdRow
        }
        // Again when the popover comes back to the front, which keeps its
        // content: the user may have been in System Settings.
        .task(id: controlActiveState) { answer = await state.notificationAnswer() }
    }

    /// A switch that has macOS ask the user when it is turned on. Not while
    /// "Desktop notifications" is off, which silences everything: macOS asks
    /// only once (`AlertNotificationPolicy.shouldRequestAuthorization`).
    private func asking(_ isOn: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { isOn.wrappedValue },
            set: {
                isOn.wrappedValue = $0
                guard $0, state.notificationsEnabled else { return }
                Task { answer = await MacNotificationPermission.ask() }
            })
    }

    /// 1.67: the banners about sessions (`SessionBanners`).
    private var sessionRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: asking($state.sessionWaitingNotifications)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.sessionWaitingNotifications)
                        .font(.system(size: 11))
                    Text(L10n.settings.sessionWaitingHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Toggle(isOn: asking($state.sessionFinishedNotifications)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.sessionFinishedNotifications)
                        .font(.system(size: 11))
                    Text(L10n.settings.sessionFinishedHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if state.notificationsEnabled, !privacy.sessionNotebook,
               state.sessionWaitingNotifications || state.sessionFinishedNotifications {
                Text(L10n.settings.sessionNotificationsNeedNotebook)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 1.68: only Claude Code's live records say that it asks for
            // approval, and they are beside its logs.
            if state.notificationsEnabled, state.sessionWaitingNotifications, privacy.sessionNotebook,
               state.mayReadThisMac, ClaudeFolder.onlyLogsGranted {
                MissingPermissionLine(
                    text: L10n.sessions.claudeFolderNeeded, color: .orange, button: L10n.sessions.claudeFolderChoose,
                    action: {
                        MacSetupController.shared.chooseFolder(.directory(ClaudeFolder.directory), state.setupActions())
                    })
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        // "Desktop notifications" silences these too.
        .disabled(!state.notificationsEnabled)
    }

    private var alertThresholdRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.settings.quotaAlertThresholds)
                .font(.system(size: 11, weight: .medium))
            Text(L10n.settings.quotaAlertThresholdsHint)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)

            HStack(spacing: 12) {
                Stepper(value: Binding(
                    get: { alertThresholds.warning },
                    set: { newValue in
                        alertThresholds = AlertThresholds.clamped(
                            warning: newValue, critical: alertThresholds.critical
                        )
                        AlertThresholdsStore.save(alertThresholds)
                    }
                ), in: AlertThresholds.warningRange, step: 5) {
                    Text(L10n.settings.warningPct(alertThresholds.warning))
                        .font(.system(size: 10))
                        .monospacedDigit()
                }
                .controlSize(.small)

                Stepper(value: Binding(
                    get: { alertThresholds.critical },
                    set: { newValue in
                        alertThresholds = AlertThresholds.clamped(
                            warning: alertThresholds.warning, critical: newValue
                        )
                        AlertThresholdsStore.save(alertThresholds)
                    }
                ), in: (alertThresholds.warning + 1)...AlertThresholds.criticalUpperBound, step: 5) {
                    Text(L10n.settings.criticalPct(alertThresholds.critical))
                        .font(.system(size: 10))
                        .monospacedDigit()
                }
                .controlSize(.small)

                if alertThresholds != .defaults {
                    Button(L10n.settings.reset) {
                        alertThresholds = .defaults
                        AlertThresholdsStore.save(.defaults)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
            }
        }
        .padding(.top, 2)
    }
}

/// Settings › Integrations › Event Filter: the account's saved webhook event
/// filter, as chips.
///
/// It draws what it is given, so the QA renderer draws it in each state
/// (`QAWebhookEventFilterStates`). Until the saved filter has been read the
/// chips cannot be changed, and say why (`WebhookEventFilterStatus.line`): a
/// change before that would save the chips on screen over a filter nobody has
/// seen, and a change to one this build cannot read would replace it. A type
/// the chips no longer offer is shown while the filter holds it
/// (`WebhookEventFilter.typeChips`), with a line saying it is no longer raised.
struct WebhookEventFilterDisclosure: View {
    let filter: WebhookEventFilter
    let status: WebhookEventFilterStatus
    /// Signed out, or in Demo mode, there is no saved filter to read: the
    /// line says the filter is the account's instead of waiting for a read
    /// that cannot come.
    var isSignedIn = true
    @Binding var isExpanded: Bool
    var toggleSeverity: (String) -> Void = { _ in }
    var toggleType: (String) -> Void = { _ in }
    /// Called when the filter opens before the saved one has been read.
    var loadSaved: (() async -> Void)?

    private var isLoaded: Bool { status == .read }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.integrations.eventFilterHint)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)

                if let line = status.line(isSignedIn: isSignedIn) {
                    Text(line)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    // Chips keep their label on one line and the row wraps
                    // between them: translated labels do not fit one row at
                    // the popover's width, and a chip squeezed to fit broke
                    // "デバイスオフライン" mid-word.
                    // 1.60 (C14): each label sits above its chips. In a 70 pt
                    // column beside them, "Severidades" and "Tipos de alerta"
                    // broke across lines (the refresh cadence's label moved
                    // above its picker for the same reason).
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.integrations.filterSeverities)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        WebhookChipFlowLayout(spacing: 4) {
                            ForEach(WebhookEventFilter.severityChips(for: filter), id: \.self) { severity in
                                filterChip(
                                    label: WebhookEventFilter.severityLabel(severity),
                                    isSelected: filter.severities.contains(severity),
                                    color: severity == "Critical" ? .red : (severity == "Warning" ? .orange : .blue)
                                ) {
                                    toggleSeverity(severity)
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.integrations.filterTypes)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        WebhookChipFlowLayout(spacing: 4) {
                            ForEach(WebhookEventFilter.typeChips(for: filter), id: \.self) { type in
                                filterChip(label: WebhookEventFilter.typeLabel(type), isSelected: filter.types.contains(type)) {
                                    toggleType(type)
                                }
                            }
                        }
                    }
                }
                // Until the saved filter is read, a change would save these
                // chips over it, so they cannot be changed.
                .disabled(status != .read)
                .opacity(isLoaded ? 1 : 0.45)

                if let note = WebhookEventFilter.retiredTypeNote(for: filter) {
                    Text(note)
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
            .task {
                // Not after a read found a filter this build cannot read: the
                // next would find the same (the refresh still reads it).
                if status == .notRead, isSignedIn { await loadSaved?() }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 10))
                Text(L10n.integrations.eventFilter)
                    .font(.system(size: 10))
                // How many chips are selected; nothing until the saved
                // filter is read, since these chips are not it yet.
                if isLoaded, filter.severities.count + filter.types.count > 0 {
                    Text("(\(filter.severities.count + filter.types.count))")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func filterChip(label: String, isSelected: Bool, color: Color = PulseTheme.accent, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 8, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(isSelected ? color.opacity(0.2) : Color.gray.opacity(0.1))
                .foregroundStyle(isSelected ? color : .secondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Lays chips left to right and starts a new row when the next one would not
/// fit, so each chip keeps its ideal size. Takes the width it is offered and is
/// as tall as its rows. Its label sits above it (1.60, C14).
private struct WebhookChipFlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width, subviews: subviews)
        let width = proposal.width ?? rows.usedWidth
        return CGSize(width: width.isFinite ? width : rows.usedWidth, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        for (index, origin) in rows.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                                  proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat?, subviews: Subviews) -> (origins: [CGPoint], usedWidth: CGFloat, height: CGFloat) {
        let maxWidth = width ?? .infinity
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return (origins, usedWidth, y + rowHeight)
    }
}

/// "Last cloud upload" under the connection's status (1.60): the time of this
/// Mac's last upload that reached the account, and a line when the last
/// attempt since then failed or (1.65) there was nothing to send. Times, a
/// reason and an HTTP status only (`CloudUploadStatus`). Redrawn each minute so
/// "5m ago" stays true.
private struct LastCloudUploadRow: View {
    @ObservedObject var store: CloudUploadStatusStore
    @EnvironmentObject private var state: AppState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            CloudUploadLines(
                status: store.status.shown(mayScan: state.mayScanThisMac), now: context.date,
                onChooseFolder: offersFolder ? { chooseFolder() } : nil)
        }
    }

    /// Only while a grant would help: the line itself stays until the next
    /// refresh.
    private var offersFolder: Bool {
        store.status.asksForFolder && state.setupInputs().mayReadThisMac
            && !CostUsageScanner.logProvidersWithoutFolderAccess().isEmpty
    }

    private func chooseFolder() {
        MacSetupController.shared.chooseFolder(.home, state.setupActions())
    }
}

/// The row from plain values, so that the QA renderer can draw each state.
struct CloudUploadLines: View {
    let status: CloudUploadStatus
    let now: Date
    let onChooseFolder: (() -> Void)?

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack {
                Text(L10n.settings.lastUpload)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(status.lastUploadText(now: now))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            if let failure = status.failureText(now: now) {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let idle = status.idleText {
                // A status, not a second warning: no triangle, no colour.
                VStack(alignment: .leading, spacing: 2) {
                    Text(idle)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let onChooseFolder {
                        Button(L10n.finishSetup.folderChooseHome) { onChooseFolder() }
                            .buttonStyle(.link)
                            .font(.system(size: 9))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
