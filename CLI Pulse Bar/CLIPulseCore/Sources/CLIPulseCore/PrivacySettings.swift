import Foundation
#if canImport(Combine)
import Combine
#endif

/// v1.19.1 — runtime privacy preferences. Two-tier toggle:
///
/// - `skipClaudeKeychain` — when true, every cross-app Claude Code
///   keychain read is bypassed (`ClaudeCredentials
///   .readKeychainCredentialsIfAllowed()`, which asks
///   `skipsClaudeKeychainOnItsOwn`). User-initiated reads from the
///   Provider Config "Connect Claude Code" button are intentionally
///   NOT guarded — explicit user action overrides this preference. The
///   button of the same name in "Finish setup" (1.65) follows it.
///
/// - `localOnlyMode` — master toggle ("Strict privacy mode"). When on,
///   forces `skipClaudeKeychain` to true, and (v1.55) CLI Pulse reads no
///   other app's secrets on its own: not Zed's keychain item, and not a
///   browser's cookies or its "Safe Storage" keychain item, even for a
///   provider set to read cookies automatically
///   (`skipsOtherAppsSecretsOnItsOwn`). The Companion CLI follows it for
///   its claude.ai browser-cookie fallback (`helper/privacy_switches.py`).
///   UI disables the per-toggle when master is active.
///
/// Defaults: both OFF (preserves pre-1.19.1 behaviour for users who
/// already accepted the keychain prompt + populated the cache). This
/// is opt-in.
///
/// Motivation: macOS 26.x Keychain Agent rejects valid login passwords
/// in cross-app ACL grants on the user's Mac (see
/// `feedback_keychain_agent_bug_macos26` memory). Users must be able
/// to escape the buggy dialog without losing all telemetry.
public final class PrivacySettings: ObservableObject {
    public static let shared = PrivacySettings()

    private enum Keys {
        static let skipClaudeKeychain = "privacy.skipClaudeKeychain"
        static let localOnlyMode = "privacy.localOnlyMode"
        // v1.34 R1d: managed-session safety toggle (co-located here for the same
        // didSet→defaults plumbing). The `privacy.` namespace is in the
        // UnsandboxedDataMigration allowlist, so it survives the MAS→DEVID move.
        static let blockClaudeOnOutdatedHelper = "privacy.blockClaudeOnOutdatedHelper"
        // v1.45: shared with UserDefaultsAnonymousTelemetryStore, which reads
        // the same keys without importing this type (it must work before any
        // UI exists). AnonymousTelemetryMigrationAllowlistTests pins them
        // together, so a rename here fails there rather than silently
        // detaching the switch from what it switches.
        static let anonymousTelemetryEnabled = UserDefaultsAnonymousTelemetryStore.enabledKey
        // 2026-11-24: the app's own, never copied to the helpers: only the
        // app starts Claude Code (`ClaudeSignInRenewal`).
        static let renewClaudeCodeSignIn = "privacy.renewClaudeCodeSignIn"
        // 1.66: the app's own, like the one above (`SessionDigestFeed`).
        static let sessionNotebook = "privacy.sessionNotebook"
    }

    @Published public var skipClaudeKeychain: Bool {
        didSet {
            defaults.set(skipClaudeKeychain, forKey: Keys.skipClaudeKeychain)
            writeHelperMirror()
        }
    }

    @Published public var localOnlyMode: Bool {
        didSet {
            defaults.set(localOnlyMode, forKey: Keys.localOnlyMode)
            if localOnlyMode && !skipClaudeKeychain {
                skipClaudeKeychain = true
            }
            writeHelperMirror()
        }
    }

    /// v1.34 R1d: when ON, the app HARD-BLOCKS starting a managed Claude session
    /// whenever the helper owning the socket is below the OAuth-injection floor
    /// (which would silently run Claude on the API, not the user's Max/Pro
    /// plan). Default OFF = warn-only: the session is allowed but a prominent
    /// banner tells the user to update the helper.
    @Published public var blockClaudeOnOutdatedHelper: Bool {
        didSet {
            defaults.set(blockClaudeOnOutdatedHelper, forKey: Keys.blockClaudeOnOutdatedHelper)
        }
    }

    /// v1.45 — anonymous install telemetry. Two facts, no account, no PII:
    /// the app ran for the first time, and it later found a CLI and had a
    /// number to show. See `AnonymousInstallTelemetry`.
    ///
    /// Defaults ON, which is only defensible because first launch discloses it
    /// before anything is sent. `localOnlyMode` overrides it regardless — that
    /// check lives in the telemetry store so it also applies to code paths that
    /// never construct this object.
    @Published public var anonymousTelemetryEnabled: Bool {
        didSet {
            defaults.set(anonymousTelemetryEnabled, forKey: Keys.anonymousTelemetryEnabled)
        }
    }

    /// 2026-11-24 (Developer ID build): when Claude Code's sign-in in its
    /// keychain item has expired, start Claude Code briefly so it renews it
    /// (`ClaudeSignInRenewal`). Off unless turned on: CLI Pulse would be
    /// starting another app's program on its own, which may ask macOS for
    /// keychain access. Takes effect only while the Claude keychain switches
    /// allow reading the item (`renewsClaudeCodeSignIn`).
    @Published public var renewClaudeCodeSignIn: Bool {
        didSet {
            defaults.set(renewClaudeCodeSignIn, forKey: Keys.renewClaudeCodeSignIn)
        }
    }

    /// 1.66: the session notebook. While on, and while CLI Pulse may read this
    /// Mac's logs, the app keeps an index of the recent Claude Code and Codex
    /// sessions from their logs, on this Mac only (`SessionDigestFeed`). Off
    /// unless turned on; turned off, the index is deleted. The user's own
    /// notes stay (`SessionNotebookStore`).
    @Published public var sessionNotebook: Bool {
        didSet {
            defaults.set(sessionNotebook, forKey: Keys.sessionNotebook)
        }
    }

    /// Whether `ClaudeSignInRenewal` may start Claude Code: the switch is on,
    /// and neither Strict privacy mode nor "Skip Claude Code keychain access"
    /// keeps CLI Pulse away from the item.
    public var renewsClaudeCodeSignIn: Bool {
        renewClaudeCodeSignIn && !skipsClaudeKeychainOnItsOwn
    }

    /// True when `localOnlyMode` is already suppressing telemetry, so the UI can
    /// show the switch as inactive instead of letting someone toggle a control
    /// that does nothing.
    public var telemetrySuppressedByLocalOnly: Bool { localOnlyMode }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedLocalOnly = defaults.bool(forKey: Keys.localOnlyMode)
        let storedSpecific = defaults.bool(forKey: Keys.skipClaudeKeychain)
        self.localOnlyMode = storedLocalOnly
        self.skipClaudeKeychain = storedLocalOnly || storedSpecific
        self.blockClaudeOnOutdatedHelper = defaults.bool(forKey: Keys.blockClaudeOnOutdatedHelper)
        // Absent means on. Reading it through `object(forKey:)` first keeps
        // `bool(forKey:)`'s false-for-missing from reading as an opt-out.
        self.anonymousTelemetryEnabled =
            (defaults.object(forKey: Keys.anonymousTelemetryEnabled) as? Bool) ?? true
        self.renewClaudeCodeSignIn = defaults.bool(forKey: Keys.renewClaudeCodeSignIn)
        self.sessionNotebook = defaults.bool(forKey: Keys.sessionNotebook)
    }

    // MARK: - The helpers (v1.55)

    /// The app group the app copies the two Claude keychain switches into for
    /// the helpers (`HelperPrivacyInputs`), and how it tells them. Nil until
    /// `mirrorForHelpers` is called, which only the app's launch does.
    private var helperMirror: (defaults: UserDefaults, notify: (() -> Void)?)?

    /// In the app: copy both switches to `helperDefaults` now, and again
    /// whenever either changes, calling `notify` when the copy changed.
    ///
    /// The helpers cannot read this object's defaults, so without the copy the
    /// LoginItem helper read Claude Code's keychain item every cycle whatever
    /// the switches said, and so did the Companion CLI.
    public func mirrorForHelpers(to helperDefaults: UserDefaults, notify: (() -> Void)? = nil) {
        helperMirror = (helperDefaults, notify)
        writeHelperMirror()
    }

    #if os(macOS)
    /// `mirrorForHelpers(to:)` for the app's launch, where this runtime
    /// registers a helper at all: a QA or quarantined runtime writes nothing
    /// to the helpers' app group (`QARuntimeSideEffectPolicyTests`), the same
    /// rule as the provider configs' and the local-scan answer's copies.
    ///
    /// It also removes the LoginItem helper's last report and asks the running
    /// helper for a new one (`requestReport`), so Settings › Privacy confirms
    /// only what a helper running since this launch said. A helper from before
    /// 1.55 never answers, and then Settings says so.
    public func mirrorForHelpers(
        in runtime: CLIPulseRuntimeEnvironment,
        helperDefaults: @autoclosure () -> UserDefaults? = UserDefaults(suiteName: HelperIPC.suiteName),
        notify: (() -> Void)? = { HelperInputs.postDidChange() },
        requestReport: (() -> Void)? = { HelperInputs.postReportRequest() }
    ) {
        guard runtime.capabilities.allowsHelperRegistration,
              let helperDefaults = helperDefaults()
        else { return }
        HelperPrivacyInputs.clearHelperReport(helperDefaults)
        mirrorForHelpers(to: helperDefaults, notify: notify)
        requestReport?()
    }
    #endif

    private func writeHelperMirror() {
        guard let helperMirror else { return }
        let inputs = HelperPrivacyInputs(
            skipClaudeKeychain: skipClaudeKeychain,
            localOnlyMode: localOnlyMode
        )
        if HelperPrivacyInputs.mirror(inputs, to: helperMirror.defaults) {
            helperMirror.notify?()
        }
    }

    /// Set in the LoginItem helper (`followAppCopy`): the app group holding
    /// the app's copy. Read on collector threads, hence the lock.
    private var appCopy: UserDefaults?
    /// Whether `followAppCopy` was called, even with no suite to read.
    private var followsAppCopy = false
    private let appCopyLock = NSLock()

    /// In a process that is not the app (the LoginItem helper): take the two
    /// Claude keychain switches from the app's copy (`HelperPrivacyInputs`),
    /// read afresh at every decision, instead of from this process's own
    /// defaults, which the app never writes. With no copy there, or no suite
    /// to read, the item is skipped until the app says
    /// (`ClaudeKeychainAccess.skippedAwaitingApp`).
    public func followAppCopy(in helperDefaults: UserDefaults?) {
        appCopyLock.withLock {
            appCopy = helperDefaults
            followsAppCopy = true
        }
    }

    /// What this process does with Claude Code's keychain item when nobody
    /// has just asked it to read it. In the app: the switches above. In the
    /// LoginItem helper: the app's copy of them.
    public var claudeKeychainAccess: ClaudeKeychainAccess {
        let (follows, source) = appCopyLock.withLock { (followsAppCopy, appCopy) }
        if follows {
            return ClaudeKeychainAccess.decide(source.flatMap(HelperPrivacyInputs.load))
        }
        return ClaudeKeychainAccess.decide(
            HelperPrivacyInputs(skipClaudeKeychain: skipClaudeKeychain, localOnlyMode: localOnlyMode)
        )
    }

    /// Asked by every background read of Claude Code's keychain item, all of
    /// which go through `ClaudeCredentials.readKeychainCredentialsIfAllowed`:
    /// the OAuth token resolver, and the rate-limit tier lookups of the OAuth
    /// and CLI strategies. Only the two "Connect Claude Code" buttons use the
    /// raw read, because the user just asked for exactly that read: the provider
    /// editor's whatever the switches say, the one in "Finish setup" after
    /// asking them (`MacSetupController.connectClaude`).
    /// `ClaudeKeychainGateReferenceTests` fails when anything else calls the raw
    /// read.
    public var skipsClaudeKeychainOnItsOwn: Bool {
        claudeKeychainAccess.skips
    }

    /// Strict privacy mode for the other apps' secrets that the Claude
    /// keychain switches do not name (v1.55): Zed's keychain item
    /// (`ZedCollector`, direct-download build), and the browser-cookie import
    /// for a provider set to read cookies automatically (`CookieResolver`),
    /// which opens a browser's cookie store and reads its "Safe Storage"
    /// keychain item. True means skip them. Strict privacy mode means CLI
    /// Pulse reads no other app's secrets on its own, and the Settings hint
    /// says so.
    ///
    /// In the app: `localOnlyMode`. In the LoginItem helper (`followAppCopy`):
    /// the app's copy of it, read afresh, and skip until the app has written
    /// one, as `claudeKeychainAccess` does.
    ///
    /// Not covered, and the hint says so too: the sign-in files AI CLIs keep
    /// in the home folder (`~/.codex/auth.json`, `~/.claude/.credentials.json`,
    /// `~/.gemini/oauth_creds.json`), read for their quota.
    public var skipsOtherAppsSecretsOnItsOwn: Bool {
        let (follows, source) = appCopyLock.withLock { (followsAppCopy, appCopy) }
        if follows {
            return source.flatMap(HelperPrivacyInputs.load)?.localOnlyMode ?? true
        }
        return localOnlyMode
    }
}
