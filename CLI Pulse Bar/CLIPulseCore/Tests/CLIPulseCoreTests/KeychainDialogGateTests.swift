#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): `KeychainDialogGate`, the one way a read that may show
/// macOS's keychain dialog runs.
///
/// On 2026-12-01 a background refresh's read waited 1 h 57 min on a dialog
/// nobody answered, on a cooperative-pool thread, and held every refresh after
/// it. The gate runs such a read on its own queue, lets the caller wait a
/// bounded time, hands a late answer to `late` exactly once, and lets one read
/// be pending per process. No test here touches a keychain: `work` is a closure
/// that blocks or answers as each test says.
final class KeychainDialogGateTests: XCTestCase {

    private var gate: KeychainDialogGate!
    /// Released in `tearDown`, so a read a test left blocked always ends.
    private var release: DispatchSemaphore!

    override func setUp() {
        super.setUp()
        gate = KeychainDialogGate(label: "test.keychain-dialog.\(UUID().uuidString)")
        release = DispatchSemaphore(value: 0)
    }

    override func tearDown() {
        for _ in 0..<4 { release.signal() }
        XCTAssertTrue(Self.waitUntilFree(gate), "a read was still pending after the test")
        super.tearDown()
    }

    /// Polls until no read is pending, for up to `timeout` seconds.
    static func waitUntilFree(_ gate: KeychainDialogGate, timeout: TimeInterval = 2) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while gate.isBusy {
            if Date() > end { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    func test_anAnswerWithinTheWait_isReturned_fromTheGatesOwnQueue() {
        let onGateQueue = LockedValue(false)
        let answer = gate.read(item: "a", waitingAtMost: 2, { () -> Int in
            onGateQueue.value = self.gate.isCurrentQueue
            return 7
        }, late: { _ in XCTFail("an answer in time went to late") })
        guard case .answered(let value) = answer else { return XCTFail("expected an answer, got \(answer)") }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(onGateQueue.value, "the read ran on the caller's thread")
        XCTAssertFalse(gate.isCurrentQueue, "control: the test's thread is not the gate's queue")
    }

    func test_aReadNobodyAnswers_isStillOpen_afterTheWait_andStaysPending() {
        let release = self.release!
        let start = Date()
        let answer = gate.read(item: "a", waitingAtMost: 0.2, { () -> Int in release.wait(); return 1 }, late: { _ in })
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "the caller waited past its wait")
        guard case .stillOpen = answer else { return XCTFail("expected stillOpen, got \(answer)") }
        XCTAssertTrue(gate.isPending(item: "a"))
        XCTAssertFalse(gate.isPending(item: "b"))
        XCTAssertTrue(gate.isBusy)
    }

    func test_whileOneIsPending_anotherRead_ofAnyItem_isBusy_andNeverRuns() {
        let release = self.release!
        _ = gate.read(item: "a", waitingAtMost: 0.05, { () -> Int in release.wait(); return 1 }, late: { _ in })
        let ran = LockedValue(0)
        for item in ["b", "a"] {
            let start = Date()
            let answer = gate.read(item: item, waitingAtMost: 2, { () -> Int in ran.mutate { $0 += 1 }; return 2 }, late: { _ in })
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.1, "\(item): a busy read waited")
            guard case .busy = answer else { return XCTFail("\(item): expected busy, got \(answer)") }
        }
        XCTAssertEqual(ran.value, 0, "a busy read ran")
    }

    func test_theLateAnswer_goesToLateOnce_beforeTheGateIsFree() {
        let release = self.release!
        let gate = self.gate!
        let lateValues = LockedValue<[Int]>([])
        let pendingInsideLate = LockedValue<Bool?>(nil)
        let lateCalled = expectation(description: "late")
        let answer = gate.read(item: "a", waitingAtMost: 0.1, { () -> Int in release.wait(); return 42 }, late: { value in
            lateValues.mutate { $0.append(value) }
            pendingInsideLate.value = gate.isPending(item: "a")
            lateCalled.fulfill()
        })
        guard case .stillOpen = answer else { return XCTFail("expected stillOpen, got \(answer)") }
        release.signal()
        wait(for: [lateCalled], timeout: 2)
        XCTAssertTrue(Self.waitUntilFree(gate), "the gate stayed taken after late")
        XCTAssertEqual(lateValues.value, [42])
        XCTAssertEqual(pendingInsideLate.value, true, "the gate was freed before late kept the answer")

        guard case .answered(let next) = gate.read(item: "a", waitingAtMost: 2, { 5 }, late: { _ in }) else {
            return XCTFail("the next read did not run")
        }
        XCTAssertEqual(next, 5)
    }

    func test_anAnswerRacingTheWait_isHandedOverExactlyOnce() {
        for iteration in 0..<200 {
            let lateCount = LockedValue(0)
            let delay = UInt32.random(in: 0...10_000)
            let answer = gate.read(item: "a", waitingAtMost: 0.005, { () -> Int in
                usleep(delay)
                return iteration
            }, late: { value in
                XCTAssertEqual(value, iteration)
                lateCount.mutate { $0 += 1 }
            })
            var answered = 0
            if case .answered(let value) = answer {
                answered = 1
                XCTAssertEqual(value, iteration)
                // The answer and the gate's release are one step: the caller
                // that holds the value never finds its own read pending.
                XCTAssertFalse(gate.isBusy, "iteration \(iteration): answered while still pending")
            }
            XCTAssertTrue(Self.waitUntilFree(gate), "iteration \(iteration)")
            XCTAssertEqual(answered + lateCount.value, 1, "iteration \(iteration): the value went to \(answered + lateCount.value) places")
        }
    }

    func test_anAnswerInTime_neverReachesLate_andFreesTheGate() {
        let lateCount = LockedValue(0)
        for _ in 0..<20 {
            guard case .answered = gate.read(item: "a", waitingAtMost: 2, { 1 }, late: { _ in lateCount.mutate { $0 += 1 } }) else {
                return XCTFail("a quick read was not answered")
            }
            XCTAssertFalse(gate.isBusy, "an answered read left the gate taken")
        }
        XCTAssertEqual(lateCount.value, 0)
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
