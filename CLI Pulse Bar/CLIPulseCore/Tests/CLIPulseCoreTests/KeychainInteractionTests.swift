#if os(macOS)
import Foundation
import Security
import XCTest
@testable import CLIPulseCore

/// 1.64 (SEN-1): `KeychainInteraction`'s rules, against a keychain in memory
/// that answers as macOS 27.2.1 was measured to (`FakeKeychain`).
///
/// The process's dialog switch is what keeps macOS's dialog away, and a
/// refused read then looks exactly like a Deny. So a call runs with the switch
/// one way from beginning to end, and only that decides what its status means.
/// Whether the app's own reads use the right mode is `KeychainQuietReadTests`.
final class KeychainInteractionTests: FakeKeychainTestCase {
    /// Trusts this process: read without a dialog.
    private let ours = "an item of our own"
    /// Does not: macOS would ask.
    private let theirs = "another app's item"

    override func setUp() {
        super.setUp()
        fake.put(service: ours, value: "ours", trusted: true)
        fake.put(service: theirs, value: "theirs", trusted: false)
    }

    /// The limits out of the way, except those a test names.
    private func limits(dialogAfter: TimeInterval = 60, quietWait: TimeInterval = 60, stuckAfter: TimeInterval = 60) {
        install(KeychainInteraction(
            raw: fake.raw, dialogAfter: dialogAfter, quietWait: quietWait, stuckAfter: stuckAfter))
    }

    private static func item(_ service: String) -> CFDictionary {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        return query as CFDictionary
    }

    private static func read(_ keychain: KeychainInteraction, _ service: String, _ mode: KeychainInteraction.Mode) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return keychain.copyMatching(query as CFDictionary, &item, mode: mode)
    }

    private func spawnRead(_ service: String, _ mode: KeychainInteraction.Mode) -> Spawned<OSStatus> {
        let keychain = self.keychain
        return spawn("\(mode) read of \(service)") { Self.read(keychain, service, mode) }
    }

    private func read(_ service: String, _ mode: KeychainInteraction.Mode, timeout: TimeInterval = 10) -> OSStatus? {
        join(spawnRead(service, mode), timeout: timeout)
    }

    // MARK: - One call

    func test_aQuietRead_macOSWouldHaveToAskAbout_showsNoDialog_andSaysSo() {
        XCTAssertEqual(read(theirs, .quiet), errSecInteractionNotAllowed, "with the switch off nobody can have refused")
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: theirs).map(\.dialogsAllowed), [false])
        XCTAssertEqual(fake.switchSets, [false, true], "the switch was left off, or never turned off")

        XCTAssertEqual(read(ours, .quiet), errSecSuccess)
        XCTAssertEqual(read("no such item", .quiet), errSecItemNotFound, "only a refusal changes its status")
    }

    func test_aQuietUpdateAddOrDelete_showsNoDialogEither() {
        let keychain = self.keychain, theirs = self.theirs
        let query = Self.item(theirs)
        let value = [kSecValueData as String: Data("new".utf8)] as CFDictionary
        fake.addsAsk = true
        XCTAssertEqual(onWorker("update") { keychain.update(query, value, mode: .quiet) }, errSecInteractionNotAllowed)
        XCTAssertEqual(onWorker("add") { keychain.add(query, mode: .quiet) }, errSecInteractionNotAllowed)
        XCTAssertEqual(onWorker("delete") { keychain.delete(query, mode: .quiet) }, errSecInteractionNotAllowed)
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.allCalls.map(\.operation), [.update, .add, .delete])
        XCTAssertEqual(fake.value(service: theirs), "theirs")
    }

    func test_anOpenRead_mayAsk_andKeepsMacOSsAnswer() {
        for (answer, status) in [(FakeKeychain.Answer.allow, errSecSuccess), (.deny, errSecAuthFailed),
                                 (.cancel, errSecUserCanceled)] {
            fake.answer = answer
            XCTAssertEqual(read(theirs, .open), status)
        }
        XCTAssertEqual(fake.dialogs.count, 3)
        XCTAssertEqual(fake.switchSets, [], "an open call touches the switch only to turn it back on")
    }

    /// However long the person takes, a Deny is a Deny.
    func test_aLateDeny_isStillADeny() {
        let dialog = fake.holdDialogs()
        fake.answer = .deny
        let asking = spawnRead(theirs, .open)
        XCTAssertTrue(dialog.waitForCall())
        XCTAssertEqual(read(ours, .quiet), errSecInteractionNotAllowed)
        Thread.sleep(forTimeInterval: 0.4)
        dialog.open()
        XCTAssertEqual(join(asking), errSecAuthFailed)
    }

    // MARK: - One mode at a time

    func test_aQuietCallInside_keepsAnOpenOneOut_untilItReturns() {
        limits()
        let inside = fake.stopCalls(to: ours)
        let quiet = spawnRead(ours, .quiet)
        XCTAssertTrue(inside.waitForCall())
        let open = spawnRead(theirs, .open)
        eventually("the open call waits") { keychain.counts.openWaiting == 1 }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(fake.calls(to: theirs).count, 0, "an open call ran with the switch off")

        inside.open()
        XCTAssertEqual(join(quiet), errSecSuccess)
        XCTAssertEqual(join(open), errSecSuccess)
        XCTAssertEqual(fake.dialogs, [theirs])
        XCTAssertEqual(fake.calls(to: theirs).map(\.dialogsAllowed), [true])
    }

    func test_anOpenCallInside_keepsAQuietOneOut_untilItReturns() {
        limits()
        let inside = fake.stopCalls(to: theirs)
        let open = spawnRead(theirs, .open)
        XCTAssertTrue(inside.waitForCall())
        let quiet = spawnRead(ours, .quiet)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(fake.calls(to: ours).count, 0, "a quiet call ran with the switch on")

        inside.open()
        XCTAssertEqual(join(open), errSecSuccess)
        XCTAssertEqual(join(quiet), errSecSuccess, "a quiet call does not wait for a short open one")
        XCTAssertEqual(fake.calls(to: ours).map(\.dialogsAllowed), [false])
    }

    func test_overlappingQuietCalls_turnTheSwitchOffOnce_andOnOnce() {
        limits()
        let inside = fake.stopCalls(to: ours)
        let first = spawnRead(ours, .quiet)
        let second = spawnRead(ours, .quiet)
        XCTAssertTrue(inside.waitForCall())
        XCTAssertTrue(inside.waitForCall(), "quiet calls do not overlap")
        XCTAssertEqual(fake.switchSets, [false])
        inside.open()
        XCTAssertEqual(join(first), errSecSuccess)
        XCTAssertEqual(join(second), errSecSuccess)
        XCTAssertEqual(fake.switchSets, [false, true])
    }

    /// Many threads, both modes, every kind of answer. `FakeKeychain` checks on
    /// each call that the switch stands still and that the modes do not overlap.
    func test_manyThreads_neverMixTheModes() {
        limits()
        fake.pause = { usleep(UInt32.random(in: 0...300)) }
        fake.answer = .deny
        let keychain = self.keychain, ours = self.ours, theirs = self.theirs
        let threads = (0..<8).map { thread in
            spawn("thread \(thread)") { () -> [String] in
                var wrong: [String] = []
                for round in 0..<100 {
                    let quiet = Bool.random(), asks = Bool.random()
                    let status = Self.read(keychain, asks ? theirs : ours, quiet ? .quiet : .open)
                    let expected = !asks ? errSecSuccess : quiet ? errSecInteractionNotAllowed : errSecAuthFailed
                    if status != expected { wrong.append("round \(round): \(status), expected \(expected)") }
                }
                return wrong
            }
        }
        for thread in threads { XCTAssertEqual(join(thread, timeout: 60), []) }
        XCTAssertEqual(fake.allCalls.count, 800, "a call came back without running")
        XCTAssertEqual(fake.dialogs.count, fake.calls(to: theirs).filter(\.dialogsAllowed).count)
        XCTAssertEqual(keychain.counts.quiet + keychain.counts.open + keychain.counts.openWaiting, 0)
    }

    // MARK: - Waiting

    func test_whileAnOpenCallWaits_aNewQuietOneStaysOut_andGivesUpAfterItsWait() {
        limits(quietWait: 0.1)
        fake.put(service: "late", value: "late", trusted: true)
        let inside = fake.stopCalls(to: ours)
        let quiet = spawnRead(ours, .quiet)
        XCTAssertTrue(inside.waitForCall())
        let open = spawnRead(theirs, .open)
        eventually("the open call waits") { keychain.counts.openWaiting == 1 }

        XCTAssertEqual(read("late", .quiet), errSecInteractionNotAllowed)
        XCTAssertEqual(fake.calls(to: "late").count, 0, "a quiet call went in ahead of a waiting open one")

        inside.open()
        XCTAssertEqual(join(quiet), errSecSuccess)
        XCTAssertEqual(join(open), errSecSuccess)
    }

    func test_aWaitingOpenCall_isNotStarvedByAStreamOfQuietOnes() {
        limits(quietWait: 0.05)
        fake.pause = { usleep(2000) }
        let keychain = self.keychain, ours = self.ours
        let stop = LockedValue(false)
        let end = Date().addingTimeInterval(20)
        let stream = (0..<6).map { thread in
            spawn("stream \(thread)") { () -> Int in
                var ran = 0
                while !stop.value, Date() < end { if Self.read(keychain, ours, .quiet) == errSecSuccess { ran += 1 } }
                return ran
            }
        }
        eventually("the stream runs") { fake.calls(to: ours).count > 50 }
        let start = Date()
        let open = read(theirs, .open)
        let took = Date().timeIntervalSince(start)
        stop.value = true
        for thread in stream { XCTAssertGreaterThan(join(thread) ?? 0, 0) }
        XCTAssertEqual(open, errSecSuccess)
        XCTAssertLessThan(took, 5, "the open call waited for the stream to end")
    }

    func test_whileADialogIsUp_aQuietCallForAnyItem_comesBackAtOnce() {
        limits(dialogAfter: 0.05)
        let dialog = fake.holdDialogs()
        let asking = spawnRead(theirs, .open)
        XCTAssertTrue(dialog.waitForCall())
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(read(ours, .quiet, timeout: 10), errSecInteractionNotAllowed,
                       "a quiet call waits as long as the dialog")
        XCTAssertEqual(fake.calls(to: ours).count, 0)
        XCTAssertEqual(fake.switchSets, [], "the switch was set under an open dialog")

        // Another open call is let in beside it.
        XCTAssertEqual(read(ours, .open), errSecSuccess)

        dialog.open()
        XCTAssertEqual(join(asking), errSecSuccess)
        XCTAssertEqual(read(ours, .quiet), errSecSuccess, "control: once answered, quiet calls run")
    }

    /// What counts is the oldest open call still running, not when the first
    /// of a row of them began: short ones one after another are no dialog.
    func test_aRowOfShortOpenCalls_isNotTakenForADialog() {
        limits(dialogAfter: 1.5)
        fake.put(service: "first", value: "1", trusted: true)
        fake.put(service: "second", value: "2", trusted: true)
        let firstInside = fake.stopCalls(to: "first")
        let secondInside = fake.stopCalls(to: "second")
        let first = spawnRead("first", .open)
        XCTAssertTrue(firstInside.waitForCall())
        Thread.sleep(forTimeInterval: 1.6)
        let second = spawnRead("second", .open)
        XCTAssertTrue(secondInside.waitForCall())
        firstInside.open()
        XCTAssertEqual(join(first), errSecSuccess)
        eventually("the first call is gone") { keychain.counts.open == 1 }

        // The second one began just now. The quiet call waits for it.
        let quiet = spawnRead(ours, .quiet)
        Thread.sleep(forTimeInterval: 0.05)
        secondInside.open()
        XCTAssertEqual(join(second), errSecSuccess)
        XCTAssertEqual(join(quiet), errSecSuccess, "the quiet call went by the first call's age")
    }

    // MARK: - A quiet call that hangs

    /// The main thread reads session tokens in open mode. It must not wait
    /// for a quiet call that hangs.
    func test_aQuietCallThatHangs_doesNotHoldAnOpenOne_whichThenRunsQuietly() {
        limits(stuckAfter: 0.2)
        fake.put(service: "stuck", value: "stuck", trusted: true)
        let inside = fake.stopCalls(to: "stuck")
        let stuck = spawnRead("stuck", .quiet)
        XCTAssertTrue(inside.waitForCall())

        XCTAssertEqual(read(ours, .open), errSecSuccess, "an item that needs no dialog is read as usual")
        fake.answer = .deny
        XCTAssertEqual(read(theirs, .open), errSecInteractionNotAllowed, "nobody was asked, so nobody refused")
        XCTAssertEqual(fake.dialogs, [], "macOS asked with a quiet call inside")
        XCTAssertEqual(fake.calls(to: ours).map(\.dialogsAllowed), [false])
        XCTAssertEqual(fake.calls(to: theirs).map(\.dialogsAllowed), [false])
        XCTAssertEqual(fake.switchSets, [false])

        inside.open()
        XCTAssertEqual(join(stuck), errSecSuccess)
        XCTAssertEqual(read(theirs, .open), errSecAuthFailed, "control: with nothing stuck, macOS asks again")
        XCTAssertEqual(fake.dialogs, [theirs])
        XCTAssertEqual(fake.switchSets, [false, true])
    }

    /// The app reads a hundred items in a row at launch. Each waiting anew
    /// for the same hung call would hold the main thread for minutes.
    func test_onceAQuietCallIsStuck_openCallsDoNotEachWaitForIt() {
        limits(stuckAfter: 0.5)
        fake.put(service: "stuck", value: "stuck", trusted: true)
        let inside = fake.stopCalls(to: "stuck")
        let stuck = spawnRead("stuck", .quiet)
        XCTAssertTrue(inside.waitForCall())
        let keychain = self.keychain, ours = self.ours
        let start = Date()
        let statuses = onWorker("twenty open reads", timeout: 20) { (0..<20).map { _ in Self.read(keychain, ours, .open) } }
        XCTAssertEqual(statuses, Array(repeating: errSecSuccess, count: 20))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "every call waited its turn behind the stuck one")
        inside.open()
        XCTAssertEqual(join(stuck), errSecSuccess)
    }

    // MARK: - A switch that cannot be set

    func test_aSwitchThatCannotBeTurnedOff_runsNoQuietCall() {
        fake.failsTurningOff = true
        XCTAssertEqual(read(ours, .quiet), errSecInteractionNotAllowed)
        XCTAssertEqual(read(theirs, .quiet), errSecInteractionNotAllowed)
        XCTAssertEqual(fake.allCalls.count, 0, "a quiet call ran with the switch on")
        XCTAssertEqual(fake.dialogs, [])

        fake.answer = .deny
        XCTAssertEqual(read(theirs, .open), errSecAuthFailed, "the switch is still on, so a Deny is a Deny")

        fake.failsTurningOff = false
        XCTAssertEqual(read(ours, .quiet), errSecSuccess)
    }

    func test_aSwitchThatCannotBeTurnedBackOn_makesNoRefusalADenial_andIsTriedAgain() {
        fake.answer = .deny
        fake.failsTurningOn = true
        XCTAssertEqual(read(ours, .quiet), errSecSuccess)

        XCTAssertEqual(read(ours, .open), errSecSuccess, "an item that needs no dialog is read as usual")
        XCTAssertEqual(read(theirs, .open), errSecInteractionNotAllowed, "the switch was off: nobody refused")
        XCTAssertEqual(fake.dialogs, [])

        fake.failsTurningOn = false
        XCTAssertEqual(read(theirs, .open), errSecAuthFailed, "the next open call turns it back on, and macOS asks")
        XCTAssertEqual(fake.dialogs, [theirs])
    }

    /// After a failed turn-on, an open call runs with the switch off. The next
    /// one can turn it on, but not under the first.
    func test_twoOpenCalls_afterAFailedTurnOn_doNotChangeTheSwitchUnderOneAnother() {
        limits()
        fake.put(service: "first", value: "1", trusted: false)
        fake.answer = .deny
        fake.failsTurningOn = true
        XCTAssertEqual(read(ours, .quiet), errSecSuccess)

        let inside = fake.stopCalls(to: "first")
        let first = spawnRead("first", .open)
        XCTAssertTrue(inside.waitForCall())
        fake.failsTurningOn = false
        let second = spawnRead(theirs, .open)
        eventually("the second call waits") { keychain.counts.openWaiting == 1 }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(fake.calls(to: theirs).count, 0)
        XCTAssertEqual(fake.switchSets, [false], "the switch was set while the first call ran")

        inside.open()
        XCTAssertEqual(join(first), errSecInteractionNotAllowed)
        XCTAssertEqual(join(second), errSecAuthFailed)
        XCTAssertEqual(fake.calls(to: "first").map(\.dialogsAllowed), [false])
        XCTAssertEqual(fake.calls(to: theirs).map(\.dialogsAllowed), [true])
        XCTAssertEqual(fake.dialogs, [theirs])
    }

    // MARK: - The real keychain, under XCTest

    /// Every test relies on this one: a call that got past its stub, or came
    /// after its test ended, reads nothing. The item does not exist, so this
    /// shows no dialog either way.
    func test_underXCTest_theRealKeychainIsNeverCalled() throws {
        try XCTSkipIf(KeychainTestBoundary.allowsLiveReads, "a live run")
        let service = "no such item \(UUID().uuidString)"
        XCTAssertTrue(KeychainTestBoundary.refusesRealReads)
        let query = Self.item(service)
        XCTAssertEqual(KeychainInteraction.live.copyMatching(query, nil, mode: .open), errSecItemNotFound)
        XCTAssertEqual(KeychainInteraction.live.copyMatching(query, nil, mode: .quiet), errSecItemNotFound)
        XCTAssertEqual(KeychainInteraction.live.update(query, query, mode: .open), errSecItemNotFound)
        XCTAssertEqual(KeychainInteraction.live.delete(query, mode: .open), errSecItemNotFound)
        XCTAssertEqual(KeychainTestBoundary.refusedCalls(for: service), 4)
    }
}
#endif
