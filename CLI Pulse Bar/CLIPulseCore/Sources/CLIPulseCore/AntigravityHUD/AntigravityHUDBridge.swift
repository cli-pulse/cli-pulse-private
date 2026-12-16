#if os(macOS)
import Foundation

/// 1.66: CLI Pulse's end of Pulse Bridge v1, with the Antigravity HUD that
/// runs on this Mac. It tells the HUD Antigravity's limits each time the
/// Gemini collector read them (`GeminiCollector.mainApp`), and reads the HUD's
/// current session while the Gemini card is on screen. The main app only: the
/// helper login item has no part in it.
///
/// Silent by design. On its own it looks for a HUD only once Antigravity's
/// limits were read, or when it is paired, and after a miss not again for
/// `probeInterval`; what fails then is not shown, logged or retried. Only
/// `connect()`, a click, says what went wrong (`problem`).
@MainActor
public final class AntigravityHUDBridge: ObservableObject {
    public static let shared = AntigravityHUDBridge()

    public enum Link: Equatable, Sendable {
        /// Not looked for yet.
        case unknown
        case notFound
        /// It runs, and CLI Pulse may not talk to it yet.
        case found
        /// It is asking its user, who compares the code.
        case pairing(code: String)
        case paired(running: Bool)
    }

    /// What became of the last click.
    public enum Problem: Equatable, Sendable {
        case notFound
        case denied
        case expired
        case failed
        /// The keychain did not take the change: it lasts until CLI Pulse quits.
        case keychain
    }

    @Published public private(set) var link = Link.unknown
    @Published public private(set) var problem: Problem?
    /// From the click until the HUD's answer, or the end of the wait for it.
    @Published public private(set) var isConnecting = false
    @Published public private(set) var telemetry: AntigravityHUDTelemetry?
    /// Antigravity's limits were read since CLI Pulse started.
    @Published public private(set) var hasSeenAntigravity = false

    static let probeInterval: TimeInterval = 5 * 60
    static let pairingLifetime: TimeInterval = 90
    static let pairingPollInterval: TimeInterval = 2
    public static let telemetryInterval: TimeInterval = 20
    /// The HUD dates limits by when it got them, so old ones are not sent.
    static let quotaLifetime: TimeInterval = 10 * 60

    /// What the bridge needs from outside, so that tests can stand in for it.
    struct Environment: Sendable {
        var client = AntigravityHUDClient()
        var credentials = AntigravityHUDCredentialStore()
        /// "Not now" to reading this Mac ends the bridge too.
        var mayRun: @Sendable () -> Bool = { LocalScanConsentStore.load() != .declined }
        var now: @Sendable () -> Date = { Date() }
        var sleep: @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    }

    private let environment: Environment
    private var client: AntigravityHUDClient { environment.client }

    private var credential: AntigravityHUDCredential?
    private var credentialWasRead = false
    private var port: Int?
    private var lastPort: Int?
    private var lastFound: Date?
    private var lastMiss: Date?
    private var search: Task<Int?, Never>?
    private var code: String?
    /// The click a pairing belongs to; another click, or Cancel, ends it.
    private var attempt: UUID?
    private var quota: (payload: AntigravityHUDQuota, readAt: Date)?
    private var isReadingTelemetry = false

    init(_ environment: Environment = Environment()) {
        self.environment = environment
    }

    // MARK: - What CLI Pulse does on its own

    func quotaWasRead(_ read: GeminiCollector.AntigravityQuota, at readAt: Date) async {
        guard environment.mayRun(), let payload = AntigravityHUDQuota(read, readAt: readAt) else { return }
        if let quota, quota.readAt > readAt { return }
        quota = (payload, readAt)
        if !hasSeenAntigravity { hasSeenAntigravity = true }
        await readCredential()
        guard let port = await findHUD() else { return }
        await pushQuota(port)
    }

    /// For as long as the card is on screen: the caller cancels it.
    public func followTelemetry() async {
        while !Task.isCancelled {
            await readTelemetry()
            do { try await environment.sleep(Self.telemetryInterval) } catch { return }
        }
    }

    func readTelemetry() async {
        guard environment.mayRun(), !isReadingTelemetry else { return }
        isReadingTelemetry = true
        defer { isReadingTelemetry = false }
        await readCredential()
        guard credential != nil || hasSeenAntigravity, let port = await findHUD(),
              let credential, credential.scopes.contains(AntigravityHUDCredential.readScope)
        else { return }
        do {
            let data = try await client.telemetry(token: credential.token, port: port)
            guard environment.mayRun(), self.credential == credential else { return }
            var read = AntigravityHUDTelemetry(data, receivedAt: environment.now())
            // The HUD counts in whole seconds from now, so the same moment
            // comes back up to a second off, and the countdown would jump.
            if let expiry = read?.cacheExpiresAt, let shown = telemetry?.cacheExpiresAt,
               abs(expiry.timeIntervalSince(shown)) < 2 {
                read?.cacheExpiresAt = shown
            }
            telemetry = read
        } catch {
            await failed(error, token: credential.token, port: port)
        }
    }

    private func pushQuota(_ port: Int) async {
        guard environment.mayRun(), let quota, let credential,
              credential.scopes.contains(AntigravityHUDCredential.writeScope),
              environment.now().timeIntervalSince(quota.readAt) < Self.quotaLifetime
        else { return }
        do {
            try await client.push(quota.payload, token: credential.token, port: port)
        } catch {
            await failed(error, token: credential.token, port: port)
        }
    }

    /// A request with the token failed. Not retried: the next reading of the
    /// limits, or the next look at the card, is the next try.
    private func failed(_ error: Error, token: String, port: Int) async {
        if error as? AntigravityHUDClient.Failure == .unauthorized {
            // Unless another pairing has replaced it since.
            guard credential?.token == token else { return }
            credential = nil
            telemetry = nil
            updateLink()
            _ = await environment.credentials.remove(quietly: true)
        } else if self.port == port, !Task.isCancelled {
            lost()
        }
    }

    /// The HUD is gone, or on another port, or something else answers on this
    /// one: the next search says which.
    private func lost() {
        port = nil
        telemetry = nil
        updateLink()
    }

    /// The HUD's port. `asked`: a click, which looks whenever it is made.
    /// While unpaired nothing else is asked of a HUD, so nothing else would
    /// notice that it quit: it is looked for again.
    private func findHUD(asked: Bool = false) async -> Int? {
        if let search { return await search.value }
        if !asked {
            if let port, credential != nil || isRecent(lastFound) { return port }
            if port == nil, isRecent(lastMiss) { return nil }
        }
        let client = client, lastPort = lastPort
        let search = Task { await client.findPort(tryingFirst: lastPort) }
        self.search = search
        let found = await search.value
        self.search = nil
        port = found
        if let found { self.lastPort = found }
        lastFound = found == nil ? nil : environment.now()
        lastMiss = found == nil ? environment.now() : nil
        updateLink()
        return found
    }

    private func isRecent(_ date: Date?) -> Bool {
        guard let date else { return false }
        return (0..<Self.probeInterval).contains(environment.now().timeIntervalSince(date))
    }

    /// Once; again only while the keychain would not say (locked, or a dialog
    /// of ours is up).
    private func readCredential() async {
        guard !credentialWasRead else { return }
        let read = await environment.credentials.read()
        guard !credentialWasRead, let read else { return }
        credentialWasRead = true
        credential = read.credential
        updateLink()
    }

    private func updateLink() {
        let next: Link
        if let code {
            next = .pairing(code: code)
        } else if credential != nil {
            next = .paired(running: port != nil)
        } else if port != nil {
            next = .found
        } else {
            next = lastMiss == nil ? .unknown : .notFound
        }
        if link != next { link = next }
    }

    // MARK: - What the user does

    /// Asks the HUD to let CLI Pulse in, and waits for its user's click there.
    public func connect() {
        guard environment.mayRun(), !isConnecting else { return }
        let attempt = UUID()
        self.attempt = attempt
        isConnecting = true
        problem = nil
        Task {
            let problem = await pair(attempt)
            guard self.attempt == attempt else { return }
            endAttempt(problem)
        }
    }

    public func cancelConnecting() { endAttempt(nil) }

    private func endAttempt(_ problem: Problem?) {
        attempt = nil
        code = nil
        isConnecting = false
        self.problem = problem
        updateLink()
    }

    /// What went wrong, nil when nothing did. Returns early, with nil, once
    /// `attempt` is no longer the current one.
    private func pair(_ attempt: UUID) async -> Problem? {
        guard let port = await findHUD(asked: true) else { return .notFound }
        guard self.attempt == attempt else { return nil }
        let nonce = UUID().uuidString
        guard let request = try? await client.requestPairing(nonce: nonce, port: port) else { return .failed }
        guard self.attempt == attempt else { return nil }
        code = request.code
        updateLink()

        let latest = environment.now().addingTimeInterval(Self.pairingLifetime)
        let deadline = min(request.expiresAt ?? latest, latest)
        while environment.now() < deadline {
            guard (try? await environment.sleep(Self.pairingPollInterval)) != nil, self.attempt == attempt
            else { return nil }
            let answer: AntigravityHUDPairAnswer
            do {
                answer = try await client.pairingAnswer(request.requestID, nonce: nonce, port: port)
            } catch AntigravityHUDClient.Failure.unreachable {
                continue
            } catch {
                return .failed
            }
            guard self.attempt == attempt else { return nil }
            switch answer {
            case .pending: continue
            case .denied: return .denied
            case .expired: return .expired
            case .approved(let credential): return await accept(credential, port: port)
            }
        }
        return .expired
    }

    private func accept(_ credential: AntigravityHUDCredential, port: Int) async -> Problem? {
        self.credential = credential
        credentialWasRead = true
        code = nil
        updateLink()
        let saved = await environment.credentials.save(credential)
        guard self.credential == credential else {
            // Disconnected while it was being saved.
            _ = await environment.credentials.remove(quietly: true)
            return nil
        }
        await pushQuota(port)
        await readTelemetry()
        return saved ? nil : .keychain
    }

    /// Forgets the token. The HUD keeps its half, which opens nothing without
    /// it.
    public func disconnect() async {
        credential = nil
        credentialWasRead = true
        telemetry = nil
        endAttempt(nil)
        if await !environment.credentials.remove(quietly: false) { problem = .keychain }
    }

    /// "Not now" to reading this Mac: what was read goes, and nothing is asked
    /// or told until that changes (`Environment.mayRun`). The pairing stays.
    public func stop() {
        endAttempt(nil)
        quota = nil
        hasSeenAntigravity = false
        lost()
    }
}

/// Where the HUD's token is kept: one item in CLI Pulse's own keychain
/// service. Never on the main thread, and unless the user clicked, never with
/// a dialog.
struct AntigravityHUDCredentialStore: Sendable {
    static let key = "cli_pulse_antigravity_hud_credential"

    struct Read: Sendable { let credential: AntigravityHUDCredential? }

    /// nil when the keychain would not say.
    func read() async -> Read? {
        await Task.detached {
            switch KeychainHelper.read(key: Self.key, quiet: true) {
            case .value(let stored):
                return Read(credential: try? JSONDecoder().decode(
                    AntigravityHUDCredential.self, from: Data(stored.utf8)))
            case .absent: return Read(credential: nil)
            case .locked, .deferred, .failed: return nil
            }
        }.value
    }

    func save(_ credential: AntigravityHUDCredential) async -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        return await Task.detached {
            KeychainHelper.save(key: Self.key, value: String(decoding: data, as: UTF8.self), quiet: true)
        }.value
    }

    func remove(quietly: Bool) async -> Bool {
        await Task.detached { KeychainHelper.delete(key: Self.key, quiet: quietly) }.value
    }
}
#endif
