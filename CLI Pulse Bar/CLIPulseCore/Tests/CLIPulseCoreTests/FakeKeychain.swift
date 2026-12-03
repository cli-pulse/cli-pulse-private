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
        func waitForCall(timeout: TimeInterval = 5) -> Bool {
            arrived.wait(timeout: .now() + timeout) == .success
        }

        func open() {
            lock.withLock { isOpen = true }
            for _ in 0..<64 { exit.signal() }
        }

        fileprivate func stop() {
            arrived.signal()
            if lock.withLock({ isOpen }) { return }
            // Bounded, so a test that forgot to open it cannot hang the suite.
            _ = exit.wait(timeout: .now() + 20)
        }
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
    private var dialogBarrier: Barrier?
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

    /// Every dialog stays up until the barrier opens.
    func holdDialogs() -> Barrier {
        lock.withLock {
            let barrier = Barrier()
            dialogBarrier = barrier
            return barrier
        }
    }

    func openBarriers() {
        let all = lock.withLock { Array(callBarriers.values) + [dialogBarrier].compactMap { $0 } }
        all.forEach { $0.open() }
    }

    // MARK: - What happened

    /// The service of each dialog shown, in order.
    var dialogs: [String] { lock.withLock { asked } }
    var allCalls: [Call] { lock.withLock { recorded } }
    /// Each successful set of the switch.
    var switchSets: [Bool] { lock.withLock { sets } }
    var violations: [String] { lock.withLock { problems } }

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
        let barrier: Barrier? = lock.withLock {
            asked.append(service)
            return dialogBarrier
        }
        barrier?.stop()
        return answer.status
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

/// Runs each test with a `FakeKeychain` below the app's own `KeychainInteraction`.
///
/// Every call a test makes runs on a worker with a deadline, and every worker
/// is released and joined before the real `KeychainInteraction` comes back, so
/// a rule that stopped holding fails the test instead of hanging the suite.
class FakeKeychainTestCase: XCTestCase {
    private(set) var fake = FakeKeychain()
    private(set) var keychain = KeychainInteraction.live
    private var workers = DispatchGroup()

    override func setUp() {
        super.setUp()
        fake = FakeKeychain()
        workers = DispatchGroup()
        install(KeychainInteraction(raw: fake.raw))
    }

    override func tearDown() {
        fake.openBarriers()
        XCTAssertEqual(workers.wait(timeout: .now() + 30), .success, "a call on a worker did not end")
        XCTAssertEqual(fake.violations, [])
        keychain = .live
        KeychainInteraction.shared = .live
        super.tearDown()
    }

    /// Replaces the one `setUp` made: limits a test can tell apart.
    func install(_ interaction: KeychainInteraction) {
        keychain = interaction
        KeychainInteraction.shared = interaction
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

    /// What `spawned` returned, or nil when it has not within `timeout` (the
    /// test then fails).
    func join<T>(_ spawned: Spawned<T>, timeout: TimeInterval = 10) -> T? {
        wait(for: [spawned.done], timeout: timeout)
        return spawned.result.value
    }

    func onWorker<T>(_ name: String, timeout: TimeInterval = 10, _ body: @escaping () -> T) -> T? {
        join(spawn(name, body), timeout: timeout)
    }

    /// Polls `condition` for up to `timeout` seconds.
    func eventually(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return XCTFail("never happened: \(what)") }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}
#endif
