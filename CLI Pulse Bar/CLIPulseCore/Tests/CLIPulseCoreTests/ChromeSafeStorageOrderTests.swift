#if os(macOS)
import XCTest
import CommonCrypto
import Security
import SQLite3
@testable import CLIPulseCore

/// 1.60 (N2): the Chromium Safe Storage key is asked for only when a
/// host-matching row needs it, and the Keychain dialog only on a refresh a
/// person started.
///
/// Before, `ChromeCookieImporter.loadCookies` derived the key before reading
/// the database and always allowed interaction, so a Mac with Cursor (imported
/// by default) and several Chromium browsers could see one Keychain dialog per
/// browser on a timer refresh, even when no browser had a Cursor cookie.
///
/// The fixtures are real SQLite files in a temporary home folder laid out the
/// way Chrome lays out its profile, read through the production importer. The
/// Keychain is replaced by a recorder that answers a no-UI read with
/// "interaction not allowed" (an item this app is not yet trusted for) and an
/// interactive read with the password.
final class ChromeSafeStorageOrderTests: XCTestCase {

    private var home: URL!
    private let password = "fixture-safe-storage-password"

    override func setUpWithError() throws {
        try super.setUpWithError()
        ChromeCookieImporter.resetSafeStorageKeyCacheForTesting()
        // 1.64 (SEN-1): the dialog's wait, short for the gate tests below.
        KeychainDialogGate.refreshWait = 0.3
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("safe-storage-order-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        KeychainDialogGate.refreshWait = 60
        ChromeCookieImporter.resetSafeStorageKeyCacheForTesting()
        if let home { try? FileManager.default.removeItem(at: home) }
        try super.tearDownWithError()
    }

    // MARK: - Keychain recorder

    private final class KeychainRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [Bool] = []
        let password: String
        /// What the no-UI read returns: by default, an item this app is not
        /// trusted for yet.
        let noUIStatus: OSStatus
        /// What the dialog returns: by default, the person allows it.
        let interactiveStatus: OSStatus

        init(
            password: String,
            noUIStatus: OSStatus = errSecInteractionNotAllowed,
            interactiveStatus: OSStatus = errSecSuccess
        ) {
            self.password = password
            self.noUIStatus = noUIStatus
            self.interactiveStatus = interactiveStatus
        }

        var interactive: [Bool] { lock.lock(); defer { lock.unlock() }; return calls }
        var interactiveCount: Int { interactive.filter { $0 }.count }

        var lookup: ChromeCookieImporter.SafeStoragePasswordLookup {
            { [self] _, _, allowInteraction in
                lock.lock(); calls.append(allowInteraction); lock.unlock()
                let status = allowInteraction ? interactiveStatus : noUIStatus
                return (status, status == errSecSuccess ? password : nil)
            }
        }
    }

    // MARK: - Fixtures

    private struct Row {
        let host: String
        let name: String
        let plain: String
        let encrypted: Data
    }

    /// Writes `Library/Application Support/Google/Chrome/Default/Cookies`.
    @discardableResult
    private func makeChromeProfile(rows: [Row]) throws -> URL {
        let profile = home
            .appendingPathComponent("Library/Application Support/Google/Chrome/Default", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let url = profile.appendingPathComponent("Cookies")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            sqlite3_close(db); throw XCTSkip("sqlite open failed")
        }
        defer { sqlite3_close(db) }
        let create = """
        CREATE TABLE cookies (
            host_key TEXT, name TEXT, path TEXT, expires_utc INTEGER,
            is_secure INTEGER, is_httponly INTEGER, value TEXT, encrypted_value BLOB
        );
        """
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        for row in rows {
            var stmt: OpaquePointer?
            let insert = "INSERT INTO cookies VALUES (?, ?, '/', 0, 1, 1, ?, ?)"
            XCTAssertEqual(sqlite3_prepare_v2(db, insert, -1, &stmt, nil), SQLITE_OK)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, row.host, -1, transient)
            sqlite3_bind_text(stmt, 2, row.name, -1, transient)
            sqlite3_bind_text(stmt, 3, row.plain, -1, transient)
            _ = row.encrypted.withUnsafeBytes { bytes in
                sqlite3_bind_blob(stmt, 4, bytes.baseAddress, Int32(row.encrypted.count), transient)
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        return url
    }

    private func store(_ url: URL) -> BrowserCookieStore {
        BrowserCookieStore(
            browser: .chrome,
            profile: BrowserProfile(id: "test", name: "Default"),
            kind: .primary,
            label: "Chrome Default",
            databaseURL: url)
    }

    /// Chrome's macOS key: PBKDF2-SHA1(password, "saltysalt", 1003), 16 bytes.
    private func derivedKey() -> Data {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        _ = key.withUnsafeMutableBytes { keyBytes in
            password.utf8CString.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress, passBytes.count - 1,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress, keyLength)
                }
            }
        }
        return key
    }

    /// Chrome's `v10` value: AES-128-CBC, IV of 16 spaces, PKCS7.
    private func encryptV10(_ value: String) -> Data {
        let key = derivedKey()
        let plaintext = Data(value.utf8)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: plaintext.count + kCCBlockSizeAES128)
        var outLen = 0
        let cap = out.count
        let status = out.withUnsafeMutableBytes { o in
            plaintext.withUnsafeBytes { p in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { ivb in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, ivb.baseAddress,
                                p.baseAddress, plaintext.count,
                                o.baseAddress, cap, &outLen)
                    }
                }
            }
        }
        precondition(status == Int32(kCCSuccess))
        out.count = outLen
        return Data("v10".utf8) + out
    }

    private func load(
        _ url: URL,
        interactive: Bool,
        recorder: KeychainRecorder
    ) throws -> [ChromeCookieImporter.CookieRecord] {
        try ChromeCookieImporter.$passwordLookupOverrideForTesting.withValue(recorder.lookup) {
            try ChromeCookieImporter.loadCookies(
                from: store(url),
                matchingDomains: ["cursor.com"],
                domainMatch: .contains,
                allowKeychainInteraction: interactive)
        }
    }

    // MARK: - Order: rows first, key second

    /// No host-matching row: the Keychain is not touched at all, not even by
    /// the no-UI read. Before N2 the key was derived first, unconditionally.
    func test_noMatchingRow_asksForNoKey() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".example.com", name: "sid", plain: "", encrypted: encryptV10("elsewhere")),
        ])
        let recorder = KeychainRecorder(password: password)
        let records = try load(url, interactive: true, recorder: recorder)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(recorder.interactive, [], "no matching row must mean no Keychain read")
    }

    /// Matching rows that are stored in plain text need no key either.
    func test_matchingPlainRowOnly_asksForNoKey() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "plain", plain: "visible", encrypted: Data()),
            Row(host: ".example.com", name: "sid", plain: "", encrypted: encryptV10("elsewhere")),
        ])
        let recorder = KeychainRecorder(password: password)
        let records = try load(url, interactive: true, recorder: recorder)
        XCTAssertEqual(records.map(\.value), ["visible"])
        XCTAssertEqual(recorder.interactive, [])
    }

    /// A matching encrypted row on a refresh a person started: the no-UI read
    /// first, then exactly one interactive request, and the value decrypts.
    func test_matchingEncryptedRow_userInitiated_asksExactlyOnce() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
            Row(host: "www.cursor.com", name: "other", plain: "", encrypted: encryptV10("tok-2")),
        ])
        let recorder = KeychainRecorder(password: password)
        let records = try load(url, interactive: true, recorder: recorder)
        XCTAssertEqual(Set(records.map(\.value)), ["tok-1", "tok-2"])
        XCTAssertEqual(recorder.interactive, [false, true], "one no-UI read, then exactly one request")
    }

    /// The same row on a background refresh: only the no-UI read, and an
    /// error that is not a denial.
    func test_matchingEncryptedRow_background_neverInteractive() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password)
        XCTAssertThrowsError(try load(url, interactive: false, recorder: recorder)) { error in
            guard case ChromeCookieImporter.ImportError.keychainApprovalNeeded = error else {
                return XCTFail("expected keychainApprovalNeeded, got \(error)")
            }
        }
        XCTAssertEqual(recorder.interactive, [false])
    }

    /// A `v11`/`v20` value is not one this reader decrypts: no dialog for it.
    func test_matchingNonV10Row_asksForNoKey() throws {
        var other = encryptV10("tok-1")
        other.replaceSubrange(0..<3, with: Data("v20".utf8))
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: other),
        ])
        let recorder = KeychainRecorder(password: password)
        XCTAssertEqual(try load(url, interactive: true, recorder: recorder).count, 0)
        XCTAssertEqual(recorder.interactive, [])
    }

    /// No Safe Storage item at all: a denial, and no dialog even when allowed.
    func test_missingItem_isDeniedWithoutDialog() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password, noUIStatus: errSecItemNotFound)
        XCTAssertThrowsError(try load(url, interactive: true, recorder: recorder)) { error in
            guard case ChromeCookieImporter.ImportError.keychainDenied = error else {
                return XCTFail("expected keychainDenied, got \(error)")
            }
        }
        XCTAssertEqual(recorder.interactive, [false])
    }

    /// The person cancels the dialog: a denial (remembered for the run).
    func test_userCancels_isDenied() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password, interactiveStatus: errSecUserCanceled)
        XCTAssertThrowsError(try load(url, interactive: true, recorder: recorder)) { error in
            guard case ChromeCookieImporter.ImportError.keychainDenied = error else {
                return XCTFail("expected keychainDenied, got \(error)")
            }
        }
        XCTAssertEqual(recorder.interactive, [false, true])
    }

    /// A manual refresh whose dialog cannot be shown (locked Keychain or
    /// screen): nobody said no, so it is not a denial.
    func test_manualRefreshWithoutAnAnswer_isNotADenial() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password, interactiveStatus: errSecInteractionNotAllowed)
        XCTAssertThrowsError(try load(url, interactive: true, recorder: recorder)) { error in
            guard case ChromeCookieImporter.ImportError.keychainApprovalNeeded = error else {
                return XCTFail("expected keychainApprovalNeeded, got \(error)")
            }
        }
    }

    /// Once read, the key is cached for the browser: the next read asks nothing.
    func test_cachedKey_asksNothingTheSecondTime() throws {
        let url = try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password)
        _ = try load(url, interactive: true, recorder: recorder)
        let second = KeychainRecorder(password: password)
        XCTAssertEqual(try load(url, interactive: false, recorder: second).map(\.value), ["tok-1"])
        XCTAssertEqual(second.interactive, [])
    }

    // MARK: - 1.64 (SEN-1): the dialog read goes through the keychain dialog gate

    /// The Safe Storage read itself, as `gatedPasswordLookup` is given it: the
    /// no-UI read finds an item this app is not trusted for yet, and the
    /// dialog read is one nobody answers until `releaseAll`. Called on the
    /// gate's queue, so its record is kept under a lock.
    private final class UnansweredLookup: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Bool] = []
        private let answer = DispatchSemaphore(value: 0)

        var calls: [Bool] { lock.withLock { recorded } }

        var lookup: ChromeCookieImporter.SafeStoragePasswordLookup {
            { [self] _, _, allowInteraction in
                lock.withLock { recorded.append(allowInteraction) }
                // Bounded, so a test that forgot to answer cannot hang the suite.
                if allowInteraction { _ = answer.wait(timeout: .now() + 10) }
                return (errSecInteractionNotAllowed, nil)
            }
        }

        func releaseAll() { for _ in 0..<8 { answer.signal() } }
    }

    private func dialogGate() -> KeychainDialogGate {
        KeychainDialogGate(label: "test.safe-storage.\(UUID().uuidString)")
    }

    /// `body` on a worker; its result, or nil when it has not returned within
    /// `timeout` seconds, so a lookup whose wait stopped being bounded fails
    /// the test instead of hanging it. The caller releases what the worker
    /// waits on, and joins `workers`, in a `defer`.
    private func onWorker<T>(
        _ name: String, joining workers: DispatchGroup, timeout: TimeInterval = 2, _ body: @escaping () -> T
    ) -> T? {
        let result = LockedValue<T?>(nil)
        let done = expectation(description: name)
        workers.enter()
        DispatchQueue.global().async {
            result.value = body()
            done.fulfill()
            workers.leave()
        }
        wait(for: [done], timeout: timeout)
        return result.value
    }

    func test_interactiveSafeStorage_withTheGateBusy_readsAsApprovalNeeded() {
        let gate = dialogGate()
        let other = DispatchSemaphore(value: 0)
        let workers = DispatchGroup()
        defer {
            for _ in 0..<4 { other.signal() }
            XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        }
        let opened = onWorker("another item's unanswered dialog", joining: workers) {
            gate.read(item: "another item", waitingAtMost: 0.05,
                      { () -> Int in _ = other.wait(timeout: .now() + 10); return 0 }, late: { _ in })
        }
        guard case .stillOpen? = opened else { return XCTFail("the other item's read was not left open") }
        let raw = UnansweredLookup()
        let result = onWorker("Safe Storage dialog read", joining: workers) {
            ChromeCookieImporter.gatedPasswordLookup(
                service: "Chrome Safe Storage", account: "Chrome", allowInteraction: true,
                gate: gate, raw: raw.lookup)
        }
        XCTAssertEqual(result?.status, errSecInteractionNotAllowed)
        XCTAssertNil(result?.password)
        XCTAssertEqual(raw.calls, [], "a second dialog while another was open")
    }

    func test_anUnansweredSafeStorageDialog_endsInApprovalNeeded_notADenial() {
        let gate = dialogGate()
        let raw = UnansweredLookup()
        let workers = DispatchGroup()
        defer {
            raw.releaseAll()
            XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        }
        let start = Date()
        let outcome = onWorker("Safe Storage key", joining: workers, timeout: 3) { () -> Error? in
            do {
                _ = try ChromeCookieImporter.chromeSafeStorageKey(
                    for: .chrome,
                    allowInteraction: true,
                    passwordLookup: { service, account, allowInteraction in
                        ChromeCookieImporter.gatedPasswordLookup(
                            service: service, account: account, allowInteraction: allowInteraction,
                            gate: gate, raw: raw.lookup)
                    })
                return nil
            } catch {
                return error
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "the wait for the dialog was not bounded")
        guard let error = outcome ?? nil, case ChromeCookieImporter.ImportError.keychainApprovalNeeded = error else {
            return XCTFail("expected keychainApprovalNeeded, got \(String(describing: outcome))")
        }
        XCTAssertEqual(raw.calls.filter { $0 }.count, 1, "one dialog, and only one")
    }

    func test_whileItsDialogIsOpen_theSafeStorageItemIsNotReadEvenQuietly() {
        let gate = dialogGate()
        let raw = UnansweredLookup()
        let workers = DispatchGroup()
        defer {
            raw.releaseAll()
            XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(gate))
        }
        let asked = onWorker("Safe Storage dialog read", joining: workers) {
            ChromeCookieImporter.gatedPasswordLookup(
                service: "Chrome Safe Storage", account: "Chrome", allowInteraction: true,
                gate: gate, raw: raw.lookup)
        }
        XCTAssertEqual(asked?.status, errSecInteractionNotAllowed)
        XCTAssertEqual(raw.calls, [true])

        let quiet = onWorker("Safe Storage quiet read", joining: workers) {
            ChromeCookieImporter.gatedPasswordLookup(
                service: "Chrome Safe Storage", account: "Chrome", allowInteraction: false,
                gate: gate, raw: raw.lookup)
        }
        XCTAssertEqual(quiet?.status, errSecInteractionNotAllowed)
        XCTAssertEqual(raw.calls, [true], "the item was read while its dialog was open")

        // Control: another browser's item is still read without a dialog.
        _ = onWorker("another browser's quiet read", joining: workers) {
            ChromeCookieImporter.gatedPasswordLookup(
                service: "Brave Safe Storage", account: "Brave", allowInteraction: false,
                gate: gate, raw: raw.lookup)
        }
        XCTAssertEqual(raw.calls, [true, false])
    }

    // MARK: - 1.64 (SEN-1): the live lookup, down to the Keychain calls

    /// `loadCookies` with nothing replaced above `SecItem…`: the importer's own
    /// lookup, the dialog gate and `KeychainInteraction`, on a Keychain in
    /// memory holding Chrome's Safe Storage item, which does not trust this
    /// process. Chrome's outcome is what the Keychain's status decides: the
    /// error thrown is the same for any of them.
    private func loadLive(
        _ url: URL, interactive: Bool, answer: FakeKeychain.Answer = .allow
    ) -> (result: Result<[String], Error>, outcomes: [BrowserCookieKeychainOutcome], fake: FakeKeychain) {
        let fake = FakeKeychain()
        fake.put(service: "Chrome Safe Storage", account: "Chrome", value: password, trusted: false)
        fake.answer = answer
        // Long limits: a slow machine must not decide what is read. Not endless
        // ones: this runs on the test's own thread.
        let limit = 2 * FakeKeychainTestCase.deadline
        KeychainInteraction.shared = KeychainInteraction(
            raw: fake.raw, dialogAfter: limit, quietWait: limit, stuckAfter: limit)
        KeychainDialogGate.refreshWait = limit
        let outcomes = LockedValue<[BrowserCookieKeychainOutcome]>([])
        let savedHandler = BrowserCookieKeychainOutcomeHandler.handler
        BrowserCookieKeychainOutcomeHandler.handler = { _, outcome in outcomes.mutate { $0.append(outcome) } }
        defer {
            BrowserCookieKeychainOutcomeHandler.handler = savedHandler
            XCTAssertTrue(KeychainDialogGateTests.waitUntilFree(.shared, timeout: FakeKeychainTestCase.deadline))
            KeychainInteraction.shared = .live
        }
        let result = Result {
            try ChromeCookieImporter.loadCookies(
                from: store(url), matchingDomains: ["cursor.com"], domainMatch: .contains,
                allowKeychainInteraction: interactive).map(\.value)
        }
        XCTAssertEqual(fake.violations, [])
        return (result, outcomes.value, fake)
    }

    private func cursorProfile() throws -> URL {
        try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
    }

    func test_theLiveLookup_inABackgroundRefresh_showsNoDialog_andReportsApprovalNeeded() throws {
        let (result, outcomes, fake) = loadLive(try cursorProfile(), interactive: false)
        guard case .failure(ChromeCookieImporter.ImportError.keychainApprovalNeeded) = result else {
            return XCTFail("expected keychainApprovalNeeded, got \(result)")
        }
        XCTAssertEqual(fake.dialogs, [])
        XCTAssertEqual(fake.calls(to: "Chrome Safe Storage").map(\.dialogsAllowed), [false], "one read, with the dialogs off")
        XCTAssertEqual(fake.calls(to: "Chrome Safe Storage").map(\.saysUIFail), [true])
        XCTAssertEqual(outcomes, [.approvalNeeded])
    }

    func test_theLiveLookup_inARefreshAPersonStarted_asksOnce() throws {
        let (result, outcomes, fake) = loadLive(try cursorProfile(), interactive: true)
        XCTAssertEqual(try result.get(), ["tok-1"])
        XCTAssertEqual(fake.dialogs, ["Chrome Safe Storage"])
        XCTAssertEqual(fake.calls(to: "Chrome Safe Storage").map(\.dialogsAllowed), [false, true])
        XCTAssertEqual(outcomes, [])
    }

    func test_theLiveLookup_aDenyIsADeny() throws {
        let (result, outcomes, fake) = loadLive(try cursorProfile(), interactive: true, answer: .deny)
        guard case .failure(ChromeCookieImporter.ImportError.keychainDenied) = result else {
            return XCTFail("expected keychainDenied, got \(result)")
        }
        XCTAssertEqual(fake.dialogs, ["Chrome Safe Storage"])
        XCTAssertEqual(outcomes, [.refusedOrAuthFailed])
    }

    // MARK: - The refresh's origin reaches the Keychain read

    private func importer() -> BrowserCookieAutoImporter {
        BrowserCookieAutoImporter(
            client: BrowserCookieClient(configuration: .init(homeDirectories: [home])),
            browsers: [.chrome])
    }

    @MainActor
    private func importHeader(
        _ importer: BrowserCookieAutoImporter,
        recorder: KeychainRecorder,
        through manager: DataRefreshManager,
        as interaction: RefreshInteraction
    ) async -> String? {
        let box = HeaderBox()
        await ChromeCookieImporter.$passwordLookupOverrideForTesting.withValue(recorder.lookup) {
            await manager.requestRefresh(interaction) {
                box.header = await importer.importCookieHeader(
                    domains: CursorCollector.cookieDomains,
                    knownSessionCookieNames: [],
                    logger: nil)
            }.value
        }
        return box.header
    }

    @MainActor
    private final class HeaderBox { var header: String? }

    @MainActor
    private func manager() -> DataRefreshManager {
        DataRefreshManager(api: APIClient(
            supabaseURL: "https://stub.cli-pulse.test",
            supabaseAnonKey: "anon"))
    }

    /// Timer, adaptive tick and helper notice call `requestRefresh(using:)`
    /// with no interaction: never a dialog. A manual refresh afterwards still
    /// asks once — the background miss was not remembered as a refusal.
    @MainActor
    func test_backgroundRefresh_neverInteractive_thenManualRefreshAsksOnce() async throws {
        try makeChromeProfile(rows: [
            Row(host: ".cursor.com", name: "WorkosCursorSessionToken", plain: "", encrypted: encryptV10("tok-1")),
        ])
        let recorder = KeychainRecorder(password: password)
        let importer = importer()
        let manager = manager()

        let background = await importHeader(importer, recorder: recorder, through: manager, as: .background)
        XCTAssertNil(background)
        XCTAssertFalse(recorder.interactive.isEmpty, "the no-UI read still runs")
        XCTAssertEqual(recorder.interactiveCount, 0, "a background refresh never allows the dialog")

        let manual = await importHeader(importer, recorder: recorder, through: manager, as: .userInitiated)
        XCTAssertEqual(manual, "WorkosCursorSessionToken=tok-1")
        XCTAssertEqual(recorder.interactiveCount, 1, "a manual refresh asks exactly once")
    }

    /// The default of `requestRefresh(using:)` is background.
    @MainActor
    func test_requestRefreshDefault_isBackground() async {
        let manager = manager()
        let box = InteractionBox()
        await manager.requestRefresh { box.value = RefreshInteraction.current }.value
        XCTAssertEqual(box.value, .background)
        await manager.requestRefresh(.userInitiated) { box.value = RefreshInteraction.current }.value
        XCTAssertEqual(box.value, .userInitiated)
    }

    @MainActor
    private final class InteractionBox { var value: RefreshInteraction? }

    // MARK: - Wiring the tests above cannot see

    private static let appSources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CLIPulseCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // CLIPulseCore
        .deletingLastPathComponent()   // CLI Pulse Bar

    private func source(_ relative: String) throws -> String {
        let raw = try String(contentsOf: Self.appSources.appendingPathComponent(relative), encoding: .utf8)
        return raw.components(separatedBy: "\n").map { line -> String in
            guard let comment = line.range(of: "//") else { return line }
            return String(line[..<comment.lowerBound])
        }.joined(separator: "\n")
    }

    /// 1.64 (SEN-1): the tests above call `gatedPasswordLookup` directly, and
    /// every test that loads cookies replaces the lookup, so none of them sees
    /// whether the importer's live lookup goes through the gate at all.
    func test_theLiveSafeStorageLookup_goesThroughTheDialogGate() throws {
        let importer = try source("CLIPulseCore/Sources/CLIPulseCore/Vendor/SweetCookieKit/ChromeCookieImporter.swift")
        let start = try XCTUnwrap(importer.range(of: "static func loadCookies("), "loadCookies is gone")
        let end = try XCTUnwrap(importer.range(of: "struct CookieRow", range: start.upperBound..<importer.endIndex))
        let body = importer[start.upperBound..<end.lowerBound]
        let gated = try XCTUnwrap(body.range(of: "Self.gatedPasswordLookup("),
                                  "the live Safe Storage lookup no longer goes through the dialog gate")
        let call = body[gated.upperBound...]
        XCTAssertTrue(call.contains("gate: .shared"), "the live lookup uses a gate of its own")
        XCTAssertTrue(call.contains("Self.findGenericPassword("), "the gate no longer wraps the Keychain read")
        // The read is reached only through the gate: its declaration and that one call.
        XCTAssertEqual(importer.components(separatedBy: "findGenericPassword(").count - 1, 2,
                       "findGenericPassword is called outside the gate")
    }

    /// The Mac's three refresh controls are the manual refresh, and the
    /// manual refresh is the one that passes `.userInitiated`.
    func test_macRefreshControls_requestTheManualRefresh() throws {
        for file in ["CLI Pulse Bar/OverviewTab.swift", "CLI Pulse Bar/MenuBarView.swift", "CLI Pulse Bar/CLIPulseBarApp.swift"] {
            XCTAssertTrue(try source(file).contains("requestManualRefresh()"), "\(file) refresh control")
        }
        let core = try source("CLIPulseCore/Sources/CLIPulseCore/DataRefreshManager.swift")
        guard let start = core.range(of: "public func requestManualRefresh() {") else {
            return XCTFail("requestManualRefresh is gone")
        }
        let body = core[start.upperBound...].prefix { $0 != "}" }
        XCTAssertTrue(body.contains("requestRefresh(.userInitiated)"), String(body))
        guard let plain = core.range(of: "public func requestRefresh() {") else {
            return XCTFail("requestRefresh is gone")
        }
        let plainBody = core[plain.upperBound...].prefix { $0 != "}" }
        XCTAssertTrue(plainBody.contains("requestRefresh(.background)"), String(plainBody))
    }
}

/// The interaction a refresh is started with reaches a collector the way a
/// real refresh runs it: `runCollectorPass`, its bounded task group, and
/// `runOneCollectorWithOutcome`. A `Task.detached` anywhere on that path
/// would drop it back to `.background` and turn this red.
final class RefreshInteractionCollectorPassTests: XCTestCase {
    private var originalDefaults: UserDefaults?
    private var originalLock: GeminiCredentialMutationLock!
    private var lockPath: String!

    override func setUp() {
        super.setUp()
        // `runCollectorPass` reconciles the shared-credential owner first;
        // with no defaults it does nothing, and the lock is a temporary file.
        originalDefaults = ProviderSharedCredentialOwner.defaults
        ProviderSharedCredentialOwner.defaults = nil
        originalLock = ProviderSharedCredentialOwner.mutationLock
        lockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("refresh-interaction-\(UUID().uuidString).lock").path
        ProviderSharedCredentialOwner.mutationLock = GeminiCredentialMutationLock(lockFilePath: lockPath)
    }

    override func tearDown() {
        ProviderSharedCredentialOwner.mutationLock = originalLock
        ProviderSharedCredentialOwner.defaults = originalDefaults
        try? FileManager.default.removeItem(atPath: lockPath)
        super.tearDown()
    }

    private actor Seen {
        var values: [RefreshInteraction] = []
        func add(_ value: RefreshInteraction) { values.append(value) }
    }

    private struct InteractionRecordingCollector: ProviderCollector {
        let seen: Seen
        let kind: ProviderKind = .cursor
        func isAvailable(config: ProviderConfig) -> Bool { true }
        func collect(config: ProviderConfig) async throws -> CollectorResult {
            await seen.add(RefreshInteraction.current)
            throw CollectorError.missingCredentials(CredentialProblem("Cursor", .noSessionCookieImportable))
        }
    }

    @MainActor
    private func run(_ interaction: RefreshInteraction?) async -> [RefreshInteraction] {
        let seen = Seen()
        let collector = InteractionRecordingCollector(seen: seen)
        let configs = [ProviderConfig(kind: .cursor), ProviderConfig(kind: .cursor)]
        let manager = DataRefreshManager(api: APIClient(
            supabaseURL: "https://stub.cli-pulse.test",
            supabaseAnonKey: "anon"))
        let body: @MainActor () async -> Void = {
            _ = await DataRefreshManager.runCollectorPass(
                providerConfigs: configs,
                collectorResolver: { _ in collector })
        }
        if let interaction {
            await manager.requestRefresh(interaction, using: body).value
        } else {
            await manager.requestRefresh(using: body).value
        }
        return await seen.values
    }

    @MainActor
    func test_manualRefresh_reachesEveryCollectorAsUserInitiated() async {
        let seen = await run(.userInitiated)
        XCTAssertEqual(seen, [.userInitiated, .userInitiated])
    }

    @MainActor
    func test_otherRefreshes_reachCollectorsAsBackground() async {
        let seen = await run(nil)
        XCTAssertEqual(seen, [.background, .background])
    }
}
#endif
