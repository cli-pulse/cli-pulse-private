import Foundation

/// 1.67: the silent push our server sends an iPhone so that its widgets can
/// update while the app is closed. Up to 1.66 nothing received it.
///
/// An iPhone that never allowed notifications gets none: the app registers for
/// pushes only with that permission. Otherwise iOS decides whether and when one
/// arrives: never after a force quit or with Background App Refresh off, seldom
/// in Low Power Mode. No text may promise how often the widgets update.
///
/// While the iPhone is locked (`isProtectedDataAvailable`) it does nothing: a
/// launch cannot read its session then, and an app already running could not
/// store a renewed one.
public enum WidgetRefreshPush {
    public enum Outcome: Equatable, Sendable {
        /// New figures came, and the widgets have them.
        case updated
        /// Locked, signed out, in Demo, or refreshed a moment ago.
        case nothingToDo
        case failed
    }

    /// iOS gives the app about 30 s for a push.
    public static let limit: TimeInterval = 25

    /// Figures younger than this are not fetched again.
    static let recent: TimeInterval = 5 * 60

    /// `content-available`, and nothing to show.
    public static func isOne(_ userInfo: [AnyHashable: Any]) -> Bool {
        let aps = userInfo["aps"] as? [String: Any]
        return (aps?["content-available"] as? NSNumber)?.intValue == 1 && aps?["alert"] == nil
    }

    /// Bound for the refresh of a session restore that a push waited for
    /// (`AppState.pushWaitsForRestore`).
    @TaskLocal static var waitedForRestore = false
}

extension AppState {
    /// Brings the account's figures and gives them to the widgets, in at most
    /// `limit` seconds. No alert is announced on the way, nor by what the push
    /// waited for in vain: the next refresh does that (`mayAnnounceAlerts`).
    public func answerWidgetPush(
        atMost limit: TimeInterval = WidgetRefreshPush.limit
    ) async -> WidgetRefreshPush.Outcome {
        // Locked: asked before `refreshAll()`, which would leave the unlock a
        // refresh to run that nobody asked for.
        guard !answersWidgetPush, !isDemoMode, isProtectedDataAvailable() else { return .nothingToDo }
        answersWidgetPush = true
        defer { answersWidgetPush = false }
        let before = lastRefresh
        let work = Task { await refreshForWidgetPush() }
        let answer = await waitForValue(of: work, atMost: limit)
        if answer == nil {
            // Out of time. A refresh of `work`'s own stops before it commits.
            // Any other goes on, and is the one to keep quiet if no figures came.
            work.cancel()
            if lastRefresh == before { refreshThatOutlivedPush = dataRefreshManager.loadingOwner }
        }
        // iOS may suspend the app at the answer, so what a refresh gave the
        // widgets, or a sign-out took from them, is written first.
        await withCheckedContinuation { written in
            Self.widgetWriteQueue.async { written.resume() }
        }
        // Also out of time: a refresh that committed has published
        // (`completeRefresh`), whatever is still being read after it.
        return isAuthenticated && lastRefresh != before ? .updated : answer ?? .failed
    }

    /// Whether the refresh that asks may announce new alerts. One that runs for
    /// a push may not, also when it ends after the answer: nobody asked for it,
    /// and the app is in the background. Any other may, whatever became of that one.
    var mayAnnounceAlerts: Bool {
        guard !answersWidgetPush, !WidgetRefreshPush.waitedForRestore else { return false }
        return refreshThatOutlivedPush == nil || refreshThatOutlivedPush != dataRefreshManager.loadingOwner
    }

    /// The answer when no new figures came: whether any were asked for.
    private func refreshForWidgetPush() async -> WidgetRefreshPush.Outcome {
        // A launch that found the iPhone locked has put its restore off, and a
        // suspended app is not told of the unlock.
        restoreSessionIfIdle()
        while launchRestorePending || sessionRestoresInFlight > 0
            || idleSessionRestoreTask != nil || deferredSessionRestoreInFlight {
            pushWaitsForRestore = true
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return .failed }   // cancelled
        }
        // A restore, as after a background launch, brings a refresh of its own.
        await dataRefreshManager.refreshTask?.value
        guard await waitForCurrentRefresh(), !Task.isCancelled else { return .failed }
        guard isAuthenticated else { return .nothingToDo }
        var answer = WidgetRefreshPush.Outcome.nothingToDo
        let age = lastRefresh.map { Date().timeIntervalSince($0) } ?? .infinity
        if !(0..<WidgetRefreshPush.recent).contains(age) {
            answer = .failed
            await refreshAll()
            // Skipped, if another began meanwhile.
            guard await waitForCurrentRefresh() else { return .failed }
        }
        // Not for the widgets: the app's own screens read these, and cut off by
        // a suspension they would be missing there until the next refresh.
        for read in readsAfterRefresh { await read.value }
        return answer
    }
}
