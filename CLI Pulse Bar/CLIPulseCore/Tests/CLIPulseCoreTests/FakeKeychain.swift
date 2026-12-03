#if os(macOS)
import Foundation
import Security
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): a keychain in memory, put below `KeychainInteraction`, so the
/// code under test is everything the app ships above `SecItem…`.
///
/// It answers as macOS 27.2.1 was measured to for an item in the login
/// keychain that does not trust this process:
///  - with the process's dialogs allowed, a dialog (counted in `dialogs`), and
///    then whatever the person chose (`answer`);
///  - with them not allowed, `errSecAuthFailed`, at once;
///  - whatever `kSecUseAuthenticationUI` says: it changes nothing.
/// An item's attributes are not behind its access list.
///
/// While a dialog is up, every other call waits until it is answered, whatever
/// it is for, as the calls of one process do (`stalls`). Only the main thread
/// does not really wait here: the test would hang where the app would. It is
/// told that macOS could not ask, and the call counts as a stall on it.
///
/// It also checks what no status shows: that the switch is never set while a
/// call runs, and that no two calls run that need it different ways
/// (`violations`).
final class FakeKeychain: @unchecked Sendable {
    /// What the person in front of the dialog chooses.
    enum Answer {
        case allow
        case deny
        case cancel

        var status: OSStatus {
            switch self {
            case .allow: return errSecSuccess
            case .deny: return errSecAuthFailed
            case .cancel: return errSecUserCanceled
            }
        }
    }

    enum Operation: Equatable { case copy, update, add, delete }

    /// A call that reached the keychain.
    struct Call {
        let operation: Operation
        /// The item's service, or server.
        let service: String
        let account: String?
        /// The secret was asked for, not only attributes.
        let wantsSecret: Bool
        /// The process's switch when the call began.
        let dialogsAllowed: Bool
        /// `kSecUseAuthenticationUIFail` was in the query.
        let saysUIFail: Bool
    }

    /// Stops calls until `open()`; a dialog nobody answers, or a call that hangs.
    final class Barrier: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private let arrived = DispatchSemaphore(value: 0)
        private let exit = DispatchSemaphore(value: 0)

        /// Waits for a call to reach the barrier.
        func waitForCall(timeout: TimeInterval = 30) -> Bool {
            arrived.wait(timeout: .now() + timeout) == .success
        }

        func open() {
            lock.withLock { isOpen = true }
            for _ in 0..<64 { exit.signal() }
        }

        fileprivate func stop() {
            arrived.signal()
            if lock.withLock({ isOpen }) { return }
            // Bounded, so a barrier nobody opens cannot hang the suite. Every
            // test's tearDown opens them all.
            _ = exit.wait(timeout: .now() + 120)
        }
    }

    /// A call that came while another call's dialog was up.
    struct Stall: Equatable {
        let service: String
        let onMainThread: Bool
    }

    private struct Item {
        let service: String
        let account: String
        var value: Data
        var modified: Date
        /// This process is on the item's access list.
        var trusted: Bool
    }

    private let lock = NSLock()
    private var items: [Item] = []
    private var recorded: [Call] = []
    private var asked: [String] = []
    private var sets: [Bool] = []
    private var problems: [String] = []
    private var switchOn = true
    /// The switch as each call now running found it.
    private var running: [Bool] = []
    private var callBarriers: [String: Barrier] = [:]
    /// By the service of the item the dialog is for; nil for every dialog.
    private var dialogBarriers: [String?: Barrier] = [:]
    private var stalled: [Stall] = []
    /// Signalled when a dialog is answered. `dialogIsUp` is under it.
    private let answered = NSCondition()
    private var dialogIsUp = false
    private var reply = Answer.allow
    private var offFails = false
    private var onFails = false
    private var locked = false
    private var addHook: (() -> Void)?
    private var pauseHook: (@Sendable () -> Void)?

    // MARK: - Setting it up

    func put(
        service: String, account: String = "someone", value: String, trusted: Bool,
        modified: Date = Date(timeIntervalSinceReferenceDate: 2_990_000)
    ) {
        lock.withLock {
            items.append(Item(service: service, account: account, value: Data(value.utf8),
                              modified: modified, trusted: trusted))
        }
    }

    /// The app that wrote the item deletes it: signed out, or about to write it
    /// anew.
    func remove(service: String, account: String = "someone") {
        lock.withLock { items.removeAll { $0.service == service && $0.account == account } }
    }

    var answer: Answer {
        get { lock.withLock { reply } }
        set { lock.withLock { reply = newValue } }
    }
    /// Turning the switch off, or back on, fails and leaves it as it was.
    var failsTurningOff: Bool {
        get { lock.withLock { offFails } }
        set { lock.withLock { offFails = newValue } }
    }
    var failsTurningOn: Bool {
        get { lock.withLock { onFails } }
        set { lock.withLock { onFails = newValue } }
    }
    /// The login keychain is locked: adding an item asks for its password.
    var addsAsk: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }
    /// Runs once, as the next add begins: another process getting there first.
    var beforeNextAdd: (() -> Void)? {
        get { lock.withLock { addHook } }
        set { lock.withLock { addHook = newValue } }
    }
    /// Runs inside every call, to make it take time.
    var pause: (@Sendable () -> Void)? {
        get { lock.withLock { pauseHook } }
        set { lock.withLock { pauseHook = newValue } }
    }

    /// Every call for `service` stops inside until the barrier opens.
    func stopCalls(to service: String) -> Barrier {
        lock.withLock {
            let barrier = Barrier()
            callBarriers[service] = barrier
            return barrier
        }
    }

    /// Every dialog, or those for `service`, stays up until the barrier opens.
    func holdDialogs(for service: String? = nil) -> Barrier {
        lock.withLock {
            let barrier = Barrier()
            dialogBarriers[service] = barrier
            return barrier
        }
    }

    func openBarriers() {
        let all = lock.withLock { Array(callBarriers.values) + Array(dialogBarriers.values) }
        all.forEach { $0.open() }
    }

    // MARK: - What happened

    /// The service of each dialog shown, in order.
    var dialogs: [String] { lock.withLock { asked } }
    var allCalls: [Call] { lock.withLock { recorded } }
    /// Each successful set of the switch.
    var switchSets: [Bool] { lock.withLock { sets } }
    var violations: [String] { lock.withLock { problems } }
    /// Each call that had to wait for another one's dialog.
    var stalls: [Stall] { lock.withLock { stalled } }

    func calls(to service: String, account: String? = nil) -> [Call] {
        allCalls.filter { $0.service == service && (account == nil || $0.account == account) }
    }

    func value(service: String, account: String = "someone") -> String? {
        lock.withLock {
            items.first { $0.service == service && $0.account == account }
                .flatMap { String(data: $0.value, encoding: .utf8) }
        }
    }

    // MARK: - The calls

    var raw: KeychainInteraction.Raw {
        KeychainInteraction.Raw(
            copyMatching: { [self] query, result in copy(query as NSDictionary, result) },
            update: { [self] query, attributes in update(query as NSDictionary, attributes as NSDictionary) },
            add: { [self] attributes in add(attributes as NSDictionary) },
            delete: { [self] query in delete(query as NSDictionary) },
            setDialogsAllowed: { [self] allowed in set(allowed) })
    }

    private func set(_ allowed: Bool) -> OSStatus {
        lock.withLock {
            if allowed ? onFails : offFails { return errSecNotAvailable }
            if !running.isEmpty, allowed != switchOn {
                problems.append("the switch was set to \(allowed) while \(running.count) call(s) ran")
            }
            switchOn = allowed
            sets.append(allowed)
            return errSecSuccess
        }
    }

    private func copy(_ query: NSDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        let wantsSecret = query[kSecReturnData as String] as? Bool ?? false
        let wantsAttributes = query[kSecReturnAttributes as String] as? Bool ?? false
        let call = enter(.copy, query, wantsSecret: wantsSecret)
        defer { leave(call) }
        guard passesOpenDialog(call) else { return errSecInteractionNotAllowed }
        guard let item = find(query) else { return errSecItemNotFound }
        if wantsSecret {
            let status = open(item, call)
            guard status == errSecSuccess else { return status }
        }
        let value = item.value as CFData
        if wantsAttributes {
            var attributes: [String: Any] = [
                kSecAttrAccount as String: item.account,
                kSecAttrModificationDate as String: item.modified,
            ]
            if wantsSecret { attributes[kSecValueData as String] = value }
            result?.pointee = attributes as CFDictionary
        } else if wantsSecret {
            result?.pointee = value
        }
        return errSecSuccess
    }

    private func update(_ query: NSDictionary, _ attributes: NSDictionary) -> OSStatus {
        let call = enter(.update, query, wantsSecret: true)
        defer { leave(call) }
        guard passesOpenDialog(call) else { return errSecInteractionNotAllowed }
        guard let item = find(query) else { return errSecItemNotFound }
        let status = open(item, call)
        guard status == errSecSuccess else { return status }
        guard let value = attributes[kSecValueData as String] as? Data else { return errSecParam }
        lock.withLock {
            if let index = items.firstIndex(where: { Self.matches($0, query) }) { items[index].value = value }
        }
        return errSecSuccess
    }

    private func add(_ attributes: NSDictionary) -> OSStatus {
        let hook: (() -> Void)? = lock.withLock { defer { addHook = nil }; return addHook }
        hook?()
        let call = enter(.add, attributes, wantsSecret: false)
        defer { leave(call) }
        guard passesOpenDialog(call) else { return errSecInteractionNotAllowed }
        if addsAsk {
            guard call.dialogsAllowed else { return errSecInteractionNotAllowed }
            let status = ask(call.service)
            guard status == errSecSuccess else { return status }
        }
        guard let service = attributes[kSecAttrService as String] as? String,
              let account = attributes[kSecAttrAccount as String] as? String,
              let value = attributes[kSecValueData as String] as? Data else { return errSecParam }
        return lock.withLock {
            if items.contains(where: { $0.service == service && $0.account == account }) { return errSecDuplicateItem }
            items.append(Item(service: service, account: account, value: value, modified: Date(), trusted: true))
            return errSecSuccess
        }
    }

    private func delete(_ query: NSDictionary) -> OSStatus {
        let call = enter(.delete, query, wantsSecret: false)
        defer { leave(call) }
        guard passesOpenDialog(call) else { return errSecInteractionNotAllowed }
        guard let item = find(query) else { return errSecItemNotFound }
        let status = open(item, call)
        guard status == errSecSuccess else { return status }
        lock.withLock { items.removeAll { Self.matches($0, query) } }
        return errSecSuccess
    }

    /// Past the item's access list, or not.
    private func open(_ item: Item, _ call: Call) -> OSStatus {
        if item.trusted { return errSecSuccess }
        return call.dialogsAllowed ? ask(item.service) : errSecAuthFailed
    }

    private func ask(_ service: String) -> OSStatus {
        waitForAnswer { dialogIsUp = true }
        defer {
            answered.lock()
            dialogIsUp = false
            answered.broadcast()
            answered.unlock()
        }
        let barrier: Barrier? = lock.withLock {
            asked.append(service)
            return dialogBarriers[service] ?? dialogBarriers[nil]
        }
        barrier?.stop()
        return answer.status
    }

    /// Waits while a dialog is up, then runs `body`, with nobody in between.
    /// Bounded like the barriers.
    private func waitForAnswer(then body: () -> Void = {}) {
        let end = Date().addingTimeInterval(120)
        answered.lock()
        defer { answered.unlock() }
        while dialogIsUp, Date() < end { _ = answered.wait(until: end) }
        body()
    }

    /// A call arriving: waits for the dialog that is up, if one is. False on
    /// the main thread, which does not wait.
    private func passesOpenDialog(_ call: Call) -> Bool {
        answered.lock()
        let isUp = dialogIsUp
        answered.unlock()
        guard isUp else { return true }
        let onMainThread = Thread.isMainThread
        lock.withLock { stalled.append(Stall(service: call.service, onMainThread: onMainThread)) }
        guard !onMainThread else { return false }
        waitForAnswer()
        return true
    }

    // MARK: - Every call, in and out

    private func enter(_ operation: Operation, _ query: NSDictionary, wantsSecret: Bool) -> Call {
        let service = (query[kSecAttrService as String] ?? query[kSecAttrServer as String]) as? String ?? "?"
        let (call, barrier, pause): (Call, Barrier?, (@Sendable () -> Void)?) = lock.withLock {
            let call = Call(
                operation: operation, service: service, account: query[kSecAttrAccount as String] as? String,
                wantsSecret: wantsSecret, dialogsAllowed: switchOn,
                saysUIFail: (query[kSecUseAuthenticationUI as String] as? String)
                    == (kSecUseAuthenticationUIFail as String))
            if running.contains(!switchOn) {
                problems.append("\(service): ran beside a call that needs the switch the other way")
            }
            recorded.append(call)
            running.append(switchOn)
            return (call, callBarriers[service], pauseHook)
        }
        pause?()
        barrier?.stop()
        return call
    }

    private func leave(_ call: Call) {
        lock.withLock {
            if switchOn != call.dialogsAllowed { problems.append("\(call.service): the switch changed while it ran") }
            if let index = running.firstIndex(of: call.dialogsAllowed) { running.remove(at: index) }
        }
    }

    private func find(_ query: NSDictionary) -> Item? {
        lock.withLock { items.first { Self.matches($0, query) } }
    }

    private static func matches(_ item: Item, _ query: NSDictionary) -> Bool {
        let service = (query[kSecAttrService as String] ?? query[kSecAttrServer as String]) as? String
        let account = query[kSecAttrAccount as String] as? String
        return item.service == service && (account == nil || item.account == account)
    }
}

/// A clock that stands still until a test moves it.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 1_000_000_000_000
    private var looks = 0

    var now: @Sendable () -> UInt64 { { [self] in lock.withLock { looks += 1; return nanoseconds } } }
    /// How often it was read.
    var reads: Int { lock.withLock { looks } }

    func advance(_ seconds: UInt64) { lock.withLock { nanoseconds += seconds * 1_000_000_000 } }
}

/// Runs each test with a `KeychainInteraction` of its own on a `FakeKeychain`.
///
/// Every call a test makes runs on a worker with a deadline, and every worker
/// is released and joined before anything is put back, so a rule that stopped
/// holding fails the test instead of hanging the suite.
///
/// The deadlines are for that only: CI's machines are slow and busy, so they
/// are far longer than anything here takes, and no test passes by being quick.
/// `KeychainInteraction`'s own limits are out of the way (`noLimit`) unless a
/// test is about one; then the test moves the clock, or waits for a limit that
/// only has to pass.
class FakeKeychainTestCase: XCTestCase {
    /// Longer than any test runs.
    static let noLimit: TimeInterval = 100_000
    static let deadline: TimeInterval = 30

    private(set) var fake = FakeKeychain()
    private(set) var keychain = KeychainInteraction.live
    private var workers = DispatchGroup()

    /// Whether the app's own calls reach the fake. Then a call some earlier
    /// test left running reaches it too, so such a test looks at the items it
    /// put there, never at every call.
    var installsItInTheApp: Bool { false }

    override func setUp() {
        super.setUp()
        fake = FakeKeychain()
        workers = DispatchGroup()
        limits()
    }

    override func tearDown() {
        releaseAndJoinWorkers()
        XCTAssertEqual(fake.violations, [])
        keychain = .live
        KeychainInteraction.shared = .live
        super.tearDown()
    }

    /// Ends every call a test started. Called before anything those calls use
    /// is put back; calling it again does nothing.
    func releaseAndJoinWorkers() {
        fake.openBarriers()
        XCTAssertEqual(workers.wait(timeout: .now() + 2 * Self.deadline), .success, "a call on a worker did not end")
    }

    /// The limits a test is about; the others out of the way.
    func limits(
        dialogAfter: TimeInterval = noLimit, quietWait: TimeInterval = noLimit, stuckAfter: TimeInterval = noLimit,
        clock: ManualClock? = nil
    ) {
        if let clock {
            keychain = KeychainInteraction(
                raw: fake.raw, dialogAfter: dialogAfter, quietWait: quietWait, stuckAfter: stuckAfter, now: clock.now)
        } else {
            keychain = KeychainInteraction(
                raw: fake.raw, dialogAfter: dialogAfter, quietWait: quietWait, stuckAfter: stuckAfter)
        }
        if installsItInTheApp { KeychainInteraction.shared = keychain }
    }

    struct Spawned<T> {
        let done: XCTestExpectation
        let result: LockedValue<T?>
    }

    /// `body` on a worker, joined in `tearDown`; returns at once.
    func spawn<T>(_ name: String, _ body: @escaping () -> T) -> Spawned<T> {
        let result = LockedValue<T?>(nil)
        let done = expectation(description: name)
        let group = workers
        group.enter()
        DispatchQueue.global().async {
            result.value = body()
            done.fulfill()
            group.leave()
        }
        return Spawned(done: done, result: result)
    }

    /// What `spawned` returned, or nil when it has not by the deadline (the
    /// test then fails).
    func join<T>(_ spawned: Spawned<T>, timeout: TimeInterval = deadline) -> T? {
        wait(for: [spawned.done], timeout: timeout)
        return spawned.result.value
    }

    func onWorker<T>(_ name: String, timeout: TimeInterval = deadline, _ body: @escaping () -> T) -> T? {
        join(spawn(name, body), timeout: timeout)
    }

    /// `body` over and over on `count` threads until `stop()`, once every one
    /// of them has run it: a thread that had to wait for a processor does not
    /// count as part of the stream before that.
    func stream(of count: Int, _ body: @escaping () -> Void) -> Stream {
        let stream = Stream(count: count)
        stream.threads = (0..<count).map { thread in
            spawn("stream \(thread)") {
                while !stream.stopped.value, Date() < stream.end {
                    body()
                    stream.rounds.mutate { $0[thread] += 1 }
                }
            }
        }
        eventually("every thread of the stream runs") { stream.rounds.value.allSatisfy { $0 > 0 } }
        return stream
    }

    final class Stream {
        fileprivate let stopped = LockedValue(false)
        fileprivate let rounds: LockedValue<[Int]>
        /// So that a test that failed to stop it does not leave it running.
        fileprivate let end = Date().addingTimeInterval(4 * FakeKeychainTestCase.deadline)
        fileprivate var threads: [Spawned<Void>] = []

        fileprivate init(count: Int) { rounds = LockedValue(Array(repeating: 0, count: count)) }
    }

    func stopAndJoin(_ stream: Stream) {
        stream.stopped.value = true
        for thread in stream.threads { XCTAssertNotNil(join(thread)) }
    }

    /// A dialog of this process for `service`, up until `answer()`: an open
    /// read of an item that does not trust it.
    struct OpenDialog {
        let barrier: FakeKeychain.Barrier
        let read: Spawned<OSStatus>
    }

    /// The limits' clock stands where the dialog counts as one.
    func openDialog(for service: String = "another app's item", clock: ManualClock) -> OpenDialog {
        fake.put(service: service, value: "x", trusted: false)
        let barrier = fake.holdDialogs(for: service)
        let keychain = self.keychain
        let read = spawn("the dialog for \(service)") { () -> OSStatus in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            return keychain.copyMatching(query as CFDictionary, &item, mode: .open)
        }
        XCTAssertTrue(barrier.waitForCall(), "the dialog never came up")
        clock.advance(60)
        XCTAssertTrue(keychain.isDialogUp)
        return OpenDialog(barrier: barrier, read: read)
    }

    func answer(_ dialog: OpenDialog) {
        dialog.barrier.open()
        XCTAssertEqual(join(dialog.read), errSecSuccess)
    }

    /// Polls `condition` until it holds; the test fails at the deadline.
    func eventually(_ what: String, timeout: TimeInterval = deadline, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return XCTFail("never happened: \(what)") }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}
#endif
