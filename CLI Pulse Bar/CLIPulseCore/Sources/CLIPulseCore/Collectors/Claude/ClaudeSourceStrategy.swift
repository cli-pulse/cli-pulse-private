#if os(macOS)
import Foundation
import os

// MARK: - Strategy protocol

/// A single source strategy for fetching Claude usage data.
/// Each strategy represents one method of obtaining quota information
/// (OAuth API, Web session, CLI PTY probe).
public protocol ClaudeSourceStrategy: Sendable {
    /// Human-readable identifier for logging/diagnostics.
    var sourceLabel: String { get }

    /// The SourceType this strategy produces.
    var sourceType: SourceType { get }

    /// Quick check: can this strategy plausibly run with the given config?
    /// Must not perform network I/O.
    func isAvailable(config: ProviderConfig) -> Bool

    /// Fetch Claude usage data. Throws on failure.
    func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot
}

// MARK: - Unified snapshot from any source

/// Normalized Claude usage data that any strategy produces.
/// Maps directly to CollectorResult via `ClaudeResultBuilder`.
public struct ClaudeSnapshot: Sendable {
    public let sessionUsed: Int?        // 0-100 utilization %
    public let weeklyUsed: Int?
    public let opusUsed: Int?
    public let sonnetUsed: Int?
    /// The Daily Routines window (`ClaudeRoutinesWindow`). 1.59 dropped the
    /// "Designs" lane: its key, `iguana_necktie`, now carries cloud credits.
    public let dailyRoutinesUsed: Int?
    public let sessionReset: String?    // ISO8601 or human-readable
    public let weeklyReset: String?
    public let dailyRoutinesReset: String?
    public let extraUsage: ClaudeExtraUsage?
    public let rateLimitTier: String?
    public let accountEmail: String?
    public let sourceLabel: String
    /// Weekly limits scoped to one model ("Fable only"), from the usage
    /// body's `limits` array (`ClaudeUsageLimits`). Empty when there are none.
    public let scopedWeekly: [ClaudeUsageLimits.Scoped]
    /// What `/api/oauth/profile` calls the plan ("Ultra plan"). The token's
    /// `rateLimitTier` is set at sign-in and goes stale when the plan changes.
    public let planDisplayLabel: String?

    public init(
        sessionUsed: Int? = nil, weeklyUsed: Int? = nil,
        opusUsed: Int? = nil, sonnetUsed: Int? = nil,
        dailyRoutinesUsed: Int? = nil,
        sessionReset: String? = nil, weeklyReset: String? = nil,
        dailyRoutinesReset: String? = nil,
        extraUsage: ClaudeExtraUsage? = nil,
        rateLimitTier: String? = nil,
        accountEmail: String? = nil,
        sourceLabel: String,
        scopedWeekly: [ClaudeUsageLimits.Scoped] = [],
        planDisplayLabel: String? = nil
    ) {
        self.sessionUsed = sessionUsed
        self.weeklyUsed = weeklyUsed
        self.opusUsed = opusUsed
        self.sonnetUsed = sonnetUsed
        self.dailyRoutinesUsed = dailyRoutinesUsed
        self.sessionReset = sessionReset
        self.weeklyReset = weeklyReset
        self.dailyRoutinesReset = dailyRoutinesReset
        self.extraUsage = extraUsage
        self.rateLimitTier = rateLimitTier
        self.accountEmail = accountEmail
        self.sourceLabel = sourceLabel
        self.scopedWeekly = scopedWeekly
        self.planDisplayLabel = planDisplayLabel
    }

    /// True when at least one of the quota windows has a parsed value.
    /// Used by `ClaudeResultBuilder` to decide whether to emit a real quota
    /// envelope or an "unavailable" placeholder.
    public var hasAnyUsage: Bool {
        sessionUsed != nil
            || weeklyUsed != nil
            || sonnetUsed != nil
            || opusUsed != nil
            || dailyRoutinesUsed != nil
            || !scopedWeekly.isEmpty
    }

    /// Return a copy with `accountEmail` / `rateLimitTier` / `weeklyReset`
    /// filled in from `info` only when this snapshot's corresponding field is
    /// nil. Usage fields are never touched — the account cache is metadata-only.
    /// Called by `ClaudeSourceResolver` after the strategy chain returns so the
    /// pure `ClaudeResultBuilder.build` transform stays untouched.
    public func mergingAccountInfo(_ info: ClaudeAccountInfo?) -> ClaudeSnapshot {
        guard let info else { return self }
        return ClaudeSnapshot(
            sessionUsed: sessionUsed,
            weeklyUsed: weeklyUsed,
            opusUsed: opusUsed,
            sonnetUsed: sonnetUsed,
            dailyRoutinesUsed: dailyRoutinesUsed,
            sessionReset: sessionReset,
            weeklyReset: weeklyReset ?? info.weeklyReset,
            dailyRoutinesReset: dailyRoutinesReset,
            extraUsage: extraUsage,
            rateLimitTier: rateLimitTier ?? info.rateLimitTier,
            accountEmail: accountEmail ?? info.accountEmail,
            sourceLabel: sourceLabel,
            scopedWeekly: scopedWeekly,
            planDisplayLabel: planDisplayLabel
        )
    }
}

/// Account-level metadata Claude provides that can be cached independently
/// of the strict quota snapshot. Written by any strategy that gets this data
/// even when the quota fetch itself failed.
public struct ClaudeAccountInfo: Sendable {
    public let accountEmail: String?
    public let rateLimitTier: String?
    public let weeklyReset: String?

    public init(accountEmail: String? = nil, rateLimitTier: String? = nil, weeklyReset: String? = nil) {
        self.accountEmail = accountEmail
        self.rateLimitTier = rateLimitTier
        self.weeklyReset = weeklyReset
    }

    public var isEmpty: Bool {
        accountEmail == nil && rateLimitTier == nil && weeklyReset == nil
    }
}

/// Extra usage / credit info from Claude.
public struct ClaudeExtraUsage: Sendable {
    public let isEnabled: Bool
    public let monthlyLimit: Double?
    public let usedCredits: Double?
    public let currency: String?

    public init(isEnabled: Bool, monthlyLimit: Double? = nil,
                usedCredits: Double? = nil, currency: String? = nil) {
        self.isEnabled = isEnabled
        self.monthlyLimit = monthlyLimit
        self.usedCredits = usedCredits
        self.currency = currency
    }
}

// MARK: - Result builder

/// Converts a `ClaudeSnapshot` into a `CollectorResult`.
public enum ClaudeResultBuilder {
    public static func build(from snapshot: ClaudeSnapshot) -> CollectorResult {
        var tiers: [TierDTO] = []
        if let u = snapshot.sessionUsed {
            // With its length, so that nobody who reads the row has to work it out from the name.
            tiers.append(TierDTO(name: "5h Window", quota: 100, remaining: max(0, 100 - u), reset_time: snapshot.sessionReset,
                                 windowMinutes: 5 * 60))
        }
        if let u = snapshot.weeklyUsed {
            tiers.append(TierDTO(name: "Weekly", quota: 100, remaining: max(0, 100 - u), reset_time: snapshot.weeklyReset))
        }
        // One per-model week from the flat keys, named for the model it is:
        // it used to read "Sonnet only" when it held Opus's number.
        if let u = snapshot.sonnetUsed {
            tiers.append(TierDTO(name: "Sonnet only", quota: 100, remaining: max(0, 100 - u), reset_time: snapshot.weeklyReset))
        } else if let u = snapshot.opusUsed {
            tiers.append(TierDTO(name: "Opus only", quota: 100, remaining: max(0, 100 - u), reset_time: snapshot.weeklyReset))
        }
        if let u = snapshot.dailyRoutinesUsed {
            tiers.append(TierDTO(name: "Daily Routines", quota: 100, remaining: max(0, 100 - u), reset_time: snapshot.dailyRoutinesReset))
        }
        // A week scoped to one model ("Fable only"). The name keeps the
        // vendor's model noun verbatim; `scripts/quota_tier_names.json` lists
        // it as composed at runtime. A model that already has its row from
        // the flat keys (`seven_day_sonnet` → "Sonnet only") is the same
        // limit and is not drawn twice.
        for scoped in snapshot.scopedWeekly {
            let title = "\(scoped.modelName) only"
            let row = { (name: String) in
                TierDTO(name: name, quota: 100, remaining: max(0, 100 - scoped.used),
                        reset_time: scoped.resetsAt ?? snapshot.weeklyReset,
                        windowMinutes: 7 * 24 * 60, role: .modelSpecific)
            }
            if let index = tiers.firstIndex(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) {
                // The same limit: keep the row's name, take the scoped
                // entry's own reset (the flat row only had the week's).
                tiers[index] = row(tiers[index].name)
            } else {
                tiers.append(row(title))
            }
        }

        let planType = ClaudePlanType.resolve(rateLimitTier: snapshot.rateLimitTier,
                                              planDisplayLabel: snapshot.planDisplayLabel)

        // Be honest: if no strategy populated any of the three quota windows
        // we used to emit `quota=100, remaining=100, tiers=[]`, which AppState
        // turned into a misleading "Default 100% left" bar. Now we report
        // `quota=nil` so the UI can render an "unavailable" placeholder.
        let hasUsage = snapshot.hasAnyUsage
        let overallQuota: Int? = hasUsage ? 100 : nil
        // The headline is the 5-hour window, or the week on a plan that has
        // no 5-hour window (Claude's weekly-only plans: `five_hour` is null).
        // It used to fall back to 100, so such a plan read "100% left" and
        // "Operational" whatever its week stood at (owner, 2026-11-22).
        // With neither, the most-used model-scoped week, so a reply holding
        // only those cannot read "100% left" either. `reset_time` is the
        // headline's own reset, which is what the pace reads.
        let topScoped = snapshot.scopedWeekly.max { $0.used < $1.used }
        let headline: (used: Int, reset: String?)? =
            snapshot.sessionUsed.map { ($0, snapshot.sessionReset) }
            ?? snapshot.weeklyUsed.map { ($0, snapshot.weeklyReset) }
            ?? topScoped.map { ($0.used, $0.resetsAt ?? snapshot.weeklyReset) }
        let headlineUsed = headline?.used
        let overallRemaining: Int? = hasUsage ? (headlineUsed.map { max(0, 100 - $0) } ?? 100) : nil
        let statusText: String
        if let used = headlineUsed {
            statusText = "\(used)% used"
        } else if hasUsage {
            statusText = "Operational"
        } else if let email = snapshot.accountEmail {
            // Signed in but quota not reaching us (OAuth keychain not granted,
            // or Cloudflare challenge / schema drift on the web endpoint).
            // Point the user at the Connect action rather than the obsolete
            // `/usage` CLI command — that command was removed in Claude v2.x.
            statusText = ClaudeStatusSentinel.signedInConnect(email)
        } else {
            // No signal at all: no account email, no usage. Direct the user
            // to Settings → Claude where the Connect button lives.
            statusText = ClaudeStatusSentinel.quotaUnavailable
        }

        #if DEBUG
        if !hasUsage {
            print("[ClaudeResultBuilder] WARN no usage windows captured (source=\(snapshot.sourceLabel)) — emitting unavailable placeholder")
        }
        #endif

        let providerUsage = ProviderUsage(
            provider: ProviderKind.claude.rawValue,
            today_usage: snapshot.sessionUsed ?? 0,
            week_usage: snapshot.weeklyUsed ?? 0,
            estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Unavailable", cost_status_week: "Unavailable",
            quota: overallQuota, remaining: overallRemaining, plan_type: planType,
            reset_time: headline.map { $0.reset } ?? snapshot.sessionReset, tiers: tiers, status_text: statusText,
            trend: [], recent_sessions: [], recent_errors: [],
            metadata: ProviderMetadata(display_name: "Claude", category: "cloud",
                                       supports_exact_cost: false, supports_quota: true))
        return CollectorResult(usage: providerUsage, dataKind: .quota)
    }
}

// MARK: - Shared credential helpers

/// Shared helpers for Claude credential resolution, used by multiple strategies.
public enum ClaudeCredentials {
    /// Real home directory (not sandbox-remapped). Uses the thread-safe
    /// `passwdHomeDirectory()` (`getpwuid_r`).
    public static var realHomeDir: String {
        if let dir = passwdHomeDirectory() { return dir }
        let nsHome = NSHomeDirectory()
        if let range = nsHome.range(of: "/Library/Containers/") {
            return String(nsHome[nsHome.startIndex..<range.lowerBound])
        }
        return nsHome
    }

    public struct Creds: Sendable {
        public let accessToken: String
        public let rateLimitTier: String?
        /// When the access token stops working, if the credentials say.
        /// Claude Code writes it as milliseconds since 1970 (`expiresAt`).
        public let expiresAt: Date?

        public init(accessToken: String, rateLimitTier: String?, expiresAt: Date? = nil) {
            self.accessToken = accessToken
            self.rateLimitTier = rateLimitTier
            self.expiresAt = expiresAt
        }

        /// True only when the credentials name an expiry and it has passed.
        /// Credentials without one are taken as current, as before.
        public func isExpired(now: Date = Date()) -> Bool {
            guard let expiresAt else { return false }
            return expiresAt <= now
        }
    }

    /// `expiresAt` / `expires_at` as Claude Code writes it: milliseconds since
    /// 1970. A value small enough to be seconds is read as seconds.
    static func parseExpiry(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let raw = number.doubleValue
        guard raw.isFinite, raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000 : raw)
    }

    /// Parse credentials from JSON data (supports both snake_case and camelCase).
    public static func parseCredentialsJSON(_ data: Data) -> Creds? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let oauth = json["claude_ai_oauth"] as? [String: Any],
           let token = oauth["access_token"] as? String, !token.isEmpty {
            return Creds(accessToken: token, rateLimitTier: oauth["rate_limit_tier"] as? String,
                         expiresAt: parseExpiry(oauth["expires_at"]))
        }
        if let oauth = json["claudeAiOauth"] as? [String: Any],
           let token = oauth["accessToken"] as? String, !token.isEmpty {
            return Creds(accessToken: token, rateLimitTier: oauth["rateLimitTier"] as? String,
                         expiresAt: parseExpiry(oauth["expiresAt"]))
        }
        return nil
    }

    /// Read credentials from ~/.claude/.credentials.json file.
    public static func readCredentialsFile() -> Creds? {
        let path = (realHomeDir as NSString).appendingPathComponent(".claude/.credentials.json")
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return parseCredentialsJSON(data)
    }

    /// The credentials file, unless its token has expired: for reading the
    /// plan tier, which an expired file from an earlier login names wrongly.
    static func readCurrentCredentialsFile() -> Creds? {
        guard let creds = readCredentialsFile(), !creds.isExpired(now: nowProvider()) else { return nil }
        return creds
    }

    /// Read credentials from macOS Keychain (Claude Code's keychain item).
    ///
    /// The sandboxed app cannot access cross-app keychain items without
    /// triggering a macOS authorization dialog. To avoid prompting the
    /// user on every launch, we cache the credentials in the app's own
    /// keychain after the first successful read.
    /// - Parameter bypassCooldown: pass `true` for USER-initiated reads
    ///   (the "Connect Claude Code" buttons) so a cooldown armed by a
    ///   background 401 never blocks an explicit reconnect/re-auth. Background
    ///   refreshers leave it `false`. Since 1.64 (SEN-1) it is also the one
    ///   read outside a refresh that may show macOS's dialog.
    /// - Parameter cacheResult: pass `false` when importing into one account's
    ///   staged editor state. This avoids creating a provider-global cache when
    ///   the user may still cancel the account draft.
    /// - Parameter quietOnly: never let macOS show its dialog, not even for
    ///   the read the dialog is for (an expired copy of a rewritten item).
    ///   `ClaudeSignInRenewal` checks a renewal this way: something CLI Pulse
    ///   started on its own must not end in a dialog. Arms no cooldown, starts
    ///   no renewal, and reads the item even when the copy's date says it is
    ///   unchanged (a rewrite within the same second).
    public static func readKeychainCredentials(
        bypassCooldown: Bool = false,
        cacheResult: Bool = true,
        quietOnly: Bool = false
    ) -> Creds? {
        // 1.64 (SEN-1): what this read reaches the keychain through, taken once,
        // here: a test that swaps one cannot change it under a read already
        // running.
        let gate = keychainDialogGate
        let copyItem = copyKeychainItem
        let readItemDate = keychainItemModified
        // 1.64 (SEN-1): a hold on the item for this whole read. While macOS
        // shows its dialog for the item there is none (`dialogOpen`), and
        // nothing here opens the item again, not even for its date: whether a
        // second request would wait behind the open dialog is not known, and
        // not asking is the point. While the hold lasts no dialog for the item
        // opens, so what is decided here still holds when the item is read.
        let hold = gate.admit(item: claudeCodeItemService)
        defer { hold?.release() }
        let dialogOpen = hold == nil
        // When Claude Code last wrote its item, from the item's attributes,
        // which macOS gives without a dialog. Read before the item itself, so
        // a write landing between the two leaves a date older than the copy
        // (one more read later), never a newer one (a missed write).
        let itemModified = dialogOpen ? nil : readItemDate()

        // 1. The app's own copy (never triggers a prompt), while it can still
        //    be Claude Code's login. It used to be handed out whatever it
        //    held. On the owner's Mac (2026-11-23) the login had expired the
        //    evening before: Claude Code ran only from the desktop app, which
        //    does not renew this item. Every 30 minutes the expired token was
        //    sent, refused (401), the copy cleared and the cooldown re-armed,
        //    and the row could only say "rejected token". After a renewal the
        //    same path sends the copy taken before it until it is refused, then
        //    waits out the cooldown before reading the renewed login.
        var read = ItemRead.mayAsk
        var workingCopy: Creds?
        // 1.64 (SEN-1): quiet: the app and the LoginItem helper keep this copy
        // under one service with no access group, so the one that did not write
        // it would be asked about it (`KeychainHelper.load`). While a dialog for
        // any item is up this finds no copy but one still to be saved, and a
        // background read ends in "needs approval" until it is answered.
        if let cached = loadCopy(),
           let data = cached.data(using: .utf8),
           let creds = parseCredentialsJSON(data) {
            // The provider editor's Connect (`cacheResult: false`) only needs
            // to know this Mac has a Claude Code login; any copy says so, as
            // before. 1.65: the setup card's (`connectKeepingLogin`) keeps what
            // it reads, so a copy that has expired, or that the item has moved
            // on from, must not stand in for asking: the click would show no
            // dialog and change nothing.
            if bypassCooldown, !cacheResult { return creds }
            switch copyStanding(of: creds, itemModified: itemModified) {
            case .current:
                return creds
            case .readQuietly:
                read = .quiet
                if !creds.isExpired(now: nowProvider()) { workingCopy = creds }
            case .readAndMayAsk:
                break
            case .expiredAndUnchanged:
                // `ClaudeSignInRenewal`'s check reads anyway, quietly: Claude
                // Code may have rewritten the item within the same second as
                // the date the copy was kept with.
                if quietOnly { break }
                // Claude Code has not renewed it yet. Reading the item again
                // would only ask macOS (and perhaps the user) for the same
                // expired token; Claude Code's next run rewrites it.
                ClaudeKeychainReadLog.note(.expiredLogin)
                ClaudeSignInRenewal.shared.expiredLoginSeen(
                    expiredToken: ClaudeOAuthBackoffState.fingerprint(forToken: creds.accessToken))
                return nil
            }
        }
        if quietOnly { read = .quiet }

        // 1b. Cross-app read cooldown (v1.30.x — keychain prompt-spam fix).
        // The cross-app read below shows a macOS authorization dialog
        // ("CLIPulseHelper wants to use Claude Code-credentials"). The cache
        // above normally means we prompt once and never again — BUT a recurring
        // OAuth 401 calls clearCachedKeychainCredentials() every refresh, wiping
        // the cache and forcing a re-read here on every ~3-4 min cycle, so the
        // user is prompted forever (and "Always Allow" doesn't stick on macOS 26
        // / when `claude` rewrites the item). When the cache was cleared due to
        // a bad token we install a cooldown: skip the cross-app read (return nil
        // → the resolver falls back to cli-pty/JSONL/web, no prompt) until it
        // expires, capping prompts to ≤1 per cooldown window. See
        // feedback_claude_oauth_keychain_prompt_spam. 1.59: a declined read
        // arms the same cooldown (below), and the cause is noted so the
        // provider row can say which one it is. A quiet read cannot show the
        // dialog, so the cooldown does not hold it back.
        if read == .mayAsk, !bypassCooldown, let cause = activeKeychainReadCooldown() {
            ClaudeKeychainReadLog.note(.onCooldown(cause))
            return nil
        }

        // 1c. 1.64 (SEN-1): macOS's dialog only on a read a person asked for: a
        // refresh they started (`RefreshInteraction.userInitiated`: the Refresh
        // buttons and ⌘R) or the Connect button (`bypassCooldown`, which runs
        // outside any refresh). On 2026-12-01 a timer refresh's read waited 1 h 57 min
        // on a dialog nobody answered, and every refresh after it was skipped. Every
        // other read is quiet and, when macOS would have had to ask, says so. After
        // the cooldown on purpose: a cooldown still holds a background read back, so
        // a refused token is not read again and sent every tick.
        let dialogHeldBack = read == .mayAsk
            && !(bypassCooldown || RefreshInteraction.current == .userInitiated)
        if dialogHeldBack { read = .quiet }
        if dialogOpen {
            if let workingCopy { return workingCopy }
            ClaudeKeychainReadLog.note(.needsApproval)
            return nil
        }

        // 2. Read from Claude Code's keychain (may trigger one-time prompt,
        //    unless quiet)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: claudeCodeItemService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if read == .quiet {
            // 1.64 (SEN-1): for other kinds of item (Touch ID, a passcode). What
            // keeps the access-list dialog away is the mode the item is copied in.
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }
        let answer: (OSStatus, CFTypeRef?)
        if read == .mayAsk {
            // 1.64 (SEN-1): one dialog at a time, read on the gate's own queue;
            // this thread waits a bounded time. An answer after that is kept by
            // `late`, through the same code as one in time. This read's hold
            // becomes the dialog's claim; anyone else holding the item makes
            // it busy.
            let itemQuery = query as CFDictionary
            switch gate.read(
                item: claudeCodeItemService,
                waitingAtMost: bypassCooldown ? KeychainDialogGate.connectWait : KeychainDialogGate.refreshWait,
                converting: hold,
                { copyItem(itemQuery, .open) },
                late: { lateAnswer in
                    _ = ClaudeCredentials.takeItemAnswer(
                        lateAnswer, read: .mayAsk, dialogHeldBack: false, workingCopy: nil,
                        itemModified: itemModified, bypassCooldown: bypassCooldown,
                        cacheResult: cacheResult, quietOnly: false)
                }
            ) {
            case .answered(let inTime):
                answer = inTime
            case .busy, .stillOpen:
                // Another read's dialog is up, another read holds the item, or
                // this one is still waiting for its answer (which `late`
                // keeps). Nobody said no.
                ClaudeKeychainReadLog.note(.needsApproval)
                return nil
            }
        } else {
            answer = copyItem(query as CFDictionary, .quiet)
        }
        return takeItemAnswer(
            answer, read: read, dialogHeldBack: dialogHeldBack, workingCopy: workingCopy,
            itemModified: itemModified, bypassCooldown: bypassCooldown,
            cacheResult: cacheResult, quietOnly: quietOnly)
    }

    /// What a read of the item does with macOS's answer. 1.64 (SEN-1): moved out of
    /// `readKeychainCredentials` so an answer that comes after the read stopped
    /// waiting (`KeychainDialogGate`) is kept exactly as one that came in time.
    /// On that late path nothing is bound: `ClaudeKeychainReadLog.note` notes
    /// nothing and `RefreshInteraction` reads `.background`.
    private static func takeItemAnswer(
        _ answer: (OSStatus, CFTypeRef?), read: ItemRead, dialogHeldBack: Bool,
        workingCopy: Creds?, itemModified: Date?,
        bypassCooldown: Bool, cacheResult: Bool, quietOnly: Bool
    ) -> Creds? {
        let (status, item) = answer
        guard status == errSecSuccess else {
            // The copy, while it lasts, is still a working token. Only a quiet
            // read has one to fall back on.
            if let workingCopy { return workingCopy }
            // 1.64 (SEN-1): macOS would have had to ask and could not: the read
            // was quiet, no dialog could be shown, or one was up already
            // (`KeychainInteraction`).
            // Nobody said no, so no cooldown, whoever started the read.
            // A background read that failed in another way is for a dialog to
            // settle too; only `errSecItemNotFound` says there is no login.
            if status == errSecInteractionNotAllowed || status == KeychainInteraction.deferred
                || (dialogHeldBack && status != errSecItemNotFound) {
                keychainLogger.notice("Claude Code keychain read needs macOS's dialog, which was not shown; status \(status, privacy: .public)")
                ClaudeKeychainReadLog.note(.needsApproval)
                return nil
            }
            if read == .quiet {
                ClaudeKeychainReadLog.note(.status(status))
                return nil
            }
            // 1.59 (59-15 F6): the user said no in macOS's dialog. Without a
            // cooldown every later refresh asked again (`readiness` →
            // `isAvailable` → here), so one "Deny" became a dialog every few
            // minutes. Armed in either process, like the 401 one, because
            // the cooldown is shared through the app group.
            if ClaudeKeychainMiss.isDeclined(status) {
                installKeychainReadCooldown(cause: .declined)
                keychainLogger.notice("Claude Code keychain read declined, status \(status, privacy: .public); not asking again until the cooldown ends")
            }
            ClaudeKeychainReadLog.note(.status(status))
            return nil
        }
        guard let data = item as? Data, let creds = parseCredentialsJSON(data) else {
            if let workingCopy { return workingCopy }
            ClaudeKeychainReadLog.note(.unreadable)
            return nil
        }
        let expired = creds.isExpired(now: nowProvider())
        if expired, let workingCopy {
            // The item now holds an older login than the copy: keep the copy.
            return workingCopy
        }

        // 3. Cache in the app's own keychain so the prompt never recurs, with
        //    the date of the item it copies, and clear any cooldown — a
        //    successful read means we're back to normal.
        var keptWithDate = false
        if cacheResult,
           let jsonStr = String(data: data, encoding: .utf8) {
            keptWithDate = copyLock.withLock {
                let copy = UnsavedCopy(
                    json: jsonStr,
                    dateRecord: itemModified.map { copyDateRecord(itemModified: $0, token: creds.accessToken) })
                let saved = saveCopy(copy)
                // 1.64 (SEN-1): a login a person just allowed must not be lost
                // because the Keychain did not take it: calls that waited behind
                // the dialog may still be in its way, or another dialog is up.
                // Kept, and saved at the next read; asking again would be the
                // alternative. Not an expired one: nothing is lost with it.
                // A login read quietly takes the place of one held this way,
                // which is older, and is not held otherwise.
                let held = read == .mayAsk || unsavedCopy != nil
                unsavedCopy = saved || expired || !held ? nil : copy
                return saved && copy.dateRecord != nil
            }
        }
        clearKeychainReadCooldown()
        // A background read never hands out a token past its expiry: OAuth
        // would refuse it, and the refusal arms the cooldown. The Connect
        // buttons (`bypassCooldown`) still get it: the provider editor's only
        // shows that this Mac has a Claude Code login, and
        // `connectKeepingLogin` says that it has expired.
        if expired, !bypassCooldown {
            ClaudeKeychainReadLog.note(.expiredLogin)
            if !quietOnly {
                ClaudeSignInRenewal.shared.expiredLoginSeen(
                    expiredToken: ClaudeOAuthBackoffState.fingerprint(forToken: creds.accessToken))
            }
            if read == .mayAsk, !keptWithDate {
                // Without the copy and its date, a later refresh may read
                // (and perhaps ask) again for the same expired login. The
                // refused call this replaces armed the cooldown; so does this.
                installKeychainReadCooldown(cause: .rejectedToken)
            }
            return nil
        }
        return creds
    }

    /// How `readKeychainCredentials` reads Claude Code's item: allowing
    /// macOS's dialog, or failing instead of showing it
    /// (`KeychainInteraction.Mode`).
    enum ItemRead: Equatable {
        case mayAsk
        case quiet
    }

    /// What `readKeychainCredentials` does with the app's own copy.
    enum CopyStanding: Equatable {
        /// Use it.
        case current
        /// Read the item without a dialog: it was rewritten since the copy
        /// (or the copy has no date) while the copy still works, so the copy
        /// carries on if macOS would have to ask.
        case readQuietly
        /// The copy has expired, and the item was rewritten since, or there
        /// is no date to tell: the read the dialog is for. The cooldown holds
        /// it back, and an expired login read without a date to keep arms
        /// the cooldown, so it asks at most once per cooldown, as the refused
        /// call it replaces did.
        case readAndMayAsk
        /// The copy has expired and the item is the one it was taken from.
        case expiredAndUnchanged
    }

    /// - Parameter itemModified: the item's modification date now, nil when
    ///   there is no item or its attributes could not be read.
    static func copyStanding(of copy: Creds, itemModified: Date?) -> CopyStanding {
        let expired = copy.isExpired(now: nowProvider())
        guard let current = itemModified.map(wholeSeconds) else {
            // No date to go by: no item, or a locked keychain, where the read
            // finds nothing or cannot ask either, or (1.64, SEN-1) a dialog for
            // the item is open, where nothing reads it.
            return expired ? .readAndMayAsk : .current
        }
        // A copy from a build before this one has no date.
        let recorded = recordedItemDate(forCopyHolding: copy.accessToken)
        if recorded == current {
            return expired ? .expiredAndUnchanged : .current
        }
        return expired ? .readAndMayAsk : .readQuietly
    }

    /// Whole seconds since 1970: the keychain keeps no finer date.
    private static func wholeSeconds(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970.rounded())
    }

    /// The item's date as stored next to the copy, with the fingerprint of
    /// the token it came with. The two are written one after the other, so
    /// two reads in one process can interleave and leave one read's token
    /// beside the other's date; the fingerprint makes such a date count as
    /// none, never as a newer token's.
    static func copyDateRecord(itemModified: Date, token: String) -> String {
        "\(wholeSeconds(itemModified)) \(ClaudeOAuthBackoffState.fingerprint(forToken: token))"
    }

    static func recordedItemDate(forCopyHolding token: String) -> Int? {
        // 1.64 (SEN-1): quiet, as the copy beside it is read; or the one that
        // is still to be saved.
        let unsaved = copyLock.withLock { unsavedCopy }
        guard let record = unsaved.map(\.dateRecord)
            ?? KeychainHelper.load(key: keychainCacheItemModifiedKey, quiet: true) else { return nil }
        let parts = record.split(separator: " ")
        guard parts.count == 2,
              parts[1] == ClaudeOAuthBackoffState.fingerprint(forToken: token) else { return nil }
        return Int(parts[0])
    }

    /// After OAuth refused `token`, read from Claude Code's item: drop the
    /// copy if it is still that token. Returns false when the copy already
    /// holds another one, read after the refused token was sent (by a later
    /// refresh in this process); the refusal says nothing about it, so it
    /// stays, and no cooldown is armed for it.
    ///
    /// 1.64 (SEN-1): false, too, when the copy could not be looked at because a
    /// keychain dialog is up: it may hold a newer login. (A copy macOS would
    /// have to ask about is the other process's, and is dropped as before.)
    static func dropRejectedKeychainCopy(token: String) -> Bool {
        let dropped: KeychainHelper.Write? = copyLock.withLock { () -> KeychainHelper.Write? in
            let held: String?
            if let unsavedCopy {
                held = unsavedCopy.json
            } else {
                switch KeychainHelper.read(key: keychainCacheKey, quiet: true) {
                case .deferred: return nil
                case .value(let json): held = json
                case .absent, .locked, .failed: held = nil
                }
            }
            if let held, let copy = parseCredentialsJSON(Data(held.utf8)), copy.accessToken != token {
                return nil
            }
            unsavedCopy = nil
            return deleteSavedCopy(quiet: true)
        }
        guard let dropped else { return false }
        // The other process's copy: macOS asks, as before, but not under the
        // lock. Not when the delete was only turned away: an open one would
        // wait for the dialog that is up, and could then take a newer copy with
        // it. What is still saved is an expired copy, this token or the other
        // process's copy, and is dropped when it is next refused.
        if dropped != .saved, dropped != .deferred { deleteSavedCopy(quiet: false) }
        return true
    }

    /// Held while the copy and its date are saved, and while a refused token's
    /// copy is checked and dropped, so a refusal in one refresh cannot drop
    /// the copy another refresh in this process has just saved. Only quiet
    /// keychain calls are made under it, so nobody waits for it behind a dialog.
    private static let copyLock = NSLock()

    /// 1.64 (SEN-1): a login read with macOS's dialog allowed that the Keychain
    /// has not taken yet, with its date's record. Used in place of the saved
    /// copy, which is older, and saved at the next read.
    private struct UnsavedCopy {
        let json: String
        let dateRecord: String?
    }
    /// Under `copyLock`.
    nonisolated(unsafe) private static var unsavedCopy: UnsavedCopy?

    /// Quiet, as the copy is read: an update of the other process's item would
    /// ask about it (`KeychainHelper.save`). Under `copyLock`.
    private static func saveCopy(_ copy: UnsavedCopy) -> Bool {
        let copySaved = KeychainHelper.save(key: keychainCacheKey, value: copy.json, quiet: true)
        guard let dateRecord = copy.dateRecord else {
            KeychainHelper.delete(key: keychainCacheItemModifiedKey, quiet: true)
            return copySaved
        }
        return KeychainHelper.save(key: keychainCacheItemModifiedKey, value: dateRecord, quiet: true) && copySaved
    }

    /// The app's copy of Claude Code's login: the one still to be saved, which
    /// is tried again here, or the saved one. Never a dialog.
    private static func loadCopy() -> String? {
        let unsaved: String? = copyLock.withLock {
            guard let copy = unsavedCopy else { return nil }
            if saveCopy(copy) { unsavedCopy = nil }
            return copy.json
        }
        return unsaved ?? KeychainHelper.load(key: keychainCacheKey, quiet: true)
    }

    /// Both items are tried. `.deferred` when either was turned away, else what
    /// the first that is still there came to.
    @discardableResult
    private static func deleteSavedCopy(quiet: Bool) -> KeychainHelper.Write {
        let copy = KeychainHelper.remove(key: keychainCacheKey, quiet: quiet)
        let date = KeychainHelper.remove(key: keychainCacheItemModifiedKey, quiet: quiet)
        if copy == .deferred || date == .deferred { return .deferred }
        return copy == .saved ? date : copy
    }

    /// When Claude Code last wrote its keychain item, read from the item's
    /// attributes only. Never shows a dialog: attributes are not behind the
    /// item's access list, and the read is quiet (`KeychainInteraction`).
    /// nil when there is no item or the answer is anything else. Called only
    /// from `readKeychainCredentials`, so Settings › Privacy's switches cover
    /// it as they cover the read. Tests replace it.
    static var keychainItemModified: () -> Date? = {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ClaudeCredentials.claudeCodeItemService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        var item: CFTypeRef?
        guard KeychainInteraction.shared.copyMatching(query as CFDictionary, &item, mode: .quiet) == errSecSuccess,
              let attributes = item as? [String: Any] else { return nil }
        return attributes[kSecAttrModificationDate as String] as? Date
    }

    /// v1.55: the read every background lookup uses. It asks Settings ›
    /// Privacy's switches, as this process follows them
    /// (`PrivacySettings.skipsClaudeKeychainOnItsOwn`: the app's own switches
    /// in the app, the app's copy in the LoginItem helper), and returns nil
    /// without reading anything while either says skip.
    ///
    /// 1.64 (SEN-1): background reads are quiet. Only a refresh the user
    /// started (`RefreshInteraction.userInitiated`) lets this read show
    /// macOS's dialog, through `KeychainDialogGate`.
    ///
    /// Callers: the OAuth token resolver and the rate-limit tier lookups of the
    /// OAuth and CLI strategies. The only direct callers of
    /// `readKeychainCredentials` are the "Connect Claude Code" buttons (the
    /// provider editor's, and `connectKeepingLogin`), because the user just
    /// asked for exactly that read.
    /// `ClaudeKeychainGateReferenceTests` fails on any other direct caller, and
    /// `HelperPrivacyInputsTests` checks that `reader` is never called under a
    /// switch.
    /// - Parameters:
    ///   - privacy: the switches to ask. Tests pass their own.
    ///   - reader: the read itself. Tests pass one that counts its calls.
    public static func readKeychainCredentialsIfAllowed(
        privacy: PrivacySettings = .shared,
        reader: () -> Creds? = { ClaudeCredentials.readKeychainCredentials() }
    ) -> Creds? {
        guard !privacy.skipsClaudeKeychainOnItsOwn else { return nil }
        return reader()
    }

    /// 1.65 (A3): what a click on "Connect Claude Code" outside the provider
    /// editor came to.
    public enum LoginAnswer: Equatable, Sendable {
        /// Read, and the app keeps its copy.
        case allowed
        /// Deny or Cancel. The cooldown is armed, as after any other.
        case declined
        /// Nobody answered in time, or another dialog of the app is open. An
        /// answer that comes later is still kept.
        case waiting
        /// There is a login, and it is past its date.
        case expired
        case notFound
    }

    /// How long Connect goes on trying while a quiet read has the item. That
    /// takes milliseconds, and "macOS still has a dialog open" would be false.
    /// Shorter than `KeychainDialogGate.connectWait`, so that a dialog nobody
    /// answered in time is not followed by a second one. Tests set it.
    static var connectRetryWindow: TimeInterval = 2

    /// 1.65 (A3): one dialog at most, through the gate, and the login is kept,
    /// so the background refresh after it reads without asking. Asks no
    /// Settings › Privacy switch: `MacSetupController.connectClaude` does, and
    /// is its only caller (`ClaudeKeychainGateReferenceTests`). Waits for the
    /// person's answer: never on the main thread.
    static func connectKeepingLogin() -> LoginAnswer {
        let gate = keychainDialogGate
        let triesUntil = DispatchTime.now().uptimeNanoseconds + UInt64(connectRetryWindow * 1_000_000_000)
        while true {
            let log = ClaudeKeychainReadLog()
            let creds = ClaudeKeychainReadLog.$current.withValue(log) {
                readKeychainCredentials(bypassCooldown: true)
            }
            if let creds { return creds.isExpired(now: nowProvider()) ? .expired : .allowed }
            switch log.miss {
            case .needsApproval?:
                // A look at the gate says whether to try again, nothing more:
                // the next try takes its own hold.
                guard !gate.isBusy, !KeychainInteraction.shared.isDialogUp,
                      DispatchTime.now().uptimeNanoseconds < triesUntil
                else { return .waiting }
                Thread.sleep(forTimeInterval: 0.05)
            case .expiredLogin?:
                return .expired
            case .status(let status)? where ClaudeKeychainMiss.isDeclined(status):
                return .declined
            default:
                return .notFound
            }
        }
    }

    /// `readKeychainCredentialsIfAllowed`, but the item is read only without
    /// a dialog (`quietOnly`). For `ClaudeSignInRenewal`, which checks that
    /// Claude Code renewed its login: something CLI Pulse started on its own
    /// must not end in a dialog.
    static func readKeychainCredentialsQuietlyIfAllowed(
        privacy: PrivacySettings = .shared
    ) -> Creds? {
        guard !privacy.skipsClaudeKeychainOnItsOwn else { return nil }
        return readKeychainCredentials(quietOnly: true)
    }

    /// The item's modification date (attributes only, never a dialog), behind
    /// the same switches as the read. For `ClaudeSignInRenewal`, which watches
    /// it for Claude Code's rewrite.
    static func keychainItemModifiedIfAllowed(
        privacy: PrivacySettings = .shared
    ) -> Date? {
        guard !privacy.skipsClaudeKeychainOnItsOwn else { return nil }
        let readItemDate = keychainItemModified
        // 1.64 (SEN-1): under a hold, as in `readKeychainCredentials`; none while the item's dialog is open.
        guard let hold = keychainDialogGate.admit(item: claudeCodeItemService) else { return nil }
        defer { hold.release() }
        return readItemDate()
    }

    /// Clear the cached Claude Code credentials (cache-only — does NOT arm the
    /// cooldown). 1.64 (SEN-1): used when the last account that may use this
    /// Mac's Claude Code login is removed (`AppState.removeProviderAccount`).
    /// The OAuth-401 path is `dropRejectedKeychainCopy`; the Settings
    /// "Disconnect" button leaves the copy. May ask, and then waits for the
    /// answer: not for the main thread.
    public static func clearCachedKeychainCredentials() {
        copyLock.withLock { unsavedCopy = nil }
        deleteSavedCopy(quiet: false)
    }

    // MARK: - Cross-app keychain read cooldown (prompt-spam guard)

    /// How long to suppress cross-app `Claude Code-credentials` reads after a
    /// bad-token cache clear. 30 min: long enough to stop per-cycle prompts
    /// (~3-4 min refresh), short enough that a genuine re-auth recovers soon.
    static var keychainReadCooldownInterval: TimeInterval = 30 * 60

    /// Injectable clock for tests.
    static var nowProvider: () -> Date = { Date() }

    // W4: `cli_pulse_`-prefixed so it falls inside UnsandboxedDataMigration's
    // allowlist. The primary store is the app-group suite (which doesn't move on
    // unsandbox), but `cooldownDefaults` falls back to `.standard` if the suite
    // ever fails to initialise; without the prefix that fallback value would be
    // stranded on the DEVID unsandbox transition, falsifying the migration's
    // "every app-owned standard-defaults key is prefixed" invariant. (Renaming
    // orphans any old value once — a benign 30-min anti-prompt-spam timestamp.)
    // internal (not private) so a migration-allowlist guard test can assert the
    // prefix contract directly against the real constant.
    static let keychainReadCooldownKey = "cli_pulse_claude_keychain_read_cooldown_until"

    /// Cooldown state lives in the app-group defaults (NOT the per-app
    /// keychain) so it is SHARED between the main app and the CLIPulseHelper
    /// LoginItem — both read the cross-app item, so a 401 observed in either
    /// process must suppress the read in both. Defaults to the app group;
    /// tests inject a throwaway suite.
    static var cooldownDefaults: UserDefaults =
        UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard

    /// 1.59: why the cooldown was armed (`ClaudeKeychainCooldownCause`), next
    /// to its end time. Prefixed for the same reason as the key above.
    static let keychainReadCooldownCauseKey = "cli_pulse_claude_keychain_read_cooldown_cause"

    /// - Parameter cause: `.rejectedToken` for the OAuth 401 path (the
    ///   default, which is what every caller before 1.59 meant), `.declined`
    ///   when the user said no in macOS's dialog.
    static func installKeychainReadCooldown(cause: ClaudeKeychainCooldownCause = .rejectedToken) {
        let until = nowProvider().addingTimeInterval(keychainReadCooldownInterval)
        cooldownDefaults.set(until.timeIntervalSince1970, forKey: keychainReadCooldownKey)
        cooldownDefaults.set(cause.rawValue, forKey: keychainReadCooldownCauseKey)
    }

    static func clearKeychainReadCooldown() {
        cooldownDefaults.removeObject(forKey: keychainReadCooldownKey)
        cooldownDefaults.removeObject(forKey: keychainReadCooldownCauseKey)
    }

    /// True while a cooldown (a bad-token clear, or since 1.59 a declined
    /// dialog) is still active.
    static func isKeychainReadOnCooldown() -> Bool {
        activeKeychainReadCooldown() != nil
    }

    /// Why the cooldown is active, or nil when it is not. A cooldown with no
    /// cause recorded (armed before 1.59) is a rejected token: that was the
    /// only thing that armed one.
    static func activeKeychainReadCooldown() -> ClaudeKeychainCooldownCause? {
        let epoch = cooldownDefaults.double(forKey: keychainReadCooldownKey)
        guard epoch > 0 else { return nil }
        if nowProvider().timeIntervalSince1970 >= epoch {
            // Expired — clean it up so the next read attempts the cross-app
            // keychain once more.
            clearKeychainReadCooldown()
            return nil
        }
        return cooldownDefaults.string(forKey: keychainReadCooldownCauseKey)
            .flatMap(ClaudeKeychainCooldownCause.init(rawValue:)) ?? .rejectedToken
    }

    /// The cross-app read itself, in the mode it is given, with the item it
    /// returned. Tests replace it, or put a fake keychain below it
    /// (`KeychainInteraction`). 1.64 (SEN-1): should a test's worker reach it
    /// after either was put back, it reads nothing (`KeychainTestBoundary`).
    static var copyKeychainItem: (CFDictionary, KeychainInteraction.Mode) -> (OSStatus, CFTypeRef?) = { query, mode in
        var item: CFTypeRef?
        let status = KeychainInteraction.shared.copyMatching(query, &item, mode: mode)
        return (status, item)
    }

    /// 1.64 (SEN-1): the gate every read that may show macOS's dialog goes
    /// through (`KeychainDialogGate`). Tests give each test its own.
    static var keychainDialogGate = KeychainDialogGate.shared

    /// The background lookup the token resolver makes: the guarded read
    /// (`readKeychainCredentialsIfAllowed`), and, when it found no token, why.
    /// The read notes its status in a `ClaudeKeychainReadLog` bound here;
    /// nothing noted means the guard did not read, so a Settings › Privacy
    /// switch (or, in the LoginItem helper, no copy of them yet) said skip.
    static func readKeychainForTokenResolver(
        privacy: PrivacySettings = .shared
    ) -> ClaudeKeychainLookup {
        let log = ClaudeKeychainReadLog()
        let creds = ClaudeKeychainReadLog.$current.withValue(log) {
            readKeychainCredentialsIfAllowed(privacy: privacy)
        }
        if let creds { return .found(creds) }
        if let miss = log.miss { return .missing(miss) }
        let access = privacy.claudeKeychainAccess
        return .missing(access.skips ? .skipped(access) : .unreadable)
    }

    /// Peek at the app's own keychain cache without ever triggering a
    /// cross-app prompt. Used by UI to show "Connected" status without
    /// side effects. Returns nil if no cached credentials exist.
    public static func readCachedKeychainCredentials() -> Creds? {
        // 1.64 (SEN-1): quiet, as `readKeychainCredentials` reads it.
        guard let cached = loadCopy(),
              let data = cached.data(using: .utf8),
              let creds = parseCredentialsJSON(data) else { return nil }
        return creds
    }

    /// Claude Code's keychain item. Spelled once: `ClaudeKeychainGateReferenceTests`
    /// checks that nothing else in the app names it.
    private static let claudeCodeItemService = "Claude Code-credentials"

    private static let keychainCacheKey = "claude-code-creds-cache"
    /// The item's modification date when the copy above was taken
    /// (`copyDateRecord`). Kept next to the copy, in the same store, so each
    /// process keeps its own pair.
    private static let keychainCacheItemModifiedKey = "claude-code-creds-cache-item-modified"

    private static let keychainLogger = Logger(subsystem: "com.clipulse", category: "ClaudeCredentials")

    enum TokenSource: Equatable {
        case accountConfig
        case sharedEnvironment
        case sharedCredentialsFile
        case sharedKeychain
        case none
    }

    struct ResolvedToken {
        let token: String
        let tier: String?
        let source: TokenSource
        /// 1.59: why there is no token; nil when there is one. Read by
        /// `ClaudeCollector.readiness` (through `ClaudeTokenResolutionLog`),
        /// which used to say "Not set up" for every one of these.
        var absence: ClaudeTokenAbsence? = nil
    }

    /// - Parameters:
    ///   - environment, credentialsFile, keychain: the three machine-wide
    ///     sources, in the order they are tried. Tests pass their own, so
    ///     what this machine has never decides a result.
    ///   - now: what "expired" is measured against (the credentials file's).
    static func resolveTokenDetails(
        config: ProviderConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        credentialsFile: () -> Creds? = { ClaudeCredentials.readCredentialsFile() },
        keychain: () -> ClaudeKeychainLookup = { ClaudeCredentials.readKeychainForTokenResolver() },
        now: Date = Date()
    ) -> ResolvedToken {
        let resolved = resolveTokenFromSources(
            config: config,
            environment: environment,
            credentialsFile: credentialsFile,
            keychain: keychain,
            now: now
        )
        if let absence = resolved.absence {
            ClaudeTokenResolutionLog.note(absence)
        }
        return resolved
    }

    private static func resolveTokenFromSources(
        config: ProviderConfig,
        environment: [String: String],
        credentialsFile: () -> Creds?,
        keychain: () -> ClaudeKeychainLookup,
        now: Date
    ) -> ResolvedToken {
        // Explicitly connected tokens are copied into this account's
        // ProviderConfig Keychain slot. They always win over machine-global
        // compatibility sources.
        if let configKey = config.apiKey,
           configKey.hasPrefix("sk-ant-oat") {
            return ResolvedToken(
                token: configKey,
                tier: nil,
                source: .accountConfig
            )
        }

        if config.sharedCredentialFallbackDisabled == true {
            return ResolvedToken(
                token: "",
                tier: nil,
                source: .none,
                absence: .fallbackDisabled
            )
        }

        // Environment variables, ~/.claude, and the Claude Code keychain item
        // identify one machine-global login. Only one local account may use
        // those sources, otherwise duplicate configs report the same quota.
        guard ProviderSharedCredentialOwner.claim(
            kind: .claude,
            accountID: config.accountID
        ) else {
            return ResolvedToken(
                token: "",
                tier: nil,
                source: .none,
                absence: .sharedLoginNotClaimed
            )
        }

        // Check environment variables: app-specific first, then Claude Code's own
        for envKey in ["CODEXBAR_CLAUDE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"] {
            if let envToken = environment[envKey],
               !envToken.isEmpty, envToken.hasPrefix("sk-ant-oat") {
                return ResolvedToken(
                    token: envToken,
                    tier: nil,
                    source: .sharedEnvironment
                )
            }
        }
        // `~/.claude/.credentials.json` first, unless its token has expired.
        // Claude Code on macOS keeps its login in the keychain and does not
        // refresh this file, so one left from an earlier login stays expired
        // for good. Taken first regardless, it shadowed the keychain: every
        // OAuth call was refused and the card fell back to other sources,
        // whose weekly figure was far from Claude's own (owner, 2026-11-21,
        // with a file months past its expiry). An expired file is now the
        // last resort, used only when the keychain has nothing, as CodexBar's
        // `ClaudeOAuthCredentials.load` does. (Should the expired file hold
        // the current login and the keychain an older one, the keychain's
        // account is shown; nothing here can tell the two apart.)
        let fileCreds = credentialsFile()
        if let fileCreds, !fileCreds.isExpired(now: now) {
            return ResolvedToken(
                token: fileCreds.accessToken,
                tier: fileCreds.rateLimitTier,
                source: .sharedCredentialsFile
            )
        }
        switch keychain() {
        case .found(let keychainCreds):
            return ResolvedToken(
                token: keychainCreds.accessToken,
                tier: keychainCreds.rateLimitTier,
                source: .sharedKeychain
            )
        case .missing(let miss):
            if let fileCreds {
                // Expired, but the only token there is: the same answer as
                // before this check existed.
                return ResolvedToken(
                    token: fileCreds.accessToken,
                    tier: fileCreds.rateLimitTier,
                    source: .sharedCredentialsFile
                )
            }
            return ResolvedToken(
                token: "",
                tier: nil,
                source: .none,
                absence: .keychain(miss)
            )
        }
    }

    /// Resolve an OAuth token from all available sources.
    public static func resolveToken(
        config: ProviderConfig
    ) -> (token: String, tier: String?) {
        let resolved = resolveTokenDetails(config: config)
        return (resolved.token, resolved.tier)
    }

    /// Strip ANSI escape codes from text.
    /// Cursor-movement sequences (like ESC[1C used by TUI between words) become spaces
    /// so that "Quick[1Csafety[1Ccheck" → "Quick safety check" instead of "Quicksafetycheck".
    public static func stripANSI(_ text: String) -> String {
        // First replace cursor-movement sequences with spaces (ESC[nC = cursor forward)
        var result = text
        if let cursorFwd = try? NSRegularExpression(pattern: "\\x1B\\[\\d*C") {
            result = cursorFwd.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: " ")
        }
        // Then strip remaining ANSI escape sequences
        if let ansi = try? NSRegularExpression(pattern: "\\x1B\\[[0-?]*[ -/]*[@-~]") {
            result = ansi.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        }
        // Also strip OSC sequences (ESC]...BEL)
        if let osc = try? NSRegularExpression(pattern: "\\x1B\\][^\\x07]*\\x07") {
            result = osc.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        }
        return result
    }
}

// MARK: - Error types

public enum ClaudeStrategyError: LocalizedError, Sendable {
    case noToken
    case httpError(status: Int, provider: String)
    case parseFailed(String)
    case noBinary
    case noSessionKey
    case unauthorized
    case timedOut
    case processExited
    /// OAuth strategy was skipped because a recent 429 is still in
    /// the cooldown window. `remaining` is the seconds left in the
    /// current backoff window. Always `shouldFallback == true` so
    /// the resolver immediately moves to the next strategy without
    /// hitting the network. Distinct from `httpError(429, _)` so the
    /// resolver log clearly shows "skipped pre-emptively" vs "hit
    /// 429 just now".
    case rateLimitBackoff(remaining: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .noToken: return L10n.providerConfig.errorClaudeNoToken
        case .httpError(let s, _): return L10n.providerConfig.errorClaudeHttpStatus(s)
        case .parseFailed(let m): return L10n.providerConfig.errorClaudeParseFailed(m)
        case .noBinary: return L10n.providerConfig.errorClaudeNoBinary
        case .noSessionKey: return L10n.providerConfig.errorClaudeNoSessionKey
        case .unauthorized: return L10n.providerConfig.errorClaudeUnauthorized
        case .timedOut: return L10n.providerConfig.errorClaudeTimedOut
        case .processExited: return L10n.providerConfig.errorClaudeProcessExited
        case .rateLimitBackoff(let remaining):
            // Round to whole minutes for the user-visible log line —
            // sub-minute precision adds nothing for "we're sitting out
            // a rate-limit window" diagnostics.
            let mins = Int(ceil(remaining / 60))
            return L10n.providerConfig.errorClaudeRateLimitBackoff(mins)
        }
    }

    /// Whether this error should trigger fallback to the next strategy.
    public var shouldFallback: Bool {
        switch self {
        case .httpError(let status, _):
            return status == 429 || status == 401 || status == 403
        case .noToken, .noBinary, .noSessionKey, .unauthorized, .timedOut, .processExited:
            return true
        case .parseFailed:
            return true
        case .rateLimitBackoff:
            // The whole point: skip OAuth pre-emptively, fall through
            // to the next strategy.
            return true
        }
    }
}
#endif

/// The two Claude status lines that are hints rather than numbers, written as fixed
/// English. `status_text` is data: collectors run in the Login Item helper as well as
/// the app, it crosses the App Group, and it is uploaded for other devices. Localizing
/// it here made its language whichever process produced it, not the reader's.
/// `L10n.providers.localizedStatusText` translates these at render time, and
/// `ClaudeStatusSentinelTests` pins them to the English catalogue.
public enum ClaudeStatusSentinel {
    public static func signedInConnect(_ email: String) -> String {
        "Signed in as \(email) — Connect Claude Code in Settings"
    }
    public static let quotaUnavailable = "Claude quota unavailable — Connect in Settings → Claude"

    static let signedInPrefix = "Signed in as "
    static let signedInSuffix = " — Connect Claude Code in Settings"
}
