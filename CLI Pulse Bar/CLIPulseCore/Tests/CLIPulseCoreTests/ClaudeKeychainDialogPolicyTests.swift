#if os(macOS)
import Security
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): Claude Code's keychain item is read with macOS's dialog
/// allowed only on a read a person asked for, and then one dialog at a time,
/// off the caller's thread, for a bounded wait.
///
/// On 2026-12-01 a timer refresh's read of the item waited 1 h 57 min on a
/// dialog nobody answered, and every refresh after it was skipped. A
/// background read is now quiet and says when macOS would have had to ask
/// (`ClaudeKeychainMiss.needsApproval`); Refresh, ⌘R and Connect may ask,
/// through `KeychainDialogGate`.
///
/// Every source is injected: the item's date, `SecItemCopyMatching` (a stub
/// that can hold a dialog read open), the clock, the gate, and the app's copy
/// (KeychainHelper's in-memory store under XCTest). No test opens the real item.
final class ClaudeKeychainDialogPolicyTests: XCTestCase {

    private var now = Date(timeIntervalSinceReferenceDate: 3_000_000)
    private var cooldownSuite: String!
    private var privacySuites: [String] = []
    private var gate: KeychainDialogGate!
    private var stub: ItemStub!
    private let itemDate = LockedValue<Date?>(Date(timeIntervalSinceReferenceDate: 2_990_000))
    private let dateQueries = LockedValue(0)
    private var originalItemModified: (() -> Date?)!
    private var originalCopyKeychainItem: ((CFDictionary) -> (OSStatus, CFTypeRef?))!

    override func setUp() {
        super.setUp()
        cooldownSuite = "test.claude-dialog-policy.\(UUID().uuidString)"
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: cooldownSuite)!
        ClaudeCredentials.nowProvider = { [weak self] in self?.now ?? Date() }
        ClaudeCredentials.keychainReadCooldownInterval = 30 * 60
        ClaudeCredentials.clearKeychainReadCooldown()
        ClaudeCredentials.clearCachedKeychainCredentials()

        gate = KeychainDialogGate(label: "test.claude-dialog-policy.\(UUID().uuidString)")
        ClaudeCredentials.keychainDialogGate = gate
        KeychainDialogGate.refreshWait = 0.3
        KeychainDialogGate.connectWait = 0.3

        let itemStub = ItemStub()
        stub = itemStub
        let testGate: KeychainDialogGate = gate
        originalItemModified = ClaudeCredentials.keychainItemModified
        originalCopyKeychainItem = ClaudeCredentials.copyKeychainItem
        let date = itemDate
        let queries = dateQueries
        ClaudeCredentials.keychainItemModified = {
            queries.mutate { $0 += 1 }
            return date.value
        }
        ClaudeCredentials.copyKeychainItem = { query in
            let dict = query as NSDictionary
            let quiet = (dict[kSecUseAuthenticationUI as String] as? String)
                == (kSecUseAuthenticationUIFail as String)
            return itemStub.answer(quiet: quiet, onGateQueue: testGate.isCurrentQueue)
        }
    }

    override func tearDown() {
        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate), "a dialog read was still pending after the test")
        ClaudeCredentials.keychainDialogGate = .shared
        KeychainDialogGate.refreshWait = 60
        KeychainDialogGate.connectWait = 120
        ClaudeCredentials.clearCachedKeychainCredentials()
        ClaudeCredentials.copyKeychainItem = originalCopyKeychainItem
        ClaudeCredentials.keychainItemModified = originalItemModified
        ClaudeCredentials.nowProvider = { Date() }
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard
        UserDefaults().removePersistentDomain(forName: cooldownSuite)
        for suite in privacySuites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    // MARK: - The stub

    /// `SecItemCopyMatching` for Claude Code's item: each read, whether it was
    /// told not to show the dialog and whether it ran on the gate's queue, and
    /// what it answers. A dialog read can be held open until `releaseAsks`.
    /// Called on the gate's queue, so everything is under a lock.
    private final class ItemStub: @unchecked Sendable {
        struct Read: Equatable {
            let quiet: Bool
            let onGateQueue: Bool
        }

        private let lock = NSLock()
        private var recorded: [Read] = []
        private var asked = 0
        private var quietReply: (OSStatus, CFTypeRef?) = (errSecInteractionNotAllowed, nil)
        private var askReply: (OSStatus, CFTypeRef?) = (errSecItemNotFound, nil)
        private var holding = false
        private let askGate = DispatchSemaphore(value: 0)

        var reads: [Read] { lock.withLock { recorded } }
        var quietFlags: [Bool] { reads.map(\.quiet) }
        /// Reads that were allowed to show the dialog.
        var askCalls: Int { lock.withLock { asked } }
        var quietAnswer: (OSStatus, CFTypeRef?) {
            get { lock.withLock { quietReply } }
            set { lock.withLock { quietReply = newValue } }
        }
        var askAnswer: (OSStatus, CFTypeRef?) {
            get { lock.withLock { askReply } }
            set { lock.withLock { askReply = newValue } }
        }
        /// While true, a dialog read waits until `releaseAsks`: a dialog nobody answers.
        var holdsAsks: Bool {
            get { lock.withLock { holding } }
            set { lock.withLock { holding = newValue } }
        }

        func answer(quiet: Bool, onGateQueue: Bool) -> (OSStatus, CFTypeRef?) {
            let holds: Bool = lock.withLock {
                recorded.append(Read(quiet: quiet, onGateQueue: onGateQueue))
                if !quiet { asked += 1 }
                return !quiet && holding
            }
            if holds { askGate.wait() }
            return lock.withLock { quiet ? quietReply : askReply }
        }

        /// The person answers: every dialog read held open returns `askAnswer`.
        func releaseAsks() {
            lock.withLock { holding = false }
            for _ in 0..<4 { askGate.signal() }
        }
    }

    // MARK: - Helpers

    /// Claude Code's item holding `token`, valid until `expiresIn` from now.
    private func item(_ token: String, expiresIn: TimeInterval = 3600) -> (OSStatus, CFTypeRef?) {
        let ms = Int64(now.addingTimeInterval(expiresIn).timeIntervalSince1970 * 1000)
        let json = #"{"claudeAiOauth":{"accessToken":"\#(token)","rateLimitTier":"default_claude_max_5x","expiresAt":\#(ms)}}"#
        return (errSecSuccess, Data(json.utf8) as CFData)
    }

    /// Settings › Privacy with both Claude switches off.
    private func privacy() -> PrivacySettings {
        let suite = "test.claude-dialog-policy.privacy.\(UUID().uuidString)"
        privacySuites.append(suite)
        let settings = PrivacySettings(defaults: UserDefaults(suiteName: suite)!)
        settings.skipClaudeKeychain = false
        return settings
    }

    /// The token resolver's read, as a timer tick or the helper makes it.
    private func backgroundRead() -> ClaudeKeychainLookup {
        ClaudeCredentials.readKeychainForTokenResolver(privacy: privacy())
    }

    /// The same read inside a refresh the user started (Refresh, ⌘R).
    private func userRead() -> ClaudeKeychainLookup {
        let settings = privacy()
        return RefreshInteraction.$current.withValue(.userInitiated) {
            ClaudeCredentials.readKeychainForTokenResolver(privacy: settings)
        }
    }

    /// The Connect button's read: nothing bound (it runs detached).
    private func connectRead() -> ClaudeCredentials.Creds? {
        ClaudeCredentials.readKeychainCredentials(bypassCooldown: true, cacheResult: false)
    }

    /// `userRead` on another thread, so a read that never returned would fail
    /// the test instead of hanging it.
    private func userReadOffTheTestThread(within timeout: TimeInterval = 2) -> ClaudeKeychainLookup? {
        let settings = privacy()
        let result = LockedValue<ClaudeKeychainLookup?>(nil)
        let done = expectation(description: "the dialog read returned")
        DispatchQueue.global().async {
            result.value = RefreshInteraction.$current.withValue(.userInitiated) {
                ClaudeCredentials.readKeychainForTokenResolver(privacy: settings)
            }
            done.fulfill()
        }
        wait(for: [done], timeout: timeout)
        return result.value
    }

    private func token(_ lookup: ClaudeKeychainLookup?) -> String? {
        if case .found(let creds)? = lookup { return creds.accessToken }
        return nil
    }

    private func miss(_ lookup: ClaudeKeychainLookup?) -> ClaudeKeychainMiss? {
        if case .missing(let miss)? = lookup { return miss }
        return nil
    }

    // MARK: - A background read is quiet

    func test_backgroundRead_thatMacOSWouldAskFor_readsQuietly_andSaysApprovalIsNeeded() {
        stub.quietAnswer = (errSecInteractionNotAllowed, nil)
        stub.askAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertEqual(stub.quietFlags, [true], "a background read allowed the dialog")
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown(), "nobody said no")
    }

    func test_backgroundRead_noItem_staysNoItem_anyOtherFailureIsApproval() {
        stub.quietAnswer = (errSecItemNotFound, nil)
        XCTAssertEqual(miss(backgroundRead()), .status(errSecItemNotFound), "no item is still no login")

        stub.quietAnswer = (errSecAuthFailed, nil)
        XCTAssertEqual(miss(backgroundRead()), .needsApproval,
                       "a read that was not allowed to ask cannot have been declined")
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        XCTAssertEqual(stub.quietFlags, [true, true])
    }

    func test_backgroundRead_ofAnItemThisAppMayRead_takesItQuietly() {
        stub.quietAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertEqual(stub.quietFlags, [true])
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a")
        XCTAssertEqual(stub.quietFlags, [true], "the copy, kept with its date, was not used")
    }

    func test_backgroundRead_isStillHeldBackByACooldown() {
        ClaudeCredentials.installKeychainReadCooldown(cause: .rejectedToken)
        stub.quietAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(miss(backgroundRead()), .onCooldown(.rejectedToken))
        XCTAssertEqual(stub.reads, [], "a refused token was read again during its cooldown")
    }

    // MARK: - A read a person asked for may ask, through the gate

    func test_aRefreshTheUserStarted_mayShowTheDialog_throughTheGate() {
        stub.askAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(token(userRead()), "sk-ant-oat01-a")
        XCTAssertEqual(stub.reads, [ItemStub.Read(quiet: false, onGateQueue: true)],
                       "the dialog read must run on the gate's own queue")
        XCTAssertFalse(gate.isBusy)
    }

    func test_connect_mayShowTheDialog_withNothingBound() {
        stub.askAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(connectRead()?.accessToken, "sk-ant-oat01-a")
        XCTAssertEqual(stub.reads, [ItemStub.Read(quiet: false, onGateQueue: true)])
    }

    // MARK: - A dialog nobody answers

    func test_aDialogNobodyAnswers_releasesTheRead_andIsNeverShownTwice() {
        stub.holdsAsks = true
        stub.askAnswer = item("sk-ant-oat01-a")

        // A: Refresh; the dialog stays up.
        let a = userReadOffTheTestThread()
        XCTAssertEqual(miss(a), .needsApproval)
        XCTAssertEqual(stub.askCalls, 1)
        XCTAssertTrue(gate.isBusy, "the unanswered read let go of the gate")
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())

        // B: Refresh again, while the dialog is up: no second dialog, at once.
        let start = Date()
        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2, "B waited behind the open dialog")
        XCTAssertEqual(stub.askCalls, 1, "a second dialog for the same item")
        XCTAssertEqual(stub.reads.count, 1, "B read the item while its dialog was open")

        // C: Connect, while the dialog is up.
        XCTAssertNil(connectRead())
        XCTAssertEqual(stub.askCalls, 1)

        // D: a timer tick, while the dialog is up: not even the item's date.
        let datesBefore = dateQueries.value
        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertEqual(stub.reads.count, 1, "D read the item while its dialog was open")
        XCTAssertEqual(dateQueries.value, datesBefore, "D asked for the item's date while its dialog was open")

        // The person answers, late.
        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))

        // E: the next background refresh has the login, with no read and no dialog.
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "the late answer was dropped")
        XCTAssertEqual(stub.reads.count, 1)
    }

    func test_aLateDeny_armsTheDeclinedCooldown() {
        stub.holdsAsks = true
        stub.askAnswer = (errSecAuthFailed, nil)

        XCTAssertEqual(miss(userReadOffTheTestThread()), .needsApproval)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined,
                       "a Deny after the wait must hold the dialog back as one in time does")
    }

    func test_anotherItemsDialog_makesTheClaudeDialogReadBusy_butNotItsQuietRead() {
        let other = DispatchSemaphore(value: 0)
        defer {
            other.signal()
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        }
        guard case .stillOpen = gate.read(item: "another item", waitingAtMost: 0.05,
                                          { () -> Int in other.wait(); return 0 }, late: { _ in }) else {
            return XCTFail("the other item's read was not left open")
        }
        stub.quietAnswer = (errSecInteractionNotAllowed, nil)
        stub.askAnswer = item("sk-ant-oat01-a")

        let start = Date()
        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        XCTAssertEqual(stub.quietFlags, [true], "another item's dialog stopped a quiet read of this one")

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertEqual(stub.askCalls, 0, "two dialogs at once")
    }

    func test_theItemsDate_isNotAskedWhileItsDialogIsOpen() {
        stub.holdsAsks = true
        XCTAssertEqual(miss(userReadOffTheTestThread()), .needsApproval)
        XCTAssertTrue(gate.isBusy)

        let datesBefore = dateQueries.value
        XCTAssertNil(ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: privacy()))
        XCTAssertEqual(dateQueries.value, datesBefore)

        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        XCTAssertEqual(ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: privacy()), itemDate.value,
                       "control: once the dialog is answered the date is read again")
    }

    // MARK: - Through the refresh entry point

    @MainActor
    func test_throughTheManager_aBackgroundRefreshNeverAsks_aManualOneAsksOnce() async {
        stub.quietAnswer = (errSecInteractionNotAllowed, nil)
        stub.askAnswer = item("sk-ant-oat01-a")
        let manager = DataRefreshManager(api: APIClient(
            supabaseURL: "https://stub.cli-pulse.test",
            supabaseAnonKey: "anon"))
        let settings = privacy()
        let seen = LockedValue<ClaudeKeychainLookup?>(nil)

        // The timer, the adaptive tick and the helper's notice.
        await manager.requestRefresh {
            seen.value = ClaudeCredentials.readKeychainForTokenResolver(privacy: settings)
        }.value
        XCTAssertEqual(miss(seen.value), .needsApproval)
        XCTAssertEqual(stub.quietFlags, [true])

        // Refresh and ⌘R.
        await manager.requestRefresh(.userInitiated) {
            seen.value = ClaudeCredentials.readKeychainForTokenResolver(privacy: settings)
        }.value
        XCTAssertEqual(token(seen.value), "sk-ant-oat01-a")
        XCTAssertEqual(stub.quietFlags, [true, false])
        XCTAssertEqual(stub.askCalls, 1)
    }
}
#endif
