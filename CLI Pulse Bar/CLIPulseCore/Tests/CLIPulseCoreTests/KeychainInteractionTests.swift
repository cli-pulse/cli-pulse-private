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

    private func read(_ service: String, _ mode: KeychainInteraction.Mode) -> OSStatus? {
        join(spawnRead(service, mode))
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
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        let dialog = fake.holdDialogs()
        fake.answer = .deny
        let asking = spawnRead(theirs, .open)
        XCTAssertTrue(dialog.waitForCall())
        clock.advance(2 * 3600)
        XCTAssertEqual(read(ours, .quiet), KeychainInteraction.deferred)
        dialog.open()
        XCTAssertEqual(join(asking), errSecAuthFailed)
    }

    // MARK: - One mode at a time

    func test_aQuietCallInside_keepsAnOpenOneOut_untilItReturns() {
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
        let inside = fake.stopCalls(to: theirs)
        let open = spawnRead(theirs, .open)
        XCTAssertTrue(inside.waitForCall())
        let quiet = spawnRead(ours, .quiet)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(fake.calls(to: ours).count, 0, "a quiet call ran with the switch on")

        inside.open()
        XCTAssertEqual(join(open), errSecSuccess)
        XCTAssertEqual(join(quiet), errSecSuccess, "a quiet call did not wait for an open one that had just begun")
        XCTAssertEqual(fake.calls(to: ours).map(\.dialogsAllowed), [false])
    }

    func test_overlappingQuietCalls_turnTheSwitchOffOnce_andOnOnce() {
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
        for thread in threads { XCTAssertEqual(join(thread, timeout: 4 * Self.deadline), []) }
        XCTAssertEqual(fake.allCalls.count, 800, "a call came back without running")
        XCTAssertEqual(fake.dialogs.count, fake.calls(to: theirs).filter(\.dialogsAllowed).count)
        XCTAssertEqual(keychain.counts.quiet + keychain.counts.open + keychain.counts.openWaiting, 0)
    }

    // MARK: - Waiting

    func test_whileAnOpenCallWaits_aNewQuietOneStaysOut_andGivesUpAfterItsWait() {
        // On the real clock: this wait only has to end.
        limits(quietWait: 0.1)
        fake.put(service: "late", value: "late", trusted: true)
        let inside = fake.stopCalls(to: ours)
        let quiet = spawnRead(ours, .quiet)
        XCTAssertTrue(inside.waitForCall())
        let open = spawnRead(theirs, .open)
        eventually("the open call waits") { keychain.counts.openWaiting == 1 }

        XCTAssertEqual(read("late", .quiet), KeychainInteraction.deferred)
        XCTAssertEqual(fake.calls(to: "late").count, 0, "a quiet call went in ahead of a waiting open one")

        inside.open()
        XCTAssertEqual(join(quiet), errSecSuccess)
        XCTAssertEqual(join(open), errSecSuccess)
    }

    /// The stream runs on far past the open call's deadline, so the call got
    /// in between, not after it.
    func test_aWaitingOpenCall_isNotStarvedByAStreamOfQuietOnes() {
        limits(quietWait: 0.05)
        fake.pause = { usleep(2000) }
        let keychain = self.keychain, ours = self.ours
        let quiet = stream(of: 6) { _ = Self.read(keychain, ours, .quiet) }
        XCTAssertEqual(read(theirs, .open), errSecSuccess, "the open call waited for the stream to end")
        stopAndJoin(quiet)
        XCTAssertEqual(fake.calls(to: theirs).map(\.dialogsAllowed), [true])
    }

    /// With the clock standing still, a quiet call that waited for the dialog
    /// would wait for good.
    func test_whileADialogIsUp_aQuietCallForAnyItem_comesBackAtOnce() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        let dialog = fake.holdDialogs()
        let asking = spawnRead(theirs, .open)
        XCTAssertTrue(dialog.waitForCall())
        clock.advance(11)
        XCTAssertTrue(keychain.isDialogUp)
        XCTAssertEqual(read(ours, .quiet), KeychainInteraction.deferred, "a quiet call waits as long as the dialog")
        XCTAssertEqual(fake.calls(to: ours).count, 0, "the call was made, and would have waited for the answer")
        XCTAssertEqual(fake.switchSets, [], "the switch was set under an open dialog")
        XCTAssertEqual(fake.stalls, [])

        // An open call is let in, and macOS makes it wait for the answer: what
        // must not wait calls quietly.
        let beside = spawnRead(ours, .open)
        eventually("the open call waits for the dialog") { !fake.stalls.isEmpty }

        dialog.open()
        XCTAssertEqual(join(asking), errSecSuccess)
        XCTAssertEqual(join(beside), errSecSuccess)
        XCTAssertFalse(keychain.isDialogUp)
        XCTAssertEqual(read(ours, .quiet), errSecSuccess, "control: once answered, quiet calls run")
    }

    func test_onlyAnOpenCallOfSomeAge_isTakenForADialog() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        XCTAssertFalse(keychain.isDialogUp)
        let inside = fake.stopCalls(to: ours)
        let quiet = spawnRead(ours, .quiet)
        XCTAssertTrue(inside.waitForCall())
        clock.advance(11)
        XCTAssertFalse(keychain.isDialogUp, "a quiet call cannot be waiting for a dialog")
        inside.open()
        XCTAssertEqual(join(quiet), errSecSuccess)

        let dialog = fake.holdDialogs()
        let asking = spawnRead(theirs, .open)
        XCTAssertTrue(dialog.waitForCall())
        XCTAssertFalse(keychain.isDialogUp, "it began just now")
        clock.advance(11)
        XCTAssertTrue(keychain.isDialogUp)
        dialog.open()
        XCTAssertEqual(join(asking), errSecSuccess)
    }

    /// What counts is the oldest open call still running, not when the first
    /// of a row of them began: short ones one after another are no dialog.
    func test_aRowOfShortOpenCalls_isNotTakenForADialog() {
        let clock = ManualClock()
        limits(dialogAfter: 10, clock: clock)
        fake.put(service: "first", value: "1", trusted: true)
        fake.put(service: "second", value: "2", trusted: true)
        let firstInside = fake.stopCalls(to: "first")
        let secondInside = fake.stopCalls(to: "second")
        let first = spawnRead("first", .open)
        XCTAssertTrue(firstInside.waitForCall())
        clock.advance(11)
        let second = spawnRead("second", .open)
        XCTAssertTrue(secondInside.waitForCall())
        firstInside.open()
        XCTAssertEqual(join(first), errSecSuccess)
        XCTAssertEqual(keychain.counts.open, 1)

        // The second one began just now. The quiet call waits for it.
        let quiet = spawnRead(ours, .quiet)
        Thread.sleep(forTimeInterval: 0.2)
        secondInside.open()
        XCTAssertEqual(join(second), errSecSuccess)
        XCTAssertEqual(join(quiet), errSecSuccess, "the quiet call went by the first call's age")
    }

    // MARK: - A quiet call that hangs

    /// The main thread reads session tokens in open mode. It must not wait
    /// for a quiet call that hangs.
    func test_aQuietCallThatHangs_doesNotHoldAnOpenOne_whichThenRunsQuietly() {
        let clock = ManualClock()
        limits(stuckAfter: 10, clock: clock)
        fake.put(service: "stuck", value: "stuck", trusted: true)
        let inside = fake.stopCalls(to: "stuck")
        let stuck = spawnRead("stuck", .quiet)
        XCTAssertTrue(inside.waitForCall())

        let token = spawnRead(ours, .open)
        eventually("the open call waits") { keychain.counts.openWaiting == 1 }
        XCTAssertEqual(fake.calls(to: ours).count, 0, "it did not wait for a quiet call that had just begun")
        clock.advance(11)
        XCTAssertEqual(join(token), errSecSuccess, "an item that needs no dialog is read as usual")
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
    /// for the same hung call would hold the main thread for minutes. With the
    /// clock standing still, the first that waited anew would wait for good.
    func test_onceAQuietCallIsStuck_openCallsDoNotEachWaitForIt() {
        let clock = ManualClock()
        limits(stuckAfter: 10, clock: clock)
        fake.put(service: "stuck", value: "stuck", trusted: true)
        let inside = fake.stopCalls(to: "stuck")
        let stuck = spawnRead("stuck", .quiet)
        XCTAssertTrue(inside.waitForCall())
        clock.advance(11)
        let keychain = self.keychain, ours = self.ours
        let statuses = onWorker("twenty open reads") { (0..<20).map { _ in Self.read(keychain, ours, .open) } }
        XCTAssertEqual(statuses, Array(repeating: errSecSuccess, count: 20))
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
        // On the real calls, but not the app's own instance, which a call an
        // earlier test left running could be using.
        let real = KeychainInteraction(raw: .live)
        XCTAssertEqual(real.copyMatching(query, nil, mode: .open), errSecItemNotFound)
        XCTAssertEqual(real.copyMatching(query, nil, mode: .quiet), errSecItemNotFound)
        XCTAssertEqual(real.update(query, query, mode: .open), errSecItemNotFound)
        XCTAssertEqual(real.delete(query, mode: .open), errSecItemNotFound)
        XCTAssertEqual(real.add(query, mode: .open), errSecInteractionNotAllowed)
        XCTAssertEqual(KeychainTestBoundary.refusedCalls(for: service), 5)
    }
}
#endif
