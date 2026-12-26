import Foundation

// The vocabulary below (CollectorOutcome and its two reason enums) is
// deliberately NOT `#if os(macOS)`-gated even though collectors only run on
// macOS. `DataRefreshManager.Callbacks` is one struct compiled for every
// platform, so a macOS-only field would force a per-platform initializer just
// to carry a value iOS and watchOS never populate. The enums are pure and cost
// nothing off-macOS; only the machinery that touches `ProviderCollector` /
// `CollectorError` is gated further down.

/// v1.44 W3 — one shared answer to "what happened to this provider?".
///
/// The problem this exists to fix: `DataRefreshManager.runCollectors` filtered
/// providers down to the runnable ones *before* executing anything, and
/// `runOneCollector` returned `nil` on throw. Four completely different
/// situations — the user disabled it, no collector is implemented for it, the
/// collector exists but has no credentials, the collector ran and failed —
/// arrived at the UI as the same thing: absence. Nothing to render, so nothing
/// rendered, so the user (and we) could not tell a missing tool from a broken
/// parser. `CollectorErrorLog` captured the last case but has zero references
/// in the macOS UI target, so it only ever reached a log file.
///
/// Production shape of that blindness: 23 active devices, 7 with no quota and
/// 12 with no cost, and no way to know which of the four causes applied to any
/// of them. This type turns that into a sorted work queue.
///
/// Deliberately a *reporting* layer, not a second execution path. There are
/// already two collector drivers — `DataRefreshManager.runCollectors` (bounded
/// fan-out, filters first) and `HelperDaemon.collectProviderQuotas` (sequential)
/// — and they have already diverged. Both reviews of the v1.44 plan flagged
/// copying the daemon's state machine into the app as the wrong move for
/// exactly that reason. So the classification lives here, in the package the
/// tests can reach, and each driver keeps its own scheduling.
public enum CollectorOutcome: Sendable, Equatable {
    /// The user switched this provider off. Not a problem to report.
    case disabled
    /// No collector is implemented for this provider kind at all. The provider
    /// can still show scanned cost/session data — it just has no quota source.
    case unsupported
    /// A collector exists but declined to run. See `CollectorNotReadyReason`.
    case notReady(CollectorNotReadyReason)
    /// Ran, and returned something with numbers in it.
    case producedData
    /// Ran, returned successfully, and carried no usable numbers. This is the
    /// case that used to be invisible: from the outside it looks identical to
    /// success, and it renders as a healthy tile.
    case ranButEmpty
    /// Ran and threw. See `CollectorFailureCategory`.
    case failed(CollectorFailureCategory)

    /// True when this provider needs the user to do something. Drives whether a
    /// row gets a call to action; `disabled` and `producedData` are quiet, and
    /// `unsupported` is quiet too because there is nothing the user can do
    /// about a provider we never wrote a collector for.
    public var isActionable: Bool {
        switch self {
        case .disabled, .unsupported, .producedData:
            return false
        case .notReady, .ranButEmpty, .failed:
            return true
        }
    }

    /// Stable short token for telemetry (`devices.collector_status`, v0.71).
    /// Kept flat and low-cardinality — this is aggregated across devices, not
    /// read per-row. Must stay stable: changing a token silently splits history.
    ///
    /// The server keeps the first `telemetryTokenStoredLength` characters
    /// (`left(v, 24)` in migrate_v0.71). Four tokens are longer and are
    /// already stored cut (`not_ready_missing_creden`, …); they keep their
    /// names, because renaming one splits its history. A new token must fit,
    /// and every token must still be told apart once cut:
    /// `CollectorTelemetryTokenLengthTests`.
    public var telemetryToken: String {
        switch self {
        case .disabled: return "disabled"
        case .unsupported: return "unsupported"
        case .notReady(let reason): return "not_ready_\(reason.rawValue)"
        case .producedData: return "ok"
        case .ranButEmpty: return "empty"
        case .failed(let category): return "failed_\(category.rawValue)"
        }
    }

    /// 1.67: the provider keeps its card, with or without figures: the card is
    /// the only place that says this reason. An expired Codex sign-in means
    /// Codex has not run for days, so its logs, which otherwise bring the card,
    /// have nothing recent (`DataRefreshManager.localDisplayProviders`). With
    /// Antigravity alone Gemini has no figures but Antigravity's limits, and
    /// the card is where the user asks for them.
    var keepsTheCard: Bool {
        self == .notReady(.loginExpired) || lacksAntigravityLimits
    }

    /// 1.67: the limits the user works under are Antigravity's, and this Mac
    /// has none of them.
    var lacksAntigravityLimits: Bool {
        switch self {
        case .notReady(.antigravityNotShown), .notReady(.antigravityWaiting), .notReady(.antigravityFailed):
            return true
        default:
            return false
        }
    }

    /// How many characters of `telemetryToken` the server keeps
    /// (`helper_report_app_version`, `left(v, 24)`).
    public static let telemetryTokenStoredLength = 24
}

/// Why a collector declined to run.
///
/// `ProviderCollector.isAvailable` returns a bare `Bool` across ~120 collectors
/// and conflates "the tool isn't installed" with "the tool is here but we have
/// no credentials" — a distinction the user needs, because the fixes are
/// completely different ("install Codex" vs "run `codex login`"). Rewriting all
/// 120 signatures to find that out would be a far larger and riskier change
/// than this release warrants, so `unknown` is a first-class case and the
/// default. It is honest: it says we don't know, and the UI says "not set up"
/// rather than inventing a reason. Collectors that DO know override
/// `readiness(config:)` and get a precise label.
///
/// A raw value becomes a telemetry token (`not_ready_<raw>`), so a new case's
/// raw value must keep that token within
/// `CollectorOutcome.telemetryTokenStoredLength` characters.
public enum CollectorNotReadyReason: String, Sendable, Equatable, CaseIterable {
    /// The provider's CLI/app is not present on this machine.
    case notInstalled = "not_installed"
    /// The tool is installed but its local service isn't answering. Distinct
    /// from `notInstalled` because the fixes differ and the wrong one wastes
    /// real time: telling someone whose Ollama is merely stopped to *install*
    /// Ollama sends them to redo something they already did. Applies to the
    /// probe-a-local-port collectors, and to a configured-but-unreachable
    /// remote host.
    case notRunning = "not_running"
    /// The tool is present and signed out — the user fixes this inside that
    /// tool (`codex login`, opening the app), not in CLI Pulse.
    case missingCredentials = "missing_credentials"
    /// We need an API key or token entered HERE. Split from
    /// `missingCredentials` because the advice is not interchangeable:
    /// Copilot has no "sign in and we'll pick it up" path — the user must
    /// supply `COPILOT_API_TOKEN` — so telling them to sign in to the Copilot
    /// app and that "no key is needed here" is advice that cannot work.
    case missingApiKey = "missing_api_key"
    /// A provider whose credentials are one machine-wide login (Claude, Codex,
    /// Gemini) can only be read by ONE account entry — otherwise two entries
    /// would report the same quota as if it were two. This entry is not the
    /// one holding it.
    ///
    /// Split out of `unknown` because "Not set up — open Settings to connect
    /// this provider" is BOTH false and unactionable here: the provider is
    /// connected, Settings says so, and opening Settings changes nothing. The
    /// two things that do work are an API key of this entry's own, or removing
    /// the entry that holds the shared login.
    case sharedCredentialTaken = "shared_credential_taken"
    /// v1.55: Strict privacy mode (Settings › Privacy) stopped CLI Pulse
    /// importing this provider's cookie from a browser, and it had no other
    /// credential. Not "Authentication failed": nothing was sent, so nothing
    /// was rejected. The user chose this, so it is not shown as a problem.
    /// Noted by `CookieResolver` (`StrictPrivacySkipLog`).
    case strictPrivacyModeCookies = "strict_cookies"
    /// v1.55: Strict privacy mode stopped CLI Pulse reading another app's
    /// keychain item that is this provider's only credential (Zed's). Not
    /// "Not set up": the provider may well be set up; CLI Pulse did not look.
    case strictPrivacyModeKeychain = "strict_keychain"
    /// 1.59: the user told CLI Pulse not to use this Mac's login for the
    /// provider on its own, and the entry has no credential of its own. For
    /// Claude: Disconnect in the provider editor, or "Skip Claude Code
    /// keychain access" in Settings › Privacy with no credentials file. Split
    /// from `unknown` for the fleet's sake; the user reads the same "Not set
    /// up", which is exactly right here: connecting is the fix in both cases
    /// (the Connect button's read is the user's own, so the switch does not
    /// stop it).
    case notConnected = "not_connected"
    /// 1.59: macOS asked whether CLI Pulse may read the provider's keychain
    /// item and the user declined (Deny or Cancel). Not "Not set up": the
    /// provider is set up, and Settings cannot change the answer. macOS asks
    /// again once the read's cooldown ends (`ClaudeCredentials`), and Always
    /// Allow then sticks.
    case keychainDenied = "kc_denied"
    /// 1.64 (SEN-1): macOS has to ask before CLI Pulse can read the provider's keychain item,
    /// and CLI Pulse lets it ask only on a refresh the user starts (or Connect). Nobody said
    /// no, so not `keychainDenied`. Only Claude reports this today.
    case keychainApprovalNeeded = "kc_approval"
    /// 1.65: this build runs in the App Sandbox and nobody has granted the
    /// tool's folder, so whether the tool is installed or signed in cannot be
    /// known. The fix is the grant. Never `notInstalled`: not visible is not
    /// the same as not there.
    case folderAccess = "folder_access"
    /// 1.65: the provider is read with a browser cookie, and this build, or
    /// the cookie source chosen, imports none. Pasting one is the fix.
    case needsCookie = "needs_cookie"
    /// 1.65: CLI Pulse looked in this Mac's browsers for the provider's
    /// session and got none: signed out there, or macOS would have had to ask
    /// for the browser's cookie key, which only a refresh the user starts lets
    /// it do. Nothing was sent, so nothing was rejected: not `failed_auth`.
    case noBrowserSession = "no_session"
    /// 1.67: the tool's own sign-in has expired, and only the tool renews it:
    /// CLI Pulse reads it and nothing else. Not `missingCredentials`: the user
    /// is signed in, and running the tool is all it takes. Only Codex reports
    /// this today.
    case loginExpired = "login_expired"
    /// 1.67: Antigravity is used on this Mac and nothing else gives Gemini
    /// limits. The limits the user works under are then Antigravity's, and CLI
    /// Pulse does not use its sign-in to read them. Not `missingCredentials`,
    /// and not "ended for personal accounts": nothing here is to be fixed.
    /// Only Gemini reports this, where this process cannot ask Antigravity's
    /// own command for them: in the App Store app and in the background helper.
    case antigravityNotShown = "agy_not_shown"
    /// 1.67: the same, in the Developer ID app, which reads them when the user
    /// clicks its button (`AntigravityUsageReader`): not yet, or every limit of
    /// the last reading has reset since.
    case antigravityWaiting = "agy_waiting"
    /// 1.67: the user clicked, and Antigravity's command gave no limits.
    case antigravityFailed = "agy_failed"
    /// `isAvailable` said no and the collector did not say why.
    case unknown
}

/// Failure classes, mapped from the error cases collectors actually throw
/// (`CollectorError`) rather than invented. Anything unrecognised is `other` —
/// a category that lies is worse than one that admits ignorance.
public enum CollectorFailureCategory: String, Sendable, Equatable, CaseIterable {
    /// Credential was sent and the upstream rejected it (401; for Claude a 403
    /// too), or the collector reports it is signed out. The user must
    /// re-authenticate.
    case auth
    /// 1.68, HTTP 403: refused. The account, a permission, the network or the
    /// credential; the status does not say which. Split from `auth`, whose
    /// only advice, reconnect, helps in the last case alone.
    case forbidden
    /// Reachability: DNS, connection refused, timeout, offline.
    case network
    /// We got a response and could not read it — usually an upstream format
    /// change. This one is ours to fix, not the user's.
    case parse
    /// Upstream answered with an error: a status other than 401 and 403, or an
    /// error code of its own in a successful answer (`CollectorError.errorCode`).
    case http
    /// Sandbox / file-permission denial. On MAS this is the missing
    /// security-scoped bookmark; the fix is one tap, so it must not be buried
    /// in `other`.
    case permission
    /// The provider no longer serves this kind of account through the client
    /// we use (`CollectorError.retired`). Split from `auth` because the only
    /// advice `auth` has, reconnect, is exactly what cannot work here.
    case retired
    case other

    /// Map a thrown error to a category.
    ///
    /// Pure and total so it is testable without running a collector. Ordering
    /// matters: `CollectorError` is checked before the `NSError` fallbacks
    /// because a `CollectorError.httpError(401)` is auth, not http.
    public static func categorize(_ error: Error) -> CollectorFailureCategory {
        #if os(macOS)
        if let collectorError = error as? CollectorError {
            switch collectorError {
            case .notSignedIn:
                return .auth
            case .missingCredentials:
                // Thrown from inside `collect()` rather than caught by
                // `isAvailable` — same user-visible meaning as `.notReady`,
                // but it reached us as a failure, so report it as auth: the
                // fix is still "give us a credential".
                return .auth
            case .httpError(let status, _):
                switch status {
                case 401: return .auth
                case 403: return .forbidden
                default: return .http
                }
            case .errorCode:
                return .http
            case .parseFailed, .noData:
                // `.noData` was thrown as `.parseFailed` until it got its own
                // case; it keeps the bucket so the device diagnostic the helper
                // uploads does not change meaning.
                return .parse
            case .invalidURL:
                return .other
            case .silentBackoff:
                // Repeated OAuth-refresh failure after a token expired.
                return .auth
            case .retired:
                return .retired
            }
        }
        // 1.63.3: Claude's strategies throw `ClaudeStrategyError`, and every
        // one of those used to land in `.other` ("This one is on us"), a
        // refused Claude Code sign-in included. Only the cases whose meaning is not in
        // doubt are mapped. A 403 is one: Claude's own code takes it for a
        // refused sign-in too. `parseFailed` stays `.other`: it is also thrown for
        // a throttled CLI probe, a failed `openpty` and a non-HTTP response,
        // where `.parse`'s "the provider changed its format" would be false.
        if let claudeError = error as? ClaudeStrategyError {
            switch claudeError {
            case .httpError(let status, _):
                return (status == 401 || status == 403) ? .auth : .http
            case .unauthorized:
                return .auth
            case .rateLimitBackoff:
                return .http
            case .noToken, .parseFailed, .noBinary, .noSessionKey, .timedOut, .processExited:
                return .other
            }
        }
        #endif

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return .network
        }
        if nsError.domain == NSCocoaErrorDomain,
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(nsError.code) {
            return .permission
        }
        if error is DecodingError {
            return .parse
        }
        return .other
    }
}

// Everything below touches `ProviderCollector` / `CollectorResult`, which are
// macOS-only, so the machinery is gated even though the vocabulary above is not.
#if os(macOS)

/// 1.63.3: a run that failed for a reason `readiness` would have named, had it
/// been able to see it before the run.
///
/// Claude was the first producer (1.65: Cursor throws it too, for
/// `noBrowserSession`). Claude's OAuth source cannot use Claude Code's login when
/// that login was refused, has expired, or macOS's keychain dialog was
/// declined, and `readiness` says so ("Not signed in", "Keychain access
/// declined") when nothing else could run. With the `claude` binary installed
/// the CLI probe can run, so the run goes ahead and fails on the same login;
/// it used to end as "Check failed — This one is on us".
/// `CollectorRunner.failureOutcome` turns this into `.notReady(reason)`.
public struct CollectorNotReadyFailure: LocalizedError, Sendable {
    public let reason: CollectorNotReadyReason
    /// The provider's display name, for the sentence the Test button shows.
    public let providerName: String
    /// What the run itself failed with, for logs (`CollectorError.logText(for:)`).
    public let underlying: Error

    public init(reason: CollectorNotReadyReason, providerName: String, underlying: Error) {
        self.reason = reason
        self.providerName = providerName
        self.underlying = underlying
    }

    /// The next step the provider row shows for this reason, so the provider
    /// editor's Test button says the same thing as the row.
    public var errorDescription: String? {
        let presentation = CollectorOutcomePresentation.of(.notReady(reason), providerName: providerName)
        return presentation.nextStep ?? presentation.label
    }
}

/// One provider's result from a collector pass.
public struct CollectorRun: Sendable {
    public let kind: ProviderKind
    public let outcome: CollectorOutcome
    /// Present only when a collector actually returned one — i.e. for
    /// `.producedData` and `.ranButEmpty`. Callers that only want usable data
    /// should filter on the outcome, not on this being non-nil.
    public let result: CollectorResult?

    public init(kind: ProviderKind, outcome: CollectorOutcome, result: CollectorResult? = nil) {
        self.kind = kind
        self.outcome = outcome
        self.result = result
    }
}

public enum CollectorRunner {

    /// Classify a returned result as data-bearing or empty.
    ///
    /// Delegates to `HelperAPIClient.classifyCollectorOutcome`, which is the
    /// same predicate the sync daemon reports with (migrate_v0.71). One
    /// predicate, one meaning — a second copy here would drift, and the last
    /// time this judgement was duplicated the app-target copy turned out to be
    /// a tautology that reported `ok` for precisely the silent-zero devices the
    /// feature existed to find.
    public static func classify(_ result: CollectorResult) -> CollectorOutcome {
        // The numeric predicate below only means anything for `.quota`
        // results. `CollectorDataKind` says so itself: `.credits` is "a
        // credit-based balance", `.statusOnly` is "local status only, no quota
        // model". Those collectors report their payload in `status_text` —
        // "$12.34/$50.00 used", "12.5 req/min · 4300 tok/min" — and hardcode
        // today/week/quota/remaining to zero-or-nil on their SUCCESS path.
        //
        // Feeding those five fields to the counter predicate therefore called
        // 26 healthy collectors empty: a working Groq or OpenRouter card got a
        // permanent orange "No data returned" warning sitting directly under
        // the live numbers it had just fetched. Worse, `producedValue` needs a
        // `.producedData` to exist, so a user whose providers are all
        // credits/status-only would never trigger W5 — and every report to
        // `devices.collector_status` logged them as "empty", poisoning the
        // silent-zero diagnostic this release exists to power.
        //
        // I excluded `status_text` from the predicate deliberately, because for
        // quota providers it is always populated and made the check a
        // tautology. That reasoning was right for `.quota` and wrong to
        // generalise: for these two kinds `status_text` IS the data. Rather
        // than reintroduce a string test, trust the collector's own
        // declaration — it returned successfully as the kind it says it is.
        guard result.dataKind == .quota else { return .producedData }

        let token = HelperAPIClient.classifyCollectorOutcome(
            tiersCount: result.usage.tiers.count,
            quota: result.usage.quota,
            remaining: result.usage.remaining,
            todayUsage: result.usage.today_usage,
            weekUsage: result.usage.week_usage
        )
        return token == "ok" ? .producedData : .ranButEmpty
    }

    /// Decide, without executing anything, what can be said about a provider
    /// before a collector runs. Returns `nil` when the provider should be
    /// executed.
    ///
    /// Pure — takes the collector lookup as a parameter so tests can drive
    /// every branch without a real registry.
    public static func preflight(
        config: ProviderConfig,
        collector: ProviderCollector?
    ) -> CollectorOutcome? {
        guard config.isEnabled else { return .disabled }
        guard let collector else { return .unsupported }
        let readiness = collector.readiness(config: config)
        switch readiness {
        case .ready:
            return nil
        case .notReady(let reason):
            return .notReady(reason)
        }
    }

    /// Full pass over every configured provider.
    ///
    /// The important property: the returned array has one entry per input
    /// config — including the disabled, the unsupported and the not-ready.
    /// `runCollectors` used to drop those before execution, which is why the UI
    /// could never say anything about them.
    public static func run(
        configs: [ProviderConfig],
        maxConcurrent: Int,
        collectorResolver:
            @Sendable @escaping (ProviderConfig)
                -> (any ProviderCollector)? = { config in
                    CollectorRegistry.collectors.first {
                        $0.kind == config.kind
                    }
                },
        execute: @Sendable @escaping (ProviderConfig, ProviderCollector) async -> Result<CollectorResult, Error>
    ) async -> [CollectorRun] {
        var preflighted: [CollectorRun] = []
        var toExecute: [(ProviderConfig, ProviderCollector)] = []

        for config in configs {
            // NOTE: `CollectorRegistry.collector(for:config:)` folds
            // `isAvailable` into its lookup and returns nil for a not-ready
            // collector, which would make "unsupported" and "no credentials"
            // indistinguishable again. Resolve by kind only, then let
            // `preflight` ask about readiness separately.
            let collector = collectorResolver(config)
            if let outcome = Self.preflight(config: config, collector: collector) {
                preflighted.append(CollectorRun(kind: config.kind, outcome: outcome))
            } else if let collector {
                toExecute.append((config, collector))
            }
        }

        let executed = await mapWithConcurrencyLimit(
            toExecute,
            maxConcurrent: maxConcurrent
        ) { pair -> CollectorRun? in
            let (config, collector) = pair
            // What Strict privacy mode stopped this run reading, noted by
            // `CookieResolver` in the log bound to this task.
            let strictPrivacySkips = StrictPrivacySkipLog()
            let outcome = await StrictPrivacySkipLog.$current.withValue(strictPrivacySkips) {
                await execute(config, collector)
            }
            switch outcome {
            case .success(let result):
                return CollectorRun(kind: config.kind, outcome: Self.classify(result), result: result)
            case .failure(let error):
                return CollectorRun(
                    kind: config.kind,
                    outcome: Self.failureOutcome(error, strictPrivacySkips: strictPrivacySkips.skips)
                )
            }
        }

        return preflighted + executed
    }

    /// The outcome of a run that threw.
    ///
    /// Strict privacy mode first (v1.55). A collector that throws
    /// `StrictPrivacyModeSkipped` says so itself. One that threw a credential
    /// error (`.auth`), or whose request was refused because it carried no
    /// credential (`.forbidden`), after Strict privacy mode stopped a read in
    /// the same run (`strictPrivacySkips`, from `StrictPrivacySkipLog`) failed
    /// for want of what it was not allowed to read: "Authentication failed … its
    /// saved credential was rejected" would be false, because no credential was
    /// sent, and the text for a refused request would leave out the real reason.
    /// Any other failure keeps its own category, so a network error in a run
    /// that also skipped a cookie still reads as a network error.
    public static func failureOutcome(
        _ error: Error,
        strictPrivacySkips: [StrictPrivacySkip]
    ) -> CollectorOutcome {
        if let skip = strictPrivacySkip(causing: error, strictPrivacySkips: strictPrivacySkips) {
            return .notReady(skip.notReadyReason)
        }
        if let notReady = error as? CollectorNotReadyFailure {
            return .notReady(notReady.reason)
        }
        return .failed(CollectorFailureCategory.categorize(error))
    }

    /// The read Strict privacy mode stopped that made a run fail, if one did:
    /// the rule `failureOutcome` applies, for callers that show the error
    /// itself (the provider editor's Test button).
    public static func strictPrivacySkip(
        causing error: Error,
        strictPrivacySkips: [StrictPrivacySkip]
    ) -> StrictPrivacySkip? {
        if let skipped = error as? StrictPrivacyModeSkipped {
            return skipped.skip
        }
        // 1.65: an import Strict privacy mode stopped looks, from inside the
        // collector, like one that found nothing. Only that reason: Claude's
        // not-ready failures keep their own.
        if let notReady = error as? CollectorNotReadyFailure {
            guard notReady.reason == .noBrowserSession else { return nil }
            return strictPrivacySkips.first { $0 == .browserCookies }
        }
        if [.auth, .forbidden].contains(CollectorFailureCategory.categorize(error)) {
            return strictPrivacySkips.first
        }
        return nil
    }

    /// Deterministic compatibility projection for callers that can expose only
    /// one outcome per provider even though the account-aware scheduler may run
    /// several configs for that provider.
    ///
    /// The most actionable outcome wins so one broken account is not hidden by
    /// a healthy sibling. Equal-rank outcomes use their stable telemetry token
    /// as an order-independent tie-breaker; async completion order never enters
    /// the decision. 1.67: an account whose login another account here has says
    /// nothing about the provider, so whatever that other account got is shown.
    /// Neither does one that only stands for Antigravity: nothing is broken.
    public static func providerOutcomeMap(
        _ runs: [CollectorRun]
    ) -> [ProviderKind: CollectorOutcome] {
        var map: [ProviderKind: CollectorOutcome] = [:]
        for run in runs {
            guard let current = map[run.kind] else {
                map[run.kind] = run.outcome
                continue
            }
            map[run.kind] = preferredOutcome(current, run.outcome)
        }
        return map
    }

    private static func preferredOutcome(
        _ lhs: CollectorOutcome,
        _ rhs: CollectorOutcome
    ) -> CollectorOutcome {
        let lhsRank = outcomeRank(lhs)
        let rhsRank = outcomeRank(rhs)
        if lhsRank != rhsRank {
            return lhsRank > rhsRank ? lhs : rhs
        }
        return lhs.telemetryToken <= rhs.telemetryToken ? lhs : rhs
    }

    private static func outcomeRank(_ outcome: CollectorOutcome) -> Int {
        switch outcome {
        case .failed:
            return 7
        case .notReady where outcome == .notReady(.sharedCredentialTaken) || outcome.lacksAntigravityLimits:
            return 3
        case .notReady:
            return 6
        case .ranButEmpty:
            return 5
        case .producedData:
            return 4
        case .unsupported:
            return 2
        case .disabled:
            return 1
        }
    }

    /// Should this pass's outcome map be uploaded?
    ///
    /// A refresh tick is 60–120s, so reporting unconditionally would be well
    /// over a thousand writes per device per day to answer a question that
    /// changes maybe twice a week. Upload when the picture actually changed,
    /// and otherwise at most once per `minInterval` so a device that is
    /// steadily fine still proves it is alive and reporting.
    ///
    /// Pure — clock and previous state are injected — because the alternative
    /// is a throttle that can only be verified by watching production write
    /// volume after the fact.
    public static func shouldReportTelemetry(
        current: [String: String],
        lastReported: [String: String]?,
        lastReportedAt: Date?,
        now: Date,
        minInterval: TimeInterval = 3600
    ) -> Bool {
        guard !current.isEmpty else { return false }
        guard let lastReported, let lastReportedAt else { return true }
        if current != lastReported { return true }
        return now.timeIntervalSince(lastReportedAt) >= minInterval
    }
}

/// Readiness, split out from `isAvailable` so a collector can explain itself.
public enum CollectorReadiness: Sendable, Equatable {
    case ready
    case notReady(CollectorNotReadyReason)
}

public enum CollectorReadinessProbe {

    /// What this process may say about a folder in the App Sandbox.
    ///
    /// Three answers, because a stored grant is not a usable one. With a Bool
    /// from "is a grant on file", the LoginItem helper would report every tool
    /// as not installed on every Mac that granted its folders.
    public enum FolderGrant: Sendable, Equatable {
        /// It holds a grant that covers the folder, open: a missing folder is
        /// missing.
        case open
        /// A grant is on file, and this process cannot open it: the LoginItem
        /// helper never can (`BookmarkManager.Role`), and macOS can refuse the
        /// app.
        case unusable
        /// Nobody granted it.
        case notGranted
    }

    /// `.notReady(.sharedCredentialTaken)` when this Mac's one machine-wide
    /// login for `kind` is assigned to a DIFFERENT account entry, or nil when
    /// that is not what is wrong.
    ///
    /// Only meaningful for the kinds `ProviderSharedCredentialOwner` governs;
    /// for anything else the owner is always nil and this returns nil.
    /// `owner` is injectable for tests; the production lookup lives in the
    /// body because `ProviderSharedCredentialOwner` is internal and a default
    /// argument cannot name it.
    public static func sharedCredentialConflict(
        kind: ProviderKind,
        accountID: UUID,
        owner: ((ProviderKind) -> UUID?)? = nil
    ) -> CollectorReadiness? {
        let lookup = owner ?? { ProviderSharedCredentialOwner.owner(kind: $0) }
        guard let current = lookup(kind), current != accountID else { return nil }
        return .notReady(.sharedCredentialTaken)
    }

    /// 1.67: the Codex accounts in `configs` that have nothing to show because
    /// another one has this Mac's login. Codex only: a Claude or Gemini account
    /// can have a sign-in of its own, so there "Needs reconnect" can be true.
    static func codexAccountsWithoutTheLogin(
        in configs: [ProviderConfig],
        owner: ((ProviderKind) -> UUID?)? = nil
    ) -> Set<UUID> {
        let codex = configs.filter { $0.kind == .codex }
        let lookup = owner ?? { ProviderSharedCredentialOwner.owner(kind: $0) }
        // One account is the usual case, answered without the lock the lookup
        // takes. With more it is taken once, for all of them.
        guard codex.count > 1, let holder = lookup(.codex) else { return [] }
        return Set(codex.map(\.accountID)).subtracting([holder])
    }

    /// Distinguish "the tool was never installed" from "it is installed and we
    /// have no credentials", by asking whether its config directory exists.
    ///
    /// The sandbox case is the trap. Under MAS with no security-scoped
    /// bookmark, `fileExists` at `~/.codex` returns false whether or not the
    /// directory is there, so the naive version of this reports `notInstalled`
    /// to every App Store user who has not yet granted folder access, and
    /// sends them off to reinstall a CLI they already have.
    ///
    /// The rule: **never claim `notInstalled` in the sandbox without an open
    /// grant.** With one, a missing folder is missing. Nobody granted it: the
    /// grant is what is missing, and the reason says so (`folderAccess`, 1.65;
    /// it was `unknown`). On file but this process cannot open it: `unknown`,
    /// because asking for a grant that was given would be as false.
    ///
    /// `grant` is asked before `directoryExists`: it opens the grant the
    /// second question needs. `SandboxFileAccess.fileExists` opens the one for
    /// the parent folder, so with a grant on `~/.codex` itself that is not
    /// open yet it answers no.
    ///
    /// Pure apart from the injected probes, so every branch is testable
    /// without a sandbox. The live ones are nonisolated, because this runs off
    /// the main actor, inside the collector fan-out.
    public static func fromConfigDirectory(
        path: String,
        isSandboxed: Bool = MASSandboxGate.isSandboxed,
        grant: (String) -> FolderGrant = { SandboxFileAccess.grant(for: $0) },
        directoryExists: (String) -> Bool = { SandboxFileAccess.fileExists(at: $0) }
    ) -> CollectorReadiness {
        if isSandboxed {
            switch grant(path) {
            case .open: break
            case .unusable: return .notReady(.unknown)
            case .notGranted: return .notReady(.folderAccess)
            }
        }
        return .notReady(directoryExists(path) ? .missingCredentials : .notInstalled)
    }
}

public extension ProviderCollector {
    /// Default: fall back to the existing `isAvailable` Bool and admit we don't
    /// know why it said no. Collectors override this to give the user a
    /// specific next step. Keeping the default honest rather than guessing
    /// `missingCredentials` matters — most collectors return false from
    /// `isAvailable` for a missing key, but several (Ollama, Warp, Zed) return
    /// false when the *tool* is absent, and telling those users to go find an
    /// API key would send them somewhere that does not exist.
    func readiness(config: ProviderConfig) -> CollectorReadiness {
        isAvailable(config: config) ? .ready : .notReady(.unknown)
    }
}
#endif
