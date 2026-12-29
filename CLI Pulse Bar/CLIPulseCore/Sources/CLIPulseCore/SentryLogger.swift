import Foundation
@_exported import Sentry

public enum SentryPlatform: String {
    case macOS = "macos"
    case iOS = "ios"
    case watchOS = "watchos"
}

/// Thin wrapper around sentry-cocoa that enforces CLI Pulse privacy rules:
/// DSN read from Info.plist, PII disabled, tokens/paths scrubbed via beforeSend.
///
/// v1.55 — network breadcrumbs. sentry-cocoa records every web request the app
/// makes as an `http` breadcrumb (`enableNetworkBreadcrumbs`, on by default)
/// and keeps the last 50 with a crash report. It strips the query string from
/// the breadcrumb's `url`, but puts it back under `http.query` (and the
/// fragment under `http.fragment`), and a request to our own server's REST
/// API names the account there (`profiles?id=eq.<user id>`); a claude.ai
/// request names the Claude organization in its path. Crash reports stay on,
/// so `beforeBreadcrumb` (and `beforeSend`, again, for breadcrumbs recorded
/// before this build) now keeps of a request only its method, status, sizes
/// and timing, and its address without the query, the fragment or any path
/// part that looks like an identifier (`scrubURL`). UUIDs and email addresses
/// are replaced everywhere this scrubber looks (`redact`).
public enum SentryLogger {
    private static let sensitiveKeyFragments: [String] = [
        "password", "secret", "token", "apikey", "api_key",
        "authorization", "bearer",
        "supabase", "claude_api", "anthropic", "codex", "openai", "gemini", "dsn",
        "device_token", "pairing", "refresh_token", "access_token", "id_token",
        "keychain"
    ]

    public static func start(platform: SentryPlatform) {
        // v1.21 M1: hand the actual SentrySDK.start off the main thread so
        // any unexpected file I/O / hook installation in sentry-cocoa cannot
        // block app launch on a slow-disk or weak-network device. Per
        // Gemini round 1: weak network should never delay our cold start
        // by more than a frame. Sentry supports a start from a background
        // thread, but on the Mac its first step then sets AppKit up on that
        // thread, which must happen on the main one: see `MainRunLoopModes`.
        //
        // Trade-off: a crash in the ~50ms window between Application init
        // and the background queue picking up `_startSync` won't be captured
        // — acceptable for this feature given crash-on-launch with a working
        // SDK is rare and the dispatched start runs at .utility QoS so it
        // gets to run quickly.
        #if os(macOS)
        MainRunLoopModes.register()
        #endif
        DispatchQueue.global(qos: .utility).async {
            _startSync(platform: platform)
        }
    }

    private static func _startSync(platform: SentryPlatform) {
        // v1.20 A7: skip Sentry initialization in DEBUG builds. The
        // production project's "All Events" view used to fill with
        // noise from local dev sessions (each iteration triggered
        // crash-loop-style breadcrumbs against the prod DSN, even
        // though `environment` was tagged "debug"). Filtering after
        // the fact wastes quota; not sending in the first place is
        // cheaper. If DEBUG-mode telemetry is ever needed (e.g. for
        // CI smoke runs), wire a separate DSN here behind another
        // compile-time flag.
        #if DEBUG
        return
        #endif

        guard let dsn = Bundle.main.object(forInfoDictionaryKey: "SENTRY_DSN") as? String,
              !dsn.isEmpty,
              dsn.hasPrefix("https://") else {
            return
        }

        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let build = (info?["CFBundleVersion"] as? String) ?? "0"

        SentrySDK.start { options in
            configure(
                options,
                dsn: dsn,
                releaseName: "cli-pulse@\(version)+\(build)",
                environment: Self.environment(),
                platform: platform
            )
        }

        SentrySDK.configureScope { scope in
            scope.setTag(value: platform.rawValue, key: "platform_family")
        }
        runAfterStart()
    }

    /// Every option the app starts Sentry with, in one function the tests call
    /// (1.63): the scrubbing hooks and the privacy options are checked on the
    /// options the app really uses, not on a copy.
    static func configure(
        _ options: Options,
        dsn: String,
        releaseName: String,
        environment: String,
        platform: SentryPlatform
    ) {
        options.dsn = dsn
        options.releaseName = releaseName
        options.environment = environment
        options.tracesSampleRate = 0.0
        options.attachStacktrace = true
        options.enableAutoSessionTracking = true
        options.maxBreadcrumbs = 50
        applyPrivacyOptions(options)
        // macOS menu-bar app: when App-Napped in the background the main
        // run loop is throttled, which the default 2s app-hang watchdog can
        // misreport as a hang with an idle stack. Raise the threshold on
        // macOS to cut those false positives while still catching genuine
        // multi-second main-thread blocks. An idle stack does not prove a
        // false positive: the freeze that `MainRunLoopModes` prevents has the
        // same one. (App-hang V2
        // is iOS/tvOS/visionOS-only in sentry-cocoa, so it's a no-op
        // here; the causal fix is the BackgroundActivityAssertion that
        // keeps the app out of App Nap.)
        if platform == .macOS {
            options.appHangTimeoutInterval = 3.0
        }
        #if DEBUG
        options.debug = false
        #endif
        options.beforeSend = { event in
            Self.scrub(event: event)
        }
        options.beforeBreadcrumb = { crumb in
            Self.scrub(breadcrumb: crumb)
        }
    }

    /// The options that decide what leaves the device beyond crash reports,
    /// set in one place so a test can read them back.
    ///
    /// 1.63: `enableMetrics` is on by default in sentry-cocoa 9.12
    /// (`Options.enableMetrics`, read by `SentryMetricsIntegration`). The app
    /// records no metrics, and PRIVACY.md describes none, so it is off.
    static func applyPrivacyOptions(_ options: Options) {
        options.sendDefaultPii = false
        options.enableCaptureFailedRequests = false
        options.enableMetrics = false
    }

    // MARK: - Reports made before the SDK has started (1.62)

    private struct StartState {
        var started = false
        var pending: [@Sendable () -> Void] = []
    }

    private static let startState = NSLockedBox(StartState())

    /// The most reports kept while waiting for the start; later ones are dropped.
    static let maxPendingReports = 8

    /// Runs `capture` now if the SDK has started, else once it has. `start`
    /// hands the SDK's start to a background queue, so a report made at launch
    /// (`KeychainReports`) could otherwise be captured before the SDK runs and
    /// dropped. A build that never starts the SDK (DEBUG, no DSN) never runs it.
    public static func afterStart(_ capture: @escaping @Sendable () -> Void) {
        let runNow = startState.withLock { state -> Bool in
            if state.started { return true }
            if state.pending.count < maxPendingReports { state.pending.append(capture) }
            return false
        }
        if runNow { capture() }
    }

    /// Tests: the SDK never starts under DEBUG.
    static func markStartedForTesting() { runAfterStart() }

    static func resetStartStateForTesting() {
        startState.withLock { $0 = StartState() }
    }

    /// Runs what waited, in order; a capture made meanwhile joins the queue
    /// behind them, and only an empty queue marks the start done.
    private static func runAfterStart() {
        while true {
            let pending = startState.withLock { state -> [@Sendable () -> Void] in
                if state.pending.isEmpty { state.started = true }
                defer { state.pending = [] }
                return state.pending
            }
            if pending.isEmpty { return }
            pending.forEach { $0() }
        }
    }

    private static func environment() -> String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }

    // MARK: - Lightweight event API (v1.26.1)

    /// Record a structured breadcrumb. Safe to call before/without
    /// `start()` (sentry-cocoa drops breadcrumbs when the SDK isn't
    /// running) and on DEBUG builds (start() is skipped there).
    /// All `data` values pass through the same `beforeBreadcrumb`
    /// scrubber configured in `start()`, so sensitive keys are
    /// redacted before they ever leave the device.
    public static func breadcrumb(
        category: String,
        message: String,
        level: SentryLevel = .info,
        data: [String: Any]? = nil
    ) {
        let crumb = Breadcrumb()
        crumb.level = level
        crumb.category = category
        crumb.message = message
        if let data { crumb.data = data }
        SentrySDK.addBreadcrumb(crumb)
    }

    /// Capture a non-fatal warning as a Sentry event. Use sparingly
    /// — this consumes event quota, unlike breadcrumbs. Intended for
    /// "should never happen" guards (e.g. a swallowed JS bridge
    /// exception) where we want field visibility into how often the
    /// last-resort path actually fires. Message is redacted via the
    /// `beforeSend` scrubber.
    public static func captureWarning(
        _ message: String,
        category: String,
        data: [String: Any]? = nil
    ) {
        breadcrumb(category: category, message: message, level: .warning, data: data)
        SentrySDK.capture(message: "[\(category)] \(message)")
    }

    static func scrub(event: Event) -> Event? {
        if let user = event.user {
            user.email = nil
            user.ipAddress = nil
            user.username = nil
        }

        // 1.63: sentry-cocoa writes `device_app_hash` into every crash
        // report's app context (`SentryDefaultCrashReporter`, 9.12.1): a
        // SHA-1 of the identifier for vendor on iPhone and Apple Watch, of the
        // network interface's MAC address on the Mac. It is the same for every
        // report from one device, across reinstalls on the Mac, and nothing in
        // a crash needs it. No option turns it off; only this can remove it.
        // The rest of the app context (name, version, build) stays.
        if var context = event.context, var app = context["app"],
           app["device_app_hash"] != nil {
            app.removeValue(forKey: "device_app_hash")
            context["app"] = app
            event.context = context
        }

        // The breadcrumbs went through `beforeBreadcrumb` when they were
        // recorded, but a crash is sent on the NEXT launch, with breadcrumbs a
        // build from before this scrubber may have recorded. Scrub them again.
        if let breadcrumbs = event.breadcrumbs {
            event.breadcrumbs = breadcrumbs.compactMap { scrub(breadcrumb: $0) }
        }

        // `enableCaptureFailedRequests` is off, so nothing fills this today;
        // if it ever is, the same rule holds for the request it describes.
        if let request = event.request {
            request.queryString = nil
            request.fragment = nil
            request.cookies = nil
            request.headers = nil
            if let url = request.url {
                request.url = scrubURL(url)
            }
        }

        if var extra = event.extra {
            for key in extra.keys where shouldScrub(key: key) {
                extra[key] = "[scrubbed]"
            }
            event.extra = extra
        }

        if var tags = event.tags {
            for key in tags.keys where shouldScrub(key: key) {
                tags[key] = "[scrubbed]"
            }
            event.tags = tags
        }

        if let exceptions = event.exceptions {
            if isBenignModalTrackingHang(exceptions) {
                return nil
            }
            for ex in exceptions {
                if let v = ex.value {
                    ex.value = redact(v)
                }
            }
        }

        if let msg = event.message {
            event.message = SentryMessage(formatted: redact(msg.formatted))
        }

        return event
    }

    /// Drop app-hang reports that are AppKit waiting for the user to let go of
    /// the mouse button.
    ///
    /// Clicking and holding the menu-bar item puts AppKit into
    /// `-[NSStatusBarButtonCell trackMouse:inRect:ofView:untilMouseUp:]`, a
    /// nested modal event loop that blocks the main thread **by design** until
    /// mouseUp. Sentry's watchdog sees a main thread that hasn't returned to the
    /// normal run loop and files a hang. A user who holds the button for three
    /// seconds — or drags off it, or gets distracted mid-click — produces one
    /// every time.
    ///
    /// This is not the App-Nap false positive `appHangTimeoutInterval` and
    /// `BackgroundActivityAssertion` already address; those were about a
    /// throttled idle run loop. Both mitigations are in place and neither
    /// touches this path, which is why it is still the top macOS "hang":
    /// 15 users on 1.44.0, ~196 events in fourteen days, against a 5k/month
    /// free-tier budget. The cost is not the quota, it is that a real hang
    /// would be indistinguishable from the noise.
    ///
    /// The predicate is deliberately narrow, because dropping a genuine hang is
    /// far worse than keeping a false one. BOTH must hold:
    ///
    ///   1. the stack contains a modal mouse-tracking frame, and
    ///   2. the topmost frame is a wait primitive — the thread is parked in the
    ///      kernel waiting for an event, not executing anything.
    ///
    /// If our code is blocked *underneath* a tracking loop — a synchronous XPC
    /// call in a click handler, the class of bug that produced three real
    /// production hangs — the top frame is that call, not `mach_msg`, and the
    /// event is kept.
    static func isBenignModalTrackingHang(_ exceptions: [Exception]) -> Bool {
        guard exceptions.contains(where: { isAppHangType($0.type) }) else {
            return false
        }
        for ex in exceptions {
            guard let frames = ex.stacktrace?.frames, !frames.isEmpty else { continue }
            // Sentry orders frames oldest-first, so the running frame is last.
            let functions = frames.compactMap(\.function)
            if isBenignModalTrackingStack(functions) {
                return true
            }
        }
        return false
    }

    static func isAppHangType(_ type: String?) -> Bool {
        guard let type else { return false }
        return type.localizedCaseInsensitiveContains("app hang")
            || type.localizedCaseInsensitiveContains("app hanging")
    }

    /// Frame-name predicate, split out so it is testable without constructing
    /// Sentry model objects. `functions` is oldest-first, as Sentry sends it.
    static func isBenignModalTrackingStack(_ functions: [String]) -> Bool {
        guard let top = functions.last else { return false }
        let waiting = ["mach_msg", "_DPSNextEvent", "_BlockUntilNextEventMatchingList"]
        guard waiting.contains(where: { top.contains($0) }) else { return false }
        return functions.contains { $0.contains("trackMouse:") || $0.contains("NSControlTrackMouse") }
    }

    /// Breadcrumb data keys that hold part of a request's address beside
    /// `url`: sentry-cocoa's network tracker files the query string and the
    /// fragment there. Dropped whole: a query names what it asks for
    /// (`id=eq.<user id>`), and nothing in a crash report needs it.
    static let droppedAddressKeys = ["http.query", "http.fragment"]

    /// 1.63: the breadcrumb categories whose `title` is a screen's or a
    /// button's title, as sentry-cocoa's breadcrumb tracker (9.12.1) records
    /// them on iPhone: a screen opening (`ui.lifecycle`, the view controller's
    /// navigation title) and a control's action (`touch`, the button's title).
    /// On iPhone those titles name things: the Machine screen's title is the
    /// Mac's name, a session's screen shows the session's title, the remote
    /// screens show a paired Mac's name and a session's client. A crash needs
    /// the screen (`screen`, the class name), not what it was showing.
    static let titledCategories: Set<String> = ["ui.lifecycle", "touch"]

    static func scrub(breadcrumb: Breadcrumb) -> Breadcrumb? {
        if let message = breadcrumb.message {
            breadcrumb.message = redact(message)
        }
        if var data = breadcrumb.data {
            if titledCategories.contains(breadcrumb.category) {
                data.removeValue(forKey: "title")
            }
            for key in droppedAddressKeys {
                data.removeValue(forKey: key)
            }
            for key in Array(data.keys) {
                if shouldScrub(key: key) {
                    data[key] = "[scrubbed]"
                } else if key == "url", let url = data[key] as? String {
                    data[key] = scrubURL(url)
                } else if let text = data[key] as? String {
                    data[key] = redact(text)
                }
            }
            breadcrumb.data = data
        }
        return breadcrumb
    }

    /// A request's address as a crash report may carry it: scheme, host and
    /// path, without the query or the fragment (sentry-cocoa already cuts them
    /// from an `http` breadcrumb's `url`; an address in any other field has
    /// not been), and with every path segment that looks like an identifier
    /// replaced by `[id]` (`isIdentifierSegment`): a claude.ai organization,
    /// an account's id in a REST path. The segment right after one that names
    /// a kind of account (`workspace`, `organizations`, `users`, …,
    /// `idContainerSegments`) is replaced too, whatever it looks like: an id
    /// made mostly of letters passes the shape rules, and that position is
    /// where APIs put one.
    ///
    /// A heuristic, and PRIVACY.md words it as one: a part that neither looks
    /// like an identifier nor follows such a name is kept.
    static func scrubURL(_ raw: String) -> String {
        var address = raw
        if let cut = address.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            address = String(address[..<cut])
        }
        let pathStart: String.Index
        if let scheme = address.range(of: "://") {
            pathStart = address[scheme.upperBound...].firstIndex(of: "/") ?? address.endIndex
        } else {
            pathStart = address.startIndex
        }
        let origin = String(address[..<pathStart])
        let segments = address[pathStart...].split(separator: "/", omittingEmptySubsequences: false)
        var scrubbed: [String] = []
        scrubbed.reserveCapacity(segments.count)
        var previous: Substring = ""
        for segment in segments {
            let followsContainer = !segment.isEmpty
                && idContainerSegments.contains(previous.lowercased())
            scrubbed.append(followsContainer || isIdentifierSegment(segment) ? "[id]" : String(segment))
            previous = segment
        }
        return redact(origin + scrubbed.joined(separator: "/"))
    }

    /// Path segments after which an API puts the id of an account, a
    /// workspace, an organization or a project.
    static let idContainerSegments: Set<String> = [
        "workspace", "workspaces", "organization", "organizations", "orgs",
        "project", "projects", "user", "users", "account", "accounts", "team", "teams",
    ]

    /// Whether one path segment looks like an identifier rather than a name
    /// the API defines: a UUID (or a segment holding one, such as
    /// `eq.<uuid>`), an email address, four or more digits, sixteen or more
    /// hex digits, sixteen or more characters of which at least a quarter are
    /// digits, or a prefixed id (`wrk_01HZX…`, `org_…`: a short word, one
    /// underscore, then ten or more letters and digits with at least one
    /// digit). `v1`, `rpc`, `app_dashboard_summary_v2`, `helper_heartbeat`
    /// and `usage` stay.
    static func isIdentifierSegment(_ segment: Substring) -> Bool {
        let text = segment.removingPercentEncoding ?? String(segment)
        guard !text.isEmpty else { return false }
        if text.contains("@") { return true }
        if let uuid = uuidRegex,
           uuid.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
            return true
        }
        let digits = text.filter(\.isNumber).count
        if digits == text.count, digits >= 4 { return true }
        if text.count >= 16, text.allSatisfy(\.isHexDigit) { return true }
        if text.count >= 16, digits * 4 >= text.count { return true }
        if let prefixed = prefixedIDRegex,
           prefixed.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
           let underscore = text.firstIndex(of: "_"),
           text[underscore...].contains(where: \.isNumber) {
            return true
        }
        return false
    }

    /// `wrk_01HZX3K9Q2V7T8M4N6P5R0S1A2`: a Stripe-style prefixed id. The
    /// digit check beside it keeps `helper_heartbeat` (an RPC name) readable.
    private static let prefixedIDRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[A-Za-z]{2,8}_[A-Za-z0-9]{10,}$"#
    )

    private static func shouldScrub(key: String) -> Bool {
        let lower = key.lowercased()
        return sensitiveKeyFragments.contains(where: { lower.contains($0) })
    }

    private static let patterns: [NSRegularExpression] = {
        let sources = [
            #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
            #"sk-[A-Za-z0-9_-]{20,}"#,
            #"sk_(live|test)_[A-Za-z0-9]{16,}"#,
            #"Bearer\s+[A-Za-z0-9_\-\.=]+"#
        ]
        return sources.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static let userPathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"/Users/[^/\s"']+"#
    )

    /// Account, device and session ids are UUIDs, in every backend CLI Pulse
    /// talks to that has them in an address.
    private static let uuidRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
    )

    private static let emailRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
    )

    static func redact(_ input: String) -> String {
        var out = input
        for regex in patterns {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[scrubbed]")
        }
        if let regex = userPathRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "/Users/[user]")
        }
        if let regex = uuidRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[id]")
        }
        if let regex = emailRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[email]")
        }
        return out
    }
}

/// A value behind a lock.
final class NSLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
