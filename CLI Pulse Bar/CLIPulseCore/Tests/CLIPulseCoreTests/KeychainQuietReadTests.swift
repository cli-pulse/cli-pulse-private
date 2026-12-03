#if os(macOS)
import Foundation
import Security
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): the app's own keychain reads, as they ship, on a keychain in
/// memory below `SecItem…` (`FakeKeychain`): nothing between is replaced. In it
/// the query flag `kSecUseAuthenticationUIFail` changes nothing, as measured on
/// macOS 27.2.1; what is tested is that a read nobody started runs with the
/// process's dialogs off, and what each caller makes of the answer.
///
/// The Safe Storage read is in `ChromeSafeStorageOrderTests`, next to its
/// cookie fixtures.
final class KeychainQuietReadTests: FakeKeychainTestCase {
    private let claude = "Claude Code-credentials"
    private let copyKey = "claude-code-creds-cache"
    private let copyDateKey = "claude-code-creds-cache-item-modified"
    private let itemDate = Date(timeIntervalSinceReferenceDate: 2_990_000)
    private var gate: KeychainDialogGate!
    private var suites: [String] = []

    override var installsItInTheApp: Bool { true }

    override func setUp() {
        super.setUp()
        suites = []
        ClaudeCredentials.cooldownDefaults = defaults("cooldown")
        gate = KeychainDialogGate(label: "test.keychain-quiet.\(UUID().uuidString)")
        ClaudeCredentials.keychainDialogGate = gate
        // Long: an answer in time is given at once. A test of a late one shortens it.
        KeychainDialogGate.refreshWait = 2 * Self.deadline
        KeychainDialogGate.connectWait = 2 * Self.deadline
        ZedKeychainGate.reset()
    }

    override func tearDown() {
        // First: a read still running would write to the real app group's
        // defaults, or go through the app's own gate, once they are back.
        releaseAndJoinWorkers()
        // Also the login kept in memory (`unsavedCopy`).
        ClaudeCredentials.clearCachedKeychainCredentials()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate, timeout: Self.deadline),
                      "a dialog read was still pending after the test")
        ClaudeCredentials.keychainDialogGate = .shared
        KeychainDialogGate.refreshWait = 60
        KeychainDialogGate.connectWait = 120
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard
        ZedKeychainGate.reset()
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func defaults(_ name: String) -> UserDefaults {
        let suite = "test.keychain-quiet.\(name).\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func login(_ token: String) -> String {
        let ms = Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        return #"{"claudeAiOauth":{"accessToken":"\#(token)","rateLimitTier":"default_claude_max_5x","expiresAt":\#(ms)}}"#
    }

    private func putClaudeItem(trusted: Bool) {
        fake.put(service: claude, value: login("sk-ant-oat01-a"), trusted: trusted, modified: itemDate)
    }

    private func privacy() -> PrivacySettings {
        let settings = PrivacySettings(defaults: defaults("privacy"))
        settings.skipClaudeKeychain = false
        return settings
    }

    /// The token resolver's read, as a timer tick or the LoginItem helper makes it.
    private func backgroundRead() -> ClaudeKeychainLookup? {
        let settings = privacy()
        return onWorker("background read") { ClaudeCredentials.readKeychainForTokenResolver(privacy: settings) }
    }

    /// The same read inside a refresh the user started (Refresh, ⌘R).
    private func userRead() -> ClaudeKeychainLookup? {
        let settings = privacy()
        return onWorker("read in a Refresh") {
            RefreshInteraction.$current.withValue(.userInitiated) {
                ClaudeCredentials.readKeychainForTokenResolver(privacy: settings)
            }
        }
    }

    private func token(_ lookup: ClaudeKeychainLookup?) -> String? {
        if case .found(let creds)? = lookup { return creds.accessToken }
        return nil
    }

    private func miss(_ lookup: ClaudeKeychainLookup?) -> ClaudeKeychainMiss? {
        if case .missing(let miss)? = lookup { return miss }
        return nil
    }

    private func secretReads(_ service: String) -> [FakeKeychain.Call] {
        fake.calls(to: service).filter(\.wantsSecret)
    }

    /// Our own items: the app's service, with the key as the account.
    private func ownCalls(_ key: String) -> [FakeKeychain.Call] {
        fake.calls(to: KeychainHelper.service, account: key)
    }

    // MARK: - Claude Code's item, with nobody there

    func test_aBackgroundClaudeRead_showsNoDialog_andSaysApprovalIsNeeded() {
        putClaudeItem(trusted: false)

        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(secretReads(claude).map(\.dialogsAllowed), [false], "read, and with the dialogs off")
        XCTAssertEqual(secretReads(claude).map(\.saysUIFail), [true], "the flag for other kinds of item is gone")
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown(), "nobody said no")
    }

    /// `ClaudeSignInRenewal`'s read-back. It notes the status of a failed read
    /// as it is, so a refusal taken for a Deny would show here.
    func test_theRenewalsReadBack_showsNoDialog_andSaysApprovalIsNeeded() {
        putClaudeItem(trusted: false)
        let settings = privacy()
        let log = ClaudeKeychainReadLog()

        let read = onWorker("read-back") {
            ClaudeKeychainReadLog.$current.withValue(log) {
                ClaudeCredentials.readKeychainCredentialsQuietlyIfAllowed(privacy: settings) == nil
            }
        }
        XCTAssertEqual(read, true)
        XCTAssertEqual(log.miss, .needsApproval)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(secretReads(claude).map(\.dialogsAllowed), [false])
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
    }

    func test_theItemsDate_isReadWithTheDialogsOff() {
        putClaudeItem(trusted: false)
        let settings = privacy()
        XCTAssertEqual(onWorker("date") { ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: settings) }, itemDate)
        XCTAssertEqual(fake.calls(to: claude).map(\.dialogsAllowed), [false])
    }

    func test_aBackgroundClaudeRead_ofAnItemThisAppMayRead_keepsACopy_quietly() {
        putClaudeItem(trusted: true)

        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertNotNil(fake.value(service: KeychainHelper.service, account: copyKey))
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertEqual(secretReads(claude).count, 1, "the copy was not used")
        for key in [copyKey, copyDateKey] {
            XCTAssertFalse(ownCalls(key).isEmpty)
            XCTAssertEqual(ownCalls(key).filter(\.dialogsAllowed).count, 0, "\(key) handled with the dialog allowed")
        }
    }

    /// The app and the LoginItem helper keep their copies under one service,
    /// so each finds the other's, which does not trust it.
    func test_theOtherProcessesCopy_isNeitherReadNorWrittenWithADialog() {
        putClaudeItem(trusted: true)
        fake.put(service: KeychainHelper.service, account: copyKey, value: login("sk-ant-oat01-other"), trusted: false)
        fake.put(service: KeychainHelper.service, account: copyDateKey, value: "1 x", trusted: false)

        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(Set(ownCalls(copyKey).map(\.operation)), [.copy, .update], "control: both were tried")
        XCTAssertEqual(onWorker("the settings' look at the copy") { ClaudeCredentials.readCachedKeychainCredentials() == nil }, true)
        XCTAssertEqual(fake.dialogs, [])
    }

    // MARK: - Claude Code's item, with someone there

    func test_aRefreshTheUserStarted_asksOnce_andAllowGivesTheLogin() {
        putClaudeItem(trusted: false)
        fake.answer = .allow

        XCTAssertEqual(token(userRead()), "sk-ant-oat01-a")
        XCTAssertEqual(fake.dialogs, [claude])
        XCTAssertEqual(secretReads(claude).map(\.dialogsAllowed), [true])
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "the login was not kept")
        XCTAssertEqual(fake.dialogs, [claude])
    }

    func test_aDenyInTime_isADeny_andIsNotAskedAgain() {
        putClaudeItem(trusted: false)
        fake.answer = .deny

        XCTAssertEqual(miss(userRead()), .status(errSecAuthFailed))
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined)
        XCTAssertEqual(miss(userRead()), .onCooldown(.declined))
        XCTAssertEqual(fake.dialogs, [claude])
    }

    func test_aDenyAfterTheWait_isADeny() {
        putClaudeItem(trusted: false)
        fake.answer = .deny
        // This wait only has to end: the dialog stays up until the test answers it.
        KeychainDialogGate.refreshWait = 0.5
        let dialog = fake.holdDialogs()

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        dialog.open()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate, timeout: Self.deadline))
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined)
        XCTAssertEqual(fake.dialogs, [claude])
    }

    /// The quiet look at the item's date left the switch off, and it cannot be
    /// turned back on: macOS refuses without asking.
    func test_aRefreshThatCannotAsk_isNotADeny() {
        putClaudeItem(trusted: false)
        fake.failsTurningOn = true

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertEqual(secretReads(claude).map(\.dialogsAllowed), [false], "control: the read was made")
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())

        fake.failsTurningOn = false
        fake.answer = .allow
        XCTAssertEqual(token(userRead()), "sk-ant-oat01-a", "the next Refresh asks")
        XCTAssertEqual(fake.dialogs, [claude])
    }

    /// The price of one switch for the process: while any dialog is up, a quiet
    /// read of anything says it would have had to ask. At once, and for now.
    func test_whileAnyDialogIsUp_aBackgroundClaudeRead_saysApprovalIsNeeded() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        putClaudeItem(trusted: true)
        let other = openDialog(clock: clock)

        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        XCTAssertEqual(fake.calls(to: claude).count, 0)
        XCTAssertEqual(fake.stalls, [])

        answer(other)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertEqual(fake.dialogs, ["another app's item"])
    }

    /// The person allows Claude Code's item after the wait, and another call is
    /// already in the way of the copy's quiet save: one that had waited behind
    /// the dialog, and has its own question now. The login must not be lost.
    func test_aLoginAllowedWhileAnotherCallIsInTheWay_isKept_andSavedLater() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        putClaudeItem(trusted: false)
        fake.put(service: "another app's item", value: "x", trusted: false)
        KeychainDialogGate.refreshWait = 0.5
        let claudesDialog = fake.holdDialogs(for: claude)
        let othersDialog = fake.holdDialogs(for: "another app's item")

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertTrue(claudesDialog.waitForCall())
        let keychain = self.keychain
        let other = spawn("a read that waits behind the dialog") { () -> OSStatus in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "another app's item", kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            return keychain.copyMatching(query as CFDictionary, &item, mode: .open)
        }
        eventually("the other read waits") { !fake.stalls.isEmpty }
        clock.advance(60)

        claudesDialog.open()
        XCTAssertTrue(othersDialog.waitForCall(), "control: the other item's dialog is next")
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate, timeout: Self.deadline))
        XCTAssertNil(fake.value(service: KeychainHelper.service, account: copyKey), "control: the save was turned away")
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "the login a person just allowed was lost")

        othersDialog.open()
        XCTAssertEqual(join(other), errSecSuccess)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertNotNil(fake.value(service: KeychainHelper.service, account: copyKey), "it was never saved")
        XCTAssertNotNil(fake.value(service: KeychainHelper.service, account: copyDateKey))
        XCTAssertEqual(fake.dialogs, [claude, "another app's item"], "asked twice about the same login")
    }

    /// OAuth refuses a token while a dialog is up. The copy cannot be looked
    /// at, and may already hold the login Claude Code renewed.
    func test_aRefusedToken_doesNotDropACopyThatCouldNotBeLookedAt() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        let service = KeychainHelper.service
        fake.put(service: service, account: copyKey, value: login("sk-ant-oat01-new"), trusted: true)
        func drop(_ token: String) -> Bool? {
            onWorker("drop \(token)") { ClaudeCredentials.dropRejectedKeychainCopy(token: token) }
        }
        let dialog = openDialog(clock: clock)
        XCTAssertEqual(drop("sk-ant-oat01-old"), false, "nothing is known about the copy")
        XCTAssertEqual(fake.stalls, [])
        answer(dialog)
        XCTAssertNotNil(fake.value(service: service, account: copyKey), "the renewed login was deleted")

        XCTAssertEqual(drop("sk-ant-oat01-old"), false, "control: it holds a newer one")
        XCTAssertEqual(drop("sk-ant-oat01-new"), true)
        XCTAssertNil(fake.value(service: service, account: copyKey))
    }

    /// A copy macOS would have to ask about is the other process's. It is
    /// dropped, and asked about, as before.
    func test_aRefusedToken_stillDropsTheOtherProcessesCopy() {
        let service = KeychainHelper.service
        fake.put(service: service, account: copyKey, value: login("sk-ant-oat01-other"), trusted: false)
        XCTAssertEqual(onWorker("drop") { ClaudeCredentials.dropRejectedKeychainCopy(token: "sk-ant-oat01-a") }, true)
        XCTAssertNil(fake.value(service: service, account: copyKey))
        XCTAssertEqual(fake.dialogs, [service])
    }

    /// A login a person allowed, which the Keychain did not take: the copy in
    /// there is the LoginItem helper's, and does not trust this process.
    private func holdALoginInMemory() {
        putClaudeItem(trusted: false)
        fake.put(service: KeychainHelper.service, account: copyKey, value: login("sk-ant-oat01-other"), trusted: false)
        XCTAssertEqual(token(userRead()), "sk-ant-oat01-a")
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "control: it is in use")
        XCTAssertEqual(fake.dialogs, [claude])
    }

    /// OAuth refuses that login while a dialog is up. The delete of the saved
    /// copy is only turned away then, and is not made again with macOS free to
    /// ask: that one would wait for the answer, with the collector pass behind it.
    func test_aRefusedLoginHeldInMemory_isDroppedWithoutWaitingForADialog() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        holdALoginInMemory()
        let dialog = openDialog(clock: clock)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "control: still in use")

        XCTAssertEqual(onWorker("drop") { ClaudeCredentials.dropRejectedKeychainCopy(token: "sk-ant-oat01-a") }, true)
        XCTAssertEqual(fake.stalls, [], "it waited for the dialog")
        XCTAssertNil(token(backgroundRead()), "the refused login is sent again")
        answer(dialog)
    }

    /// Claude Code renews its item, and this app may read it without asking.
    /// The Keychain still takes no copy, so the renewed login is held in place
    /// of the older one, and works on when the item's next version does not
    /// trust this app.
    func test_aLoginReadQuietly_takesThePlaceOfOneHeldInMemory() {
        func renew(to token: String, trusted: Bool, after seconds: TimeInterval) {
            fake.remove(service: claude)
            fake.put(service: claude, value: login(token), trusted: trusted, modified: itemDate.addingTimeInterval(seconds))
        }
        holdALoginInMemory()
        renew(to: "sk-ant-oat01-b", trusted: true, after: 60)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-b")
        renew(to: "sk-ant-oat01-c", trusted: false, after: 120)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-b", "the login read last was not kept")
        XCTAssertEqual(fake.dialogs, [claude])
    }

    /// The copy is of this Mac's Claude Code login, not of one account: it goes
    /// with the last account that may use it. One added before the clean-up gets
    /// its turn counts.
    @MainActor
    func test_removingTheLastClaudeAccountThatMayUseTheLogin_deletesTheCopy() {
        let originalDefaults = ProviderSharedCredentialOwner.defaults
        let originalLock = ProviderSharedCredentialOwner.mutationLock
        let lockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-quiet-\(UUID().uuidString).lock").path
        ProviderSharedCredentialOwner.defaults = nil
        ProviderSharedCredentialOwner.mutationLock = GeminiCredentialMutationLock(lockFilePath: lockPath)
        defer {
            ProviderSharedCredentialOwner.defaults = originalDefaults
            ProviderSharedCredentialOwner.mutationLock = originalLock
            try? FileManager.default.removeItem(atPath: lockPath)
        }
        putClaudeItem(trusted: true)
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        func copyIsThere() -> Bool {
            fake.value(service: KeychainHelper.service, account: copyKey) != nil
                && fake.value(service: KeychainHelper.service, account: copyDateKey) != nil
        }
        XCTAssertTrue(copyIsThere(), "control")

        let state = AppState(
            runtimeEnvironment: TestRuntimeFixtures.productionApp, defaults: defaults("app"), performLaunchSetup: false)
        let first = ProviderConfig(kind: .claude, accountID: UUID())
        let second = ProviderConfig(kind: .claude, accountID: UUID())
        let withItsOwnKey = ProviderConfig(kind: .claude, accountID: UUID(), sharedCredentialFallbackDisabled: true)
        state.providerConfigs = [first, second, withItsOwnKey]

        // The clean-up asks the main thread, which has to be free for it.
        func waitForTheCleanUp() {
            let done = expectation(description: "the clean-up")
            AppState.claudeCopyCleanup.async { done.fulfill() }
            wait(for: [done], timeout: Self.deadline)
        }

        XCTAssertTrue(state.removeProviderAccount(first.accountID))
        waitForTheCleanUp()
        XCTAssertTrue(copyIsThere(), "another account still uses the login")

        XCTAssertTrue(state.removeProviderAccount(second.accountID))
        let replacement = state.addProviderAccount(kind: .claude)
        waitForTheCleanUp()
        XCTAssertTrue(copyIsThere(), "the account added in its place lost the login")

        XCTAssertTrue(state.removeProviderAccount(replacement))
        waitForTheCleanUp()
        XCTAssertNil(fake.value(service: KeychainHelper.service, account: copyKey))
        XCTAssertNil(fake.value(service: KeychainHelper.service, account: copyDateKey))
        XCTAssertEqual(state.providerConfigs.map(\.accountID), [withItsOwnKey.accountID])
        XCTAssertNotNil(fake.value(service: claude), "Claude Code's own item is not CLI Pulse's to delete")
    }

    // MARK: - KeychainHelper

    func test_aQuietLoadOrRead_showsNoDialog() {
        fake.put(service: KeychainHelper.service, account: "key", value: "secret", trusted: false)

        XCTAssertNil(onWorker("load") { KeychainHelper.load(key: "key", quiet: true) } ?? nil)
        XCTAssertEqual(onWorker("read") { KeychainHelper.read(key: "key", quiet: true) }, .locked)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(ownCalls("key").map(\.dialogsAllowed), [false, false])

        XCTAssertEqual(onWorker("load that may ask") { KeychainHelper.load(key: "key") } ?? nil, "secret")
        XCTAssertEqual(onWorker("read that may ask") { KeychainHelper.read(key: "key") }, .value("secret"))
        XCTAssertEqual(fake.dialogs.count, 2, "control: macOS asks about this item")
    }

    func test_aQuietSave_ofAnotherProcessesItem_showsNoDialog() {
        fake.put(service: KeychainHelper.service, account: "key", value: "old", trusted: false)

        XCTAssertEqual(onWorker("save") { KeychainHelper.save(key: "key", value: "new", quiet: true) }, false)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(ownCalls("key").map(\.operation), [.update])
        XCTAssertEqual(fake.value(service: KeychainHelper.service, account: "key"), "old")

        XCTAssertEqual(onWorker("save that may ask") { KeychainHelper.save(key: "key", value: "new") }, true)
        XCTAssertEqual(fake.dialogs.count, 1, "control: macOS asks about this item")
    }

    func test_aQuietSave_ofANewItem_showsNoDialogToUnlockTheKeychain() {
        fake.addsAsk = true

        XCTAssertEqual(onWorker("save") { KeychainHelper.save(key: "key", value: "new", quiet: true) }, false)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(ownCalls("key").map(\.operation), [.update, .add])

        XCTAssertEqual(onWorker("save that may ask") { KeychainHelper.save(key: "key", value: "new") }, true)
        XCTAssertEqual(fake.dialogs.count, 1, "control: macOS asks to unlock it")
    }

    /// Sign Out and Disconnect: a delete may ask, and waits for the answer. Run
    /// quietly it would fail while any dialog is up, and leave the item behind.
    func test_aDelete_andTheLookWhetherAnItemIsThere_mayAsk() {
        fake.put(service: KeychainHelper.service, account: "key", value: "secret", trusted: false)

        XCTAssertEqual(onWorker("is it absent") { KeychainHelper.isAbsent(key: "key") }, false)
        XCTAssertEqual(fake.dialogs, [], "looking whether the item is there asks nothing")
        XCTAssertEqual(onWorker("delete") { KeychainHelper.delete(key: "key") }, true)
        XCTAssertEqual(fake.dialogs.count, 1)
        XCTAssertEqual(onWorker("is it absent now") { KeychainHelper.isAbsent(key: "key") }, true)
        XCTAssertEqual(ownCalls("key").map(\.operation), [.copy, .delete, .copy])
        XCTAssertEqual(ownCalls("key").map(\.dialogsAllowed), [true, true, true])
    }

    /// The other process adds the item between our update and our add.
    func test_aQuietSave_thatFindsTheItemAddedMeanwhile_showsNoDialog() {
        let fake = self.fake, service = KeychainHelper.service
        fake.beforeNextAdd = { fake.put(service: service, account: "key", value: "theirs", trusted: false) }

        XCTAssertEqual(onWorker("save") { KeychainHelper.save(key: "key", value: "ours", quiet: true) }, false)
        XCTAssertEqual(ownCalls("key").map(\.operation), [.update, .add, .update])
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.value(service: service, account: "key"), "theirs")
    }

    // MARK: - Session tokens

    /// The token item is one macOS has to ask about (an App Store install's,
    /// read by the Developer ID app), so a read that ran with the switch off
    /// would come back with nothing, and the app would look signed out.
    func test_aTokenRead_thatOverlapsAQuietRead_waitsForIt_andReturnsTheToken() {
        putClaudeItem(trusted: true)
        fake.put(service: KeychainHelper.service, account: "session-token", value: "token", trusted: false)
        let inside = fake.stopCalls(to: claude)
        let settings = privacy()
        let quiet = spawn("background read") { ClaudeCredentials.readKeychainForTokenResolver(privacy: settings) }
        XCTAssertTrue(inside.waitForCall())

        let load = spawn("token") { KeychainHelper.load(key: "session-token") }
        eventually("the token read waits") { keychain.counts.openWaiting > 0 }
        XCTAssertEqual(ownCalls("session-token").count, 0)

        inside.open()
        XCTAssertEqual(join(load) ?? nil, "token")
        XCTAssertEqual(ownCalls("session-token").map(\.dialogsAllowed), [true])
        XCTAssertEqual(fake.dialogs, [KeychainHelper.service])
        _ = join(quiet)
    }

    func test_tokenReads_amongManyQuietOnes_alwaysReturnTheToken() {
        fake.put(service: KeychainHelper.service, account: "session-token", value: "token", trusted: false)
        fake.put(service: KeychainHelper.service, account: "copy", value: "copy", trusted: true)
        fake.pause = { usleep(UInt32.random(in: 0...500)) }
        let quiet = stream(of: 4) { _ = KeychainHelper.load(key: "copy", quiet: true) }
        let tokens = onWorker("token reads", timeout: 2 * Self.deadline) {
            (0..<100).map { _ in KeychainHelper.load(key: "session-token") }
        }
        stopAndJoin(quiet)
        XCTAssertEqual(tokens?.filter { $0 == "token" }.count, 100)
        XCTAssertEqual(ownCalls("session-token").map(\.dialogsAllowed), Array(repeating: true, count: 100))
        XCTAssertEqual(ownCalls("copy").filter(\.dialogsAllowed).count, 0)
    }

    // MARK: - The project-hash secret

    private let secretService = "com.clipulse.helper"

    private func loadSecret() -> Result<Data, NSError>? {
        onWorker("UserSecret") { Result { try UserSecret.loadOrCreate() }.mapError { $0 as NSError } }
    }

    func test_anotherProcessesSecret_isReadWithoutADialog_andNotReplaced() {
        let theirs = String(repeating: "s", count: 32)
        fake.put(service: secretService, account: "project_hash_secret", value: theirs, trusted: false)

        guard case .failure(let error)? = loadSecret() else { return XCTFail("the secret was read, or a new one made") }
        XCTAssertEqual(error.code, Int(errSecInteractionNotAllowed))
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: secretService).map(\.operation), [.copy], "a second secret was written")
        XCTAssertEqual(fake.calls(to: secretService).map(\.dialogsAllowed), [false])
        XCTAssertEqual(fake.value(service: secretService, account: "project_hash_secret"), theirs)
    }

    func test_aNewSecret_isAddedWithoutADialog() {
        fake.addsAsk = true
        guard case .failure(let error)? = loadSecret() else { return XCTFail("the add asked to unlock the keychain") }
        XCTAssertEqual(error.code, Int(errSecInteractionNotAllowed))
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: secretService).map(\.dialogsAllowed), [false, false])

        fake.addsAsk = false
        guard case .success(let made)? = loadSecret(), case .success(let again)? = loadSecret() else {
            return XCTFail("control: with the keychain unlocked the secret is made, and read back")
        }
        XCTAssertEqual(made.count, 32)
        XCTAssertEqual(made, again)
    }

    // MARK: - Zed's item

    /// Unchanged in 1.64: its dialog is the only way a Zed user grants access.
    func test_zedsItem_isStillAskedAbout_andADenyIsADeny() {
        fake.put(service: ZedCollector.keychainServer, account: "user-1", value: "zed-token", trusted: false)
        XCTAssertEqual(onWorker("presence") { ZedCollector.credentialsPresent() }, true)
        XCTAssertEqual(fake.dialogs, [], "looking whether the item is there asks nothing")
        // Open all the same: refused because some other dialog is up, the look
        // would start Zed's 30-minute pause.
        XCTAssertEqual(fake.calls(to: ZedCollector.keychainServer).map(\.dialogsAllowed), [true])

        fake.answer = .allow
        XCTAssertEqual(onWorker("allowed") { (try? ZedCollector.loadCredentials())?.authorizationHeader } ?? nil, "user-1 zed-token")
        XCTAssertEqual(fake.dialogs.count, 1)
        XCTAssertFalse(ZedKeychainGate.isCoolingDown())

        fake.answer = .deny
        XCTAssertEqual(onWorker("denied") { (try? ZedCollector.loadCredentials()) == nil }, true)
        XCTAssertEqual(fake.dialogs.count, 2)
        XCTAssertTrue(ZedKeychainGate.isCoolingDown())
    }

    // MARK: - The other collectors, while a dialog is up

    /// They would wait for its answer, with the pass behind them, and no
    /// refresh starts another pass until that one returns.
    func test_withADialogUp_zedUsesTheLoginItLastRead() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        fake.put(service: ZedCollector.keychainServer, account: "user-1", value: "zed-token", trusted: true)
        func header() -> String? {
            onWorker("Zed's login") { (try? ZedCollector.loadCredentials())?.authorizationHeader } ?? nil
        }
        func present() -> Bool? { onWorker("Zed's item") { ZedCollector.credentialsPresent() } }
        XCTAssertEqual(header(), "user-1 zed-token")
        let before = fake.calls(to: ZedCollector.keychainServer).count

        let dialog = openDialog(clock: clock)
        XCTAssertEqual(present(), true)
        XCTAssertEqual(header(), "user-1 zed-token")
        ZedKeychainGate.reset()
        XCTAssertEqual(present(), false, "with no login read before, there is none to use")
        XCTAssertNil(header())
        XCTAssertEqual(fake.calls(to: ZedCollector.keychainServer).count, before)
        XCTAssertEqual(fake.stalls, [])
        XCTAssertFalse(ZedKeychainGate.isCoolingDown(), "nobody said no")
        answer(dialog)
        XCTAssertEqual(header(), "user-1 zed-token")
    }

    /// The user signs out of Zed: its item goes, and with it the login read
    /// before. The check without a dialog says so, and is the only one that
    /// runs: an account that is not set up is not collected.
    func test_aZedLoginThatIsGone_isNotUsedOnceADialogIsUp() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        fake.put(service: ZedCollector.keychainServer, account: "user-1", value: "zed-token", trusted: true)
        XCTAssertEqual(zedHeader(), "user-1 zed-token")
        fake.remove(service: ZedCollector.keychainServer, account: "user-1")
        XCTAssertEqual(onWorker("Zed's item") { ZedCollector.credentialsPresent() }, false)
        expectNoZedLoginDuringADialog(clock)
    }

    /// Allowed once, then not: the last answer is the one that counts.
    func test_aZedLoginTheUserDenied_isNotUsedOnceADialogIsUp() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        fake.put(service: ZedCollector.keychainServer, account: "user-1", value: "zed-token", trusted: false)
        for refusal in [FakeKeychain.Answer.deny, .cancel] {
            fake.answer = .allow
            XCTAssertEqual(zedHeader(), "user-1 zed-token", "control")
            fake.answer = refusal
            XCTAssertEqual(
                onWorker("refused") { () -> Bool in
                    do { _ = try ZedCollector.loadCredentials(); return false } catch { return true }
                }, true, "control: \(refusal) is an error")
            fake.answer = .allow
            expectNoZedLoginDuringADialog(clock)
        }
    }

    private func zedHeader() -> String? {
        onWorker("Zed's login") { (try? ZedCollector.loadCredentials())?.authorizationHeader } ?? nil
    }

    private func expectNoZedLoginDuringADialog(_ clock: ManualClock, line: UInt = #line) {
        let dialog = openDialog(for: "another app's item \(UUID().uuidString)", clock: clock)
        XCTAssertEqual(onWorker("Zed's item") { ZedCollector.credentialsPresent() }, false, line: line)
        XCTAssertNil(zedHeader(), "a login the user withdrew is sent to Zed", line: line)
        XCTAssertEqual(fake.stalls, [], line: line)
        answer(dialog)
    }

    /// The other half: an account with tokens of its own goes on with them.
    /// (No shipped build can make such tokens yet.)
    func test_withADialogUp_geminiUsesTheLoginItLastRead() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        let originalDefaults = ProviderSharedCredentialOwner.defaults
        let originalLock = ProviderSharedCredentialOwner.mutationLock
        let lockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-quiet-\(UUID().uuidString).lock").path
        ProviderSharedCredentialOwner.defaults = nil
        ProviderSharedCredentialOwner.mutationLock = GeminiCredentialMutationLock(lockFilePath: lockPath)
        defer {
            releaseAndJoinWorkers()
            ProviderSharedCredentialOwner.defaults = originalDefaults
            ProviderSharedCredentialOwner.mutationLock = originalLock
            try? FileManager.default.removeItem(atPath: lockPath)
        }
        // No login file: the real one would be read, and another account's
        // claimed. So the shared sources are off.
        let config = ProviderConfig(kind: .gemini, accountID: UUID(), sharedCredentialFallbackDisabled: true)
        let expiry = Date().addingTimeInterval(3600).timeIntervalSince1970
        fake.put(
            service: KeychainHelper.service,
            account: GeminiOAuthManager.accountBundleKey(accountID: config.accountID, credentialEpoch: 0),
            value: #"{"version":1,"generation":"\#(UUID().uuidString)","origin":"independent","#
                + #""accessToken":"gem-1","refreshToken":"r","expiry":\#(expiry)}"#,
            trusted: true)
        func accessToken() -> String? {
            onWorker("Gemini") { GeminiCollector().readCredentials(config: config)?.accessToken } ?? nil
        }
        XCTAssertEqual(accessToken(), "gem-1")
        let before = fake.calls(to: KeychainHelper.service).count

        let dialog = openDialog(clock: clock)
        XCTAssertEqual(accessToken(), "gem-1")
        XCTAssertEqual(fake.calls(to: KeychainHelper.service).count, before)
        XCTAssertEqual(fake.stalls, [])
        answer(dialog)
    }

    /// Never looked: the login files may be another account's, so none is used.
    func test_withADialogUp_geminiDoesNotLook() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        let dialog = openDialog(clock: clock)
        let config = ProviderConfig(kind: .gemini, accountID: UUID())
        XCTAssertEqual(onWorker("Gemini") { GeminiCollector().readCredentials(config: config) == nil }, true)
        XCTAssertEqual(fake.stalls, [])
        XCTAssertEqual(fake.calls(to: KeychainHelper.service).count, 0)
        answer(dialog)
    }
}
#endif
