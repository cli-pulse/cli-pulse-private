import Foundation
import UserNotifications
import os
// UIApplication.registerForRemoteNotifications lives in UIKit; iOS-only.
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

private let refreshLogger = Logger(subsystem: "com.clipulse", category: "DataRefresh")

@MainActor
internal final class DataRefreshManager {
    struct Context {
        let isAuthenticated: Bool
        let isDemoMode: Bool
        let isPaired: Bool
        let isLoading: Bool
        let notificationsEnabled: Bool
        /// Per-type opt-out for the 5-hour quota alerts. Had NO reader until
        /// 2026-08-31: the Settings toggle and its hint ("Notify when 5-hour
        /// session quota is depleted") were live and persisted, while the
        /// dispatch below consulted only the master switch. Turning it off
        /// changed nothing, so the only way to stop quota banners was to
        /// silence every notification.
        let sessionQuotaNotificationsEnabled: Bool
        let authenticatedUserID: String
        let providerConfigs: [ProviderConfig]
        /// Snapshot of `state.providers` from the END of the previous refresh
        /// cycle. Used by `activeProviderCount` to compute the plan-limit
        /// warning at the START of THIS refresh — i.e. one cycle stale, but
        /// fine because plan-limit gating doesn't need real-time freshness.
        /// (See `activeProviderCount` doc for the dedup rule.)
        let providers: [ProviderUsage]
        // v1.51: `maxDevices` removed. Its only consumer was the
        // "Devices: 4/2" half of `tierLimitWarning`, which warned about a
        // limit nothing enforces. See that function's doc comment.
        let maxProviders: Int
        /// Display-form tier name — "Free", "Pro", "Team" (localized).
        /// Used in the banner copy. NOT the lowercase rawValue, which
        /// would surface as "Over free plan limits" without "CLI
        /// Pulse" context — the original surface that confused
        /// Claude/Codex Pro users into thinking it was about their
        /// provider plan. See `SubscriptionManager.tierName(for:)`.
        let currentTierName: String
        /// PR #18 follow-up: `tierLimitWarning(...)` only fires when
        /// this is `.resolvedConfirmed`. `.unresolved` (race: tier
        /// not checked yet) and `.resolvedDegraded` (server / receipt
        /// validator returned an error category) both suppress the
        /// banner — confirmed-free is the only state that can claim
        /// "Over CLI Pulse Free plan limits."
        let tierResolutionState: TierResolutionState
        /// iter17 (2026-04-29): macOS-only "use local mode" flag — true
        /// when the user explicitly opted into the unauthenticated local
        /// scanner path (`AppState.continueWithoutAccount()`). The
        /// `RefreshRoute` decision in `decideRefreshRoute` reads this to
        /// route unauthenticated macOS users into `refreshLocal` instead
        /// of bailing with no-op. Has no meaning on iOS / Watch.
        let isLocalMode: Bool
        /// v1.50 W-C: the user's answer to "may CLI Pulse read this Mac".
        /// Read by the gate at the top of `refreshLocal`, which runs before
        /// collectors, before the JSONL scan, and before any durable write —
        /// and, since v1.55, by the cloud route before its own local pass.
        let localScanConsent: LocalScanConsent
        /// v1.55: the answer to disclosure v2 — may anything older than the
        /// routine 30 days be read. Decides whether the one-time usage-history
        /// backfill may run (`LocalCollectionPolicy.allowsReadingBeyondRoutineWindow`).
        let localScanConsentV2: LocalScanConsent
        /// 1.67: what the last collector pass that came back said. A refresh
        /// whose own pass misses its deadline has nothing newer to decide by,
        /// and without it a card kept for its reason (`keepsTheCard`) would go
        /// for that refresh.
        var collectorOutcomes: [ProviderKind: CollectorOutcome] = [:]
        /// 1.68: the name this Mac's helper was paired under, which its rows in
        /// the account carry. Nil when it is not paired, and not on a Mac.
        var pairedDeviceName: String? = nil
    }

    struct RefreshPayload {
        let dashboard: DashboardSummary
        let providers: [ProviderUsage]
        let providerAccounts: [ProviderAccountUsage]
        let sessions: [SessionRecord]
        let devices: [DeviceRecord]
        let alerts: [AlertRecord]
        let locallySupplementedProviders: Set<String>
        /// 1.68: those of them the account has no part in: a status alone is
        /// never sent to it, nor is the reason a card has no figures.
        var statusOnlyProviders: Set<String> = []
        let tierLimitWarning: String?
        let lastRefresh: Date
        let isLocalMode: Bool
        let costUsageScanResult: CostUsageScanResult?
    }

    struct Callbacks {
        let isAuthenticated: () -> Bool
        let setLoading: (Bool) -> Void
        let setLastError: (String?) -> Void
        let setServerOnline: (Bool) -> Void
        let applyPayload: (RefreshPayload) -> Void
        let sendNotification: (AlertRecord) -> Void
        /// 1.67: whether this refresh may announce new alerts, asked once they
        /// are known. After a no they are still new to the next refresh.
        var announcesAlerts: () -> Bool = { true }
        let afterRefresh: () -> Void
        let handleTokenExpired: (String) -> Void
        /// v1.9.3: returns the set of alert IDs the user resolved/snoozed
        /// locally so we don't re-fire them.
        let activeSuppressedAlertIDs: () async -> Set<String>
        /// v1.9.4: whether the sandbox keeps the scanner out of every log
        /// folder, so the user must be asked for one. 1.65 (A3): told before
        /// the collector pass (up to 240 s) and, on the cloud route, before
        /// the health check, then again after the scan. It used to come after
        /// the pass, and never on a Mac that was offline.
        let setNeedsFolderAccess: (Bool) async -> Void
        /// 1.65: what this refresh's log scan found, right after it ran and
        /// before the collector outcomes are published; nil when this Mac was
        /// not read ("Not now"). For the status reports only: whether to ask
        /// for a folder is `setNeedsFolderAccess`.
        let setScanVerdict: (LocalScanVerdict?) async -> Void
        /// 1.65 (A3): this Mac's log scan, while the collector pass of the same
        /// refresh still runs, when nothing is on screen yet. Never an empty
        /// one. To show only (`AppState.publishScanFirst`); the payload that
        /// follows has the same scan.
        let publishScanFirst: (CostUsageScanResult) -> Void
        /// v1.44 W3: per-provider outcome of the pass that just ran — including
        /// the providers that never executed (disabled / unsupported / not
        /// ready). Before this the UI could only see results, so those three
        /// were indistinguishable from a collector that ran and failed.
        let setCollectorOutcomes: ([ProviderKind: CollectorOutcome]) -> Void

        /// These callbacks, with `observe` told every `setLoading` first.
        func observingLoading(_ observe: @escaping (Bool) -> Void) -> Callbacks {
            let setLoading = self.setLoading
            return Callbacks(
                isAuthenticated: isAuthenticated,
                setLoading: { isLoading in
                    observe(isLoading)
                    setLoading(isLoading)
                },
                setLastError: setLastError,
                setServerOnline: setServerOnline,
                applyPayload: applyPayload,
                sendNotification: sendNotification,
                announcesAlerts: announcesAlerts,
                afterRefresh: afterRefresh,
                handleTokenExpired: handleTokenExpired,
                activeSuppressedAlertIDs: activeSuppressedAlertIDs,
                setNeedsFolderAccess: setNeedsFolderAccess,
                setScanVerdict: setScanVerdict,
                publishScanFirst: publishScanFirst,
                setCollectorOutcomes: setCollectorOutcomes
            )
        }

        /// 1.64 (SEN-1): these callbacks, with `setLoading` passed on only
        /// when `pass` says yes.
        func passingLoading(only pass: @escaping (Bool) -> Bool) -> Callbacks {
            let setLoading = self.setLoading
            return Callbacks(
                isAuthenticated: isAuthenticated,
                setLoading: { isLoading in
                    if pass(isLoading) { setLoading(isLoading) }
                },
                setLastError: setLastError,
                setServerOnline: setServerOnline,
                applyPayload: applyPayload,
                sendNotification: sendNotification,
                announcesAlerts: announcesAlerts,
                afterRefresh: afterRefresh,
                handleTokenExpired: handleTokenExpired,
                activeSuppressedAlertIDs: activeSuppressedAlertIDs,
                setNeedsFolderAccess: setNeedsFolderAccess,
                setScanVerdict: setScanVerdict,
                publishScanFirst: publishScanFirst,
                setCollectorOutcomes: setCollectorOutcomes
            )
        }
    }

    #if os(macOS)
    /// Narrow runtime seam for the local collector/sync portion of a refresh.
    /// Production uses the live implementation below; focused refresh tests
    /// inject metadata-only results so they never touch Keychain, bookmarks,
    /// process enumeration, user files, or the network beyond their URL stub.
    struct LocalRefreshRuntime: Sendable {
        let prepareCredentials: @MainActor @Sendable () -> Void
        let collectAccountPass:
            @Sendable ([ProviderConfig]) async
                -> AccountCollectorPass
        let readHelperSnapshot:
            @Sendable ([ProviderConfig]) -> HelperCollectorSnapshot
        let scanLocal: @Sendable () async -> LocalScanResult
        let scanCostUsage: @Sendable () async -> CostUsageScanResult
        /// The log providers whose folders this process cannot open
        /// (`CostUsageScanner.logProvidersWithoutUsableFolderAccess`).
        let logProvidersWithoutAccess: @MainActor @Sendable () -> Set<String>
        /// 1.65: this and `syncAccountQuotas` return whether a quota reached
        /// the account (`CloudUploadStatus.lastQuotaSuccess`).
        let syncLegacyQuotas:
            @Sendable (
                _ results: [CollectorResult],
                _ authorizationLease: APIAuthorizationLease
            ) async -> Bool
        /// v1.59 (59-01): returns what happened to the upload, which the
        /// refresh logs (`UploadOutcome`).
        let syncDailyUsage:
            @Sendable (
                _ scanResult: CostUsageScanResult,
                _ authorizationLease: APIAuthorizationLease
            ) async -> UploadOutcome
        let syncAccountQuotas:
            @Sendable (
                _ accounts: [ProviderAccountUsage],
                _ authorizationLease: APIAuthorizationLease
            ) async -> Bool
        /// 1.67: `APIClient.emptyAntigravityLimits`.
        let emptyAntigravityLimits:
            @Sendable (_ authorizationLease: APIAuthorizationLease) async
                -> APIClient.AntigravityRowAnswer
        /// 1.67: whether this is the App Store build, which leaves
        /// Antigravity's limits out of what the account sends.
        let isSandboxed: @Sendable () -> Bool
        /// Folds a successful scan into the two durable local stores — the
        /// usage archive and the Pulse Cat ledger — and, when
        /// `historyReadAllowed`, kicks the one-time backfill over up to a year
        /// of older logs and the Codex history rebuild (v1.56). Fire-and-forget:
        /// the live one hands the work to tasks so a refresh never waits on a
        /// year-long read.
        ///
        /// `authorizationLease` is the refresh's own, nil while signed out. The
        /// rebuild replaces this Mac's older Codex rows in the cloud only with
        /// one, and only in the account it belongs to.
        ///
        /// A seam (v1.55) because the flag it carries is the consent decision,
        /// and a test has to be able to see which answer the refresh acted on
        /// without the refresh writing into the real Application Support of
        /// whoever runs the tests.
        let recordLocalHistory:
            @Sendable (
                _ scanResult: CostUsageScanResult,
                _ historyReadAllowed: Bool,
                _ authorizationLease: APIAuthorizationLease?
            ) -> Void

        /// The collector the main app runs for `config`: the registry's, except
        /// Codex, whose main-app collector also reads the account's limit reset
        /// credits for the card (`CodexCollector.mainApp`), and Gemini, whose
        /// one knows what the user last had read of Antigravity's limits
        /// (`GeminiCollector.mainApp`). The helper login item resolves through
        /// the registry and does neither.
        static func mainAppCollector(for config: ProviderConfig) -> (any ProviderCollector)? {
            if config.kind == .codex { return CodexCollector.mainApp }
            if config.kind == .gemini { return GeminiCollector.mainApp }
            return CollectorRegistry.collectors.first { $0.kind == config.kind }
        }

        static func live(api: APIClient) -> LocalRefreshRuntime {
            LocalRefreshRuntime(
                prepareCredentials: {
                    // 1.64 (SEN-1): not while a keychain dialog is up. This
                    // writes on the main thread. It is another keychain (the
                    // data-protection one), and whether its calls wait for the
                    // dialog too has not been measured. The copy is for the
                    // LoginItem helper, and is written again every refresh.
                    guard !KeychainInteraction.shared.isDialogUp else { return }
                    CredentialBridge.syncCredentialsToAppGroup()
                },
                collectAccountPass: { configs in
                    await DataRefreshManager.runCollectorPass(
                        providerConfigs: configs,
                        collectorResolver: mainAppCollector(for:)
                    )
                },
                readHelperSnapshot: { configs in
                    DataRefreshManager.readHelperCollectorSnapshot(
                        providerConfigs: configs
                    )
                },
                scanLocal: {
                    await Task.detached {
                        LocalScanner.shared.scan()
                    }.value
                },
                scanCostUsage: {
                    await CostUsageScanner.scanAsync()
                },
                logProvidersWithoutAccess: {
                    CostUsageScanner.logProvidersWithoutUsableFolderAccess()
                },
                syncLegacyQuotas: { results, lease in
                    await api.syncProviderQuotas(
                        results,
                        authorizationLease: lease
                    )
                },
                syncDailyUsage: { scanResult, lease in
                    await api.syncDailyUsage(
                        scanResult,
                        authorizationLease: lease
                    )
                },
                syncAccountQuotas: { accounts, lease in
                    await api.syncProviderAccountQuotas(
                        accounts,
                        authorizationLease: lease
                    )
                },
                emptyAntigravityLimits: { lease in
                    await api.emptyAntigravityLimits(
                        authorizationLease: lease
                    )
                },
                isSandboxed: { MASSandboxGate.isSandboxed },
                recordLocalHistory: { scanResult, historyReadAllowed, authorizationLease in
                    Task {
                        await DailyUsageArchiveManager.shared.record(scanResult)
                        await DailyUsageArchiveManager.shared.runBackfillIfNeeded(
                            historyReadAllowed: historyReadAllowed
                        )
                        // v1.56: the older Codex days, counted again by the
                        // current rules; this Mac's cloud rows too while signed
                        // in. The cloud side is built only while its part is
                        // due: building it reads the helper's pairing from the
                        // keychain.
                        var cloud: CodexHistoryCloud?
                        if historyReadAllowed, let authorizationLease,
                           let account = await api.userId,
                           await DailyUsageArchiveManager.shared.codexHistoryCloudIsDue(account: account) {
                            cloud = await api.codexHistoryCloud(
                                authorizationLease: authorizationLease
                            )
                        }
                        await DailyUsageArchiveManager.shared.rebuildCodexHistoryIfNeeded(
                            historyReadAllowed: historyReadAllowed,
                            cloud: cloud
                        )
                    }
                    // v1.42 Pulse Cat M0: the same scan feeds the pet ledger.
                    // Stamped here, at scan completion, so a stale overlapping
                    // refresh can't overwrite a fresher slice (Codex F3).
                    let scanAt = PetLedgerManager.nowMs()
                    Task {
                        await PetLedgerManager.shared.record(
                            scanResult,
                            observedAtUnixMs: scanAt
                        )
                    }
                }
            )
        }
    }
    #endif

    private let api: APIClient
    #if os(macOS)
    private let localRuntime: LocalRefreshRuntime
    /// v1.59 (59-04): this Mac's host name, read off the main thread.
    private let hostIdentity: HostIdentity
    /// v1.59 (59-01): logs each refresh's upload outcome, reports repeated
    /// failures.
    private let uploadOutcomes: UploadOutcomeTracker
    #endif
    /// When the refresh now in flight set `isLoading`, on `uptime`, so a
    /// refresh skipped behind it can say for how long
    /// (`UploadOutcome.refreshInFlight`).
    private var loadingSince: TimeInterval?
    /// The clock `loadingSince` is on: seconds the system has been awake
    /// (`systemUptime`), not wall time. A refresh a lid close catches in
    /// flight is still `isLoading` on wake; on wall time the first tick
    /// after it would count the whole sleep as the refresh's age, and any
    /// sleep of ten minutes or more would read as `refresh_stuck`.
    private let uptime: () -> TimeInterval
    nonisolated static func systemUptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// 1.68: wall time for the quota alerts and what the user does with them.
    /// Tests set it.
    var clock: () -> Date = { Date() }
    private var refreshTimer: Timer?
    /// Internal read for tests: they await the refresh a request started.
    private(set) var refreshTask: Task<Void, Never>?
    /// 1.64 (SEN-1): the refresh that set `isLoading`, by the number it drew
    /// when it did, or nil when none of this manager's refreshes holds it. Only
    /// that refresh may clear the flag. A refresh a sign-out cancelled keeps
    /// waiting for its collector pass (up to `collectorPassDeadline`), and when
    /// it woke it used to clear the flag of whatever held it by then: a refresh
    /// started after signing in again, or the spinner of the sign-in itself, so
    /// two refreshes could overlap.
    private(set) var loadingOwner: UInt64?
    /// The last number drawn for `loadingOwner`.
    private var lastLoadingOwner: UInt64 = 0
    #if os(macOS)
    /// 1.64 (SEN-1): how long a refresh waits for its collector pass. Under half of
    /// `UploadOutcome.stuckRefreshSeconds`, and above two keychain dialog waits plus a
    /// normal pass. A collector that was inside an open keychain call when a dialog came
    /// up waits for its answer, and so does the next pass; the rest of a refresh does not.
    nonisolated static let defaultCollectorPassDeadline: TimeInterval = 240
    private let collectorPassDeadline: TimeInterval
    /// 1.64 (SEN-1): true from a collector pass's start until it returns. Refreshes do not
    /// overlap (`isLoading`), so the only pass a refresh can find still running is one an
    /// earlier refresh stopped waiting for. Internal read for tests.
    private(set) var collectorPassInFlight = false
    /// 1.65 (A3): the early log scan still reading (`startScanFirst`). A refresh
    /// cancelled in its pass leaves it behind; the next one waits for it instead
    /// of reading the same logs beside it.
    private var scanFirstInFlight: (id: UInt64, read: Task<CostUsageScanResult, Never>)?
    /// The last number drawn for `scanFirstInFlight`.
    private var lastScanFirstID: UInt64 = 0
    /// 1.67: where `AntigravityRowCleanup` keeps the accounts it is done for,
    /// and `AntigravityReadingUpload` the reading that was sent.
    private let antigravityRowDefaults: UserDefaults
    /// 1.67: the accounts whose Gemini row held none of Antigravity's limits
    /// when it was asked for: not asked again until the next launch.
    private var accountsWithoutAntigravityLimits: Set<String> = []
    #endif
    /// 1.61 (B2): a refresh was skipped behind an `isLoading` that no refresh
    /// of this manager set (`loadingSince == nil`): a sign-in, a session
    /// restore or pairing holding the flag for its spinner. That holder owes
    /// one refresh when it lets go (`takeRefreshOwedWhenLoadingEnds`). A skip
    /// behind one of this manager's own refreshes is left as it was: that
    /// refresh is the one bringing the data.
    private var refreshOwedWhenLoadingEnds = false

    // v1.40 PR-8: adaptive refresh cadence. When `isAdaptive`, the timer is a
    // self-rescheduling one-shot whose delay is recomputed each tick from the
    // AdaptiveRefreshPolicy (menu-open recency + LPM/thermal).
    private let adaptivePolicy = AdaptiveRefreshPolicy()
    private var isAdaptive = false
    private var lastMenuOpenAt: Date?
    private var nextAdaptiveFire: Date?
    private var adaptiveRefreshRequest: (@MainActor () async -> Void)?

    /// Alert IDs we've already seen on a previous refresh cycle. New IDs —
    /// those NOT in this set — trigger a user notification at most once per
    /// "first appearance". Must survive cold launch, or every unresolved
    /// alert in the feed would re-fire every time the app is reopened
    /// (Codex v1.10.1 P2 finding). Backed by UserDefaults; bounded because
    /// the set is overwritten each cycle with only the IDs still in the
    /// feed (resolved/aged-out alerts drop off naturally) and the quota
    /// thresholds usage is past (`announce`). A quota window that was not read
    /// keeps its IDs, except dismissed and snoozed ones; the local route keeps
    /// the account's other ones too. 1.68: once a window's reset has passed,
    /// its IDs count for nothing (`quotaWindowResetsKey`).
    private static let previousAlertIDsKey = "cli_pulse_previous_alert_ids_v1"
    private static let previousSuppressionKeysKey = "cli_pulse_previous_alert_suppression_keys_v1"
    /// 1.68: the quota windows read so far, by how the ids of their alerts
    /// begin, with the last reset time read of each, or 0. An alert's id does
    /// not say which period it is about; this does.
    private static let quotaWindowResetsKey = "cli_pulse_quota_window_resets_v1"
    private var previousAlertIDs: Set<String> = {
        guard let arr = UserDefaults.standard.stringArray(forKey: DataRefreshManager.previousAlertIDsKey) else {
            return []
        }
        return Set(arr)
    }()
    /// v1.10.6: track suppression_key across cycles so a group of related
    /// alerts (e.g. repeated budget hits on one project, repeated CPU spikes)
    /// only fires a local notification the FIRST time it lands. Resets when
    /// the group stops appearing for a full refresh.
    private var previousSuppressionKeys: Set<String> = {
        guard let arr = UserDefaults.standard.stringArray(forKey: DataRefreshManager.previousSuppressionKeysKey) else {
            return []
        }
        return Set(arr)
    }()

    private func updatePreviousAlertIDs(_ ids: Set<String>) {
        previousAlertIDs = ids
        UserDefaults.standard.set(Array(ids), forKey: Self.previousAlertIDsKey)
    }

    private func updatePreviousSuppressionKeys(_ keys: Set<String>) {
        previousSuppressionKeys = keys
        UserDefaults.standard.set(Array(keys), forKey: Self.previousSuppressionKeysKey)
    }

    /// The alerts no earlier refresh had.
    ///
    /// v1.10.6: dedupe by BOTH alert.id AND suppression_key. Groups
    /// of related alerts sharing a suppression_key (same project,
    /// same quota window, repeated CPU spikes) notify only once per
    /// group until the group ages out of the feed. This prevents
    /// "I know I'm working on this project, stop telling me" spam.
    ///
    /// `over`: the quota windows that have started again (`quotaWindowKey`).
    /// What was seen of them was about the period before.
    private func unseen(_ alerts: [AlertRecord], over: Set<String>) -> [AlertRecord] {
        func isOver(_ id: String) -> Bool { AlertGenerator.quotaWindowKey(ofAlertID: id).map(over.contains) ?? false }
        let seen = previousAlertIDs.filter { !isOver($0) }
        var seenSuppressionThisCycle = previousSuppressionKeys.filter { !isOver($0) }
        return alerts.filter { alert in
            guard !alert.is_resolved, !seen.contains(alert.id) else { return false }
            if let suppKey = alert.suppression_key, !suppKey.isEmpty {
                if seenSuppressionThisCycle.contains(suppKey) { return false }
                seenSuppressionThisCycle.insert(suppKey)
            }
            return true
        }
    }

    /// Shows the banners of what is new in `all`, as far as the settings let
    /// them through, and remembers `all` as seen. An alert seen before that is
    /// not in `all` is over; if it comes back, it is new. That of a quota
    /// window that was not read is not over, unless it is dismissed or snoozed.
    ///
    /// Only a quota threshold crossed from now on gets a banner:
    /// - The first reading of a window announces nothing: it may have been
    ///   past a threshold for days. 1.68: with an account too.
    /// - A provider that could not be read has no alerts in this refresh. They
    ///   are not over, and are not new when the next reading has them again.
    /// - 1.68: they are new in the window's next period, also if nothing read it
    ///   below the threshold in between (a Mac asleep, a closed app). It has
    ///   begun when the last reset time read has passed and this reading's is
    ///   later, by more than an hour: some are worked out from "time left" or
    ///   from rounded text. One that moves on with every reading never passes
    ///   while refreshes go on.
    ///
    /// `listsAccount`: `all` is the whole list of the account's other alerts.
    /// The local route knows only this Mac's quotas, and keeps those as seen.
    ///
    /// `passed`: `AlertGenerator.passedQuotaAlertIDs`. A window's alert is for
    /// the highest threshold it is past, so the lower ones are recorded with
    /// it: usage that falls from 96% to 85% has crossed nothing. Without the
    /// alerts the user dismissed or snoozed: this refresh forgets them, so
    /// that after a snooze an alert is new.
    ///
    /// 1.67: both or neither. An alert recorded as seen without its
    /// banner would never get one, nor would a period that began.
    private func announce(
        _ all: [AlertRecord], passed: Set<String>, suppressed: Set<String>, of providers: [ProviderUsage],
        listsAccount: Bool, now: Date, context: Context, callbacks: Callbacks
    ) {
        guard callbacks.announcesAlerts() else { return }
        let read = AlertGenerator.quotaReadings(of: providers, now: now)
        var resets = UserDefaults.standard.dictionary(forKey: Self.quotaWindowResetsKey) as? [String: Double] ?? [:]
        let over = Set(read.filter { prefix, reading in
            guard let last = resets[prefix], last > 0, last <= now.timeIntervalSince1970, let next = reading.reset
            else { return false }
            return next.timeIntervalSince1970 > last + 3600
        }.keys)
        let new = unseen(all, over: over).filter { alert in
            AlertGenerator.quotaWindowKey(ofAlertID: alert.id).map { resets[$0] != nil } ?? true
        }
        if context.notificationsEnabled {
            for alert in new where AlertNotificationPolicy.shouldNotify(
                alertType: alert.type,
                notificationsEnabled: true,
                sessionQuotaNotificationsEnabled: context.sessionQuotaNotificationsEnabled
            ) {
                callbacks.sendNotification(alert)
            }
        }
        func forgets(_ id: String) -> Bool {
            suppressed.contains(id)
                || (AlertGenerator.quotaWindowKey(ofAlertID: id).map { read[$0] != nil } ?? listsAccount)
        }
        updatePreviousAlertIDs(previousAlertIDs.filter { !forgets($0) }.union(all.map(\.id)).union(passed))
        // Persist the suppression keys that are still ACTIVE in this
        // cycle's feed. Resolved alerts are intentionally excluded so a
        // legitimate later recurrence can notify again.
        updatePreviousSuppressionKeys(
            previousSuppressionKeys.filter { !forgets($0) }.union(
                all
                    .filter { !$0.is_resolved }
                    .compactMap { $0.suppression_key }
                    .filter { !$0.isEmpty })
        )
        for (prefix, reading) in read {
            let last = resets[prefix] ?? 0
            // A banner from a reading without a reset time, after the last
            // known one has passed, was this period's. With the old time kept,
            // the next reading that has one would bring a second.
            let told = last <= now.timeIntervalSince1970 && new.contains { AlertGenerator.quotaWindowKey(ofAlertID: $0.id) == prefix }
            resets[prefix] = reading.reset?.timeIntervalSince1970 ?? (told ? 0 : last)
        }
        UserDefaults.standard.set(resets, forKey: Self.quotaWindowResetsKey)
        // 1.67's list of the windows read, without their reset times.
        UserDefaults.standard.removeObject(forKey: "cli_pulse_local_quota_windows_v1")
    }

    #if os(macOS)
    private var helperSyncObserver: NSObjectProtocol?
    #endif

    #if os(macOS)
    init(
        api: APIClient,
        localRuntime: LocalRefreshRuntime? = nil,
        hostIdentity: HostIdentity = .shared,
        uploadOutcomes: UploadOutcomeTracker? = nil,
        uptime: @escaping () -> TimeInterval = { DataRefreshManager.systemUptime() },
        collectorPassDeadline: TimeInterval = DataRefreshManager.defaultCollectorPassDeadline,
        antigravityRowDefaults: UserDefaults = .standard
    ) {
        self.api = api
        self.localRuntime = localRuntime ?? .live(api: api)
        self.hostIdentity = hostIdentity
        self.uploadOutcomes = uploadOutcomes ?? UploadOutcomeTracker()
        self.uptime = uptime
        self.collectorPassDeadline = collectorPassDeadline
        self.antigravityRowDefaults = antigravityRowDefaults
    }
    #else
    init(api: APIClient) {
        self.api = api
        self.uptime = { DataRefreshManager.systemUptime() }
    }
    #endif

    /// v1.59 (59-01): every refresh on a Mac ends in exactly one
    /// `UploadOutcome`, logged here. The route bodies return it, so a new
    /// early return cannot leave a refresh unexplained: it does not compile.
    func refreshAll(context: Context, callbacks: Callbacks) async {
        #if os(macOS)
        // "Last cloud upload" takes this refresh's outcome only if no sign-out
        // or switch of account came in between (1.60).
        let statusGeneration = uploadOutcomes.statusStore.generation
        #endif
        let observed = callbacks.observingLoading { [weak self] isLoading in
            guard let self else { return }
            if isLoading {
                if self.loadingSince == nil { self.loadingSince = self.uptime() }
            } else {
                self.loadingSince = nil
            }
        }
        // 1.64 (SEN-1): this refresh clears `isLoading` only while it is the
        // one holding it (`loadingOwner`). A refresh that never set it clears
        // it only while no refresh of this manager holds it, as before.
        var heldLoadingAs: UInt64?
        let callbacks = observed.passingLoading { [weak self] isLoading in
            guard let self else { return true }
            if isLoading {
                heldLoadingAs = self.takeLoadingOwnership()
                return true
            }
            guard self.loadingOwner == heldLoadingAs else { return false }
            self.loadingOwner = nil
            return true
        }
        // iter17 (2026-04-29): routing is now centralised in
        // `RefreshRouter.decide`, which adds the unauthenticated
        // local-mode branch (Mac-only) needed by the "Use local mode"
        // entry point. See RefreshRoute.swift for the decision tree
        // and RefreshRouterTests for the pinned contract.
        #if os(macOS)
        let onMacOS = true
        #else
        let onMacOS = false
        #endif
        let route = RefreshRouter.decide(
            isAuthenticated: context.isAuthenticated,
            isDemoMode: context.isDemoMode,
            isPaired: context.isPaired,
            isLocalMode: context.isLocalMode,
            isMacOS: onMacOS
        )
        let outcome: UploadOutcome
        switch route {
        case .noOp:
            outcome = context.isDemoMode ? .demo : .signedOut
        case .localOnly:
            #if os(macOS)
            outcome = await refreshLocal(context: context, callbacks: callbacks)
            #else
            outcome = .notAMac
            #endif
        case .cloud:
            outcome = await refreshCloud(context: context, callbacks: callbacks)
        }
        #if os(macOS)
        uploadOutcomes.record(outcome, route: UploadRoute(route), statusGeneration: statusGeneration)
        #endif
    }

    /// The skip when a refresh is still in flight, with how long it has been.
    private func refreshInFlight() -> UploadOutcome {
        // 1.61 (B2): the flag is not held by a refresh of ours, so nothing
        // behind it will bring the data. A cold launch's restore holds it across
        // `completeAuthenticatedSignIn`, whose own `refreshAll()` lands here,
        // and until now the first upload waited for the next timer tick.
        if loadingSince == nil { refreshOwedWhenLoadingEnds = true }
        return .refreshInFlight(
            seconds: loadingSince.map { max(0, Int(uptime() - $0)) }
        )
    }

    #if os(macOS)
    /// 1.64 (SEN-1): this refresh's collector pass, or nil when it has none: the pass ran
    /// past `collectorPassDeadline`, or the pass an earlier refresh stopped waiting for has
    /// not returned and no other is started.
    ///
    /// The pass used to be awaited with no limit, and one step blocked in synchronous code
    /// (a keychain dialog nobody answered, 2026-12-01) kept `isLoading` for 1 h 57 min:
    /// every timer tick and helper notice after it was skipped, and nothing uploaded. A pass
    /// cut off here is cancelled and left to finish; what is blocked in it stays on the
    /// thread it blocked. Starting no pass while it runs keeps that to one pass's threads
    /// however many refreshes follow (the pile-up #781 fixed in the helper).
    private func collectAccountPassWithinDeadline(_ configs: [ProviderConfig]) async -> AccountCollectorPass? {
        guard !collectorPassInFlight else {
            refreshLogger.notice("collector pass skipped: the one an earlier refresh stopped waiting for has not returned")
            return nil
        }
        collectorPassInFlight = true
        let runtime = localRuntime
        // `Task`, not `Task.detached`: the pass keeps this refresh's task-locals,
        // `RefreshInteraction` among them, which decides whether a keychain read may ask.
        let pass: Task<AccountCollectorPass, Never> = Task { [weak self] in
            let result = await runtime.collectAccountPass(configs)
            self?.collectorPassInFlight = false
            return result
        }
        if let result = await waitForValue(of: pass, atMost: collectorPassDeadline) { return result }
        pass.cancel()
        if !Task.isCancelled {
            let seconds = Int(collectorPassDeadline)
            refreshLogger.notice("collector pass not finished after \(seconds, privacy: .public) s; this refresh goes on without it")
        }
        return nil
    }
    #endif

    #if os(macOS)
    /// 1.65 (A3): this refresh's log scan, started beside its collector pass
    /// when nothing is on screen yet, and shown as soon as it is done. The pass
    /// can take up to `collectorPassDeadline`, and the scan used to wait for
    /// it: a Mac whose logs could be read in seconds showed zeros for minutes.
    /// nil when there is something on screen: the scan then runs after the
    /// pass, as before.
    private func startScanFirst(context: Context, callbacks: Callbacks) -> Task<CostUsageScanResult, Never>? {
        guard context.providers.isEmpty else { return nil }
        let read = scanFirstInFlight?.read ?? startReadingLogsFirst()
        return Task {
            let scan = await read.value
            if !scan.entries.isEmpty { callbacks.publishScanFirst(scan) }
            return scan
        }
    }

    private func startReadingLogsFirst() -> Task<CostUsageScanResult, Never> {
        lastScanFirstID &+= 1
        let id = lastScanFirstID
        let runtime = localRuntime
        let read: Task<CostUsageScanResult, Never> = Task { [weak self] in
            let scan = await runtime.scanCostUsage()
            // Not one that started after `forgetScanFirst()`.
            if self?.scanFirstInFlight?.id == id { self?.scanFirstInFlight = nil }
            return scan
        }
        scanFirstInFlight = (id, read)
        return read
    }

    /// 1.65 (A3): no later refresh takes the scan that is being read now. For a
    /// rescan: that scan may have begun before the folder grant it follows.
    func forgetScanFirst() { scanFirstInFlight = nil }
    #endif

    /// What a refresh that ran but had no scan to send reports: the reason
    /// nothing was read, or why the scan came back empty.
    private static func noScanOutcome(
        mayReadThisMac: Bool,
        consent: LocalScanConsent,
        needsFolderAccess: Bool
    ) -> UploadOutcome {
        guard mayReadThisMac else {
            return consent == .declined ? .consentDeclined : .consentUnanswered
        }
        return needsFolderAccess ? .folderAccessMissing : .scanEmpty
    }

    /// A read failure on the cloud route, as an outcome.
    private static func cloudReadOutcome(_ error: Error) -> UploadOutcome {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError, urlError.code == .cancelled { return .cancelled }
        if let network = UploadOutcome.networkOutcome(error) { return network }
        if let apiError = error as? APIError {
            switch apiError {
            case .httpError(let status, _): return .cloudReadFailed(status: status)
            case .notAuthenticated: return .authorizationChanged
            case .tokenExpired: return .sessionExpired
            case .invalidResponse: return .cloudReadFailed(status: nil)
            }
        }
        return .cloudReadFailed(status: nil)
    }

    #if os(macOS)
    /// v1.59 (59-01a): the upload refreshes the token on a 401 now, and a
    /// refresh token the server rejects ends the session the same way a read
    /// that finds it does: through `consumeTokenExpiry`, once, and only for
    /// the session that made the request. Without this the rejected refresh
    /// would leave the app signed in with no token, and every later refresh
    /// would stop at the lease, silently.
    private func signOutIfTheUploadFoundTheSessionExpired(
        _ outcome: UploadOutcome,
        authorizationLease: APIAuthorizationLease,
        callbacks: Callbacks
    ) async {
        guard
            outcome == .sessionExpired,
            !Task.isCancelled,
            callbacks.isAuthenticated(),
            await api.consumeTokenExpiry(for: authorizationLease)
        else { return }
        callbacks.handleTokenExpired(APIError.tokenExpired.localizedDescription)
    }
    #endif

    private func refreshCloud(context: Context, callbacks: Callbacks) async -> UploadOutcome {
        // iter9 hotfix (2026-04-29): previously gated all iOS cloud
        // fetches on `context.isPaired`. That flag is set ONLY by the
        // external helper-daemon pairing handshake; the Mac menu-bar app
        // (which most users actually run) does not flip `paired = true`,
        // so signed-in iOS users with a working Mac collector saw a
        // permanent "Waiting for data" empty state — the cloud rows the
        // Mac app uploaded to `provider_quotas` / `daily_usage_metrics`
        // were never fetched on iOS. The product direction is
        // same-account auto-sync (no manual device pairing required), so
        // the gate is removed here. `dashboard_summary` and
        // `provider_summary` RPCs are already account-scoped (auth.uid()
        // via JWT bearer), so this is safe — RLS enforces account
        // isolation server-side. `paired` still has meaning for the
        // helper-daemon flow used by Remote Approvals; we just no longer
        // hide the dashboard behind it on iOS.

        guard !context.isLoading else { return refreshInFlight() }
        callbacks.setLoading(true)
        callbacks.setLastError(nil)
        var didFinishLoading = false
        // Set by the two `catch`es below; every other path returns its own.
        let outcome: UploadOutcome

        #if os(macOS)
        // As `refreshAll` took it: nothing has been awaited since.
        let statusGeneration = uploadOutcomes.statusStore.generation
        // v1.55: the v1.50 consent gate, on this route too.
        //
        // `refreshLocal` has checked it since 1.50; this route never did.
        // It is not a rare route: `isPaired` comes from `profiles.paired`,
        // which is per account, and pairing a helper or signing in to the
        // desktop app with a one-time code sets it. So any signed-in Mac on
        // such an account came here, and a "Not now" on file still ran the
        // collectors, the credential sync and the 30-day scan — while the
        // policy says "Not now" is not overridden by signing in later.
        //
        // Declined skips everything that reads this Mac, and what would
        // upload its results; the account's cloud data is still shown.
        // The route is only taken when signed in, so this is "not declined".
        let mayReadThisMac = LocalCollectionPolicy.allowsCollection(
            isAuthenticated: context.isAuthenticated,
            consent: context.localScanConsent
        )
        // 1.65 (A3): before the health check, so a Mac that is offline says it
        // too. Not after "Not now": asking for folder access to logs the user
        // said not to read would be the nag that answer rules out.
        await callbacks.setNeedsFolderAccess(
            mayReadThisMac && CostUsageScanner.lacksEveryLogFolder(localRuntime.logProvidersWithoutAccess())
        )
        #endif

        do {
            callbacks.setServerOnline(try await api.health())
        } catch {
            callbacks.setServerOnline(false)
            callbacks.setLastError(L10n.dashboard.serverOffline)
            callbacks.setLoading(false)
            if Task.isCancelled { return .cancelled }
            return UploadOutcome.networkOutcome(error) ?? .serverUnreachable
        }

        guard !Task.isCancelled else {
            callbacks.setLoading(false)
            return .cancelled
        }

        guard
            let authorizationLease = await api.authorizationLease(
                expectedUserID: context.authenticatedUserID
            )
        else {
            callbacks.setLoading(false)
            return .authorizationChanged
        }

        do {
            async let dashboard = api.dashboard()
            async let providerSummary = api.providerAccountSummary()
            async let sessions = api.sessions()
            async let devices = api.devices()
            async let alerts = api.alerts()

            let (
                dashboardData,
                providerSummaryData,
                sessionData,
                deviceData,
                alertData
            ) = try await (
                dashboard, providerSummary, sessions, devices, alerts
            )
            #if os(macOS)
            // 1.67: the App Store app shows no limits of Antigravity's, another
            // Mac's either: its Gemini card says that they are not shown. The
            // card, the menu bar, the alerts and the widgets all read this list.
            let leavesAntigravityOut = localRuntime.isSandboxed()
            let providerData = leavesAntigravityOut
                ? providerSummaryData.providers.map { $0.withoutAntigravityLimits() }
                : providerSummaryData.providers
            let cloudProviderAccounts = leavesAntigravityOut
                ? providerSummaryData.providerAccounts.map { $0.withoutAntigravityLimits() }
                : providerSummaryData.providerAccounts
            #else
            let providerData = providerSummaryData.providers
            let cloudProviderAccounts =
                providerSummaryData.providerAccounts
            #endif

            #if os(macOS)
            // Sync credentials from bookmarked directories to app group
            // so both main app collectors and helper can use them
            if mayReadThisMac {
                localRuntime.prepareCredentials()
            }

            // Only for an account with nothing to show yet. Nothing is on screen
            // after any launch, and over an account that has data this Mac's
            // logs alone would read "0 devices, 0 alerts" and too little usage
            // until the pass ends.
            let scanFirst = mayReadThisMac && providerData.allSatisfy(\.isPlaceholderQuota)
                ? startScanFirst(context: context, callbacks: callbacks)
                : nil
            // 1.64 (SEN-1): nil when the pass ran out of time or an earlier one has not returned.
            let collectedPass: AccountCollectorPass? = mayReadThisMac
                ? await collectAccountPassWithinDeadline(
                    context.providerConfigs
                )
                : AccountCollectorPass.empty
            let mainPass = collectedPass ?? .empty
            // A cancelled pass can contain cancellation-shaped network
            // failures. Never publish those outcomes or any stale payload.
            guard !Task.isCancelled else {
                callbacks.setLoading(false)
                return .cancelled
            }
            let helperSnapshot = mayReadThisMac
                ? localRuntime.readHelperSnapshot(
                    context.providerConfigs
                )
                : .empty
            let collectorSources = Self.combineCollectorSources(
                mainAccountResults: mainPass.accountResults,
                helperSnapshot: helperSnapshot
            )
            let accountResults = collectorSources.accountResults
            let localResults = collectorSources.providerResults
            let localProviderAccounts = Self.accountUsages(
                from: accountResults
            )
            let cloudOwnedAccountResults =
                Self.cloudOwnedAccountResults(
                    from: accountResults,
                    providerConfigs: context.providerConfigs,
                    authenticatedUserID:
                        context.authenticatedUserID
                )
            let resultsToSend = whatGoesToTheAccount(of: cloudOwnedAccountResults)
            let cloudOwnedLocalProviderAccounts =
                Self.accountUsages(from: resultsToSend)
            let cloudOwnedLocalResults =
                Self.providerCompatibilityResults(
                    from: resultsToSend
                )
            let mergedProviderAccounts = Self.mergeProviderAccounts(
                cloud: cloudProviderAccounts,
                local: localProviderAccounts
            )

            // NOTE: intentionally do NOT dedup localResults here. The in-order
            // merge inside `mergeCloudWithLocal` preserves metadata via
            // `result.usage.metadata ?? existing.metadata` as successive
            // results for the same provider arrive — so main-app-set metadata
            // (e.g. supports_quota: true) survives even when a later helper
            // result has metadata == nil. A pre-merge dedup that kept only the
            // helper row dropped the metadata and made Codex fall off the
            // "quota provider" display branch (v1.9.4 regression — fixed by
            // removing that pre-merge dedup). Upsert-level dedup still
            // happens inside `APIClient.syncProviderQuotas` to avoid the
            // Postgres 21000 ON CONFLICT error.

            let (resolvedProviders, supplementedByCollectors) = Self.mergeCloudWithLocal(
                cloud: providerData,
                local: localResults
            )
            // 1.67: before the alerts and the widgets read the list, so that
            // nothing warns about a limit that has started again.
            let outcomes = collectedPass?.providerOutcomes ?? context.collectorOutcomes
            let currentProviders = Self.withoutPastLimits(resolvedProviders, outcomes: outcomes, now: Date())
            let providerAccounts = Self.withoutPastLimits(mergedProviderAccounts, outcomes: outcomes, now: Date())

            // Scan local JSONL logs for precise token counts and costs.
            // v1.9.4: uses the sandbox-aware entry point so bookmarks are
            // resolved on the main actor before the enumerator runs.
            let costScanData: CostUsageScanResult
            if let scanFirst {
                costScanData = await scanFirst.value
            } else if mayReadThisMac {
                costScanData = await localRuntime.scanCostUsage()
            } else {
                costScanData = CostUsageScanResult(entries: [])
            }
            let scanResult: CostUsageScanResult? = costScanData.entries.isEmpty ? nil : costScanData
            // Again after the scan (1.65): it opens the bookmarks, and can
            // remove one that no longer opens.
            let unreadableLogs = mayReadThisMac ? localRuntime.logProvidersWithoutAccess() : []
            await callbacks.setNeedsFolderAccess(CostUsageScanner.lacksEveryLogFolder(unreadableLogs))
            await callbacks.setScanVerdict(mayReadThisMac
                ? LocalScanVerdict(foundUsage: scanResult != nil, needsFolderAccess: !unreadableLogs.isEmpty)
                : nil)

            // v1.40 PR-4: fold the scan into the durable ≥1-year usage archive
            // (Application Support), and kick the one-time 365-day backfill —
            // access is confirmed here since the scan returned data. v1.55: the
            // backfill only with an explicit yes to disclosure v2.
            // v1.42 Pulse Cat M0: the same scan also feeds the pet ledger
            // (high-confidence token history for the hatch engine).
            #if os(macOS)
            if let scanResult {
                localRuntime.recordLocalHistory(
                    scanResult,
                    LocalCollectionPolicy.allowsReadingBeyondRoutineWindow(
                        isAuthenticated: context.isAuthenticated,
                        consent: context.localScanConsent,
                        consentV2: context.localScanConsentV2
                    ),
                    authorizationLease
                )
            }
            #endif

            #if DEBUG
            Self.dumpMergeDiagnostic(cloud: providerData, local: localResults, merged: resolvedProviders)
            #endif

            // 1.65 (A3): a provider this Mac's logs have and neither the cloud
            // nor a collector does gets a row from the scan, as on the local
            // route since 1.59. Without it a paired Mac that had just been
            // given its folder still read "No providers". Display only: the
            // uploads below read the collector results and the scan itself.
            let shownProviders = Self.withScanBackedRows(
                currentProviders,
                scan: scanResult,
                enabledKinds: Set(context.providerConfigs.filter(\.isEnabled).map(\.kind)),
                keptKinds: Set(outcomes.filter(\.value.keepsTheCard).keys)
            )
            let supplementedProviders = supplementedByCollectors.union(
                Set(shownProviders.map(\.provider)).subtracting(resolvedProviders.map(\.provider))
            )
            // Also a card kept for the reason it has no figures. Not with a
            // limit or a balance read in the same pass, nor with usage in this
            // Mac's logs: those are sent.
            let statusOnlyProviders = supplementedProviders
                .subtracting(localResults.filter { $0.dataKind != .statusOnly }.map(\.usage.provider))
                .subtracting(scanResult?.entries.map(\.provider) ?? [])
            // v1.9.3: bridge JSONL scan → per-provider cost/token fields.
            let costAdjustedProviders = Self.applyCostScan(to: shownProviders, scan: scanResult)
            #else
            let costAdjustedProviders = providerData
            let providerAccounts = cloudProviderAccounts
            let supplementedProviders: Set<String> = []
            let statusOnlyProviders: Set<String> = []
            let scanResult: CostUsageScanResult? = nil
            #endif

            guard callbacks.isAuthenticated() else {
                callbacks.setLoading(false)
                return .authorizationChanged
            }

            let warning = Self.tierLimitWarning(
                activeProviderCount: Self.activeProviderCount(
                    providers: context.providers,
                    providerConfigs: context.providerConfigs,
                    collectorOutcomes: context.collectorOutcomes
                ),
                maxProviders: context.maxProviders,
                currentTierName: context.currentTierName,
                tierResolutionState: context.tierResolutionState
            )

            // v1.9.3: synthesise local quota-depletion alerts and merge them
            // into the alerts feed alongside cloud-supplied alerts. Stable IDs
            // (quota-<provider>-<tier>-<threshold>) prevent duplicates because
            // `previousAlertIDs` is updated every cycle below. Locally-resolved
            // or snoozed IDs are filtered via `activeSuppressedAlertIDs`.
            //
            // v1.10 P3-4: previously guarded `#if os(macOS)` so iOS never
            // surfaced locally-computed 80%/95% quota depletion alerts —
            // users only saw cloud-supplied alerts, which don't include the
            // threshold-crossing alerts that the client computes from the
            // provider quota/remaining fields. iOS receives `providers`
            // populated by the Supabase sync (same quota/remaining shape as
            // macOS), so `evaluateQuotaAlerts` works identically. Removed
            // the guard; `activeSuppressedAlertIDs` + `AlertThresholdsStore`
            // are both already cross-platform.
            var augmentedAlerts = alertData
            let suppressedIDs = await callbacks.activeSuppressedAlertIDs()
            let thresholds = AlertThresholdsStore.load().asArray
            let quotaNow = clock()
            let quotaAlertDicts = AlertGenerator.evaluateQuotaAlerts(
                providers: costAdjustedProviders,
                thresholds: thresholds,
                now: quotaNow
            )
            let passedQuotaAlertIDs = AlertGenerator.passedQuotaAlertIDs(
                providers: costAdjustedProviders, thresholds: thresholds, now: quotaNow
            ).subtracting(suppressedIDs)
            let existingIDs = Set(alertData.map(\.id))
            for dict in quotaAlertDicts {
                if let rec = AlertGenerator.makeAlertRecord(from: dict),
                   !existingIDs.contains(rec.id),
                   !suppressedIDs.contains(rec.id) {
                    augmentedAlerts.append(rec)
                }
            }

            // iter22 + iter23: drop stale/artifact cloud rows and
            // merge fresh local JSONL synthesized sessions so paired
            // macOS users see Codex/Claude activity even on the
            // cloud route. iter23.1 fix: pass the cost scan's RAW
            // `activeSessionCandidates` — the previous draft used
            // `scanResult?.activeSessionCandidates ?? []`, which is
            // nil whenever `costScanData.entries.isEmpty` (e.g.
            // a fresh Codex JSONL whose token data hasn't been
            // parsed into the daily cache yet). That race
            // silently swallowed every legitimate fresh candidate.
            #if os(macOS)
            // v1.59 (59-04): off the main thread. Read before `now`: the
            // first read of a launch waits for it.
            let deviceName = await hostIdentity.hostName()
            #endif
            let now = Date()
            #if os(macOS)
            let resolution = SessionFreshnessFilter.resolveCloudSessions(
                cloudSessions: sessionData,
                candidates: costScanData.activeSessionCandidates,
                deviceName: deviceName,
                pairedName: context.pairedDeviceName,
                now: now
            )
            let mergedSessions = resolution.merged
            refreshLogger.info("refreshCloud sessions: cloudRaw=\(resolution.cloudRaw) cloudFresh=\(resolution.cloudFresh) candidates=\(resolution.candidatesRaw) localSynth=\(resolution.localSynth) final=\(mergedSessions.count)")

            #if DEBUG
            // PR #14 / sessions-active-recent-split: when only JSONL
            // rows are surviving despite the helper running, this
            // breakdown makes it obvious which leg is dropping the
            // process-scan rows (`local-` and `proc-`, "scan" here).
            // Logs id-prefix × tier counts plus the
            // (id, provider, tier) tuple per row. No names, no
            // payloads — names from the helper's _pretty_name include
            // process paths that could leak project / username info.
            var tierByEvidence: [String: Int] = [:]
            var rowSummaries: [String] = []
            for s in mergedSessions {
                let tier = SessionFreshnessTierClassifier.classify(s, now: now)
                let evidence: String
                if s.isProcessScanRow { evidence = "scan" }
                else if s.id.hasPrefix("jsonl-") { evidence = "jsonl" }
                else { evidence = "cloud" }
                tierByEvidence["\(evidence)/\(tier.rawValue)", default: 0] += 1
                rowSummaries.append("[\(s.id) \(s.provider) tier=\(tier.rawValue)]")
            }
            refreshLogger.debug("session tier breakdown: \(tierByEvidence)")
            refreshLogger.debug("session rows: \(rowSummaries.joined(separator: " "))")
            #endif
            #else
            let mergedSessions = SessionFreshnessFilter.filterCurrent(sessionData, now: now)
            #endif

            // The dashboard is passed on as the server sent it. Its session
            // and device figures are not shown anywhere: the Overview, the
            // exports, the widgets and Siri count `mergedSessions` and the
            // devices themselves, when they show them (`DashboardCounts`,
            // 1.60). Before that the Mac raised the session figure to
            // `mergedSessions.count` and never lowered it, so a row the list
            // had dropped went on counting.

            // Every awaited read/collector callback above can yield while the
            // user signs out or switches accounts. Authentication still being
            // non-nil is insufficient: it may now belong to a different user.
            // Revalidate the exact lease that authorized this refresh before
            // any notification, persisted alert-dedupe state, or UI payload is
            // committed. The lease first: a sign-out can come while its answer
            // is awaited, and the two checks after it see that.
            guard
                await api.isAuthorizationLeaseCurrent(authorizationLease),
                !Task.isCancelled,
                callbacks.isAuthenticated()
            else {
                callbacks.setLoading(false)
                return Task.isCancelled ? .cancelled : .authorizationChanged
            }

            #if os(macOS)
            // After "Not now" no collector ran, so there is no outcome to
            // publish — and an empty one would be reported upstream as this
            // Mac's collector status. `refreshLocal` publishes none either.
            // Nor without a pass (1.64, SEN-1): an empty map would blank every
            // row and be reported as this Mac's status.
            if mayReadThisMac, let collectedPass {
                callbacks.setCollectorOutcomes(
                    collectedPass.providerOutcomes
                )
            }
            #endif
            announce(
                augmentedAlerts, passed: passedQuotaAlertIDs, suppressed: suppressedIDs, of: costAdjustedProviders,
                listsAccount: true, now: quotaNow, context: context, callbacks: callbacks)

            // Evaluate budget alerts server-side as a structured best-effort
            // child. UI/loading still finish first, but the refresh cannot
            // leave a late user-scoped request running after its lifecycle.
            async let budgetAlertEvaluation: Void = {
                _ = try? await api.evaluateBudgetAlerts(
                    authorizationLease: authorizationLease
                )
            }()

            #if os(macOS)
            // Quota writes remain a structured child and lease-bound, but
            // they are best-effort: payload visibility and loading completion
            // must not wait for a slow Supabase write. The account-aware write
            // must run last because it recomputes the legacy compatibility row
            // from every active account; a later legacy write would overwrite
            // that deterministic projection.
            async let providerQuotaSync: Bool = {
                // Nothing was collected after "Not now", so nothing is sent.
                guard mayReadThisMac else { return false }
                let legacy = await localRuntime.syncLegacyQuotas(
                    cloudOwnedLocalResults,
                    authorizationLease
                )
                let accounts = await localRuntime.syncAccountQuotas(
                    cloudOwnedLocalProviderAccounts,
                    authorizationLease
                )
                await noteOwnReading(
                    in: cloudOwnedAccountResults,
                    wasTaken: legacy || accounts,
                    userID: context.authenticatedUserID
                )
                await emptyAntigravityLimitsOnce(
                    after: collectedPass,
                    uploaded: cloudOwnedLocalResults,
                    userID: context.authenticatedUserID,
                    authorizationLease: authorizationLease
                )
                return legacy || accounts
            }()
            let noScan = Self.noScanOutcome(
                mayReadThisMac: mayReadThisMac,
                consent: context.localScanConsent,
                needsFolderAccess: !unreadableLogs.isEmpty
            )
            async let dailyUsageSync: UploadOutcome = {
                guard let scanResult else { return noScan }
                return await localRuntime.syncDailyUsage(
                    scanResult,
                    authorizationLease
                )
            }()
            #endif

            callbacks.applyPayload(
                RefreshPayload(
                    dashboard: dashboardData,
                    providers: costAdjustedProviders,
                    providerAccounts: providerAccounts,
                    sessions: mergedSessions,
                    devices: deviceData,
                    alerts: augmentedAlerts,
                    locallySupplementedProviders: supplementedProviders,
                    statusOnlyProviders: statusOnlyProviders,
                    tierLimitWarning: warning,
                    lastRefresh: Date(),
                    isLocalMode: false,
                    costUsageScanResult: scanResult
                )
            )
            callbacks.afterRefresh()
            callbacks.setLoading(false)
            didFinishLoading = true

            #if os(macOS)
            let (quotaUploaded, uploadOutcome, _) = await (
                providerQuotaSync,
                dailyUsageSync,
                budgetAlertEvaluation
            )
            if quotaUploaded { uploadOutcomes.recordQuotaUpload(statusGeneration: statusGeneration) }
            await signOutIfTheUploadFoundTheSessionExpired(
                uploadOutcome,
                authorizationLease: authorizationLease,
                callbacks: callbacks
            )
            return uploadOutcome
            #else
            _ = await budgetAlertEvaluation
            return .notAMac
            #endif
        } catch let error as APIError where error == .tokenExpired {
            guard
                !Task.isCancelled,
                callbacks.isAuthenticated(),
                await api.consumeTokenExpiry(for: authorizationLease)
            else {
                if !didFinishLoading {
                    callbacks.setLoading(false)
                    didFinishLoading = true
                }
                return Task.isCancelled ? .cancelled : .authorizationChanged
            }
            callbacks.handleTokenExpired(error.localizedDescription)
            outcome = .sessionExpired
        } catch is SessionRefreshPostponed {
            // 1.61: the token needs a refresh and the iPhone is locked, so the
            // new tokens could not be written. Nothing to show; the next
            // refresh after it is unlocked brings the data. 1.64 (SEN-1): the
            // same on a Mac whose last renewal waits for a keychain dialog.
            outcome = .cancelled
        } catch is CancellationError {
            // 1.63 (A1): a read whose token refresh a sign-out or a new
            // sign-in overtook (`APIClient.refreshAccessToken` no longer hands
            // the left session's pair to its callers). Nothing to show: the
            // session it was for is gone, and the next refresh is the new one's.
            outcome = .cancelled
        } catch {
            callbacks.setLastError(error.localizedDescription)
            outcome = Self.cloudReadOutcome(error)
        }

        if !didFinishLoading {
            callbacks.setLoading(false)
        }
        return outcome
    }

    func startRefreshLoop(interval: Int, onRefreshRequested: @escaping @MainActor () async -> Void) {
        stopRefreshLoop()

        let effectiveInterval = max(TimeInterval(interval), 60)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: effectiveInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.requestRefresh(using: onRefreshRequested)
            }
        }

        #if os(macOS)
        observeHelperSync(onRefreshRequested: onRefreshRequested)
        #endif
    }

    // MARK: - Adaptive refresh loop (v1.40 PR-8)

    /// Starts the adaptive cadence: a self-rescheduling one-shot timer whose delay
    /// is recomputed each tick from the AdaptiveRefreshPolicy.
    func startAdaptiveLoop(onRefreshRequested: @escaping @MainActor () async -> Void) {
        stopRefreshLoop()
        isAdaptive = true
        adaptiveRefreshRequest = onRefreshRequested
        armAdaptive()

        #if os(macOS)
        observeHelperSync(onRefreshRequested: onRefreshRequested)
        #endif
    }

    /// Records a menu-bar popover activation. In adaptive mode this shortens the
    /// cadence to the recent-interaction window — but only re-arms if the new tick
    /// would fire SOONER, so repeated opens can't keep resetting a soon-due tick.
    func noteMenuOpened(at date: Date = Date()) {
        lastMenuOpenAt = date
        guard isAdaptive else { return }
        let candidate = adaptiveDecision(now: date)
        let candidateFire = date.addingTimeInterval(candidate.seconds)
        if AdaptiveRefreshPolicy.shouldReArm(candidateFire: candidateFire, pendingFire: nextAdaptiveFire) {
            armAdaptive()
        }
    }

    private func adaptiveDecision(now: Date = Date()) -> AdaptiveRefreshPolicy.Decision {
        #if os(macOS) || os(iOS)
        let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        let lpm = false
        #endif
        let raw = adaptivePolicy.nextDelay(for: .init(
            now: now, lastMenuOpenAt: lastMenuOpenAt,
            lowPowerModeEnabled: lpm, thermalState: ProcessInfo.processInfo.thermalState))
        // Respect the same 60s floor as the fixed loop (adaptive min is 120s anyway).
        return AdaptiveRefreshPolicy.Decision(seconds: max(60, raw.seconds), reason: raw.reason)
    }

    private func armAdaptive() {
        refreshTimer?.invalidate()
        let decision = adaptiveDecision()
        nextAdaptiveFire = Date().addingTimeInterval(decision.seconds)
        let request = adaptiveRefreshRequest
        refreshTimer = Timer.scheduledTimer(withTimeInterval: decision.seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if let request { self.requestRefresh(using: request) }
                if self.isAdaptive { self.armAdaptive() }   // reschedule the next tick
            }
        }
    }

    func stopRefreshLoop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        isAdaptive = false
        nextAdaptiveFire = nil

        #if os(macOS)
        if let helperSyncObserver {
            DistributedNotificationCenter.default().removeObserver(helperSyncObserver)
            self.helperSyncObserver = nil
        }
        #endif
    }

    /// 1.61 (B2): whether a refresh was skipped behind a loading flag that a
    /// sign-in or session restore held, and so is owed now that it has been
    /// let go. Answers yes once per skip window: several skips behind the
    /// same holder (its own `refreshAll()`, a timer tick, the helper's sync
    /// notice) come out as one refresh.
    func takeRefreshOwedWhenLoadingEnds() -> Bool {
        defer { refreshOwedWhenLoadingEnds = false }
        return refreshOwedWhenLoadingEnds
    }

    #if os(macOS)
    /// 1.61 (B5): this Mac's host name, the one its own session rows carry
    /// (cached by `HostIdentity`; only a launch's first read waits).
    func thisMacHostName() async -> String {
        await hostIdentity.hostName()
    }
    #endif

    func cancelInFlightRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        // 1.61 (B2): a sign-out. What was owed was the session's it ends, and
        // the cancelled refresh no longer holds the flag (the sign-out clears
        // it), so a skip behind the next holder is that holder's.
        refreshOwedWhenLoadingEnds = false
        loadingSince = nil
        // 1.64 (SEN-1): and when it ends, it must not clear the flag of what
        // holds it by then.
        loadingOwner = nil
    }

    /// 1.64 (SEN-1): the refresh about to set `isLoading` holds it now.
    private func takeLoadingOwnership() -> UInt64 {
        lastLoadingOwner &+= 1
        loadingOwner = lastLoadingOwner
        return lastLoadingOwner
    }

    func updateRefreshInterval(_ seconds: Int, isAuthenticated: Bool, isLocalMode: Bool = false, onRefreshRequested: @escaping @MainActor () async -> Void) {
        // iter17: also start the timer when the user opted into
        // unauthenticated local mode, so collector data refreshes on a
        // schedule rather than only on manual taps.
        guard isAuthenticated || isLocalMode else { return }
        startRefreshLoop(interval: seconds, onRefreshRequested: onRefreshRequested)
    }

    #if os(macOS)
    /// 1.65: whether a collector found a tool on this Mac that shows nothing
    /// yet. "Finish setup" names it on the same page, so "No AI tools detected"
    /// would be false.
    nonisolated static func foundATool(_ outcomes: [ProviderKind: CollectorOutcome]) -> Bool {
        outcomes.contains { kind, outcome in
            if outcome.keepsTheCard { return true }
            switch outcome {
            case .notReady(.keychainApprovalNeeded), .notReady(.keychainDenied):
                return true
            case .notReady(.missingCredentials):
                // Not Claude: in the sandbox that is also a Mac without it.
                return kind == .codex || kind == .gemini
            case .failed:
                return kind == .claude || kind == .codex || kind == .gemini
            default:
                return false
            }
        }
    }

    /// What the local route's uploads came to: the daily usage's outcome, when
    /// there was any to send, and whether a quota reached the account.
    private struct LocalUpload: Sendable {
        var days: UploadOutcome?
        var quota = false
    }

    private func refreshLocal(context: Context, callbacks: Callbacks) async -> UploadOutcome {
        guard !context.isLoading else { return refreshInFlight() }
        // As `refreshAll` took it: nothing has been awaited since.
        let statusGeneration = uploadOutcomes.statusStore.generation
        // v1.50 W-C — the consent gate, and it has to be HERE.
        //
        // Everything below this line touches the user's machine: the collector
        // pass calls provider APIs with the sign-ins the CLIs keep here; the
        // Claude resolver can read another app's Keychain item and spawn
        // `claude` in a PTY; `scanCostUsage` reads up to 30 days of JSONL and
        // derives absolute paths, project roots and session ids; and the archive
        // and pet ledger persist what it found.
        //
        // The pre-existing guard further down (~line 920) is NOT this. Its own
        // comment says it decides whether to *apply* a payload, and it exists to
        // stop a stale refresh landing after a sign-out. By the time it runs,
        // every side effect above has already happened. rev1 and rev3 of the plan
        // each mistook one of these for a collection gate; the observation on
        // 2026-08-24 settled it — a fresh install rotated its owner's OpenAI
        // credentials 1.5 s after the onboarding wizard's step-0 close button,
        // with the wizard's privacy card never shown.
        //
        // Bail before `setLoading(true)` and `setServerOnline(true)`: an app that
        // is deliberately not collecting should not render a spinner and a green
        // "Online" dot while it does nothing.
        guard LocalCollectionPolicy.allowsCollection(
            isAuthenticated: context.isAuthenticated,
            consent: context.localScanConsent
        ) else {
            callbacks.setLoading(false)
            return Self.noScanOutcome(
                mayReadThisMac: false,
                consent: context.localScanConsent,
                needsFolderAccess: false
            )
        }
        callbacks.setLoading(true)
        callbacks.setLastError(nil)
        callbacks.setServerOnline(true)
        // 1.65 (A3): before the pass. After `setLoading(true)`: an `await`
        // before it would let a second refresh past the `isLoading` guard.
        await callbacks.setNeedsFolderAccess(
            CostUsageScanner.lacksEveryLogFolder(localRuntime.logProvidersWithoutAccess())
        )
        let authorizationLease = context.isAuthenticated
            ? await api.authorizationLease(
                expectedUserID: context.authenticatedUserID
            )
            : nil
        if context.isAuthenticated, authorizationLease == nil {
            callbacks.setLoading(false)
            return .authorizationChanged
        }

        let scanFirst = startScanFirst(context: context, callbacks: callbacks)
        // 1.64 (SEN-1): nil when the pass ran out of time or an earlier one has not returned.
        let collectedPass = await collectAccountPassWithinDeadline(
            context.providerConfigs
        )
        let mainPass = collectedPass ?? .empty
        // A cancelled pass can contain cancellation-shaped network failures.
        // Never publish those outcomes or any stale local payload.
        guard !Task.isCancelled else {
            callbacks.setLoading(false)
            return .cancelled
        }
        let helperSnapshot = localRuntime.readHelperSnapshot(
            context.providerConfigs
        )
        let collectorSources = Self.combineCollectorSources(
            mainAccountResults: mainPass.accountResults,
            helperSnapshot: helperSnapshot
        )
        let accountResults = collectorSources.accountResults
        let collectorResults = collectorSources.providerResults
        let providerAccounts = Self.accountUsages(from: accountResults)
        let cloudOwnedAccountResults =
            Self.cloudOwnedAccountResults(
                from: accountResults,
                providerConfigs: context.providerConfigs,
                authenticatedUserID: context.authenticatedUserID
            )
        let resultsToSend = whatGoesToTheAccount(of: cloudOwnedAccountResults)
        let cloudOwnedProviderAccounts =
            Self.accountUsages(from: resultsToSend)
        let cloudOwnedCollectorResults =
            Self.providerCompatibilityResults(
                from: resultsToSend
            )
        let scanResult = await localRuntime.scanLocal()

        // Scan local JSONL logs for precise token counts and costs.
        // v1.9.4: sandbox-aware (resolves bookmarks on main actor first).
        let costScanData: CostUsageScanResult
        if let scanFirst {
            costScanData = await scanFirst.value
        } else {
            costScanData = await localRuntime.scanCostUsage()
        }
        let costScanResult: CostUsageScanResult? = costScanData.entries.isEmpty ? nil : costScanData
        // Again after the scan (1.65), as on the cloud route.
        let unreadableLogs = localRuntime.logProvidersWithoutAccess()
        await callbacks.setNeedsFolderAccess(CostUsageScanner.lacksEveryLogFolder(unreadableLogs))
        await callbacks.setScanVerdict(
            LocalScanVerdict(foundUsage: costScanResult != nil, needsFolderAccess: !unreadableLogs.isEmpty))

        // v1.40 PR-4: populate the durable usage archive for local-mode users
        // too (no cloud dependency) + one-time backfill once access is confirmed.
        //
        // v1.55: the gate at the top of this function covers the last 30 days
        // and nothing more. The backfill reads up to a year, which disclosure v1
        // never mentioned, so it waits for its own explicit yes.
        // v1.42 Pulse Cat M0: local-mode users feed the pet ledger too.
        #if os(macOS)
        if let costScanResult {
            localRuntime.recordLocalHistory(
                costScanResult,
                LocalCollectionPolicy.allowsReadingBeyondRoutineWindow(
                    isAuthenticated: context.isAuthenticated,
                    consent: context.localScanConsent,
                    consentV2: context.localScanConsentV2
                ),
                authorizationLease
            )
        }
        #endif

        // App Store sandbox fallback: when `proc_listallpids` is denied
        // (sandbox restricts process enumeration), `LocalScanner` returns
        // an empty session list. Synthesize one session per fresh JSONL
        // candidate so the Sessions tab + dashboard "active session" count
        // reflect actual recent activity instead of always reading zero.
        // v1.59 (59-04): off the main thread; the first read of a launch
        // waits for it.
        let hostName = await hostIdentity.hostName()
        let resolvedSessions = Self.resolveLocalSessions(
            scannerSessions: scanResult.sessions,
            scanResult: costScanData,
            deviceName: hostName,
            now: Date()
        )
        // iter22: defensively run the same freshness/artifact filter
        // even on locally-resolved sessions. resolveLocalSessions
        // already enforces the 5-min window on synthesized output, but
        // the live-scanner branch returns whatever LocalScanner saw,
        // which CAN include process-path artifacts when running
        // unsandboxed. Belt + suspenders.
        let synthesizedSessions = SessionFreshnessFilter.filterCurrent(resolvedSessions, now: Date())
        let activeSessionCount = synthesizedSessions.count
        // Only the counts the rows show: a scan row's is its runtime / 45.
        let totalRequestsToday = OverviewFormatters.requestCount(in: synthesizedSessions) ?? 0
        // iter22: one-line telemetry that explains why the Sessions
        // tab is empty or populated — printed every refresh tick so
        // manual reproduction is debuggable without code changes.
        refreshLogger.info("refreshLocal sessions: live=\(scanResult.sessions.count) candidates=\(costScanData.activeSessionCandidates.count) resolved=\(resolvedSessions.count) final=\(synthesizedSessions.count)")

        // iter17: previously bailed here when unauthenticated. Now we
        // proceed to apply the local payload as long as the caller
        // explicitly opted into local mode (set via the user-driven
        // `continueWithoutAccount()` path) OR is authenticated. Without
        // either signal we still bail — defends against a stale refresh
        // landing after the user signed out.
        guard callbacks.isAuthenticated() || context.isLocalMode else {
            callbacks.setLoading(false)
            return .authorizationChanged
        }

        // The collectors' rows, then one from this Mac's log scan for an
        // enabled provider without one (v1.59, 59-15 F1), then the process
        // scan's, priced from the log scan (v1.9.3). Display only:
        // the uploads below read the collector results and the scan itself.
        let outcomes = collectedPass?.providerOutcomes ?? context.collectorOutcomes
        let providers = Self.localDisplayProviders(
            processRows: scanResult.providers,
            collectorRows: collectorResults.map(\.usage),
            scan: costScanResult,
            enabledKinds: Set(context.providerConfigs.filter(\.isEnabled).map(\.kind)),
            keptKinds: Set(outcomes.filter(\.value.keepsTheCard).keys)
        )
        let devices = [DeviceRecord(
            id: "local",
            name: hostName,
            type: "macOS",
            system: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            status: "online",
            last_sync_at: sharedISO8601Formatter.string(from: Date()),
            helper_version: "local",
            current_session_count: activeSessionCount,
            cpu_usage: nil,
            memory_usage: nil
        )]
        // v1.9.3: include local quota-depletion alerts in local-only mode too.
        var alerts: [AlertRecord] = []
        let suppressedIDsLocal = await callbacks.activeSuppressedAlertIDs()
        let thresholds = AlertThresholdsStore.load().asArray
        let quotaNow = clock()
        let quotaAlertDicts = AlertGenerator.evaluateQuotaAlerts(
            providers: providers,
            thresholds: thresholds,
            now: quotaNow
        )
        let passedQuotaAlertIDs = AlertGenerator.passedQuotaAlertIDs(
            providers: providers, thresholds: thresholds, now: quotaNow
        ).subtracting(suppressedIDsLocal)
        for dict in quotaAlertDicts {
            if let rec = AlertGenerator.makeAlertRecord(from: dict),
               !suppressedIDsLocal.contains(rec.id) {
                alerts.append(rec)
            }
        }

        let dashboard = DashboardSummary(
            total_usage_today: providers.reduce(0) { $0 + $1.today_usage },
            total_estimated_cost_today: providers.reduce(0) { $0 + $1.estimated_cost_today },
            cost_status: "Estimated",
            total_requests_today: totalRequestsToday,
            active_sessions: activeSessionCount,
            online_devices: 1,
            unresolved_alerts: 0,
            provider_breakdown: providers.map {
                ProviderBreakdown(provider: $0.provider, usage: $0.today_usage,
                                  estimated_cost: $0.estimated_cost_today,
                                  cost_status: $0.cost_status_today, remaining: $0.remaining)
            },
            // No per-project totals are kept, so the Top Projects card hides
            // (showsTopProjectsCard); Demo leaves it empty to match.
            top_projects: [],
            trend: [],
            recent_activity: [],
            // Suppress the "No AI tools detected" hint when either the live
            // process scanner OR the JSONL synthesis surfaced any sessions,
            // when there is a provider row to show, when the log scan read
            // anything, and while a log folder may not be read (v1.59,
            // 59-15 F4; 1.65: either provider's, not only both). Demo takes
            // its signals from the same producer (OverviewOptionalCards).
            risk_signals: DashboardRiskSignals.local(
                foundSessions: !synthesizedSessions.isEmpty,
                // Without a pass nobody looked, and the rows of the last one stay.
                foundProviderData: !providers.isEmpty
                    || collectedPass.map { Self.foundATool($0.providerOutcomes) } ?? true,
                foundScanRows: costScanResult != nil,
                needsFolderAccess: !unreadableLogs.isEmpty),
            alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: 0)
        )

        guard !Task.isCancelled else {
            callbacks.setLoading(false)
            return .cancelled
        }
        if context.isAuthenticated {
            // The lease first, as in `refreshCloud`.
            guard
                let authorizationLease,
                await api.isAuthorizationLeaseCurrent(authorizationLease),
                callbacks.isAuthenticated()
            else {
                callbacks.setLoading(false)
                return .authorizationChanged
            }
        } else {
            guard context.isLocalMode else {
                callbacks.setLoading(false)
                return .authorizationChanged
            }
        }

        // 1.64 (SEN-1): not without a pass: an empty map would blank every
        // row and be reported as this Mac's status.
        if let collectedPass {
            callbacks.setCollectorOutcomes(
                collectedPass.providerOutcomes
            )
        }
        let payload = RefreshPayload(
            dashboard: dashboard,
            providers: providers,
            providerAccounts: providerAccounts,
            sessions: synthesizedSessions,
            devices: devices,
            alerts: alerts,
            locallySupplementedProviders: [],
            tierLimitWarning: nil,
            lastRefresh: Date(),
            isLocalMode: true,
            costUsageScanResult: costScanResult
        )

        // v1.10.1 P2 fix (Gemini-caught): a brief local-mode detour must not
        // wipe the dedupe cache, or the NEXT cloud refresh re-fires every
        // unresolved alert on cold launch or mode switch (`listsAccount`).
        let runtime = localRuntime
        let uploaded = await withTaskGroup(
            of: LocalUpload.self,
            returning: LocalUpload.self
        ) { group in
            if let authorizationLease {
                // Authenticated local-mode refreshes may upload, but payload
                // visibility and loading completion stay independent of those
                // best-effort writes.
                if let costScanResult {
                    group.addTask {
                        let days = await runtime.syncDailyUsage(
                            costScanResult,
                            authorizationLease
                        )
                        return LocalUpload(days: days)
                    }
                }
                group.addTask {
                    // Preserve the same last-writer contract as the paired
                    // refresh: v2 owns the final legacy projection.
                    let legacy = await runtime.syncLegacyQuotas(
                        cloudOwnedCollectorResults,
                        authorizationLease
                    )
                    let accounts = await runtime.syncAccountQuotas(
                        cloudOwnedProviderAccounts,
                        authorizationLease
                    )
                    await self.noteOwnReading(
                        in: cloudOwnedAccountResults,
                        wasTaken: legacy || accounts,
                        userID: context.authenticatedUserID
                    )
                    await self.emptyAntigravityLimitsOnce(
                        after: collectedPass,
                        uploaded: cloudOwnedCollectorResults,
                        userID: context.authenticatedUserID,
                        authorizationLease: authorizationLease
                    )
                    return LocalUpload(quota: legacy || accounts)
                }
            }

            announce(
                alerts, passed: passedQuotaAlertIDs, suppressed: suppressedIDsLocal, of: providers,
                listsAccount: false, now: quotaNow, context: context, callbacks: callbacks)
            callbacks.applyPayload(payload)
            callbacks.afterRefresh()
            callbacks.setLoading(false)
            // Leaving the structured group waits for optional writes only
            // after every user-visible refresh side effect has completed.
            var all = LocalUpload()
            for await result in group {
                if let days = result.days { all.days = days }
                if result.quota { all.quota = true }
            }
            return all
        }
        if uploaded.quota { uploadOutcomes.recordQuotaUpload(statusGeneration: statusGeneration) }
        if let days = uploaded.days {
            if let authorizationLease {
                await signOutIfTheUploadFoundTheSessionExpired(
                    days,
                    authorizationLease: authorizationLease,
                    callbacks: callbacks
                )
            }
            return days
        }
        // Signed out (local mode): nothing to upload to. Signed in: no scan.
        guard authorizationLease != nil else { return .signedOut }
        return Self.noScanOutcome(
            mayReadThisMac: true,
            consent: context.localScanConsent,
            needsFolderAccess: !unreadableLogs.isEmpty
        )
    }

    /// 1.67: what of `owned` goes to the account: all but a reading of
    /// Antigravity's limits it has already, or one too old to send
    /// (`AntigravityReadingUpload`), and of a reading only the limits another
    /// device can end (`ProviderUsage.withoutUndatedLimits`).
    private func whatGoesToTheAccount(of owned: [AccountScopedCollectorResult]) -> [AccountScopedCollectorResult] {
        owned.compactMap { scoped in
            let result = scoped.result
            guard let readAt = result.readAt else { return scoped }
            guard AntigravityReadingUpload.isDue(readAt, now: Date(), defaults: antigravityRowDefaults) else { return nil }
            return AccountScopedCollectorResult(
                accountID: scoped.accountID, config: scoped.config,
                result: CollectorResult(
                    usage: result.usage.withoutUndatedLimits(), dataKind: result.dataKind, readAt: readAt),
                planDetectionStartedAt: scoped.planDetectionStartedAt, observedAt: scoped.observedAt)
        }
    }

    /// 1.67: after the uploads of either route. This Mac's own reading of
    /// Antigravity's limits, when there is one for this account, is not sent
    /// again once the server has it, and its row is no longer one to empty.
    ///
    /// - Parameter wasTaken: the server took a quota of this refresh. One
    ///   request holds them all.
    private func noteOwnReading(in owned: [AccountScopedCollectorResult], wasTaken: Bool, userID: String) {
        guard let readAt = owned.lazy.compactMap(\.result.readAt).first else { return }
        AntigravityRowCleanup.markDone(for: userID, defaults: antigravityRowDefaults)
        if wasTaken { AntigravityReadingUpload.markSent(readAt, defaults: antigravityRowDefaults) }
    }

    /// 1.67: empties the account's Gemini row, once, when it still holds the
    /// limits an earlier version read with Antigravity's sign-in. Called on
    /// both routes that read this Mac while signed in, after their uploads.
    ///
    /// Not when Gemini is among the results `uploaded` for this account: that
    /// one takes the row's place. A result of an entry that belongs to another
    /// CLI Pulse account is not sent here, so it does not. Nor without a pass,
    /// when nobody looked. An answer other than the server's yes leaves it for
    /// the next refresh. It says nothing about whether a quota was uploaded.
    private func emptyAntigravityLimitsOnce(
        after pass: AccountCollectorPass?,
        uploaded: [CollectorResult],
        userID: String,
        authorizationLease: APIAuthorizationLease
    ) async {
        guard pass != nil,
              !uploaded.contains(where: { $0.usage.provider == ProviderKind.gemini.rawValue }),
              !accountsWithoutAntigravityLimits.contains(userID),
              !AntigravityRowCleanup.isDone(for: userID, defaults: antigravityRowDefaults)
        else { return }
        switch await localRuntime.emptyAntigravityLimits(authorizationLease) {
        case .emptied: AntigravityRowCleanup.markDone(for: userID, defaults: antigravityRowDefaults)
        case .noneThere: accountsWithoutAntigravityLimits.insert(userID)
        case .failed: break
        }
    }

    /// Testable account-aware scheduler seam. `CollectorRun` remains the
    /// provider-level telemetry primitive; this adapter retains one exact
    /// `ProviderConfig` and outcome per account without changing that contract.
    nonisolated static func runCollectorPass(
        providerConfigs: [ProviderConfig],
        collectorResolver: @escaping @Sendable (ProviderConfig) -> (any ProviderCollector)?
    ) async -> AccountCollectorPass {
        // Global CLI/helper compatibility sources do not carry a CLIPulse
        // account ID. Assign them once before concurrent collector fan-out so
        // two configs never race to report the same external account twice.
        ProviderSharedCredentialOwner.reconcile(configs: providerConfigs)

        var orderedRuns = Array<AccountCollectorRun?>(
            repeating: nil,
            count: providerConfigs.count
        )
        var runnable: [ProviderCollectorInvocation] = []

        // Resolve by kind, then let CollectorRunner preflight readiness.
        // Resolving only "available" collectors would collapse unsupported and
        // not-ready back into the same invisible absence.
        for (index, config) in providerConfigs.enumerated() {
            let collector = collectorResolver(config)
            if let outcome = CollectorRunner.preflight(
                config: config,
                collector: collector
            ) {
                orderedRuns[index] = AccountCollectorRun(
                    config: config,
                    outcome: outcome,
                    scopedResult: nil
                )
            } else if let collector {
                runnable.append(
                    ProviderCollectorInvocation(
                        index: index,
                        config: config,
                        collector: collector
                    )
                )
            }
        }

        // Bounded fan-out: at most `maxConcurrentCollectors` collectors run at
        // once instead of spawning all ~48 every refresh (thundering herd).
        let completed = await mapWithConcurrencyLimit(
            runnable,
            maxConcurrent: maxConcurrentCollectors
        ) { invocation in
            let run = await Self.runOneCollectorWithOutcome(
                config: invocation.config,
                collector: invocation.collector
            )
            return IndexedAccountCollectorRun(
                index: invocation.index,
                run: run
            )
        }

        for completedRun in completed {
            orderedRuns[completedRun.index] = completedRun.run
        }

        return AccountCollectorPass(runs: orderedRuns.compactMap { $0 })
    }

    /// Compatibility wrapper retained for focused account-sync tests and
    /// call-sites that need only successful account observations.
    nonisolated static func runCollectors(
        providerConfigs: [ProviderConfig],
        collectorResolver: @escaping @Sendable (ProviderConfig) -> (any ProviderCollector)?
    ) async -> [AccountScopedCollectorResult] {
        await runCollectorPass(
            providerConfigs: providerConfigs,
            collectorResolver: collectorResolver
        ).accountResults
    }

    /// Runs a single collector, logging (and swallowing) any failure. Off-actor
    /// so the bounded task group can run it concurrently. Error-log appends go
    /// through `CollectorErrorLog` so concurrent failures can't corrupt the file.
    nonisolated static func runOneCollector(config: ProviderConfig) async -> AccountScopedCollectorResult? {
        guard let collector = CollectorRegistry.collector(for: config.kind, config: config) else { return nil }
        return await runOneCollector(config: config, collector: collector)
    }

    nonisolated static func runOneCollector(
        config: ProviderConfig,
        collector: any ProviderCollector
    ) async -> AccountScopedCollectorResult? {
        await runOneCollectorWithOutcome(
            config: config,
            collector: collector
        ).scopedResult
    }

    nonisolated static func runOneCollectorWithOutcome(
        config: ProviderConfig,
        collector: any ProviderCollector,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async -> AccountCollectorRun {
        let collectionStartedAt = now()
        // What Strict privacy mode stopped this run reading (v1.55), noted by
        // `CookieResolver` in the log bound to this task; a failure that
        // follows is reported as that, not as a rejected credential.
        let strictPrivacySkips = StrictPrivacySkipLog()
        do {
            let result = try await StrictPrivacySkipLog.$current.withValue(strictPrivacySkips) {
                try await collector.collect(config: config)
            }
            let scopedResult = AccountScopedCollectorResult(
                accountID: config.accountID,
                config: config,
                result: result,
                planDetectionStartedAt:
                    collectionStartedAt,
                observedAt: result.readAt ?? now()
            )
            return AccountCollectorRun(
                config: config,
                outcome: CollectorRunner.classify(result),
                scopedResult: scopedResult
            )
        } catch {
            let message = "[Collector] \(config.kind.rawValue) failed: \(CollectorError.logText(for: error))"
            if !shouldSilenceCollectorError(kind: config.kind, error: error) {
                refreshLogger.warning("\(message)")
            }
            await CollectorErrorLog.shared.append(message)
            return AccountCollectorRun(
                config: config,
                outcome: CollectorRunner.failureOutcome(
                    error,
                    strictPrivacySkips: strictPrivacySkips.skips
                ),
                scopedResult: nil
            )
        }
    }

    /// Converts collector rows into account quota rows. Repeated observations
    /// replace only the matching UUID; two accounts of the same provider stay
    /// distinct. Configuration order is retained for deterministic UI output.
    nonisolated static func accountUsages(
        from results: [AccountScopedCollectorResult],
        observedAt: Date = Date()
    ) -> [ProviderAccountUsage] {
        return latestAccountResults(
            results.filter {
                $0.result.dataKind == .quota || $0.result.dataKind == .credits
            }
        )
            .map { scoped in
                let usage = scoped.result.usage
                let resultObservedAt = scoped.observedAt ?? observedAt
                let override = scoped.config.planOverride?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let detected = usage.plan_type?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let evidence: ProviderPlanEvidence
                if override?.isEmpty == false,
                   let overrideUpdatedAt =
                    scoped.config.planOverrideUpdatedAt {
                    evidence = ProviderPlanEvidence(
                        rawValue: override,
                        displayValue: override,
                        source: .userConfirmed,
                        confidence: .high,
                        observedAt: overrideUpdatedAt
                    )
                } else if override?.isEmpty == false {
                    evidence = ProviderPlanEvidence(
                        rawValue: nil,
                        displayValue: nil,
                        source: .unknown,
                        confidence: .unavailable,
                        observedAt: nil
                    )
                } else if detected?.isEmpty == false,
                          let planDetectionStartedAt =
                            scoped.planDetectionStartedAt {
                    // Existing CollectorResult does not expose whether its
                    // plan_type came from an API, local metadata, or web
                    // fallback. Keep the evidence honest until collectors
                    // gain explicit provenance.
                    evidence = ProviderPlanEvidence(
                        rawValue: detected,
                        displayValue: detected,
                        source: .unknown,
                        confidence: .low,
                        observedAt: planDetectionStartedAt
                    )
                } else if let clearedAt =
                    scoped.config.planOverrideUpdatedAt
                {
                    evidence = ProviderPlanEvidence(
                        rawValue: nil,
                        displayValue: nil,
                        source: .userConfirmed,
                        confidence: .high,
                        observedAt: clearedAt
                    )
                } else {
                    evidence = ProviderPlanEvidence(
                        rawValue: nil,
                        displayValue: nil,
                        source: .unknown,
                        confidence: .unavailable,
                        observedAt: nil
                    )
                }

                return ProviderAccountUsage(
                    id: scoped.accountID,
                    provider: scoped.config.kind,
                    accountLabel: scoped.config.accountLabel,
                    planEvidence: evidence,
                    quota: usage.quota,
                    remaining: usage.remaining,
                    tiers: usage.tiers,
                    resetTime: usage.reset_time,
                    observedAt:
                        sharedISO8601FractionalString(
                            from: resultObservedAt
                        ),
                    sourceDeviceID: nil,
                    statusText: usage.status_text
                )
            }
    }

    /// Merge account snapshots by stable UUID. Cloud rows retain accounts that
    /// are not configured on this Mac; a fresh local observation replaces only
    /// its matching account. Provider-level costs never enter this collection.
    nonisolated static func mergeProviderAccounts(
        cloud: [ProviderAccountUsage],
        local: [ProviderAccountUsage]
    ) -> [ProviderAccountUsage] {
        var byID: [UUID: ProviderAccountUsage] = [:]
        for account in cloud {
            byID[account.id] = account
        }
        for account in local {
            if let existing = byID[account.id] {
                byID[account.id] = mergedProviderAccount(
                    existing: existing,
                    candidate: account
                )
            } else {
                byID[account.id] = account
            }
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.provider.rawValue != rhs.provider.rawValue {
                return lhs.provider.rawValue < rhs.provider.rawValue
            }
            let lhsLabel = lhs.accountLabel ?? ""
            let rhsLabel = rhs.accountLabel ?? ""
            if lhsLabel != rhsLabel {
                return lhsLabel.localizedCaseInsensitiveCompare(rhsLabel)
                    == .orderedAscending
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Quota/status and plan evidence have independent observation clocks.
    /// Selecting a whole row by quota freshness would either erase a newer
    /// cloud plan with an unobserved local plan or discard a newer local plan
    /// merely because its quota sample is older.
    private nonisolated static func mergedProviderAccount(
        existing: ProviderAccountUsage,
        candidate: ProviderAccountUsage
    ) -> ProviderAccountUsage {
        let quotaWinner = accountSnapshot(
            candidate,
            isAtLeastAsFreshAs: existing
        ) ? candidate : existing
        let planWinner = planEvidence(
            candidate.planEvidence,
            isAtLeastAsFreshAs: existing.planEvidence
        ) ? candidate.planEvidence : existing.planEvidence

        return ProviderAccountUsage(
            id: quotaWinner.id,
            provider: quotaWinner.provider,
            accountLabel: quotaWinner.accountLabel,
            planEvidence: planWinner,
            quota: quotaWinner.quota,
            remaining: quotaWinner.remaining,
            tiers: quotaWinner.tiers,
            resetTime: quotaWinner.resetTime,
            observedAt: quotaWinner.observedAt,
            sourceDeviceID: quotaWinner.sourceDeviceID,
            statusText: quotaWinner.statusText
        )
    }

    private nonisolated static func planEvidence(
        _ candidate: ProviderPlanEvidence,
        isAtLeastAsFreshAs existing: ProviderPlanEvidence
    ) -> Bool {
        guard let candidateDate = candidate.observedAt else {
            return false
        }
        guard let existingDate = existing.observedAt else {
            return true
        }
        return candidateDate >= existingDate
    }

    private nonisolated static func accountSnapshot(
        _ candidate: ProviderAccountUsage,
        isAtLeastAsFreshAs existing: ProviderAccountUsage
    ) -> Bool {
        let candidateDate = candidate.observedAt.flatMap(sharedISO8601Parse)
        let existingDate = existing.observedAt.flatMap(sharedISO8601Parse)
        switch (candidateDate, existingDate) {
        case let (candidate?, existing?):
            return candidate >= existing
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            // With no comparable freshness evidence, preserve the historical
            // local-wins behavior for a just-collected local observation.
            return true
        }
    }

    /// Produces one deterministic legacy/provider-level row per ProviderKind.
    /// The first configured account (lowest sortOrder, then UUID) is the
    /// compatibility projection; account-level state remains lossless.
    nonisolated static func providerCompatibilityResults(
        from results: [AccountScopedCollectorResult]
    ) -> [CollectorResult] {
        var firstByProvider: [ProviderKind: AccountScopedCollectorResult] = [:]
        for scoped in latestAccountResults(results)
        where firstByProvider[scoped.config.kind] == nil {
            firstByProvider[scoped.config.kind] = scoped
        }
        return firstByProvider.values
            .sorted(by: accountResultComesBefore)
            .map(\.result)
    }

    /// Restricts every cloud quota write—v2 and the legacy dual-write—to
    /// provider accounts explicitly owned by the current CLIPulse user.
    /// Rebuilding the legacy projection from this filtered account set avoids
    /// leaking another local user's first same-provider account.
    nonisolated static func cloudOwnedAccountResults(
        from results: [AccountScopedCollectorResult],
        providerConfigs: [ProviderConfig],
        authenticatedUserID: String
    ) -> [AccountScopedCollectorResult] {
        let ownedAccountIDs =
            ProviderAccountSyncOwnership.accountIDs(
                in: providerConfigs,
                ownedBy: authenticatedUserID
            )
        return results.filter {
            ownedAccountIDs.contains($0.accountID)
        }
    }

    /// Shared cloud/local bridge. Provider rows intentionally keep the
    /// main-app projection followed by helper rows so the existing in-order
    /// merge can preserve metadata and let the fresher helper quota win.
    ///
    /// 1.68: the one place both routes read collectors through, so it is where
    /// a vendor's totals leave the rows (`CollectorResult.withoutVendorTotals`):
    /// for every collector, and for an older helper still running after an
    /// update. The account results have no such fields where they go.
    nonisolated static func combineCollectorSources(
        mainAccountResults: [AccountScopedCollectorResult],
        helperSnapshot: HelperCollectorSnapshot
    ) -> HelperCollectorSnapshot {
        HelperCollectorSnapshot(
            accountResults: mainAccountResults + helperSnapshot.accountResults,
            providerResults:
                (providerCompatibilityResults(from: mainAccountResults)
                    + helperSnapshot.providerResults).map(\.withoutVendorTotals)
        )
    }

    nonisolated private static func latestAccountResults(
        _ results: [AccountScopedCollectorResult]
    ) -> [AccountScopedCollectorResult] {
        var latestByAccountID: [UUID: AccountScopedCollectorResult] = [:]
        for scoped in results {
            latestByAccountID[scoped.accountID] = scoped
        }
        return latestByAccountID.values.sorted(by: accountResultComesBefore)
    }

    nonisolated private static func accountResultComesBefore(
        _ lhs: AccountScopedCollectorResult,
        _ rhs: AccountScopedCollectorResult
    ) -> Bool {
        if lhs.config.sortOrder != rhs.config.sortOrder {
            return lhs.config.sortOrder < rhs.config.sortOrder
        }
        if lhs.config.kind.rawValue != rhs.config.kind.rawValue {
            return lhs.config.kind.rawValue < rhs.config.kind.rawValue
        }
        return lhs.accountID.uuidString < rhs.accountID.uuidString
    }

    /// Read collector results written by the helper daemon to app-group
    /// storage, preserving v2 account rows while retaining a provider-level
    /// projection for existing merge and cloud-sync paths.
    nonisolated static func readHelperCollectorSnapshot(
        providerConfigs: [ProviderConfig],
        now: Date = Date()
    ) -> HelperCollectorSnapshot {
        guard let data = HelperIPC.readCollectorResults() else { return .empty }
        return parseHelperCollectorResults(data, providerConfigs: providerConfigs, now: now)
    }

    nonisolated static func parseHelperCollectorResults(
        _ data: Data,
        providerConfigs: [ProviderConfig],
        now: Date = Date()
    ) -> HelperCollectorSnapshot {
        guard let decoded = try? HelperIPC.decodeCollectorResults(data, now: now) else {
            return .empty
        }

        switch decoded {
        case let .v1(envelope):
            // v1.50: tolerant parse. `observedAt` is what the freshness
            // filter downstream compares against, so a strict-parse nil here
            // silently ages every helper row out of the Sessions list.
            let envelopeObservedAt = envelope.timestamp.flatMap {
                sharedISO8601Parse($0)
            }
            let providerResults: [CollectorResult] = envelope.providers.keys.sorted().compactMap {
                providerName -> CollectorResult? in
                if !providerConfigs.isEmpty {
                    guard let kind = ProviderKind(rawValue: providerName),
                          providerConfigs.contains(where: {
                              $0.kind == kind && $0.isEnabled
                          })
                    else { return nil }
                }
                guard let payload = envelope.providers[providerName] else { return nil }
                return collectorResult(
                    provider: providerName,
                    payload: payload,
                    dataKind: .quota,
                    legacyDefaults: true
                )
            }
            let accountResults = providerResults.compactMap { result -> AccountScopedCollectorResult? in
                guard let kind = ProviderKind(rawValue: result.usage.provider),
                      let config = providerConfigs
                        .filter({ $0.kind == kind && $0.isEnabled })
                        .sorted(by: providerConfigComesBefore)
                        .first
                else { return nil }
                return AccountScopedCollectorResult(
                    accountID: config.accountID,
                    config: config,
                    result: result,
                    planDetectionStartedAt: nil,
                    observedAt: envelopeObservedAt
                )
            }
            return HelperCollectorSnapshot(
                accountResults: accountResults,
                providerResults: providerResults
            )

        case let .v2(envelope):
            let envelopeObservedAt = sharedISO8601Parse(envelope.timestamp)
            let accountResults = envelope.accounts.enumerated().compactMap {
                index,
                account -> AccountScopedCollectorResult? in
                guard let kind = ProviderKind(rawValue: account.provider) else { return nil }

                let config: ProviderConfig
                if let existing = providerConfigs.first(where: { $0.accountID == account.accountID }) {
                    guard existing.kind == kind, existing.isEnabled else { return nil }
                    config = existing
                } else {
                    guard providerConfigs.isEmpty else { return nil }
                    config = ProviderConfig(
                        kind: kind,
                        accountID: account.accountID,
                        sortOrder: index,
                        accountLabel: account.accountLabel,
                        planOverride: account.planOverride
                    )
                }

                guard let result = collectorResult(
                    provider: kind.rawValue,
                    payload: account.usage,
                    dataKind: collectorDataKind(account.dataKind),
                    legacyDefaults: false
                ) else { return nil }
                return AccountScopedCollectorResult(
                    accountID: account.accountID,
                    config: config,
                    result: result,
                    planDetectionStartedAt:
                        account.planDetectionStartedAt,
                    observedAt: envelopeObservedAt
                )
            }

            var providerResults = providerCompatibilityResults(from: accountResults)
            if providerConfigs.isEmpty, let providers = envelope.providers {
                var projectedNames = Set(providerResults.map(\.usage.provider))
                for providerName in providers.keys.sorted()
                where !projectedNames.contains(providerName) {
                    guard let payload = providers[providerName],
                          let result = collectorResult(
                              provider: providerName,
                              payload: payload,
                              dataKind: .quota,
                              legacyDefaults: false
                          )
                    else { continue }
                    providerResults.append(result)
                    projectedNames.insert(providerName)
                }
            }
            return HelperCollectorSnapshot(
                accountResults: accountResults,
                providerResults: providerResults
            )
        }
    }

    /// 1.67: nil for a result with Antigravity's limits. No helper of this
    /// version reads them: one of 1.66 did, minutes before the update or because
    /// it still runs. Taken from here they would reach the card, the alerts and
    /// the widgets, and be sent to the account again.
    nonisolated private static func collectorResult(
        provider: String,
        payload: HelperIPC.CollectorUsagePayload,
        dataKind: CollectorDataKind,
        legacyDefaults: Bool
    ) -> CollectorResult? {
        guard !(payload.tiers ?? []).contains(where: AntigravityLimits.isOne) else { return nil }
        let quota = legacyDefaults ? (payload.quota ?? 100) : payload.quota
        let remaining = legacyDefaults ? (payload.remaining ?? 100) : payload.remaining
        let metadata: ProviderMetadata?
        if let payloadMetadata = payload.metadata {
            metadata = payloadMetadata.providerMetadata
        } else if legacyDefaults {
            metadata = ProviderMetadata(
                display_name: provider,
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )
        } else {
            metadata = nil
        }
        let statusText: String
        if let explicit = payload.statusText {
            statusText = explicit
        } else if let remaining {
            statusText = "\(100 - remaining)% used"
        } else {
            statusText = ""
        }
        let usage = ProviderUsage(
            provider: provider,
            today_usage: payload.todayUsage ?? 0,
            week_usage: payload.weekUsage ?? 0,
            estimated_cost_today: 0,
            estimated_cost_week: 0,
            cost_status_today: "Unavailable",
            cost_status_week: "Unavailable",
            quota: quota,
            remaining: remaining,
            plan_type: payload.planType,
            reset_time: payload.resetTime,
            tiers: payload.tiers ?? [],
            status_text: statusText,
            trend: [],
            recent_sessions: [],
            recent_errors: [],
            metadata: metadata
        )
        return CollectorResult(usage: usage, dataKind: dataKind)
    }

    nonisolated private static func collectorDataKind(
        _ kind: HelperIPC.CollectorDataKind
    ) -> CollectorDataKind {
        switch kind {
        case .quota: return .quota
        case .credits: return .credits
        case .statusOnly: return .statusOnly
        }
    }

    nonisolated private static func providerConfigComesBefore(
        _ lhs: ProviderConfig,
        _ rhs: ProviderConfig
    ) -> Bool {
        if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
        return lhs.accountID.uuidString < rhs.accountID.uuidString
    }

    /// v1.9.4: collapse multiple `CollectorResult`s for the same (provider,
    /// dataKind) into a single row, keeping the LAST occurrence. Used to
    /// normalise the main-app + helper result lists before merging or
    /// uploading — prevents SQLSTATE 21000 on Supabase upserts when the
    /// same provider's quota row appears twice.
    /// Pure session-source resolver for local mode. When `LocalScanner.shared.scan()`
    /// returns a non-empty session list, we trust it (process enumeration succeeded —
    /// usually unsandboxed dev builds). When it's empty (App Store sandbox typically
    /// denies `proc_listallpids`), synthesize a session list from
    /// `CostUsageScanResult.activeSessionCandidates` so the Sessions tab and dashboard
    /// don't lie about activity. The result is always the concrete session list to
    /// display; callers should also use `.isEmpty` to gate the "No AI tools detected"
    /// risk signal.
    ///
    /// 1.68: a scan row whose log is known has the log's figures, as on a paired
    /// Mac. A log that no process was found for has no row beside the scan's.
    nonisolated static func resolveLocalSessions(
        scannerSessions: [SessionRecord],
        scanResult: CostUsageScanResult,
        deviceName: String,
        now: Date
    ) -> [SessionRecord] {
        if !scannerSessions.isEmpty {
            let rows = SessionFreshnessFilter.oneRowForEachSession(
                cloudFresh: scannerSessions,
                mainLogs: CostUsageScanner.synthesizeSessions(
                    candidates: scanResult.activeSessionCandidates.filter { !$0.isSubagent },
                    now: now, deviceName: deviceName),
                subagentLogs: [],
                thisMac: Set(scannerSessions.map(\.device_name)))
            return rows.cloud + rows.local.filter(\.isConfirmedLogRow)
        }
        guard !scanResult.activeSessionCandidates.isEmpty else { return [] }
        return CostUsageScanner.synthesizeSessions(
            candidates: scanResult.activeSessionCandidates,
            now: now,
            deviceName: deviceName
        )
    }

    nonisolated static func dedupedByProvider(_ results: [CollectorResult]) -> [CollectorResult] {
        var seen: Set<String> = []
        var out: [CollectorResult] = []
        for r in results.reversed() {
            // Keys by provider name alone — the underlying provider_quotas
            // table is uniqued on (user_id, provider), and we don't want
            // `.quota` vs `.credits` for the same provider both going through.
            let key = r.usage.provider
            if seen.insert(key).inserted { out.append(r) }
        }
        return out.reversed()
    }

    nonisolated static func mergeCloudWithLocal(cloud: [ProviderUsage], local: [CollectorResult]) -> ([ProviderUsage], Set<String>) {
        var merged: [String: ProviderUsage] = [:]
        for provider in cloud {
            merged[provider.provider] = provider
        }

        var supplemented: Set<String> = []

        for result in local {
            let name = result.usage.provider
            // 1.68: a tool that only reports a status (Ollama, Groq, Mistral's
            // month) is never uploaded, so the account has no row for it, or
            // the "100 of 100" older helpers sent. It gets this Mac's, as in
            // local mode; a row with anything in it stays.
            if result.dataKind == .statusOnly, merged[name]?.isPlaceholderQuota ?? true {
                merged[name] = result.usage
                supplemented.insert(name)
            }
            guard result.dataKind == .quota || result.dataKind == .credits else { continue }

            if let existing = merged[name] {
                // Collector data is fresher than cloud cache for quota providers,
                // except Antigravity's limits (`readAt`): this Mac's last reading
                // is shown, with its time on the card, even when another Mac has
                // read them since. The account's row has no time to compare with.
                // Preserve cloud activity/cost series, but always replace quota/tier state.
                let mergedQuota = result.usage.quota ?? existing.quota
                let mergedRemaining = result.usage.remaining ?? existing.remaining
                let mergedTiers = result.usage.tiers.isEmpty ? existing.tiers : result.usage.tiers

                merged[name] = ProviderUsage(
                    provider: existing.provider,
                    today_usage: existing.today_usage,
                    week_usage: existing.week_usage,
                    estimated_cost_today: existing.estimated_cost_today,
                    estimated_cost_week: existing.estimated_cost_week,
                    estimated_cost_30_day: existing.estimated_cost_30_day,
                    cost_status_today: existing.cost_status_today,
                    cost_status_week: existing.cost_status_week,
                    quota: mergedQuota,
                    remaining: mergedRemaining,
                    plan_type: result.usage.plan_type ?? existing.plan_type,
                    // A full limit of Antigravity's has none, and the account's
                    // row, which gets no full ones, another limit's.
                    reset_time: result.usage.reset_time ?? (result.readAt == nil ? existing.reset_time : nil),
                    tiers: mergedTiers,
                    status_text: result.usage.status_text.isEmpty ? existing.status_text : result.usage.status_text,
                    trend: existing.trend,
                    recent_sessions: existing.recent_sessions,
                    recent_errors: existing.recent_errors,
                    metadata: result.usage.metadata ?? existing.metadata
                )
                supplemented.insert(name)
            } else {
                merged[name] = result.usage
                supplemented.insert(name)
            }
        }

        // Sort by today_usage desc, then provider name ascending as a stable
        // secondary key so equal usage values don't produce jittery UI order.
        return (
            merged.values.sorted {
                if $0.today_usage != $1.today_usage { return $0.today_usage > $1.today_usage }
                return $0.provider < $1.provider
            },
            supplemented
        )
    }

    /// The providers a local refresh shows, from its three sources: the
    /// collectors that returned, this Mac's session-log scan for a provider
    /// without a collector row, and the process scan's rows (`LocalScanner`: a
    /// running `claude` or `codex`, Developer ID only, as the App Store sandbox
    /// denies the process list) for one that has neither. Sorted and priced
    /// from the log scan (`applyCostScan`).
    ///
    /// v1.59 (59-15 F1): the log scan used to price only rows that already
    /// existed, so a Mac whose logs were read but whose collector was not
    /// ready (no Claude.ai login in the keychain, a Codex API key, a declined
    /// keychain prompt) showed its cost in the Cost Summary and "No
    /// providers" right under it. The collector's not-ready reason was drawn
    /// nowhere, because only a provider card draws it, and on the App Store
    /// build an install that detected nothing in its first session never did.
    /// Now an enabled provider with scan rows in the rolling week and no
    /// collector row gets one from the scan (`scanBackedProviders`). 1.67: the
    /// log scan's row wins over the process scan's, which has no figures; and
    /// one in `keptKinds` that none of the three has gets an empty row
    /// (`CollectorOutcome.keepsTheCard`).
    ///
    /// Display only. The uploads read the collector results and the scan
    /// itself, never this list.
    nonisolated static func localDisplayProviders(
        processRows: [ProviderUsage],
        collectorRows: [ProviderUsage],
        scan: CostUsageScanResult?,
        enabledKinds: Set<ProviderKind>,
        keptKinds: Set<ProviderKind> = [],
        now: Date = Date()
    ) -> [ProviderUsage] {
        var merged: [String: ProviderUsage] = [:]
        let scanRows = scanBackedProviders(
            scan: scan, excluding: Set(collectorRows.map(\.provider)), enabledKinds: enabledKinds, now: now)
        for row in processRows { merged[row.provider] = row }
        for row in scanRows { merged[row.provider] = row }
        for row in collectorRows { merged[row.provider] = row }
        for kind in keptKinds.intersection(enabledKinds) where merged[kind.rawValue] == nil {
            merged[kind.rawValue] = emptyRow(kind.rawValue)
        }
        // Sorted once the log's tokens are on the rows: a collector's has none.
        return applyCostScan(to: Array(merged.values), scan: scan, now: now).sorted {
            if $0.today_usage != $1.today_usage { return $0.today_usage > $1.today_usage }
            return $0.provider < $1.provider
        }
    }

    /// 1.65 (A3): `rows`, and one from this Mac's log scan for each enabled
    /// provider that has none (`scanBackedProviders`), in
    /// `mergeCloudWithLocal`'s order. 1.67: then an empty one for each enabled
    /// provider in `keptKinds` that still has none. Not priced:
    /// `applyCostScan` is. For the screen only, as `localDisplayProviders` is.
    nonisolated static func withScanBackedRows(
        _ rows: [ProviderUsage],
        scan: CostUsageScanResult?,
        enabledKinds: Set<ProviderKind>,
        keptKinds: Set<ProviderKind> = [],
        now: Date = Date()
    ) -> [ProviderUsage] {
        var added = scanBackedProviders(
            scan: scan, excluding: Set(rows.map(\.provider)), enabledKinds: enabledKinds, now: now)
        let present = Set((rows + added).map(\.provider))
        added += keptKinds.intersection(enabledKinds).map(\.rawValue)
            .filter { !present.contains($0) }
            .map { emptyRow($0) }
        guard !added.isEmpty else { return rows }
        return (rows + added).sorted {
            if $0.today_usage != $1.today_usage { return $0.today_usage > $1.today_usage }
            return $0.provider < $1.provider
        }
    }

    /// v1.59 (59-15 F1): one row per enabled provider that this Mac's
    /// session-log scan has rows for in the rolling week and that is not in
    /// `present`. The scan reads Claude Code's and Codex's logs, so these are
    /// at most a Claude and a Codex row.
    ///
    /// `today_usage` / `week_usage` are the scan's I/O tokens (input +
    /// output, as `applyCostScan` and the Cost Summary count them), not a
    /// quota percentage: there is no quota, so the card says its quota is
    /// unavailable and shows the collector's reason (`collectorOutcomes`)
    /// above it. The cost is left to `applyCostScan`. A provider switched off,
    /// by the user or the free plan's limit, gets no row.
    nonisolated static func scanBackedProviders(
        scan: CostUsageScanResult?,
        excluding present: Set<String>,
        enabledKinds: Set<ProviderKind>,
        now: Date
    ) -> [ProviderUsage] {
        guard let scan, !scan.entries.isEmpty else { return [] }
        let todayKey = DateRange.ymd(now)
        let weekCutoff = DateRange.rollingWeekStartYMD(from: now)
        var tokens: [String: (today: Int, week: Int)] = [:]
        for entry in scan.entries where entry.date >= weekCutoff {
            guard !present.contains(entry.provider),
                  let kind = ProviderKind(rawValue: entry.provider),
                  enabledKinds.contains(kind) else { continue }
            let io = entry.inputTokens + entry.outputTokens
            var sums = tokens[entry.provider, default: (today: 0, week: 0)]
            if entry.date == todayKey { sums.today += io }
            sums.week += io
            tokens[entry.provider] = sums
        }
        return tokens.keys.sorted().map { name in
            let sums = tokens[name] ?? (today: 0, week: 0)
            return emptyRow(name, today: sums.today, week: sums.week)
        }
    }

    /// A row without a quota: the card says that none is available and why
    /// (`collectorOutcomes`).
    nonisolated private static func emptyRow(_ name: String, today: Int = 0, week: Int = 0) -> ProviderUsage {
        ProviderUsage(
            provider: name,
            today_usage: today,
            week_usage: week,
            estimated_cost_today: 0,
            estimated_cost_week: 0,
            cost_status_today: "Unavailable",
            cost_status_week: "Unavailable",
            quota: nil,
            remaining: nil,
            status_text: "",
            trend: [],
            recent_sessions: [],
            recent_errors: [],
            metadata: ProviderMetadata(
                display_name: name,
                category: "cloud",
                supports_exact_cost: false,
                supports_quota: true
            )
        )
    }

    /// 1.67: `rows`, without the limits that have reset since they were read
    /// (`ProviderUsage.withoutPastLimits`), for a provider this Mac cannot read
    /// because its sign-in waits for the tool. Its row is still the last good
    /// read's. Other providers' rows are left as they are.
    nonisolated static func withoutPastLimits(
        _ rows: [ProviderUsage],
        outcomes: [ProviderKind: CollectorOutcome],
        now: Date
    ) -> [ProviderUsage] {
        rows.map { row in
            guard let kind = row.providerKind, outcomes[kind] == .notReady(.loginExpired) else { return row }
            return row.withoutPastLimits(now: now)
        }
    }

    /// The same for the accounts' rows: the server still has the last good
    /// read's for the account that waits.
    nonisolated static func withoutPastLimits(
        _ accounts: [ProviderAccountUsage],
        outcomes: [ProviderKind: CollectorOutcome],
        now: Date
    ) -> [ProviderAccountUsage] {
        accounts.map { account in
            guard outcomes[account.provider] == .notReady(.loginExpired) else { return account }
            return account.withoutPastLimits(now: now)
        }
    }

    /// v1.9.3: project per-provider token / cost from the JSONL scanner back
    /// into each `ProviderUsage` so cards show real numbers instead of the
    /// hardcoded `0 / "Unavailable"`. This is the bridge that codexbar uses.
    ///
    /// Behaviour:
    /// - For each provider in the scan, sum today's USD and week-to-date USD.
    /// - Replace `estimated_cost_today/week` and flip status to `"Estimated"`.
    /// - Token counts go to `today_usage`/`week_usage` the same way: the larger
    ///   of the row's (the account's; a collector's row has none) and the scan's.
    nonisolated static func applyCostScan(to providers: [ProviderUsage], scan: CostUsageScanResult?) -> [ProviderUsage] {
        applyCostScan(to: providers, scan: scan, now: Date())
    }

    /// Test-visible overload with injectable `now` so characterization tests
    /// aren't subject to midnight-rollover flakiness. Production callers use
    /// the no-argument form above, which defers to `Date()`.
    nonisolated static func applyCostScan(to providers: [ProviderUsage],
                                          scan: CostUsageScanResult?,
                                          now: Date) -> [ProviderUsage] {
        guard let scan, !scan.entries.isEmpty else { return providers }

        // v1.10 P2-6: date-window math centralised in `DateRange`.
        // Rolling week = today + previous 6 days inclusive (= 7 days).
        let todayKey   = DateRange.ymd(now)
        let weekCutoff = DateRange.rollingWeekStartYMD(from: now)

        struct Rollup { var todayCost: Double = 0; var weekCost: Double = 0
                        var todayTokens: Int = 0; var weekTokens: Int = 0 }
        var rollup: [String: Rollup] = [:]

        for entry in scan.entries {
            var r = rollup[entry.provider, default: Rollup()]
            // `input + output` for every provider, as
            // `CostUsageScanResult.totalTokens(for:)` counts them: that leaves
            // Claude's cache reads and writes out, while Codex's input already
            // holds its cached share. Cost is priced per component either way.
            let entryTokens = entry.inputTokens + entry.outputTokens
            if entry.date == todayKey {
                r.todayCost += entry.costUSD ?? 0
                r.todayTokens += entryTokens
            }
            if entry.date >= weekCutoff {
                r.weekCost += entry.costUSD ?? 0
                r.weekTokens += entryTokens
            }
            rollup[entry.provider] = r
        }

        return providers.map { provider in
            guard let r = rollup[provider.provider] else { return provider }

            // Combine local-scan + cloud cost so multi-device usage isn't
            // hidden by a smaller local roll-up. `max` avoids double-counting
            // because both sources represent the same window's total spend
            // (cloud-side aggregation already includes synced local data).
            let mergedCostToday = max(r.todayCost, provider.estimated_cost_today)
            let mergedCostWeek = max(r.weekCost, provider.estimated_cost_week)
            let statusToday = mergedCostToday > 0 ? "Estimated" : provider.cost_status_today
            let statusWeek = mergedCostWeek > 0 ? "Estimated" : provider.cost_status_week

            return ProviderUsage(
                provider: provider.provider,
                today_usage: max(provider.today_usage, r.todayTokens),
                week_usage: max(provider.week_usage, r.weekTokens),
                estimated_cost_today: mergedCostToday,
                estimated_cost_week: mergedCostWeek,
                estimated_cost_30_day: provider.estimated_cost_30_day,
                cost_status_today: statusToday,
                cost_status_week: statusWeek,
                quota: provider.quota,
                remaining: provider.remaining,
                plan_type: provider.plan_type,
                reset_time: provider.reset_time,
                tiers: provider.tiers,
                status_text: provider.status_text,
                trend: provider.trend,
                recent_sessions: provider.recent_sessions,
                recent_errors: provider.recent_errors,
                metadata: provider.metadata
            )
        }
    }

    nonisolated static func dumpMergeDiagnostic(cloud: [ProviderUsage], local: [CollectorResult], merged: [ProviderUsage]) {
        func snapshot(_ provider: ProviderUsage) -> [String: Any] {
            [
                "provider": provider.provider,
                "quota": provider.quota as Any,
                "remaining": provider.remaining as Any,
                "tiers_count": provider.tiers.count,
                "tiers": provider.tiers.map {
                    [
                        "name": $0.name,
                        "quota": $0.quota,
                        "remaining": $0.remaining,
                        "reset_time": $0.reset_time as Any,
                    ]
                },
                "plan_type": provider.plan_type as Any,
                "reset_time": provider.reset_time as Any,
                "today_usage": provider.today_usage,
            ]
        }

        let diagnostic: [String: Any] = [
            "timestamp": sharedISO8601Formatter.string(from: Date()),
            "cloud": cloud.map(snapshot),
            "local_collectors": local.map {
                [
                    "provider": $0.usage.provider,
                    "data_kind": String(describing: $0.dataKind),
                    "usage": snapshot($0.usage),
                ]
            },
            "merged": merged.map(snapshot),
        ]

        if let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys]),
           let string = String(data: data, encoding: .utf8) {
            try? string.write(
                toFile: NSTemporaryDirectory() + "clipulse_merge_diagnostic.json",
                atomically: true,
                encoding: .utf8
            )
        }
    }

    /// Internal rather than private so `CollectorErrorSilencingTests` can pin the
    /// locale-independence below.
    nonisolated static func shouldSilenceCollectorError(kind: ProviderKind, error: Error) -> Bool {
        // v1.16 §2.2: any collector that uses CollectorError.silentBackoff
        // (currently Gemini's expired-refresh-token path) is silenced
        // unconditionally for the backoff duration.
        if let collectorError = error as? CollectorError, collectorError.isSilent {
            return true
        }

        guard kind == .ollama else { return false }

        // An Ollama that is simply not running is the normal state for most
        // users, so its connection failures are not worth a log line. Decided by
        // domain and CODE, never by message: this used to fall back to
        // `localizedDescription == "Could not connect to the server."`, which is
        // English only — under a Chinese or Japanese system language the text is
        // localized, the comparison never matched, and a wrapped connection
        // failure was logged for those users and silenced for English ones.
        // The underlying error is checked too, which is what that string compare
        // was evidently reaching for.
        let unreachable: Set<Int> = [NSURLErrorCannotConnectToHost, NSURLErrorTimedOut,
                                     NSURLErrorNetworkConnectionLost]
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, unreachable.contains(nsError.code) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain, unreachable.contains(underlying.code) {
            return true
        }
        return false
    }

    private func observeHelperSync(onRefreshRequested: @escaping @MainActor () async -> Void) {
        helperSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: HelperIPC.didSyncNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.requestRefresh(using: onRefreshRequested)
            }
        }
    }
    #endif

    /// v1.10 P2-7 (+ v1.10.1 overlap audit): cancel any in-flight refresh
    /// stored in `refreshTask` before overwriting the handle — prevents a
    /// stacked queue when the scheduled timer fires during a long fetch
    /// or when a manual user-triggered refresh collides with either.
    ///
    /// Caveat: cooperative cancellation only SIGNALS the previous task;
    /// `onRefreshRequested` checks `Task.isCancelled` once early
    /// (see AppState.refreshAll) but network calls already in flight
    /// complete on their own. That's acceptable — the second launch will
    /// re-apply the payload, which is idempotent.
    ///
    /// Exposed as `internal` (not private) so AppState's public
    /// `requestRefresh()` can route manual refreshes through this same
    /// single-in-flight discipline.
    ///
    /// 1.60 (N2): `interaction` is bound for the whole refresh
    /// (`RefreshInteraction.current`). The timer, the adaptive tick and the
    /// helper's sync notice leave it `.background`; only
    /// `AppState.requestManualRefresh()` passes `.userInitiated`.
    @discardableResult
    func requestRefresh(
        _ interaction: RefreshInteraction = .background,
        using onRefreshRequested: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        refreshTask?.cancel()
        let task = Task { @MainActor in
            await RefreshInteraction.$current.withValue(interaction) {
                await onRefreshRequested()
            }
        }
        refreshTask = task
        return task
    }

    /// `internal nonisolated` (not `private`) so XCTest can call it
    /// directly without juggling `@MainActor` ceremony. Pure function —
    /// no side effects, no AppState observation, no StoreKit / network
    /// access — keeps the test surface tight.
    ///
    /// v1.51: `deviceCount` / `maxDevices` were removed from this signature.
    /// They produced a "Devices: 4/2" warning for a limit that does not
    /// exist — nothing consults tier when pairing a device, and the only
    /// real cap is a flat 20 applied to every tier
    /// (`migrate_v0.36_desktop_otp.sql:66`). Accusing a free user of
    /// exceeding a limit we never enforce is a false claim in the same
    /// family as the paywall bullets deleted in `SubscriptionView`. Do not
    /// reintroduce the parameters without a real enforcement site.
    nonisolated static func tierLimitWarning(
        activeProviderCount: Int,
        maxProviders: Int,
        currentTierName: String,
        tierResolutionState: TierResolutionState
    ) -> String? {
        // PR #18 follow-up: the banner is ONLY safe to show once the
        // tier is `.resolvedConfirmed`. `.unresolved` (singleton init
        // race / pre-auth state) and `.resolvedDegraded` (server /
        // receipt validator returned an error) both suppress.
        // Otherwise a Pro-entitled user whose receipt-validator
        // round-trip transiently fails would be accused of being
        // over the free plan limit on every refresh tick until the
        // next successful tier resolution.
        guard tierResolutionState == .resolvedConfirmed else {
            return nil
        }
        guard maxProviders >= 0, activeProviderCount > maxProviders else {
            return nil
        }
        // Copy explicitly says "CLI Pulse" + the localized tier name
        // ("Free", "Pro", "Team"). The pre-fix copy used the
        // lowercase rawValue ("Over free plan limits"), which is
        // visually indistinguishable from a Claude / Codex / other
        // provider Pro banner. CLI Pulse users frequently hold a
        // separate provider-side subscription (Claude Pro, Codex
        // Pro, etc.) that is unrelated to the CLI Pulse app
        // subscription tier — the banner must make clear that this
        // limit refers to the **CLI Pulse app** plan, not whatever
        // provider plan the user is enrolled in for code generation.
        //
        // v1.51: was a hardcoded English literal, which meant the app's
        // highest-intent copy was English-only for the five non-English
        // localizations the paywall itself ships.
        return L10n.menuBar.overPlanLimits(
            currentTierName,
            activeProviderCount,
            maxProviders
        )
    }

    /// "Active providers" for plan-limit gating purposes. Counts distinct
    /// `ProviderKind`s where any of:
    ///   (a) the server-reported `ProviderUsage` row shows non-zero usage
    ///       this period (today_usage / week_usage / cost), or a limit in use
    ///       that this Mac's own collector read (1.68: `collectorOutcomes`, of
    ///       the refresh `providers` came from). Without that condition a row
    ///       another Mac left in the account would start to count and warn, OR
    ///   (b) the local `ProviderConfig` is enabled AND has credentials
    ///       configured (apiKey or cookieSource).
    ///
    /// Why this exists: `providerConfigs.filter(\.isEnabled).count` was the
    /// previous gating signal. `ProviderConfig.defaults()` enables ALL 26
    /// known ProviderKinds, so users on the free plan saw "Providers: 26/3"
    /// after a fresh launch even when their actual provider usage was
    /// just Ollama + Claude. The toggles count is also the wrong thing for
    /// the plan-limit warning conceptually — the toggles are a UI grid, the
    /// plan limit caps actual billable provider usage.
    ///
    /// Dedup is keyed on `ProviderKind` (not raw string) so:
    ///   - Ollama with 20 local models → 1 (server collapses sessions to
    ///     one provider="Ollama" row already; we count it as 1 here)
    ///   - "Claude" string from server + Claude config with API key → 1
    ///   - same provider visible via 2 Macs (multi-device) → 1 (server
    ///     `provider_quotas` is keyed on (user_id, provider) UNIQUE, so
    ///     this is already deduped at the data layer)
    /// Server provider rows whose `provider` string doesn't map to any
    /// `ProviderKind` (legacy / typo / unknown future kind) are silently
    /// skipped — we'd rather undercount than over-warn the user.
    ///
    /// Note this is an "active providers" count for the WARNING surface
    /// only. `migrateProviderLimitsIfNeeded` continues to operate on the
    /// raw enabled-toggle count because that controls UI grid pruning,
    /// which is a different concern (Settings → Providers grid behaviour).
    nonisolated static func activeProviderCount(
        providers: [ProviderUsage],
        providerConfigs: [ProviderConfig],
        collectorOutcomes: [ProviderKind: CollectorOutcome] = [:]
    ) -> Int {
        var active = Set<ProviderKind>()

        // (a) server-side rows with any usage signal in the current period.
        for usage in providers {
            // Map raw provider string → canonical ProviderKind via Codable
            // raw-value lookup. Unknown strings drop out, and so do retired
            // providers' rows (an older build on another device can upload
            // them): a provider this build does not offer takes no plan slot.
            guard let kind = ProviderKind(rawValue: usage.provider), !kind.isRetired else { continue }
            let hasUsage = usage.today_usage > 0
                || usage.week_usage > 0
                || usage.estimated_cost_today > 0
                || usage.estimated_cost_week > 0
                || (usage.limitUsed > 0 && collectorOutcomes[kind] == .producedData)
            if hasUsage { active.insert(kind) }
        }

        // (b) local configs the user actively configured credentials for —
        // a provider that has credentials but no usage YET still counts
        // toward the plan limit (the user is set up to use it).
        for config in providerConfigs where config.isEnabled && config.hasCredentials {
            active.insert(config.kind)
        }

        return active.count
    }
}

extension AppState {
    /// 1.63 (A1): what a failed request shows, or nil to show nothing. A
    /// `CancellationError` means a sign-out or a new sign-in overtook the
    /// request: the session it was for is gone, and its text
    /// ("Swift.CancellationError error 1.") is never for the screen.
    ///
    /// 1.64 (SEN-1): nor is `SessionRefreshPostponed` on an iPhone: it is locked
    /// then, and nobody is looking. A Mac meets it while a keychain dialog is up
    /// (`SessionTokenStore.mayRotateNow`), and shows it: every request that comes
    /// here is one the user made, its change is lost, and answering the dialog
    /// is up to them. (The background refresh has a catch of its own.)
    nonisolated static func shownError(for error: Error, _ message: @autoclosure () -> String) -> String? {
        if error is CancellationError { return nil }
        #if !os(macOS)
        if error is SessionRefreshPostponed { return nil }
        #endif
        return message()
    }

    public func refreshAll() async {
        guard runtimeEnvironment.capabilities.allowsLiveCollection else {
            return
        }
        // 1.61: nothing to do while locked: a token refresh could not be
        // written, and nobody is looking. The unlock runs it.
        guard isProtectedDataAvailable() else {
            refreshOwedAfterUnlock = true
            return
        }
        // 1.61: a pair the Keychain refused earlier gets another chance first.
        saveUnsavedSessionTokens()
        #if os(macOS)
        let beganSignedIn = isAuthenticated
        #endif
        await dataRefreshManager.refreshAll(context: refreshContext(), callbacks: refreshCallbacks())
        #if os(macOS)
        // 1.65: somebody signed in while this one ran. It uploaded nothing, and
        // the sign-in's own refresh was skipped behind it.
        if !beganSignedIn, isAuthenticated, !isLoading, !Task.isCancelled {
            await dataRefreshManager.refreshAll(context: refreshContext(), callbacks: refreshCallbacks())
        }
        // Reconcile user-controlled account lifecycle after the visible
        // refresh. These writes are credential-free, lease-bound, and
        // best-effort; failed deletes remain in the durable per-user outbox.
        if isAuthenticated, !userId.isEmpty {
            let expectedUserID = userId
            await syncCurrentProviderAccountStatuses()
            await flushPendingProviderAccountDeletions(
                for: expectedUserID
            )
        }
        // Every helper cycle posts `didSyncNotificationName`, which starts a
        // refresh that ends here. The helper posts it just before its own
        // upload, whose status usually lands while this refresh is still
        // collecting; one that lands later is read at the end of the next.
        // That is what lets Settings show — and clear — "this Mac is no longer
        // paired" without being reopened.
        refreshThisMacPairing()
        // 1.61 (B5): the host name this Mac's rows carry (`HostIdentity`'s
        // cached one, which the refresh used too). Not signed out: there are
        // no rows then, and a sign-out cleared it.
        if !isDemoMode, isAuthenticated || isLocalMode {
            let hostName = await dataRefreshManager.thisMacHostName()
            if !isDemoMode, isAuthenticated || isLocalMode { refreshThisMacDevice(hostName: hostName) }
        }
        #endif
        // Let platform bridges (notably iOS's PhoneSessionManager) forward the
        // freshly-loaded snapshot to the Apple Watch via WCSession. No userInfo
        // — observers pull the current @Published values from AppState.
        NotificationCenter.default.post(name: .cliPulseDidRefresh, object: self)
    }

    /// v1.10.1 manual-refresh overlap fix: refreshes started from the UI
    /// should share the same single-in-flight
    /// discipline as the timer-driven refreshRequest path. Routing through
    /// `dataRefreshManager.requestRefresh` cancels any prior refreshTask
    /// before launching the new one, preventing stacked overlapping fetches
    /// when the user taps refresh while a timer-scheduled refresh is still
    /// in flight (or vice versa).
    ///
    /// Fire-and-forget by design — the Task is owned by DataRefreshManager.
    /// Do not `await` this; the Button is already disabled via `isLoading`.
    ///
    /// 1.60 (N2): this one runs as `.background` (a consent answer, a settings
    /// switch). The refresh buttons and ⌘R call `requestManualRefresh()`.
    @MainActor
    public func requestRefresh() {
        requestRefresh(.background)
    }

    /// 1.60 (N2): the refresh a person asked for — the refresh buttons and ⌘R
    /// on the Mac. The one refresh allowed to show the macOS Keychain dialog
    /// for a browser's Safe Storage item (`RefreshInteraction`), and since
    /// 1.64 (SEN-1) for Claude Code's keychain item; the Connect button asks
    /// on its own (`bypassCooldown`). A refresh the app starts after some
    /// other choice (a consent answer, a settings switch) stays
    /// `requestRefresh()`.
    ///
    /// 1.65: the buttons are off while a refresh runs, ⌘R is not. It would
    /// cancel that refresh and be skipped behind it, and nothing would follow
    /// until the next tick. On the Mac it waits for that one, and however often
    /// it is pressed meanwhile, one refresh follows.
    @MainActor
    public func requestManualRefresh() {
        #if os(macOS)
        guard isLoading else { return requestRefresh(.userInitiated) }
        guard waitingManualRefresh == nil else { return }
        waitingManualRefresh = Task {
            _ = await waitForCurrentRefresh()
            waitingManualRefresh = nil
            requestRefresh(.userInitiated)
        }
        #else
        requestRefresh(.userInitiated)
        #endif
    }

    /// 1.61 (B2): the refresh a sign-in or cold-launch session restore owes
    /// once it lets go of `isLoading`.
    ///
    /// Each holds the flag across `completeAuthenticatedSignIn`, so that
    /// helper's own `refreshAll()` was always skipped as `refresh_in_flight`,
    /// as was any timer tick, helper sync notice or screen's refresh that came
    /// in meanwhile. On a Mac whose menu was not opened, the first upload after
    /// launch then waited for the next scheduled refresh, up to 30 minutes.
    ///
    /// One refresh however many were skipped, and none when nothing was: a
    /// refresh that ran after the flag was let go needs no second one. None
    /// either when the holder ended with nothing to refresh (signed out, Demo).
    func runRefreshOwedWhenLoadingEnds() {
        guard dataRefreshManager.takeRefreshOwedWhenLoadingEnds(), refreshRoute != .noOp else { return }
        requestRefresh()
    }

    @MainActor
    private func requestRefresh(_ interaction: RefreshInteraction) {
        guard runtimeEnvironment.capabilities.allowsLiveCollection else {
            return
        }
        dataRefreshManager.requestRefresh(interaction, using: refreshRequest())
    }

    /// Until no refresh is running. False when cancelled meanwhile.
    func waitForCurrentRefresh() async -> Bool {
        while isLoading {
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return false }   // cancelled
        }
        return true
    }

    #if os(macOS)
    /// 1.65: whether this Mac's logs may be read now: the refresh's own rule.
    public var mayScanThisMac: Bool {
        LocalCollectionPolicy.allowsCollection(isAuthenticated: isAuthenticated, consent: localScanConsent)
    }

    /// v1.9.4: wipe the scanner cache and rebuild it from scratch. Use when
    /// the user has just granted a new bookmark, since prior sandbox-blocked
    /// runs may have recorded negative deltas that incremental scanning
    /// wouldn't undo. Then a whole refresh, for the quotas and the upload.
    public func forceRescanTokenCache() async {
        updateScannerFolderAccess()
        guard await rescanLogs() != nil else { return }
        await refreshAfterCurrent()
    }

    /// 1.65 (A3): clears the scanner's cache, reads the logs again, and shows
    /// what it found at once (`publishScanFirst`), without waiting for the
    /// refresh that may be running. Returns the scan, or nil when nothing may
    /// be read: after "Not now", before the question is answered, and in Demo.
    /// Until 1.64 Force Rescan and a folder grant in Settings read the logs
    /// after "Not now".
    ///
    /// The only rescan there is (`ForceRescanConsentTests`): every button goes
    /// through it, so none needs a check of its own. `scan` is a parameter so
    /// that a test can count the reads.
    @discardableResult
    func rescanLogs(
        scan: @MainActor () async -> CostUsageScanResult = {
            // Re-activate stored security-scoped bookmarks BEFORE scanning. The
            // folder-access grant only persists a bookmark; the cost scan reads via
            // FileManager and needs an ACTIVE security-scoped resource, else
            // fileExists(~/.claude/projects) returns false in the sandbox and
            // scanClaudeRoot silently bails → 0 usage. Resolving here makes a
            // same-session "grant + force re-scan" work without an app relaunch
            // (the user report: data present in ~/.claude/projects, authorized,
            // re-scanned, still nothing — because no resource was active).
            await BookmarkManager.shared.resolveAllBookmarks()
            return await CostUsageScanner.forceRescanAsync()
        }
    ) async -> CostUsageScanResult? {
        guard mayRescanLogs else { return nil }
        dataRefreshManager.forgetScanFirst()
        let fresh = await scan()
        // Asked again: the person may have signed out, answered "Not now" or
        // entered Demo meanwhile, and none of those may be shown this.
        guard mayRescanLogs else { return nil }
        // A refresh that started before this has an older scan, or none.
        scanGeneration &+= 1
        // That refresh's verdict is dropped with its scan (`refreshCallbacks`).
        // An empty rescan leaves the word to the refresh that follows it.
        if !fresh.entries.isEmpty { noteScanVerdict(.found) }
        publishScanFirst(fresh)
        return fresh
    }

    private var mayRescanLogs: Bool {
        runtimeEnvironment.capabilities.allowsLiveCollection && !isDemoMode && mayScanThisMac
    }

    /// 1.65 (A3): a refresh that starts once the one in flight has ended.
    /// `requestRefresh()` would cancel that one and then be skipped behind it,
    /// and nothing would follow until the next tick.
    public func refreshAfterCurrent() async {
        guard await waitForCurrentRefresh() else { return }
        await refreshAll()
    }

    /// 1.65 (A3): `needsScannerFolderAccess`, worked out now from the grants.
    /// Every refresh does it too; this is for the moments before one runs or
    /// says so: the answer to the scan question, a sign-in, a grant, and the
    /// bookmarks restored at launch. Writes only on a change.
    public func updateScannerFolderAccess(
        unreadable: @MainActor () -> Set<String> = { CostUsageScanner.logProvidersWithoutUsableFolderAccess() }
    ) {
        guard runtimeEnvironment.capabilities.allowsLiveCollection else { return }
        setScannerFolderAccessNeeded(mayRescanLogs && CostUsageScanner.lacksEveryLogFolder(unreadable()))
    }

    /// The one writer of a yes. Never after "Not now" or in Demo, also when a
    /// refresh that began before that answer says so.
    func setScannerFolderAccessNeeded(_ needed: Bool) {
        let needed = needed && !isDemoMode && mayScanThisMac
        if needsScannerFolderAccess != needed { needsScannerFolderAccess = needed }
    }

    /// 1.65 (A3): shows this Mac's log scan now, over the rows on screen,
    /// instead of at the end of a refresh that first waits for the quota
    /// collectors (up to 240 s). On screen only: no upload, no alert, and the
    /// refresh's own state (`isLoading`, `lastRefresh`) is left alone.
    func publishScanFirst(_ scan: CostUsageScanResult) {
        showScan(scan)
        // Signed out and not in local mode: there is no dashboard to fill.
        guard refreshRoute != .noOp else { return }
        buildProviderDetails()
        updateCostSummary()
        applyCostSummaryToDashboard()
    }

    /// `scan` as this Mac's scan, its costs on the rows, a row for each
    /// enabled provider that has none, and a dashboard if there is none to put
    /// them on.
    private func showScan(_ scan: CostUsageScanResult) {
        costUsageScanResult = scan.entries.isEmpty ? nil : scan
        guard refreshRoute != .noOp else { return }
        guard !scan.entries.isEmpty else {
            // The rows keep what the last scan found until the next refresh,
            // and so does their sum on the tile.
            if let dash = dashboardAsRead {
                dashboardAsRead = Self.rebuilt(
                    dash,
                    usageToday: providers.reduce(0) { $0 + $1.today_usage },
                    costToday: dash.total_estimated_cost_today,
                    costStatus: dash.cost_status,
                    breakdown: dash.provider_breakdown,
                    risk_signals: dash.risk_signals
                )
            }
            return
        }
        let before = Set(providers.map(\.provider))
        providers = DataRefreshManager.applyCostScan(
            to: DataRefreshManager.withScanBackedRows(
                providers,
                scan: scan,
                enabledKinds: Set(providerConfigs.filter(\.isEnabled).map(\.kind))
            ),
            scan: scan
        )
        let added = providers.filter { !before.contains($0.provider) }
        if refreshRoute == .localOnly {
            // What this route's payload says at its end. Until then a Mac that
            // is signed in and not paired has no tabs to show the rows on.
            isLocalMode = true
        } else {
            locallySupplementedProviders.formUnion(added.map(\.provider))
        }
        let dash = dashboardAsRead ?? Self.emptyLocalDashboard
        // `applyCostSummaryToDashboard` follows: it builds the breakdown from
        // the rows, and takes today's totals from the Cost Summary.
        dashboardAsRead = Self.rebuilt(
            dash,
            // The rows', which keep an earlier scan's tokens for today.
            usageToday: providers.reduce(0) { $0 + $1.today_usage },
            costToday: dash.total_estimated_cost_today,
            costStatus: dash.cost_status,
            breakdown: dash.provider_breakdown,
            // Asked again: "No AI tools detected" beside logs that were just
            // read is false.
            risk_signals: DashboardRiskSignals.local(
                foundSessions: !sessions.isEmpty,
                foundProviderData: !providers.isEmpty,
                foundScanRows: true,
                needsFolderAccess: false)
        )
    }

    /// What the Overview stands on when the first figures come from the logs
    /// and no refresh has ended yet.
    private static let emptyLocalDashboard = DashboardSummary(
        total_usage_today: 0, total_estimated_cost_today: 0, cost_status: "Estimated",
        total_requests_today: 0, active_sessions: 0, online_devices: 1, unresolved_alerts: 0,
        provider_breakdown: [],
        top_projects: [],
        trend: [],
        recent_activity: [],
        risk_signals: [],
        alert_summary: AlertSummaryDTO(critical: 0, warning: 0, info: 0)
    )
    #endif

    public func acknowledgeAlert(_ alert: AlertRecord) async {
        if isDemoMode {
            if let idx = alerts.firstIndex(where: { $0.id == alert.id }) {
                alerts[idx] = demoUpdateAlert(
                    alerts[idx],
                    isRead: true,
                    acknowledgedAt: sharedISO8601Formatter.string(from: Date())
                )
            }
            return
        }
        do {
            _ = try await api.acknowledgeAlert(id: alert.id)
            await refreshAll()
        } catch {
            if let shown = Self.shownError(for: error, error.localizedDescription) { lastError = shown }
        }
    }

    public func resolveAlert(_ alert: AlertRecord) async {
        await resolveAlert(alert, skipRefresh: false)
    }

    /// v1.10.6: internal variant that skips the full `refreshAll()` at the end.
    /// Used by `resolveAlerts(_:)` to batch N resolves into a single refresh —
    /// otherwise "Resolve All" would issue N back-to-back network fetches.
    private func resolveAlert(_ alert: AlertRecord, skipRefresh: Bool) async {
        // Demo first. The demo's quota row carries a real `quota-` id, and the
        // branch below persists its suppression to UserDefaults, where it would
        // outlive Demo and silence that same alert for the account signed in next.
        if isDemoMode {
            if let idx = alerts.firstIndex(where: { $0.id == alert.id }) {
                alerts[idx] = demoUpdateAlert(alerts[idx], isRead: true, isResolved: true)
            }
            return
        }
        // Locally-generated alerts (id prefix `quota-`) don't exist server-side,
        // so `api.resolveAlert` would no-op and the alert would re-fire on the
        // next quota evaluation. Persist a local suppression instead. 1.68: to
        // the reset the alert names, for that is the period the user saw. It
        // used to be 180 days, in which the limit was silent at that threshold.
        if alert.id.hasPrefix("quota-") {
            let now = dataRefreshManager.clock()
            suppressAlert(
                id: alert.id,
                until: AlertPresentation.quotaReset(of: alert)
                    .map { AlertSuppression.end(ofPeriodThatResetsAt: $0, dismissedAt: now) } ?? .distantFuture,
                now: now)
            if let idx = alerts.firstIndex(where: { $0.id == alert.id }) {
                alerts.remove(at: idx)
            }
            return
        }
        do {
            _ = try await api.resolveAlert(id: alert.id)
            if !skipRefresh {
                await refreshAll()
            }
        } catch {
            if let shown = Self.shownError(for: error, error.localizedDescription) { lastError = shown }
        }
    }

    /// v1.10.6: resolve a batch of alerts with a single terminal refresh.
    /// "Resolve All" on both macOS and iOS calls this. The per-alert network
    /// writes run concurrently; the UI refreshes exactly once at the end.
    public func resolveAlerts(_ alertsToResolve: [AlertRecord]) async {
        guard !alertsToResolve.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for alert in alertsToResolve {
                group.addTask { [weak self] in
                    await self?.resolveAlert(alert, skipRefresh: true)
                }
            }
        }
        // Skip the final refresh for demo mode (no network) and when the batch
        // was entirely local `quota-*` suppressions (handled in-memory above).
        let needsRefresh = !isDemoMode && alertsToResolve.contains { !$0.id.hasPrefix("quota-") }
        if needsRefresh {
            await refreshAll()
        }
    }

    public func snoozeAlert(_ alert: AlertRecord, minutes: Int) async {
        // Demo first, for the same reason as `resolveAlert`: a demo snooze must
        // not persist a suppression that a real `quota-` alert would inherit.
        if isDemoMode {
            if let idx = alerts.firstIndex(where: { $0.id == alert.id }) {
                let until = sharedISO8601Formatter.string(from: Date().addingTimeInterval(Double(minutes) * 60))
                alerts[idx] = demoUpdateAlert(alerts[idx], isRead: true, snoozedUntil: until)
            }
            return
        }
        if alert.id.hasPrefix("quota-") {
            let now = dataRefreshManager.clock()
            suppressAlert(id: alert.id, until: now.addingTimeInterval(Double(minutes) * 60), now: now)
            if let idx = alerts.firstIndex(where: { $0.id == alert.id }) {
                alerts.remove(at: idx)
            }
            return
        }
        do {
            _ = try await api.snoozeAlert(id: alert.id, minutes: minutes)
            await refreshAll()
        } catch {
            if let shown = Self.shownError(for: error, error.localizedDescription) { lastError = shown }
        }
    }

    // MARK: - Local alert suppression helpers (v1.9.3, extended v1.9.7 P1-3)

    /// Persist a local-only suppression for an alert ID. `Date.distantFuture`
    /// means "until something ends it" (`bindResolvedQuotaAlerts`).
    /// v1.9.7 P1-3: records `dismissedAt = now` so distantFuture entries can
    /// be recycled after `permanentSuppressionRetentionDays`.
    public func suppressAlert(id: String, until: Date, now: Date = Date()) {
        suppressedAlertIDs[id] = SuppressionEntry(until: until, dismissedAt: now)
        saveSuppressedAlertIDs()
    }

    /// Currently-active local suppressions (i.e. not expired). Side-effect:
    /// expired entries are pruned from `suppressedAlertIDs`.
    ///
    /// Two separate TTL rules:
    ///   - **Time-boxed** entries (e.g. "snooze for 60 minutes") expire when
    ///     `now >= until`.
    ///   - **Permanent** entries (`until == .distantFuture`) expire when
    ///     `now >= dismissedAt + permanentSuppressionRetentionDays`, so stale
    ///     IDs don't accumulate in UserDefaults forever.
    public func activeSuppressedAlertIDs(now: Date = Date()) -> Set<String> {
        let before = suppressedAlertIDs.count
        let result = Self.prunedSuppressions(suppressedAlertIDs, now: now)
        suppressedAlertIDs = result.kept
        if suppressedAlertIDs.count != before { saveSuppressedAlertIDs() }
        return result.active
    }

    /// 1.68: ties the quota alerts resolved for good to the period just read
    /// (`AlertSuppression.bindingPermanent`), those of earlier versions among them.
    private func bindResolvedQuotaAlerts(to providers: [ProviderUsage]) {
        let bound = AlertSuppression.bindingPermanent(
            suppressedAlertIDs, to: AlertGenerator.quotaReadings(of: providers, now: dataRefreshManager.clock()))
        guard bound != suppressedAlertIDs else { return }
        suppressedAlertIDs = bound
        saveSuppressedAlertIDs()
    }

    public func saveSuppressedAlertIDs() {
        // v2 schema: [id: [until_ts, dismissedAt_ts]].
        let payload = suppressedAlertIDs.mapValues { entry in
            [entry.until.timeIntervalSince1970, entry.dismissedAt.timeIntervalSince1970]
        }
        UserDefaults.standard.set(payload, forKey: Self.suppressedAlertsV2Key)
        // Clear the old v1 key so it stops re-seeding stale data on downgrade+upgrade.
        UserDefaults.standard.removeObject(forKey: Self.suppressedAlertsKey)
    }

    public func loadSuppressedAlertIDs() {
        // Prefer v2. Each value is [until_ts, dismissedAt_ts].
        if let dict = UserDefaults.standard.dictionary(forKey: Self.suppressedAlertsV2Key) as? [String: [Double]] {
            suppressedAlertIDs = dict.compactMapValues { pair in
                guard pair.count == 2 else { return nil }
                return SuppressionEntry(
                    until: Date(timeIntervalSince1970: pair[0]),
                    dismissedAt: Date(timeIntervalSince1970: pair[1])
                )
            }
            return
        }
        // v1 fallback: [id: until_ts]. No dismissedAt on disk, so stamp it
        // as "now" — worst case, distantFuture entries get the full 180-day
        // grace period starting now, which is acceptable for migration.
        guard let v1Dict = UserDefaults.standard.dictionary(forKey: Self.suppressedAlertsKey) as? [String: Double] else { return }
        let migratedAt = Date()
        suppressedAlertIDs = v1Dict.mapValues { ts in
            SuppressionEntry(
                until: Date(timeIntervalSince1970: ts),
                dismissedAt: migratedAt
            )
        }
        saveSuppressedAlertIDs()  // writes v2 + removes v1
    }

    public func startRefreshLoop() {
        guard runtimeEnvironment.capabilities.allowsLiveCollection else {
            return
        }
        // v1.40 PR-8: refreshInterval == 0 is the "Adaptive" sentinel.
        if refreshInterval == 0 {
            dataRefreshManager.startAdaptiveLoop(onRefreshRequested: refreshRequest())
        } else {
            dataRefreshManager.startRefreshLoop(interval: refreshInterval, onRefreshRequested: refreshRequest())
        }
    }

    public func stopRefreshLoop() {
        dataRefreshManager.stopRefreshLoop()
    }

    public func updateRefreshInterval(_ seconds: Int) {
        refreshInterval = seconds
        guard runtimeEnvironment.capabilities.allowsLiveCollection else {
            return
        }
        if seconds == 0 {
            // Adaptive — gate on the same auth/local-mode condition as the fixed path.
            if isAuthenticated || isLocalMode {
                dataRefreshManager.startAdaptiveLoop(onRefreshRequested: refreshRequest())
            }
        } else {
            dataRefreshManager.updateRefreshInterval(
                seconds,
                isAuthenticated: isAuthenticated,
                isLocalMode: isLocalMode,
                onRefreshRequested: refreshRequest()
            )
        }
    }

    /// v1.40 PR-8: called when the menu-bar popover activates, so the adaptive
    /// cadence can shorten to the recent-interaction window.
    public func notePopoverActivated() {
        dataRefreshManager.noteMenuOpened()
        // 1.61 (B3): a restore that could not reach the server tries now.
        retryDeferredSessionRestoreNow()
    }

    /// v1.40 PR-8: one-time — a FRESH install (no explicit refresh-interval ever
    /// stored) defaults to Adaptive. Existing users who explicitly picked an
    /// interval keep it; the guard flag means this runs at most once.
    func applyAdaptiveRefreshDefaultIfFreshInstall() {
        // macOS only — Adaptive keys off menu-bar popover recency, which iOS has
        // no equivalent of (it would degenerate to always-30 min there).
        #if os(macOS)
        guard !refreshAdaptiveDefaultApplied else { return }
        refreshAdaptiveDefaultApplied = true
        // "Fresh install" = no explicit interval EVER stored AND onboarding not yet
        // completed. The onboarding flag is what distinguishes a genuinely new
        // install from an existing user who simply kept the shipped default (their
        // interval key is also absent) — so existing users are NOT switched.
        let hasExplicitInterval = UserDefaults.standard.object(forKey: "cli_pulse_refresh_interval") != nil
        let onboardingCompleted = UserDefaults.standard.bool(forKey: "cli_pulse_onboarding_completed")
        if Self.shouldDefaultToAdaptive(hasExplicitInterval: hasExplicitInterval,
                                        onboardingCompleted: onboardingCompleted) {
            refreshInterval = 0   // Adaptive
        }
        #endif
    }

    /// Pure decision for the fresh-install Adaptive default (testable).
    nonisolated static func shouldDefaultToAdaptive(hasExplicitInterval: Bool, onboardingCompleted: Bool) -> Bool {
        !hasExplicitInterval && !onboardingCompleted
    }

    /// Called when the user opens the Alerts tab.
    ///
    /// This is the trigger for notification authorization, on the Mac together
    /// with the switches in Settings › Notifications (1.67) and "Allow
    /// Notifications…" there and on Overview (1.68,
    /// `MacNotificationPermission.ask`). It is deliberately
    /// *not* app launch (iter8: prompting pre-auth printed "Session expired"
    /// onto the login screen) and no longer the Remote Control switch (which,
    /// since approvals were retired, sends no notification of any kind).
    ///
    /// Opening Alerts is the moment that satisfies every constraint at once:
    /// the app is foreground, the user is signed in (or on a Mac in local
    /// mode), and they are looking at precisely the thing the notifications
    /// would be about. Consulting it on every appearance is safe —
    /// `requestNotificationPermission()` only calls through on
    /// `.notDetermined`, so a user who has already answered is never asked
    /// twice.
    public func alertsTabDidAppear() {
        guard AlertNotificationPolicy.shouldRequestAuthorization(
            isAuthenticated: mayAskToNotify,
            notificationsEnabled: notificationsEnabled
        ) else { return }
        requestNotificationPermission()
    }

    /// The sign-in rule below is about the push token, which a Mac doesn't
    /// have. A Mac in local mode has alerts of its own (1.67). Demo is signed
    /// in too, to sample data, and the system asks only once (1.68): that
    /// question is for the account that comes after it.
    var mayAskToNotify: Bool {
        guard !isDemoMode else { return false }
        #if os(macOS)
        return isAuthenticated || isLocalMode
        #else
        return isAuthenticated
        #endif
    }

    /// Ask the user for local notification permission and (on iOS) trigger
    /// APNs registration on grant.
    ///
    /// Auth contract (iter8 hotfix): pre-auth callers used to surface a
    /// "Session expired" error on the login screen because the APNs
    /// registration that follows here would race the JWT and fail.
    /// We now refuse to even prompt unless the user is signed in, so
    /// the system permission alert never appears for unauthenticated
    /// launches; a Mac in local mode may ask too (`mayAskToNotify`).
    /// Callers (`alertsTabDidAppear`, post-auth replay from
    /// `applyAuthenticatedState`) gate on the right product moment.
    public func requestNotificationPermission() {
        guard mayAskToNotify else {
            // Don't prompt unauthenticated users — alerts are a
            // server-side feature they have no rows for yet, and the downstream
            // registerForRemoteNotifications → syncPushToken chain would
            // otherwise hit the server without a JWT. The
            // pendingPushTokenRegistration cache covers users who DID
            // somehow get a token delivered (e.g. permission was granted
            // on a previous install) — `flushPendingPushTokenIfAvailable`
            // replays after auth.
            return
        }
        // xctest defense: UNUserNotificationCenter.requestAuthorization
        // depends on a usernotificationsd connection that doesn't exist
        // (or hangs) inside a headless xctest binary, so any test that
        // sets up an authenticated AppState and triggers this path would
        // hang the suite. Detect xctest via the standard env var Apple
        // sets and short-circuit there.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        // iter10 hotfix (2026-04-29): only call `requestAuthorization`
        // when the system status is `.notDetermined`. After the user has
        // granted or denied once, iOS will never re-show the system
        // dialog regardless of how many times we call it — but going
        // through the full request path on every Remote-Control toggle
        // is wasteful and (more importantly) closes the door on any
        // future regression where a callsite mistakenly fires this in
        // a loop (e.g. a tier-change observer or a refresh-cycle
        // callback). On `.authorized` we skip straight to APNs
        // registration; on `.denied` we no-op so we don't keep nagging
        // the platform; on `.notDetermined` we run the original prompt.
        #if os(macOS)
        guard let center = LiveMacNotices.center else { return }
        #else
        let center = UNUserNotificationCenter.current()
        #endif
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    // v0.32: also register for APNs so Remote Approvals can push.
                    // Only meaningful on iOS (UIApplication is iOS-only); macOS
                    // uses local notifications only for now. We register
                    // unconditionally on permission grant — the registered token
                    // is only USED server-side when remoteControlEnabled=true,
                    // and the registration cost is essentially free if Remote
                    // Control is off (token sits in app_push_tokens but no push
                    // ever fires).
                    #if os(iOS)
                    guard granted else { return }
                    DispatchQueue.main.async {
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                    #else
                    _ = granted
                    #endif
                }
            case .authorized, .provisional, .ephemeral:
                // Already-granted state: skip the request (which would be
                // a no-op anyway) and go directly to APNs registration so
                // a fresh install/reinstall picks up the existing grant.
                #if os(iOS)
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
                #endif
            case .denied:
                // User has explicitly denied. Never re-ask.
                break
            @unknown default:
                break
            }
        }
    }

    func updateCostSummary() {
        // Calculate subscription costs from enabled providers' plan_type
        let subscriptions = calculateSubscriptions()
        let subTotal = subscriptions.reduce(0) { $0 + $1.monthlyCost }
        // 1.68: utilization is a counted cost against the plan's price. A plan
        // whose cost nothing counts (`ProviderUsage.hasCostSource`: Cursor,
        // Copilot) has no line there: "$0.00, 0% utilized" read as a plan nobody
        // uses. The Subscriptions list and its total keep the price.
        let countedProviders = Set(providers.filter(\.hasCostSource).map(\.provider))

        if let scan = costUsageScanResult, !scan.entries.isEmpty {
            // Use precise data from local JSONL log scanning.
            //
            // v1.57: every per-provider figure here is the provider card's
            // (`ProviderCardUsageBuilder`, built here as the card builds it):
            // day by day, the larger of this Mac's own count and the
            // account's synced one, added up over the window. This used to
            // take this Mac's count whenever it had one, so on an account used
            // on two Macs the Providers tab's cost bar and the Overview said
            // this Mac's Today while the Codex card beside them said both
            // Macs'. The 30 days are the server's 30 days (today and the 29
            // before), not the scan's 31 day keys.
            let windows = ProviderUsageWindows(now: Date())
            let todayKey = windows.todayKey
            let windowEntries = scan.entries.filter { windows.contains($0.date, in: .thirtyDays) }
            let todayEntries = windowEntries.filter { $0.date == todayKey }
            let cloudRows = isAuthenticated ? dailyUsage : []
            var usageByProvider: [String: ProviderUsage] = [:]
            for provider in providers where usageByProvider[provider.provider] == nil {
                usageByProvider[provider.provider] = provider
            }
            let cardNames = Set(windowEntries.map(\.provider))
                .union(cloudRows.map(\.provider))
                .union(providers.filter {
                    $0.estimated_cost_today > 0 || $0.estimated_cost_week > 0 || $0.estimated_cost_30_day > 0
                }.map(\.provider))
            var cards: [String: ProviderCardUsage] = [:]
            for name in cardNames {
                cards[name] = ProviderCardUsageBuilder.build(
                    provider: name, usage: usageByProvider[name],
                    scanEntries: windowEntries, cloudRows: cloudRows,
                    readsCloud: isAuthenticated, windows: windows)
            }

            var todayByProv: [String: Double] = [:]
            let todayScanNames = Set(todayEntries.map(\.provider))
            for (name, card) in cards {
                let cost = card.today.cost ?? 0
                if cost > 0 || todayScanNames.contains(name) {
                    todayByProv[name] = cost
                }
            }
            let todayByProvider = todayByProv.map { ($0.key, $0.value) }
            let todayTotal = todayByProv.values.reduce(0, +)

            var thirtyDayByProv: [String: Double] = [:]
            let windowScanNames = Set(windowEntries.map(\.provider))
            for (name, card) in cards {
                // Counted, or nothing, as on the card. 1.68: no longer 4.3 weeks
                // where nothing counted the 30 days.
                let cost = card.thirtyDays.cost ?? 0
                if cost > 0 || windowScanNames.contains(name) {
                    thirtyDayByProv[name] = cost
                }
            }
            let thirtyDayByProvider = thirtyDayByProv.map { ($0.key, $0.value) }
            let thirtyDayTotal = thirtyDayByProv.values.reduce(0, +)
            // Whether a 30-day figure holds more than this Mac counted: the By
            // Model rows below, this Mac's alone, then say whose they are.
            // Usually because another device's synced usage is in it; also for
            // a provider this Mac does not scan. Either way By Model does not
            // add up to it. Half a cent of slack for the sums' rounding.
            var thisMacThirtyDay: [String: Double] = [:]
            for entry in windowEntries {
                thisMacThirtyDay[entry.provider, default: 0] += entry.costUSD ?? 0
            }
            let thirtyDayIncludesOtherDevices = thirtyDayByProv.contains { name, cost in
                cost > (thisMacThirtyDay[name] ?? 0) + 0.005
            }

            // Token totals, provider by provider under the same rule: this
            // Mac's scan and the account's rows (I/O).
            let todayTokens = cards.values.reduce(0) { $0 + ($1.today.ioTokens ?? 0) }
            let thirtyDayTokens = cards.values.reduce(0) { $0 + ($1.thirtyDays.ioTokens ?? 0) }

            // Subscription utilization (API equiv cost vs subscription price):
            // the provider's 30-day figure above. A plan covers the account,
            // so every device's usage counts against it.
            let utilization: [SubscriptionUtilization] = subscriptions.compactMap { sub in
                let apiCost = thirtyDayByProv[sub.provider]
                guard sub.monthlyCost > 0, apiCost != nil || countedProviders.contains(sub.provider) else { return nil }
                return SubscriptionUtilization(
                    provider: sub.provider, plan: sub.plan,
                    apiEquivCost: apiCost ?? 0, subscriptionCost: sub.monthlyCost)
            }.sorted { $0.utilizationPercent > $1.utilizationPercent }

            // Per-model cost breakdown. v1.9.4 (second revision): skip the
            // synthetic `__claude_msg__` bucket — it's a raw-event counter,
            // not a real model, and would render as a literal "__claude_msg__"
            // row in the By Model section.
            var modelAgg: [String: (cost: Double, input: Int, output: Int, cached: Int)] = [:]
            for entry in windowEntries {
                // Use the string literal so this compiles on iOS (where
                // CostUsageScanner is macOS-only). Kept in sync with the
                // scanner constant; if it changes, update both places.
                if entry.model == "__claude_msg__" { continue }
                let key = entry.model.isEmpty ? entry.provider : entry.model
                var agg = modelAgg[key, default: (0, 0, 0, 0)]
                agg.cost += entry.costUSD ?? 0
                agg.input += entry.inputTokens
                agg.output += entry.outputTokens
                agg.cached += entry.cachedTokens
                modelAgg[key] = agg
            }
            let costByModel = modelAgg.map { ModelCostDetail(
                model: $0.key, cost: $0.value.cost,
                inputTokens: $0.value.input, outputTokens: $0.value.output,
                cachedTokens: $0.value.cached
            )}.sorted { $0.cost > $1.cost }

            costSummary = CostSummary(
                todayTotal: todayTotal,
                todayByProvider: todayByProvider,
                thirtyDayTotal: thirtyDayTotal,
                thirtyDayByProvider: thirtyDayByProvider,
                isPrecise: true,
                subscriptionTotal: subTotal,
                subscriptionByProvider: subscriptions,
                grandTotal: subTotal + thirtyDayTotal,
                todayTokens: todayTokens,
                todayTokensByProvider: cards.compactMapValues { $0.today.ioTokens },
                thirtyDayTokens: thirtyDayTokens,
                utilization: utilization,
                costByModel: costByModel,
                thirtyDayIncludesOtherDevices: thirtyDayIncludesOtherDevices,
                // v1.51 — this is the ONLY branch that may claim coverage: we
                // scanned the JSONL ourselves, so we know which entries had a
                // rate. The cloud-estimate branch below deliberately leaves
                // this `.unknown`; see `CostCoverage`.
                coverage: CostCoverage.from(entries: windowEntries),
                todayCoverage: CostCoverage.from(entries: todayEntries)
            )
            return
        }

        // Fallback: use API-provided estimates.
        // v1.10.6: the 30 days are the server's, from daily_usage_metrics.
        // Rows only for providers with a cost, as the scan branch above keeps
        // them: a quota-only provider (Gemini, whose cost is "Unavailable")
        // drew a "$0.00" row, which read as "costs nothing".
        let todayByProvider = providers
            .map { ($0.provider, $0.estimated_cost_today) }
            .filter { $0.1 > 0 }
        let todayTotal = todayByProvider.reduce(0) { $0 + $1.1 }
        let thirtyDayByProvider = providers
            .map { ($0.provider, $0.estimated_cost_30_day) }
            .filter { $0.1 > 0 }
        let thirtyDayTotal = thirtyDayByProvider.reduce(0) { $0 + $1.1 }

        // v1.10.7: derive Subscription Utilization from the 30-day fallback
        // totals so iPhone (cloud-only) and any other client without a local
        // JSONL scan can still render the Utilization section of the Cost
        // Summary card. The local-scan branch above already populates this
        // precisely; this is the estimate path.
        let thirtyDayLookup = thirtyDayByProvider.reduce(into: [String: Double]()) {
            $0[$1.0, default: 0] += $1.1
        }
        let utilization: [SubscriptionUtilization] = subscriptions.compactMap { sub in
            guard sub.monthlyCost > 0, countedProviders.contains(sub.provider) else { return nil }
            let apiCost = thirtyDayLookup[sub.provider] ?? 0
            return SubscriptionUtilization(
                provider: sub.provider,
                plan: sub.plan,
                apiEquivCost: apiCost,
                subscriptionCost: sub.monthlyCost
            )
        }.sorted { $0.utilizationPercent > $1.utilizationPercent }

        costSummary = CostSummary(
            todayTotal: todayTotal,
            todayByProvider: todayByProvider,
            thirtyDayTotal: thirtyDayTotal,
            thirtyDayByProvider: thirtyDayByProvider,
            isPrecise: false,
            subscriptionTotal: subTotal,
            subscriptionByProvider: subscriptions,
            grandTotal: subTotal + thirtyDayTotal,
            utilization: utilization
        )
    }

    private func calculateSubscriptions() -> [(provider: String, plan: String, monthlyCost: Double)] {
        let enabledNames = Set(providerConfigs.filter(\.isEnabled).map(\.kind.rawValue))
        var result: [(provider: String, plan: String, monthlyCost: Double)] = []
        for provider in providers where enabledNames.contains(provider.provider) {
            if let plan = provider.plan_type,
               let cost = SubscriptionPricing.monthlyCost(provider: provider.provider, plan: plan),
               cost > 0 {
                result.append((provider: provider.provider, plan: plan, monthlyCost: cost))
            }
        }
        return result.sorted { $0.monthlyCost > $1.monthlyCost }
    }

    func publishWidgetData() {
        guard runtimeEnvironment.capabilities.allowsWidgetPublishing else {
            return
        }
        // 1.65: nothing for a signed-out app: after `clearWidgetData`, Siri
        // would read its zeros out as today's figures.
        guard isAuthenticated || isLocalMode else { return }
        let data = widgetPayload()

        // Skip redundant publishes: when only `lastUpdated` differs nothing
        // user-visible changed, so there's no reason to wake cfprefsd or the
        // widget process. (The published "updated" timestamp then advances
        // only on real changes — honest for an at-a-glance surface.)
        if let last = lastPublishedWidgetData, last.hasSameContent(as: data) {
            return
        }
        lastPublishedWidgetData = data

        guard let encoded = try? JSONEncoder().encode(data) else { return }

        // Off the main thread: the synchronous app-group set() + timeline
        // reload was the APPLE-MACOS-9 main-thread block.
        let store = storeWidgetData
        Self.widgetWriteQueue.async { store(encoded) }
    }

    /// 1.65: takes back what `publishWidgetData` wrote. Up to 1.64 the widgets
    /// and Siri kept the last account's figures after a sign-out, and Demo's
    /// after leaving it, until somebody signed in again.
    func clearWidgetData() {
        // Also where nothing is published: the next account's first payload may
        // equal this one's, and the dedupe would then leave the widgets empty.
        lastPublishedWidgetData = nil
        guard runtimeEnvironment.capabilities.allowsWidgetPublishing else {
            return
        }
        // On the writes' own serial queue: a publish submitted before this
        // cannot land after it.
        let store = storeWidgetData
        Self.widgetWriteQueue.async { store(nil) }
    }

    /// What `publishWidgetData` writes, without writing it.
    func widgetPayload(converter: CurrencyConverter = .shared) -> PublishedWidgetData {
        // Not a quota nobody measured (`isPlaceholderQuota`): it has no usage
        // either, and a widget would list a tool with nothing to show. A row with
        // usage and no quota (one read from this Mac's logs, `scanBackedProviders`)
        // stays, as its usage is real. Its `percent` is then a 0 nobody
        // measured: the widgets draw no ring or headline share for it
        // (`WidgetProviderData.hasQuota`), only a bar for a window it has
        // (`WidgetProviderData.hasShare`), and Siri says its usage. A quota
        // without a reading (`hasQuotaReading`: 100 of 100 that no window
        // backs) is sent as none.
        let measured = providers.filter { !$0.isPlaceholderQuota }
        // Switched off: this app has a switch for the tool, and it is off. A
        // tool without one (added after this list was saved, or unknown to this
        // version) was switched off by nobody.
        let switchedOff = Set(providerConfigs.map(\.kind.rawValue)).subtracting(enabledProviderNames)
        let on = measured.filter { !switchedOff.contains($0.provider) }
        let costs = costSummary.thirtyDayByProvider
        // 1.68: the widgets about one provider take the first row, so it is the
        // one the menu bar's rule picks (`mostUsed`): the most used with a share
        // to draw, else the most used. The others keep their order. All are
        // sent, also those switched off: Siri answers for any of them.
        let first = (Self.mostUsed(among: on, thirtyDayCosts: costs, needsQuota: true)
            ?? Self.mostUsed(among: on, thirtyDayCosts: costs, needsQuota: false))?.provider
        let ordered = measured.filter { $0.provider == first } + measured.filter { $0.provider != first }
        let widgetProviders = ordered.map { provider in
            PublishedWidgetProviderData(
                name: provider.provider,
                usage: provider.today_usage,
                quota: provider.hasQuotaReading ? provider.quota : nil,
                costToday: provider.estimated_cost_today,
                iconName: provider.providerKind?.iconName ?? "cpu",
                percent: provider.usagePercent,
                weeklyPercent: WatchRingMath.weeklyUsagePercent(provider),
                // Whether there is a 5-hour window (`WatchRingMath.hasFiveHourWindow`:
                // nil keeps the widget's row as it was).
                hasSessionWindow: WatchRingMath.hasFiveHourWindow(provider),
                sessionPercent: WatchRingMath.fiveHourTier(provider).map {
                    WatchRingMath.usagePercent(quota: $0.quota, remaining: $0.remaining)
                },
                // 1.65: whether `weeklyPercent` is a weekly window's own share
                // rather than the headline it falls back to. A provider without
                // a headline quota (Codebuff's subscription week, a weekly-only
                // Alibaba plan) gets its weekly bar only then.
                hasWeeklyWindow: WatchRingMath.weeklyTier(provider) != nil,
                isSwitchedOff: switchedOff.contains(provider.provider) ? true : nil,
                hasNoCost: provider.hasCostSource ? nil : true
            )
        }

        let currency = converter.handoff()
        // 1.60 (59-05): the sessions counted now, and when each was last
        // active, so the widgets and Siri count again at the time they show
        // the figure (`DashboardCounts.activeSessions(published:lastActiveAt:now:)`):
        // a widget drawn five minutes after this publish no longer counts a
        // session that ended. Demo never refreshes and its sessions are as
        // Demo was entered, so it sends no times and its figure stands.
        let clock = sessionsClock()
        return PublishedWidgetData(
            totalUsageToday: dashboard?.total_usage_today ?? 0,
            totalCostToday: dashboard?.total_estimated_cost_today ?? 0,
            activeSessions: DashboardCounts.activeSessions(sessions, now: clock),
            unresolvedAlerts: alerts.filter { !$0.is_resolved }.count,
            providers: widgetProviders,
            lastUpdated: Date(),
            isPro: subscriptionManager.isProOrAbove,
            displayCurrency: currency.currencyCode,
            fxRate: currency.rate,
            activeSessionLastActiveAt: isDemoMode ? nil : DashboardCounts.activeSessionTimes(sessions, now: clock)
        )
    }

    func sendNotification(for alert: AlertRecord) {
        let content = UNMutableNotificationContent()
        content.title = AlertPresentation.notificationTitle(for: alert)
        // v1.58 (P1-6): a banner is on screen too, so it follows "Hide
        // personal information": a session the alert names is its provider,
        // and a project the title names (the server's "Budget exceeded:
        // <project>") has the number the Alerts tab gives it.
        content.body = PersonalInfoMask.alertText(
            alert,
            numbers: projectNameNumbers(hidePersonalInfo: PersonalInfoMask.isOn()),
            hidePersonalInfo: PersonalInfoMask.isOn()
        ).title
        content.sound = alert.alertSeverity == .critical ? .defaultCritical : .default

        let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        #if os(macOS)
        LiveMacNotices.center?.add(request)
        #else
        UNUserNotificationCenter.current().add(request)
        #endif

        // Iter2: webhook fan-out moved server-side (alerts INSERT trigger →
        // webhook_jobs → cron → edge). Inline call here is retained behind
        // a kill-switch only so we can disable the trigger and re-enable
        // client delivery without a rebuild. Default `true` means: trust
        // the server. Migration v0.25 needs to be live before flipping
        // this to false for any user.
        if !serverSideWebhookEnabled, webhookEnabled, !webhookURL.isEmpty {
            Task {
                try? await api.sendWebhook(alert: alert)
            }
        }
    }

    /// Push the webhook switch and URL to the server: the Mac's and the
    /// iPhone's Integrations call this. It never touches the event filter,
    /// which `editWebhookEventFilter` saves on its own. The iPhone has no
    /// filter chips, and when this also sent the filter, an iPhone could only
    /// leave it alone by sending none at all (an empty filter was left out).
    @discardableResult
    public func pushSettingsToServer() -> Task<Void, Never> {
        let patch = webhookSettingsPatch()
        return Task {
            do {
                try await api.updateSettings(patch)
            } catch {
                if let shown = Self.shownError(for: error, L10n.integrations.saveSettingsFailed(error.localizedDescription)) {
                    lastError = shown
                }
            }
        }
    }

    /// What `pushSettingsToServer` sends.
    func webhookSettingsPatch() -> APIClient.SettingsPatch {
        APIClient.SettingsPatch(
            webhook_url: webhookURL.isEmpty ? nil : webhookURL,
            webhook_enabled: webhookEnabled
        )
    }

    /// Change the webhook event filter, then save it.
    ///
    /// Refused (returns `nil`) until the account's saved filter has been read:
    /// a change before that would save the chips on screen over a filter
    /// nobody has seen. A change that changes nothing saves nothing.
    @discardableResult
    public func editWebhookEventFilter(_ change: (inout WebhookEventFilter) -> Void) -> Task<Void, Never>? {
        guard webhookEventFilterLoaded else { return nil }
        var filter = webhookEventFilter
        change(&filter)
        guard filter != webhookEventFilter else { return nil }
        webhookEventFilter = filter
        webhookEventFilterEpoch &+= 1
        return saveWebhookEventFilter()
    }

    /// Saves run one after another, each sending the filter as it is when its
    /// turn comes, so the last change is the last thing the server receives.
    /// A save still waiting when the account changes sends nothing: it would
    /// otherwise write the reset filter into the next account.
    private func saveWebhookEventFilter() -> Task<Void, Never> {
        let previous = webhookEventFilterSave
        let account = userId
        webhookEventFilterSavesInFlight += 1
        let save = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if !account.isEmpty, self.userId == account, self.webhookEventFilterLoaded {
                do {
                    // Addressed to `account`. The API's own session can move
                    // to another account before this one hears of it (a
                    // sign-in on top of a signed-in session), and the write
                    // goes to the API's account: it refuses rather than write
                    // this filter into that account's row.
                    try await self.api.updateWebhookEventFilter(self.webhookEventFilter, forUser: account)
                } catch {
                    if let shown = Self.shownError(for: error, L10n.integrations.saveSettingsFailed(error.localizedDescription)) {
                        self.lastError = shown
                    }
                }
            }
            self.webhookEventFilterSavesInFlight -= 1
            self.webhookEventFilterEpoch &+= 1
        }
        webhookEventFilterSave = save
        return save
    }

    /// Read the account's saved filter now, rather than with the next refresh.
    /// The Integrations filter calls it when it opens before the filter has
    /// been read (a refresh that failed, or one still to come after launch).
    ///
    /// Nothing is read in Demo mode, which has no account to read from, nor
    /// once a read has found a filter this build cannot read: the next read
    /// would find the same, so opening the filter does not ask again (every
    /// refresh still reads it).
    public func loadWebhookEventFilter() async {
        guard !isDemoMode, webhookEventFilterStatus == .notRead else { return }
        let epoch = webhookEventFilterEpoch
        guard let snapshot = try? await api.settings() else { return }
        applySavedWebhookEventFilter(snapshot.webhook_event_filter, readAt: epoch)
    }

    /// Show the filter a read of the account's settings found, unless a change
    /// made here, a save, or a sign-out happened since the read began, or a
    /// save is still on its way: the read may then predate the latest change,
    /// and applying it would put the old chips back.
    ///
    /// `saved` is `nil` when the server holds a filter this build cannot read.
    /// The chips then cannot be changed (`unreadable`) rather than show "no
    /// filter" and save over it, and they show nothing selected: what an
    /// earlier read found is no longer the account's filter.
    func applySavedWebhookEventFilter(_ saved: WebhookEventFilter?, readAt epoch: UInt64) {
        guard epoch == webhookEventFilterEpoch, webhookEventFilterSavesInFlight == 0 else { return }
        let filter = saved ?? WebhookEventFilter()
        let status: WebhookEventFilterStatus = saved == nil ? .unreadable : .read
        if webhookEventFilter != filter { webhookEventFilter = filter }
        if webhookEventFilterStatus != status { webhookEventFilterStatus = status }
    }

    /// Back to "not read yet", for a sign-out or an account switch.
    func resetWebhookEventFilter() {
        webhookEventFilter = WebhookEventFilter()
        webhookEventFilterStatus = .notRead
        webhookEventFilterEpoch &+= 1
    }

    /// Send a test webhook to verify the user's URL works.
    public func testWebhook() async {
        do {
            let testAlert = AlertRecord(
                id: "test-\(UUID().uuidString.prefix(8))",
                type: "Test", severity: "Info",
                title: "CLI Pulse webhook test",
                message: "If you see this, your webhook integration is working correctly.",
                created_at: sharedISO8601Formatter.string(from: Date()),
                is_read: false, is_resolved: false,
                acknowledged_at: nil, snoozed_until: nil,
                related_project_id: nil, related_project_name: nil,
                related_session_id: nil, related_session_name: nil,
                related_provider: nil, related_device_name: nil
            )
            try await api.sendWebhook(alert: testAlert)
        } catch {
            if let shown = Self.shownError(for: error, L10n.integrations.testWebhookFailed(error.localizedDescription)) {
                lastError = shown
            }
        }
    }

    /// `startedAtScanGeneration`: `scanGeneration` when the refresh started;
    /// nil for a payload that comes from no refresh.
    func applyRefreshPayload(
        _ payload: DataRefreshManager.RefreshPayload,
        startedAtScanGeneration: UInt64? = nil
    ) {
        #if os(macOS)
        // 1.65 (A3): the logs were read again after this refresh started (a
        // folder grant, Force Rescan), and its own scan is the older one:
        // before the grant, an empty one. The newer stays, with its rows.
        let newerScan = startedAtScanGeneration.map { $0 != scanGeneration } == true
            ? costUsageScanResult ?? CostUsageScanResult(entries: [])
            : nil
        #endif
        dashboardAsRead = payload.dashboard
        // The UI's copy: an exhausted weekly window of Codex or Claude reads
        // through to the 5-hour window and to the provider's headline
        // (`QuotaBindingCap`).
        // Everything upstream of here — uploads, quota alerts — used the raw
        // values, and keeps using them.
        let displayNow = Date()
        // Retired providers' rows are left out (`ProviderRoster.shown`): a
        // device still on an older build may upload some.
        providers = QuotaBindingCap.projectedForDisplay(
            ProviderRoster.shown(payload.providers),
            now: displayNow
        )
        providerAccounts = QuotaBindingCap.projectedForDisplay(
            ProviderRoster.shown(payload.providerAccounts),
            now: displayNow
        )
        sessions = payload.sessions
        devices = payload.devices
        alerts = payload.alerts
        locallySupplementedProviders = payload.locallySupplementedProviders
        statusOnlyProviders = payload.statusOnlyProviders
        tierLimitWarning = payload.tierLimitWarning
        lastRefresh = payload.lastRefresh
        isLocalMode = payload.isLocalMode
        costUsageScanResult = payload.costUsageScanResult
        #if os(macOS)
        if let newerScan { showScan(newerScan) }
        #endif
    }

    func completeRefresh() {
        buildProviderDetails()
        updateCostSummary()
        applyCostSummaryToDashboard()
        publishWidgetData()
        // A sign-out can come before these start. The client may still have
        // that account's token then, so nothing is read.
        let generation = sessionGeneration
        readsAfterRefresh = [
            Task { if sessionGeneration == generation { await refreshCostForecast() } },
            Task { if sessionGeneration == generation { await refreshYieldScore() } },
        ]
    }

    /// v1.9.4: overwrite server-side dashboard fields with the Cost Summary's
    /// today, so the Overview's top cards stop disagreeing with the Cost
    /// Summary card below them. v1.57: that today is the provider cards' rule
    /// (the larger of this Mac's count and the account's, provider by
    /// provider), so the top cards, the Cost Summary, the Providers tab's
    /// cost bar and each provider card show one Today.
    func applyCostSummaryToDashboard() {
        if let dash = dashboardAsRead {
            let summaryTodayCost = costSummary.todayTotal
            let summaryTodayTokens = costSummary.todayTokens
            // v1.10.7: from the per-provider `providers` array, so that
            // iOS/cloud-only clients can render the Overview "Provider Usage"
            // card: the cloud dashboard ships an empty `provider_breakdown`
            // (today's Supabase `dashboard_summary` RPC does not populate it).
            //
            // 1.68: with the card's tokens and cost, which the two tiles above
            // add up. The account's own count holds Claude's cache, so a row
            // whose card has no tokens yet has none either
            // (`providerUsageDetail` draws "—"). Built anew each time: this
            // runs again when the account's daily rows arrive or a scan comes
            // late. A figure nothing has counted is the account's on the tile,
            // and so it is in the rows.
            let rows = providers.map { provider in
                let cost = summaryTodayCost > 0
                    ? costSummary.todayByProvider.first { $0.provider == provider.provider }?.cost ?? 0
                    : provider.estimated_cost_today
                return ProviderBreakdown(
                    provider: provider.provider,
                    usage: summaryTodayTokens > 0
                        ? costSummary.todayTokensByProvider[provider.provider] ?? 0
                        : provider.today_usage,
                    estimated_cost: cost,
                    cost_status: cost > provider.estimated_cost_today ? "Estimated" : provider.cost_status_today,
                    remaining: provider.remaining
                )
            }
            dashboard = Self.rebuilt(
                dash,
                usageToday: summaryTodayTokens > 0 ? summaryTodayTokens : dash.total_usage_today,
                costToday: summaryTodayCost > 0 ? summaryTodayCost : dash.total_estimated_cost_today,
                costStatus: summaryTodayCost > 0 ? "Estimated" : dash.cost_status,
                breakdown: rows,
                risk_signals: dash.risk_signals
            )
        }
    }

    /// `dash` with today's totals, the breakdown and the signals replaced, and
    /// the rest as it was. The one place that copies a dashboard's frozen
    /// counts (`DashboardCountsSourceScanTests`); it shows nothing. The signals
    /// keep their name, so that `OverviewOptionalCardsTests` sees who fills them.
    private static func rebuilt(
        _ dash: DashboardSummary,
        usageToday: Int, costToday: Double, costStatus: String,
        breakdown: [ProviderBreakdown],
        risk_signals: [String]
    ) -> DashboardSummary {
        DashboardSummary(
            total_usage_today: usageToday,
            total_estimated_cost_today: costToday,
            cost_status: costStatus,
            total_requests_today: dash.total_requests_today,
            active_sessions: dash.active_sessions,
            online_devices: dash.online_devices,
            unresolved_alerts: dash.unresolved_alerts,
            provider_breakdown: breakdown,
            top_projects: dash.top_projects,
            trend: dash.trend,
            recent_activity: dash.recent_activity,
            risk_signals: risk_signals,
            alert_summary: dash.alert_summary
        )
    }

    /// How many days of the account's daily rows a refresh fetches: the
    /// provider cards' 30 and one more. `get_daily_usage` counts its days
    /// back from the server's date, which is UTC: west of UTC in the evening
    /// that is already tomorrow, and 30 days from it leave out the user's
    /// oldest day (today − 29), which `provider_summary`'s 30-day cost, keyed
    /// to the user's own today, includes. Everything that reads the rows
    /// (`ProviderUsageDays.fromCloud`, the card's windows,
    /// `CostForecastEngine`) keeps only the day keys it asks for, so the
    /// extra day never adds to a figure.
    nonisolated static let dailyUsageFetchDays = ProviderUsageWindow.thirtyDays.dayCount + 1

    /// Takes the result of fetching the account's daily rows. Rows replace
    /// what is held, and the Cost Summary is rebuilt from them; a failed
    /// fetch (`nil`) keeps the last good rows, so the provider cards and the
    /// Overview do not drop to this Mac's own figures under an "All devices"
    /// label until the next refresh. Returns the rows now held.
    @discardableResult
    func adoptFetchedDailyUsage(_ fetched: [DailyUsage]?) -> [DailyUsage] {
        guard let fetched else { return dailyUsage }
        dailyUsage = fetched
        // v1.57: the account's daily rows are half of the rule the Cost
        // Summary shares with the provider cards, and they arrive after the
        // summary was built. Rebuilt here, the summary's tokens catch up with
        // the cards in the same refresh instead of the next one.
        updateCostSummary()
        applyCostSummaryToDashboard()
        publishWidgetData()
        return fetched
    }

    /// Internal so a test can run the read the refresh runs.
    func refreshCostForecast() async {
        // As in `refreshYieldScore`: dropped when the session is another one.
        let generation = sessionGeneration
        let fetched = await api.fetchDailyUsageRows(days: Self.dailyUsageFetchDays)
        guard sessionGeneration == generation else { return }
        let usage = adoptFetchedDailyUsage(fetched)
        // v1.42 Pulse Cat M0: fill the pet ledger's cloud-only families
        // (Gemini etc. have no local JSONL) — medium confidence, never
        // overwrites a higher-confidence local slice. Stamp at fetch-completion
        // time so a stale overlapping fetch can't win the tie-break (Codex F3).
        #if os(macOS)
        if let fetched {
            let fetchedAt = PetLedgerManager.nowMs()
            Task { await PetLedgerManager.shared.mergeCloud(fetched, observedAtUnixMs: fetchedAt) }
        }
        #endif
        // Codex review on PR #17 manual verify: Forecast was
        // showing ~$8.6 spent so far / ~$37.4 month-end while
        // Today's actual cost was hundreds of dollars (the
        // accurate one shipped with PR #16's pricing fix).
        // Cause: `daily_usage_metrics` server table missed
        // recent rows due to a separate `[syncDailyUsage] failed:
        // HTTP 403` issue. Feed the local cost scan (which has
        // accurate per-day cost from `~/.claude/projects` JSONL)
        // into the engine as an override so the forecast heals
        // even when the server is stale.
        var localOverrides: [String: Double] = [:]
        if let scan = costUsageScanResult {
            for entry in scan.entries {
                guard let cost = entry.costUSD else { continue }
                localOverrides[entry.date, default: 0] += cost
            }
        }
        costForecast = CostForecastEngine.forecast(
            from: usage,
            localOverrides: localOverrides
        )
    }

    /// Pull last 90 days of daily yield rollups, and of the account's daily
    /// usage rows for their dollars, so the UI can re-aggregate over any of
    /// the supported windows (7/30/90) without an extra round trip.
    /// Also re-syncs the user's track_git_activity opt-in and (1.58) the saved
    /// webhook event filter from the server. Internal so a test can run the
    /// read the refresh runs.
    func refreshYieldScore() async {
        // A sign-out, another account or Demo can come while a read is out. What
        // the read brings is then dropped and nothing more is read: a session
        // that is signed in runs a refresh of its own. The account's id alone
        // does not tell: the same account can be back before the read is.
        let generation = sessionGeneration
        let rows = await api.fetchYieldScoreDaily(days: 90)
        guard sessionGeneration == generation else { return }
        #if os(macOS)
        // Without a rollup row no provider is listed, so nothing needs a cost.
        // One day more than the longest range, whose first day is 90 days ago.
        let costs = rows.isEmpty
            ? nil : await api.fetchDailyUsageRows(days: YieldScoreRange.ninetyDays.days + 1)
        guard sessionGeneration == generation else { return }
        #else
        // Only the Mac has the Yield Score card.
        let costs: [DailyUsage]? = nil
        #endif
        // A failed read keeps the last costs, as `adoptFetchedDailyUsage` does.
        if let costs { yieldScoreCosts = costs }
        yieldScoreDailyRows = rows
        let webhookFilterEpoch = webhookEventFilterEpoch
        if let snapshot = try? await api.settings(), sessionGeneration == generation {
            // The saved webhook filter comes with the same read (1.58). The
            // Mac used to start every launch with no chips selected and save
            // those chips over the account's filter at the first change.
            applySavedWebhookEventFilter(snapshot.webhook_event_filter, readAt: webhookFilterEpoch)
            gitTrackingEnabled = snapshot.track_git_activity
            // Skip overwriting remoteControlEnabled while a toggle PATCH is
            // mid-flight — the snapshot may have been read before the user's
            // latest intent reached the server, and writing it back here
            // would silently undo the toggle (Codex review iter5 P1
            // latest-intent-wins). Once setRemoteControlEnabled clears
            // `remoteControlSaving`, the next refresh cycle will pick up the
            // canonical server value.
            //
            // iter8: deliberately NO requestNotificationPermission() side-
            // effect from this branch. The permission prompt only fires from
            // explicit user action (setRemoteControlEnabled(true) on
            // toggle ON). Returning users with RC pre-enabled who haven't
            // yet granted notification permission re-toggle in Settings to
            // trigger it — the slightly-staler UX is intentional, both for
            // testability (UNUserNotificationCenter blocks in xctest
            // environments without a UI) and for explicit-consent posture.
            if !remoteControlSaving {
                remoteControlEnabled = snapshot.remote_control_enabled
            }
        }
    }

    /// Push the user's git tracking opt-in to the server. Caller is responsible
    /// for showing a privacy disclosure dialog on first enable.
    public func pushGitTrackingSettingToServer() {
        Task {
            do {
                try await api.updateSettings(APIClient.SettingsPatch(
                    track_git_activity: gitTrackingEnabled
                ))
            } catch {
                if let shown = Self.shownError(for: error, L10n.advanced.trackGitSaveFailed(error.localizedDescription)) {
                    lastError = shown
                }
            }
        }
    }

    /// Register an APNs push token to this user on the server. Idempotent.
    /// Called by the iOS AppDelegate from
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    ///
    /// Auth contract (iter8 hotfix):
    ///   * If NOT authenticated, cache the (token, platform, bundleId) tuple
    ///     in `pendingPushTokenRegistration` and return silently. Never
    ///     surface "Session expired" on the login screen — that error chain
    ///     was the previous behaviour and it shadowed the real sign-in flow.
    ///   * After auth (`applyAuthenticatedState` → `flushPendingPushTokenIfAvailable`)
    ///     we replay the cached tuple so the token reaches the server without
    ///     requiring an app relaunch.
    ///
    /// Remote Control posture (unchanged from iter7):
    ///   * We register the token regardless of `remoteControlEnabled`.
    ///     Server-side gate (trigger + edge function) decides whether
    ///     APNs traffic actually fires. The token sitting in
    ///     `app_push_tokens` is inert metadata while the gate is off.
    ///
    /// APNs token lifetime (why we cache):
    ///   APNs delivers the device token once per launch via the didRegister
    ///   callback. If we silently drop it before auth, the user would have
    ///   to relaunch the app post-login to get push working.
    public func syncPushToken(token: String, platform: String, bundleId: String) {
        guard PushTokenSync.isValidTokenLength(token),
              PushTokenSync.isValidBundleId(bundleId) else {
            return
        }
        // Auth guard. Cache the token so a post-auth replay can register it
        // without needing iOS to redeliver. NEVER set lastError here — the
        // login screen displays state.lastError and we'd shadow the real
        // sign-in flow with a confusing "Session expired" message.
        guard isAuthenticated else {
            pendingPushTokenRegistration = PendingPushTokenRegistration(
                token: token, platform: platform, bundleId: bundleId
            )
            return
        }
        // Skip the round-trip if the server already has this exact token
        // for this user (the typical re-launch path).
        if registeredPushToken == token {
            pendingPushTokenRegistration = nil
            return
        }
        Task {
            // iter20 (2026-04-29): re-guard auth INSIDE the Task body. The
            // outer `guard isAuthenticated` at line 1711 is checked
            // synchronously when `syncPushToken` is invoked — typically from
            // AppDelegate's `didRegisterForRemoteNotificationsWithDeviceToken`
            // immediately after APNs delivers the device token. Between
            // that synchronous check and when the Task body actually runs,
            // a sign-out can complete (`signOut()` flips `isAuthenticated
            // = false` and the API client's access token is cleared by
            // `authManager.signOut`). Without this re-guard, the
            // `registerAppPushToken` RPC would fire with no/stale JWT,
            // server-side RLS would 401, the catch branch would set
            // `lastError`, and the now-logged-out login screen would
            // display "Failed to register for push notifications: ..."
            // — exactly the iter8 user-reported symptom we already fixed
            // for the launch path. This guard closes the symmetric
            // race during sign-out.
            guard isAuthenticated else { return }
            do {
                try await api.registerAppPushToken(
                    token: token, platform: platform, bundleId: bundleId
                )
                registeredPushToken = token
                pendingPushTokenRegistration = nil
            } catch {
                if let shown = Self.shownError(for: error, L10n.settings.pushRegistrationFailed(error.localizedDescription)) {
                    lastError = shown
                }
            }
        }
    }

    /// Replay a cached APNs token through `syncPushToken` after auth has
    /// flipped to true. Called from `applyAuthenticatedState` so all
    /// sign-in paths (Apple, Google, password, restoreSession,
    /// exchangeOAuthCode) trigger it. No-op when there's no cached token.
    /// Idempotent: if `registeredPushToken` already equals the cached value,
    /// the inner syncPushToken short-circuits.
    public func flushPendingPushTokenIfAvailable() {
        guard let pending = pendingPushTokenRegistration else { return }
        guard isAuthenticated else { return }   // belt-and-braces
        syncPushToken(
            token: pending.token,
            platform: pending.platform,
            bundleId: pending.bundleId
        )
    }

    /// Drop the user's registered APNs token on the server. Called on
    /// logout. The server-side RPC only deletes rows owned by the calling
    /// user, so this can never delete someone else's token.
    public func unregisterPushTokenOnLogout() {
        guard let token = registeredPushToken else { return }
        Task {
            do {
                try await api.unregisterAppPushToken(token: token)
            } catch {
                // Logout is racy by nature; don't surface as an error to
                // the user. Server's own ON CONFLICT(token) DO UPDATE on
                // the next user login will transfer ownership anyway.
            }
            registeredPushToken = nil
        }
    }

    /// Atomic entry point for flipping Remote Control on or off.
    ///
    /// Single source of truth: every Mac/iOS surface that toggles the flag
    /// MUST go through this method (Codex review iter4 P1). The previous
    /// pattern — direct mutation of `remoteControlEnabled` followed by a
    /// separate push call — could leave the UI desynced from the server
    /// when the PATCH failed (e.g. the user thinks they turned Remote
    /// Control off but the helper-side gate is still open).
    ///
    /// **iter5 P1 hardening — latest-intent-wins under overlapping requests:**
    /// the synchronous prologue (`saving` flag + early-return guards) runs
    /// BEFORE the Task launches so there is no window in which a second
    /// caller could race past a still-fire-and-forget first call. UI also
    /// binds `.disabled(state.remoteControlSaving)` on the Toggle so a
    /// double-tap can't even reach this method while a PATCH is in flight,
    /// and `refreshYieldScore` skips overwriting `remoteControlEnabled`
    /// while saving is true so a stale `settings()` response can't undo
    /// the user's latest intent.
    ///
    /// Behaviour:
    ///   1. Synchronous guards: drop if already saving, drop if equal.
    ///   2. Synchronous flip: set `saving=true`, snapshot previous value,
    ///      optimistically set new value. (Visible to UI immediately.)
    ///   3. Async: PATCH `user_settings` with `remote_control_enabled`.
    ///   4. On success: if disabling, clear cached pending approvals so the
    ///      UI doesn't briefly show stale rows after the gate trips.
    ///   5. On failure: revert to `previousValue`, leave pending approvals
    ///      untouched, and surface a `lastError` so the user is aware.
    ///   6. Always (success or failure): clear `saving=false`.
    public func setRemoteControlEnabled(_ desired: Bool) {
        // ── Synchronous prologue. Runs on the caller's thread (UI), before
        //    the Task is enqueued, so a re-entrant call cannot slip past
        //    these guards.
        if remoteControlSaving {
            // A previous PATCH is still in flight. The UI Toggle is bound to
            // `.disabled(remoteControlSaving)` so this branch should be
            // unreachable in practice; defending anyway in case a non-UI
            // caller (programmatic test, future code path) sneaks past.
            return
        }
        if remoteControlEnabled == desired {
            // No-op set (e.g. repeated identical toggle, or refresh that
            // already wrote the same value). Avoid the round-trip.
            return
        }
        // Mark saving first so a refreshYieldScore that runs concurrently
        // sees `saving=true` and skips its overwrite branch.
        remoteControlSaving = true
        let previousValue = remoteControlEnabled
        remoteControlEnabled = desired

        // ── Async epilogue. The PATCH and any follow-on state changes are
        //    fine to perform from a Task; the synchronous prologue above has
        //    already published the user's intent to SwiftUI.
        Task {
            do {
                try await api.updateSettings(APIClient.SettingsPatch(
                    remote_control_enabled: desired
                ))
                // v1.52.1: deliberately NO requestNotificationPermission()
                // here any more. This switch used to be the opt-in for
                // remote approvals, which pushed — so asking here was the
                // right product moment. Approvals are retired; the switch
                // now gates machine controls (fan target, low-power mode,
                // keep-awake) and raises no notification of any kind.
                //
                // Leaving the prompt attached was worse than useless. iOS
                // shows the system dialog exactly once, ever. Spending it
                // on "CLI Pulse would like to send you notifications"
                // immediately after the user enabled *fan control* invites
                // a denial — and a denial here is permanent and silently
                // kills alert notifications, the one notification consumer
                // that is actually live. The ask now happens in
                // `alertsTabDidAppear()`, where it is about alerts.
                if !desired {
                    // Successful toggle off — clear cached pending requests
                    // so the UI doesn't briefly show stale rows after the
                    // gate trips. Only on confirmed success; revert-after-
                    // failure must not destroy that state.
                    remotePendingApprovals = []
                    remoteApprovalsLastRefresh = nil
                    // Sessions Input iter 1: same posture — drop cached
                    // managed sessions on disable. Server returns [] from
                    // `remote_app_list_sessions` while the gate is off
                    // anyway, but the optimistic clear avoids a one-frame
                    // flicker until the next refresh.
                    remoteSessions = []
                }
            } catch {
                // PATCH failed — revert to keep the UI honest about server
                // state. Do NOT touch remotePendingApprovals; if the user
                // was disabling and the disable failed, the existing pending
                // list is still the truth from the server's perspective.
                remoteControlEnabled = previousValue
                if let shown = Self.shownError(for: error, L10n.advanced.remoteControlSaveFailed(error.localizedDescription)) {
                    lastError = shown
                    remoteApprovalsError = shown
                }
            }
            // Always clear saving so a follow-up toggle (or a deferred
            // settings refresh) can proceed.
            remoteControlSaving = false
        }
    }

    // `pushRemoteControlSettingToServer` was the v0.27 helper. It was dropped
    // in iter4: combining `state.remoteControlEnabled = newValue` followed by
    // a separate push call meant a failed PATCH left the UI showing the new
    // value while the server-side gate still reflected the old one. Use
    // `setRemoteControlEnabled(_:)` instead, which snapshots, optimistically
    // sets, PATCHes, and reverts on failure as a single transaction.



    // MARK: - Remote Sessions (Sessions Input iter 1)










    // MARK: - Live event tail (Sessions Input iter 2)



    /// The route `DataRefreshManager.refreshAll` takes for this state: the
    /// same four flags `refreshContext()` hands it, through the same
    /// `RefreshRouter.decide`. Views read it to know where the dashboard
    /// they draw came from (`OverviewFormatters.showsRequestsMetric`).
    public var refreshRoute: RefreshRoute {
        #if os(macOS)
        let onMacOS = true
        #else
        let onMacOS = false
        #endif
        return RefreshRouter.decide(
            isAuthenticated: isAuthenticated,
            isDemoMode: isDemoMode,
            isPaired: isPaired,
            isLocalMode: isLocalMode,
            isMacOS: onMacOS
        )
    }

    func refreshContext() -> DataRefreshManager.Context {
        #if os(macOS)
        let pairedDeviceName = HelperConfig.recordedDevice(runtimeEnvironment: runtimeEnvironment)?.name
        #else
        let pairedDeviceName: String? = nil
        #endif
        return DataRefreshManager.Context(
            isAuthenticated: isAuthenticated,
            isDemoMode: isDemoMode,
            isPaired: isPaired,
            isLoading: isLoading,
            notificationsEnabled: notificationsEnabled,
            sessionQuotaNotificationsEnabled: sessionQuotaNotifications,
            authenticatedUserID: userId,
            providerConfigs: providerConfigs,
            providers: providers,
            maxProviders: subscriptionManager.maxProviders,
            // Display-form name (localized "Free"/"Pro"/"Team") so
            // the banner reads "Over CLI Pulse Pro plan limits…"
            // instead of the lowercase rawValue ("free") that pre-
            // fix made the banner indistinguishable from a
            // Claude/Codex Pro provider banner.
            currentTierName: subscriptionManager.tierName(
                for: subscriptionManager.currentTier
            ),
            tierResolutionState: subscriptionManager.tierResolutionState,
            isLocalMode: isLocalMode,
            localScanConsent: localScanConsent,
            localScanConsentV2: localScanConsentV2,
            collectorOutcomes: collectorOutcomes,
            pairedDeviceName: pairedDeviceName
        )
    }

    func refreshCallbacks() -> DataRefreshManager.Callbacks {
        #if os(macOS)
        // 1.65 (A3): taken as the refresh starts, so that what it brings later
        // is not shown over a newer scan, nor to another session.
        let startedAtScan: UInt64? = scanGeneration
        let session = sessionGeneration
        let consent = localScanConsent
        let setNeedsFolderAccess: (Bool) async -> Void = { @MainActor [weak self] needed in
            self?.setScannerFolderAccessNeeded(needed)
        }
        let setScanVerdict: (LocalScanVerdict?) async -> Void = { @MainActor [weak self] verdict in
            guard let self, self.scanGeneration == startedAtScan else { return }
            self.noteScanVerdict(verdict)
        }
        let publishScan: (CostUsageScanResult) -> Void = { [weak self] scan in
            guard let self, self.mayRescanLogs,
                  self.scanGeneration == startedAtScan, self.sessionGeneration == session
            else { return }
            self.publishScanFirst(scan)
        }
        #else
        // Only a Mac's refresh reads logs, so nothing calls these three.
        let startedAtScan: UInt64? = nil
        let setNeedsFolderAccess: (Bool) async -> Void = { _ in }
        let setScanVerdict: (LocalScanVerdict?) async -> Void = { _ in }
        let publishScan: (CostUsageScanResult) -> Void = { _ in }
        #endif
        return DataRefreshManager.Callbacks(
            isAuthenticated: { [weak self] in self?.isAuthenticated ?? false },
            setLoading: { [weak self] in self?.isLoading = $0 },
            setLastError: { [weak self] in self?.lastError = $0 },
            setServerOnline: { [weak self] in self?.serverOnline = $0 },
            applyPayload: { [weak self] payload in
                guard let self else { return }
                self.applyRefreshPayload(payload, startedAtScanGeneration: startedAtScan)
                // The raw figures: those on screen are changed for display.
                self.bindResolvedQuotaAlerts(to: payload.providers)
                #if os(macOS)
                // 1.67: from the raw figures, as the alerts, for the rows on
                // screen. Not after a sign-out or "Not now" meanwhile.
                if self.sessionGeneration == session, self.localScanConsent == consent {
                    self.updateQuotaResetNotices(ProviderRoster.shown(payload.providers))
                }
                // 1.65: figures from the logs are a first value too. The rows
                // are the ones just put on screen; the scan is this refresh's.
                // Not after "Not now" or in Demo, also when this refresh began
                // before that answer.
                if self.mayRescanLogs,
                   FirstValueLaunchAtLogin.showsScannedUsage(payload.costUsageScanResult, in: self.providers) {
                    self.enableLaunchAtLoginAtFirstValueIfNeeded(producedValue: true)
                }
                #endif
            },
            sendNotification: { [weak self] in self?.sendNotification(for: $0) },
            announcesAlerts: { [weak self] in self?.mayAnnounceAlerts ?? true },
            afterRefresh: { [weak self] in self?.completeRefresh() },
            handleTokenExpired: { [weak self] message in
                self?.signOut(onItsOwn: true)
                self?.lastError = message
            },
            activeSuppressedAlertIDs: { @MainActor [weak self] in
                guard let self else { return [] }
                return self.activeSuppressedAlertIDs(now: self.dataRefreshManager.clock())
            },
            setNeedsFolderAccess: setNeedsFolderAccess,
            setScanVerdict: setScanVerdict,
            publishScanFirst: publishScan,
            setCollectorOutcomes: { @MainActor [weak self] outcomes in
                guard let self else { return }
                self.collectorOutcomes = outcomes
                #if os(macOS)
                CodexLimitsReading.note(outcomes)
                self.updateCodexAccountsWithoutTheLogin()
                // Detached: the RPC has a network timeout and this runs inside
                // the refresh path. `reportCollectorStatusIfNeeded` self-gates
                // on pairing and throttles itself, so a fire-and-forget here is
                // at most one write per hour per device — and none at all for
                // unpaired or local-mode users. The scan's verdict is taken
                // now, so that a later refresh's does not go with these.
                let scan = self.scanVerdict
                Task { [weak self] in await self?.reportCollectorStatusIfNeeded(outcomes, scan: scan) }
                // v1.44 W5: synchronous — registering a login item is local and
                // instant, and the notice must appear on the same tick the
                // numbers do, not a beat later. 1.65: not after "Not now", as
                // in `applyPayload`.
                self.enableLaunchAtLoginAtFirstValueIfNeeded(
                    producedValue: self.mayRescanLogs && FirstValueLaunchAtLogin.producedValue(outcomes))
                #endif
            }
        )
    }

    func refreshRequest() -> @MainActor () async -> Void {
        { [weak self] in
            guard let self else { return }
            await self.refreshAll()
        }
    }

    func demoUpdateAlert(
        _ alert: AlertRecord,
        isRead: Bool? = nil,
        isResolved: Bool? = nil,
        acknowledgedAt: String? = nil,
        snoozedUntil: String? = nil
    ) -> AlertRecord {
        AlertRecord(
            id: alert.id,
            type: alert.type,
            severity: alert.severity,
            title: alert.title,
            message: alert.message,
            created_at: alert.created_at,
            is_read: isRead ?? alert.is_read,
            is_resolved: isResolved ?? alert.is_resolved,
            acknowledged_at: acknowledgedAt ?? alert.acknowledged_at,
            snoozed_until: snoozedUntil ?? alert.snoozed_until,
            related_project_id: alert.related_project_id,
            related_project_name: alert.related_project_name,
            related_session_id: alert.related_session_id,
            related_session_name: alert.related_session_name,
            related_provider: alert.related_provider,
            related_device_name: alert.related_device_name,
            source_kind: alert.source_kind,
            source_id: alert.source_id,
            grouping_key: alert.grouping_key,
            suppression_key: alert.suppression_key
        )
    }
}

// MARK: - Widget payload (app-group)

/// Mirror of the widget extension's `WidgetProviderData`. Property names
/// ARE the Codable keys and must match `WidgetProviderData` in
/// WidgetDataProvider.swift. Hoisted to file scope (was local to
/// `publishWidgetData`) so the publish path can dedupe by content.
struct PublishedWidgetProviderData: Codable, Equatable {
    let name: String
    let usage: Int
    let quota: Int?
    let costToday: Double
    let iconName: String
    /// Correct, clamped usage fraction (0...1). The widget renders this
    /// directly instead of recomputing usage/quota — `quota` is a
    /// percentage cap (~100) for window-capped providers (Claude), not a
    /// token count, so usage/quota mixed units and overflowed (the
    /// "88,475,787%" bug). Key must match WidgetProviderData.percent.
    let percent: Double?
    /// Weekly-window USED fraction for the countdown bars. Key must match
    /// WidgetProviderData.weeklyPercent.
    let weeklyPercent: Double?
    /// Whether the provider has a 5-hour window, and its USED fraction. A
    /// weekly-only Claude plan has none, and its headline is the week, so
    /// the widget's "5h" row would repeat the week under a 5-hour label.
    /// Keys must match WidgetProviderData. nil: the provider reports no
    /// tiers (the row stays, as before).
    var hasSessionWindow: Bool? = nil
    var sessionPercent: Double? = nil
    /// 1.65: whether the provider has a weekly window
    /// (`WatchRingMath.weeklyTier`), so `weeklyPercent` is its share and not
    /// the headline's. False for a provider without tiers; nil only in a
    /// payload from before the field. Key must match WidgetProviderData.
    var hasWeeklyWindow: Bool? = nil
    /// 1.68: true when the provider is switched off in this app. The widgets
    /// leave it out (`WidgetStorage.load`); Siri still answers for it. Nil
    /// otherwise, so the key is absent. Key must match WidgetProviderData.
    var isSwitchedOff: Bool? = nil
    /// 1.68: true when nothing counts a cost for the provider
    /// (`ProviderUsage.hasCostSource`), so `costToday` is a 0 nobody counted:
    /// the large Overview widget says "—". Nil otherwise, so the key is
    /// absent. Key must match WidgetProviderData.
    var hasNoCost: Bool? = nil
}

/// Mirror of the widget extension's `WidgetData`. Property names ARE the
/// Codable keys and must match `WidgetData` in WidgetDataProvider.swift so
/// the widget + watch complication read them.
struct PublishedWidgetData: Codable, Equatable {
    let totalUsageToday: Int
    let totalCostToday: Double
    let activeSessions: Int
    let unresolvedAlerts: Int
    let providers: [PublishedWidgetProviderData]
    let lastUpdated: Date
    // v1.22 S5 — keys must match the widget-extension's WidgetData so the
    // watch complication / Glance parity reads them.
    // v1.30 — iOS home/lock-screen widgets are Pro-only. Key must match
    // WidgetData.isPro. The watch complication reads the same blob but
    // ignores this flag.
    let isPro: Bool
    /// The display currency and the rate the app converts with
    /// (`CurrencyConverter.handoff`). The extension cannot read the app's
    /// defaults, so without these its costs were dollars whatever the user
    /// chose. Keys must match WidgetData; an extension that predates them
    /// ignores them.
    var displayCurrency: String? = nil
    var fxRate: Double? = nil
    /// 1.60: when each session counted in `activeSessions` was last active.
    /// The widgets and Siri count again from these at the time they show the
    /// figure. Key must match WidgetData and CLIPulseIntentCache.Snapshot;
    /// nil (Demo) leaves them `activeSessions`.
    var activeSessionLastActiveAt: [Date]? = nil

    /// Equal in every user-visible field EXCEPT `lastUpdated` — drives the
    /// publish-path dedupe so an unchanged refresh skips the cfprefsd write
    /// and timeline reload (the unthrottled macOS helper-sync path).
    func hasSameContent(as other: PublishedWidgetData) -> Bool {
        totalUsageToday == other.totalUsageToday
            && totalCostToday == other.totalCostToday
            && activeSessions == other.activeSessions
            && unresolvedAlerts == other.unresolvedAlerts
            && providers == other.providers
            && isPro == other.isPro
            && displayCurrency == other.displayCurrency
            && fxRate == other.fxRate
            // A row rewritten by its producer moves the time its session
            // stops counting, so a new time is a new payload.
            && activeSessionLastActiveAt == other.activeSessionLastActiveAt
    }
}
