#if os(macOS)
import AppKit
import SwiftUI
import UserNotifications

/// The Mac's banners that are no alert (`AppState.sendNotification` posts
/// those). A protocol so that tests record them.
@MainActor
protocol MacNotices {
    /// `at`: nil shows it now. The same id replaces the one before.
    func show(id: String, title: String, body: String, at: Date?)
    /// Takes away what was shown and what is still to come.
    func withdraw(_ ids: [String])
    /// The ids Notification Center still has.
    func delivered(prefix: String) async -> Set<String>
    /// The ids still to come, with their times.
    func pending(prefix: String) async -> [String: Date]
}

@MainActor
struct LiveMacNotices: MacNotices {
    /// nil in a test run, where asking for it raises an exception.
    static var center: UNUserNotificationCenter? {
        AppPermissionMigrationChecker.isTestRun ? nil : .current()
    }

    func show(id: String, title: String, body: String, at: Date?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        Self.center?.add(UNNotificationRequest(identifier: id, content: content, trigger: at.map(Self.trigger)))
    }

    /// In UTC: a trip to another time zone must not move it.
    static func trigger(at date: Date) -> UNCalendarNotificationTrigger {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        parts.calendar = calendar
        parts.timeZone = .gmt
        return UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
    }

    func withdraw(_ ids: [String]) {
        guard !ids.isEmpty, let center = Self.center else { return }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func delivered(prefix: String) async -> Set<String> {
        guard let center = Self.center else { return [] }
        return Set(await center.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix(prefix) })
    }

    func pending(prefix: String) async -> [String: Date] {
        guard let center = Self.center else { return [:] }
        let requests = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(prefix) }
        return Dictionary(requests.compactMap { request in
            (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate().map { (request.identifier, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }
}

/// Opens what a banner is about when the user clicks it (1.67). Up to 1.66 a
/// click only brought CLI Pulse to the front, which has no window, and macOS
/// showed no banner while the popover was open.
///
/// An app cannot open its own menu bar popover, so a click opens a window with
/// the same content (`windowID`), or the session notebook's.
@MainActor
public final class MacNotificationRouter: NSObject, ObservableObject {
    public static let shared = MacNotificationRouter()

    /// The window that shows what the popover shows (`Window` in the app).
    public static let windowID = "main"

    enum Destination: Equatable {
        case alerts
        case providers
        /// A session CLI Pulse started, by its id.
        case managedSession(String)
        /// A card of the session notebook, by its id.
        case card(String)
    }

    /// How the ids of the banners start that are no alert; the rest of the
    /// first two is the card's or the session's id. An alert's banner has the
    /// alert's own id.
    static let cardPrefix = "clipulse.session."
    static let approvalPrefix = "clipulse.approval."
    static let quotaResetPrefix = "clipulse.quota-reset."

    static func destination(for identifier: String) -> Destination {
        func rest(after prefix: String) -> String? {
            identifier.hasPrefix(prefix) ? String(identifier.dropFirst(prefix.count)) : nil
        }
        if let card = rest(after: cardPrefix) { return .card(card) }
        if let session = rest(after: approvalPrefix) { return .managedSession(session) }
        if rest(after: quotaResetPrefix) != nil { return .providers }
        return .alerts
    }

    /// Opens a window by its id, and brings the app to the front. The menu bar
    /// label hands it over, which can be after the click that launched the app.
    public var openWindow: ((String) -> Void)? {
        didSet {
            guard openWindow != nil, let click = earlyClick else { return }
            earlyClick = nil
            open(click)
        }
    }
    private var earlyClick: Destination?

    /// The card the notebook's window goes to, until it is there.
    @Published var focusedCard: String?

    /// What the user can have in front of them that a banner would only repeat.
    enum Shown: Equatable {
        /// A card of the session notebook, by its id.
        case card(String)
        /// What Approve and Reject answer, by the approval's id.
        case request(String)
    }

    fileprivate let marks = NSHashTable<OnScreenMark.MarkView>.weakObjects()

    /// Not minimized, on another Space or wholly behind other windows. Tests
    /// replace it: their windows are off screen.
    var isWindowInSight: @MainActor (NSWindow) -> Bool = { $0.isVisible && $0.occlusionState.contains(.visible) }

    /// Whether an open window of the app shows it, not scrolled away. That it
    /// is drawn says nothing: a closed popover keeps its content.
    func isInSight(_ what: Shown) -> Bool {
        marks.allObjects.contains { mark in
            guard mark.shown == what, let window = mark.window, isWindowInSight(window) else { return false }
            // Its middle, so that an edge is not enough. `visibleRect` is never
            // empty here: it reaches beyond a view that doesn't clip. A window's
            // list also reaches under its toolbar.
            let middle = NSPoint(x: mark.bounds.midX, y: mark.bounds.midY)
            return mark.visibleRect.contains(middle)
                && window.contentLayoutRect.contains(mark.convert(middle, to: nil))
        }
    }

    /// The same, while CLI Pulse is the app in front.
    func isSeen(_ what: Shown) -> Bool { SessionBannerPoster.isAppInFront && isInSight(what) }

    private weak var state: AppState?

    /// Before the launch ends, or macOS drops the click that launched the app.
    public func start(state: AppState) {
        self.state = state
        LiveMacNotices.center?.delegate = self
    }

    func open(_ destination: Destination) {
        guard let openWindow else {
            earlyClick = destination
            return
        }
        switch destination {
        case .alerts:
            state?.selectedTab = .alerts
            openWindow(Self.windowID)
        case .providers:
            state?.selectedTab = .providers
            openWindow(Self.windowID)
        case .managedSession(let id):
            state?.selectedTab = .sessions
            state?.selectedManagedSessionID = id
            openWindow(Self.windowID)
            // Its request waits a minute at most, and a Sessions tab that is
            // on screen already asks only every ten seconds.
            Task { [weak state] in
                await state?.refreshLocalSessionControlState()
                await state?.refreshLocalPendingApprovals()
            }
        case .card(let id):
            focusedCard = id
            openWindow(SessionWorkbenchView.windowID)
        }
    }
}

/// Put behind the view that shows it, for `MacNotificationRouter.isSeen`: an
/// `NSView` knows its window, and what a scroll view leaves of it.
struct OnScreenMark: NSViewRepresentable {
    let shown: MacNotificationRouter.Shown
    var router = MacNotificationRouter.shared

    final class MarkView: NSView {
        var shown: MacNotificationRouter.Shown?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> MarkView {
        let view = MarkView()
        view.shown = shown
        router.marks.add(view)
        return view
    }

    func updateNSView(_ view: MarkView, context: Context) { view.shown = shown }
}

extension MacNotificationRouter: UNUserNotificationCenterDelegate {
    /// Also while CLI Pulse is in front, as on the iPhone.
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let isClick = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if isClick { open(Self.destination(for: identifier)) }
            completionHandler()
        }
    }
}
#endif
