import UIKit
import UserNotifications
import CLIPulseCore
import os

private let pushLogger = Logger(subsystem: "com.clipulse", category: "iOSPush")

/// SwiftUI `@UIApplicationDelegateAdaptor` for the iOS app. Owns the APNs
/// registration handshake and the foreground / tap routing for notifications.
///
/// It used to say "Remote Approvals push notifications". That description
/// invited deleting this class along with the retired session plane, which
/// would have been wrong: `DataRefreshManager.sendNotification(for:)` schedules
/// LOCAL notifications for ALERTS with no `#if os()` guard, so alert banners
/// and alert taps land here too. Alerts are live — 2302 rows across 44 users.
///
/// 1.67: and it answers our server's silent push, which lets the widgets update
/// while the app is closed.
///
/// Why this file exists at all (the iOS app is otherwise pure SwiftUI):
/// SwiftUI has no first-class hook for
/// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
/// The only supported route is a thin AppDelegate adaptor.
///
/// The class is iOS-only — UIKit is not available on watchOS targets, so
/// it lives in `CLI Pulse Bar iOS/` (the iOS app target's source dir),
/// not in CLIPulseCore.
final class iOSAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    /// Handed to us by the SwiftUI App on launch so we can route
    /// notification taps + sync the device token through DataRefreshManager.
    static weak var sharedAppState: AppState?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Take over notification delivery callbacks from the OS.
        UNUserNotificationCenter.current().delegate = self

        // v1.21 M4: force APNs token reconciliation on every cold launch.
        // iOS only fires didRegisterForRemoteNotificationsWithDeviceToken
        // when the token actually changes — but if the token rotated
        // while the app was uninstalled (or the user reinstalled, or
        // the device rebooted in a way that invalidated the token),
        // the server's stored copy can be stale until the next change
        // event the OS happens to deliver. Calling this on launch is
        // cheap (no-op when nothing's changed), and the resulting
        // didRegister callback writes through to the server. Pre-auth
        // launches stash the token in `pendingPushTokenRegistration`
        // which `flushPendingPushTokenIfAvailable` replays on sign-in.
        //
        // No authorization check here: `registerForRemoteNotifications`
        // is a local OS call; the OS itself decides whether to actually
        // produce a token based on the user's notification settings.
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            // Only register if the user already authorized (or pre-auth
            // provisional). On `.denied` / `.notDetermined` we skip — the
            // permission-grant flow in `requestNotificationPermission`
            // will trigger the first registration at the right product
            // moment.
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async {
                    application.registerForRemoteNotifications()
                }
            case .denied, .notDetermined:
                break
            @unknown default:
                break
            }
        }
        return true
    }

    // ── APNs registration ──────────────────────────────────────

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = PushTokenSync.formatToken(deviceToken)
        pushLogger.info("APNs registration succeeded (\(hex.count, privacy: .public) hex chars)")
        guard let state = Self.sharedAppState else {
            // First-launch race: AppState not wired yet. APNs will
            // re-deliver on next launch via the cached token.
            return
        }
        let bundleId = Bundle.main.bundleIdentifier ?? "yyh.CLI-Pulse-iOS"
        state.syncPushToken(
            token: hex,
            platform: PushTokenSync.platformIdentifier(forUIKit: true),
            bundleId: bundleId
        )
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Common failure modes:
        //   * App is signed without `aps-environment` entitlement (Debug
        //     build before user enables Push Notifications capability)
        //   * Simulator with no Apple ID configured
        //   * Network failure during initial APNs registration
        // Logged at INFO because it's expected on most dev installs.
        pushLogger.info("APNs registration failed: \(error.localizedDescription, privacy: .public)")
    }

    // ── Silent push ────────────────────────────────────────────

    /// 1.67: our server's request to update the widgets, with nothing to show
    /// (`AppState.answerWidgetPush`). iOS decides whether and when it arrives.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        // In front, the app's own refresh loop does this.
        guard application.applicationState == .background,
              WidgetRefreshPush.isOne(userInfo),
              let state = Self.sharedAppState else { return .noData }
        switch await state.answerWidgetPush() {
        case .updated: return .newData
        case .nothingToDo: return .noData
        case .failed: return .failed
        }
    }

    // ── Foreground display ─────────────────────────────────────

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show banner even if app is in foreground — the user may be on
        // a different tab and miss the active-polling refresh otherwise.
        completionHandler([.banner, .sound, .list])
    }

    // ── Tap routing ────────────────────────────────────────────

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // This routed to `.settings` because that tab housed the
        // always-visible "Pending Approvals" NavigationLink. PR #501 deleted
        // that link, so the destination outlived its reason — tapping an alert
        // notification landed the user on Settings, which has nothing to do
        // with alerts (`grep -c Approvals iOSSettingsTab.swift` is now 0).
        //
        // Alert notifications are the only kind that can arrive now, so route
        // to the tab that shows them.
        Task { @MainActor in
            guard let state = Self.sharedAppState else {
                completionHandler()
                return
            }
            state.selectedTab = .alerts
            completionHandler()
        }
    }
}
