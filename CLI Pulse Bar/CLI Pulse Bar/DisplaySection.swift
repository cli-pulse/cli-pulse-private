import SwiftUI
import CLIPulseCore

/// v1.10 P2-2 slice 7: extracted from SettingsTab.swift (pre-extraction
/// `displaySection`). Menu-bar display mode, content mode, appearance,
/// and the provider reorder list.
struct DisplaySection: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    @AppStorage(PopoverBackground.defaultsKey) private var windowBackground = PopoverBackground.defaultLevel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L10n.display.sectionMenuBar, icon: "menubar.rectangle")

            HStack {
                Text(L10n.display.mode)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                // Titled for VoiceOver; `.labelsHidden()` hides the title from
                // sight only, since the Text beside it already shows it.
                Picker(L10n.display.mode, selection: Binding(
                    get: { state.menuBarDisplayMode },
                    set: { state.menuBarDisplayMode = $0 }
                )) {
                    ForEach(MenuBarDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.localizedName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 120)
            }

            Text(state.menuBarDisplayMode.description)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)

            Toggle(isOn: $state.mergeMenuBarIcons) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.display.mergeMenuBarIcons)
                        .font(.system(size: 11))
                    Text(L10n.display.mergeMenuBarHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            windowBackgroundControl

            Divider()

            SectionHeader(title: L10n.settings.reorderProviders, icon: "square.grid.2x2")

            Text(L10n.settings.reorderHint)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            if Set(providerState.providerConfigs.map(\.kind)).count < providerState.providerConfigs.count {
                Text(L10n.settings.firstAccountHint)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            List {
                ForEach(providerState.providerConfigs) { config in
                    Button {
                        state.setProviderAccountEnabled(
                            config.accountID,
                            isEnabled: !config.isEnabled
                        )
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 8))
                                .foregroundStyle(.quaternary)
                            Image(systemName: config.kind.iconName)
                                .font(.system(size: 8))
                                .foregroundStyle(PulseTheme.providerColor(config.kind.rawValue))
                            Text(displayLabel(for: config))
                                .font(.system(size: 9))
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: config.isEnabled ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 9))
                                .foregroundStyle(config.isEnabled ? Color.green : Color.gray)
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 1)
                        .background(config.isEnabled ? PulseTheme.providerColor(config.kind.rawValue).opacity(0.06) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                    .listRowBackground(Color.clear)
                }
                .onMove { from, to in
                    state.moveProvider(from: from, to: to)
                }
            }
            .listStyle(.plain)
            .frame(height: min(CGFloat(providerState.providerConfigs.count) * 24, 240))
        }
    }

    /// How see-through the menu-bar window is, from the system's clear glass to
    /// solid. The middle, frosted glass, is the default (`PopoverBackdrop`).
    private var windowBackgroundControl: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(L10n.display.windowBackground)
                    .font(.system(size: 11))
                Spacer()
                if abs(windowBackground - PopoverBackground.defaultLevel) > 0.005 {
                    Button(L10n.settings.reset) {
                        windowBackground = PopoverBackground.defaultLevel
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9))
                    .foregroundStyle(Color.accentColor)
                }
            }
            HStack(spacing: 6) {
                Text(L10n.display.windowBackgroundClear)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                // Titled for VoiceOver; the Text above already shows the title.
                Slider(value: $windowBackground, in: 0...1) {
                    Text(L10n.display.windowBackground)
                }
                .labelsHidden()
                .controlSize(.small)
                Text(L10n.display.windowBackgroundSolid)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.display.windowBackgroundHint)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func displayLabel(
        for config: ProviderConfig
    ) -> String {
        let accounts = providerState.configs(for: config.kind)
        guard accounts.count > 1 else {
            return config.kind.rawValue
        }
        let accountName = PersonalInfoMask.accountName(
            label: config.accountLabel,
            index: accounts.firstIndex { $0.accountID == config.accountID },
            accountCount: accounts.count,
            hidePersonalInfo: hidePersonalInfo
        )
        return "\(config.kind.rawValue) · \(accountName)"
    }
}
