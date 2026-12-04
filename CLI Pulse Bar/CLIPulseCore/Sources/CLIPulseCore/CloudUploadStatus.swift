import Combine
import Foundation

// 1.60: "Last cloud upload" on the Mac (Settings › General › Connection).
//
// 59-01 found that a Mac could stop uploading for weeks and nothing on it
// would say so: a failed upload left a log line (`UploadOutcome`) and, after
// three in a row, a Sentry event, but nothing on screen. This keeps two
// facts from those outcomes and shows them where the connection's status
// already is: when this Mac's last upload reached the account, and whether
// the last attempt since then failed (and the HTTP status it got, if any).
//
// 1.65 (A4): two more. When a quota last reached the account, because an
// account that only gets quotas from this Mac is synced too; and, when the last
// refresh that ran to its end sent nothing, why. The account's badge in Settings
// reads them as well (`AccountSyncBadge`).
//
// Only times, reason tokens from a closed set and an HTTP status are kept, in
// this Mac's defaults. Nothing from the user's data.

/// The upload status as it is kept and shown.
public struct CloudUploadStatus: Equatable, Sendable {
    /// When the rows last reached the server.
    public var lastSuccess: Date?
    /// The last failed attempt, if it came after the last success.
    public var lastFailure: Failure?
    /// When a provider's quota last reached the account. It has an upload of its
    /// own, which can succeed while there is no daily usage to send.
    public var lastQuotaSuccess: Date?
    /// Why the last refresh that ran to its end sent nothing: one of
    /// `shownIdleReasons`, nil for any other, and when something was sent.
    public var lastIdle: UploadOutcome.Reason?

    /// The reasons the person can do something about, or wants to know. The
    /// others are not a Mac's that is signed in and reads its logs.
    public static let shownIdleReasons: [UploadOutcome.Reason] = [
        .folderAccessMissing, .scanEmpty, .consentDeclined,
    ]

    public struct Failure: Equatable, Sendable {
        public var at: Date
        public var reason: UploadOutcome.Reason
        public var status: Int?
    }

    public init(
        lastSuccess: Date? = nil, lastFailure: Failure? = nil,
        lastQuotaSuccess: Date? = nil, lastIdle: UploadOutcome.Reason? = nil
    ) {
        self.lastSuccess = lastSuccess
        self.lastFailure = lastFailure
        self.lastQuotaSuccess = lastQuotaSuccess
        self.lastIdle = lastIdle
    }

    /// Something from this Mac has reached the account: days of usage or a
    /// quota.
    public var hasUploaded: Bool { lastSuccess != nil || lastQuotaSuccess != nil }

    /// The status after `outcome`, at `now`.
    ///   * A success sets the time and clears the failure.
    ///   * A failure is kept until the next success, or until a refresh ends
    ///     with nothing to try. A refresh stuck in flight keeps the time it was
    ///     first found stuck, not the latest check's.
    ///   * A refresh that ran to its end with nothing to send ("Not now", no
    ///     scan, nothing new: `finished`) clears the failure as the tracker's
    ///     count of failures in a row does: the Mac no longer tries, so "the
    ///     last attempt failed" would stay on screen for good. 1.65: why there
    ///     was nothing is kept (`lastIdle`), unless `quotaUploaded`: the same
    ///     refresh sent a quota, and "Nothing to upload" would be false.
    ///   * One that did not conclude (offline, a refresh still running,
    ///     replaced: `inconclusive`) changes nothing.
    public func recording(_ outcome: UploadOutcome, at now: Date, quotaUploaded: Bool = false) -> CloudUploadStatus {
        var next = self
        switch outcome.kind {
        case .success:
            next.lastSuccess = now
            next.lastFailure = nil
            next.lastIdle = nil
        case .failure:
            next.lastIdle = nil
            if outcome.reason == .refreshStuck, lastFailure?.reason == .refreshStuck { break }
            next.lastFailure = Failure(at: now, reason: outcome.reason, status: outcome.status)
        case .finished:
            next.lastFailure = nil
            next.lastIdle = !quotaUploaded && Self.shownIdleReasons.contains(outcome.reason) ? outcome.reason : nil
        case .inconclusive:
            break
        }
        return next
    }

    // MARK: - What the row says

    /// The row's value: when the last upload reached the account ("5m ago"),
    /// or "Not yet". The daily usage's time, as since 1.60: a Mac whose days stop
    /// arriving must show it. 1.65: a quota's while no days ever have, or the row
    /// would say "Not yet" under a badge that says "Synced".
    public func lastUploadText(now: Date) -> String {
        (lastSuccess ?? lastQuotaSuccess).map { RelativeTime.format(min($0, now), now: now) }
            ?? L10n.settings.lastUploadNever
    }

    /// The line under it when the last attempt failed, else nil.
    public func failureText(now: Date) -> String? {
        guard let lastFailure else { return nil }
        // Never "in 5m": a clock set back makes a past time look ahead.
        let when = RelativeTime.format(min(lastFailure.at, now), now: now)
        if let status = lastFailure.status {
            return L10n.settings.lastUploadFailedHTTP(status, when)
        }
        return L10n.settings.lastUploadFailed(when)
    }

    /// 1.65: the quiet line under it when there was nothing to send, else nil.
    /// A failure is said instead.
    public var idleText: String? {
        guard lastFailure == nil else { return nil }
        switch lastIdle {
        case .folderAccessMissing?: return L10n.settings.uploadWaitingAccess
        case .scanEmpty?: return L10n.settings.uploadNothingFound
        case .consentDeclined?: return L10n.localScanConsent.declinedTitle
        default: return nil
        }
    }

    /// The status as the row says it now. "Local scan is off" is the last
    /// refresh's, and false as soon as the person has turned the scan on: the
    /// next one can take minutes, or never conclude while the Mac is offline.
    public func shown(mayScan: Bool) -> CloudUploadStatus {
        var shown = self
        if mayScan, lastIdle == .consentDeclined { shown.lastIdle = nil }
        return shown
    }

    /// `idleText` is the one that a folder grant answers.
    public var asksForFolder: Bool { lastFailure == nil && lastIdle == .folderAccessMissing }
}

/// 1.65 (A4): the account card's badge on the Mac, by the rule the iPhone has
/// (`OverviewSyncSetup.SyncStatus`). Synced: something from this Mac has reached
/// the account, whether the Mac is paired or not. Connected: it is paired, and
/// nothing has arrived yet. Not synced: neither.
///
/// Up to 1.64 it was green for a paired Mac that had sent nothing, and "Not
/// Synced" for one that uploads at every refresh without being paired.
public enum AccountSyncBadge: Equatable, Sendable {
    case synced, connected, notSynced

    /// - Parameters:
    ///   - isThisMacSyncing: `AuthState.isThisMacSyncing`.
    ///   - hasUploaded: `CloudUploadStatus.hasUploaded`.
    public static func of(isThisMacSyncing: Bool, hasUploaded: Bool) -> AccountSyncBadge {
        if hasUploaded { return .synced }
        return isThisMacSyncing ? .connected : .notSynced
    }

    public var text: String {
        switch self {
        case .synced: return L10n.settings.paired
        case .connected: return L10n.settings.connected
        case .notSynced: return L10n.settings.notPaired
        }
    }
}

/// Keeps `CloudUploadStatus` in this Mac's defaults and publishes it to the
/// Settings row. `UploadOutcomeTracker` records into it.
@MainActor
public final class CloudUploadStatusStore: ObservableObject {
    public static let shared = CloudUploadStatusStore()

    /// `cli_pulse_` keeps them across a move from the App Store build to the
    /// Developer ID one (`UnsandboxedDataMigration.appOwnedKeyPrefixes`).
    static let successKey = "cli_pulse_upload_last_success"
    static let failureAtKey = "cli_pulse_upload_last_failure_at"
    static let failureReasonKey = "cli_pulse_upload_last_failure_reason"
    static let failureStatusKey = "cli_pulse_upload_last_failure_status"
    static let quotaSuccessKey = "cli_pulse_upload_last_quota_success"
    static let idleReasonKey = "cli_pulse_upload_last_idle_reason"

    @Published public private(set) var status: CloudUploadStatus
    /// Bumped by `reset()`. A refresh notes it as it starts, and an outcome
    /// it records afterwards counts only if it has not changed: an upload
    /// that finished after a sign-out, or after a switch of account, is the
    /// previous account's. Not kept across launches.
    public private(set) var generation = 0
    /// A quota reached the account since a refresh last concluded: in the one
    /// that is about to.
    private var quotaUploadedSinceOutcome = false
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.status = Self.load(from: defaults)
    }

    func record(_ outcome: UploadOutcome, at now: Date, generation: Int? = nil) {
        guard generation == nil || generation == self.generation else { return }
        let next = status.recording(outcome, at: now, quotaUploaded: quotaUploadedSinceOutcome)
        // A refresh skipped behind the one that is uploading says nothing
        // about it.
        if outcome.kind != .inconclusive { quotaUploadedSinceOutcome = false }
        keep(next)
    }

    /// 1.65: a provider's quota reached the account. Before the refresh that
    /// sent it records its outcome.
    func recordQuotaUpload(at now: Date, generation: Int) {
        guard generation == self.generation else { return }
        quotaUploadedSinceOutcome = true
        var next = status
        next.lastQuotaSuccess = now
        keep(next)
    }

    private func keep(_ next: CloudUploadStatus) {
        guard next != status else { return }
        status = next
        Self.save(next, to: defaults)
    }

    /// Forgets it all, for the next account: a sign-out or a switch of account.
    public func reset() {
        generation += 1
        quotaUploadedSinceOutcome = false
        status = CloudUploadStatus()
        Self.save(status, to: defaults)
    }

    static func load(from defaults: UserDefaults) -> CloudUploadStatus {
        var status = CloudUploadStatus()
        if let success = defaults.object(forKey: successKey) as? Double {
            status.lastSuccess = Date(timeIntervalSince1970: success)
        }
        if let at = defaults.object(forKey: failureAtKey) as? Double,
           let token = defaults.string(forKey: failureReasonKey),
           let reason = UploadOutcome.Reason(rawValue: token) {
            status.lastFailure = .init(
                at: Date(timeIntervalSince1970: at),
                reason: reason,
                status: defaults.object(forKey: failureStatusKey) as? Int)
        }
        if let quota = defaults.object(forKey: quotaSuccessKey) as? Double {
            status.lastQuotaSuccess = Date(timeIntervalSince1970: quota)
        }
        if let idle = defaults.string(forKey: idleReasonKey).flatMap(UploadOutcome.Reason.init(rawValue:)),
           CloudUploadStatus.shownIdleReasons.contains(idle) {
            status.lastIdle = idle
        }
        return status
    }

    static func save(_ status: CloudUploadStatus, to defaults: UserDefaults) {
        if let success = status.lastSuccess {
            defaults.set(success.timeIntervalSince1970, forKey: successKey)
        } else {
            defaults.removeObject(forKey: successKey)
        }
        if let failure = status.lastFailure {
            defaults.set(failure.at.timeIntervalSince1970, forKey: failureAtKey)
            defaults.set(failure.reason.rawValue, forKey: failureReasonKey)
            if let code = failure.status {
                defaults.set(code, forKey: failureStatusKey)
            } else {
                defaults.removeObject(forKey: failureStatusKey)
            }
        } else {
            for key in [failureAtKey, failureReasonKey, failureStatusKey] { defaults.removeObject(forKey: key) }
        }
        if let quota = status.lastQuotaSuccess {
            defaults.set(quota.timeIntervalSince1970, forKey: quotaSuccessKey)
        } else {
            defaults.removeObject(forKey: quotaSuccessKey)
        }
        if let idle = status.lastIdle {
            defaults.set(idle.rawValue, forKey: idleReasonKey)
        } else {
            defaults.removeObject(forKey: idleReasonKey)
        }
    }
}
