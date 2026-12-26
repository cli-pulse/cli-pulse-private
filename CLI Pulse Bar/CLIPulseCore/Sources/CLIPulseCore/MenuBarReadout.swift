import Foundation

/// What the macOS menu bar item shows, decided once and then rendered three
/// times: as its icon, as terse text beside it, and as words for VoiceOver.
///
/// The visible text has no room for nouns — "3", "72%", "▲12%", "≈" — and
/// leans on the icon beside it and on the display mode the user picked. A
/// VoiceOver user gets neither: the item is one accessibility element with its
/// children ignored, so it used to be announced as "CLI Pulse, 3" (3 of what?)
/// or "CLI Pulse, black up-pointing triangle 12 percent", in every language.
/// Resolving the readout once is what keeps the spoken label from drifting
/// away from what is on screen — including the pace verdict, which depends on
/// the clock.
public enum MenuBarReadout: Equatable, Sendable {
    /// Signed out or not paired: the bare app icon.
    case signedOut
    /// Signed in, but the chosen mode has nothing to show (icon mode, no data).
    case empty
    /// Unresolved alerts take precedence over every display mode.
    case unresolvedAlerts(Int)
    /// `.percent` mode: the most-used provider's REMAINING share.
    case percentLeft(provider: String, percent: Int)
    /// `.mostUsed` mode: the provider's name.
    case provider(String)
    /// `.pace` mode: a glyph for the bar ("▲12%"), a localized summary to speak.
    case pace(provider: String, glyph: String, summary: String)
    /// `.pace` mode with no pace verdict: the USED share — the opposite of
    /// `.percentLeft`, which is exactly what a bare "45%" cannot say.
    case percentUsed(provider: String, percent: Int)

    public static func resolve(
        isSignedIn: Bool,
        unresolvedAlertCount: Int,
        mode: MenuBarDisplayMode,
        mostUsedProvider: ProviderUsage?,
        now: Date = Date()
    ) -> MenuBarReadout {
        guard isSignedIn else { return .signedOut }
        if unresolvedAlertCount > 0 {
            return .unresolvedAlerts(unresolvedAlertCount)
        }
        switch mode {
        case .percent:
            if let top = mostUsedProvider, top.hasQuotaReading {
                // The quota alert's rule, so "8%" here is its "(8% remaining)".
                return .percentLeft(
                    provider: top.provider,
                    percent: QuotaPercent.usedAndLeft(usedFraction: top.usagePercent).left)
            }
            return .empty
        case .mostUsed:
            guard let name = mostUsedProvider?.provider, !name.isEmpty else { return .empty }
            return .provider(name)
        case .pace:
            // v1.23 G4: CodexBar-parity pace forecast. Prefer the
            // ultra-compact engine label ("▲12%"/"▼8%"/"≈"); fall back
            // to the used-% rendering when the engine has no verdict
            // (non-Codex/Claude top provider, or no reset anchor).
            guard let top = mostUsedProvider else { return .empty }
            if let glyph = top.paceMenuLabel(now: now), let detail = top.paceDetail(now: now) {
                return .pace(
                    provider: top.provider,
                    glyph: glyph,
                    summary: L10n.usagePace.summaryLeftOnly(detail.leftLabel))
            }
            if top.hasQuotaReading {
                // The quota alert's rule, so "93%" here is its "at 93%".
                return .percentUsed(
                    provider: top.provider,
                    percent: QuotaPercent.usedAndLeft(usedFraction: top.usagePercent).used)
            }
            return .empty
        case .icon:
            return .empty
        }
    }

    /// The menu bar icon, an SF Symbol. A number or name of one provider has
    /// that provider's icon in the app icon's place: "72%" alone does not say
    /// whose it is, and Percent and Pace go on to another provider when the
    /// most used one has no reading. An open alert and the offline sign win.
    public func iconName(serverOnline: Bool) -> String {
        let appIcon = "waveform.path.ecg"
        switch self {
        case .signedOut:
            return appIcon
        case .unresolvedAlerts:
            return "exclamationmark.triangle.fill"
        case _ where !serverOnline:
            return "wifi.slash"
        case .percentLeft(let provider, _), .percentUsed(let provider, _),
             .pace(let provider, _, _), .provider(let provider):
            return ProviderKind(rawValue: provider)?.iconName ?? appIcon
        case .empty:
            return appIcon
        }
    }

    /// The text beside the menu bar icon. Numbers and glyphs only, so it needs
    /// no localization; the words live in `accessibilityLabel`.
    public var visibleText: String {
        switch self {
        case .signedOut, .empty:
            return ""
        case .unresolvedAlerts(let count):
            return "\(count)"
        case .percentLeft(_, let percent), .percentUsed(_, let percent):
            return "\(percent)%"
        case .provider(let name):
            return name
        case .pace(_, let glyph, _):
            return glyph
        }
    }

    /// The VoiceOver label: the app name, then what the number is, then
    /// "Offline" when the server is unreachable — the menu bar says that only
    /// with a `wifi.slash` icon, which a listener never hears.
    public func accessibilityLabel(serverOnline: Bool) -> String {
        var parts = [L10n.widget.appName]
        switch self {
        case .signedOut:
            return L10n.a11y.clauses(parts)
        case .empty:
            break
        case .unresolvedAlerts(let count):
            parts.append(L10n.intents.openAlerts(count))
        case .percentLeft(let provider, let percent):
            parts.append(L10n.a11y.percentRemaining(provider, percent))
        case .provider(let name):
            parts.append(name)
        case .pace(let provider, _, let summary):
            parts.append(contentsOf: [provider, summary])
        case .percentUsed(let provider, let percent):
            parts.append(L10n.a11y.percentUsed(provider, percent))
        }
        if !serverOnline {
            parts.append(L10n.common.offline)
        }
        return L10n.a11y.clauses(parts)
    }
}

extension ProviderUsage {
    /// Whether there is a share of a limit to show, 0% used included: the most
    /// used provider stands there right after its reset. A full quota counts
    /// only with a full window behind it, or a reset time on a row without
    /// tiers. Otherwise nobody measured it: the collectors write 100 of 100 for
    /// a Codex account with no window (a credits balance is none), and old
    /// helpers did for a tool with a status alone (`isPlaceholderQuota`). The
    /// window asked is the one with the headline's quota (Alibaba's month stands
    /// after its week), else the first. Beside tiers the reset time says
    /// nothing: a refresh keeps the account's older one for a reading that came
    /// without.
    var hasQuotaReading: Bool {
        guard let quota, quota > 0, remaining != nil else { return false }
        if usagePercent > 0 { return true }
        if tiers.isEmpty { return reset_time != nil }
        guard let window = tiers.first(where: { $0.quota == quota && $0.role != .credits })
            ?? tiers.first(where: { $0.quota > 0 && $0.role != .credits }) else { return false }
        return window.remaining >= window.quota
    }
}
