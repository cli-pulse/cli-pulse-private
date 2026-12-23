#if os(macOS)
import UserNotifications

/// Whether macOS lets CLI Pulse notify, for Settings › Notifications (1.67).
@MainActor
public enum MacNotificationPermission {
    /// What macOS says now. nil: it has not asked the user yet, or a test run.
    public static func current() async -> Bool? {
        guard let center = LiveMacNotices.center else { return nil }
        return allowed(await center.notificationSettings().authorizationStatus)
    }

    /// Asks the user if macOS has not yet; it shows its question once.
    /// Afterwards this only says what they answered.
    public static func ask() async -> Bool? {
        if await current() == nil {
            _ = try? await LiveMacNotices.center?.requestAuthorization(options: [.alert, .sound])
        }
        return await current()
    }

    nonisolated static func allowed(_ status: UNAuthorizationStatus) -> Bool? {
        switch status {
        case .notDetermined: return nil
        case .denied: return false
        default: return true
        }
    }
}
#endif
