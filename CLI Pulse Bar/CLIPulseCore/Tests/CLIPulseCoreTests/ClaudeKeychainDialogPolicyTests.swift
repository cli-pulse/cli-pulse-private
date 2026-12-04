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
/// through `KeychainDialogGate`, and only while no other read holds the item.
///
/// Every source is injected: the item's date (a stub that can stop a read at
/// a barrier), the item's read (a stub that can hold a dialog read open), the
/// clock, the gate, and the app's copy (KeychainHelper's in-memory store under
/// XCTest). That a quiet read shows no dialog is `KeychainQuietReadTests`. No
/// test opens the real item: every read runs on a worker with its own
/// deadline, every worker is joined before `tearDown` puts the real readers
/// back, and a real reader reached under XCTest reads nothing and is noted
/// (`KeychainTestBoundary`), which `tearDown` checks.
final class ClaudeKeychainDialogPolicyTests: XCTestCase {

    private var now = Date(timeIntervalSinceReferenceDate: 3_000_000)
    private var cooldownSuite: String!
    private var privacySuites: [String] = []
    private var gate: KeychainDialogGate!
    private var stub: ItemStub!
    private var dates: DateStub!
    private var workers: DispatchGroup!
    private var refusedAtStart = 0
    private var originalItemModified: (() -> Date?)!
    private var originalCopyKeychainItem: ((CFDictionary, KeychainInteraction.Mode) -> (OSStatus, CFTypeRef?))!

    override func setUp() {
        super.setUp()
        refusedAtStart = KeychainTestBoundary.refusedCalls(for: "Claude Code-credentials")
        workers = DispatchGroup()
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
        let dateStub = DateStub()
        stub = itemStub
        dates = dateStub
        let testGate: KeychainDialogGate = gate
        originalItemModified = ClaudeCredentials.keychainItemModified
        originalCopyKeychainItem = ClaudeCredentials.copyKeychainItem
        ClaudeCredentials.keychainItemModified = { dateStub.read() }
        ClaudeCredentials.copyKeychainItem = { _, mode in
            itemStub.answer(quiet: mode == .quiet, onGateQueue: testGate.isCurrentQueue)
        }
    }

    override func tearDown() {
        // Every read a test started ends before the real readers come back.
        stub.releaseAsks()
        dates.openBarrier()
        XCTAssertEqual(workers.wait(timeout: .now() + 5), .success, "a read on a worker did not end")
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate), "a dialog read was still pending after the test")
        XCTAssertEqual(KeychainTestBoundary.refusedCalls(for: "Claude Code-credentials"), refusedAtStart,
                       "a read got past the stubs")
        ClaudeCredentials.keychainDialogGate = .shared
        KeychainDialogGate.refreshWait = 60
        KeychainDialogGate.connectWait = 120
        ClaudeCredentials.connectRetryWindow = 2
        ClaudeCredentials.clearCachedKeychainCredentials()
        ClaudeCredentials.copyKeychainItem = originalCopyKeychainItem
        ClaudeCredentials.keychainItemModified = originalItemModified
        ClaudeCredentials.nowProvider = { Date() }
        ClaudeCredentials.cooldownDefaults = UserDefaults(suiteName: "group.yyh.CLI-Pulse") ?? .standard
        UserDefaults().removePersistentDomain(forName: cooldownSuite)
        for suite in privacySuites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    // MARK: - The stubs

    /// The read of Claude Code's item: each one, whether it was a quiet one
    /// and whether it ran on the gate's queue, and what it answers. A dialog read can be held open until `releaseAsks`.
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
            // Bounded, so a test that forgot to answer cannot hang the suite.
            if holds { _ = askGate.wait(timeout: .now() + 10) }
            return lock.withLock { quiet ? quietReply : askReply }
        }

        /// The person answers: every dialog read held open returns `askAnswer`.
        func releaseAsks() {
            lock.withLock { holding = false }
            for _ in 0..<8 { askGate.signal() }
        }
    }

    /// The item's modification date (attributes only): how often it was
    /// asked for, and a barrier that stops the next read of it until
    /// `openBarrier`, after saying it got there (`entered`).
    private final class DateStub: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        private var armed = false
        private let barrier = DispatchSemaphore(value: 0)
        private var modified: Date? = Date(timeIntervalSinceReferenceDate: 2_990_000)
        /// Set it to say that Claude Code has rewritten the item.
        var date: Date? {
            get { lock.withLock { modified } }
            set { lock.withLock { modified = newValue } }
        }
        /// Signalled when a read reaches the barrier.
        let entered = DispatchSemaphore(value: 0)

        var queries: Int { lock.withLock { asked } }

        /// The next read of the date (only that one) stops at the barrier.
        func armBarrier() { lock.withLock { armed = true } }

        func openBarrier() {
            lock.withLock { armed = false }
            for _ in 0..<8 { barrier.signal() }
        }

        func read() -> Date? {
            let stops: Bool = lock.withLock {
                asked += 1
                defer { armed = false }
                return armed
            }
            if stops {
                entered.signal()
                // Bounded, so a test that forgot to open it cannot hang the suite.
                _ = barrier.wait(timeout: .now() + 10)
            }
            return date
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

    /// A read started on a worker: fulfilled when it returns, with its result.
    private struct Spawned<T> {
        let done: XCTestExpectation
        let result: LockedValue<T?>
    }

    /// `body` on a worker, joined in `tearDown`; returns at once.
    private func spawn<T>(_ name: String, _ body: @escaping () -> T) -> Spawned<T> {
        let result = LockedValue<T?>(nil)
        let done = expectation(description: name)
        let group: DispatchGroup = workers
        group.enter()
        DispatchQueue.global().async {
            result.value = body()
            done.fulfill()
            group.leave()
        }
        return Spawned(done: done, result: result)
    }

    /// `body` on a worker; its result, or nil when it has not returned within
    /// `timeout` seconds (the test then fails instead of hanging).
    private func onWorker<T>(_ name: String, timeout: TimeInterval = 2, _ body: @escaping () -> T) -> T? {
        let spawned = spawn(name, body)
        wait(for: [spawned.done], timeout: timeout)
        return spawned.result.value
    }

    /// The token resolver's read, as a timer tick or the helper makes it.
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

    /// The Connect button's read: nothing bound (it runs detached).
    private func connectRead() -> ClaudeCredentials.Creds? {
        onWorker("Connect") { ClaudeCredentials.readKeychainCredentials(bypassCooldown: true, cacheResult: false) } ?? nil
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
        XCTAssertEqual(miss(userRead()), .needsApproval)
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
        let datesBefore = dates.queries
        XCTAssertEqual(miss(backgroundRead()), .needsApproval)
        XCTAssertEqual(stub.reads.count, 1, "D read the item while its dialog was open")
        XCTAssertEqual(dates.queries, datesBefore, "D asked for the item's date while its dialog was open")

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

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined,
                       "a Deny after the wait must hold the dialog back as one in time does")
    }

    func test_anotherItemsDialog_makesTheClaudeDialogReadBusy_butNotItsQuietRead() {
        let other = DispatchSemaphore(value: 0)
        let gate = self.gate!
        defer {
            other.signal()
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        }
        let opened = onWorker("another item's unanswered dialog") {
            gate.read(item: "another item", waitingAtMost: 0.05,
                      { () -> Int in _ = other.wait(timeout: .now() + 10); return 0 }, late: { _ in })
        }
        guard case .stillOpen? = opened else { return XCTFail("the other item's read was not left open") }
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
        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertTrue(gate.isBusy)

        let settings = privacy()
        let datesBefore = dates.queries
        XCTAssertNil(onWorker("the renewal's date read") { ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: settings) } ?? nil)
        XCTAssertEqual(dates.queries, datesBefore)

        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        XCTAssertEqual(ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: settings), dates.date,
                       "control: once the dialog is answered the date is read again")
    }

    // MARK: - A read in progress and a dialog for the same item (barriers)

    /// A timer tick's read found no dialog open and is in the middle of
    /// reading (stopped at the item's date). Connect, now, must not open the
    /// dialog for the item under it: whether macOS holds the tick's read
    /// behind an open dialog is not known, and a read that decided "no dialog
    /// is open" must still be right when it reads.
    func test_aBackgroundReadInProgress_keepsConnectFromOpeningTheItemsDialog() {
        stub.quietAnswer = (errSecInteractionNotAllowed, nil)
        stub.askAnswer = item("sk-ant-oat01-a")
        dates.armBarrier()
        let settings = privacy()
        let tick = spawn("timer tick's read") { ClaudeCredentials.readKeychainForTokenResolver(privacy: settings) }
        XCTAssertEqual(dates.entered.wait(timeout: .now() + 2), .success, "the tick's read never reached the item's date")

        XCTAssertNil(connectRead(), "Connect opened the dialog while another read was in the middle of the item")
        XCTAssertEqual(stub.askCalls, 0, "a dialog for an item another read was reading")
        XCTAssertFalse(gate.isBusy)

        dates.openBarrier()
        wait(for: [tick.done], timeout: 2)
        XCTAssertEqual(miss(tick.result.value), .needsApproval)
        XCTAssertEqual(stub.quietFlags, [true], "the tick's read went on quietly")

        // With nothing else on the item, Connect opens its dialog.
        XCTAssertEqual(connectRead()?.accessToken, "sk-ant-oat01-a")
        XCTAssertEqual(stub.askCalls, 1)
    }

    /// The same for the renewal's look at the item's date and a Refresh.
    func test_theRenewalsDateRead_keepsARefreshFromOpeningTheItemsDialog() {
        stub.askAnswer = item("sk-ant-oat01-a")
        dates.armBarrier()
        let settings = privacy()
        let renewal = spawn("the renewal's date read") { ClaudeCredentials.keychainItemModifiedIfAllowed(privacy: settings) }
        XCTAssertEqual(dates.entered.wait(timeout: .now() + 2), .success, "the renewal never reached the item's date")

        XCTAssertEqual(miss(userRead()), .needsApproval)
        XCTAssertEqual(stub.askCalls, 0, "a dialog for an item whose date was being read")

        dates.openBarrier()
        wait(for: [renewal.done], timeout: 2)
        XCTAssertEqual(renewal.result.value ?? nil, dates.date)

        XCTAssertEqual(token(userRead()), "sk-ant-oat01-a")
        XCTAssertEqual(stub.askCalls, 1)
    }

    // MARK: - "Connect Claude Code" in "Finish setup" (1.65)

    /// The setup card's read, as its worker makes it: nothing bound.
    private func connectKeepingLogin() -> ClaudeCredentials.LoginAnswer? {
        onWorker("Connect in Finish setup") { ClaudeCredentials.connectKeepingLogin() }
    }

    func test_setupConnect_asksOnce_andTheRefreshAfterItAsksNothing() {
        stub.askAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(connectKeepingLogin(), .allowed)
        XCTAssertEqual(stub.reads, [ItemStub.Read(quiet: false, onGateQueue: true)])

        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "the login was not kept")
        XCTAssertEqual(connectKeepingLogin(), .allowed)
        XCTAssertEqual(stub.reads.count, 1, "a copy that is still Claude Code's login was read again")
    }

    /// The person clicks because the quota is gone: their login was renewed
    /// since the copy was taken. Handing out the old copy would show no dialog
    /// and change nothing.
    func test_setupConnect_doesNotTakeAnExpiredCopyForAnAnswer() {
        stub.askAnswer = item("sk-ant-oat01-old", expiresIn: 60)
        XCTAssertEqual(connectKeepingLogin(), .allowed)

        now = now.addingTimeInterval(3600)
        dates.date = Date(timeIntervalSinceReferenceDate: 2_999_000)
        stub.askAnswer = item("sk-ant-oat01-new")
        XCTAssertEqual(miss(backgroundRead()), .needsApproval, "control: a background read cannot have it")

        XCTAssertEqual(connectKeepingLogin(), .allowed)
        XCTAssertEqual(stub.askCalls, 2, "the click showed no dialog")
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-new")
    }

    /// After a Deny nothing asks on its own for 30 minutes, Refresh included.
    /// This button does, once for each click.
    func test_setupConnect_afterADeny_onlyAnotherClickAsks() {
        stub.askAnswer = (errSecAuthFailed, nil)
        XCTAssertEqual(connectKeepingLogin(), .declined)
        XCTAssertEqual(ClaudeCredentials.activeKeychainReadCooldown(), .declined)

        XCTAssertEqual(miss(userRead()), .onCooldown(.declined))
        XCTAssertEqual(stub.askCalls, 1, "Refresh asked again after a Deny")

        stub.askAnswer = item("sk-ant-oat01-a")
        XCTAssertEqual(connectKeepingLogin(), .allowed)
        XCTAssertEqual(stub.askCalls, 2)
        XCTAssertNil(ClaudeCredentials.activeKeychainReadCooldown())
    }

    func test_setupConnect_thatNobodyAnswers_isNotShownTwice_andKeepsTheLateAnswer() {
        stub.holdsAsks = true
        stub.askAnswer = item("sk-ant-oat01-a")

        XCTAssertEqual(connectKeepingLogin(), .waiting)
        XCTAssertEqual(connectKeepingLogin(), .waiting)
        XCTAssertEqual(stub.askCalls, 1, "a second dialog over the first")

        stub.releaseAsks()
        XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        XCTAssertEqual(token(backgroundRead()), "sk-ant-oat01-a", "the late Allow was lost")
        XCTAssertEqual(stub.askCalls, 1)
    }

    /// A refresh that reads the item quietly has it for a moment. No dialog is
    /// up, so "answer it there" would be false: the click waits and asks.
    func test_setupConnect_waitsForAQuietRead_insteadOfSayingADialogIsOpen() throws {
        stub.askAnswer = item("sk-ant-oat01-a")
        let hold = try XCTUnwrap(gate.admit(item: "Claude Code-credentials"))
        let connect = spawn("Connect while a quiet read has the item") { ClaudeCredentials.connectKeepingLogin() }
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(stub.askCalls, 0, "a dialog for an item another read had")
        hold.release()
        wait(for: [connect.done], timeout: 3)
        XCTAssertEqual(connect.result.value, .allowed)
        XCTAssertEqual(stub.askCalls, 1)
    }

    func test_setupConnect_givesUpOnAReadThatNeverEnds() throws {
        ClaudeCredentials.connectRetryWindow = 0.2
        let hold = try XCTUnwrap(gate.admit(item: "Claude Code-credentials"))
        defer { hold.release() }
        XCTAssertEqual(connectKeepingLogin(), .waiting)
        XCTAssertEqual(stub.askCalls, 0)
    }

    func test_setupConnect_saysWhatIsWrongWithTheLogin() {
        stub.askAnswer = (errSecItemNotFound, nil)
        XCTAssertEqual(connectKeepingLogin(), .notFound)
        stub.askAnswer = (errSecSuccess, Data("{}".utf8) as CFData)
        XCTAssertEqual(connectKeepingLogin(), .notFound)
        stub.askAnswer = item("sk-ant-oat01-a", expiresIn: -60)
        XCTAssertEqual(connectKeepingLogin(), .expired)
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
