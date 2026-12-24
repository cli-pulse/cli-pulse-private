#if os(macOS)
import Combine
import SwiftUI

/// The click on "Read Antigravity's limits": what the card shows from it until
/// the limits are there, and why there are none. Kept apart from the card,
/// whose views can go while Antigravity's tool still runs.
@MainActor
public final class AntigravityLimitsButton: ObservableObject {
    public static let shared = AntigravityLimitsButton(
        read: { await AntigravityUsageReader.shared.read(for: $0) },
        sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) })

    /// From the click until the card has what came of it.
    @Published private(set) var isReading = false
    /// Why the last click brought nothing, for `messageLifetime`: soon after,
    /// it may not be so any more.
    @Published private(set) var message: String?

    static let messageLifetime: TimeInterval = 30

    /// Which click `message` belongs to: the next one can say the same.
    private var clicks = 0
    private let read: @Sendable ([ProviderConfig]) async -> AntigravityReadAnswer
    private let sleep: @Sendable (TimeInterval) async -> Void

    init(
        read: @escaping @Sendable ([ProviderConfig]) async -> AntigravityReadAnswer,
        sleep: @escaping @Sendable (TimeInterval) async -> Void
    ) {
        self.read = read
        self.sleep = sleep
    }

    /// - Parameter refresh: brings what was read to the card, the menu bar, the
    ///   alerts and the widgets, or the line that nothing was.
    func click(for configs: [ProviderConfig], refresh: @MainActor () async -> Void) async {
        guard !isReading else { return }
        clicks += 1
        let thisClick = clicks
        isReading = true
        message = nil
        let answer = await read(configs)
        if case .notStarted = answer {} else { await refresh() }
        isReading = false
        guard let said = Self.message(for: answer) else { return }
        message = said
        await sleep(Self.messageLifetime)
        if clicks == thisClick { message = nil }
    }

    /// nil where the card itself says it: the limits, or that they could not be
    /// read.
    static func message(for answer: AntigravityReadAnswer) -> String? {
        switch answer {
        case .read, .failed: return nil
        case .stillRecent: return L10n.antigravityLimits.stillRecent
        case .notStarted(let obstacle):
            switch obstacle {
            case .notHere: return L10n.antigravityLimits.notHere
            case .keychainDialog: return L10n.antigravityLimits.keychainDialog
            case .screenLocked: return L10n.antigravityLimits.screenLocked
            case .keychainLocked: return L10n.antigravityLimits.keychainLocked
            case .noAccount: return L10n.antigravityLimits.noAccount
            case .alreadyStarted: return L10n.antigravityLimits.alreadyStarted
            }
        }
    }

    /// Whether the Gemini card has the button: only where a click changes what
    /// the card shows. A Gemini login that gives limits of its own comes first
    /// (`GeminiCollector.collect`), and one that should work and does not says
    /// what is wrong with it.
    static func isOffered(outcome: CollectorOutcome?, tiers: [TierDTO]) -> Bool {
        switch outcome {
        case .notReady(.antigravityWaiting), .notReady(.antigravityFailed): return true
        case .producedData: return tiers.contains(where: AntigravityLimits.isOne)
        default: return false
        }
    }

    /// Whether the last click's failure is still to be said beside the button:
    /// the card has limits, an earlier reading's or another Mac's, and so no
    /// line that they could not be read (`ProviderCardUsage.outcomeFits`).
    static func failureIsUnsaid(lastTryFailed: Bool, outcome: CollectorOutcome?, tiers: [TierDTO]) -> Bool {
        lastTryFailed
            && !(outcome == .notReady(.antigravityFailed) && !tiers.contains(where: AntigravityLimits.isOne))
    }
}

/// The Gemini card's button under the limits, live; nothing at all where it is
/// not offered. The only way to `AntigravityUsageReader.read`.
public struct AntigravityLimitsCardRow: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject private var button = AntigravityLimitsButton.shared
    let outcome: CollectorOutcome?
    let tiers: [TierDTO]
    let configs: [ProviderConfig]

    /// - Parameters:
    ///   - tiers: the provider's limits, as `ProviderCardUsage.outcomeFits` gets
    ///     them, also on a card that hides them.
    ///   - configs: the Gemini entries of this Mac.
    public init(outcome: CollectorOutcome?, tiers: [TierDTO], configs: [ProviderConfig]) {
        self.outcome = outcome
        self.tiers = tiers
        self.configs = configs
    }

    public var body: some View {
        let reader = AntigravityUsageReader.shared
        if reader.canRead, state.mayReadThisMac, AntigravityLimitsButton.isOffered(outcome: outcome, tiers: tiers) {
            let failed = AntigravityLimitsButton.failureIsUnsaid(
                lastTryFailed: reader.lastTryFailed, outcome: outcome, tiers: tiers)
            AntigravityLimitsRow(
                lastRead: outcome == .producedData ? reader.lastRead : nil,
                isReading: button.isReading,
                message: button.message ?? (failed
                    ? L10n.collectorStatus.antigravityFailed + "\n" + L10n.collectorStatus.antigravityFailedHint : nil)
            ) {
                Task { await button.click(for: configs) { await state.refreshAfterCurrent() } }
            }
        }
    }
}

/// When the limits above were read, the button, what it starts, and why the
/// last click brought nothing. The sizes of the card's other lines.
public struct AntigravityLimitsRow: View {
    let lastRead: Date?
    let isReading: Bool
    let message: String?
    let onRead: () -> Void

    public init(lastRead: Date?, isReading: Bool, message: String?, onRead: @escaping () -> Void) {
        self.lastRead = lastRead
        self.isReading = isReading
        self.message = message
        self.onRead = onRead
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let lastRead {
                line(L10n.collectorStatus.lastRead(RelativeTime.format(lastRead, now: Date())))
            }
            HStack(spacing: 6) {
                Button(L10n.antigravityLimits.read, action: onRead)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isReading)
                if isReading {
                    ProgressView().controlSize(.mini)
                    line(L10n.antigravityLimits.reading)
                }
            }
            if let message, !isReading {
                line(message, .orange)
            }
            line(L10n.antigravityLimits.whatItStarts)
        }
    }

    private func line(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
