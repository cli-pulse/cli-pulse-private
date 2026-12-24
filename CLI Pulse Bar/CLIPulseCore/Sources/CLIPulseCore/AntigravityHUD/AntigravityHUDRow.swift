#if os(macOS)
import SwiftUI

/// What the Gemini card says about Antigravity HUD.
public enum AntigravityHUDCardState: Equatable, Sendable {
    /// No HUD, or nothing to say about it: most Macs.
    case hidden
    case canConnect
    /// Clicked, and the HUD has not sent a code yet.
    case connecting
    case pairing(code: String)
    /// The last click came to nothing; another is offered.
    case failed(AntigravityHUDBridge.Problem)
    case session(AntigravityHUDTelemetry)

    /// A reading older than this is not the current session's any more.
    static let freshness: TimeInterval = 90

    public static func resolve(
        link: AntigravityHUDBridge.Link,
        problem: AntigravityHUDBridge.Problem?,
        isConnecting: Bool,
        telemetry: AntigravityHUDTelemetry?,
        now: Date
    ) -> AntigravityHUDCardState {
        switch link {
        case .unknown, .notFound:
            return .hidden
        case .found:
            return isConnecting ? .connecting : problem.map(failed) ?? .canConnect
        case .pairing(let code):
            return .pairing(code: code)
        case .paired:
            guard let telemetry, !telemetry.isEmpty(at: now), now.timeIntervalSince(telemetry.receivedAt) < freshness
            else { return .hidden }
            return .session(telemetry)
        }
    }
}

/// The Gemini card's Antigravity HUD line, one line high (two while pairing):
///
///     Antigravity HUD       Context 42% · +3.1K/turn · Cache 4:12
///     Antigravity HUD                                     Connect
///
/// The sizes of the tier rows above it, as `CodexResetCreditsRow`.
public struct AntigravityHUDRow: View {
    let state: AntigravityHUDCardState
    let onConnect: () -> Void
    let onCancel: () -> Void

    public init(state: AntigravityHUDCardState, onConnect: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.state = state
        self.onConnect = onConnect
        self.onCancel = onCancel
    }

    public var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .canConnect:
            row { link(L10n.antigravityHUD.connect, onConnect) }
                .help(AntigravityUsageReader.isOfferedInThisBuild
                    ? L10n.antigravityHUD.connectHelpWithLimits : L10n.antigravityHUD.connectHelp)
        case .connecting:
            row {
                Text(L10n.antigravityHUD.connecting).font(.system(size: 10)).foregroundStyle(.secondary)
                link(L10n.common.cancel, onCancel)
            }
        case .failed(let problem):
            VStack(alignment: .leading, spacing: 2) {
                row { link(L10n.antigravityHUD.connect, onConnect) }
                note(problem.text)
            }
        case .pairing(let code):
            VStack(alignment: .leading, spacing: 2) {
                row {
                    Text(code)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    link(L10n.common.cancel, onCancel)
                }
                note(L10n.antigravityHUD.pairingHint)
            }
        case .session(let telemetry):
            row { AntigravityHUDSessionFigures(telemetry: telemetry) }
                .help(L10n.antigravityHUD.sessionHelp)
        }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(L10n.antigravityHUD.title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 6)
            content()
        }
    }

    private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 10)).lineLimit(1)
        }
        .buttonStyle(.link)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Context 42% · +3.1K/turn · Cache 4:12". The countdown runs on this Mac's
/// clock towards the moment the HUD named; nothing is asked of the HUD for it.
public struct AntigravityHUDSessionFigures: View {
    let telemetry: AntigravityHUDTelemetry

    public init(telemetry: AntigravityHUDTelemetry) { self.telemetry = telemetry }

    public var body: some View {
        // Drawn again when the cache goes cold, so the countdown goes then,
        // and once more a second later in case that was a moment early.
        TimelineView(.explicit(telemetry.cacheExpiresAt.map { [$0, $0.addingTimeInterval(1)] } ?? [])) { _ in
            let now = Date()
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if !figures.isEmpty { Text(figures).lineLimit(1).minimumScaleFactor(0.75) }
                if let expiry = telemetry.cacheExpiresAt, expiry > now {
                    if !figures.isEmpty { Text(verbatim: "·") }
                    Text(L10n.antigravityHUD.cache).lineLimit(1).fixedSize()
                    Text(timerInterval: now...expiry, countsDown: true)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var figures: String {
        [
            telemetry.contextPercent.map { L10n.antigravityHUD.context(Int($0.rounded())) },
            telemetry.tokensPerTurn.map { L10n.antigravityHUD.perTurn(TokenFormatter.format($0)) },
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }
}

extension AntigravityHUDBridge.Problem {
    public var text: String {
        switch self {
        case .notFound: return L10n.antigravityHUD.problemNotFound
        case .denied: return L10n.antigravityHUD.problemDenied
        case .expired: return L10n.antigravityHUD.problemExpired
        case .failed: return L10n.antigravityHUD.problemFailed
        case .keychain: return L10n.antigravityHUD.problemKeychain
        }
    }
}
#endif
