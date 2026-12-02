#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): `KeychainDialogGate`, the one way a read that may show
/// macOS's keychain dialog runs, and what every other read of such an item
/// asks first.
///
/// On 2026-12-01 a background refresh's read waited 1 h 57 min on a dialog
/// nobody answered, on a cooperative-pool thread, and held every refresh after
/// it. The gate runs such a read on its own queue, lets the caller wait a
/// bounded time, hands a late answer to `late` exactly once, lets one dialog
/// read be pending per process, and keeps quiet reads and dialog reads of one
/// item apart. No test here touches a keychain: `work` is a closure that
/// blocks or answers as each test says.
///
/// Every call that could block runs on a worker with its own deadline
/// (`onWorker`), and every worker is released and joined in `tearDown`, so a
/// gate that stopped bounding its wait fails these tests instead of hanging them.
final class KeychainDialogGateTests: XCTestCase {

    private var gate: KeychainDialogGate!
    /// Released in `tearDown`, so a read a test left blocked always ends.
    private var release: DispatchSemaphore!
    private var workers: DispatchGroup!

    override func setUp() {
        super.setUp()
        gate = KeychainDialogGate(label: "test.keychain-dialog.\(UUID().uuidString)")
        release = DispatchSemaphore(value: 0)
        workers = DispatchGroup()
    }

    override func tearDown() {
        for _ in 0..<8 { release.signal() }
        XCTAssertEqual(workers.wait(timeout: .now() + 5), .success, "a worker did not end")
        XCTAssertTrue(Self.waitUntilFree(gate), "a read was still pending after the test")
        super.tearDown()
    }

    /// Polls until no dialog read is pending, for up to `timeout` seconds.
    static func waitUntilFree(_ gate: KeychainDialogGate, timeout: TimeInterval = 2) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while gate.isBusy {
            if Date() > end { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    /// `body` on a worker thread, joined in `tearDown`; its result, or nil
    /// when it has not returned within `timeout` seconds.
    private func onWorker<T>(
        _ name: String,
        timeout: TimeInterval = 2,
        _ body: @escaping () -> T
    ) -> T? {
        let result = LockedValue<T?>(nil)
        let done = expectation(description: name)
        let group: DispatchGroup = workers
        group.enter()
        DispatchQueue.global().async {
            result.value = body()
            done.fulfill()
            group.leave()
        }
        wait(for: [done], timeout: timeout)
        return result.value
    }

    // MARK: - The dialog read

    func test_anAnswerWithinTheWait_isReturned_fromTheGatesOwnQueue() {
        let gate = self.gate!
        let onGateQueue = LockedValue(false)
        let answer = onWorker("read") {
            gate.read(item: "a", waitingAtMost: 2, { () -> Int in
                onGateQueue.value = gate.isCurrentQueue
                return 7
            }, late: { _ in XCTFail("an answer in time went to late") })
        }
        guard case .answered(let value)? = answer else { return XCTFail("expected an answer, got \(String(describing: answer))") }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(onGateQueue.value, "the read ran on the caller's thread")
        XCTAssertFalse(gate.isCurrentQueue, "control: the test's thread is not the gate's queue")
    }

    func test_aReadNobodyAnswers_isStillOpen_afterTheWait_andStaysPending() {
        let gate = self.gate!, release = self.release!
        let start = Date()
        let answer = onWorker("unanswered read") {
            gate.read(item: "a", waitingAtMost: 0.2, { () -> Int in release.wait(); return 1 }, late: { _ in })
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "the caller waited past its wait")
        guard case .stillOpen? = answer else { return XCTFail("expected stillOpen, got \(String(describing: answer))") }
        XCTAssertTrue(gate.isPending(item: "a"))
        XCTAssertFalse(gate.isPending(item: "b"))
        XCTAssertTrue(gate.isBusy)
    }

    func test_whileOneIsPending_anotherRead_ofAnyItem_isBusy_andNeverRuns() {
        let gate = self.gate!, release = self.release!
        _ = onWorker("unanswered read") {
            gate.read(item: "a", waitingAtMost: 0.05, { () -> Int in release.wait(); return 1 }, late: { _ in })
        }
        let ran = LockedValue(0)
        for item in ["b", "a"] {
            let start = Date()
            let answer = onWorker("\(item) while a is pending") {
                gate.read(item: item, waitingAtMost: 2, { () -> Int in ran.mutate { $0 += 1 }; return 2 }, late: { _ in })
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, "\(item): a busy read waited")
            guard case .busy? = answer else { return XCTFail("\(item): expected busy, got \(String(describing: answer))") }
        }
        XCTAssertEqual(ran.value, 0, "a busy read ran")
    }

    func test_theLateAnswer_goesToLateOnce_beforeTheGateIsFree() {
        let gate = self.gate!, release = self.release!
        let lateValues = LockedValue<[Int]>([])
        let pendingInsideLate = LockedValue<Bool?>(nil)
        let lateCalled = expectation(description: "late")
        let answer = onWorker("unanswered read") {
            gate.read(item: "a", waitingAtMost: 0.1, { () -> Int in release.wait(); return 42 }, late: { value in
                lateValues.mutate { $0.append(value) }
                pendingInsideLate.value = gate.isPending(item: "a")
                lateCalled.fulfill()
            })
        }
        guard case .stillOpen? = answer else { return XCTFail("expected stillOpen, got \(String(describing: answer))") }
        release.signal()
        wait(for: [lateCalled], timeout: 2)
        XCTAssertTrue(Self.waitUntilFree(gate), "the gate stayed taken after late")
        XCTAssertEqual(lateValues.value, [42])
        XCTAssertEqual(pendingInsideLate.value, true, "the gate was freed before late kept the answer")

        guard case .answered(let next)? = onWorker("next read", { gate.read(item: "a", waitingAtMost: 2, { 5 }, late: { _ in }) }) else {
            return XCTFail("the next read did not run")
        }
        XCTAssertEqual(next, 5)
    }

    // MARK: - The hand-over, one interleaving at a time

    /// The value reaches a caller still waiting for it, and the gate is free
    /// in the same step. Checked at the moment of the hand-over, on the gate's
    /// queue, before the caller has even returned: a gate that published the
    /// value first and freed itself after would be seen busy here.
    func test_anAnswerHandedToAWaitingCaller_freesTheGateInTheSameStep() {
        let busyAtHandOver = LockedValue<[Bool]>([])
        let box = LockedValue<KeychainDialogGate?>(nil)
        let gate = KeychainDialogGate(
            label: "test.keychain-dialog.handover.\(UUID().uuidString)",
            testHooks: .init(handedOver: { busyAtHandOver.mutate { $0.append(box.value?.isBusy ?? true) } }))
        box.value = gate
        defer {
            XCTAssertTrue(Self.waitUntilFree(gate))
            box.value = nil   // the hook captures the box; this breaks the cycle
        }

        let lateCount = LockedValue(0)
        let answer = onWorker("read") {
            gate.read(item: "a", waitingAtMost: 2, { 1 }, late: { _ in lateCount.mutate { $0 += 1 } })
        }
        guard case .answered(1)? = answer else { return XCTFail("expected an answer, got \(String(describing: answer))") }
        XCTAssertEqual(busyAtHandOver.value, [false], "the value was handed over while the gate was still taken")
        XCTAssertFalse(gate.isBusy)
        XCTAssertEqual(lateCount.value, 0)
    }

    /// The value comes after the caller stopped waiting: the gate's queue is
    /// held right after `work` returns until the caller has left. The value
    /// then goes to `late` once, and never to the caller.
    func test_aCallerThatLeftBeforeTheValue_getsStillOpen_andTheValueGoesToLateOnce() {
        let callerLeft = DispatchSemaphore(value: 0)
        let handedOver = LockedValue(0)
        let gate = KeychainDialogGate(
            label: "test.keychain-dialog.left.\(UUID().uuidString)",
            testHooks: .init(
                workReturned: { _ = callerLeft.wait(timeout: .now() + 5) },
                handedOver: { handedOver.mutate { $0 += 1 } }))
        defer {
            callerLeft.signal()
            XCTAssertTrue(Self.waitUntilFree(gate))
        }

        let lateValues = LockedValue<[Int]>([])
        let lateCalled = expectation(description: "late")
        let answer = onWorker("read") {
            gate.read(item: "a", waitingAtMost: 0.05, { 9 }, late: { value in
                lateValues.mutate { $0.append(value) }
                lateCalled.fulfill()
            })
        }
        guard case .stillOpen? = answer else { return XCTFail("expected stillOpen, got \(String(describing: answer))") }
        XCTAssertTrue(gate.isBusy, "the gate was freed before the value came")
        callerLeft.signal()
        wait(for: [lateCalled], timeout: 2)
        XCTAssertTrue(Self.waitUntilFree(gate))
        XCTAssertEqual(lateValues.value, [9])
        XCTAssertEqual(handedOver.value, 0, "the value also went to a caller that had left")
    }

    func test_anAnswerInTime_neverReachesLate_andFreesTheGate() {
        let gate = self.gate!
        let lateCount = LockedValue(0)
        for round in 0..<20 {
            let answer = onWorker("read \(round)") {
                gate.read(item: "a", waitingAtMost: 2, { 1 }, late: { _ in lateCount.mutate { $0 += 1 } })
            }
            guard case .answered? = answer else { return XCTFail("a quick read was not answered") }
            XCTAssertFalse(gate.isBusy, "an answered read left the gate taken")
        }
        XCTAssertEqual(lateCount.value, 0)
    }

    // MARK: - Holds: quiet reads and dialog reads of one item

    func test_whileAnItemIsHeld_aDialogReadOfIt_isBusy_andNeverRuns_untilTheHoldEnds() {
        let gate = self.gate!
        let ran = LockedValue(0)
        let hold = gate.admit(item: "a")
        XCTAssertNotNil(hold)
        XCTAssertEqual(gate.holdCount(item: "a"), 1)

        let held = onWorker("dialog read of a held item") {
            gate.read(item: "a", waitingAtMost: 2, { () -> Int in ran.mutate { $0 += 1 }; return 1 }, late: { _ in })
        }
        guard case .busy? = held else { return XCTFail("expected busy, got \(String(describing: held))") }
        XCTAssertEqual(ran.value, 0)

        // Another item is not held.
        guard case .answered? = onWorker("dialog read of another item", {
            gate.read(item: "b", waitingAtMost: 2, { 2 }, late: { _ in })
        }) else { return XCTFail("a hold on a stopped a dialog read of b") }

        hold?.release()
        hold?.release()
        XCTAssertEqual(gate.holdCount(item: "a"), 0, "a second release took someone else's hold")
        guard case .answered? = onWorker("dialog read after the hold", {
            gate.read(item: "a", waitingAtMost: 2, { 3 }, late: { _ in })
        }) else { return XCTFail("the dialog read did not run once the hold ended") }
    }

    func test_whileAnItemsDialogIsPending_noHoldOnIt_isGiven() {
        let gate = self.gate!, release = self.release!
        _ = onWorker("unanswered read") {
            gate.read(item: "a", waitingAtMost: 0.05, { () -> Int in release.wait(); return 1 }, late: { _ in })
        }
        XCTAssertNil(gate.admit(item: "a"), "a quiet read of an item whose dialog is open")
        let ran = LockedValue(false)
        XCTAssertNil(gate.quietly(item: "a") { ran.value = true })
        XCTAssertFalse(ran.value, "quietly ran its read while the item's dialog was open")

        let other = gate.admit(item: "b")
        XCTAssertNotNil(other, "another item's quiet read was refused")
        other?.release()
        XCTAssertEqual(gate.quietly(item: "b") { 4 }, 4)
        XCTAssertEqual(gate.holdCount(item: "b"), 0, "quietly kept its hold")
    }

    func test_aDialogRead_canStartFromItsReadersOwnHold_butNotFromAnothers() {
        let gate = self.gate!
        let mine = gate.admit(item: "a")
        let theirs = gate.admit(item: "a")
        XCTAssertNotNil(mine)
        XCTAssertNotNil(theirs)

        let shared = onWorker("dialog read while another holds the item") {
            gate.read(item: "a", waitingAtMost: 2, converting: mine, { 1 }, late: { _ in })
        }
        guard case .busy? = shared else { return XCTFail("expected busy, got \(String(describing: shared))") }
        XCTAssertEqual(gate.holdCount(item: "a"), 2, "a busy read gave up its reader's hold")

        theirs?.release()
        let own = onWorker("dialog read from its own hold") {
            gate.read(item: "a", waitingAtMost: 2, converting: mine, { 2 }, late: { _ in })
        }
        guard case .answered(2)? = own else { return XCTFail("expected an answer, got \(String(describing: own))") }
        XCTAssertEqual(gate.holdCount(item: "a"), 0, "the hold was not turned into the dialog's claim")
        mine?.release()
        XCTAssertEqual(gate.holdCount(item: "a"), 0)
    }
}

/// 1.64 (SEN-1): a value a test shares with closures that run on other threads
/// (the keychain dialog gate's queue, a stubbed read), read and written under a lock.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    func mutate(_ change: (inout Value) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&stored)
    }
}
#endif
