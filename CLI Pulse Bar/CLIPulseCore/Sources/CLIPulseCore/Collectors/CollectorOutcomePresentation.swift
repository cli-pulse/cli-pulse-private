import Foundation

/// v1.44 W3 — how a `CollectorOutcome` is shown to a person.
///
/// Lives in CLIPulseCore rather than in the view for the usual reason: a
/// mapping that decides what the user is told about their own machine is
/// exactly the kind of thing that should be pinned by tests, and views in the
/// app target are out of this package's reach.
///
/// The rule every label here follows: **say what we know, and give one thing
/// to do about it.** The previous behaviour said nothing at all, which the
/// user reads as "this tool isn't supported" — the single most expensive
/// wrong conclusion available, because it is usually false.
public struct CollectorOutcomePresentation: Sendable, Equatable {
    /// Short badge text for the provider row.
    public let label: String
    /// One concrete next step, or nil when there is genuinely nothing for the
    /// user to do. Never a restatement of the label.
    public let nextStep: String?
    /// How loudly to render it.
    public let severity: Severity

    public enum Severity: Sendable, Equatable {
        /// Working, or intentionally off. No colour.
        case normal
        /// The user can fix this.
        case attention
        /// Something is broken. Not necessarily the user's fault.
        case problem
    }

    public init(label: String, nextStep: String?, severity: Severity) {
        self.label = label
        self.nextStep = nextStep
        self.severity = severity
    }

    /// Map an outcome to its presentation.
    ///
    /// `providerName` is interpolated into the install prompt so the row says
    /// "Install Codex" rather than "Install this provider" — the whole point of
    /// the row is to be specific enough to act on without further hunting.
    public static func of(_ outcome: CollectorOutcome, providerName: String) -> CollectorOutcomePresentation {
        switch outcome {
        case .disabled:
            // The user did this on purpose. Saying "off" is enough; prompting
            // them to turn it back on would be nagging about their own choice.
            return .init(label: L10n.collectorStatus.off, nextStep: nil, severity: .normal)

        case .unsupported:
            // We never wrote a collector for this one. Nothing the user can do,
            // so no call to action — but say it plainly rather than rendering
            // an empty row they will read as "broken".
            return .init(
                label: L10n.collectorStatus.noQuotaSource,
                nextStep: L10n.collectorStatus.noQuotaSourceHint,
                severity: .normal
            )

        case .producedData:
            return .init(label: L10n.collectorStatus.ok, nextStep: nil, severity: .normal)

        case .notReady(.notInstalled):
            return .init(
                label: L10n.collectorStatus.notInstalled,
                nextStep: L10n.collectorStatus.notInstalledHint(providerName),
                severity: .normal
            )

        case .notReady(.notRunning):
            return .init(
                label: L10n.collectorStatus.notRunning,
                nextStep: L10n.collectorStatus.notRunningHint(providerName),
                severity: .normal
            )

        case .notReady(.missingCredentials):
            return .init(
                label: L10n.collectorStatus.notSignedIn,
                nextStep: L10n.collectorStatus.notSignedInHint(providerName),
                severity: .attention
            )

        case .notReady(.missingApiKey):
            // Distinct from the above on purpose: "sign in to the app, no key
            // needed here" is unactionable for a provider that only reads a
            // token, and sends the user to a screen that cannot help them.
            return .init(
                label: L10n.collectorStatus.needsKey,
                nextStep: L10n.collectorStatus.needsKeyHint(providerName),
                severity: .attention
            )

        case .notReady(.needsCookie):
            // 1.65. Not "sign in to its own app": no browser is read here, so
            // a pasted cookie is the only thing that helps.
            return .init(
                label: L10n.collectorStatus.needsCookie,
                nextStep: L10n.collectorStatus.needsCookieHint(providerName),
                severity: .attention
            )

        case .notReady(.noBrowserSession):
            // 1.65. Nothing was sent, so "Authentication failed … its saved
            // credential was rejected" was false. Not "not signed in" either:
            // a session can be there that macOS has to ask about first, and
            // only a refresh the user starts lets it. The hint names both.
            return .init(
                label: L10n.collectorStatus.noBrowserSession,
                nextStep: L10n.collectorStatus.noBrowserSessionHint(providerName),
                severity: .attention
            )

        case .notReady(.sharedCredentialTaken):
            // The provider IS connected; this entry just is not the one
            // allowed to read the machine-wide login. "Open Settings to
            // connect this provider" was false and unactionable here.
            return .init(
                label: L10n.collectorStatus.sharedLoginTaken,
                // An API key of its own would do nothing for a Codex entry.
                nextStep: providerName == ProviderKind.codex.rawValue
                    ? L10n.collectorStatus.sharedLoginTakenCodexHint
                    : L10n.collectorStatus.sharedLoginTakenHint(providerName),
                severity: .attention
            )

        case .notReady(.strictPrivacyModeCookies):
            // v1.55. The user turned Strict privacy mode on, so this is their
            // choice working, not a fault: normal severity. "Authentication
            // failed" was false (nothing was sent), and so is "reconnect".
            return .init(
                label: L10n.collectorStatus.strictPrivacyMode,
                nextStep: L10n.collectorStatus.strictPrivacyModeCookieHint(providerName),
                severity: .normal
            )

        case .notReady(.strictPrivacyModeKeychain):
            // v1.55. "Not set up" was false for someone who uses Zed, and
            // nothing in the provider's own settings could change it.
            return .init(
                label: L10n.collectorStatus.strictPrivacyMode,
                nextStep: L10n.collectorStatus.strictPrivacyModeKeychainHint(providerName),
                severity: .normal
            )

        case .notReady(.keychainDenied):
            // 1.59 (59-15 F2). The user said no in macOS's keychain dialog.
            // "Not set up — Open Settings" was false (the provider is set up)
            // and, in local mode, pointed at a Settings › Providers that is not
            // drawn there. What works everywhere is the next dialog, and since
            // 1.64 only a click brings it: Connect Claude Code, under this text
            // and in the "Finish setup" card (Refresh is held back for half an
            // hour after a Deny). Only Claude reports this today, so the hint
            // names Claude Code; a second producer needs its own text here, not
            // this one.
            return .init(
                label: L10n.collectorStatus.keychainDenied,
                nextStep: L10n.collectorStatus.keychainDeniedHint,
                severity: .attention
            )

        case .notReady(.keychainApprovalNeeded):
            // 1.64 (SEN-1). macOS has to ask before CLI Pulse can read the
            // login, and only a refresh the user starts (or Connect) lets it
            // ask. Nobody said no, so not "declined". 1.65: the fix is Connect
            // Claude Code, the button under this text, and not Refresh, which
            // on the direct download can also bring up a browser's dialog. Only
            // Claude reports this today, so the hint names Claude Code; a
            // second producer needs its own text here.
            return .init(
                label: L10n.collectorStatus.keychainApprovalNeeded,
                nextStep: L10n.collectorStatus.keychainApprovalNeededHint,
                severity: .attention
            )

        case .notReady(.loginExpired):
            // 1.67. Nothing is wrong and nothing has to be set up: Codex renews
            // its sign-in the next time it runs. "Not signed in" would send
            // the user to sign in again for nothing. Only Codex reports this
            // today, so the hint names it; a second producer needs its own
            // text here.
            return .init(
                label: L10n.collectorStatus.waitingFor(providerName),
                nextStep: L10n.collectorStatus.waitingForCodexHint,
                severity: .normal
            )

        case .notReady(.antigravityNotShown):
            // 1.67. A plain fact, not a fault: normal severity. The hint says
            // where the limits are; nothing in CLI Pulse can bring them. Only
            // Gemini reports this.
            return .init(
                label: L10n.collectorStatus.antigravity,
                nextStep: L10n.collectorStatus.antigravityNotShownHint,
                severity: .normal
            )

        case .notReady(.antigravityWaiting):
            // 1.67. Nothing is wrong: they are read when the user asks, and the
            // hint names the button that does it (`AntigravityLimitsRow`).
            return .init(
                label: L10n.collectorStatus.antigravityWaiting,
                nextStep: L10n.collectorStatus.antigravityWaitingHint,
                severity: .normal
            )

        case .notReady(.antigravityFailed):
            // 1.67. CLI Pulse knows only that Antigravity's command gave no
            // limits; run by hand, the command says why.
            return .init(
                label: L10n.collectorStatus.antigravityFailed,
                nextStep: L10n.collectorStatus.antigravityFailedHint,
                severity: .attention
            )

        case .notReady(.notConnected), .notReady(.unknown):
            // `.unknown`: we could not tell why. Do not guess a cause — point
            // at the one screen that can resolve any of them.
            // `.notConnected` (1.59): the user turned off this entry's use of
            // the machine's login, and connecting is the fix, so "Not set up —
            // connect this provider" is the true sentence for it too. Its own
            // reason is for telemetry, which must tell the two apart.
            return .init(
                label: L10n.collectorStatus.notSetUp,
                nextStep: L10n.collectorStatus.notSetUpHint,
                severity: .attention
            )

        case .ranButEmpty:
            // The silent-zero case. It used to render as a healthy 100% tile,
            // which is worse than useless — it actively told the user things
            // were fine.
            return .init(
                label: L10n.collectorStatus.noData,
                nextStep: L10n.collectorStatus.noDataHint,
                severity: .attention
            )

        case .failed(.auth):
            // Wording is deliberately neutral about WHICH credential lapsed.
            // The category covers both an expired OAuth session and a revoked
            // API key, and we cannot tell them apart from a 401 — so the old
            // "your saved session has lapsed" was a confident guess that is
            // simply false for every key-based provider.
            return .init(
                label: L10n.collectorStatus.authFailed,
                nextStep: L10n.collectorStatus.authFailedHint(providerName),
                severity: .attention
            )

        case .failed(.forbidden):
            // 1.68. The status does not say why: a missing permission, a blocked
            // country or network, a bot check and a revoked key all answer 403.
            // The text names them and claims none. Connecting again, the advice
            // of `.auth`, gets the same answer in all but the last case.
            return .init(
                label: L10n.collectorStatus.forbidden,
                nextStep: L10n.collectorStatus.forbiddenHint(providerName),
                severity: .attention
            )

        case .failed(.retired):
            // Only the Gemini collector reports this today
            // (`CollectorError.retired(.geminiCLIPersonalAccounts)`), so the
            // text names Gemini CLI and its replacement outright. A second
            // producer needs its own text here, not this one.
            //
            // Before this case existed the same response arrived as a 403, then
            // filed under `.auth`, whose advice is to reconnect: the one thing
            // that cannot help.
            return .init(
                label: L10n.collectorStatus.retiredForPersonalAccounts,
                nextStep: L10n.collectorStatus.geminiCLIRetiredHint,
                severity: .attention
            )

        case .failed(.permission), .notReady(.folderAccess):
            // One tap away — the folder-access grant. Must not be buried.
            // `.folderAccess` (1.65): the App Store build knows before it runs
            // that nobody granted the tool's folder. It used to read "Not set
            // up".
            return .init(
                label: L10n.collectorStatus.accessBlocked,
                nextStep: L10n.collectorStatus.accessBlockedHint,
                severity: .attention
            )

        case .failed(.network):
            return .init(
                label: L10n.collectorStatus.unreachable,
                nextStep: L10n.collectorStatus.unreachableHint,
                severity: .problem
            )

        case .failed(.parse):
            // Ours, not theirs. Telling this user to check their credentials
            // would send them to fix something that is not broken.
            return .init(
                label: L10n.collectorStatus.cannotRead,
                nextStep: L10n.collectorStatus.cannotReadHint,
                severity: .problem
            )

        case .failed(.http):
            return .init(
                label: L10n.collectorStatus.failed,
                nextStep: L10n.collectorStatus.failedHint,
                severity: .problem
            )

        case .failed(.other):
            // Must NOT claim "the provider returned an error" — `.other`
            // includes `invalidURL`, where no request was ever sent. Saying
            // otherwise points the user at an upstream that never heard from
            // us, and at a fault that is on our side.
            return .init(
                label: L10n.collectorStatus.failed,
                nextStep: L10n.collectorStatus.failedOtherHint,
                severity: .problem
            )
        }
    }
}

/// 1.67: what an account's row says about its sign-in, on the Providers tab, on
/// the Overview and in Settings. The card's line above is the provider's
/// (`CollectorOutcomePresentation`), and the most useful of its accounts'.
public enum ProviderAccountRowStatus: Sendable, Equatable {
    case connected
    /// Another Codex account here has this Mac's login.
    case sharedLoginTaken
    /// Codex has to renew its sign-in (`CollectorNotReadyReason.loginExpired`).
    case waitingForCodex
    /// Gemini, with Antigravity alone (`CollectorNotReadyReason.antigravityNotShown`).
    case antigravityNotShown
    /// The same, where the card's button reads them, and where that failed.
    case antigravityWaiting
    case antigravityFailed
    case needsReconnect

    /// - Parameters:
    ///   - isConnected: the account has figures or a credential of its own.
    ///   - loginIsTaken: `ProviderState.codexAccountsWithoutTheLogin` has it.
    ///   - outcome: the provider's (`AppState.collectorOutcomes`).
    public static func of(
        _ kind: ProviderKind,
        isConnected: Bool,
        loginIsTaken: Bool,
        outcome: CollectorOutcome?
    ) -> ProviderAccountRowStatus {
        if kind == .codex {
            // Before `isConnected`: nothing uses a key saved in a Codex account.
            if loginIsTaken { return .sharedLoginTaken }
            if outcome == .notReady(.loginExpired) { return .waitingForCodex }
            // The login works, and it is this account's: the one that had it was
            // switched off a moment ago, and the next refresh brings the limits.
            if outcome == .producedData { return .connected }
        }
        // There is no sign-in to connect again.
        if kind == .gemini, !isConnected {
            switch outcome {
            case .notReady(.antigravityNotShown): return .antigravityNotShown
            case .notReady(.antigravityWaiting): return .antigravityWaiting
            case .notReady(.antigravityFailed): return .antigravityFailed
            default: break
            }
        }
        return isConnected ? .connected : .needsReconnect
    }

    /// What a row that also draws the account's limits (`usage`) says above
    /// them, or in their place. `nil`: the limits say enough. They do not say
    /// that Codex's sign-in waits: the server can still have the last ones.
    public static func line(
        _ kind: ProviderKind,
        usage: ProviderAccountUsage?,
        loginIsTaken: Bool,
        outcome: CollectorOutcome?
    ) -> ProviderAccountRowStatus? {
        let status = of(kind, isConnected: usage != nil, loginIsTaken: loginIsTaken, outcome: outcome)
        return usage != nil && status == .connected ? nil : status
    }

    public var label: String {
        switch self {
        case .connected: return L10n.providers.connected
        case .sharedLoginTaken: return L10n.collectorStatus.sharedLoginTaken
        case .waitingForCodex: return L10n.collectorStatus.waitingFor(ProviderKind.codex.rawValue)
        case .antigravityNotShown: return L10n.collectorStatus.antigravity
        case .antigravityWaiting: return L10n.collectorStatus.antigravityWaiting
        case .antigravityFailed: return L10n.collectorStatus.antigravityFailed
        case .needsReconnect: return L10n.providers.needsReconnect
        }
    }

    /// What the label leaves out, where it needs saying: a second line, or the
    /// tooltip where there is no room for one.
    public var hint: String? {
        switch self {
        case .connected, .needsReconnect: return nil
        case .sharedLoginTaken: return L10n.collectorStatus.sharedLoginTakenCodexHint
        case .waitingForCodex: return L10n.collectorStatus.waitingForCodexHint
        case .antigravityNotShown: return L10n.collectorStatus.antigravityNotShownHint
        case .antigravityWaiting: return L10n.collectorStatus.antigravityWaitingHint
        case .antigravityFailed: return L10n.collectorStatus.antigravityFailedHint
        }
    }
}
