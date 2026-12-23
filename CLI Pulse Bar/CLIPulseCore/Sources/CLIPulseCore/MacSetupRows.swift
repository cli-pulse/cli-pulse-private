#if os(macOS)
import Foundation

/// 1.65 (A3): what still stands between this Mac and its first numbers: up to
/// two of three rows, each with the one button that helps. Pure, and the only
/// place that decides it, so that two screens cannot disagree.
public enum MacSetupChecklist {
    public enum Surface: Equatable, Sendable, CaseIterable {
        case overview, providers, settings
        /// `MacSetupWindow`.
        case window
    }

    public enum ToolProblem: Equatable, Sendable {
        case signedOut
        /// The App Store build, and nobody granted the tool's folder.
        case noAccess
    }

    public enum Row: Equatable, Sendable {
        case folderAccess
        case claudeLogin(declined: Bool)
        case tools([ProviderKind], ToolProblem)
    }

    /// What a step has just settled. The outcomes are still from before it, and
    /// nobody is asked again for what they have just given.
    public enum Settled: Hashable, Sendable {
        case folders, claudeLogin

        /// 1.65: the tools whose rows it keeps away, so the tools a collector
        /// pass must have looked at before those rows may come back.
        var tools: [ProviderKind] {
            switch self {
            case .folders: return [.codex, .gemini]
            case .claudeLogin: return [.claude]
            }
        }
    }

    public struct Inputs: Equatable, Sendable {
        /// Signed in or in local mode, not Demo, and the scan is allowed.
        public var mayReadThisMac: Bool
        /// `AppState.needsScannerFolderAccess`: sandboxed, and no grant opens
        /// any log folder.
        public var lacksEveryLogFolder: Bool
        public var outcomes: [ProviderKind: CollectorOutcome]
        public var enabledKinds: Set<ProviderKind>
        /// Enabled providers with a row, so with a card on the Providers tab.
        public var shownKinds: Set<ProviderKind>
        /// `shownKinds` without the quotas nobody measured
        /// (`ProviderUsage.isPlaceholderQuota`) and, since 1.67, the cards kept
        /// for their reason with no figures (`CollectorOutcome.keepsTheCard`).
        public var measuredKinds: Set<ProviderKind>
        public var scanFoundUsage: Bool
        /// `PrivacySettings.skipsClaudeKeychainOnItsOwn`.
        public var skipsClaudeKeychain: Bool
        /// `MacSetupController.settled`.
        public var settled: Set<Settled>

        public init(
            mayReadThisMac: Bool,
            lacksEveryLogFolder: Bool = false,
            outcomes: [ProviderKind: CollectorOutcome] = [:],
            enabledKinds: Set<ProviderKind> = [],
            shownKinds: Set<ProviderKind> = [],
            measuredKinds: Set<ProviderKind>? = nil,
            scanFoundUsage: Bool = false,
            skipsClaudeKeychain: Bool = false,
            settled: Set<Settled> = []
        ) {
            self.mayReadThisMac = mayReadThisMac
            self.lacksEveryLogFolder = lacksEveryLogFolder
            self.outcomes = outcomes
            self.enabledKinds = enabledKinds
            self.shownKinds = shownKinds
            self.measuredKinds = measuredKinds ?? shownKinds
            self.scanFoundUsage = scanFoundUsage
            self.skipsClaudeKeychain = skipsClaudeKeychain
            self.settled = settled
        }
    }

    public static func rows(_ inputs: Inputs, on surface: Surface) -> [Row] {
        guard inputs.mayReadThisMac else { return [] }
        var rows: [Row] = []
        if inputs.lacksEveryLogFolder { rows.append(.folderAccess) }
        if let declined = claudeLoginDeclined(inputs),
           // That card says it, with the same button.
           !(surface == .providers && inputs.shownKinds.contains(.claude)) {
            rows.append(.claudeLogin(declined: declined))
        }
        // Only while there is nothing at all to show: someone with data is not
        // told to sign in to a tool they do not use. Nor right after a grant: what
        // is known of these tools is from before it.
        if !inputs.lacksEveryLogFolder, !inputs.settled.contains(.folders),
           inputs.measuredKinds.isEmpty, !inputs.scanFoundUsage {
            // The folder also helps a tool that is signed out, so it goes first.
            let noAccess = tools([.codex, .gemini], .folderAccess, inputs)
            // Not Gemini: Google ended its CLI for personal accounts, and for
            // them signing in again ends in the same place.
            let signedOut = tools([.codex], .missingCredentials, inputs)
            if !noAccess.isEmpty {
                rows.append(.tools(noAccess, .noAccess))
            } else if !signedOut.isEmpty {
                rows.append(.tools(signedOut, .signedOut))
            }
        }
        return rows
    }

    /// Whether "Connect Claude Code" is what Claude needs, and then whether
    /// macOS was told no before. nil when it is not. The card's row and the
    /// button on the Claude card of the Providers tab both ask this, so that
    /// neither offers a dialog the user has ruled out.
    public static func claudeLoginDeclined(_ inputs: Inputs) -> Bool? {
        guard inputs.mayReadThisMac, inputs.enabledKinds.contains(.claude), !inputs.skipsClaudeKeychain,
              !inputs.settled.contains(.claudeLogin),
              case .notReady(let reason)? = inputs.outcomes[.claude]
        else { return nil }
        switch reason {
        case .keychainApprovalNeeded: return false
        case .keychainDenied: return true
        default: return nil
        }
    }

    private static func tools(
        _ kinds: [ProviderKind], _ reason: CollectorNotReadyReason, _ inputs: Inputs
    ) -> [ProviderKind] {
        kinds.filter { inputs.enabledKinds.contains($0) && inputs.outcomes[$0] == .notReady(reason) }
    }
}

/// What `MacSetupWindow` draws.
public enum MacSetupWindowPhase: Equatable, Sendable {
    /// A step is running.
    case working
    case rows
    /// No rows, and the refresh a step started has not finished.
    case checking
    /// No rows, and the last click did not work out: its message, nothing more.
    case answered
    /// No rows, and the tools were looked at after the last step.
    case done
    /// No rows, and nobody looked: the refresh timed out, or this Mac is
    /// offline. Not a success.
    case unchecked
    /// This Mac may not be read (signed out, "Not now", Demo): the window has
    /// no subject and closes.
    case closed

    public static func of(
        mayReadThisMac: Bool,
        step: MacSetupController.Step?,
        hasRows: Bool,
        isFollowingUp: Bool,
        message: MacSetupController.Message?,
        toolsWereChecked: Bool
    ) -> MacSetupWindowPhase {
        if step != nil { return .working }
        guard mayReadThisMac else { return .closed }
        if hasRows { return .rows }
        if isFollowingUp { return .checking }
        if let message, !message.isSuccess, !message.needsItsRow { return .answered }
        return toolsWereChecked ? .done : .unchecked
    }
}

extension AppState {
    /// Whether CLI Pulse may read this Mac's logs now: signed in or in local
    /// mode, reading them not declined, and not in Demo.
    public var mayReadThisMac: Bool {
        !isDemoMode && (isAuthenticated || isLocalMode) && mayScanThisMac
    }

    /// Reads published values only: no bookmark, no keychain. `settled` is the
    /// app's one controller's, unless the caller has another.
    public func setupInputs(
        privacy: PrivacySettings = .shared, settled: Set<MacSetupChecklist.Settled>? = nil
    ) -> MacSetupChecklist.Inputs {
        let enabled = Set(providerConfigs.filter(\.isEnabled).map(\.kind))
        return MacSetupChecklist.Inputs(
            mayReadThisMac: mayReadThisMac,
            lacksEveryLogFolder: needsScannerFolderAccess,
            outcomes: collectorOutcomes,
            enabledKinds: enabled,
            shownKinds: enabled.intersection(providers.compactMap { ProviderKind(rawValue: $0.provider) }),
            measuredKinds: enabled.intersection(
                providers.filter { !$0.isPlaceholderQuota && !isOnlyKept($0) }
                    .compactMap { ProviderKind(rawValue: $0.provider) }),
            scanFoundUsage: !(costUsageScanResult?.entries.isEmpty ?? true),
            skipsClaudeKeychain: privacy.skipsClaudeKeychainOnItsOwn,
            settled: settled ?? MacSetupController.shared.settled)
    }

    /// A row that is there for its card's reason alone, with no figures on it.
    private func isOnlyKept(_ row: ProviderUsage) -> Bool {
        row.providerKind.flatMap { collectorOutcomes[$0] }?.keepsTheCard == true
            && row.quota == nil && row.tiers.isEmpty && row.today_usage == 0 && row.week_usage == 0
    }

    /// The rows `surface` draws now. The view observes `AppState`,
    /// `ProviderState`, `AuthState`, `PrivacySettings` and `MacSetupController`.
    public func setupRows(
        on surface: MacSetupChecklist.Surface, privacy: PrivacySettings = .shared,
        settled: Set<MacSetupChecklist.Settled>? = nil
    ) -> [MacSetupChecklist.Row] {
        MacSetupChecklist.rows(setupInputs(privacy: privacy, settled: settled), on: surface)
    }

    /// Whether `LocalScanDeclinedCard` is drawn, on the Overview and in
    /// Settings. "Finish setup" has no rows then.
    public var showsLocalScanDeclined: Bool {
        LocalCollectionPolicy.showsDeclinedCard(
            isAuthenticated: isAuthenticated, isLocalMode: isLocalMode,
            isDemoMode: isDemoMode, consent: localScanConsent)
    }
}
#endif
