import SwiftUI
import CLIPulseCore

/// v1.10 P2-2 slice 8: extracted from SettingsTab.swift (pre-extraction
/// `providerSettingsSection` + `providerSettingsRow`). Per-provider
/// source/credentials display with a "gear" button to open the
/// provider-config window.
struct ProviderSettingsSection: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState
    @Environment(\.openWindow) private var openWindow
    @State private var expandedKinds: Set<ProviderKind> = []
    @State private var accountPendingRemoval: ProviderConfig?
    /// 1.64 (SEN-1): which Gemini accounts have a sign-in of CLI Pulse's own,
    /// as last read off the main thread. Up to 1.63.4 each redraw read it from
    /// the Keychain, on the main thread.
    @State private var geminiSignIns: [UUID: Bool] = [:]
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    @AppStorage(ProviderCardVisibility.defaultsKey) private var hiddenSectionsRaw = ""

    /// Providers that the tier-migration auto-disabled. Read once per render
    /// from UserDefaults so the lock badge stays in sync even when the UI
    /// re-renders after the user re-enables via the gear → Save flow.
    private var disabledByTier: Set<ProviderKind> { AppState.providersDisabledByTier() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                title: L10n.providers.accountConfiguration,
                icon: "person.2.badge.gearshape"
            )

            Text(L10n.providers.configureHint)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)

            ForEach(orderedProviderKinds, id: \.self) { kind in
                providerGroup(kind)
            }
        }
        .onAppear {
            guard expandedKinds.isEmpty else { return }
            let configuredKinds = Set(
                providerState.providerConfigs.compactMap { config in
                    let hasLabel =
                        !(config.accountLabel?
                            .trimmingCharacters(
                                in: .whitespacesAndNewlines
                            ).isEmpty ?? true)
                    return config.hasCredentials
                        || hasLabel
                        || providerState.configs(for: config.kind).count > 1
                        ? config.kind
                        : nil
                }
            )
            expandedKinds = configuredKinds.isEmpty
                ? [.codex, .claude, .gemini]
                : configuredKinds
        }
        .task(id: geminiLook) {
            for (accountID, allowsFallback) in geminiLook.accounts {
                guard let signedIn = await GeminiOAuthManager.shared.isConnectedOffMain(
                    accountID: accountID, allowLegacyFallback: allowsFallback
                ) else { continue }
                geminiSignIns[accountID] = signedIn
            }
        }
        .alert(item: $accountPendingRemoval) { config in
            Alert(
                title: Text(
                    L10n.providers.removeAccountTitle(
                        config.kind.rawValue,
                        accountDisplayLabel(config)
                    )
                ),
                message: Text(
                    L10n.providers.removeAccountMessage
                ),
                primaryButton: .destructive(
                    Text(L10n.providers.removeAccount)
                ) {
                    _ = state.removeProviderAccount(
                        config.accountID
                    )
                },
                // Labelled, so it matches the title and message above: the
                // bare `.cancel()` label comes from the system language.
                secondaryButton: .cancel(Text(L10n.common.cancel))
            )
        }
    }

    /// Every provider CLI Pulse offers (`ProviderKind.offered`: retired ones
    /// are left out), ordered as the user ordered their accounts.
    private var orderedProviderKinds: [ProviderKind] {
        let caseOrder = Dictionary(
            uniqueKeysWithValues:
                ProviderKind.offered.enumerated().map {
                    ($0.element, $0.offset)
                }
        )
        return ProviderKind.offered.sorted { lhs, rhs in
            let lhsSort =
                providerState.configs(for: lhs)
                    .map(\.sortOrder).min()
                ?? Int.max
            let rhsSort =
                providerState.configs(for: rhs)
                    .map(\.sortOrder).min()
                ?? Int.max
            if lhsSort != rhsSort {
                return lhsSort < rhsSort
            }
            return (caseOrder[lhs] ?? Int.max)
                < (caseOrder[rhs] ?? Int.max)
        }
    }

    private func providerGroup(
        _ kind: ProviderKind
    ) -> some View {
        let configs = providerState.configs(for: kind)
        return DisclosureGroup(
            isExpanded: Binding(
                get: { expandedKinds.contains(kind) },
                set: { isExpanded in
                    if isExpanded {
                        expandedKinds.insert(kind)
                    } else {
                        expandedKinds.remove(kind)
                    }
                }
            )
        ) {
            VStack(spacing: 6) {
                if configs.isEmpty {
                    Text(L10n.providers.noAccountsConfigured)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .frame(
                            maxWidth: .infinity,
                            alignment: .leading
                        )
                        .padding(.vertical, 4)
                } else {
                    ForEach(configs) { config in
                        accountRow(config)
                    }
                }

                Button {
                    let accountID = state.addProviderAccount(
                        kind: kind
                    )
                    providerState.editingProviderAccountID =
                        accountID
                    expandedKinds.insert(kind)
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "provider-config")
                } label: {
                    Label(
                        L10n.providers.addAccount,
                        systemImage: "plus.circle"
                    )
                    .font(.system(size: 9, weight: .medium))
                    .frame(
                        maxWidth: .infinity,
                        alignment: .leading
                    )
                }
                .buttonStyle(.plain)
                .foregroundStyle(PulseTheme.accent)

                cardSectionsRow(kind)
            }
            .padding(.top, 6)
            .padding(.leading, 6)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: kind.iconName)
                    .font(.system(size: 11))
                    .foregroundStyle(
                        PulseTheme.providerColor(kind.rawValue)
                    )
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(kind.rawValue)
                    .font(.system(size: 10, weight: .semibold))
                Spacer()
                Text(L10n.providers.accountsCount(configs.count))
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(Capsule())
            }
        }
        .padding(8)
        .background(PulseTheme.cardBackground.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    /// v1.57 P1-1b: which sections this provider's card shows on the
    /// Providers tab. The card's right-click menu holds the same list.
    private func cardSectionsRow(
        _ kind: ProviderKind
    ) -> some View {
        let visibility = ProviderCardVisibility(storedValue: hiddenSectionsRaw)
        let hidden = visibility.hiddenSections(for: kind).count
        return HStack(spacing: 6) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(L10n.providerCard.sectionsMenu)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Menu {
                ProviderCardSectionsMenuItems(kind: kind)
            } label: {
                Text(hidden > 0
                     ? L10n.providerCard.sectionsHiddenCount(hidden)
                     : L10n.providerCard.sectionsAllShown)
                    .font(.system(size: 9))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(L10n.providerCard.sectionsMenu)
            // The label replaces the button's visible text for VoiceOver;
            // the value reads it back ("Hidden: 2").
            .accessibilityValue(hidden > 0
                                ? L10n.providerCard.sectionsHiddenCount(hidden)
                                : L10n.providerCard.sectionsAllShown)
        }
        .help(L10n.providerCard.sectionsHint)
    }

    private func accountRow(
        _ config: ProviderConfig
    ) -> some View {
        let loginIsTaken = providerState.codexAccountsWithoutTheLogin
            .contains(config.accountID)
        // What the server may still have for such an account is another one's
        // (`ProviderAccountQuotaSummaryView.scopedUsages`).
        let usage = loginIsTaken ? nil : providerState.providerAccounts.first {
            $0.id == config.accountID
        }
        let status = ProviderAccountRowStatus.of(
            config.kind,
            isConnected: accountIsConnected(
                config,
                usage: usage
            ),
            loginIsTaken: loginIsTaken,
            outcome: state.collectorOutcomes[config.kind]
        )
        let isLockedByTier =
            !config.isEnabled
            && disabledByTier.contains(config.kind)

        return HStack(spacing: 7) {
            Toggle(
                "",
                isOn: Binding(
                    get: { config.isEnabled },
                    set: { newValue in
                        state.setProviderAccountEnabled(
                            config.accountID,
                            isEnabled: newValue
                        )
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .accessibilityLabel(
                L10n.providers.monitorAccount(
                    accountDisplayLabel(config)
                )
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(accountDisplayLabel(config))
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(
                        usage?.planEvidence.displayValue.map(L10n.providers.planDisplay)
                            ?? config.planOverride
                            ?? L10n.providers.planUnconfirmed
                    )
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)

                    Text(status.label)
                        .font(.system(size: 7, weight: .medium))
                        .foregroundStyle(statusColor(status))
                        .help(status.hint ?? "")
                        .accessibilityHint(status.hint ?? "")

                    if isLockedByTier {
                        Text(L10n.providers.limitedFree)
                            .font(.system(size: 7, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                providerState.editingProviderAccountID =
                    config.accountID
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "provider-config")
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(PulseTheme.accent)
            .accessibilityLabel(
                L10n.providers.editAccount(
                    accountDisplayLabel(config)
                )
            )

            Button {
                accountPendingRemoval = config
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .accessibilityLabel(
                L10n.providers.removeNamedAccount(
                    accountDisplayLabel(config)
                )
            )
        }
        .padding(7)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func statusColor(_ status: ProviderAccountRowStatus) -> Color {
        switch status {
        case .connected: return .green
        case .needsReconnect, .antigravityFailed: return .orange
        case .sharedLoginTaken, .waitingForCodex, .antigravityNotShown, .antigravityWaiting: return .secondary
        }
    }

    private func accountIsConnected(
        _ config: ProviderConfig,
        usage: ProviderAccountUsage?
    ) -> Bool {
        if config.hasCredentials || usage != nil {
            return true
        }
        return config.kind == .gemini && geminiSignIns[config.accountID] == true
    }

    /// What `geminiSignIns` is read for: again after each refresh, and whenever
    /// this list appears.
    private struct GeminiLook: Equatable {
        let accounts: [UUID: Bool]
        let lastRefresh: Date?
    }

    private var geminiLook: GeminiLook {
        let gemini = providerState.providerConfigs.filter { $0.kind == .gemini }
        return GeminiLook(
            accounts: Dictionary(
                gemini.map { ($0.accountID, $0.sharedCredentialFallbackDisabled != true) },
                uniquingKeysWith: { first, _ in first }),
            lastRefresh: state.lastRefresh)
    }

    /// Masked by "Hide personal information" (Settings › Advanced), like
    /// every other place that names an account. The editor window still
    /// shows the label as written: it is where the label is typed.
    private func accountDisplayLabel(
        _ config: ProviderConfig
    ) -> String {
        let configs = providerState.configs(for: config.kind)
        return PersonalInfoMask.accountName(
            label: config.accountLabel,
            index: configs.firstIndex { $0.accountID == config.accountID },
            accountCount: configs.count,
            hidePersonalInfo: hidePersonalInfo
        )
    }
}
