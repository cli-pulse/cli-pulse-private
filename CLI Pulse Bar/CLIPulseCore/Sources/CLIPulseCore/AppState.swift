import Foundation
#if os(iOS)
import UIKit
#endif
import SwiftUI
import UserNotifications
import Combine
#if canImport(WidgetKit)
import WidgetKit
#endif
#if os(macOS)
// v1.44 W5: login-item registration at first value. macOS-only — SMAppService
// does not exist on iOS/watchOS.
import ServiceManagement
#endif

@MainActor
public final class AppState: ObservableObject {
    public let runtimeEnvironment: CLIPulseRuntimeEnvironment

    // MARK: - Widget publish (app-group) — off-main + dedupe

    /// Serial off-main queue for the app-group widget write + timeline reload
    /// done by `publishWidgetData()`. `UserDefaults.set` on the file-backed
    /// app-group suite flushes to cfprefsd over synchronous XPC; doing it on
    /// the main thread was the macOS App-Hang in Sentry APPLE-MACOS-9. Serial
    /// so back-to-back refreshes can't reorder writes (last submission wins).
    static let widgetWriteQueue = DispatchQueue(
        label: "yyh.CLI-Pulse.widget-write", qos: .utility)

    /// Last payload published (incl. its timestamp), so `publishWidgetData()`
    /// can skip the cfprefsd write + timeline reload when a refresh changed
    /// nothing user-visible — the macOS helper-sync path (`observeHelperSync`)
    /// fires it on every daemon collection with no debounce.
    var lastPublishedWidgetData: PublishedWidgetData?

    /// Puts the encoded payload in the app group (nil takes it away) and has
    /// the widgets draw again. Runs on `widgetWriteQueue`. A seam for tests,
    /// which must not write there.
    var storeWidgetData: @Sendable (Data?) -> Void = { encoded in
        let group = UserDefaults(suiteName: "group.yyh.CLI-Pulse")
        if let encoded {
            group?.set(encoded, forKey: "widgetData")
        } else {
            group?.removeObject(forKey: "widgetData")
        }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    // MARK: - Auth State
    //
    // v1.10 P2-3 slice 3: extracted into a child `AuthState` ObservableObject.
    // Views that only need auth/profile/pairing status observe `authState`
    // directly via `@EnvironmentObject`, so login/profile/pairing updates
    // don't invalidate the entire AppState-observing tree. The 4 computed
    // properties below preserve AppState's public API so existing internal
    // callers (AuthManager.applyAuthenticatedState, DemoDataProvider,
    // DataRefreshManager contexts) keep working.
    public let authState = AuthState()

    public var isAuthenticated: Bool {
        get { authState.isAuthenticated }
        set { authState.isAuthenticated = newValue }
    }
    public var isPaired: Bool {
        get { authState.isPaired }
        set { authState.isPaired = newValue }
    }
    public var userId: String {
        get { authState.userId }
        set { authState.userId = newValue }
    }
    public var userName: String {
        get { authState.userName }
        set { authState.userName = newValue }
    }
    public var userEmail: String {
        get { authState.userEmail }
        set { authState.userEmail = newValue }
    }

    // MARK: - Data
    @Published public var dashboard: DashboardSummary?
    /// 1.68: `dashboard` as a refresh, a scan or Demo brought it. What is
    /// counted for today goes over it more than once in a refresh
    /// (`applyCostSummaryToDashboard`), each time from here, so that a figure
    /// nothing counts any more does not stay.
    var dashboardAsRead: DashboardSummary? {
        didSet { dashboard = dashboardAsRead }
    }
    @Published public var sessions: [SessionRecord] = []
    @Published public var devices: [DeviceRecord] = []
    /// 1.61 (B5): this Mac's host name, which names its own session rows, and
    /// the id its helper is paired as (or the local route's "local"), so "Hide
    /// personal information" numbers those rows as this Mac
    /// (`deviceNameNumbers`). Set after each refresh on a Mac; nil elsewhere,
    /// signed out and in Demo.
    @Published public internal(set) var thisMacDevice: DeviceNameNumbers.ThisDevice?
    /// 1.61 (B5): the device this Mac's helper is paired as for the signed-in
    /// account, as `refreshThisMacPairing` last read it.
    var thisMacPairedDeviceId: String?

    // v1.10 P2-3 slice 5: extracted into a child ProviderState ObservableObject.
    // `providers`, `providerConfigs`, `providerDetails`, `costSummary`, and
    // `editingProviderAccountID` live on `providerState`; AppState exposes them as
    // computed forwarders so setProviderEnabled/toggleProvider/DemoDataProvider/
    // DataRefreshManager-payload-assign compile unchanged.
    public let providerState = ProviderState()

    public var providers: [ProviderUsage] {
        get { providerState.providers }
        set { providerState.providers = newValue }
    }

    public var providerAccounts: [ProviderAccountUsage] {
        get { providerState.providerAccounts }
        set { providerState.providerAccounts = newValue }
    }

    // v1.10 P2-3 slice 4: extracted into a child AlertState ObservableObject.
    // `alerts` and `suppressedAlertIDs` now live on `alertState`; AppState
    // exposes them as computed forwarders so existing mutators (AuthManager
    // sign-out reset, DemoDataProvider, DataRefreshManager payload assign,
    // suppression helpers) compile unchanged through implicit `self`.
    public let alertState = AlertState()

    public var alerts: [AlertRecord] {
        get { alertState.alerts }
        set { alertState.alerts = newValue }
    }

    // MARK: - Subscription
    //
    // v1.10 P2-3 slice 2: exposed as `let`, not `@Published`. Views that read
    // subscription state (SubscriptionSection, iOSSettingsTab) now
    // observe `SubscriptionManager` directly via `@ObservedObject`, so tier /
    // product changes re-render only those views instead of invalidating the
    // entire AppState tree via a blanket `objectWillChange.sink` forwarder.
    public let subscriptionManager: SubscriptionManager

    // MARK: - UI State
    /// Coerced to `.overview` if anything selects a tab that is not offered.
    ///
    /// Without this, a hidden tab is a blank screen rather than a missing
    /// one: SwiftUI's `TabView` renders nothing when `selection` matches no
    /// child's `.tag`. Nothing sets a hidden tab today, which is exactly why
    /// the guard belongs here — a future deep link, notification route or
    /// restored state would fail silently and far from this file.
    @Published public var selectedTab: Tab = .overview {
        didSet {
            if !selectedTab.isVisible { selectedTab = .overview }
        }
    }
    @Published public var isLoading = false {
        didSet {
            // 1.61 (B2): whoever held the flag let go of it. Only a holder
            // that a refresh was skipped behind (a sign-in, a session restore)
            // owes one; a refresh's own release finds nothing owed.
            guard oldValue, !isLoading else { return }
            runRefreshOwedWhenLoadingEnds()
        }
    }
    @Published public var lastError: String?
    @Published public var tierLimitWarning: String?
    /// Count of providers the tier-migration just auto-disabled.
    /// When > 0, the Overview shows a dismissible one-time banner with an
    /// "Edit in Settings" deep-link. Reset to 0 by dismissProviderLimitMigrationBanner().
    @Published public var providerLimitMigrationCount: Int = 0
    /// 1.57: Kimi K2 and CrossModel are no longer supported, and this Mac had
    /// one of them set up. The popover shows a one-time notice until it is
    /// dismissed (`dismissRetiredProviderNotice()`; `RetiredProviderNotice`).
    @Published public var showsRetiredProviderNotice = false
    @Published public var lastRefresh: Date?
    @Published public var serverOnline = false
    @Published public var isLocalMode = false
    /// v1.50 W-C: the user's answer to "may CLI Pulse read this Mac".
    ///
    /// Deliberately a separate published value from `isLocalMode`, which answers
    /// "do you want an account". The wizard's close button sits on step 0 and
    /// sets `isLocalMode`; the card describing what gets read is step 2. Folding
    /// the two together would treat someone's choice about accounts as their
    /// answer about data. See `LocalScanConsent`.
    ///
    /// Loaded from defaults at init and written only from an explicit user
    /// action — the disclosure sheet's two buttons, or the Settings row.
    @Published public var localScanConsent: LocalScanConsent =
        LocalScanConsentStore.load() {
        didSet {
            guard localScanConsent != oldValue else { return }
            LocalScanConsentStore.save(localScanConsent)
            mirrorLocalScanConsentForHelper()
            #if os(macOS)
            // "Not now" stops the passes, so nothing would replace the Codex
            // card's reset-credits reading: it goes now, not at the next launch.
            if localScanConsent == .declined {
                CodexResetCreditsStore.shared.clearAll()
                // 1.65: nor may a folder be asked for above a scan that is off.
                needsScannerFolderAccess = false
                // Nor a verdict go with a later report. The helper's copy
                // stays: it is paused, and sends nothing.
                noteScanVerdict(nil)
                // 1.67: what was read here counts no more. On a synced Mac the
                // next refresh plans from the account's figures.
                quotaResetNotices.withdrawAll()
            }
            // 1.65 (A3): after a yes the folder is asked for at once, not when
            // the first refresh gets there. Here, so that every way to answer
            // has it: the disclosure (which stores this answer last), the
            // Settings switch, and "Start local scan" on the Overview.
            updateScannerFolderAccess()
            #endif
        }
    }
    /// v1.55: the answer to disclosure v2 — may CLI Pulse read session logs
    /// older than the routine 30 days, to fill in the usage history. Separate
    /// from `localScanConsent` so that refusing it leaves a v1 yes intact.
    /// Written only by the disclosure's buttons and the Settings switch.
    @Published public var localScanConsentV2: LocalScanConsent =
        LocalScanConsentStore.loadV2() {
        didSet {
            guard localScanConsentV2 != oldValue else { return }
            LocalScanConsentStore.saveV2(localScanConsentV2)
            mirrorLocalScanConsentForHelper()
        }
    }

    /// Copies both answers to the app group for the LoginItem helper, which
    /// cannot read this app's defaults (`LocalScanConsentStore.mirror`), and
    /// when that changed what the helper would read, tells it so that it acts
    /// on the answer now rather than at its next cycle, up to two minutes
    /// later. macOS only: nothing else has a helper.
    func mirrorLocalScanConsentForHelper() {
        #if os(macOS)
        guard let helperDefaults = helperDefaultsForThisRuntime else { return }
        let changed = LocalScanConsentStore.mirror(
            consent: localScanConsent,
            consentV2: localScanConsentV2,
            to: helperDefaults
        )
        if changed { notifyHelper?() }
        #endif
    }

    /// The account as the helper needs it (`HelperAccountRecord`): signed in
    /// as whom, local mode, or neither. Demo mode reads nothing, so it counts
    /// as neither even though it shows an account. Public for Settings ›
    /// Companion CLI, whose not-paired hint depends on it.
    public var accountRecordForHelper: HelperAccountRecord {
        if isDemoMode { return .signedOut }
        if isAuthenticated, !userId.isEmpty { return .signedIn(userId: userId) }
        return isLocalMode ? .localMode : .signedOut
    }

    /// Tells the helper which account the app is in (`HelperIPC.appAccountKey`).
    /// Its pairing survives a sign-out and an account switch, so without this
    /// it went on uploading to the account the pairing was made for. Called
    /// where the app applies each state.
    func recordAccountForHelper() {
        #if os(macOS)
        guard let helperDefaults = helperDefaultsForThisRuntime else { return }
        if HelperIPC.recordAppAccount(accountRecordForHelper, to: helperDefaults) {
            notifyHelper?()
        }
        #endif
    }

    /// Whether the helper, given this app's answer and account, should be
    /// reading nothing. Settings compares it with what the helper reports: a
    /// helper that should be paused and does not say so is one left running
    /// from before an update (`HelperStatusLine`).
    public var helperShouldBePaused: Bool {
        !LocalCollectionPolicy.helperCycle(
            mirroredConsent: localScanConsent,
            account: accountRecordForHelper,
            pairedUserId: { nil }
        ).reads
    }

    /// `helperDefaults`, where this runtime may write to a helper's app group
    /// at all. The same double check as the provider-config copy: a QA or
    /// quarantined runtime writes nothing there even when handed the suite
    /// (`QARuntimeSideEffectPolicyTests`).
    private var helperDefaultsForThisRuntime: UserDefaults? {
        runtimeEnvironment.capabilities.allowsHelperRegistration
            ? helperDefaults
            : nil
    }

    /// v1.55: set by "Choose again…" in Settings › Privacy, for a signed-in Mac
    /// whose answer is "Not now" (`LocalCollectionPolicy.offersChoosingAgain`).
    /// While it is set the popover shows the first ask again; any answer on it
    /// clears it. Not persisted: it is a request to see a screen, not an answer,
    /// and on its own it lets nothing be read.
    @Published public var isChoosingLocalScanAgain = false

    /// The three values above as one, for `LocalScanConsentState`'s transitions.
    private var localScanConsentState: LocalScanConsentState {
        LocalScanConsentState(
            consent: localScanConsent,
            consentV2: localScanConsentV2,
            isChoosingAgain: isChoosingLocalScanAgain
        )
    }

    /// "Choose again…": reopens the first ask. Does nothing where Settings would
    /// not offer it (`LocalScanConsentState.requestChoosingAgain`).
    public func chooseLocalScanAgain() {
        var next = localScanConsentState
        next.requestChoosingAgain(isAuthenticated: isAuthenticated, isDemoMode: isDemoMode)
        isChoosingLocalScanAgain = next.isChoosingAgain
    }

    /// Records an answer from the disclosure and, when it lets collection run,
    /// starts a refresh so the answer produces something to look at instead of
    /// a wait for the next tick. The gate is the stored state, not this call:
    /// flipping the answers is what lets the next refresh through.
    ///
    /// `question` is the screen the answer came from; each answer is stored for
    /// the question that screen asked (`LocalCollectionPolicy.answering`).
    public func answerLocalScanDisclosure(
        _ choice: LocalScanChoice,
        to question: LocalScanQuestion
    ) {
        var answers = localScanConsentState
        answers.answer(choice, to: question)
        isChoosingLocalScanAgain = answers.isChoosingAgain
        // v2 first: `localScanConsent` is what the popover's routing and the
        // refresh gate read first, so by the time it changes the v2 answer the
        // next refresh needs is already on file.
        localScanConsentV2 = answers.consentV2
        localScanConsent = answers.consent
        if LocalCollectionPolicy.allowsCollection(
            isAuthenticated: isAuthenticated,
            consent: localScanConsent
        ) {
            #if os(macOS)
            // 1.65: not `requestRefresh()`. After a sign-in this question comes
            // while the sign-in's own refresh may still run: it would be
            // cancelled, and this one skipped behind it.
            Task { await refreshAfterCurrent() }
            #else
            requestRefresh()
            #endif
        }
    }
    /// Stable account targeted by the standalone provider editor.
    public var editingProviderAccountID: UUID? {
        get { providerState.editingProviderAccountID }
        set { providerState.editingProviderAccountID = newValue }
    }

    // MARK: - Provider Management
    /// v1.10 P2-3 slice 5: forwarders to `providerState.*`.
    public var providerConfigs: [ProviderConfig] {
        get { providerState.providerConfigs }
        set { providerState.providerConfigs = newValue }
    }
    public var providerDetails: [ProviderDetail] {
        get { providerState.providerDetails }
        set { providerState.providerDetails = newValue }
    }
    public var costSummary: CostSummary {
        get { providerState.costSummary }
        set { providerState.costSummary = newValue }
    }
    public var locallySupplementedProviders: Set<String> = []
    /// 1.68: `RefreshPayload.statusOnlyProviders`.
    var statusOnlyProviders: Set<String> = []

    // MARK: - Local alert suppression (v1.9.3)
    /// Alert IDs (locally generated, e.g. `quota-<provider>-<tier>-<threshold>`)
    /// that the user explicitly resolved/snoozed and should not re-fire from
    /// `AlertGenerator.evaluateQuotaAlerts` until the suppression expires.
    /// Another threshold is another ID. 1.68: a resolved one expires with the
    /// limit's reset; `Date.distantFuture` is for a limit without a reset time
    /// (`AlertSuppression.bindingPermanent`). Persisted in UserDefaults.
    ///
    /// v1.10 P2-3 slice 4: forwarder to `alertState.suppressedAlertIDs`.
    /// Preserves the original `public internal(set)` API contract — external
    /// callers can read, only this module can mutate.
    public internal(set) var suppressedAlertIDs: [String: SuppressionEntry] {
        get { alertState.suppressedAlertIDs }
        set { alertState.suppressedAlertIDs = newValue }
    }

    // v1.10 P2-3 slice 1: the concrete types + pure logic moved to
    // AlertSuppression.swift. These type aliases + static passthroughs
    // preserve the existing AppState.SuppressionEntry / AppState.prunedSuppressions
    // public API surface for all existing callers and tests.

    public typealias SuppressionEntry = AlertSuppression.Entry

    internal static let suppressedAlertsKey   = AlertSuppression.legacyKey
    internal static let suppressedAlertsV2Key = AlertSuppression.currentKey

    public nonisolated static var permanentSuppressionRetentionDays: Double {
        AlertSuppression.permanentRetentionDays
    }

    /// Facade: defers to `AlertSuppression.prune(_:now:retentionDays:)`.
    public nonisolated static func prunedSuppressions(
        _ entries: [String: SuppressionEntry],
        now: Date,
        retentionDays: Double = AlertSuppression.permanentRetentionDays
    ) -> (active: Set<String>, kept: [String: SuppressionEntry]) {
        AlertSuppression.prune(entries, now: now, retentionDays: retentionDays)
    }

    // MARK: - Cost Usage Scan (precise token data from local JSONL logs, macOS only)
    @Published public var costUsageScanResult: CostUsageScanResult? {
        // v1.58 (P1-6): a new scan can number the projects differently.
        didSet { projectNameNumbersMemo = nil }
    }
    /// `projectNameNumbers(hidePersonalInfo:now:)`'s last answer
    /// (PersonalInfoMaskSessions.swift). Not published: keeping it changes
    /// nothing anyone sees.
    var projectNameNumbersMemo: ProjectNameNumbersMemo?
    /// 1.65 (A3): how often the logs have been read again on request
    /// (`rescanLogs`). A refresh that started at an older count holds an older
    /// scan than the one on screen.
    var scanGeneration: UInt64 = 0
    /// 1.65: the ⌘R that was pressed during a refresh and waits for its end
    /// (`requestManualRefresh`).
    var waitingManualRefresh: Task<Void, Never>?
    /// v1.9.4: the app is sandboxed and no folder grant opens any session-log
    /// folder of either log provider (`CostUsageScanner.lacksEveryLogFolder`),
    /// so there is nothing to read until the user grants one. Drives the
    /// folder row of "Finish setup". 1.65 (A3): the grants alone decide it, so it
    /// is known before anything is read (`updateScannerFolderAccess`).
    @Published public var needsScannerFolderAccess: Bool = false
    #if os(macOS)
    /// 1.65: what the last log scan of this Mac found, for this app's status
    /// report; nil before one and after "Not now". Not published: no view
    /// draws it (`noteScanVerdict`).
    private(set) var scanVerdict: LocalScanVerdict?
    #endif

    /// v1.44 W3: what happened to each provider on the last collector pass.
    ///
    /// Populated for EVERY configured provider, not just the ones that
    /// produced data — that is the point. Before this, a provider the user had
    /// disabled, one we have no collector for, one missing credentials and one
    /// whose collector threw were all equally invisible, so neither the user
    /// nor we could tell them apart. Empty until the first pass completes,
    /// and permanently empty off macOS (nothing else runs collectors).
    @Published public var collectorOutcomes: [ProviderKind: CollectorOutcome] = [:]

    /// v1.44 W5: set when the app auto-enabled its login item at first value,
    /// so Overview can show the "we did this, undo?" notice exactly once.
    /// Cleared when the user dismisses or undoes it.
    @Published public var showLaunchAtLoginNotice = false

    /// Single-flight guard for the detached collector-status upload. Not
    /// `@Published` — it is scheduling state, not something a view renders.
    var isReportingCollectorStatus = false

    /// v1.56: whether any of `provider`'s scanned cost on `onDate` (every
    /// scanned day when nil) was charged at a rate borrowed from a neighbouring
    /// model. The provider card shows that cost as "≈$…".
    ///
    /// The card's figure can be the cloud's rather than this scan's (it shows
    /// the larger). The cloud's includes what this Mac uploaded, priced with
    /// this table, and can also include other Macs' uploads, priced with
    /// whatever table their version carries. The mark says this Mac's part
    /// includes a borrowed rate; it cannot vouch for the other Macs' part.
    public func scanPriceIsApproximate(for provider: String, onDate: Date? = nil) -> Bool {
        guard let scan = costUsageScanResult else { return false }
        let key = onDate.map { DayKey.string(from: $0) }   // the scanner's Gregorian keys
        return scan.entries.contains {
            $0.provider == provider && $0.priceIsApproximate && (key == nil || $0.date == key)
        }
    }

    /// `scanPriceIsApproximate` over the rolling 7-day window.
    public func scanPriceIsApproximateThisWeek(for provider: String) -> Bool {
        guard let scan = costUsageScanResult else { return false }
        let cutoffKey = DateRange.rollingWeekStartYMD(from: Date())
        return scan.entries.contains {
            $0.provider == provider && $0.priceIsApproximate && $0.date >= cutoffKey
        }
    }

    // MARK: - Cost Forecast
    @Published public var costForecast: CostForecast?
    @Published public var dailyUsage: [DailyUsage] = []

    // MARK: - Usage-activity heatmap (v1.41, iOS)
    /// Cloud-hydrated daily archive powering the iOS usage-activity heatmap.
    /// macOS builds its own archive from the authoritative local JSONL scan
    /// (DailyUsageArchiveManager); iOS has no local scan, so this is cloud-only
    /// fidelity — the same caveat the iOS cost forecast already carries. Rebuilt
    /// from scratch on each refresh so the cloud stays authoritative (today's
    /// growing total isn't frozen by fill-only merge semantics).
    @Published public var usageArchive: DailyUsageArchive = DailyUsageArchive()
    private var usageArchiveLoadedAt: Date?

    /// Whose days `usageArchive` holds: a user id, or `demoUsageArchiveOwner`.
    ///
    /// The archive is account-scoped data behind a five-minute cache, and it
    /// used to have no owner. `applySignedOutState` resets every other piece of
    /// account state — its own comment says so "a different account signing in
    /// on the same device doesn't briefly inherit the previous user's" data —
    /// but this property arrived later (v1.41) and was never added to it. So a
    /// sign-out followed by a different sign-in inside the TTL showed the first
    /// account's heatmap, and because an empty fetch deliberately keeps the
    /// previous archive, it could keep showing it well past the TTL too.
    private(set) var usageArchiveOwner: String?
    static let demoUsageArchiveOwner = "__demo__"

    private var currentUsageArchiveOwner: String {
        isDemoMode ? Self.demoUsageArchiveOwner : userId
    }

    /// Fetch up to a year of daily usage from Supabase and fold it into
    /// `usageArchive`. Cheap-cached: within `ttl` of the last successful load it
    /// no-ops (the heatmap is opened deliberately, not polled). A failed/empty
    /// fetch leaves the previous archive intact — for the SAME owner only.
    ///
    /// In Demo mode the archive comes from `DemoDataProvider.dailyUsage` instead,
    /// through the same `mergeCloudDays` fold as real rows. Before this, "Try
    /// Demo" showed a fully populated dashboard with one empty card in the middle
    /// of it: the fetch ran unauthenticated, returned nothing, and the card fell
    /// back to its scope caption.
    public func refreshUsageArchive(days: Int = 365, ttl: TimeInterval = 300, force: Bool = false) async {
        let owner = currentUsageArchiveOwner
        if owner != usageArchiveOwner { resetUsageArchive(owner: owner) }
        if !force, let at = usageArchiveLoadedAt, Date().timeIntervalSince(at) < ttl { return }

        if isDemoMode {
            var a = DailyUsageArchive()
            a.mergeCloudDays(DemoDataProvider.dailyUsage(days: days))
            adoptUsageArchive(a, owner: owner)
            return
        }

        let rows = await api.fetchDailyUsage(days: days)
        // The account can change while the fetch is suspended. Rows fetched for
        // one owner must never land in another owner's archive.
        guard currentUsageArchiveOwner == owner, !rows.isEmpty else { return }
        adoptUsageArchive(Self.usageArchive(fromCloudRows: rows), owner: owner)
    }

    /// The archive the iPhone builds from a year of fetched rows.
    ///
    /// `CloudEntry(archiving:)` counts each token once: a Codex row's input
    /// already includes its cached input, which the archive would otherwise
    /// add a second time. The rows keep the split, so every day of the year is
    /// right here, the old ones included; only the Mac's local archive holds
    /// days it cannot correct.
    nonisolated static func usageArchive(fromCloudRows rows: [DailyUsage]) -> DailyUsageArchive {
        var a = DailyUsageArchive()
        a.mergeCloudDays(rows
            .filter { $0.model != ScanEntry.messageBucketModel }
            .map(CloudEntry.init(archiving:)))
        return a
    }

    /// Drop the archive and its cache stamp. `owner` records who the (now empty)
    /// archive belongs to; `nil` means nobody, which is the signed-out state.
    func resetUsageArchive(owner: String? = nil) {
        usageArchive = DailyUsageArchive()
        usageArchiveLoadedAt = nil
        usageArchiveOwner = owner
    }

    func adoptUsageArchive(_ archive: DailyUsageArchive, owner: String) {
        usageArchive = archive
        usageArchiveLoadedAt = Date()
        usageArchiveOwner = owner
    }

    // MARK: - Yield Score
    @Published public var yieldScoreDailyRows: [YieldScoreRow] = []
    /// The account's daily usage rows over the longest range: Yield Score's
    /// dollars. Read only when there are `yieldScoreDailyRows`.
    @Published public var yieldScoreCosts: [DailyUsage] = []
    @Published public var yieldScoreRange: YieldScoreRange = .thirtyDays
    /// Server-persisted opt-in for git activity tracking. Source of truth is
    /// `user_settings.track_git_activity`. Mirrored locally for UI toggle binding.
    @Published public var gitTrackingEnabled: Bool = false

    /// Server-persisted opt-in for Remote Agent Sessions / Remote Approvals.
    /// Source of truth is `user_settings.remote_control_enabled`. Default OFF —
    /// the same flag is enforced server-side on every helper RPC, so toggling
    /// it off here actually severs the helper end of the channel, not just
    /// the UI affordance.
    @Published public var remoteControlEnabled: Bool = false

    /// Whether the remote **session** plane is offered: starting a CLI session
    /// from another device, streaming its terminal, and approving its
    /// tool-permission prompts.
    ///
    /// Retired — `RemoteSessionPlane.isEnabled` is `false`, so this is always
    /// `false` regardless of the user setting. See that type for the
    /// production measurements.
    ///
    /// Deliberately a CONJUNCTION rather than a bare `false`: if the plane is
    /// ever re-enabled, the user's own opt-in still governs. A flag that
    /// short-circuits the consent check would be a different and worse change
    /// than the one being made here.
    ///
    /// `remoteControlEnabled` keeps its own meaning and its own call sites —
    /// it still authorises **machine controls** (fan, low-power mode,
    /// keep-awake), which work, have been used, and are enforced against the
    /// same column server-side.
    public var remoteSessionsEnabled: Bool {
        RemoteSessionPlane.isEnabled && remoteControlEnabled
    }

    /// True while a `setRemoteControlEnabled` PATCH is in flight. UI binds
    /// `disabled(state.remoteControlSaving)` on the Toggle so the user can't
    /// fire a second toggle on top of the first; periodic settings refreshes
    /// also skip overwriting `remoteControlEnabled` while this is true so a
    /// stale server response can't undo the user's latest intent (Codex
    /// review iter5 P1: latest-intent-wins).
    @Published public var remoteControlSaving: Bool = false

    /// Last APNs token we successfully synced to the server, lower-case
    /// hex. Nil = no token registered yet (or just unregistered on logout).
    /// Lives in memory only — persistence is in the server's
    /// `app_push_tokens` table; we re-register on each app launch when
    /// APNs hands us a token, which costs one cheap RPC.
    @Published public var registeredPushToken: String?

    /// In-memory cache of an APNs token that was delivered BEFORE the
    /// user signed in. APNs delivers the token once per launch via the
    /// `didRegisterForRemoteNotificationsWithDeviceToken` callback; if
    /// we drop it pre-auth, the user has to relaunch the app post-login
    /// to get push notifications working. Instead we cache here, then
    /// `flushPendingPushTokenIfAvailable` replays it from
    /// `applyAuthenticatedState` so every sign-in path picks it up.
    /// Cleared after a successful server-side register.
    public var pendingPushTokenRegistration: PendingPushTokenRegistration?

    // MARK: - Remote Approvals (v0.26 — Phase 1 MVP)
    /// Pending remote permission requests pulled from
    /// `remote_app_list_pending_approvals`. Refreshed lazily — only when the
    /// approvals sheet is open or the menu-bar popover is visible AND
    /// `remoteSessionsEnabled` is true. We do NOT poll while the feature is
    /// disabled; that's both wasted bandwidth and an inadvertent leak signal.
    /// Retired since v1.52.1, so that predicate is constant-false and this
    /// never populates.
    @Published public var remotePendingApprovals: [RemotePermissionRequest] = []
    @Published public var remoteApprovalsLastRefresh: Date?
    @Published public var remoteApprovalsError: String?

    // MARK: - Remote Sessions (Sessions Input iter 1)
    /// Managed Claude sessions the helper has spawned (or is about to
    /// spawn). Pulled from `remote_app_list_sessions`. Refreshed only
    /// while the Sessions UI is on screen AND `remoteSessionsEnabled`
    /// — same gating discipline as `remotePendingApprovals`. Cleared
    /// when the gate closes and on logout. Retired since v1.52.1.
    @Published public var remoteSessions: [RemoteSession] = []


    // MARK: - Remote Session Events (Sessions Input iter 2 — live tail)


    // MARK: - Local Session Control (Phase 3 Iter 1, macOS-only)
    #if os(macOS)
    /// True iff the most recent `LocalSessionControlClient.hello()`
    /// against this Mac's helper UDS socket succeeded. Drives the
    /// "helper not running" banner and the local-vs-remote routing
    /// decision in `openManagedClaudeSession`. Reset to false on any
    /// transport failure.
    @Published public var localHelperReachable: Bool = false

    /// Last known `local_control_enabled` value reported by the
    /// helper. Defaults false (privacy-default opt-out). Updated by
    /// `setLocalControlEnabled`; not refreshed automatically because
    /// reading it back from the helper would itself require the gate
    /// to be on for most methods (chicken-and-egg).
    @Published public var localControlEnabled: Bool = false

    /// Capability flags returned by the helper's `hello`. Used by the
    /// macOS UI to decide which controls to enable when local routing
    /// is in effect (iter 1: start / list / stop only).
    @Published public var localCapabilities: SessionControlCapabilities?
    /// M4.4c: the method names the socket-owner helper advertised in `hello`.
    /// Empty until the first successful hello. The tmux-wrap UI gates on these
    /// so an older helper (without the verbs) shows an update-required state
    /// instead of erroring on click.
    @Published public var localSupportedMethods: Set<String> = []

    /// Phase 4 helper-bundling: status of the embedded LaunchAgent.
    #if os(macOS)
    /// Drives the Settings → Helper status surface so users can see
    /// whether the embedded helper is running (`.registered`),
    /// missing (`.bundledBinaryMissing` — dev build before Run
    /// Script phase), or in error. Live-updated by
    /// `ensureHelperAgentRegistered()` on app launch. macOS-only —
    /// `HelperLifecycleManager.Status` is itself `#if os(macOS)`
    /// because `SMAppService` only exists on macOS.
    ///
    /// ⚠️ `.registered` means "launchd accepted the plist", NOT "the helper is
    /// running" — `SMAppService` reports `.enabled` for a job that has never
    /// executed. For whether the agent is alive, read
    /// `helperAgentReconcileOutcome`, which comes from launchd's own job record.
    @Published public var helperAgentStatus: HelperLifecycleManager.Status = .notRegistered

    /// v1.46: what launch-time reconciliation found and did — the signal that
    /// can tell "registered and running" apart from "registered and failing to
    /// spawn". `.repairFailed` is the state worth putting in front of a user:
    /// the helper is registered, was re-registered, and still will not start.
    @Published public var helperAgentReconcileOutcome:
        HelperLifecycleManager.ReconcileOutcome = .skipped("not yet checked")
    #endif

    #if os(macOS)
    /// Lifecycle manager for the embedded `cli_pulse_helper`
    /// LaunchAgent. macOS-only — `HelperLifecycleManager` itself is
    /// `#if os(macOS)`-guarded because `SMAppService` doesn't exist on
    /// iOS / watchOS / Widgets, and those targets have no helper to
    /// supervise. Held as an `actor` so registration / unregistration
    /// can be invoked safely from any thread without races on the
    /// SMAppService API.
    public let helperLifecycle = HelperLifecycleManager()
    #endif

    /// Helper protocol version reported by `hello`. Pinned at 1 by
    /// the iter-1 server; iter 2A may bump it.
    @Published public var localProtocolVersion: Int = 0

    /// v1.15: subset of `["claude","codex","gemini"]` the helper can
    /// actually spawn on this Mac, reported in the `hello` reply.
    /// Empty when the helper hasn't been upgraded to v1.15 yet — the
    /// spawn picker treats empty as "unknown, allow all" so users on a
    /// rolling-out helper aren't blocked from spawning Claude.
    @Published public var localProviderAvailability: [String] = []

    /// Per-provider plan-auth status ("on_plan"/"off_plan") from the helper's hello reply.
    /// A provider absent here (older helper, or status "unknown") ⇒ no warning. The spawn
    /// picker reads this to warn before launching an off-plan (billed) managed session
    /// (e.g. Codex with an api-key login that would bill the OpenAI API, not the plan).
    @Published public var localProviderPlanStatus: [String: String] = [:]

    /// v1.34 R1d: the semantic version of the helper that currently OWNS the
    /// managed-session socket, from the `hello` reply (`helper_version`). Empty
    /// when unreachable, or when an ancient helper omits the field. Drives
    /// `localHelperBelowOAuthFloor` — the Claude-on-Max safety gate. Note this
    /// is the SOCKET OWNER, which on a Mac with a stale `.pkg` helper installed
    /// is NOT necessarily the app-bundled helper (the bundled helper cedes to a
    /// live peer), so we must check whoever actually answers `hello`.
    @Published public var localHelperVersion: String = ""

    /// Whether that socket owner is the agent built into the app
    /// (`SessionControlHello.isSwiftBundled`) rather than the Companion CLI.
    @Published public var localHelperIsBuiltIn: Bool = false

    /// Last error string from any local-control call, surfaced inline
    /// in the Sessions UI when non-nil. Cleared on a successful
    /// `refreshLocalSessionControlState`.
    @Published public var localHelperError: String?

    /// Phase 3 Iter 2A: same-Mac Claude processes the helper detected
    /// via `_detect_provider` (PR #14) but does NOT own. Read-only
    /// from the macOS UI's perspective: the Sessions tab renders
    /// these in a separate "Detected on this Mac" section so users
    /// can see what's running outside CLI Pulse without believing
    /// the app can safely write to or stop them. Populated from
    /// `LocalSessionControlClient.listSessions` filtered to
    /// `controllable == false`.
    @Published public var localDetectedSessions: [SessionControlSummary] = []

    /// Companion to `localDetectedSessions` for the helper-owned
    /// managed rows the local UDS surface returned on the most recent
    /// refresh. The macOS UI continues to drive its primary list off
    /// `remoteSessions` (which already includes managed local rows
    /// via the helper's `register_session` RPC). This field exists
    /// for tests + future UI surfaces that want to render
    /// local-managed-only without waiting for Supabase freshness.
    @Published public var localManagedSessions: [SessionControlSummary] = []

    /// The managed session the Sessions tab has open. Here, not in the tab, so
    /// that a click on a notification can open one (`MacNotificationRouter`).
    @Published public var selectedManagedSessionID: String?

    /// Diagnostic snapshot from the most recent
    /// `refreshLocalSessionControlState` tick. Surfaced in the
    /// "Diagnose" panel under Sessions so the user (and Codex) can
    /// see resolved socket / token paths + existence state in the
    /// UI rather than having to read Xcode logs.
    ///
    /// Cleared to nil on logout / sign-out, otherwise refreshed
    /// every tick the Sessions tab is on screen.
    @Published public var localDiagnostics: LocalSessionControlClient.Diagnostics?

    /// PR #18 follow-up — most recent `~/.claude/settings.json` hook
    /// wiring status. The Sessions tab picks its hook banner from it
    /// (`ApprovalHookBanner.due`).
    ///
    /// Refreshed each `.task` tick of SessionsTab and on
    /// `refreshLocalSessionControlState`. `nil` while we haven't
    /// checked yet (suppresses banner during cold launch).
    @Published public var claudeApprovalHookStatus: ClaudeHookDetector.Status?

    /// M4.4c: opt-in shell-integration status (wraps future claude/codex into a
    /// CLI-Pulse tmux for full remote I/O). `nil` until first fetched.
    @Published public var shellIntegrationStatus: ShellIntegrationStatus?
    /// M4.4c: CLI-Pulse-wrapped tmux sessions discovered on this Mac (names the
    /// helper's `list_wrapped_sessions` returned) — the app offers to attach each.
    @Published public var wrappedSessions: [String] = []
    /// M4.4d: session ids of attached wrapped sessions the user opted into the
    /// cloud plane, so the phone can see and drive them. Empty by default — an
    /// external session the user launched themselves stays local-only until they
    /// say otherwise. Keyed by session id (see `WrappedSessionID`), not tmux
    /// name, because that's what the helper and the cloud row both key on.
    @Published public var wrappedCloudSharedSessionIds: Set<String> = []

    // MARK: - Local Session Control (Phase 3 Iter 2B, macOS-only)

    /// Iter 2B: structured pending approvals per managed session,
    /// keyed by session id. Populated from `subscribe_events`
    /// approval_requested frames AND from `get_pending_approvals`
    /// snapshots (the latter is the recovery path after a stream
    /// reconnect or app launch).
    ///
    /// **The Approve / Reject controls in SessionsTab MUST be gated
    /// on `localPendingApprovals[sessionId]?.isEmpty == false`.**
    /// This is the only correct way to determine whether a session
    /// has an outstanding approval — never infer from PTY output
    /// text.
    @Published public var localPendingApprovals: [String: [PendingApproval]] = [:]

    /// Iter 2B: rolling output preview per session, fed by
    /// `output_delta` events on the live stream. The macOS
    /// expanded-row view tails this string. Capped at
    /// `localOutputPreviewCap` chars per session so a chatty
    /// Claude session can't grow app memory unbounded.
    @Published public var localOutputPreview: [String: String] = [:]

    /// Per-session preview buffer cap. ~32 KB per session is plenty
    /// for the last few seconds of tail output without becoming a
    /// memory hog. The user reads this to decide when to send the
    /// next prompt; stale tail bytes don't add value.
    public static let localOutputPreviewCap: Int = 32 * 1024

    /// In-flight `subscribe_events` Tasks keyed by session id.
    /// `subscribeToLocalEvents(sessionId:)` populates this; the
    /// matching `unsubscribeFromLocalEvents` cancels the Task.
    /// Internal because the UI binds via @Published — only AppState
    /// itself reads/writes this map.
    internal var localEventTasks: [String: Task<Void, Never>] = [:]

    /// v1.16 hotfix: timestamps for optimistically-appended local
    /// session ids. The 3 s `refreshLocalSessionControlState` poll can
    /// race the helper's `register_session` write, returning a
    /// `list_sessions` response that does NOT include the just-spawned
    /// id. Without this map the next `reconcileLocalStaleSessionState`
    /// purges the live stream + preview, causing "no output" after a
    /// successful start. Entries within `localOptimisticGraceSeconds`
    /// are preserved across the merge in
    /// `refreshLocalSessionControlState`.
    internal var localOptimisticAppendedAt: [String: Date] = [:]

    /// Grace window (seconds) for `localOptimisticAppendedAt`. 30 s is
    /// conservative; helper register_session should complete in <1 s
    /// in the common case but Supabase upsert latency under poor
    /// network can push it higher.
    public static let localOptimisticGraceSeconds: TimeInterval = 30
    #endif

    /// Aggregated per-provider summaries over the currently-selected range.
    /// Re-derived on every access; cheap because the rows are few (≤ providers ×
    /// days, and per model for the costs).
    public var yieldScoreSummaries: [YieldScoreSummary] {
        YieldScoreAggregator.summarize(rows: yieldScoreDailyRows, costs: yieldScoreCosts, range: yieldScoreRange)
    }

    // MARK: - Auth Flow
    @Published public var otpSent = false
    @Published public var otpEmail = ""
    @Published public var pairingInfo: PairingInfo?
    @Published public var pairingError: String?
    @AppStorage("cli_pulse_demo_mode") public var isDemoMode = false

    // MARK: - Linked Identities
    /// OAuth identities (apple/google/github/email) linked to the current user.
    @Published public var linkedIdentities: [UserIdentity] = []
    /// Counts the reads `refreshLinkedIdentities` started. Only the newest may
    /// write the list: an older answer would bring back an unlinked method.
    var linkedIdentitiesRead = 0
    @Published public var isLinkingIdentity = false
    @Published public var linkIdentityError: String?

    // MARK: - v1.16 Companion CLI Helper Installer
    /// Drives the "Install / Update / Uninstall Companion CLI" UI. Lazily
    /// constructed on first access so unit tests that don't exercise this
    /// surface don't need to mock URLSession + UDS at all.
    #if os(macOS)
    @Published public var helperInstaller: HelperInstaller
    #endif

    // MARK: - v1.19 Developer ID App Updater
    /// Drives the "Check for Updates / Install Update" UI for the
    /// Developer ID DMG distribution channel. Only present in DEVID
    /// builds (MAS users get App Store updates via appstoreagent).
    #if os(macOS) && DEVID_BUILD
    @Published public var appUpdater: AppUpdater = AppUpdater()
    #endif

    // MARK: - v1.41 Remote machine control executor
    /// Polls the helper UDS for fan/LPM REQUESTS and executes them via the root
    /// fan daemon (FanControlClient). DEVID-only (the root daemon + FanControlClient
    /// are DEVID-only); gated at runtime by `remoteMachineControlEnabled` (default
    /// OFF) && the daemon being available. Started from `init()`; the fan dead-man
    /// heartbeat + TTL revert stay local so the phone never holds a boost.
    #if os(macOS) && DEVID_BUILD
    public let remoteMachineExecutor = RemoteMachineExecutor(
        fan: FanControlClient(),
        relay: LocalSessionControlClient(),
        // v1.42: the SHARED keep-awake controller — the same IOPM assertion the
        // local Machine-tab card drives, so remote + local are one source of truth.
        keepAwake: KeepAwakeController.shared
    )
    #endif

    // MARK: - Remote-control M0: LAN agent
    /// The Mac-side remote-control agent (listeners, Bonjour, pairing).
    /// Present on every macOS build; it decides at runtime whether it can
    /// run (`LANLinkAgent.unavailabilityReason` — the App Store build has
    /// no session-control helper to relay) and says so in Settings rather
    /// than binding a port with nothing behind it. Started from Settings
    /// when the user's persisted toggle is on; never at launch.
    #if os(macOS)
    public let lanAgent: LANLinkAgent
    #endif

    // MARK: - v1.19 G1 permission migration checker
    /// Detects TCC permission revocations on the MAS → DEVID migration
    /// path and surfaces a banner for re-granting. Snapshot writer runs
    /// on BOTH MAS and DEVID launches (same call); only DEVID builds
    /// trigger the comparison + nudge logic. Caller must invoke
    /// `runOnLaunch()` early in app init.
    #if os(macOS)
    @Published public var permissionMigrationChecker: AppPermissionMigrationChecker = AppPermissionMigrationChecker()
    #endif

    // MARK: - Webhook Integration
    @AppStorage("cli_pulse_webhook_enabled") public var webhookEnabled = false
    @AppStorage("cli_pulse_webhook_url") public var webhookURL = ""
    /// The account's saved webhook event filter, as last read or as the
    /// person last changed it here. It is the account's, not this device's:
    /// read with the account's settings (`applySavedWebhookEventFilter`),
    /// changed only through `editWebhookEventFilter`, which saves it.
    @Published public internal(set) var webhookEventFilter = WebhookEventFilter()
    /// Whether the account's saved filter has been read, and could be. Until
    /// it is `read`, the chips cannot be changed: the first change would save
    /// "these chips" over a filter nobody has seen (the Mac did exactly that
    /// before 1.58, when it never read the filter back).
    @Published public internal(set) var webhookEventFilterStatus = WebhookEventFilterStatus.notRead
    /// Whether `webhookEventFilter` is the account's saved filter.
    public var webhookEventFilterLoaded: Bool { webhookEventFilterStatus == .read }
    /// Moves on every change made here, every save that finishes and every
    /// sign-out. A read of the account's settings that began before it moved
    /// may predate the latest change, so it is not applied.
    var webhookEventFilterEpoch: UInt64 = 0
    /// Saves started and not finished. While one is, the server may still
    /// hold the previous filter, so a read is not applied.
    var webhookEventFilterSavesInFlight = 0
    /// The last save; the next one waits for it, so saves reach the server in
    /// the order the changes were made.
    var webhookEventFilterSave: Task<Void, Never>?
    /// Iter2: kill-switch for the inline `api.sendWebhook` path. Defaults
    /// to `true` so fresh installs use the server-side `webhook_jobs`
    /// fan-out (Postgres trigger → cron → edge), which works for closed
    /// clients, Android, watchOS, and cron-generated alerts. The flag
    /// exists so we can revert the migration without leaving users with
    /// no webhook delivery at all. Once the migration has soaked for one
    /// release cycle, `sendWebhook` can be deleted entirely and this
    /// flag retired.
    @AppStorage("cli_pulse_server_side_webhook_enabled") public var serverSideWebhookEnabled: Bool = true

    // MARK: - Settings - General
    nonisolated static let tokenKeychainKey = "cli_pulse_token"

    /// The stored access token: the one the Keychain could not take yet, if
    /// any (1.61, `SessionTokenStore`), else the Keychain's.
    public var storedToken: String {
        get { Self.loadStoredAccessToken() ?? "" }
        set { Self.persistAuthTokens(access: newValue, refresh: storedRefreshToken) }
    }

    nonisolated static func loadStoredAccessToken() -> String? {
        if let unsaved = SessionTokenStore.shared.unsavedPair {
            return unsaved.access.isEmpty ? nil : unsaved.access
        }
        return KeychainHelper.load(key: tokenKeychainKey)
    }

    /// 1.61: whether there is a stored session, there is none, or the Keychain
    /// cannot say because it is locked. Up to 1.61 a locked read was taken for
    /// "none": an iPhone launched in the background while locked (a Watch's
    /// `sendMessage` does that) restored nothing and stayed signed out.
    ///
    /// 1.64 (SEN-1): a deferred restore's timer comes here on the main thread,
    /// so it does not wait behind a keychain dialog: that reads as locked too,
    /// and the restore is tried again.
    var storedTokenRead: KeychainHelper.Read {
        if let unsaved = SessionTokenStore.shared.unsavedPair {
            return unsaved.access.isEmpty ? .absent : .value(unsaved.access)
        }
        switch lockAware(KeychainHelper.readNotBehindADialog(key: Self.tokenKeychainKey)) {
        case .value(let token) where token.isEmpty: return .absent
        case let read: return read
        }
    }

    var storedRefreshTokenRead: KeychainHelper.Read {
        if let unsaved = SessionTokenStore.shared.unsavedPair {
            return unsaved.refresh.map { $0.isEmpty ? .absent : .value($0) } ?? .absent
        }
        return lockAware(KeychainHelper.readNotBehindADialog(key: AuthManager.refreshTokenKeychainKey))
    }

    /// 1.61: while protected data is unavailable nothing the Keychain answers
    /// but a value is believed: whatever status a locked device returns for a
    /// `WhenUnlocked` item, it is a lock, not proof that there is no session.
    private func lockAware(_ read: KeychainHelper.Read) -> KeychainHelper.Read {
        if case .value = read { return read }
        if read == .deferred { return .locked }
        return isProtectedDataAvailable() ? read : .locked
    }

    /// 1.61: the Keychain says it holds no session (not merely that it cannot
    /// be read), and nothing waits to be written to it.
    public var storedSessionIsAbsent: Bool { storedTokenRead == .absent }

    /// Refresh cadence in seconds. `0` = the v1.40 "Adaptive" mode (2–30 min by
    /// menu-open recency / LPM / thermal). Fresh installs default to Adaptive
    /// (see `applyAdaptiveRefreshDefaultIfFreshInstall`); existing users keep
    /// whatever they had (the stored default was 120s).
    @AppStorage("cli_pulse_refresh_interval") public var refreshInterval: Int = 120
    /// One-time guard so the Adaptive default is applied to fresh installs only.
    @AppStorage("cli_pulse_refresh_adaptive_default_applied") var refreshAdaptiveDefaultApplied = false

    /// v1.40 PR-7: display currency for costs (storage stays USD; conversion at
    /// display time via CurrencyConverter). Use `displayCurrency` / `setDisplayCurrency`.
    /// Kept in `DisplayCurrency.store`, which is `DisplayPreferences.defaults`
    /// (`.standard` in the app), because every `AppState` pushes it into the
    /// process-wide `CurrencyConverter.shared`.
    @AppStorage(DisplayCurrency.defaultsKey, store: DisplayCurrency.store)
    var displayCurrencyRaw = DisplayCurrency.usd.rawValue
    public var displayCurrency: DisplayCurrency {
        DisplayCurrency(rawValue: displayCurrencyRaw) ?? .usd
    }
    public func setDisplayCurrency(_ currency: DisplayCurrency) {
        displayCurrencyRaw = currency.rawValue
        CurrencyConverter.shared.setCurrency(currency)
        objectWillChange.send()   // re-render the popover's cost labels immediately
        republishWidgetData()
        if runtimeEnvironment.capabilities.allowsCurrencyNetworkRefresh {
            Task { [weak self] in
                await CurrencyConverter.shared.refreshRatesIfStale()
                self?.republishWidgetData()
            }
        }
    }

    /// The widget payload carries the display currency and rate, so a new
    /// choice or a fetched rate reaches the widgets now rather than at the next
    /// data refresh. 1.68: so does a provider switched on or off
    /// (`saveProviderConfigMetadata`). Only once a refresh has published:
    /// before that there is no data here, and publishing would replace the
    /// widgets' last good numbers with zeros. The dedupe skips it when nothing
    /// changed.
    func republishWidgetData() {
        guard lastPublishedWidgetData != nil else { return }
        publishWidgetData()
    }

    @AppStorage("cli_pulse_show_cost") public var showCost = true
    @AppStorage("cli_pulse_notifications") public var notificationsEnabled = true {
        didSet { updateQuotaResetNotices() }
    }
    @AppStorage("cli_pulse_check_provider_status") public var checkProviderStatus = true
    @AppStorage("cli_pulse_session_quota_notifications") public var sessionQuotaNotifications = true {
        didSet { updateQuotaResetNotices() }
    }
    /// 1.67: a banner when a session waits for the user (an approval, a
    /// question, an error), and when it finished its turn. Off until turned on.
    @AppStorage("cli_pulse_session_waiting_notifications") public var sessionWaitingNotifications = false
    @AppStorage("cli_pulse_session_finished_notifications") public var sessionFinishedNotifications = false
    /// "Hide personal information". Views that mask account labels read the
    /// same key directly (`PersonalInfoMask`), so they redraw when it changes;
    /// the notification lets the iPhone send the Watch the new choice.
    @AppStorage(PersonalInfoMask.defaultsKey) public var hidePersonalInfo = false {
        didSet {
            guard hidePersonalInfo != oldValue else { return }
            NotificationCenter.default.post(name: .hidePersonalInfoDidChange, object: self)
        }
    }
    @AppStorage("cli_pulse_appearance") public var appearanceModeRaw = 0

    // MARK: - Machine controls (M1)
    /// Off by default, DEVID-only. Gates the Machine tab's "End Process"
    /// affordance — no destructive verb is reachable until the owner opts in
    /// (mirrors the Remote Control / local-fast-path opt-in posture). Read
    /// directly via @AppStorage in MachineHealthView, so the toggle and the
    /// affordance share one UserDefaults key with no drift.
    @AppStorage("cli_pulse_machine_controls_enabled") public var machineControlsEnabled = false

    // MARK: - Remote machine control (v1.41 "Mobile Machine")
    /// Off by default, DEVID-only, SECOND opt-in on top of `machineControlsEnabled`.
    /// Gates whether this Mac's `RemoteMachineExecutor` will honor fan-boost / Low
    /// Power Mode REQUESTS from the owner's other signed-in devices (phone/watch).
    /// A cloud command is only ever a request — the fan hold heartbeat + TTL revert
    /// stay entirely local. Read directly via UserDefaults by the executor (same
    /// key, no drift), mirroring `machineControlsEnabled`.
    @AppStorage(kRemoteMachineControlEnabledKey) public var remoteMachineControlEnabled = false

    public var appearanceMode: ColorScheme? {
        switch appearanceModeRaw {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }

    // MARK: - Settings - Display
    @AppStorage("cli_pulse_menubar_display_mode") public var menuBarDisplayModeRaw = MenuBarDisplayMode.icon.rawValue
    @AppStorage("cli_pulse_merge_icons") public var mergeMenuBarIcons = true

    public var menuBarDisplayMode: MenuBarDisplayMode {
        get { MenuBarDisplayMode(rawValue: menuBarDisplayModeRaw) ?? .icon }
        set { menuBarDisplayModeRaw = newValue.rawValue }
    }


    public enum Tab: String, CaseIterable {
        case overview = "Overview"
        case machine = "Machine"
        case providers = "Providers"
        case sessions = "Sessions"
        case alerts = "Alerts"
        case pet = "Pet"
        case settings = "Settings"

        public var icon: String {
            switch self {
            case .overview: return "gauge.with.dots.needle.33percent"
            case .machine: return "memorychip"
            case .providers: return "cpu"
            case .sessions: return "terminal"
            case .alerts: return "bell.badge"
            case .pet: return "pawprint.fill"
            case .settings: return "gear"
            }
        }

        public var label: String {
            switch self {
            case .overview: return L10n.tab.overview
            case .machine: return L10n.tab.machine
            case .providers: return L10n.tab.providers
            case .sessions: return L10n.tab.sessions
            case .alerts: return L10n.tab.alerts
            case .pet: return L10n.tab.pet
            case .settings: return L10n.tab.settings
            }
        }

        /// Whether this tab is offered to the user.
        ///
        /// Whether this tab is offered to the user.
        ///
        /// Currently every case is offered — `.swarm` was the one hidden tab
        /// and its source is gone as of v1.52.1. The mechanism stays because
        /// it cost thirty releases to learn it was needed: the macOS tab bar
        /// used to iterate `allCases`, so a tab believed to be dark-shipped
        /// was in fact visible in every build. Tab bars and sidebars must
        /// iterate `visibleCases`, and this predicate lives in CLIPulseCore
        /// so a test can reach it — one inside an app-target SwiftUI view has
        /// no test bundle to catch it.
        public var isVisible: Bool {
            switch self {
            case .overview, .machine, .providers, .sessions, .alerts, .pet, .settings:
                return true
            }
        }

        /// `allCases` minus the tabs that are not offered. Tab bars and
        /// sidebars must iterate this, never `allCases`.
        public static var visibleCases: [Tab] { allCases.filter(\.isVisible) }
    }

    public let api: APIClient
    let authManager: AuthManager
    #if os(macOS)
    /// 1.65: signing in with Apple, Google or GitHub. Kept here because it
    /// outlives the popover, which closes when the browser opens. Settable for
    /// tests.
    public internal(set) lazy var macSignIn = MacSignInFlow(state: self, seams: .live)
    #endif
    /// 1.60: the next try of a cold-launch restore that could not reach the
    /// server (`applyDeferredSessionRestore`), and how many have been made.
    /// 1.65: or of one that waits for a sign-in (`postponeSessionRestore`).
    var deferredSessionRestoreTask: Task<Void, Never>?
    var deferredSessionRestoreAttempts = 0
    /// 1.61: which session the app is in. Every sign-in, sign-out and switch
    /// to Demo or local mode moves it on. A session restore answers for the
    /// generation it started in, and its answer is dropped once that
    /// generation is over (`restoreSession()`). Tokens a refresh handed it on
    /// the way are dropped too after a sign-out (`APIClient.fenceCurrentSession`)
    /// or a sign-in (the client's stale-refresh guard); after Demo or local
    /// mode they are kept, since the Keychain session is still good. Before this a try still out when the user signed
    /// out (leaving Demo, say) found an app that was neither signed in, in
    /// Demo nor in local mode, and signed it back in.
    private(set) var sessionGeneration: UInt64 = 0
    func beginSessionGeneration() { sessionGeneration &+= 1 }
    /// 1.65: the sign-ins the person asked for that are on their way to our
    /// server: an email code, a password, Apple, Google, GitHub. Counted from
    /// the request until its session is the app's, or it has failed
    /// (`requestSignIn`). A session restore waits for them (`isSignInOut`).
    var signInsOut = 0
    /// 1.61: a session restore is out (`restoreSession()`), however it started.
    var sessionRestoresInFlight = 0
    /// 1.61: the restore `restoreSessionIfIdle()` started. Kept so a test can
    /// wait for it.
    var idleSessionRestoreTask: Task<Void, Never>?
    /// 1.61: the launch's restore is scheduled but has not started yet (its
    /// task first installs the API client's handlers). `restoreSessionIfIdle`
    /// must not start a second one meanwhile.
    var launchRestorePending = false
    /// 1.61: whether this device's protected data (the Keychain items written
    /// `WhenUnlocked`) can be read and written now. Live on iOS; a seam for
    /// tests; always true elsewhere.
    var isProtectedDataAvailable: @MainActor () -> Bool = {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }
    /// 1.61: a refresh was skipped while protected data was unavailable; the
    /// unlock runs it.
    var refreshOwedAfterUnlock = false
    /// 1.67: the server's silent push is being answered (`answerWidgetPush`).
    /// No refresh announces an alert meanwhile (`mayAnnounceAlerts`).
    var answersWidgetPush = false
    /// 1.67: the refresh a push was still waiting for when its time was up, by
    /// its number (`DataRefreshManager.loadingOwner`): it announces none either.
    var refreshThatOutlivedPush: UInt64?
    /// 1.67: a push has waited for the session restore that is out. The refresh
    /// which that brings announces none, however late it comes.
    var pushWaitsForRestore = false
    /// 1.67: what the last refresh went on to read once its figures were on
    /// screen (`completeRefresh`).
    var readsAfterRefresh: [Task<Void, Never>] = []
    #if os(iOS)
    var protectedDataObservers: [NSObjectProtocol] = []
    #endif
    /// 1.61 (B3): when the sleeping retry is due (`deferredSessionRestoreClock`).
    var deferredSessionRestoreDueAt: TimeInterval?
    /// 1.61 (B3): a deferred restore is out now; triggers meanwhile are noted
    /// (`deferredSessionRestoreTriggeredInFlight`), not run.
    var deferredSessionRestoreInFlight = false
    var deferredSessionRestoreTriggeredInFlight = false
    /// 1.61 (B3): when the last deferred restore went out, for the spacing
    /// between two of them (`deferredSessionRestoreMinimumSpacing`).
    var deferredSessionRestoreLastStartedAt: TimeInterval?
    /// 1.61 (B3): the retry a trigger started. Never cancelled (it may be the
    /// one that signs in); kept so a test can wait for it.
    var deferredSessionRestoreRetryTask: Task<Void, Never>?
    /// 1.61 (B3): seconds the system has been awake. A seam for tests.
    var deferredSessionRestoreClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// 1.61 (B3): what watches for the network coming back while a restore is
    /// deferred, and how one is made. The maker is a seam for tests.
    var deferredSessionRestoreNetworkMonitor: NetworkReturnWatching?
    var makeNetworkReturnMonitor: () -> NetworkReturnWatching = { NWPathNetworkReturnMonitor() }
    #if os(macOS)
    /// 1.61 (B3): the app coming to the front while a restore is deferred.
    var deferredSessionRestoreActivationObserver: NSObjectProtocol?
    #endif
    let dataRefreshManager: DataRefreshManager
    private let providerConfigDefaults: UserDefaults
    /// Where the first-run wizard keeps how far it got: the app's defaults, a
    /// test's own suite (`AgentSetupStateStore`).
    var setupDefaults: UserDefaults { providerConfigDefaults }
    /// The app group the LoginItem helper reads (`HelperIPC.suiteName`): the
    /// provider configs and the local-scan answers are copied here. Nil where
    /// the runtime registers no helper (see `init(runtimeEnvironment:)`).
    private let helperDefaults: UserDefaults?
    /// Tells a running helper that what it reads in `helperDefaults` changed
    /// (`HelperInputs.postDidChange`). Set only by the production
    /// initializer: the notification is system-wide, and a test that injects
    /// `helperDefaults` must not reach a helper running on the same Mac.
    private let notifyHelper: (() -> Void)?
    private let providerSecretStore: any ProviderSecretStoring
    private let providerAccountDeletionOutbox:
        ProviderAccountDeletionOutbox

    private static let secretsMigratedKey = "cli_pulse_provider_secrets_migrated"
    /// v1.33 keychain-access-group migration flag. One-shot: re-homes
    /// pre-existing provider secrets into the shared app-group keychain so the
    /// LoginItem helper stops firing the recurring consent prompt.
    private static let keychainGroupMigratedKey = "cli_pulse_keychain_group_migrated"
    /// Main-actor logical ordering for status mutations. The revision travels
    /// with each unstructured sync Task so Task scheduling cannot reverse two
    /// rapid user toggles.
    private var providerAccountStatusMutationRevision: UInt64 = 0

    /// Production entry point. Keep all launch behavior in the designated
    /// initializer so production and composition-test wiring cannot diverge.
    public convenience init() {
        self.init(runtimeEnvironment: .current)
    }

    public convenience init(
        runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) {
        let registersHelper =
            runtimeEnvironment.capabilities.allowsHelperRegistration
        #if os(macOS)
        let notifyHelper: (() -> Void)? = registersHelper
            ? { HelperInputs.postDidChange() }
            : nil
        #else
        let notifyHelper: (() -> Void)? = nil
        #endif
        self.init(
            runtimeEnvironment: runtimeEnvironment,
            defaults: .standard,
            helperDefaults: registersHelper
                ? UserDefaults(suiteName: HelperIPC.suiteName)
                : nil,
            notifyHelper: notifyHelper
        )
    }

    internal init(
        runtimeEnvironment runtime: CLIPulseRuntimeEnvironment,
        defaults: UserDefaults,
        helperDefaults: UserDefaults? = nil,
        notifyHelper: (() -> Void)? = nil,
        providerSecretStore: any ProviderSecretStoring =
            KeychainProviderSecretStore(),
        api injectedAPI: APIClient? = nil,
        providerAccountDeletionOutbox injectedOutbox:
            ProviderAccountDeletionOutbox? = nil,
        dataRefreshManager injectedRefreshManager: DataRefreshManager? = nil,
        performLaunchSetup: Bool = true
    ) {
        if runtime.isQA {
            runtime.preconditionSafeLaunch()
            let seedOutcome = QAExperienceSeed.prepareForTesting(
                runtime: runtime,
                defaults: defaults
            )
            guard seedOutcome.isReady else {
                preconditionFailure(
                    "QA experience preparation failed: \(seedOutcome)"
                )
            }
        }

        self.runtimeEnvironment = runtime
        #if os(macOS)
        self.helperInstaller = HelperInstaller(runtimeEnvironment: runtime)
        self.lanAgent = LANLinkAgent(
            backend: LocalSessionControlClient(),
            cloudDeviceID: { HelperConfig.recordedDevice(runtimeEnvironment: runtime)?.id })
        #endif
        self._isDemoMode = AppStorage(
            wrappedValue: false,
            QAExperienceSeed.demoModeKey,
            store: defaults
        )
        self.subscriptionManager =
            runtime.capabilities.allowsStoreKitBootstrap
                ? SubscriptionManager.shared
                : SubscriptionManager(runtimeEnvironment: runtime)
        self.api =
            injectedAPI
            ?? APIClient(runtimeEnvironment: runtime)
        self.authManager = AuthManager(api: api, persistTokens: Self.persistAuthTokens)
        self.dataRefreshManager = injectedRefreshManager ?? DataRefreshManager(api: api)
        self.providerConfigDefaults = defaults
        self.helperDefaults = helperDefaults
        self.notifyHelper = notifyHelper
        self.providerSecretStore = providerSecretStore
        self.providerAccountDeletionOutbox =
            injectedOutbox ?? .shared
        // Answers given before 1.55 were never copied for the helper, and
        // until one is, the helper collects nothing
        // (`LocalCollectionPolicy.HelperCycle.awaitingAnswer`). Before the
        // launch-setup guard: it is one app-group write, and it is the state
        // the helper reads, not a launch effect.
        mirrorLocalScanConsentForHelper()
        guard performLaunchSetup else { return }

        subscriptionManager.apiClient = api
        loadProviderConfigs(defaults: defaults)
        #if os(macOS)
        // Only a Mac ever ran collectors, so only a Mac can owe the notice.
        if runtime.capabilities.allowsUnsandboxedMigration {
            showsRetiredProviderNotice =
                RetiredProviderNotice(defaults: defaults).isPending
        }
        if runtime.capabilities.allowsHelperRegistration {
            UserDefaults(suiteName: HelperIPC.suiteName)?.set(
                defaults.bool(
                    forKey: ProviderAccountFeatureFlags.writeDefaultsKey
                ),
                forKey: HelperIPC.providerAccountsWriteV2Key
            )
        }
        #endif
        if runtime.capabilities.allowsUnsandboxedMigration {
            loadSuppressedAlertIDs()
            applyAdaptiveRefreshDefaultIfFreshInstall()
        }
        // v1.40 PR-7: sync the display currency + refresh FX rates (cached 24h).
        CurrencyConverter.shared.setCurrency(displayCurrency)
        if runtime.capabilities.allowsCurrencyNetworkRefresh {
            Task { [weak self] in
                await CurrencyConverter.shared.refreshRatesIfStale()
                self?.republishWidgetData()
            }
        }

        // v1.10 P2-3 slice 2: the `subscriptionCancellable` forwarder that
        // re-emitted the manager's objectWillChange into AppState's has been
        // removed. Views now observe SubscriptionManager directly via
        // @ObservedObject.

        if RuntimeExperiencePolicy.shouldSynchronouslyResumeDemo(
            runtimeEnvironment: runtime,
            persistedIsDemoMode: isDemoMode
        ) {
            isLocalMode = true
            enterDemoMode()
        }

        if runtime.capabilities.allowsCloudSessionRestore {
            if let legacyToken = defaults.string(forKey: "cli_pulse_token"),
               !legacyToken.isEmpty
            {
                Self.persistAuthTokens(
                    access: legacyToken,
                    refresh: KeychainHelper.load(
                        key: AuthManager.refreshTokenKeychainKey
                    )
                )
            }
            defaults.removeObject(forKey: "cli_pulse_token")

            launchRestorePending = true
            Task {
                await api.setTokenRefreshHandler { newAccess, newRefresh in
                    Self.persistRotatedTokens(access: newAccess, refresh: newRefresh)
                }
                await api.setTokenRotationObserver { newAccess in
                    Self.announceRotatedAccessToken(newAccess)
                }
                #if os(iOS)
                observeProtectedData()
                // 1.61: no refresh while its new tokens could not be written,
                // asked live each time (a cached flag misses a lock or an
                // unlock that happened while the app was suspended); and the
                // app asks iOS for time to write them.
                await api.setRotationPersistenceCheck {
                    await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
                }
                await api.setRefreshBackgroundTime {
                    let time = await MainActor.run { BackgroundTime("Token refresh") }
                    return { Task { @MainActor in time.end() } }
                }
                #elseif os(macOS)
                // 1.64 (SEN-1): the same for a keychain dialog (`SessionTokenStore`).
                SessionTokenStore.shared.trySavingAsTheAppEnds()
                await api.setRotationPersistenceCheck { SessionTokenStore.shared.mayRotateNow() }
                #endif
                await restoreSession()
            }
        }

        #if os(macOS)
        // Phase 4 helper-bundling: kick the LaunchAgent registration
        // off on launch. SMAppService.register is idempotent and
        // doesn't show user UI for LaunchAgents (only LoginItems do),
        // so calling on every launch is safe. The status updates
        // back onto MainActor so the Settings → Helper panel sees
        // the new value without a manual refresh. iOS / watchOS /
        // Widgets have no helper to register; this whole block
        // compiles out on those platforms.
        if runtime.capabilities.allowsHelperRegistration {
            // After an update the background-sync LoginItem still runs the old
            // binary until it is restarted, and one from before 1.55 honours
            // no local-scan answer. The answers were copied above, so the
            // restarted helper finds them.
            Task {
                await HelperLoginItemRestart.runIfNeeded(
                    service: .live,
                    defaults: defaults,
                    currentBuild: HelperIPC.runningBuild
                )
            }
            Task { [weak self] in
                guard let self else { return }
                let status = await self.helperLifecycle.ensureRegistered()
                await MainActor.run {
                    self.helperAgentStatus = status
                }
                #if DEVID_BUILD
                // v1.46: `ensureRegistered()` above only proves launchd accepted
                // the plist. It returns `.registered` — and `SMAppService.status`
                // returns `.enabled` — for an agent that has never once executed;
                // that is how a helper stayed dead for eleven days and 22,138
                // failed spawns without any signal changing. Ask launchd what the
                // job is actually doing, and rebuild the registration when the
                // answer is bad. Also subsumes v1.43's version-change helper swap:
                // an in-place update leaves the record pinned to the old build,
                // which reads as `.staleRegistration`. See `HelperAgentHealth`.
                // Deliberately optional, not `?? "?"`: a placeholder would
                // never equal launchd's `parent bundle version`, so every
                // launch would read as stale and re-register forever. nil
                // skips the staleness comparison and leaves the spawn-failure
                // check — the part that matters — intact.
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
                let outcome = await self.helperLifecycle.reconcileBundledAgent(
                    currentBundleVersion: build
                )
                await MainActor.run {
                    self.helperAgentReconcileOutcome = outcome
                    if case .repairFailed = outcome {
                        self.helperAgentStatus = .registrationFailed(
                            "The background helper is registered but will not start."
                        )
                    }
                }
                if case .repaired = outcome {
                    // The repair restarted the helper, which takes ~1–2s to rebind
                    // its socket. Reconcile the installer UI against the respawned
                    // helper so a refresh that ran against the old one can't leave
                    // a stale update nag on screen (codex round-2 P2, v1.43).
                    await self.helperInstaller.refreshAfterHelperRespawn()
                }
                #endif
            }
        }

        // v1.19 G1: write a TCC permission snapshot to app-group
        // UserDefaults from BOTH MAS and DEVID builds (the same call
        // path). DEVID builds additionally compare against the
        // previous snapshot and surface a banner if permissions look
        // reverted. Read-only — does not request authorization (that
        // remains owned by DataRefreshManager).
        if runtime.capabilities.allowsPermissionSnapshot {
            Task { [weak self] in
                guard let self else { return }
                await self.permissionMigrationChecker.runOnLaunch()
            }
        }

        // NOTE: the app-version report (migrate_v0.70) is NOT kicked off here.
        // It needs an authenticated `userId` for the cross-account guard, and
        // that is only set once session restore completes — a launch-block Task
        // races it and would silently never report. It is invoked from
        // `completeAuthenticatedSignIn` instead (the single documented home for
        // post-auth ordering), which covers sign-in and restore alike.

        #if DEVID_BUILD
        // v1.41: start the remote machine-control executor. It stays idle (no UDS
        // traffic) until the `remoteMachineControlEnabled` opt-in AND the fan
        // daemon are both ready, so starting unconditionally on launch is safe.
        if runtime.capabilities.allowsLiveCollection {
            Task { [weak self] in
                guard let self else { return }
                await self.remoteMachineExecutor.start()
            }
        }
        #endif
        #endif
        #if os(macOS)
        // Remote-control M0: a persisted opt-in IS the user asking. Start the
        // agent at launch when the toggle is already on, so remote control
        // survives a relaunch without a trip to Settings. Off by default, and
        // `start()` self-gates on the App Store build.
        // M3 dark-ship: the user's toggle only matters when the build
        // offers the feature at all.
        // v1.55: a phone's hello makes the helper read Claude Code's settings
        // and credentials files (`claude_remote_control`); it may only after
        // the same answer that lets CLI Pulse read this Mac at all.
        lanAgent.localScanAllowed = { [weak self] in
            guard let self else { return false }
            return LocalCollectionPolicy.allowsCollection(
                isAuthenticated: self.isAuthenticated,
                consent: self.localScanConsent
            )
        }
        if RemoteControlFeature.isAvailable(), lanAgent.isEnabled { lanAgent.start() }
        #endif
    }

    /// Narrow composition-test seam. Production continues through the public
    /// initializer above; tests can inject an isolated API/outbox and skip
    /// launch-time Keychain, UserDefaults, helper, and restoration effects.
    convenience init(
        api: APIClient,
        providerAccountDeletionOutbox:
            ProviderAccountDeletionOutbox,
        performLaunchSetup: Bool
    ) {
        self.init(
            runtimeEnvironment:
                CLIPulseRuntimeEnvironment.resolveForTesting(
                    infoDictionary: [:],
                    environment: [:]
                ),
            defaults: .standard,
            api: api,
            providerAccountDeletionOutbox:
                providerAccountDeletionOutbox,
            performLaunchSetup: performLaunchSetup
        )
    }

    #if os(macOS)
    /// Report this app's version to `devices.app_version` (migrate_v0.70) when
    /// it isn't already what the backend has for this device.
    ///
    /// Why this exists: `devices.helper_version` cannot answer "what version is
    /// this device running" — it is a hardcoded placeholder for every
    /// app-paired device AND doubles as the remote-command capability gate, so
    /// it cannot be made truthful without falsely advertising remote-command
    /// support on App Store builds. See `HelperAPIClient.appPairedHelperVersion`.
    ///
    /// Uses `loadIfMatches` rather than `load`: a config left behind by a
    /// different account must never have its device row written by this user.
    /// The last-reported key is persisted, so this is one RPC per upgrade
    /// rather than one per launch. Entirely best-effort — a failure here must
    /// never affect app startup.
    /// Internal (not `private`): invoked from `completeAuthenticatedSignIn` in
    /// AuthManager.swift, a different file in this module.
    /// v1.44 W3: upload the per-provider outcome map for a paired device.
    ///
    /// This is what makes `devices.collector_status` non-dead. The v0.71
    /// column has been written by nothing: only `HelperDaemon` reported it,
    /// and 63 of 70 Macs report `helper_version = "1.0.0"` — the constant the
    /// *app* passes when it registers the device — meaning they never had a
    /// daemon to do the reporting. Those are exactly the devices whose silence
    /// we were trying to explain.
    ///
    /// Uses the same `HelperConfig` secret the app already authenticates
    /// `reportAppVersion` with, so this needs no new credential path and no
    /// schema change; `helper_report_app_version` has accepted
    /// `p_collector_status` since v0.71 and coalesces each field independently.
    ///
    /// Anonymous local-mode users are NOT covered — with no pairing there is
    /// no device row and no secret. That gap is real and deliberate: closing
    /// it needs an installation-UUID RPC and a privacy story, both of which
    /// are Owner decisions. The local UI does not depend on this upload.
    /// v1.44 W5: register the login item the first time we actually show the
    /// user numbers, and tell them we did.
    ///
    /// What counts as first value is `FirstValueLaunchAtLogin`'s: a collector
    /// that produced data, or (1.65) usage from the logs on screen. See there
    /// for why this waits for value instead of firing at launch, and why the
    /// user's own toggle always wins.
    func enableLaunchAtLoginAtFirstValueIfNeeded(producedValue: Bool) {
        guard runtimeEnvironment.capabilities.allowsHelperRegistration else {
            return
        }
        let defaults = UserDefaults.standard
        let status = SMAppService.mainApp.status
        let decision = FirstValueLaunchAtLogin.decide(
            producedValue: producedValue,
            loginItem: FirstValueLaunchAtLogin.loginItemState(
                isEnabled: status == .enabled,
                // `.requiresApproval` = registered, then switched off by the
                // user in System Settings. Reading only `== .enabled` collapses
                // that into "never registered" and re-enables it behind their
                // back — see `decide`.
                requiresApproval: status == .requiresApproval
            ),
            alreadyAutoEnabled: defaults.bool(forKey: FirstValueLaunchAtLogin.didAutoEnableKey),
            userTouchedToggle: defaults.bool(forKey: FirstValueLaunchAtLogin.userTouchedToggleKey)
        )
        if decision == .skipAndRememberUserChoice {
            // Persist it so we stop asking the system every pass, and so the
            // answer survives them later re-enabling it by hand.
            defaults.set(true, forKey: FirstValueLaunchAtLogin.userTouchedToggleKey)
            return
        }
        guard decision == .enableAndNotify else { return }
        do {
            try SMAppService.mainApp.register()
            // Record BEFORE showing the notice, and only on success: a failed
            // registration must be retried on a later pass rather than
            // announcing something that did not happen.
            defaults.set(true, forKey: FirstValueLaunchAtLogin.didAutoEnableKey)
            showLaunchAtLoginNotice = true
        } catch {
            // No notice, no marker — try again next time. Registration can fail
            // legitimately (a user-level login-item restriction), and claiming
            // success there would be a lie the user can see through in
            // System Settings.
        }
    }

    /// The undo half of the W5 notice. Also records that the user has made an
    /// explicit choice, so the automatic path never fires again.
    public func undoLaunchAtLogin() {
        guard runtimeEnvironment.capabilities.allowsHelperRegistration else {
            showLaunchAtLoginNotice = false
            return
        }
        try? SMAppService.mainApp.unregister()
        UserDefaults.standard.set(true, forKey: FirstValueLaunchAtLogin.userTouchedToggleKey)
        showLaunchAtLoginNotice = false
    }

    /// 1.64 (SEN-1): this Mac's pairing with its secret, for a report the app
    /// makes on its own, or nil for "not now": not paired with this account, or
    /// the secret cannot be read without a dialog, or while one is up. The next
    /// refresh, or launch, tries again, quietly too: so when the secret's access
    /// list does not name this build (another build of CLI Pulse, or the
    /// LoginItem helper, wrote it), these reports stay off. Nothing in the app
    /// asks for this item any more (SEN-1b). Read off the main thread: every
    /// refresh ends here, and on the main thread one that waited for a dialog
    /// would stop the app until somebody answered it.
    private func helperConfigForReport() async -> HelperConfig? {
        let reportingUserId = userId
        guard !reportingUserId.isEmpty else { return nil }
        let runtime = runtimeEnvironment
        let config = await Task.detached(priority: .utility) {
            HelperConfig.loadIfMatchesQuietly(authenticatedUserId: reportingUserId, runtimeEnvironment: runtime)
        }.value
        return userId == reportingUserId ? config : nil
    }

    /// 1.65: keeps what a log scan found where the two status reports look:
    /// here for this app's, and in the app group for the helper, which scans
    /// no logs. Nothing after "Not now" or in Demo, also when a refresh that
    /// began before that answer says so. It never decides whether a folder is
    /// asked for (`setScannerFolderAccessNeeded` does).
    func noteScanVerdict(_ verdict: LocalScanVerdict?) {
        let verdict = !isDemoMode && mayScanThisMac ? verdict : nil
        scanVerdict = verdict
        if let verdict, let helperDefaults = helperDefaultsForThisRuntime {
            HelperIPC.recordScanVerdict(verdict, to: helperDefaults)
        }
    }

    func reportCollectorStatusIfNeeded(
        _ outcomes: [ProviderKind: CollectorOutcome],
        scan: LocalScanVerdict?
    ) async {
        guard let config = await helperConfigForReport() else { return }

        // Single-flight. The caller fires this detached from the refresh path,
        // and the RPC can outlive the refresh that started it — so a slow pass
        // A and a later pass B can be in flight together. Both would read the
        // same pre-A cache (defeating the throttle), and if A lands last it
        // overwrites B's newer reading in BOTH the backend and the cache. That
        // leaves the fleet showing `ok` for a provider that has since been
        // disabled or has broken, until some later pass happens to repair it —
        // or forever, if the app is closed first.
        //
        // The check-and-set below has no `await` between them and AppState is
        // @MainActor, so no second pass can interleave: dropping the overlap is
        // safe because the next refresh re-evaluates from current state anyway.
        guard !isReportingCollectorStatus else { return }

        let map = CollectorStatusReport.map(outcomes: outcomes, scan: scan, writer: .app)
        let defaults = UserDefaults.standard
        // Device-scoped, mirroring `appVersionReportKey`. Global keys would let
        // account A's cached map suppress the FIRST report from newly-paired
        // device B when their maps happen to match, leaving B's row null for up
        // to an hour — which is indistinguishable from the silence this whole
        // feature exists to explain.
        let mapKey = Self.collectorStatusKey(deviceId: config.deviceId)
        let atKey = Self.collectorStatusAtKey(deviceId: config.deviceId)
        let last = defaults.dictionary(forKey: mapKey) as? [String: String]
        let lastAt = defaults.object(forKey: atKey) as? Date
        guard CollectorRunner.shouldReportTelemetry(
            current: map, lastReported: last, lastReportedAt: lastAt, now: Date()
        ) else { return }

        isReportingCollectorStatus = true
        defer { isReportingCollectorStatus = false }
        do {
            try await HelperAPIClient().reportCollectorStatus(config: config, status: map)
            defaults.set(map, forKey: mapKey)
            defaults.set(Date(), forKey: atKey)
        } catch {
            // Retried on the next pass — never surfaced to the user.
        }
    }

    /// `nonisolated`: pure string building, and tests reach it without a
    /// main-actor hop.
    public nonisolated static func collectorStatusKey(deviceId: String) -> String {
        "cli_pulse_last_collector_status_\(deviceId)"
    }

    /// `nonisolated`: pure string building, and tests reach it without a
    /// main-actor hop.
    public nonisolated static func collectorStatusAtKey(deviceId: String) -> String {
        "cli_pulse_last_collector_status_at_\(deviceId)"
    }

    func reportAppVersionIfNeeded() async {
        guard let config = await helperConfigForReport() else { return }
        let appVersion = HelperAPIClient.currentAppVersionString
        let defaults = UserDefaults.standard
        let lastKey = defaults.string(forKey: Self.lastReportedAppVersionKeyDefaultsKey)
        guard HelperAPIClient.shouldReportAppVersion(
            lastReportedKey: lastKey, deviceId: config.deviceId, appVersion: appVersion
        ) else { return }
        do {
            try await HelperAPIClient().reportAppVersion(config: config, appVersion: appVersion)
            defaults.set(
                HelperAPIClient.appVersionReportKey(deviceId: config.deviceId, appVersion: appVersion),
                forKey: Self.lastReportedAppVersionKeyDefaultsKey
            )
        } catch {
            // Retried on the next launch — never surfaced to the user.
        }
    }

    /// UserDefaults key holding the last successfully-reported
    /// `deviceId|appVersion` pair (see `reportAppVersionIfNeeded`).
    static let lastReportedAppVersionKeyDefaultsKey = "cli_pulse_last_reported_app_version_key"
    #endif

    // MARK: - Menu Bar

    /// What the menu bar item shows, resolved once so the view can render the
    /// same readout as icon, text and VoiceOver label (see `MenuBarReadout`).
    public var menuBarReadout: MenuBarReadout {
        MenuBarReadout.resolve(
            isSignedIn: isAuthenticated && isPaired,
            unresolvedAlertCount: alerts.filter { !$0.is_resolved }.count,
            mode: menuBarDisplayMode,
            mostUsedProvider: mostUsedProvider)
    }

    public var menuBarLabel: String {
        menuBarReadout.visibleText
    }

    /// The provider the menu bar is about: the one used most, not the one
    /// closest to its limit (`mostUsed(among:thirtyDayCosts:needsQuota:)`).
    /// Percent and Pace show a share of a limit, so there it is the most used
    /// one that has a reading; Most Used shows a name and needs none.
    public var mostUsedProvider: ProviderUsage? {
        let enabled = enabledProviderNames
        return Self.mostUsed(
            among: providers.filter { enabled.contains($0.provider) },
            thirtyDayCosts: costSummary.thirtyDayByProvider,
            needsQuota: menuBarDisplayMode == .percent || menuBarDisplayMode == .pace)
    }

    /// The highest estimated cost of the last 30 days, among the providers
    /// used in the last 7: a tool the user has left goes after a week. With
    /// equal costs or none, the highest share used, as before 1.67; then the
    /// 30-day cost of one not used this week; then the first row.
    nonisolated static func mostUsed(
        among rows: [ProviderUsage],
        thirtyDayCosts: [(provider: String, cost: Double)],
        needsQuota: Bool
    ) -> ProviderUsage? {
        let costs = Dictionary(thirtyDayCosts.map { ($0.provider, $0.cost) }, uniquingKeysWith: max)
        func rank(_ row: ProviderUsage) -> (Double, Double, Double) {
            let cost = costs[row.provider] ?? 0
            return (row.estimated_cost_week > 0 ? cost : 0, row.usagePercent, cost)
        }
        return rows
            .filter { !needsQuota || $0.hasQuotaReading }
            .max { rank($0) < rank($1) }
    }

    public var enabledProviderNames: Set<String> {
        Set(providerConfigs.filter(\.isEnabled).map(\.kind.rawValue))
    }

    // MARK: - Provider Config Management

    public func toggleProvider(_ kind: ProviderKind) {
        guard let idx = providerConfigs.firstIndex(where: { $0.kind == kind }) else { return }
        setProviderAccountEnabled(
            providerConfigs[idx].accountID,
            isEnabled: !providerConfigs[idx].isEnabled
        )
    }

    /// Explicitly set a provider's enabled flag. v1.9.3: the Toggle binding
    /// should prefer this over `toggleProvider` so the user's intended value
    /// (not a blind flip) is applied even under rapid-tap / SwiftUI reconciliation.
    public func setProviderEnabled(_ kind: ProviderKind, isEnabled: Bool) {
        guard let idx = providerConfigs.firstIndex(where: { $0.kind == kind }) else { return }
        setProviderAccountEnabled(
            providerConfigs[idx].accountID,
            isEnabled: isEnabled
        )
    }

    /// Enable or disable one stable provider account. Subscription limits are
    /// provider-kind limits: enabling a second account for an already-enabled
    /// provider does not consume another provider slot.
    public func setProviderAccountEnabled(
        _ accountID: UUID,
        isEnabled: Bool
    ) {
        guard let config = providerConfigs.first(where: {
            $0.accountID == accountID
        }) else {
            return
        }
        if config.isEnabled == isEnabled { return }
        if isEnabled {
            let maxProviders = subscriptionManager.maxProviders
            let kindAlreadyEnabled = providerConfigs.contains {
                $0.kind == config.kind
                    && $0.isEnabled
                    && $0.accountID != accountID
            }
            if maxProviders >= 0 && !kindAlreadyEnabled {
                let currentEnabled = Set(
                    providerConfigs.filter(\.isEnabled).map(\.kind)
                ).count
                if currentEnabled >= maxProviders {
                    // Same "CLI Pulse" disambiguation as the periodic
                    // tier-limit banner — see DataRefreshManager
                    // .tierLimitWarning. Use the localized display
                    // name ("Free", "Pro", "Team") rather than the
                    // lowercase enum rawValue ("free"/"pro"/"team").
                    let tierLabel = subscriptionManager.tierName(
                        for: subscriptionManager.currentTier
                    )
                    tierLimitWarning = L10n.menuBar.providerLimitReached(
                        tierLabel,
                        maxProviders
                    )
                    return
                }
            }
        }
        guard providerState.setProviderAccountEnabled(
            accountID,
            isEnabled: isEnabled
        ) else {
            return
        }
        saveProviderConfigMetadata()
        // v1.9.3: rebuild provider details synchronously so the SwiftUI
        // Toggle bound to `detail.config.isEnabled` flips in the same frame
        // instead of waiting for the next data refresh cycle.
        buildProviderDetails()
        let mutationRevision =
            nextProviderAccountStatusMutationRevision()
        syncProviderAccountStatus(
            accountID,
            isEnabled: isEnabled,
            mutationRevision: mutationRevision
        )
    }

    @discardableResult
    public func addProviderAccount(
        kind: ProviderKind,
        accountID: UUID = UUID()
    ) -> UUID {
        let createdID = providerState.addProviderAccount(
            kind: kind,
            accountID: accountID,
            syncOwnerUserID:
                isAuthenticated ? userId : nil
        )
        buildProviderDetails()
        return createdID
    }

    /// Persist a disabled account UUID before any editor writes account-scoped
    /// credentials. If the process stops between the Keychain write and the
    /// final Save, the next launch can still locate and clean up that account;
    /// the helper also sees it as disabled and cannot collect from it.
    @discardableResult
    public func persistProviderAccountCredentialRecoveryAnchor(
        _ accountID: UUID,
        using metadataStore: ProviderConfigMetadataStore? = nil
    ) -> Bool {
        guard let config = providerConfigs.first(where: {
            $0.accountID == accountID
        }) else {
            return false
        }
        guard providerState.isProviderAccountDraft(accountID) else {
            // Existing accounts already have a durable metadata anchor.
            return true
        }
        guard !config.isEnabled else {
            // New drafts are deliberately disabled until the editor's final
            // Save. Never persist an incomplete account as collectable.
            return false
        }
        let allowsHelperMirror =
            runtimeEnvironment.capabilities.allowsHelperRegistration
        let resolvedStore = metadataStore ?? ProviderConfigMetadataStore(
            defaults: providerConfigDefaults,
            helperDefaults: allowsHelperMirror
                ? helperDefaults
                : nil
        )
        return resolvedStore.save(providerConfigs)
    }

    @discardableResult
    public func commitProviderAccountDraft(
        _ accountID: UUID
    ) -> Bool {
        guard providerConfigs.contains(where: {
            $0.accountID == accountID
        }) else {
            return false
        }
        // Persist final metadata while the in-memory draft marker still
        // exists. A failed write leaves the editor transaction retryable.
        guard saveProviderConfigMetadata() else {
            return false
        }
        _ = providerState.commitProviderAccountDraft(accountID)
        buildProviderDetails()
        return true
    }

    public func cancelProviderAccountDraft(
        _ accountID: UUID
    ) {
        guard let config = providerConfigs.first(where: {
            $0.accountID == accountID
        }) else {
            return
        }
        guard providerState.isProviderAccountDraft(accountID) else {
            return
        }
        guard deleteLocalProviderAccountSecrets(config) else {
            return
        }
        guard providerState.cancelProviderAccountDraft(
            accountID
        ) else {
            return
        }
        saveProviderConfigMetadata()
        buildProviderDetails()
    }

    #if os(macOS)
    /// Serial, so that a test can wait for what is on it.
    nonisolated static let claudeCopyCleanup = DispatchQueue(label: "cli-pulse.claude-copy-cleanup", qos: .utility)
    #endif

    /// Delete exactly one local CLIPulse account configuration and its
    /// account-scoped Keychain entries. This does not cancel or modify the
    /// external provider subscription.
    @discardableResult
    public func removeProviderAccount(
        _ accountID: UUID
    ) -> Bool {
        guard let config = providerConfigs.first(where: {
            $0.accountID == accountID
        }) else {
            return false
        }
        let deletionOwnerID =
            ProviderAccountSyncOwnership.ownerForDeletion(
                config
            )
        if let deletionOwnerID {
            // The durable intent is the crash-recovery authority. Do not
            // remove metadata or Keychain state unless read-after-write
            // verification confirms that a relaunch can finish the deletion.
            guard providerAccountDeletionOutbox.enqueue(
                userID: deletionOwnerID,
                accountID: accountID,
                provider: config.kind
            ) else {
                return false
            }
        }

        guard deleteLocalProviderAccountSecrets(config) else {
            return false
        }
        guard providerState.removeProviderAccount(accountID) != nil else {
            return false
        }
        saveProviderConfigMetadata()
        buildProviderDetails()
        #if os(macOS)
        // 1.64 (SEN-1): the copy of this Mac's Claude Code login is not one
        // account's: it goes with the last account that may use it. Off the main
        // thread, and not on the cooperative pool: the delete may ask, and waits
        // for any keychain dialog that is up. The accounts are looked at right
        // before it: one added since the removal goes on with the copy.
        if config.kind == .claude,
           runtimeEnvironment.capabilities.allowsLiveCollection {
            Self.claudeCopyCleanup.async { [weak self] in
                let isUnused = DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        self?.providerConfigs.contains {
                            $0.kind == .claude && $0.sharedCredentialFallbackDisabled != true
                        } == false
                    }
                }
                if isUnused { ClaudeCredentials.clearCachedKeychainCredentials() }
            }
        }
        #endif
        if let deletionOwnerID {
            Task { [weak self] in
                await self?.flushPendingProviderAccountDeletions(
                    for: deletionOwnerID
                )
            }
        }
        return true
    }

    /// Metadata remains the retry anchor until every account-scoped Keychain
    /// item is confirmed absent. A denied or failed SecItemDelete must never
    /// turn into an orphaned credential with no local account to clean it up.
    private func deleteLocalProviderAccountSecrets(
        _ config: ProviderConfig
    ) -> Bool {
        guard config.deleteSecrets(using: providerSecretStore) else {
            return false
        }
        #if os(macOS)
        if config.kind == .gemini,
           runtimeEnvironment.capabilities.allowsLiveCollection {
            guard GeminiOAuthManager.shared.clearTokens(
                accountID: config.accountID,
                runtimeEnvironment: runtimeEnvironment
            ) else {
                return false
            }
        }
        #endif
        if runtimeEnvironment.capabilities.allowsHelperRegistration {
            ProviderSharedCredentialOwner.release(
                kind: config.kind,
                accountID: config.accountID
            )
        }
        return true
    }

    private func syncProviderAccountStatus(
        _ accountID: UUID,
        isEnabled: Bool,
        mutationRevision: UInt64
    ) {
        guard isAuthenticated, !userId.isEmpty else { return }
        let expectedUserID = userId
        let ownedAccountIDs =
            ProviderAccountSyncOwnership.accountIDs(
                in: providerConfigs,
                ownedBy: expectedUserID
            )
        guard ownedAccountIDs.contains(accountID) else {
            return
        }
        guard let provider = providerConfigs.first(where: {
            $0.accountID == accountID
        })?.kind else {
            return
        }
        Task { [weak self] in
            guard
                let self,
                self.isAuthenticated,
                self.userId == expectedUserID
            else {
                return
            }
            let lease = await self.api.authorizationLease(
                expectedUserID: expectedUserID
            )
            guard
                self.isAuthenticated,
                self.userId == expectedUserID,
                let lease
            else {
                return
            }
            _ = await self.api.syncProviderAccountStatuses(
                [
                    ProviderAccountStatusUpdate(
                        accountID: accountID,
                        provider: provider,
                        isEnabled: isEnabled
                    ),
                ],
                mutationRevision: mutationRevision,
                authorizationLease: lease
            )
        }
    }

    private func nextProviderAccountStatusMutationRevision()
        -> UInt64
    {
        providerAccountStatusMutationRevision &+= 1
        return providerAccountStatusMutationRevision
    }

    /// Retry durable deletes for only the currently authenticated owner.
    /// Keeping the owner check outside and the API lease inside the loop
    /// prevents queued user-A mutations from crossing an account switch.
    func flushPendingProviderAccountDeletions(
        for expectedUserID: String
    ) async {
        guard
            isAuthenticated,
            userId == expectedUserID
        else {
            return
        }
        let lease = await api.authorizationLease(
            expectedUserID: expectedUserID
        )
        guard
            isAuthenticated,
            userId == expectedUserID,
            let lease
        else {
            return
        }
        let pending = providerAccountDeletionOutbox
            .pendingIntents(for: expectedUserID)
            .filter { $0.provider != nil }
            .prefix(10)
        for intent in pending {
            guard
                isAuthenticated,
                userId == expectedUserID
            else {
                return
            }
            guard let provider = intent.provider else {
                // Provider-less v1 development intents are retained until
                // local metadata recovery can safely enrich them.
                continue
            }
            let deleted = await api.deleteProviderAccount(
                intent.accountID,
                provider: provider,
                authorizationLease: lease
            )
            guard deleted else {
                // A missing RPC, disabled feature flag, or transient network
                // failure should leave every remaining tombstone for a later
                // refresh instead of hammering the endpoint.
                return
            }
            providerAccountDeletionOutbox.markCompleted(
                userID: expectedUserID,
                accountID: intent.accountID
            )
        }
    }

    /// Periodic reconciliation makes a failed immediate toggle eventually
    /// consistent. The server updates existing account rows only, so legacy
    /// default configs cannot create phantom cloud accounts.
    func syncCurrentProviderAccountStatuses() async {
        guard
            isAuthenticated,
            !userId.isEmpty
        else {
            return
        }
        let mutationRevision =
            nextProviderAccountStatusMutationRevision()
        let expectedUserID = userId
        let lease = await api.authorizationLease(
            expectedUserID: expectedUserID
        )
        guard
            isAuthenticated,
            userId == expectedUserID,
            let lease
        else {
            return
        }
        let ownedAccountIDs =
            ProviderAccountSyncOwnership.accountIDs(
                in: providerConfigs,
                ownedBy: expectedUserID
            )
        let updates: [ProviderAccountStatusUpdate] =
            providerConfigs.compactMap { config
                -> ProviderAccountStatusUpdate? in
            guard ownedAccountIDs.contains(
                config.accountID
            ) else {
                return nil
            }
            return ProviderAccountStatusUpdate(
                accountID: config.accountID,
                provider: config.kind,
                isEnabled: config.isEnabled
            )
        }
        guard
            isAuthenticated,
            userId == expectedUserID
        else {
            return
        }
        _ = await api.syncProviderAccountStatuses(
            updates,
            mutationRevision: mutationRevision,
            authorizationLease: lease
        )
    }

    /// Auto-disables extra providers when a free-tier user has more enabled
    /// than their plan allows. Must be invoked AFTER
    /// `subscriptionManager.updateCurrentEntitlements()` has resolved — tier
    /// starts `.free` and updates asynchronously, so running in `init()`
    /// would wrongly prune paid users on cold launch (Codex review 2026-04-23).
    ///
    /// Ranking (highest-priority first):
    ///   1. Enabled configs with usage data today or this week, or with a
    ///      limit in use (`ProviderUsage.limitUsed`).
    ///   2. Enabled configs with credentials set (API key / cookie).
    ///   3. First three by `ProviderKind.allCases` order (claude/codex/gemini).
    ///
    /// Idempotency: gated by `enabledCount > maxProviders`. No persisted
    /// one-shot flag — this way the migration cleanly handles subscription
    /// downgrades (Paid → Free) that push the user over limit again, and
    /// upgrades (Free → Paid) clear the lock-state badges automatically
    /// (Gemini 3.1 Pro review 2026-04-23).
    public func migrateProviderLimitsIfNeeded() {
        let disabledByTierKey = "cli_pulse_providers_disabled_by_tier"
        let maxProviders = subscriptionManager.maxProviders
        guard maxProviders >= 0 else {
            // Paid / unlimited — clear any lingering "Limited by free plan"
            // badges from a prior free-tier session so the UI reflects the
            // upgrade immediately.
            UserDefaults.standard.removeObject(forKey: disabledByTierKey)
            providerLimitMigrationCount = 0
            return
        }

        // iter9 hotfix (2026-04-29): previously the gate compared raw
        // enabled-toggle count (`providerConfigs.filter(\.isEnabled).count`)
        // against `maxProviders`. For a fresh user, `ProviderConfig.defaults()`
        // sets `isEnabled: true` for every one of the 26 ProviderKind cases,
        // so 26 > 3 always tripped the migration on free plan even when the
        // user only had 2 actually-used providers (Ollama + Claude). The
        // banner then said "Disabled 23 — edit in Settings → Providers",
        // which made it look like we silently nuked the user's setup when
        // really we just pruned defaults they'd never touched.
        //
        // The fix: gate the migration on `activeProviderCount` — the same
        // canonical "really being used" count already used by the plan-limit
        // warning (see `DataRefreshManager.activeProviderCount`). A user is
        // "active" on a provider if either the server has non-zero usage for
        // them OR they've configured credentials for that kind. Toggles
        // alone do not count.
        //
        // Behavior after the fix:
        //   - Fresh free user (0–3 active providers, 26 default toggles):
        //     no migration, no banner. Toggles remain enabled as defaults
        //     until the user activates a 4th provider.
        //   - Free user actively using 6 providers: migration runs, prunes
        //     toggles to top 3 by usage/credentials, banner shows "Disabled
        //     N actively-used providers" — accurate and actionable.
        //   - Paid user downgraded to free: same behavior — banner only if
        //     they're actively over the new limit.
        let activeCount = Self.activeKindsForMigrationBanner(
            providers: providers,
            providerConfigs: providerConfigs
        ).count
        guard activeCount > maxProviders else {
            // At or under limit by the canonical measure — nothing to
            // migrate, no banner. Clear any stale "Limited by free plan"
            // badges since the situation no longer applies.
            UserDefaults.standard.removeObject(forKey: disabledByTierKey)
            providerLimitMigrationCount = 0
            return
        }

        // Active providers exceed the plan limit. Proceed with the prune
        // body using the (still raw) enabled-toggle list as input — the
        // ranking heuristic below already prefers active providers, so
        // when we keep the top `maxProviders` we keep the actively-used
        // ones first.
        let enabledConfigs = providerConfigs.filter(\.isEnabled)

        // Rank distinct provider kinds. Multiple accounts for one provider
        // consume one plan slot and must rise/fall together during migration.
        let usageByKind: [String: ProviderUsage] = Dictionary(
            uniqueKeysWithValues: providers.map { ($0.provider, $0) }
        )
        let fallbackOrder: [ProviderKind] = Array(ProviderKind.allCases.prefix(maxProviders))

        func rank(_ kind: ProviderKind) -> Int {
            if let u = usageByKind[kind.rawValue],
               u.today_usage > 0 || u.week_usage > 0 || u.limitUsed > 0 {
                return 0  // tier 1 — recent usage
            }
            if enabledConfigs.contains(where: { $0.kind == kind && $0.hasCredentials }) {
                return 1  // tier 2 — configured credentials
            }
            if fallbackOrder.contains(kind) {
                return 2  // tier 3 — default-trio fallback
            }
            return 3  // no signal
        }

        func used(_ kind: ProviderKind) -> (limit: Int, tokens: Int) {
            guard let row = usageByKind[kind.rawValue] else { return (0, 0) }
            return (QuotaPercent.usedAndLeft(usedFraction: row.limitUsed).used, row.today_usage + row.week_usage)
        }

        // Sort enabled provider kinds by rank asc, then by usage
        // desc, then by `ProviderKind.allCases` index asc for a deterministic
        // tiebreak. Usage is the used share of a limit, in whole percents, as
        // Claude, Codex and Gemini report theirs; the tokens decide only
        // between tools whose limits say the same, or that have none in use.
        // The two are not one scale: 90,000 tokens are not more than 12 %.
        let kindIndex: [ProviderKind: Int] = Dictionary(
            uniqueKeysWithValues: ProviderKind.allCases.enumerated().map { ($0.element, $0.offset) }
        )
        let rankedKinds = Set(enabledConfigs.map(\.kind)).sorted { a, b in
            let ra = rank(a); let rb = rank(b)
            if ra != rb { return ra < rb }
            let ua = used(a); let ub = used(b)
            if ua != ub { return ua > ub }
            return (kindIndex[a] ?? .max) < (kindIndex[b] ?? .max)
        }

        let keptKinds = Set(rankedKinds.prefix(maxProviders))
        var disabledByMigration = Set<ProviderKind>()
        // iter9 hotfix: also track which of the disabled kinds were
        // *actually* in active use (had usage or credentials) so we can
        // report only the user-visible impact in the banner. Disabling 20
        // default-but-untouched toggles alongside the 3 actively-used ones
        // is implementation detail; the user's mental model says "you
        // disabled 3 things I was using", not "you disabled 23 toggles".
        var disabledActiveByMigration = Set<ProviderKind>()
        let activeKinds = Self.activeKindsForMigrationBanner(
            providers: providers,
            providerConfigs: providerConfigs
        )
        for i in providerConfigs.indices where providerConfigs[i].isEnabled {
            if !keptKinds.contains(providerConfigs[i].kind) {
                let kind = providerConfigs[i].kind
                providerConfigs[i].isEnabled = false
                disabledByMigration.insert(kind)
                if activeKinds.contains(kind) {
                    disabledActiveByMigration.insert(kind)
                }
            }
        }

        // Record which kinds were disabled by migration (vs. user choice) so
        // Settings can show a distinct "Limited by free plan" state later.
        // Merge with any existing set so a second downgrade doesn't lose
        // providers that were disabled by an earlier migration run.
        // Note: store ALL disabled kinds (including default toggles) here
        // so the Settings UI keeps the per-row badge distinction. Only the
        // BANNER count is filtered to the active subset.
        let existingRaw = UserDefaults.standard.stringArray(forKey: disabledByTierKey) ?? []
        let mergedRaw = Set(existingRaw).union(disabledByMigration.map(\.rawValue))
        UserDefaults.standard.set(Array(mergedRaw), forKey: disabledByTierKey)

        saveProviderConfigMetadata()
        buildProviderDetails()

        // iter9 hotfix: banner reflects the actively-used provider count
        // disabled, not the raw toggle count. If only default toggles were
        // pruned (no active provider lost), the banner stays at 0 — silent
        // tidy-up rather than a scary alert.
        providerLimitMigrationCount = disabledActiveByMigration.count
    }

    /// Set of provider kinds that count as "active" for the migration
    /// banner — usage in the current period, a limit in use, OR an enabled
    /// config with credentials. Both branches additionally require the
    /// corresponding `ProviderConfig` to be `isEnabled = true`.
    ///
    /// Why the `isEnabled` requirement on the usage branch (asymmetric
    /// vs `DataRefreshManager.activeProviderCount`):
    ///
    /// In production today, this helper is only invoked from
    /// `migrateProviderLimitsIfNeeded`, which itself only runs once per
    /// cold launch in `AuthManager.restoreSession()` — at which point
    /// `state.providers` is still `[]` because `refreshAll()` hasn't
    /// fired yet. So the stale-usage-row hazard is moot in the current
    /// call graph.
    ///
    /// But this helper is the migration's *gating rule*. If a future
    /// engineer adds a second call site (e.g. a "reset to plan defaults"
    /// menu item or a tier-change observer that re-fires migrate during
    /// a live session), the helper would suddenly see a populated
    /// `providers` array carrying server rows for kinds the migration
    /// previously tier-disabled. Counting those rows as "active" would
    /// re-trip the gate (`activeCount > maxProviders`), the prune loop
    /// would no-op (only 3 toggles enabled, all in keptKinds), and the
    /// banner count would resolve to 0 — so the user-facing surface is
    /// safe even today. The risk is rather that some future banner-
    /// adjacent logic (e.g. "show 'upgrade to keep all your providers'
    /// nudge while activeCount > maxProviders") could read the same
    /// gate and surface a misleading message.
    ///
    /// Requiring `isEnabled` on the usage branch resolves the asymmetry
    /// at the source: a tier-disabled provider's stale usage rows do
    /// NOT count as active. Pinned by `testStaleUsageRowsForDisabled
    /// ProvidersDoNotReactivateBanner` so this contract can't silently
    /// drift back.
    nonisolated static func activeKindsForMigrationBanner(
        providers: [ProviderUsage],
        providerConfigs: [ProviderConfig]
    ) -> Set<ProviderKind> {
        // Index enabled configs by kind so the usage-row pass can require
        // both signal AND user-enabled status in O(1) per row.
        let enabledKinds: Set<ProviderKind> = Set(
            providerConfigs.filter(\.isEnabled).map(\.kind)
        )
        var active = Set<ProviderKind>()
        for usage in providers {
            let hasUsage = usage.today_usage > 0
                || usage.week_usage > 0
                || usage.estimated_cost_today > 0
                || usage.estimated_cost_week > 0
                || usage.limitUsed > 0
            guard hasUsage else { continue }
            guard let kind = ProviderKind(rawValue: usage.provider) else { continue }
            // Defensive: tier-disabled providers' stale server rows must
            // NOT count toward active even if the row still carries
            // non-zero usage. See header comment for the call-graph
            // analysis behind this requirement.
            guard enabledKinds.contains(kind) else { continue }
            active.insert(kind)
        }
        for config in providerConfigs where config.isEnabled && config.hasCredentials {
            active.insert(config.kind)
        }
        return active
    }

    /// Dismiss the one-time migration banner on Overview.
    public func dismissProviderLimitMigrationBanner() {
        providerLimitMigrationCount = 0
    }

    /// Dismiss the notice that Kimi K2 and CrossModel are no longer
    /// supported, for good.
    public func dismissRetiredProviderNotice() {
        RetiredProviderNotice(defaults: providerConfigDefaults).dismiss()
        showsRetiredProviderNotice = false
    }

    /// Returns the set of provider kinds that were auto-disabled by the tier
    /// migration (not by user choice). Used by Settings → Providers to show
    /// a "Limited by free plan — upgrade" badge instead of a plain-off switch.
    public static func providersDisabledByTier() -> Set<ProviderKind> {
        let raw = UserDefaults.standard.stringArray(forKey: "cli_pulse_providers_disabled_by_tier") ?? []
        return Set(raw.compactMap(ProviderKind.init(rawValue:)))
    }

    public func moveProvider(from source: IndexSet, to destination: Int) {
        providerConfigs.move(fromOffsets: source, toOffset: destination)
        for index in providerConfigs.indices {
            providerConfigs[index].sortOrder = index
        }
        saveProviderConfigMetadata()
        // Rebuild so re-ordered providers reflect immediately in the UI.
        buildProviderDetails()
    }

    public func saveProviderConfigs() {
        saveProviderConfigMetadata()
        for config in providerConfigs {
            config.saveSecrets(using: providerSecretStore)
        }
    }

    /// Persist only ProviderConfig's Codable, non-sensitive fields. Use this
    /// for enable/order/label changes that must never mutate Keychain state.
    @discardableResult
    public func saveProviderConfigMetadata() -> Bool {
        let allowsHelperMirror =
            runtimeEnvironment.capabilities.allowsHelperRegistration
        if allowsHelperMirror {
            ProviderSharedCredentialOwner.reconcile(configs: providerConfigs)
            #if os(macOS)
            updateCodexAccountsWithoutTheLogin()
            #endif
        }
        // 1.67: a provider that was turned off loses its notices.
        updateQuotaResetNotices()
        // 1.68: and leaves the widgets now, not at the next refresh.
        republishWidgetData()
        return ProviderConfigMetadataStore(
            defaults: providerConfigDefaults,
            helperDefaults: allowsHelperMirror
                ? helperDefaults
                : nil
        ).save(providerConfigs)
    }

    #if os(macOS)
    /// 1.67: after each collector pass, and whenever the accounts change: the
    /// login may have gone to another one, and no refresh follows.
    func updateCodexAccountsWithoutTheLogin() {
        let accounts = CollectorReadinessProbe.codexAccountsWithoutTheLogin(in: providerConfigs)
        guard accounts != providerState.codexAccountsWithoutTheLogin else { return }
        providerState.codexAccountsWithoutTheLogin = accounts
    }

    /// 1.67. A test gives its own.
    var quotaResetNotices = QuotaResetNotices(notices: LiveMacNotices())
    #endif

    /// 1.67: the Mac's notices for limits that should be back, from the rows of
    /// a refresh. Without rows it withdraws those of a switch or a provider that
    /// is off, and plans none.
    func updateQuotaResetNotices(_ rows: [ProviderUsage] = []) {
        #if os(macOS)
        guard runtimeEnvironment.capabilities.allowsLiveCollection else { return }
        quotaResetNotices.update(
            rows,
            enabled: notificationsEnabled && sessionQuotaNotifications ? enabledProviderNames : [],
            critical: AlertThresholdsStore.load().critical)
        #endif
    }

    public func buildProviderDetails() {
        providerDetails = Self.computedProviderDetails(
            providers: providers,
            configs: providerConfigs,
            isLocalMode: isLocalMode,
            locallySupplementedProviders: locallySupplementedProviders,
            statusOnlyProviders: statusOnlyProviders
        )
    }

    /// Pure computation extracted from `buildProviderDetails()` for
    /// P1-6 characterization testing. Maps `(providers, configs,
    /// isLocalMode, locallySupplementedProviders)` to the ordered
    /// `[ProviderDetail]` that the instance-side method assigns to
    /// `self.providerDetails`.
    ///
    /// Same ordering contract: sorted by `config.sortOrder`, skipping
    /// configs with no matching provider usage.
    public nonisolated static func computedProviderDetails(
        providers: [ProviderUsage],
        configs: [ProviderConfig],
        isLocalMode: Bool,
        locallySupplementedProviders: Set<String>,
        statusOnlyProviders: Set<String> = []
    ) -> [ProviderDetail] {
        let sortedConfigs = configs.sorted {
            if $0.sortOrder != $1.sortOrder {
                return $0.sortOrder < $1.sortOrder
            }
            return $0.accountID.uuidString < $1.accountID.uuidString
        }
        var seenKinds: Set<ProviderKind> = []

        return sortedConfigs.compactMap { seedConfig in
            guard seenKinds.insert(seedConfig.kind).inserted else {
                return nil
            }
            let accountConfigs = sortedConfigs.filter {
                $0.kind == seedConfig.kind
            }
            var config =
                accountConfigs.first(where: \.isEnabled)
                ?? seedConfig
            config.isEnabled = accountConfigs.contains(where: \.isEnabled)
            if accountConfigs.count > 1 {
                config.accountLabel = nil
            }
            guard let usage = providers.first(where: { $0.provider == config.kind.rawValue }) else { return nil }

            // Tier rendering rule (v1.9.3):
            // 1. Prefer per-tier data when the collector populated it (Claude
            //    weekly/session/sonnet, Codex session/weekly, etc.).
            // 2. Synthesise a single "Default" bar only for non-Claude
            //    providers that ship an overall quota but no per-tier data
            //    (e.g. Cursor monthly bucket). For Claude, an empty tier list
            //    means "data unavailable" — surface that, don't fake a bar.
            let tiers: [UsageTier]
            if !usage.tiers.isEmpty {
                tiers = usage.tiers.compactMap { tier in
                    // Codex's credits balance is a count, not a window: kept at
                    // 0 (the quota guard below would drop it), and carried
                    // without a quota so nothing can draw it as a percentage.
                    if CodexCreditsBalance.isBalance(tier, provider: usage.provider) {
                        return UsageTier(
                            name: tier.name,
                            usage: 0,
                            quota: nil,
                            remaining: tier.remaining,
                            resetTime: nil,
                            role: .credits
                        )
                    }
                    guard tier.quota > 0 else { return nil }
                    return UsageTier(
                        name: tier.name,
                        usage: tier.quota - tier.remaining,
                        quota: tier.quota,
                        remaining: tier.remaining,
                        resetTime: tier.reset_time,
                        windowMinutes: tier.windowMinutes
                    )
                }
            } else if let quota = usage.quota,
                      quota > 0,
                      let remaining = usage.remaining,
                      usage.provider != ProviderKind.claude.rawValue {
                tiers = [
                    UsageTier(
                        name: "Default",
                        usage: quota - remaining,
                        quota: quota,
                        remaining: remaining,
                        resetTime: usage.reset_time
                    )
                ]
            } else {
                tiers = []
            }

            let effectiveSource: SourceType
            if config.sourceMode != .auto {
                effectiveSource = config.sourceMode
            } else if isLocalMode {
                effectiveSource = .local
            } else if locallySupplementedProviders.contains(usage.provider) {
                // 1.68: nothing on the card of a status alone, or of a reason
                // for no figures, is the account's.
                effectiveSource = statusOnlyProviders.contains(usage.provider) ? .local : .merged
            } else {
                effectiveSource = .api
            }

            return ProviderDetail(
                provider: usage,
                config: config,
                tiers: tiers,
                operationalStatus: .operational,
                accountEmail: config.accountLabel,
                planType: usage.plan_type,
                sourceType: effectiveSource
            )
        }
    }

    private func loadProviderConfigs(defaults: UserDefaults) {
        guard runtimeEnvironment.capabilities.allowsUnsandboxedMigration else {
            guard runtimeEnvironment.capabilities.allowsPassiveDiscovery,
                  let data = defaults.data(
                    forKey: ProviderAccountMigration.configsKey
                  ),
                  let configs = try? JSONDecoder().decode(
                    [ProviderConfig].self,
                    from: data
                  )
            else {
                return
            }
            providerConfigs = ProviderRoster.activeConfigs(configs)
            return
        }

        guard let data = defaults.data(
            forKey: ProviderAccountMigration.configsKey
        ) else {
            return
        }

        if !defaults.bool(forKey: Self.secretsMigratedKey) {
            migrateLegacySecrets(from: data)
            defaults.set(true, forKey: Self.secretsMigratedKey)
        }

        // Must run BEFORE the loadSecrets() loop below: on macOS loadSecrets()
        // now reads from the shared app-group keychain, so any secrets still
        // living in the legacy no-group ACL must be re-homed first or the first
        // hydrate would return nil for existing users.
        migrateProviderSecretsToSharedGroup()

        do {
            guard let migration = try ProviderAccountMigration.migrateIfNeeded(
                defaults: defaults
            ) else {
                return
            }
            providerConfigs = migration.configs
        } catch {
            lastError = L10n.providerConfig.migrationFailed
            return
        }

        recoverPendingLocalProviderAccountDeletions()

        for index in providerConfigs.indices {
            providerConfigs[index].loadSecrets()
        }
        // 1.57: retired providers' accounts are left out from here on
        // (`ProviderRoster.configsKeptAtLaunch`). Whether a Kimi K2 or
        // CrossModel collector had a key to send is asked of the accounts as
        // read, keys loaded, before they are left out. Collectors ran on a Mac
        // only, so only a Mac can owe the notice.
        #if os(macOS)
        let retiredProviderNotice: RetiredProviderNotice? =
            RetiredProviderNotice(defaults: defaults)
        #else
        let retiredProviderNotice: RetiredProviderNotice? = nil
        #endif
        providerConfigs = ProviderRoster.configsKeptAtLaunch(
            providerConfigs,
            environment: ProcessInfo.processInfo.environment,
            notice: retiredProviderNotice
        )

        // The kept list is what is written back (secrets are never encoded),
        // so a retired account leaves the saved list and the helper's copy at
        // this launch, not at whichever save the person makes next, and its
        // Keychain items are not read again.
        if let migratedData = try? JSONEncoder().encode(providerConfigs) {
            defaults.set(
                migratedData,
                forKey: ProviderAccountMigration.configsKey
            )
            if runtimeEnvironment.capabilities.allowsHelperRegistration {
                UserDefaults(suiteName: HelperIPC.suiteName)?.set(
                    migratedData,
                    forKey: HelperIPC.providerConfigsKey
                )
            }
        }
        ProviderSharedCredentialOwner.reconcile(configs: providerConfigs)
    }

    /// Finish a local deletion whose durable intent was committed before a
    /// previous process stopped. Owner matching is mandatory so a queued
    /// user-A intent can never remove a user-B account after an account switch.
    private func recoverPendingLocalProviderAccountDeletions() {
        let accountIDs =
            ProviderAccountDeletionRecovery.accountIDsToRemove(
                from: providerConfigs,
                pending:
                    providerAccountDeletionOutbox.pendingIntents()
            )
        for accountID in accountIDs {
            guard let config = providerConfigs.first(where: {
                $0.accountID == accountID
            }) else {
                continue
            }
            guard
                let owner =
                    ProviderAccountSyncOwnership.normalizedUserID(
                        config.syncOwnerUserID
                    ),
                providerAccountDeletionOutbox.enqueue(
                    userID: owner,
                    accountID: accountID,
                    provider: config.kind
                ),
                deleteLocalProviderAccountSecrets(config)
            else {
                continue
            }
            _ = providerState.removeProviderAccount(accountID)
        }
    }

    private func migrateLegacySecrets(from data: Data) {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for entry in array {
            guard let kindRaw = entry["kind"] as? String, let kind = ProviderKind(rawValue: kindRaw) else { continue }
            if let apiKey = entry["apiKey"] as? String, !apiKey.isEmpty {
                KeychainHelper.save(key: "cli_pulse_provider_\(kind.rawValue)_apiKey", value: apiKey)
            }
            if let cookie = entry["manualCookieHeader"] as? String, !cookie.isEmpty {
                KeychainHelper.save(key: "cli_pulse_provider_\(kind.rawValue)_cookie", value: cookie)
            }
        }

        if let configs = try? JSONDecoder().decode([ProviderConfig].self, from: data),
           let cleanData = try? JSONEncoder().encode(configs) {
            UserDefaults.standard.set(cleanData, forKey: "cli_pulse_provider_configs")
        }
    }

    /// One-time (macOS) migration of per-provider apiKey/cookie keychain items
    /// written before `keychain-access-groups` existed into the shared
    /// app-group keychain, meant to stop the LoginItem helper's recurring
    /// "wants to use information stored by ... in your keychain" consent prompt.
    /// 1.64 (SEN-1) correction: this used to say that once the secrets live in
    /// the shared group the helper reads them prompt-free. For these
    /// legacy-keychain items the group alone does not ensure that
    /// (`KeychainHelper.sharedAccessGroup`; follow-up SEN-1b). Runs in the
    /// MAIN APP on its own items, so the migration reads themselves never
    /// prompt. iOS/watchOS keep secrets in the no-group keychain (no
    /// cross-process helper there), so this is macOS-only.
    private func migrateProviderSecretsToSharedGroup() {
        #if os(macOS)
        guard !UserDefaults.standard.bool(forKey: Self.keychainGroupMigratedKey) else { return }
        for kind in ProviderKind.allCases {
            KeychainHelper.migrateToSharedGroup(key: "cli_pulse_provider_\(kind.rawValue)_apiKey")
            KeychainHelper.migrateToSharedGroup(key: "cli_pulse_provider_\(kind.rawValue)_cookie")
        }
        UserDefaults.standard.set(true, forKey: Self.keychainGroupMigratedKey)
        #endif
    }
}
