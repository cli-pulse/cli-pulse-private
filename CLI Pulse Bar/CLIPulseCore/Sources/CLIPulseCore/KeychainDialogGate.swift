#if os(macOS)
import Foundation

/// 1.64 (SEN-1): the one way this process reads a keychain item with macOS's
/// Allow/Deny dialog allowed.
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
///  - How many: one read at a time in the process, for any item. While one is
///    pending, including one whose caller already gave up, every other read
///    gets `.busy` at once and never runs.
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
        /// Another read's dialog is pending; this read did not run.
        case busy
        /// Still unanswered after the wait; the answer goes to `late`.
        case stillOpen
    }

    private let queue: DispatchQueue
    private let onQueueKey = DispatchSpecificKey<Bool>()
    /// Guards `pendingItem` and every read's `Handoff`, so that handing a
    /// value to a caller that is still waiting and freeing the gate happen
    /// as one step: a caller that gets `.answered` never finds its own read
    /// still pending.
    private let lock = NSLock()
    private var pendingItem: String?

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        queue.setSpecific(key: onQueueKey, value: true)
    }

    /// Whether a read of `item` is waiting on its dialog.
    func isPending(item: String) -> Bool { lock.withLock { pendingItem == item } }
    var isBusy: Bool { lock.withLock { pendingItem != nil } }
    /// True on the gate's queue: tests check that a read that may ask runs there.
    var isCurrentQueue: Bool { DispatchQueue.getSpecific(key: onQueueKey) == true }

    /// Runs `work` (a read that may show macOS's dialog) on the gate's queue
    /// and waits for it at most `wait` seconds.
    ///
    /// - Returns: `.answered` with `work`'s value when it came in time;
    ///   `.busy` when another read was pending (this one did not run);
    ///   `.stillOpen` when the wait ran out. Then `late` gets the value when
    ///   it comes, on the gate's queue, and the gate stays taken until `late`
    ///   returns, so the next read finds what `late` kept.
    func read<Value>(
        item: String,
        waitingAtMost wait: TimeInterval,
        _ work: @escaping () -> Value,
        late: @escaping (Value) -> Void
    ) -> Answer<Value> {
        let claimed: Bool = lock.withLock { () -> Bool in
            guard pendingItem == nil else { return false }
            pendingItem = item
            return true
        }
        guard claimed else { return .busy }
        let handoff = Handoff<Value>()
        let finished = DispatchSemaphore(value: 0)
        queue.async { [self] in
            let value = work()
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
