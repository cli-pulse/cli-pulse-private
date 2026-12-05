#if os(macOS)
import Security
import XCTest
@testable import CLIPulseCore

/// 1.59 (59-15 F2 + F6): Claude says why it is not ready, and a declined
/// keychain dialog is not asked again every refresh.
///
/// Before, every empty token was `.notReady(.unknown)` ("Not set up — Open
/// Settings to connect this provider"), and in the field every device that
/// reported Claude said `not_ready_unknown`, including those where Codex was
/// `ok`. Each row of the mapping is pinned here with its own fixture, through
/// injected sources: no test reads this Mac's environment, its
/// `~/.claude/.credentials.json`, or Claude Code's real keychain item (a test
/// binary is not in the item's access list, so macOS would show a dialog
/// nobody answers and the suite would hang).
final class ClaudeNotReadyReasonTests: XCTestCase {

    private var now = Date(timeIntervalSinceReferenceDate: 2_000_000)
    private var cooldownSuite: String!
    private var ownerSuite: String!
    private var ownerDefaults: UserDefaults!
    private var privacySuites: [String] = []
    private var originalOwnerDefaults: UserDefaults?
    private var originalSynchronize: ((UserDefaults) -> Bool)!
    private var originalMutationLock: GeminiCredentialMutationLock!
    private var mutationLockPath: String!
    private var savedLocaleOverride: String?

    /// What the injected read of the item answers, and how often it was asked.
    private var keychainAnswer: (OSStatus, CFTypeRef?) = (errSecItemNotFound, nil)
    /// 1.64 (SEN-1): each read, and whether it was a quiet one. A read that
    /// may ask runs on the keychain dialog gate's queue, so the record is kept
    /// under a lock.
    private let readLog = LockedValue<[Bool]>([])
    private var keychainReads: Int { readLog.value.count }
    private var gate: KeychainDialogGate!
    private var refusedAtStart = 0
    private var originalItemModified: (() -> Date?)!
    private var originalCopyKeychainItem: ((CFDictionary, KeychainInteraction.Mode) -> (OSStatus, CFTypeRef?))!

    private let accountID = UUID(uuidString: "5E5E5E5E-0000-4000-8000-000000000159")!

    override func setUp() {
        super.setUp()
        cooldownSuite = "test.claude-not-ready.cooldown.\(UUID().uuidString)"
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: cooldownSuite)!
        ClaudeCredentials.nowProvider = { [weak self] in self?.now ?? Date() }
        ClaudeCredentials.keychainReadCooldownInterval = 30 * 60
        ClaudeCredentials.clearKeychainReadCooldown()
        ClaudeCredentials.clearCachedKeychainCredentials()
        refusedAtStart = KeychainTestBoundary.refusedCalls(for: "Claude Code-credentials")
        readLog.value = []
        keychainAnswer = (errSecItemNotFound, nil)
        // 1.64 (SEN-1): a gate of this test's own, and short waits.
        gate = KeychainDialogGate(label: "test.claude-not-ready.\(UUID().uuidString)")
        ClaudeCredentials.keychainDialogGate = gate
        KeychainDialogGate.refreshWait = 0.3
        KeychainDialogGate.connectWait = 0.3
        let log = self.readLog
        originalCopyKeychainItem = ClaudeCredentials.copyKeychainItem
        ClaudeCredentials.copyKeychainItem = { [weak self] _, mode in
            guard let self else { return (errSecItemNotFound, nil) }
            log.mutate { $0.append(mode == .quiet) }
            return self.keychainAnswer
        }
        originalItemModified = ClaudeCredentials.keychainItemModified
        ClaudeCredentials.keychainItemModified = { nil }

        // `resolveTokenDetails` claims the machine's login for the entry
        // before it reads anything; keep that claim out of the real app group.
        originalOwnerDefaults = ProviderSharedCredentialOwner.defaults
        originalSynchronize = ProviderSharedCredentialOwner.synchronizeDefaults
        originalMutationLock = ProviderSharedCredentialOwner.mutationLock
        ownerSuite = "test.claude-not-ready.owner.\(UUID().uuidString)"
        ownerDefaults = UserDefaults(suiteName: ownerSuite)!
        ProviderSharedCredentialOwner.defaults = ownerDefaults
        ProviderSharedCredentialOwner.synchronizeDefaults = { _ in true }
        mutationLockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(ownerSuite!).lock").path
        ProviderSharedCredentialOwner.mutationLock = GeminiCredentialMutationLock(lockFilePath: mutationLockPath)

        savedLocaleOverride = LocaleOverrideStore.shared.override
    }

    override func tearDown() {
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate), "a dialog read was still pending after the test")
        XCTAssertEqual(KeychainTestBoundary.refusedCalls(for: "Claude Code-credentials"), refusedAtStart,
                       "a read got past the stubs")
        ClaudeCredentials.keychainDialogGate = .shared
        KeychainDialogGate.refreshWait = 60
        KeychainDialogGate.connectWait = 120
        LocaleOverrideStore.shared.set(savedLocaleOverride)
        // A successful read cached its token; no other test may find it.
        ClaudeCredentials.clearCachedKeychainCredentials()
        // 1.64 (SEN-1): the reader that was there, not one of this test's own:
        // the real one reads nothing under XCTest (`KeychainTestBoundary`).
        ClaudeCredentials.copyKeychainItem = originalCopyKeychainItem
        ClaudeCredentials.keychainItemModified = originalItemModified
        ClaudeCredentials.nowProvider = { Date() }
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard
        UserDefaults().removePersistentDomain(forName: cooldownSuite)
        ProviderSharedCredentialOwner.defaults = originalOwnerDefaults
        ProviderSharedCredentialOwner.synchronizeDefaults = originalSynchronize
        ProviderSharedCredentialOwner.mutationLock = originalMutationLock
        ownerDefaults.removePersistentDomain(forName: ownerSuite)
        try? FileManager.default.removeItem(atPath: mutationLockPath)
        for suite in privacySuites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func privacy(strict: Bool = false, skip: Bool = false) -> PrivacySettings {
        let suite = "test.claude-not-ready.privacy.\(UUID().uuidString)"
        privacySuites.append(suite)
        let settings = PrivacySettings(defaults: UserDefaults(suiteName: suite)!)
        settings.skipClaudeKeychain = skip
        settings.localOnlyMode = strict
        return settings
    }

    private func reason(
        _ absence: ClaudeTokenAbsence?,
        sandboxed: Bool = false,
        claudeFolder: Bool = false
    ) -> CollectorNotReadyReason {
        ClaudeNotReadyDiagnosis.reason(
            for: absence, isSandboxed: sandboxed, claudeConfigDirectoryExists: { claudeFolder })
    }

    private func credentialsJSON(token: String = "sk-ant-oat01-fixture") -> CFData {
        Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","rateLimitTier":"default_claude_max_5x"}}"#.utf8) as CFData
    }

    /// The background read the token resolver makes, with Settings › Privacy's
    /// switches as given, and what it noted.
    private func backgroundRead(_ settings: PrivacySettings? = nil) -> ClaudeKeychainLookup {
        ClaudeCredentials.readKeychainForTokenResolver(privacy: settings ?? privacy())
    }

    /// 1.64 (SEN-1): the same read in a refresh the user started (Refresh,
    /// ⌘R), the only refresh whose read may show macOS's dialog.
    private func userRead(_ settings: PrivacySettings? = nil) -> ClaudeKeychainLookup {
        RefreshInteraction.$current.withValue(.userInitiated) { backgroundRead(settings) }
    }

    private func miss(_ lookup: ClaudeKeychainLookup) -> ClaudeKeychainMiss? {
        if case .missing(let miss) = lookup { return miss }
        return nil
    }

    /// A strategy that decides availability exactly as `ClaudeOAuthStrategy`
    /// does (a token from `resolveTokenDetails`), from injected sources.
    private struct InjectedTokenStrategy: ClaudeSourceStrategy {
        let sourceLabel = "oauth-fixture"
        let sourceType: SourceType = .oauth
        let keychain: @Sendable () -> ClaudeKeychainLookup
        func isAvailable(config: ProviderConfig) -> Bool {
            !ClaudeCredentials.resolveTokenDetails(
                config: config, environment: [:], credentialsFile: { nil }, keychain: keychain
            ).token.isEmpty
        }
        func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot {
            throw ClaudeStrategyError.noToken
        }
    }

    // MARK: - The mapping, one fixture per row (firstrun.md §4)

    func test_disconnectedEntry_isNotConnected_notUnknown() {
        XCTAssertEqual(reason(.fallbackDisabled), .notConnected)
    }

    func test_ownerRecordThatCannotBeRead_staysUnknown() {
        XCTAssertEqual(reason(.sharedLoginNotClaimed), .unknown)
    }

    func test_strictPrivacyMode_isItsOwnReason() {
        XCTAssertEqual(reason(.keychain(.skipped(.skippedStrictPrivacyMode))), .strictPrivacyModeKeychain)
    }

    func test_skipSwitchAlone_isNotConnected_notStrictPrivacyMode() {
        // The Strict privacy mode hint says to turn that mode off; it is off.
        XCTAssertEqual(reason(.keychain(.skipped(.skippedBySetting))), .notConnected)
    }

    func test_helperWithoutTheAppsCopyOfTheSwitches_staysUnknown() {
        XCTAssertEqual(reason(.keychain(.skipped(.skippedAwaitingApp))), .unknown)
    }

    func test_cooldownAfterARejectedToken_isMissingCredentials() {
        XCTAssertEqual(reason(.keychain(.onCooldown(.rejectedToken))), .missingCredentials)
    }

    func test_expiredLogin_isMissingCredentials_likeARejectedToken() {
        XCTAssertEqual(reason(.keychain(.expiredLogin)), .missingCredentials)
    }

    func test_cooldownAfterADeclinedDialog_isKeychainDenied() {
        XCTAssertEqual(reason(.keychain(.onCooldown(.declined))), .keychainDenied)
    }

    func test_noItem_withClaudeFolderVisible_isMissingCredentials() {
        XCTAssertEqual(reason(.keychain(.status(errSecItemNotFound)), claudeFolder: true), .missingCredentials)
    }

    func test_noItem_noClaudeFolder_unsandboxed_isNotInstalled() {
        XCTAssertEqual(reason(.keychain(.status(errSecItemNotFound)), claudeFolder: false), .notInstalled)
    }

    func test_noItem_sandboxed_isMissingCredentials_andNeverNotInstalled() {
        var asked = false
        let shown = ClaudeNotReadyDiagnosis.reason(
            for: .keychain(.status(errSecItemNotFound)),
            isSandboxed: true,
            claudeConfigDirectoryExists: { asked = true; return false })
        XCTAssertEqual(shown, .missingCredentials,
                       "the keychain's answer does not depend on the sandbox")
        XCTAssertFalse(asked, "a sandboxed build cannot see ~/.claude, so it must not ask")
    }

    func test_deniedOrCancelledDialog_isKeychainDenied() {
        XCTAssertEqual(reason(.keychain(.status(errSecAuthFailed))), .keychainDenied)
        XCTAssertEqual(reason(.keychain(.status(errSecUserCanceled))), .keychainDenied)
    }

    /// 1.64 (SEN-1): a read macOS would have had to ask about, and did not, is
    /// its own reason, not "declined" (nobody said no) and not "unknown"
    /// (Refresh fixes it).
    func test_aHeldBackDialog_isApprovalNeeded() {
        XCTAssertEqual(reason(.keychain(.needsApproval)), .keychainApprovalNeeded)
        XCTAssertEqual(reason(.keychain(.needsApproval), sandboxed: true), .keychainApprovalNeeded)
    }

    /// `errSecInteractionNotAllowed` is not among them: the read notes it as
    /// `.needsApproval`, whoever started it (the two tests further down).
    func test_anyOtherStatus_staysUnknown() {
        XCTAssertEqual(reason(.keychain(.status(errSecMissingEntitlement))), .unknown)
        XCTAssertEqual(reason(.keychain(.unreadable)), .unknown)
        XCTAssertEqual(reason(nil), .unknown)
    }

    // MARK: - The keychain read keeps its OSStatus, and F6

    func test_declinedRead_armsTheCooldown_andTheNextBackgroundReadDoesNotAsk() {
        keychainAnswer = (errSecAuthFailed, nil)
        XCTAssertEqual(miss(userRead()), .status(errSecAuthFailed))
        XCTAssertEqual(keychainReads, 1)
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined)

        // The next refresh, minutes later: no second dialog, and still the reason.
        now = now.addingTimeInterval(4 * 60)
        XCTAssertEqual(miss(backgroundRead()), .onCooldown(.declined))
        XCTAssertEqual(keychainReads, 1, "a declined dialog came back on the next refresh")
    }

    func test_cancelledDialog_armsTheCooldownToo() {
        keychainAnswer = (errSecUserCanceled, nil)
        XCTAssertEqual(miss(userRead()), .status(errSecUserCanceled))
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined)
    }

    func test_declinedCooldownEnds_andMacOSAsksAgain() {
        keychainAnswer = (errSecAuthFailed, nil)
        _ = userRead()
        now = now.addingTimeInterval(30 * 60 + 1)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        XCTAssertNil(ClaudeCredentials.cooldownDefaults.string(forKey: ClaudeCredentials.keychainReadCooldownCauseKey),
                     "an expired cooldown left its cause behind")
        keychainAnswer = (errSecSuccess, credentialsJSON())
        guard case .found(let creds) = userRead() else {
            return XCTFail("after the cooldown the item is read again")
        }
        XCTAssertEqual(creds.accessToken, "sk-ant-oat01-fixture")
        XCTAssertEqual(keychainReads, 2)
        XCTAssertEqual(readLog.value, [false, false], "a Refresh the user started may ask, before and after")

        // 1.64 (SEN-1): a background read after the cooldown reads, but quietly.
        ClaudeCredentials.clearCachedKeychainCredentials()
        guard case .found = backgroundRead() else {
            return XCTFail("after the cooldown a background read reads the item again")
        }
        XCTAssertEqual(readLog.value, [false, false, true], "a background read allowed the dialog")
    }

    /// 1.64 (SEN-1): a background read is quiet. No item is still no login;
    /// "a dialog would be needed" is approval needed, not a status.
    func test_noItemOrNoDialogPossible_inABackgroundRead_doesNotArmTheCooldown() {
        let cases: [(OSStatus, ClaudeKeychainMiss)] = [
            (errSecItemNotFound, .status(errSecItemNotFound)),
            (errSecInteractionNotAllowed, .needsApproval),
        ]
        for (status, expected) in cases {
            ClaudeCredentials.clearKeychainReadCooldown()
            keychainAnswer = (status, nil)
            XCTAssertEqual(miss(backgroundRead()), expected, "\(status)")
            XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown(),
                         "\(status) is not the user saying no; the next refresh may read again")
        }
        XCTAssertEqual(readLog.value, [true, true], "a background read allowed the dialog")
    }

    /// The same in a Refresh the user started, when the dialog could not be
    /// shown (a locked screen, or the process's dialogs could not be allowed
    /// again): approval needed, and nothing armed.
    func test_noDialogPossible_inARefreshTheUserStarted_isApprovalNeeded_andArmsNothing() {
        keychainAnswer = (errSecInteractionNotAllowed, nil)
        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        XCTAssertEqual(readLog.value, [false])
    }

    func test_successfulRead_clearsADeclinedCooldown() {
        ClaudeCredentials.installKeychainReadCooldown(cause: .declined)
        keychainAnswer = (errSecSuccess, credentialsJSON())
        // The Connect button's read: the user asked, so the cooldown does not stop it.
        XCTAssertNotNil(ClaudeCredentials.readKeychainCredentials(bypassCooldown: true, cacheResult: false))
        XCTAssertEqual(keychainReads, 1)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
    }

    func test_itemWithoutAToken_isUnreadable_notArmed() {
        keychainAnswer = (errSecSuccess, Data("not json".utf8) as CFData)
        XCTAssertEqual(miss(backgroundRead()), .unreadable)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
    }

    func test_rejectedTokenCooldown_keepsItsCause_andAnOldOneWithoutACauseReadsAsRejected() {
        ClaudeCredentials.installKeychainReadCooldown(cause: .rejectedToken)
        XCTAssertEqual(miss(backgroundRead()), .onCooldown(.rejectedToken))
        // Armed by a build from before 1.59: an end time and no cause.
        ClaudeCredentials.cooldownDefaults.removeObject(forKey: ClaudeCredentials.keychainReadCooldownCauseKey)
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .rejectedToken)
        XCTAssertEqual(keychainReads, 0)
    }

    func test_privacySwitches_skipTheRead_andSayWhichOne() {
        XCTAssertEqual(miss(backgroundRead(privacy(strict: true))), .skipped(.skippedStrictPrivacyMode))
        XCTAssertEqual(miss(backgroundRead(privacy(skip: true))), .skipped(.skippedBySetting))
        XCTAssertEqual(keychainReads, 0, "a switch that says skip must not read")
    }

    // MARK: - The resolver says where it stopped

    func test_resolver_disconnectedEntry_readsNothing() {
        var asked = 0
        let resolved = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID, sharedCredentialFallbackDisabled: true),
            environment: [:], credentialsFile: { nil },
            keychain: { asked += 1; return .missing(.status(errSecItemNotFound)) })
        XCTAssertEqual(resolved.token, "")
        XCTAssertEqual(resolved.absence, .fallbackDisabled)
        XCTAssertEqual(asked, 0)
    }

    func test_resolver_tokenFromTheFileOrTheEnvironment_hasNoAbsence() {
        let fromFile = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID),
            environment: [:],
            credentialsFile: { ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-file", rateLimitTier: nil) },
            keychain: { XCTFail("the file answered first"); return .missing(.unreadable) })
        XCTAssertEqual(fromFile.source, .sharedCredentialsFile)
        XCTAssertNil(fromFile.absence)

        let fromEnvironment = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID),
            environment: ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-env"],
            credentialsFile: { nil },
            keychain: { XCTFail("the environment answered first"); return .missing(.unreadable) })
        XCTAssertEqual(fromEnvironment.source, .sharedEnvironment)
        XCTAssertNil(fromEnvironment.absence)
    }

    func test_resolver_keychainMiss_isTheAbsence_andIsNotedForReadiness() {
        let log = ClaudeTokenResolutionLog()
        let resolved = ClaudeTokenResolutionLog.$current.withValue(log) {
            ClaudeCredentials.resolveTokenDetails(
                config: ProviderConfig(kind: .claude, accountID: accountID),
                environment: [:], credentialsFile: { nil },
                keychain: { .missing(.status(errSecAuthFailed)) })
        }
        XCTAssertEqual(resolved.absence, .keychain(.status(errSecAuthFailed)))
        XCTAssertEqual(log.absence, .keychain(.status(errSecAuthFailed)))
    }

    // MARK: - An expired credentials file does not shadow the keychain

    /// 2026-11-21: `~/.claude/.credentials.json` had expired months earlier
    /// while Claude Code kept its current login in the keychain. Taken first,
    /// the file's token was refused on every OAuth call and the card fell back
    /// to other sources, whose weekly figure was far from Claude's own.
    func test_resolver_expiredFile_givesWayToTheKeychain() {
        var asked = 0
        let resolved = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID),
            environment: [:],
            credentialsFile: {
                ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-stale", rateLimitTier: "default_claude_max_20x",
                                        expiresAt: now.addingTimeInterval(-86_400))
            },
            keychain: {
                asked += 1
                return .found(ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-kc", rateLimitTier: "kc_tier"))
            },
            now: now)
        XCTAssertEqual(resolved.token, "sk-ant-oat01-kc")
        XCTAssertEqual(resolved.tier, "kc_tier")
        XCTAssertEqual(resolved.source, .sharedKeychain)
        XCTAssertNil(resolved.absence)
        XCTAssertEqual(asked, 1)
    }

    /// With nothing in the keychain the expired file is still the answer, as
    /// it was before the check: better a token that may refresh than none.
    func test_resolver_expiredFile_isTheLastResort_whenTheKeychainHasNothing() {
        let resolved = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID),
            environment: [:],
            credentialsFile: {
                ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-stale", rateLimitTier: nil,
                                        expiresAt: now.addingTimeInterval(-60))
            },
            keychain: { .missing(.status(errSecItemNotFound)) },
            now: now)
        XCTAssertEqual(resolved.token, "sk-ant-oat01-stale")
        XCTAssertEqual(resolved.source, .sharedCredentialsFile)
        XCTAssertNil(resolved.absence)
    }

    /// A file that has not expired, or names no expiry, still answers first
    /// and the keychain is not read (no cross-app dialog).
    func test_resolver_currentFile_orFileWithoutExpiry_answersFirst() {
        for expiry in [now.addingTimeInterval(3_600), nil] as [Date?] {
            let resolved = ClaudeCredentials.resolveTokenDetails(
                config: ProviderConfig(kind: .claude, accountID: accountID),
                environment: [:],
                credentialsFile: {
                    ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-file", rateLimitTier: nil, expiresAt: expiry)
                },
                keychain: { XCTFail("the file answered first"); return .missing(.unreadable) },
                now: now)
            XCTAssertEqual(resolved.source, .sharedCredentialsFile, "\(String(describing: expiry))")
        }
    }

    /// An expiry exactly now counts as passed, and every way the keychain can
    /// come back empty (switched off, on cooldown, declined) still falls back
    /// to the expired file rather than to no token.
    func test_resolver_expiryBoundary_andEveryKeychainMiss_fallBackToTheFile() {
        let atNow = ClaudeCredentials.resolveTokenDetails(
            config: ProviderConfig(kind: .claude, accountID: accountID),
            environment: [:],
            credentialsFile: { ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-stale", rateLimitTier: nil, expiresAt: now) },
            keychain: { .found(ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-kc", rateLimitTier: nil)) },
            now: now)
        XCTAssertEqual(atNow.source, .sharedKeychain, "a token expiring this instant is expired")

        let misses: [ClaudeKeychainMiss] = [
            .skipped(.skippedBySetting), .skipped(.skippedStrictPrivacyMode),
            .onCooldown(.declined), .onCooldown(.rejectedToken), .status(errSecAuthFailed), .unreadable,
            // 2026-11-23: an expired keychain login too. The file's refused
            // call has no side effects (no cleared copy, no cooldown), and it
            // keeps the collector running, so the resolver's last-known-good
            // snapshot still bridges the gap.
            .expiredLogin,
        ]
        for miss in misses {
            let resolved = ClaudeCredentials.resolveTokenDetails(
                config: ProviderConfig(kind: .claude, accountID: accountID),
                environment: [:],
                credentialsFile: {
                    ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-stale", rateLimitTier: nil,
                                            expiresAt: now.addingTimeInterval(-1))
                },
                keychain: { .missing(miss) },
                now: now)
            XCTAssertEqual(resolved.token, "sk-ant-oat01-stale", "\(miss)")
            XCTAssertEqual(resolved.source, .sharedCredentialsFile, "\(miss)")
        }
    }

    func test_credentialsJSON_ignoresAnExpiryThatIsNotAPositiveNumber() throws {
        for raw in [#""1789000000000""#, "0", "-5", "null"] {
            let creds = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
                #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","expiresAt":\#(raw)}}"#.utf8)))
            XCTAssertNil(creds.expiresAt, raw)
        }
        // Either side of the milliseconds / seconds line.
        let ms = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-y","expiresAt":100000000001}}"#.utf8)))
        XCTAssertEqual(try XCTUnwrap(ms.expiresAt).timeIntervalSince1970, 100_000_000.001, accuracy: 1e-6)
        let s = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-z","expiresAt":99999999999}}"#.utf8)))
        XCTAssertEqual(s.expiresAt, Date(timeIntervalSince1970: 99_999_999_999))
    }

    func test_credentialsJSON_readsTheExpiry_inMillisecondsOrSeconds() throws {
        let camel = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-a","expiresAt":1789000000000}}"#.utf8)))
        XCTAssertEqual(camel.expiresAt, Date(timeIntervalSince1970: 1_789_000_000))
        let snake = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
            #"{"claude_ai_oauth":{"access_token":"sk-ant-oat01-b","expires_at":1789000000}}"#.utf8)))
        XCTAssertEqual(snake.expiresAt, Date(timeIntervalSince1970: 1_789_000_000))
        let none = try XCTUnwrap(ClaudeCredentials.parseCredentialsJSON(Data(
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-c","expiresAt":true}}"#.utf8)))
        XCTAssertNil(none.expiresAt)
        XCTAssertFalse(none.isExpired(now: now))
    }

    // MARK: - readiness, through the collector

    func test_readiness_namesTheReason_fromItsOwnSingleRead() {
        let cases: [(ClaudeKeychainLookup, CollectorNotReadyReason)] = [
            (.missing(.status(errSecAuthFailed)), .keychainDenied),
            (.missing(.onCooldown(.declined)), .keychainDenied),
            (.missing(.skipped(.skippedStrictPrivacyMode)), .strictPrivacyModeKeychain),
            (.missing(.skipped(.skippedBySetting)), .notConnected),
            (.missing(.onCooldown(.rejectedToken)), .missingCredentials),
            (.missing(.status(errSecMissingEntitlement)), .unknown),
            (.missing(.needsApproval), .keychainApprovalNeeded),
        ]
        for (lookup, expected) in cases {
            let reads = Counter()
            let collector = ClaudeCollector(resolver: ClaudeSourceResolver(strategies: [
                InjectedTokenStrategy(keychain: { reads.add(); return lookup }),
            ]))
            let readiness = collector.readiness(config: ProviderConfig(kind: .claude, accountID: accountID))
            XCTAssertEqual(readiness, .notReady(expected), "\(lookup)")
            XCTAssertEqual(reads.value, 1,
                           "readiness asked the keychain \(reads.value) times; a second read shows a second dialog")
        }
    }

    func test_readiness_disconnectedEntry_isNotConnected() {
        let collector = ClaudeCollector(resolver: ClaudeSourceResolver(strategies: [
            InjectedTokenStrategy(keychain: { .missing(.unreadable) }),
        ]))
        let config = ProviderConfig(kind: .claude, accountID: accountID, sharedCredentialFallbackDisabled: true)
        XCTAssertEqual(collector.readiness(config: config), .notReady(.notConnected))
    }

    func test_readiness_withAToken_isReady() {
        let collector = ClaudeCollector(resolver: ClaudeSourceResolver(strategies: [
            InjectedTokenStrategy(keychain: {
                .found(ClaudeCredentials.Creds(accessToken: "sk-ant-oat01-kc", rateLimitTier: nil))
            }),
        ]))
        XCTAssertEqual(collector.readiness(config: ProviderConfig(kind: .claude, accountID: accountID)), .ready)
    }

    func test_theOAuthStrategyStillDecidesThroughTheResolver() throws {
        // `readiness` learns the reason from the resolution its own
        // `isAvailable` makes. That only holds while the OAuth strategy asks
        // `resolveTokenDetails`; a strategy that found its token some other
        // way would leave every row at "Not set up" again.
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CLIPulseCore/Collectors/Claude/ClaudeOAuthStrategy.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "public func isAvailable(config: ProviderConfig) -> Bool {"))
        XCTAssertTrue(source[start.upperBound...].prefix(160).contains("ClaudeCredentials.resolveTokenDetails("))
    }

    // MARK: - What the user reads (asserted in Chinese: an English fallback would pass in English)

    /// The phrase each language's macOS dialog uses for its button, as the
    /// Connect button's hint (`provider_config.claude_keychain_hint`) writes it.
    private static let alwaysAllow: [String: String] = [
        "en": "Always Allow",
        "zh-Hans": "「始终允许」",
        "zh-Hant": "「永遠允許」",
        "ja": "「常に許可」",
        "ko": "'항상 허용'",
        "es": "«Permitir siempre»",
    ]

    func test_declinedRow_inChinese() {
        LocaleOverrideStore.shared.set("zh-Hans")
        let shown = CollectorOutcomePresentation.of(.notReady(.keychainDenied), providerName: "Claude")
        XCTAssertEqual(shown.label, "已拒绝钥匙串访问")
        // L10n keeps "CLI Pulse" on one line (U+00A0) at lookup.
        XCTAssertEqual(shown.nextStep,
                       "你拒绝了 macOS 的请求。只有点按「连接 Claude Code」，macOS 才会再次询问。"
                       + "请点按「始终允许」，让 CLI\u{00A0}Pulse 读取你的 Claude Code 登录信息。"
                       + "如果不想再被询问，请在「设置 › 隐私」中开启「跳过 Claude Code 钥匙串访问」。")
        XCTAssertEqual(shown.severity, .attention)
        XCTAssertNotEqual(shown.label, L10n.collectorStatus.notSetUp)
    }

    func test_declinedRow_inEveryLanguage_namesTheDialogsButton_andTheSwitchThatStopsIt() {
        XCTAssertEqual(Set(Self.alwaysAllow.keys), Set(LocaleOverrideStore.shippedLocalizations))
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let shown = CollectorOutcomePresentation.of(.notReady(.keychainDenied), providerName: "Claude")
            let hint = shown.nextStep ?? ""
            let button = Self.alwaysAllow[localization] ?? "?"
            XCTAssertFalse(shown.label.hasPrefix("collector_status."), "\(localization) renders the raw key")
            XCTAssertTrue(hint.contains(button), "\(localization): \(hint)")
            // 1.65: "macOS will ask again later" was not true since 1.64.
            XCTAssertTrue(hint.contains(L10n.providerConfig.connectClaudeCode),
                          "\(localization): the hint does not name the button that asks again: \(hint)")
            XCTAssertFalse(hint.contains("⌘R"), "\(localization): \(hint)")
            XCTAssertTrue(L10n.providerConfig.claudeKeychainHint.contains(button),
                          "\(localization): the Connect button's hint names the button differently")
            XCTAssertTrue(hint.contains("Claude Code"), "\(localization): \(hint)")
            XCTAssertTrue(hint.contains("CLI\u{00A0}Pulse"), "\(localization): \(hint)")
            // The way to stop the dialogs for good, word for word as the
            // switch and its section are labelled in this language (Settings ›
            // Privacy is drawn wherever the Mac scans, local mode included).
            XCTAssertTrue(hint.contains(L10n.settings.skipClaudeKeychain),
                          "\(localization): the hint does not name the switch \"\(L10n.settings.skipClaudeKeychain)\": \(hint)")
            XCTAssertTrue(hint.contains("› \(L10n.settings.privacy)"),
                          "\(localization): the hint does not name the section \"\(L10n.settings.privacy)\": \(hint)")
            if localization != "en" {
                LocaleOverrideStore.shared.set("en")
                let english = CollectorOutcomePresentation.of(.notReady(.keychainDenied), providerName: "Claude")
                XCTAssertNotEqual(shown.label, english.label, "\(localization) shows English")
                XCTAssertNotEqual(hint, english.nextStep, "\(localization) shows English")
            }
        }
    }

    /// 1.64 (SEN-1): the row for a dialog CLI Pulse held back names the one
    /// thing that lets macOS ask (since 1.65 Connect Claude Code, the button
    /// under it, and no longer Refresh), the dialog's button, and the switch
    /// that stops the asking, in every language, in the words the app and macOS
    /// use there.
    func test_approvalRow_inEveryLanguage_namesConnectAndTheDialogsButton() {
        XCTAssertEqual(Set(Self.alwaysAllow.keys), Set(LocaleOverrideStore.shippedLocalizations))
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let shown = CollectorOutcomePresentation.of(.notReady(.keychainApprovalNeeded), providerName: "Claude")
            let declined = CollectorOutcomePresentation.of(.notReady(.keychainDenied), providerName: "Claude")
            let hint = shown.nextStep ?? ""
            let button = Self.alwaysAllow[localization] ?? "?"
            XCTAssertFalse(shown.label.hasPrefix("collector_status."), "\(localization) renders the raw key")
            XCTAssertFalse(hint.hasPrefix("collector_status."), "\(localization) renders the raw key")
            XCTAssertNotEqual(shown.label, declined.label, "\(localization): nobody said no")
            XCTAssertTrue(hint.contains(L10n.providerConfig.connectClaudeCode),
                          "\(localization): the hint does not name its button: \(hint)")
            XCTAssertFalse(hint.contains("⌘R"), "\(localization): \(hint)")
            XCTAssertTrue(hint.contains(button), "\(localization): \(hint)")
            XCTAssertTrue(hint.contains("Claude Code"), "\(localization): \(hint)")
            XCTAssertTrue(hint.contains("CLI\u{00A0}Pulse"), "\(localization): \(hint)")
            XCTAssertTrue(hint.contains(L10n.settings.skipClaudeKeychain),
                          "\(localization): the hint does not name the switch \"\(L10n.settings.skipClaudeKeychain)\": \(hint)")
            XCTAssertTrue(hint.contains("› \(L10n.settings.privacy)"),
                          "\(localization): the hint does not name the section \"\(L10n.settings.privacy)\": \(hint)")
            XCTAssertEqual(shown.severity, .attention, localization)
            if localization != "en" {
                LocaleOverrideStore.shared.set("en")
                let english = CollectorOutcomePresentation.of(.notReady(.keychainApprovalNeeded), providerName: "Claude")
                XCTAssertNotEqual(shown.label, english.label, "\(localization) shows English")
                XCTAssertNotEqual(hint, english.nextStep, "\(localization) shows English")
            }
        }
    }

    func test_notConnected_readsLikeNotSetUp_inChinese() {
        LocaleOverrideStore.shared.set("zh-Hans")
        let shown = CollectorOutcomePresentation.of(.notReady(.notConnected), providerName: "Claude")
        XCTAssertEqual(shown, CollectorOutcomePresentation.of(.notReady(.unknown), providerName: "Claude"))
        XCTAssertEqual(shown.label, "未配置")
    }

    func test_newReasons_haveTheirOwnTelemetryTokens() {
        XCTAssertEqual(CollectorOutcome.notReady(.keychainDenied).telemetryToken, "not_ready_kc_denied")
        XCTAssertEqual(CollectorOutcome.notReady(.notConnected).telemetryToken, "not_ready_not_connected")
        XCTAssertEqual(CollectorOutcome.notReady(.keychainApprovalNeeded).telemetryToken, "not_ready_kc_approval")
    }
}

/// A count a `@Sendable` closure can bump.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
#endif
