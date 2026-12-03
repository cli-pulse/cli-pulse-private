import SwiftUI
import CLIPulseCore

/// v1.10 P2-2 slice 6: extracted from SettingsTab.swift (pre-extraction
/// `advancedSection` + `privacyRow` helper + `showGitTrackingConsent`
/// state). Contains Startup / Background Helper / Privacy / Debug
/// sub-sections.
///
/// `launchAtLogin` and `helperEnabled` remain parent-owned (SettingsTab)
/// via `@Binding` because they pair with `LaunchAtLogin.setEnabled()` /
/// `HelperLogin.toggle()` services that also fire from PairingSection.
///
/// v1.56: `content` says which parts are drawn (`SettingsAccountSections.Advanced`).
/// A paired account gets all of it under the section picker, as before; a Mac
/// without one gets what acts on this Mac alone, and the controls that act
/// through the account stay behind `content.showsAccountControls`.
struct AdvancedSection: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var authState: AuthState
    @EnvironmentObject var providerState: ProviderState
    @Binding var launchAtLogin: Bool
    @Binding var helperEnabled: Bool
    let content: SettingsAccountSections.Advanced

    @State private var showGitTrackingConsent = false
    @State private var showRemoteControlConsent = false
    @State private var rcDiagNotifAuthorized: Bool? = nil

    /// What leaves this Mac, worded for the account the app is in: local mode
    /// came to Advanced in 1.56, and uploads nothing.
    private var uploadCopy: AdvancedUploadCopy {
        AdvancedUploadCopy(appAccount: state.accountRecordForHelper)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if content.showsBackgroundSync,
               state.runtimeEnvironment.capabilities.allowsHelperRegistration {
                SectionHeader(title: L10n.advanced.startup, icon: "power")

                Toggle(isOn: $launchAtLogin) {
                    Text(L10n.advanced.launchAtLogin)
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: launchAtLogin) { enabled in
                    LaunchAtLogin.setEnabled(
                        enabled,
                        in: state.runtimeEnvironment
                    )
                }

                Divider()

                SectionHeader(
                    title: L10n.advanced.backgroundHelper,
                    icon: "arrow.triangle.2.circlepath"
                )

                Toggle(isOn: $helperEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.advanced.backgroundSync)
                            .font(.system(size: 11))
                        // In local mode it uploads nothing (`AdvancedUploadCopy`).
                        Text(uploadCopy.backgroundSyncHint)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: helperEnabled) { enabled in
                    HelperLogin.setEnabled(
                        enabled,
                        in: state.runtimeEnvironment
                    )
                }

                // `HelperStatusLine.forSettings`: nothing while the switch is
                // off, whatever the helper last wrote; on a Mac that is not
                // paired for this account, the helper's "synced" is not this
                // account's; a status written for a device this Mac has since
                // replaced is not about its pairing; and "Paused: signed out"
                // only while the app is. The device id is an app-group read,
                // never the Keychain.
                if let line = HelperStatusLine.forSettings(
                    status: HelperIPC.readStatus(),
                    backgroundSyncOn: helperEnabled,
                    isPaired: authState.isPaired,
                    thisMacPairing: authState.thisMacPairing,
                    pairedDeviceId: HelperConfig.pairedDeviceId(
                        authenticatedUserId: authState.userId,
                        runtimeEnvironment: state.runtimeEnvironment
                    ),
                    appAccount: state.accountRecordForHelper,
                    helperShouldBePaused: state.helperShouldBePaused,
                    appBuild: HelperIPC.runningBuild
                ) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(dotColor(line.tone))
                            .frame(width: 6, height: 6)
                        if line.isError {
                            Text(line.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.red)
                        } else {
                            Text(line.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if content.showsCLIToolAccess || content.showsThisMacSettings {
                    Divider()
                }
            }

            if content.showsCLIToolAccess,
               state.runtimeEnvironment.capabilities.allowsLiveCollection {
                FolderAccessView()

                Divider()
            }

            if content.showsThisMacSettings {
                thisMacSettings
            }
        }
        .onAppear {
            guard state.runtimeEnvironment.capabilities
                .allowsHelperRegistration
            else {
                launchAtLogin = false
                helperEnabled = false
                return
            }
            launchAtLogin = LaunchAtLogin.isEnabled(
                in: state.runtimeEnvironment
            )
            helperEnabled = HelperLogin.isEnabled(
                in: state.runtimeEnvironment
            )
        }
    }

    /// Where Your Data Goes, the switches, and Debug. The ones that act
    /// through the account (git tracking, Mac control requests, Remote Control
    /// diagnostics, remote machine control) are drawn only with
    /// `content.showsAccountControls`.
    private var thisMacSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L10n.advanced.dataTitle, icon: "lock.shield")

            VStack(alignment: .leading, spacing: 6) {
                privacyRow(
                    icon: "lock.fill",
                    color: .green,
                    title: L10n.advanced.privacyKeysTitle,
                    detail: L10n.advanced.privacyKeysDetail
                )
                privacyRow(
                    icon: "internaldrive.fill",
                    color: .green,
                    title: L10n.advanced.privacyLogsTitle,
                    detail: L10n.advanced.privacyLogsDetail
                )
                // v1.56: in local mode the metrics stay on this Mac and
                // there is no login email (`AdvancedUploadCopy`).
                privacyRow(
                    icon: uploadCopy.usageMetricsLeaveThisMac ? "icloud.and.arrow.up.fill" : "internaldrive.fill",
                    color: uploadCopy.usageMetricsLeaveThisMac ? .blue : .green,
                    title: L10n.advanced.privacyMetricsTitle,
                    detail: uploadCopy.usageMetricsDetail
                )
                // v1.55: what the background helper syncs besides the numbers.
                privacyRow(
                    icon: "terminal.fill",
                    color: .blue,
                    title: L10n.advanced.privacySessionsTitle,
                    detail: L10n.advanced.privacySessionsDetail
                )
                if uploadCopy.showsLoginEmail {
                    privacyRow(
                        icon: "person.crop.circle.fill",
                        color: .blue,
                        title: L10n.advanced.privacyEmailTitle,
                        detail: L10n.advanced.privacyEmailDetail
                    )
                }
                HStack(spacing: 4) {
                    Text(L10n.advanced.fullDetails)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Link(L10n.settings.privacyPolicy, destination: URL(string: "https://cli-pulse.github.io/cli-pulse/privacy.html")!)
                        .font(.system(size: 9))
                }
                .padding(.top, 2)
            }
            .padding(8)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Toggle(isOn: $state.hidePersonalInfo) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.settings.hidePersonalInfo)
                        .font(.system(size: 11))
                    Text(L10n.advanced.hidePersonalInfoHelp)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            // v1.56: these act through the account, so a Mac without a paired
            // one does not get them. Git tracking is the account's switch and
            // only a Companion paired to it collects; the Yield Score card
            // that names the switch is shown only where it is
            // (`YieldScoreCardContent`). Mac control requests come from the
            // account's other devices.
            if content.showsAccountControls {
                Toggle(isOn: Binding(
                    get: { state.gitTrackingEnabled },
                    set: { newValue in
                        if newValue && !state.gitTrackingEnabled {
                            showGitTrackingConsent = true
                        } else {
                            state.gitTrackingEnabled = newValue
                            state.pushGitTrackingSettingToServer()
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.advanced.trackGit)
                            .font(.system(size: 11))
                        Text(L10n.advanced.trackGitHint)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .alert(L10n.advanced.gitConsentTitle, isPresented: $showGitTrackingConsent) {
                    Button(L10n.common.cancel, role: .cancel) {}
                    Button(L10n.advanced.enable) {
                        state.gitTrackingEnabled = true
                        state.pushGitTrackingSettingToServer()
                    }
                } message: {
                    Text(L10n.advanced.gitConsentBody)
                }

                // Offered only by a build that acts on these requests. The App Store
                // build has no `RemoteMachineExecutor`, so there this was a switch the
                // build ignored. Hiding it writes nothing: the account-wide setting
                // keeps its value and stays switchable from the iPhone and from any
                // direct-download Mac. See `MacControlRequests`.
                if MacControlRequests.areHonoredByThisBuild {
                    // v0.27 Remote Control opt-in. Default OFF. Server-side gate is
                    // enforced on every remote_helper_* RPC, so toggling off here
                    // actually severs the helper end of the channel.
                    //
                    // iter4: route every flip through `setRemoteControlEnabled(_:)`
                    // so a failed PATCH cleanly reverts the UI instead of leaving it
                    // out of sync with the server-side gate.
                    //
                    // iter6 (post-Codex review on PR #18): the consent confirmation
                    // moved from a system `.alert` to an inline card rendered
                    // beneath the toggle. SwiftUI's `.alert` doesn't capture
                    // clicks reliably inside `MenuBarExtra(.window)` — the same
                    // class of bug that forced the retired remote-approvals view
                    // out of a `.sheet`. Inline buttons in the popover's own tree
                    // get clicks every time and don't dismiss the popover.
                    Toggle(isOn: Binding(
                        get: { state.remoteControlEnabled },
                        set: { newValue in
                            if newValue && !state.remoteControlEnabled {
                                // Going ON requires consent — show the inline
                                // card. We deliberately do NOT mutate state
                                // here (otherwise the toggle flips visually
                                // before consent is given).
                                showRemoteControlConsent = true
                            } else {
                                // Going OFF (or repeated set to current value, which
                                // the entry point no-ops) — flip atomically.
                                state.setRemoteControlEnabled(newValue)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(L10n.advanced.remoteControl)
                                    .font(.system(size: 11))
                                if state.remoteControlSaving {
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                            }
                            Text(L10n.advanced.remoteControlHint)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    // iter5 P1: while a PATCH is in flight, lock the toggle so a
                    // double-tap (or any other re-entrant call) can't race a stale
                    // request past the latest intent.
                    .disabled(state.remoteControlSaving)

                    if showRemoteControlConsent {
                        remoteControlConsentCard
                    }
                }

                // Hidden with the session plane. Every check it runs — a Mac
                // matching the target filter, a helper version, notification
                // authorization for approval pushes — describes the retired
                // plane, so with that gone the panel would be diagnosing nothing
                // that exists. Machine controls surface their own reachability in
                // the Machine tab.
                if RemoteSessionPlane.isEnabled {
                    remoteControlDiagnostics
                }
            }

            // Machine controls M1 (DEVID-only). Off by default. Purely local:
            // gates the Machine tab's "End Process" affordance for the user's
            // OWN processes — no root, no server round-trip, and every action
            // still asks for an inline confirmation. Hidden on MAS (the
            // affordance is #if DEVID_BUILD and the App Sandbox forbids it).
            #if DEVID_BUILD
            Toggle(isOn: Binding(
                get: { state.machineControlsEnabled },
                set: { state.machineControlsEnabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.machine.controlsToggle)
                        .font(.system(size: 11))
                    Text(L10n.machine.controlsHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            // Remote machine control (v1.41, DEVID-only). Off by default; a SECOND
            // opt-in on top of Machine controls. When ON, this Mac's executor honors
            // fan-boost / Low Power Mode REQUESTS from the owner's other signed-in
            // devices. A cloud command is only a request — the fan hold heartbeat +
            // TTL revert stay local, and it's bounded to fan RPM + LPM (never process
            // control). Shown only when the local Machine controls opt-in is also on,
            // and with a paired account, whose devices send the requests.
            if content.showsAccountControls, state.machineControlsEnabled {
                Toggle(isOn: Binding(
                    get: { state.remoteMachineControlEnabled },
                    set: { state.remoteMachineControlEnabled = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.machine.remoteControlToggle)
                            .font(.system(size: 11))
                        Text(L10n.machine.remoteControlHint)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            #endif

            Divider()

            SectionHeader(title: L10n.advanced.debug, icon: "ladybug")

            HStack {
                Text(L10n.advanced.token)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                // 1.64 (SEN-1): not `storedToken`: that reads the Keychain, on
                // every redraw, and waits while a keychain dialog is up.
                Text(state.isAuthenticated ? "••••••••" : L10n.advanced.tokenNone)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.quaternary)
            }

            HStack {
                Text(L10n.advanced.providersLoaded)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(providerState.providers.count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Text(L10n.advanced.lastRefresh)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                if let lastRefresh = state.lastRefresh {
                    Text(lastRefresh, style: .time)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    Text(L10n.advanced.never)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// Remote Control diagnostics — a collapsible health panel beneath the
    /// toggle so the user (and support) can see *why* RC isn't working. The
    /// disclosure label carries the overall status icon for an at-a-glance read.
    private var remoteControlDiagnostics: some View {
        let report = RemoteControlHealth.evaluate(.from(
            isPaired: state.isPaired,
            remoteControlEnabled: state.remoteControlEnabled,
            devices: state.devices,
            notificationsAuthorized: rcDiagNotifAuthorized))
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                RemoteControlHealthView(report: report)
                Button(L10n.diagnostics.copy) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(report.supportText(), forType: .string)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(PulseTheme.accent)
            }
            .padding(.top, 4)
            .task {
                rcDiagNotifAuthorized = await RemoteControlHealth.currentNotificationAuthorization()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: report.overall.iconName)
                    .foregroundStyle(report.overall.tint)
                    .font(.system(size: 10))
                Text(L10n.diagnostics.title)
                    .font(.system(size: 11))
            }
        }
    }

    /// Inline consent card rendered below the Remote Control toggle
    /// when the user flips it on. Replaces the previous `.alert(...)`
    /// usage which was unreliable inside `MenuBarExtra(.window)` —
    /// `.alert` and `.sheet` both have a known click-capture issue
    /// in that context (the retired remote-approvals view hit the same
    /// bug and had to be rendered inline for the same reason).
    ///
    /// Cancel / Enable are plain SwiftUI Buttons. They dispatch on
    /// the popover's own runloop without causing MenuBarExtra
    /// dismissal — verified manually + pinned by the build's
    /// existing snapshot of advanced-section structure.
    private var remoteControlConsentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.tint)
                Text(L10n.advanced.remoteConsentTitle)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            Text(remoteControlConsentBody)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Spacer()
                Button(L10n.common.cancel) {
                    showRemoteControlConsent = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                Button(L10n.advanced.enable) {
                    // Single atomic entry point — handles optimistic
                    // set, PATCH, and revert-on-failure.
                    state.setRemoteControlEnabled(true)
                    showRemoteControlConsent = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.30), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .transition(.opacity.combined(with: .move(edge: .top)))
        .animation(.easeInOut(duration: 0.18), value: showRemoteControlConsent)
    }

    /// Body copy for the Remote Control consent — same content as
    /// the old `.alert` message so the consent text doesn't drift.
    ///
    /// v1.21 D7: routed through `L10n.advanced.remoteConsentBody` so the
    /// localized string catalog is the single source of truth (Mac + iOS
    /// share the same key). The iOS surface in `iOSSettingsTab.swift`
    /// reads the same key.
    private var remoteControlConsentBody: String {
        L10n.advanced.remoteConsentBody
    }

    private func dotColor(_ tone: HelperStatusLine.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .attention: return .orange
        case .failure: return .red
        case .inactive: return .gray
        }
    }

    /// v1.9.4 privacy disclosure row. Green = stays on device,
    /// blue = synced to account.
    private func privacyRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                Text(detail)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}
