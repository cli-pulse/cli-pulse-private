#if os(macOS)
import UserNotifications

/// Whether macOS lets CLI Pulse notify, for Settings › Notifications (1.67)
/// and Overview (1.68).
@MainActor
public enum MacNotificationPermission {
    public enum Answer: Equatable, Sendable {
        /// macOS has not asked the user yet, and shows nothing until it has.
        case neverAsked
        case denied
        case allowed
    }

    /// What macOS says now. nil: a test run.
    public static func current() async -> Answer? {
        guard let center = LiveMacNotices.center else { return nil }
        return answer(await center.notificationSettings().authorizationStatus)
    }

    /// Asks the user if macOS has not yet; it shows its question once.
    /// Afterwards this only says what they answered.
    public static func ask() async -> Answer? {
        if await current() == .neverAsked {
            _ = try? await LiveMacNotices.center?.requestAuthorization(options: [.alert, .sound])
        }
        return await current()
    }

    nonisolated static func answer(_ status: UNAuthorizationStatus) -> Answer {
        switch status {
        case .notDetermined: return .neverAsked
        case .denied: return .denied
        default: return .allowed
        }
    }
}

extension AppState {
    /// What macOS says now. nil also in the offscreen renders, whose own app
    /// was never asked.
    public func notificationAnswer() async -> MacNotificationPermission.Answer? {
        guard runtimeEnvironment.capabilities.allowsLiveCollection else { return nil }
        return await MacNotificationPermission.current()
    }

    /// Whether to say that macOS never asked, with a button that has it ask
    /// (1.68): who neither opened Alerts nor turned a switch on has "Desktop
    /// notifications" on and gets none.
    public func offersToAsk(_ answer: MacNotificationPermission.Answer?) -> Bool {
        answer == .neverAsked && notificationsEnabled && mayAskToNotify && !isDemoMode
    }
}
#endif
