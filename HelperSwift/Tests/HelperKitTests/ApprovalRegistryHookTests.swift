import XCTest
@testable import HelperKit
import Foundation
import Darwin

/// Iter 4 tests: hook ingress — `authenticateHook` (capability
/// token + descent) and `waitForDecision` (blocking wait that wakes
/// on `decide` or cancel-on-stop).
final class ApprovalRegistryHookTests: XCTestCase {

    // MARK: - authenticateHook

    func testAuthenticateHookAcceptsCorrectTokenAndDescent() throws {
        let r = ApprovalRegistry()
        // Configure the test seam to simulate descent verification
        // without spawning a real process. Pretend the peer is
        // pid 200, parent 100.
        r.peerPidResolver = { _ in 200 }
        r.parentPidResolver = { pid in pid == 200 ? 100 : nil }
        let token = r.registerSession("S")
        r.updateSessionPid("S", claudePid: 100)
        XCTAssertNoThrow(try r.authenticateHook(
            sessionId: "S", capabilityToken: token, peerFD: 0
        ))
    }

    func testAuthenticateHookRejectsBadToken() throws {
        let r = ApprovalRegistry()
        r.allowDescentSkip = true
        _ = r.registerSession("S")
        r.updateSessionPid("S", claudePid: 100)
        XCTAssertThrowsError(try r.authenticateHook(
            sessionId: "S", capabilityToken: "wrong-token", peerFD: 0
        )) { err in
            guard case ApprovalRegistry.RegistryError.capabilityInvalid = err else {
                XCTFail("expected capabilityInvalid, got \(err)"); return
            }
        }
    }

    func testAuthenticateHookRejectsUnknownSession() throws {
        let r = ApprovalRegistry()
        XCTAssertThrowsError(try r.authenticateHook(
            sessionId: "ghost", capabilityToken: "x", peerFD: 0
        )) { err in
            guard case ApprovalRegistry.RegistryError.sessionNotFound = err else {
                XCTFail("expected sessionNotFound"); return
            }
        }
    }

    func testAuthenticateHookRejectsDescentMismatch() throws {
        let r = ApprovalRegistry()
        // Peer pid 999, parent 1 (launchd) — NOT in claude=100's tree.
        r.peerPidResolver = { _ in 999 }
        r.parentPidResolver = { pid in pid == 999 ? 1 : nil }
        let token = r.registerSession("S")
        r.updateSessionPid("S", claudePid: 100)
        XCTAssertThrowsError(try r.authenticateHook(
            sessionId: "S", capabilityToken: token, peerFD: 0
        )) { err in
            guard case ApprovalRegistry.RegistryError.descentMismatch = err else {
                XCTFail("expected descentMismatch"); return
            }
        }
    }

    /// Codex review on PR #18 hardened the original fail-open
    /// posture: when the recorded Claude pid is missing AND
    /// `allowDescentSkip` is false, registry MUST fail closed
    /// rather than degrade to token-only.
    func testAuthenticateHookFailsClosedWhenClaudePidMissing() throws {
        let r = ApprovalRegistry()
        r.allowDescentSkip = false
        let token = r.registerSession("S", claudePid: nil)
        XCTAssertThrowsError(try r.authenticateHook(
            sessionId: "S", capabilityToken: token, peerFD: 0
        )) { err in
            guard case ApprovalRegistry.RegistryError.descentMismatch = err else {
                XCTFail("expected descentMismatch under fail-closed posture"); return
            }
        }
    }

    func testAuthenticateHookAllowsSkipWhenExplicitOptIn() throws {
        let r = ApprovalRegistry()
        r.allowDescentSkip = true
        let token = r.registerSession("S", claudePid: nil)
        // Even with no claude pid + no peerFD, opt-in skip means
        // token-only auth passes — used by unit tests that don't
        // spawn real Claude PTY.
        XCTAssertNoThrow(try r.authenticateHook(
            sessionId: "S", capabilityToken: token, peerFD: nil
        ))
    }

    // MARK: - waitForDecision

    func testWaitForDecisionResolvesOnDecide() throws {
        let r = ApprovalRegistry()
        _ = r.registerSession("S")
        let pending = try r.createPending(
            sessionId: "S", kind: "Bash",
            title: "ls", summary: "ls /etc/hosts", toolMetadata: [:]
        )
        // Decide on a separate thread after a short delay.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            _ = try? r.decide(sessionId: "S",
                              approvalId: pending.approvalId,
                              decision: "approve")
        }
        let resolved = try r.waitForDecision(
            sessionId: "S", approvalId: pending.approvalId, timeout: 2.0
        )
        XCTAssertEqual(resolved.status, .approved)
    }

    func testWaitForDecisionResolvesOnCancelOnStop() throws {
        let r = ApprovalRegistry()
        _ = r.registerSession("S")
        let pending = try r.createPending(
            sessionId: "S", kind: "Bash",
            title: "x", summary: "", toolMetadata: [:]
        )
        // Stop the session (cancels pending) on a separate
        // thread; waitForDecision must surface
        // approvalNotFound (the row was removed) so the hook
        // subprocess falls back to a deny.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            r.unregisterSession("S")
        }
        XCTAssertThrowsError(try r.waitForDecision(
            sessionId: "S", approvalId: pending.approvalId, timeout: 2.0
        )) { err in
            guard case ApprovalRegistry.RegistryError.approvalNotFound = err else {
                XCTFail("expected approvalNotFound after cancel-on-stop, got \(err)")
                return
            }
        }
    }

    /// ABBA-deadlock regression (2026-05-29 audit). `waitForDecision`
    /// holds the per-approval NSCondition and then reaches for the
    /// registry lock (condition→lock). The cancel path must therefore
    /// wake waiters only AFTER dropping the registry lock — never
    /// lock→condition, which would invert the order into a deadlock.
    /// This races a soon-to-block waiter against a session cancel many
    /// times to hit the tight window between `condition.lock()` and
    /// `lock.lock()`. A regression would hang one iteration; the
    /// per-iteration watchdog fails fast instead of wedging the suite.
    func testCancelDuringWaitDoesNotDeadlock() {
        let iterations = 500
        for i in 0..<iterations {
            let r = ApprovalRegistry()
            let sid = "S-\(i)"
            _ = r.registerSession(sid)
            guard let pending = try? r.createPending(
                sessionId: sid, kind: "Bash",
                title: "x", summary: "", toolMetadata: [:]
            ) else {
                XCTFail("createPending failed at iter \(i)"); return
            }

            let done = DispatchSemaphore(value: 0)
            // A waiter that, if not woken by the cancel, would block
            // for the full (long) timeout — so a return proves the
            // cancel woke it, not a timeout masking a deadlock.
            DispatchQueue.global().async {
                _ = try? r.waitForDecision(
                    sessionId: sid, approvalId: pending.approvalId, timeout: 30.0
                )
                done.signal()
            }
            // Race the cancel against the waiter entering the wait.
            DispatchQueue.global().async {
                r.unregisterSession(sid)
            }

            // Correct registry resolves the waiter in well under a ms;
            // a deadlock would block forever.
            if done.wait(timeout: .now() + 5.0) == .timedOut {
                XCTFail("waitForDecision did not return after cancel at iter \(i) — ABBA deadlock regression")
                return
            }
        }
    }

    // MARK: - the asking side goes away

    /// The `approval_resolved` events of a registry, as subscribers see them.
    private final class Resolutions: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        init(_ broker: EventBroker) {
            broker.subscribe(sessionFilter: nil) { [self] event in
                guard event["event"] as? String == "approval_resolved" else { return }
                lock.lock(); seen.append(event["status"] as? String ?? "?"); lock.unlock()
            }
        }
        var statuses: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    }

    private func pendingRow(_ r: ApprovalRegistry) throws -> PendingApproval {
        _ = r.registerSession("S")
        return try r.createPending(
            sessionId: "S", kind: "Bash", title: "x", summary: "", toolMetadata: [:]
        )
    }

    func testAPeerThatGoesAwayCancelsItsRequest() throws {
        let broker = EventBroker()
        let resolutions = Resolutions(broker)
        let r = ApprovalRegistry(broker: broker)
        let p = try pendingRow(r)
        var looks = 0

        let started = Date()
        let row = try r.waitForDecision(
            sessionId: "S", approvalId: p.approvalId, timeout: 30,
            // There at the first look, gone at the next.
            peerClosed: { looks += 1; return looks > 1 }
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 15, "the next look comes long before the timeout")
        XCTAssertEqual(row.status, .cancelled)
        XCTAssertTrue(r.listPending().isEmpty)

        // A click that comes too late is told so, and changes nothing.
        XCTAssertThrowsError(try r.decide(sessionId: "S", approvalId: p.approvalId, decision: "approve")) { err in
            XCTAssertEqual(err as? ApprovalRegistry.RegistryError,
                           .approvalAlreadyResolved(currentStatus: "cancelled"))
        }
        XCTAssertEqual(resolutions.statuses, ["cancelled"])
    }

    /// The decision arrives after the wait found the row pending and before
    /// it acts on the closed connection: it stands, and is the only event.
    func testADecisionJustBeforeTheCloseStands() throws {
        let broker = EventBroker()
        let resolutions = Resolutions(broker)
        let r = ApprovalRegistry(broker: broker)
        let p = try pendingRow(r)
        let decided = expectation(description: "decide returned")

        let row = try r.waitForDecision(
            sessionId: "S", approvalId: p.approvalId, timeout: 30,
            peerClosed: {
                // On another thread: `decide` wakes this wait before it
                // returns, which needs the condition held here.
                DispatchQueue.global().async {
                    _ = try? r.decide(sessionId: "S", approvalId: p.approvalId, decision: "approve")
                    decided.fulfill()
                }
                while !r.listPending().isEmpty { usleep(1_000) }
                return true
            }
        )
        XCTAssertEqual(row.status, .approved)
        wait(for: [decided], timeout: 5)
        XCTAssertEqual(resolutions.statuses, ["approved"])
    }

    /// `decide` against the close, many times: one of them wins, the wait
    /// returns the winner, one event says so, and nobody hangs.
    func testDecideAgainstTheCloseHasOneWinnerAndNoDeadlock() throws {
        for i in 0..<500 {
            let broker = EventBroker()
            let resolutions = Resolutions(broker)
            let r = ApprovalRegistry(broker: broker)
            let p = try pendingRow(r)

            let waited = ResultBox<PendingApproval.Status>()
            let accepted = ResultBox<Bool>()
            let done = DispatchGroup()
            DispatchQueue.global().async(group: done) {
                if let row = try? r.waitForDecision(
                    sessionId: "S", approvalId: p.approvalId, timeout: 30, peerClosed: { true }
                ) { waited.set(row.status) }
            }
            DispatchQueue.global().async(group: done) {
                let row = try? r.decide(sessionId: "S", approvalId: p.approvalId, decision: "approve")
                accepted.set(row != nil)
            }
            guard done.wait(timeout: .now() + 5) == .success else {
                return XCTFail("the wait or the decision hangs at iter \(i)")
            }
            let winner: PendingApproval.Status = accepted.get() == true ? .approved : .cancelled
            XCTAssertEqual(waited.get(), winner, "iter \(i)")
            XCTAssertEqual(resolutions.statuses, [winner.rawValue], "iter \(i)")
        }
    }

    /// Looking every second must not end the wait of a peer that is there:
    /// it lasts to its own timeout.
    func testAPeerThatStaysWaitsToItsTimeout() throws {
        let r = ApprovalRegistry()
        let p = try pendingRow(r)
        let started = Date()
        XCTAssertThrowsError(try r.waitForDecision(
            sessionId: "S", approvalId: p.approvalId, timeout: 1.5, peerClosed: { false }
        )) { XCTAssertEqual($0 as? ApprovalRegistry.RegistryError, .waitTimeout) }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1.5)
        XCTAssertEqual(r.listPending().count, 1, "its TTL has not passed")
    }

    func testWaitForDecisionTimesOut() throws {
        let r = ApprovalRegistry()
        _ = r.registerSession("S")
        let p = try r.createPending(
            sessionId: "S", kind: "Bash",
            title: "x", summary: "", toolMetadata: [:]
        )
        XCTAssertThrowsError(try r.waitForDecision(
            sessionId: "S", approvalId: p.approvalId, timeout: 0.05
        )) { err in
            guard case ApprovalRegistry.RegistryError.waitTimeout = err else {
                XCTFail("expected waitTimeout"); return
            }
        }
    }

    func testWaitForDecisionReturnsImmediatelyIfAlreadyResolved() throws {
        let r = ApprovalRegistry()
        _ = r.registerSession("S")
        let p = try r.createPending(
            sessionId: "S", kind: "Bash",
            title: "x", summary: "", toolMetadata: [:]
        )
        _ = try r.decide(sessionId: "S", approvalId: p.approvalId, decision: "reject")
        let resolved = try r.waitForDecision(
            sessionId: "S", approvalId: p.approvalId, timeout: 0.05
        )
        XCTAssertEqual(resolved.status, .rejected)
    }

    func testWaitForDecisionRejectsSessionMismatch() throws {
        let r = ApprovalRegistry()
        _ = r.registerSession("A")
        _ = r.registerSession("B")
        let p = try r.createPending(
            sessionId: "A", kind: "Bash",
            title: "x", summary: "", toolMetadata: [:]
        )
        XCTAssertThrowsError(try r.waitForDecision(
            sessionId: "B", approvalId: p.approvalId, timeout: 0.05
        )) { err in
            guard case ApprovalRegistry.RegistryError.approvalNotAllowed = err else {
                XCTFail("expected approvalNotAllowed"); return
            }
        }
    }
}
