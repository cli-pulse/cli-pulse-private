import Foundation
import Security

/// 1.64 (SEN-1): the one place CLI Pulse calls `SecItem…`, and what decides
/// whether macOS may show its "wants to use … in your keychain" dialog for
/// the call.
///
/// Measured on macOS 27.2.1, with an item in the login keychain whose access
/// list does not name the process:
///  - `kSecUseAuthenticationUIFail` in the query does not keep the dialog
///    away: the read waits for it.
///  - `SecKeychainSetUserInteractionAllowed(false)` does. The read fails in
///    milliseconds, with `errSecAuthFailed`, which is also what Deny gives.
///
/// That function is a switch for the whole process, so every call here says
/// which way it needs it:
///  - `.quiet`: off. macOS cannot ask; a call it would have had to ask about
///    ends in `errSecInteractionNotAllowed`.
///  - `.open`: on. macOS may ask, and the call waits for the answer. Its
///    status is macOS's own: a Deny is a Deny, however fast or late.
///
/// Calls of one mode may overlap, calls of different modes never do, so the
/// switch does not change while a call runs, and what a status means follows
/// from the mode the call ran in, never from how long it took:
///  - An open call waits for the quiet calls already running. They cannot be
///    waiting on a dialog, and take milliseconds. New quiet calls stay out
///    while one waits, so it gets its turn. Overlapping a quiet call is never
///    a reason for it to fail.
///  - Should a quiet call hang, an open one stops waiting for it
///    (`stuckAfter`) and runs as a quiet call beside it: the main thread reads
///    session tokens this way. An item that needs no dialog is read as usual;
///    one that does gives `errSecInteractionNotAllowed`. So does an open call
///    whose switch could not be turned back on. An open call never runs with
///    the switch off in any other way.
///  - A quiet call waits a moment for open ones. When that is not enough (a
///    dialog is up), it comes back with `errSecInteractionNotAllowed` and the
///    keychain is not called, whatever item it was for.
///
/// `SecKeychainSetUserInteractionAllowed` is public, and deprecated since
/// macOS 10.10 with the rest of the file-based keychain. Moving our own items
/// to the data-protection keychain, which has no access lists, would remove
/// the need for it for those items only. Claude Code's, Zed's and the
/// browsers' items are in the login keychain, and need it until those apps
/// move them. iOS and watchOS have neither the dialog nor the switch: there
/// both modes are the plain call.
///
/// Two callers do not go through here; `ClaudeKeychainGateReferenceTests`
/// lists them: `CredentialBridge` (the data-protection keychain) and the
/// bundled Swift helper's `AppGroupConfigReader`, which does not link this
/// package (SEN-1b). `scripts/check_keychain_quiet_read.sh` compiles this file
/// on its own and checks it on a real keychain, so it uses nothing else here.
final class KeychainInteraction: @unchecked Sendable {
    enum Mode: Sendable, Equatable {
        case quiet
        case open
    }

    /// The Security calls themselves. Tests put a fake keychain here, below
    /// everything, so the production reads run through all of the above.
    struct Raw: Sendable {
        var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        var add: @Sendable (CFDictionary) -> OSStatus
        var delete: @Sendable (CFDictionary) -> OSStatus
        /// The process-wide switch. Never called on iOS and watchOS.
        var setDialogsAllowed: @Sendable (Bool) -> OSStatus
    }

    static let live = KeychainInteraction(raw: .live)
    /// What every caller uses: `live`, except in a test with a fake keychain.
    nonisolated(unsafe) static var shared = live

    private let raw: Raw
    private let dialogAfter: TimeInterval
    private let quietWait: TimeInterval
    private let stuckAfter: TimeInterval
    /// Nanoseconds that only go forward, whatever the Mac's clock is set to.
    private let now: @Sendable () -> UInt64

    /// Guards everything below. Held while the switch is set, never across a
    /// `SecItem…` call.
    private let state = NSCondition()
    /// When each call now running in that mode began, oldest first. At most
    /// one of the two has any.
    private var quietStarts: [UInt64] = []
    private var openStarts: [UInt64] = []
    private var openWaiting = 0
    /// What the last successful set of the switch said. On while an open call
    /// runs, off while a quiet one does.
    private var switchOn = true

    /// - Parameters:
    ///   - dialogAfter: an open call that has run this long is taken to be
    ///     waiting on a dialog: quiet calls do not wait for it.
    ///   - quietWait: how long a quiet call waits for open ones at most.
    ///   - stuckAfter: how long an open call waits for quiet ones at most, and
    ///     how long a quiet call has run when open ones no longer wait for it.
    ///   - now: the clock the three are measured on. Tests pass their own, so
    ///     that no result depends on how fast the machine is.
    init(
        raw: Raw, dialogAfter: TimeInterval = 0.25, quietWait: TimeInterval = 0.25, stuckAfter: TimeInterval = 2,
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.raw = raw
        self.dialogAfter = dialogAfter
        self.quietWait = quietWait
        self.stuckAfter = stuckAfter
        self.now = now
    }

    // MARK: - The calls

    /// `SecItemCopyMatching`.
    func copyMatching(
        _ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?, mode: Mode
    ) -> OSStatus {
        run(mode) { raw.copyMatching(query, result) }
    }

    /// `SecItemUpdate`.
    func update(_ query: CFDictionary, _ attributes: CFDictionary, mode: Mode) -> OSStatus {
        run(mode) { raw.update(query, attributes) }
    }

    /// `SecItemAdd`, with no result asked for.
    func add(_ attributes: CFDictionary, mode: Mode) -> OSStatus {
        run(mode) { raw.add(attributes) }
    }

    /// `SecItemDelete`.
    func delete(_ query: CFDictionary, mode: Mode) -> OSStatus {
        run(mode) { raw.delete(query) }
    }

    /// For tests: how many calls run in each mode, and how many open ones wait.
    var counts: (quiet: Int, open: Int, openWaiting: Int) {
        state.lock()
        defer { state.unlock() }
        return (quietStarts.count, openStarts.count, openWaiting)
    }

    // MARK: - One mode at a time

    private func run(_ mode: Mode, _ call: () -> OSStatus) -> OSStatus {
        #if os(macOS)
        guard let entry = mode == .quiet ? enterQuiet() : enterOpen() else { return errSecInteractionNotAllowed }
        let status = call()
        leave(entry)
        // With the switch off macOS could not ask, so nobody refused.
        return entry.mode == .quiet && status == errSecAuthFailed ? errSecInteractionNotAllowed : status
        #else
        return call()
        #endif
    }

    #if os(macOS)
    /// A call inside: the mode it runs in, and when it began.
    private struct Entry {
        let mode: Mode
        let start: UInt64
    }

    /// Nil when the call must not run: an open call is in the way, or the
    /// switch could not be turned off.
    private func enterQuiet() -> Entry? {
        state.lock()
        defer { state.unlock() }
        let arrived = now()
        while !openStarts.isEmpty || openWaiting > 0 {
            if let oldest = openStarts.first, seconds(since: oldest) >= dialogAfter { return nil }
            if seconds(since: arrived) >= quietWait { return nil }
            waitAMoment()
        }
        if quietStarts.isEmpty {
            guard raw.setDialogsAllowed(false) == errSecSuccess else { return nil }
            switchOn = false
        }
        return began(.quiet)
    }

    private func enterOpen() -> Entry {
        state.lock()
        defer { state.unlock() }
        let arrived = now()
        openWaiting += 1
        defer { openWaiting -= 1 }
        while let oldest = quietStarts.first {
            // The switch is off and stays off: join them.
            if seconds(since: min(arrived, oldest)) >= stuckAfter { return began(.quiet) }
            waitAMoment()
        }
        // Off with nobody inside only when the last quiet call could not turn
        // it back on. Nobody inside, so it is safe to set here.
        if !switchOn { turnSwitchOn() }
        return began(switchOn ? .open : .quiet)
    }

    private func leave(_ entry: Entry) {
        state.lock()
        defer { state.unlock() }
        switch entry.mode {
        case .quiet:
            if let index = quietStarts.firstIndex(of: entry.start) { quietStarts.remove(at: index) }
            guard quietStarts.isEmpty else { return }
            turnSwitchOn()
        case .open:
            if let index = openStarts.firstIndex(of: entry.start) { openStarts.remove(at: index) }
            guard openStarts.isEmpty else { return }
        }
        state.broadcast()
    }

    /// Under `state`, like the two below it.
    private func began(_ mode: Mode) -> Entry {
        let entry = Entry(mode: mode, start: now())
        switch mode {
        case .quiet: quietStarts.append(entry.start)
        case .open: openStarts.append(entry.start)
        }
        return entry
    }

    private func turnSwitchOn() {
        if raw.setDialogsAllowed(true) == errSecSuccess { switchOn = true }
    }

    /// Until the last call inside has left, or for 10 ms; then the limits are
    /// looked at again. They are on `now`, but this wait ends at a time of day:
    /// if the Mac's clock is set back just then, it can last longer, until that
    /// call leaves or the clock has caught up.
    private func waitAMoment() {
        _ = state.wait(until: Date(timeIntervalSinceNow: 0.01))
    }

    private func seconds(since start: UInt64) -> TimeInterval {
        TimeInterval(now() - start) / 1_000_000_000
    }
    #endif
}

extension KeychainInteraction.Raw {
    /// The real keychain, except under XCTest (`KeychainTestBoundary`).
    static let live = KeychainInteraction.Raw(
        copyMatching: { query, result in
            if KeychainTestBoundary.refuses(query) { return errSecItemNotFound }
            return SecItemCopyMatching(query, result)
        },
        update: { query, attributes in
            if KeychainTestBoundary.refuses(query) { return errSecItemNotFound }
            return SecItemUpdate(query, attributes)
        },
        add: { attributes in
            if KeychainTestBoundary.refuses(attributes) { return errSecInteractionNotAllowed }
            return SecItemAdd(attributes, nil)
        },
        delete: { query in
            if KeychainTestBoundary.refuses(query) { return errSecItemNotFound }
            return SecItemDelete(query)
        },
        setDialogsAllowed: { allowed in
            #if os(macOS)
            if KeychainTestBoundary.refusesRealReads { return errSecSuccess }
            return SecKeychainSetUserInteractionAllowed(allowed)
            #else
            return errSecSuccess
            #endif
        })
}

/// 1.64 (SEN-1): under XCTest the real keychain is never called: every call
/// that reaches `KeychainInteraction.Raw.live` finds nothing, changes nothing
/// and is noted here.
///
/// A test binary is not on the access list of any item this Mac's apps wrote,
/// so a real read would show macOS's dialog on someone's screen, and the
/// suite would wait for it. That holds for a test that forgot its stub, and
/// for a worker that outlives its test and calls after tearDown.
/// `RUN_LIVE_TESTS=1` runs, which read this Mac's real sources on purpose,
/// are let through.
enum KeychainTestBoundary {
    static let isRunningUnderXCTest = NSClassFromString("XCTestCase") != nil
    static let allowsLiveReads = ProcessInfo.processInfo.environment["RUN_LIVE_TESTS"] == "1"

    /// True when the real keychain must not be called: under XCTest, outside
    /// a live run.
    static var refusesRealReads: Bool { isRunningUnderXCTest && !allowsLiveReads }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var refused: [String] = []

    /// Whether a real call with `query` must not be made; noted when so.
    static func refuses(_ query: CFDictionary) -> Bool {
        guard refusesRealReads else { return false }
        let attributes = query as NSDictionary
        let item = attributes[kSecAttrService as String] ?? attributes[kSecAttrServer as String]
        lock.lock()
        defer { lock.unlock() }
        refused.append(item as? String ?? "?")
        return true
    }

    /// How often a real call for `item` (its service or server) was refused in
    /// this process. The keychain tests check that it does not grow while they
    /// run.
    static func refusedCalls(for item: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return refused.filter { $0 == item }.count
    }
}
