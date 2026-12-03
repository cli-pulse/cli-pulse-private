#if os(macOS)
import Foundation

/// 1.64 (SEN-1): the one way this process reads a keychain item with macOS's
/// Allow/Deny dialog allowed, and what every other read of such an item asks
/// first.
///
/// `SecItemCopyMatching` waits, synchronously, until someone answers that
/// dialog. On 2026-12-01 nobody did for 1 h 57 min, and the refresh that made
/// the read held every refresh after it. The read itself cannot be cancelled,
/// so the gate bounds what it can:
///  - Where it waits: on this gate's own serial queue, never the caller's
///    thread. A dialog nobody answers parks one GCD thread, not a
///    cooperative-pool thread (what `BoundedBlockingCall` fixed in the helper,
///    1.63.1).
///  - How long the caller waits: at most `waitingAtMost`, then `.stillOpen`.
///    The dialog stays up; its answer, when it comes, goes to `late`. Only
///    Claude Code's read keeps a late answer (`ClaudeCredentials`); the
///    Chrome Safe Storage read drops it, and only an "Always Allow" survives
///    there, in the item's own access list.
///  - How many: one dialog read at a time in the process, for any item. While
///    one is pending, including one whose caller already gave up, every other
///    dialog read gets `.busy` at once and never runs.
///  - Who else touches the item: a quiet or attribute read of an item takes a
///    hold on it first (`admit`, `quietly`). A hold is refused while that
///    item's dialog is pending, and a dialog read of an item starts only when
///    nobody else holds it. Both are decided under one lock, so a read that
///    found no dialog open cannot find one open by the time it reads.
/// The gate decides neither whether macOS can ask nor what its dialog does to
/// the rest of the app. `KeychainInteraction` does: a read through `read` is an
/// open one there, every other read of these items a quiet one. While a dialog
/// is up, macOS makes every other keychain call of the process wait for its
/// answer, whatever item it is for. So a caller that stopped waiting here must
/// not go on to an open call: quiet ones are turned away at once instead.
/// Synchronous, unlike `BoundedBlockingCall`: its callers sit under
/// `ProviderCollector.isAvailable` and the cookie importer, which are.
final class KeychainDialogGate: @unchecked Sendable {
    static let shared = KeychainDialogGate(label: "com.clipulse.keychain-dialog")

    /// How long a refresh the user started waits for them to answer: long
    /// enough to type a login password, short enough that the rest of the
    /// refresh is not held for it. Two of these fit in the pass deadline
    /// (`DataRefreshManager.defaultCollectorPassDeadline`). Tests shorten it.
    static var refreshWait: TimeInterval = 60
    /// The Connect button's wait; Connect has nothing else to do meanwhile.
    static var connectWait: TimeInterval = 120

    enum Answer<Value> {
        case answered(Value)
        /// Another dialog read is pending, or someone else holds this item;
        /// this read did not run.
        case busy
        /// Still unanswered after the wait; the answer goes to `late`.
        case stillOpen
    }

    /// Tests only: points in a dialog read where a test can stop the gate's
    /// queue to set up an interleaving. Both run on the gate's queue.
    struct TestHooks {
        /// Right after `work` returns, before its value is handed to anyone.
        var workReturned: (() -> Void)?
        /// Right after the value is handed to a caller that is still waiting.
        var handedOver: (() -> Void)?

        init(workReturned: (() -> Void)? = nil, handedOver: (() -> Void)? = nil) {
            self.workReturned = workReturned
            self.handedOver = handedOver
        }
    }

    /// A quiet or attribute read's hold on one item (`admit`). Release it
    /// when the read is done; releasing twice is harmless.
    final class Hold: @unchecked Sendable {
        let item: String
        fileprivate let gate: KeychainDialogGate
        /// Read and written under the gate's lock only.
        fileprivate var isHeld = true

        fileprivate init(item: String, gate: KeychainDialogGate) {
            self.item = item
            self.gate = gate
        }

        func release() { gate.release(self) }
    }

    private let queue: DispatchQueue
    private let onQueueKey = DispatchSpecificKey<Bool>()
    private let testHooks: TestHooks
    /// Guards `pendingItem`, `holds`, every `Hold.isHeld` and every read's
    /// `Handoff`, so that handing a value to a caller that is still waiting
    /// and freeing the gate happen as one step (a caller that gets
    /// `.answered` never finds its own read still pending), and so that a
    /// hold and a dialog read of the same item exclude each other.
    private let lock = NSLock()
    private var pendingItem: String?
    /// How many holds each item has.
    private var holds: [String: Int] = [:]

    init(label: String, testHooks: TestHooks = TestHooks()) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.testHooks = testHooks
        queue.setSpecific(key: onQueueKey, value: true)
    }

    /// Whether a read of `item` is waiting on its dialog. For tests: a
    /// reader decides through `admit` or `read`, never through this.
    func isPending(item: String) -> Bool { lock.withLock { pendingItem == item } }
    var isBusy: Bool { lock.withLock { pendingItem != nil } }
    /// How many holds `item` has. For tests.
    func holdCount(item: String) -> Int { lock.withLock { holds[item] ?? 0 } }
    /// True on the gate's queue: tests check that a read that may ask runs there.
    var isCurrentQueue: Bool { DispatchQueue.getSpecific(key: onQueueKey) == true }

    /// A hold on `item` for a read that must not show a dialog, or nil while
    /// that item's dialog is pending: then the item is not touched at all.
    /// While the hold lasts, no dialog read of the item starts.
    func admit(item: String) -> Hold? {
        lock.withLock { () -> Hold? in
            guard pendingItem != item else { return nil }
            holds[item, default: 0] += 1
            return Hold(item: item, gate: self)
        }
    }

    /// `body` under a hold on `item`, on the caller's thread, or nil (and
    /// `body` not run) while that item's dialog is pending.
    func quietly<T>(item: String, _ body: () -> T) -> T? {
        guard let hold = admit(item: item) else { return nil }
        defer { hold.release() }
        return body()
    }

    fileprivate func release(_ hold: Hold) {
        lock.withLock {
            guard hold.isHeld else { return }
            hold.isHeld = false
            let left = (holds[hold.item] ?? 1) - 1
            holds[hold.item] = left > 0 ? left : nil
        }
    }

    /// Runs `work` (a read that may show macOS's dialog) on the gate's queue
    /// and waits for it at most `wait` seconds.
    ///
    /// - Parameter converting: the caller's own hold on `item`, which becomes
    ///   the dialog read's claim when the read starts (it is released then).
    ///   Any other hold on the item makes the read `.busy`.
    /// - Returns: `.answered` with `work`'s value when it came in time;
    ///   `.busy` when another dialog read was pending or someone else holds
    ///   `item` (this one did not run); `.stillOpen` when the wait ran out.
    ///   Then `late` gets the value when it comes, on the gate's queue, and
    ///   the gate stays taken until `late` returns, so the next read finds
    ///   what `late` kept.
    func read<Value>(
        item: String,
        waitingAtMost wait: TimeInterval,
        converting ownHold: Hold? = nil,
        _ work: @escaping () -> Value,
        late: @escaping (Value) -> Void
    ) -> Answer<Value> {
        let claimed: Bool = lock.withLock { () -> Bool in
            guard pendingItem == nil else { return false }
            // The hold must be this gate's own, for this item, and still held.
            let own = ownHold.map { $0.gate === self && $0.isHeld && $0.item == item } ?? false
            guard (holds[item] ?? 0) == (own ? 1 : 0) else { return false }
            if own, let ownHold {
                ownHold.isHeld = false
                holds[item] = nil
            }
            pendingItem = item
            return true
        }
        guard claimed else { return .busy }
        let handoff = Handoff<Value>()
        let finished = DispatchSemaphore(value: 0)
        let hooks = testHooks
        queue.async { [self] in
            let value = work()
            hooks.workReturned?()
            // One step under the lock: the caller is still waiting, so the
            // value is its own and the gate is free; or it has left, so the
            // value is `late`'s and the gate stays taken through `late`.
            let callerLeft: Bool = lock.withLock { () -> Bool in
                if handoff.callerLeft { return true }
                handoff.value = value
                handoff.arrived = true
                pendingItem = nil
                return false
            }
            if callerLeft {
                late(value)
                lock.withLock { pendingItem = nil }
            } else {
                hooks.handedOver?()
            }
            finished.signal()
        }
        _ = finished.wait(timeout: .now() + wait)
        return lock.withLock { () -> Answer<Value> in
            if handoff.arrived, let value = handoff.value { return .answered(value) }
            // From here on the value, whenever it comes, is `late`'s.
            handoff.callerLeft = true
            return .stillOpen
        }
    }
}

/// One read's value on its way to exactly one of the caller and `late`.
/// Every field is read and written under `KeychainDialogGate.lock` only.
private final class Handoff<Value>: @unchecked Sendable {
    var value: Value?
    var arrived = false
    var callerLeft = false
}
#endif
