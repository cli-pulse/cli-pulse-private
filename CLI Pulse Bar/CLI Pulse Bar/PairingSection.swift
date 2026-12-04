import SwiftUI
import CLIPulseCore

/// v1.10 P2-2 slice 4: extracted from SettingsTab.swift (pre-extraction
/// `pairingSection` + `setupStepsView` + `pairAndStartNativeHelper` +
/// `pairingInProgress` + `nativePairingError` + `modeIndicator` +
/// `copyButton` helpers). The pairing flow is one cohesive state machine
/// and must move as a single unit.
///
/// `helperEnabled` remains owned by the parent (toggle is rendered in
/// Advanced settings); we take a `Binding` so successful pairing
/// propagates the login-item state upward.
struct PairingSection: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var authState: AuthState
    @Binding var helperEnabled: Bool

    @State private var pairingInProgress = false
    @State private var nativePairingError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L10n.settings.connection, icon: "link")

            // Current mode indicator. The account can count as paired while
            // this Mac is not (`ThisMacPairing`); the "syncing across devices"
            // line would then be false, so this Mac's own state comes first.
            switch authState.thisMacPairing {
            case .deviceRemoved:
                modeIndicator(icon: "exclamationmark.triangle.fill", text: L10n.pairing.thisMacRemoved, color: .orange)
                hint(L10n.pairing.thisMacRemovedHint)
            case .notSetUp:
                modeIndicator(icon: "desktopcomputer", text: L10n.pairing.thisMacNotSetUp, color: .orange)
                hint(L10n.pairing.thisMacNotSetUpHint)
            case .notNeeded:
                if authState.isPaired {
                    modeIndicator(icon: "cloud.fill", text: L10n.onboarding.syncedMode, color: PulseTheme.accent)
                } else if state.isLocalMode, !state.showsLocalScanDeclined {
                    // Not after "Not now": nothing is detected then.
                    modeIndicator(icon: "desktopcomputer", text: L10n.onboarding.localModeDesc, color: .green)
                    // 1.65: a signed-in Mac uploads without being paired. It was
                    // told to sign in. After "Not now" it uploads nothing:
                    // `LocalScanDeclinedCard` on this page says so.
                    if !authState.isAuthenticated || state.isDemoMode {
                        hint(L10n.onboarding.notSyncedHint)
                    } else if state.mayScanThisMac {
                        hint(L10n.settings.unpairedSyncHint)
                    }
                } else {
                    modeIndicator(icon: "questionmark.circle", text: L10n.pairing.notConnected, color: .orange)
                }
            }

            if authState.showsPairingFlow {
                // Local vs Cloud is a choice for an account that has not
                // picked cloud yet; repairing this Mac is not that choice.
                if !authState.isPaired {
                    HowItWorksCard()
                }

                Divider()

                if let info = state.pairingInfo {
                    setupStepsView(info: info)
                } else {
                    Button {
                        Task { await state.generatePairingCode() }
                    } label: {
                        HStack {
                            if state.isLoading { ProgressView().controlSize(.small) }
                            Image(systemName: "link.badge.plus")
                                .font(.system(size: 10))
                            Text(L10n.onboarding.setUpSync)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PulseTheme.accent)
                    .disabled(state.isLoading)
                }
            }

            if let error = state.pairingError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
            }
            // (v1.16: Companion CLI Helper UI lives in SettingsTab's
            //  authenticatedSection, NOT here — PairingSection only
            //  renders while this Mac is unpaired, which would hide the
            //  helper install card from everyone who actually needs it.)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func modeIndicator(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func setupStepsView(info: PairingInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.onboarding.setupStepsTitle)
                .font(.system(size: 12, weight: .bold))

            // Native helper: one-click setup
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.pairing.helperIntro)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                Button {
                    Task { await pairAndStartNativeHelper(code: info.code) }
                } label: {
                    HStack {
                        if pairingInProgress { ProgressView().controlSize(.small) }
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10))
                        Text(L10n.pairing.setUpHelper)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(PulseTheme.accent)
                .disabled(pairingInProgress || state.isLoading)

                if let error = nativePairingError {
                    Text(error)
                        .font(.system(size: 9))
                        .foregroundStyle(.red)
                }
            }

            // Repairing this Mac, only the button above can do it. What
            // follows — a terminal fallback, the code, "Check Sync Status" — is
            // for an account that is not paired yet: `checkPairingStatus` asks
            // whether the ACCOUNT is paired, which here it already is, so it
            // would drop the code and come back to this screen unchanged.
            if !authState.isPaired {
                Divider()

                // Manual fallback for users who prefer terminal
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(info.install_command)
                                .font(.system(size: 8.5, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(3)
                            Spacer(minLength: 4)
                            copyButton(text: info.install_command)
                        }
                        .padding(8)
                        .background(Color.black.opacity(0.3))
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                        HStack {
                            Text("python3 /tmp/cli_pulse_helper.py daemon")
                                .font(.system(size: 9, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer(minLength: 4)
                            copyButton(text: "python3 /tmp/cli_pulse_helper.py daemon")
                        }
                        .padding(8)
                        .background(Color.black.opacity(0.3))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                } label: {
                    Text(L10n.pairing.manualSetup)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                // Pairing code display
                HStack {
                    Text(L10n.pairing.yourCode)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(info.code)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(PulseTheme.accent)
                    Spacer()
                    copyButton(text: info.code)
                }
                .padding(8)
                .background(PulseTheme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                Button {
                    Task { await state.checkPairingStatus() }
                } label: {
                    HStack {
                        if state.isLoading { ProgressView().controlSize(.small) }
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 10))
                        Text(L10n.onboarding.checkSync)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(PulseTheme.accent)
                .disabled(state.isLoading)
            }
        }
        .padding(10)
        .background(PulseTheme.cardBackground.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(PulseTheme.accent.opacity(0.2), lineWidth: 1)
        )
    }

    /// Register the native helper via Supabase RPC, save config, and enable Login Item.
    private func pairAndStartNativeHelper(code: String) async {
        guard state.runtimeEnvironment.capabilities
            .allowsHelperRegistration
        else {
            return
        }
        pairingInProgress = true
        nativePairingError = nil
        do {
            let client = HelperAPIClient()
            let deviceName = Host.current().localizedName ?? "Mac"
            let config = try await client.registerHelper(
                pairingCode: code,
                deviceName: deviceName,
                system: "\(ProcessInfo.processInfo.operatingSystemVersionString)"
            )
            HelperConfig.save(
                config,
                runtimeEnvironment: state.runtimeEnvironment
            )
            // Whatever the helper last wrote was about the pairing this one
            // replaces — for a Mac repaired here, "device not found". Left in
            // place it would keep this Mac looking unpaired until the helper's
            // next cycle, up to two minutes after it paired.
            HelperIPC.clearStatus()
            HelperLogin.setEnabled(
                true,
                in: state.runtimeEnvironment
            )
            helperEnabled = HelperLogin.isEnabled(
                in: state.runtimeEnvironment
            )
            // For an account that was already paired, `checkPairingStatus`
            // changes nothing visible: this is what clears the repair state.
            state.refreshThisMacPairing()
            await state.checkPairingStatus()
        } catch {
            // A code the server will never accept is dropped, and its reason
            // shown under "Set Up Cloud Sync" (`state.pairingError`), which gets
            // a new one. Anything else stays on this card for another try.
            if !state.discardPairingCodeIfSpent(error) {
                nativePairingError = error.localizedDescription
            }
            // Activation diagnosis (2026-07-26): 64% of signups never register a
            // device, and a failure here is the one moment we know a user TRIED
            // and was stopped — yet it was previously invisible outside this red
            // label, because a device row is never created to report from.
            //
            // Routed through Sentry rather than a new analytics pipe on purpose:
            // diagnostics are already covered by the app's declared privacy
            // label (de-identified crash/diagnostic data), whereas behavioural
            // funnel tracking would be a new Analytics-purpose collection and an
            // App Store privacy-label change. No user content is attached — the
            // message is scrubbed by `beforeSend`, and the error type is what
            // actually distinguishes "wrong/expired code" from "network down"
            // from "RPC rejected".
            // `HelperAPIError.diagnosticCode` rather than `type(of:)`: the latter
            // collapses every case to "HelperAPIError", leaving an expired code
            // indistinguishable from a network rejection (codex review). Non-
            // HelperAPIError falls back to NSError domain+code, still enumerated
            // values — no free text, no pairing code, no user content.
            let code: String
            if let apiError = error as? HelperAPIError {
                code = apiError.diagnosticCode
            } else {
                let ns = error as NSError
                code = "\(ns.domain)#\(ns.code)"
            }
            SentryLogger.captureWarning(
                "native helper pairing failed",
                category: "pairing",
                data: ["error_code": code]
            )
        }
        pairingInProgress = false
    }

    private func copyButton(text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 10))
        }
        .buttonStyle(.plain)
        .foregroundStyle(PulseTheme.accent)
        .help(L10n.pairing.copy)
        .accessibilityLabel(L10n.pairing.copy)
    }
}
