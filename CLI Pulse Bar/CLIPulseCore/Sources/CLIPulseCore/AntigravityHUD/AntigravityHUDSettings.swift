#if os(macOS)
import SwiftUI

/// The Gemini card's Antigravity HUD line, live. The only view on the card
/// that observes the bridge, so a new reading redraws this line alone.
public struct AntigravityHUDCardRow: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject private var bridge = AntigravityHUDBridge.shared

    public init() {}

    public var body: some View {
        let row = state.mayUseAntigravityHUD
            ? AntigravityHUDCardState.resolve(
                link: bridge.link, problem: bridge.problem, telemetry: bridge.telemetry, now: Date())
            : .hidden
        // Nothing at all when hidden, not even the card's spacing.
        if row != .hidden {
            AntigravityHUDRow(state: row, onConnect: bridge.connect, onCancel: bridge.cancelConnecting)
        }
    }
}

/// Reads the HUD's session while the card that shows it is on screen. Goes
/// behind the card: the line itself is not there until there is something to
/// say.
public struct AntigravityHUDFollower: View {
    @EnvironmentObject private var state: AppState
    /// The popover's views outlive its closing; this goes `.inactive` then.
    @Environment(\.controlActiveState) private var controlActiveState

    public init() {}

    public var body: some View {
        let follows = state.mayUseAntigravityHUD && controlActiveState != .inactive
        Color.clear
            .task(id: follows) {
                if follows { await AntigravityHUDBridge.shared.followTelemetry() }
            }
    }
}

/// Settings › Providers › Gemini: whether CLI Pulse and Antigravity HUD are
/// connected, what they tell each other, and where to get the HUD when
/// Antigravity is used without it. Nothing at all where neither was seen.
public struct AntigravityHUDSettingsSection: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject private var bridge = AntigravityHUDBridge.shared

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.mayUseAntigravityHUD, bridge.link != .unknown || bridge.hasSeenAntigravity {
                AntigravityHUDSettingsRows(
                    link: bridge.link, problem: bridge.problem, isConnecting: bridge.isConnecting,
                    onConnect: bridge.connect, onCancel: bridge.cancelConnecting,
                    onDisconnect: { Task { await bridge.disconnect() } })
            }
        }
        .task {
            // Also what finds a pairing made before this launch.
            if state.mayUseAntigravityHUD { await bridge.readTelemetry() }
        }
    }
}

public struct AntigravityHUDSettingsRows: View {
    static let website = URL(string: "https://github.com/JasonYeYuhe/antigravity-hud")!

    let link: AntigravityHUDBridge.Link
    let problem: AntigravityHUDBridge.Problem?
    let isConnecting: Bool
    let onConnect: () -> Void
    let onCancel: () -> Void
    let onDisconnect: () -> Void

    public init(
        link: AntigravityHUDBridge.Link, problem: AntigravityHUDBridge.Problem?, isConnecting: Bool,
        onConnect: @escaping () -> Void, onCancel: @escaping () -> Void, onDisconnect: @escaping () -> Void
    ) {
        self.link = link
        self.problem = problem
        self.isConnecting = isConnecting
        self.onConnect = onConnect
        self.onCancel = onCancel
        self.onDisconnect = onDisconnect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.antigravityHUD.title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            switch link {
            case .paired(let running):
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(running ? .green : .secondary)
                        .font(.system(size: 12))
                    Text(running ? L10n.settings.connected : L10n.antigravityHUD.notRunning)
                        .font(.system(size: 10))
                        .foregroundStyle(running ? .green : .secondary)
                    Spacer()
                    Button(L10n.providerConfig.disconnect, action: onDisconnect)
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                        .font(.system(size: 10))
                }
            case .pairing(let code):
                HStack(spacing: 8) {
                    Text(code)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Button(L10n.common.cancel, action: onCancel).controlSize(.small)
                }
                note(L10n.antigravityHUD.pairingHint)
            case .unknown, .notFound, .found:
                if isConnecting {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L10n.antigravityHUD.connecting).font(.system(size: 10))
                        Button(L10n.common.cancel, action: onCancel).controlSize(.small)
                    }
                } else {
                    HStack(spacing: 8) {
                        Button(L10n.antigravityHUD.connect, action: onConnect).controlSize(.small)
                        if link == .notFound {
                            Link(L10n.antigravityHUD.guideLink, destination: Self.website)
                                .font(.system(size: 10))
                        }
                    }
                }
                if link == .notFound, problem == nil { note(L10n.antigravityHUD.guide) }
            }
            if let problem {
                Text(problem.text)
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            note(L10n.antigravityHUD.sharesNote)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension AppState {
    /// Antigravity HUD is asked nothing in Demo mode, in a QA build, or while
    /// CLI Pulse may not read this Mac.
    var mayUseAntigravityHUD: Bool {
        runtimeEnvironment.capabilities.allowsLiveCollection && mayReadThisMac
    }
}
#endif
