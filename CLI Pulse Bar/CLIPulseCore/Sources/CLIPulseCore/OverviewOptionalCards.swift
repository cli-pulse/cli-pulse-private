import Foundation

// The Overview's two optional cards, Top Projects and Risk Signals: when they
// draw, and where their rows come from. One rule for the Mac, iPhone and Watch
// Overviews, and one path for Demo and a real account.
//
// Every App Store screenshot is drawn from Demo, and Demo used to fill both
// cards (three projects; a low-quota and a device-offline signal) while no real
// account could see either: nothing fills `top_projects`, and the only risk
// signal anything raises is "No AI tools detected". So each localized set sold
// two cards no customer had. Demo now leaves `top_projects` empty, as every
// real producer does, and takes its risk signals from the local refresh's
// producer with its own facts; the cards follow the rule below, so they hide
// in Demo exactly as they do for everyone else.

public extension DashboardSummary {
    /// The iPhone's and Watch's Top Projects card draws only with projects to
    /// list. Nothing fills `top_projects`: the cloud's `dashboard_summary` has
    /// no project column (`APIClient.dashboardSummary(from:)`), and the local
    /// refresh leaves it empty (`DataRefreshManager`). Until 1.55 the card
    /// drew anyway, telling everyone "No projects tracked yet". Since 1.58 the
    /// Mac's card reads this Mac's own session-log scan instead
    /// (`CostUsageScanResult.projects`, `ProjectUsageList`), which never
    /// leaves the Mac.
    var showsTopProjectsCard: Bool { !top_projects.isEmpty }

    /// The Risk Signals card draws only with a signal to show.
    var showsRiskSignalsCard: Bool { !risk_signals.isEmpty }
}

/// The risk signals a real account can see. They are display text that
/// `RiskSignalsList` shows verbatim, held in memory and never synced, so they
/// are resolved here in the active language.
public enum DashboardRiskSignals {
    /// The local refresh's only signal: "No AI tools detected", when neither
    /// the session scan nor any provider found anything. The cloud dashboard
    /// sends none. Demo calls this with its own sessions and providers, so it
    /// raises exactly what an account in its state would.
    ///
    /// v1.59 (59-15 F4): not while this Mac's log scan read rows, and not
    /// while the App Store build may not read one of the two log providers'
    /// folders (`needsFolderAccess`; 1.65: either one, while the folder-access
    /// banner needs both). Both used to raise it: without the grant it told the
    /// user to start a coding session when what was missing was the grant, and
    /// beside a cost read from the logs it contradicted the figure above it.
    public static func local(
        foundSessions: Bool,
        foundProviderData: Bool,
        foundScanRows: Bool,
        needsFolderAccess: Bool
    ) -> [String] {
        foundSessions || foundProviderData || foundScanRows || needsFolderAccess
            ? [] : [L10n.dashboard.noAiToolsDetected]
    }
}
