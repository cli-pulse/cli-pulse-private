#if os(macOS)
import Combine
import Foundation

/// 1.66: CLI Pulse's end of Pulse Bridge v1, with the Antigravity HUD that
/// runs on this Mac. It reads the HUD's current session while the Gemini card
/// is on screen, and tells the HUD Antigravity's limits each time the user has
/// them read (`AntigravityUsageReader`): since 1.67 only the Developer ID app
/// can, so the App Store app sends none. The main app only: the helper login
/// item has no part in it.
///
/// Silent by design. On its own it looks for a HUD only where Antigravity is
/// used, or when it is paired, and after a miss not again for `probeInterval`;
/// what fails then is not shown, logged or retried. Only `connect()`, a click,
/// says what went wrong (`problem`).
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
    public enum Problem: Error, Equatable, Sendable {
        case notFound
        case denied
        case expired
        case failed
        /// The keychain did not take the change: it lasts until CLI Pulse quits.
        case keychain
    }

    @Published public private(set) var link = Link.unknown
    @Published public private(set) var problem: Problem?
    /// From the click until the HUD's user answered, or the wait for it ended.
    @Published public private(set) var isConnecting = false
    @Published public private(set) var telemetry: AntigravityHUDTelemetry?
    /// Antigravity is used on this Mac, as the card's look at it found, or its
    /// limits were read since CLI Pulse started.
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
        var antigravityIsUsed: @Sendable () -> Bool = { GeminiCollector.antigravityIsUsed() }
        var now: @Sendable () -> Date = { Date() }
        var sleep: @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    }

    private let environment: Environment
    private var client: AntigravityHUDClient { environment.client }
    /// Asked before every request, so one that was on its way when the answer
    /// changed is the last. No, until `start`.
    private var mayRun: @MainActor () -> Bool
    private var watching: AnyCancellable?

    private var credential: AntigravityHUDCredential?
    private var credentialWasRead = false
    private var port: Int?
    private var lastPort: Int?
    private var lastFound: Date?
    private var lastMiss: Date?
    private var hasLooked = false
    private var search: Task<Int?, Never>?
    private var code: String?
    /// The click a pairing belongs to; another click, or Cancel, ends it.
    private var attempt: UUID?
    private var quota: (payload: AntigravityHUDQuota, readAt: Date)?
    private var isReadingTelemetry = false

    init(_ environment: Environment = Environment(), mayRun: @escaping @MainActor () -> Bool = { false }) {
        self.environment = environment
        self.mayRun = mayRun
    }

    /// `allowed` from now on says whether the bridge may do anything. What it
    /// says is looked at after each of `changes`, which are sent before the
    /// change (`objectWillChange`): a no ends what is under way.
    func start(changes: AnyPublisher<Void, Never>, allowed: @escaping @MainActor () -> Bool) {
        guard watching == nil else { return }
        mayRun = allowed
        var wasAllowed = allowed()
        watching = changes.receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated {
                let isAllowed = allowed()
                if wasAllowed, !isAllowed { self?.stop() }
                wasAllowed = isAllowed
            }
        }
    }

    // MARK: - What CLI Pulse does on its own

    func quotaWasRead(_ read: GeminiCollector.AntigravityQuota, at readAt: Date) async {
        guard mayRun(), let payload = AntigravityHUDQuota(read, readAt: readAt) else { return }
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
        guard mayRun(), !isReadingTelemetry else { return }
        isReadingTelemetry = true
        defer { isReadingTelemetry = false }
        if !hasSeenAntigravity, environment.antigravityIsUsed() { hasSeenAntigravity = true }
        await readCredential()
        guard credential != nil || hasSeenAntigravity, let port = await findHUD(), mayRun(),
              let credential, credential.scopes.contains(AntigravityHUDCredential.readScope)
        else { return }
        do {
            let data = try await client.telemetry(token: credential.token, port: port)
            guard mayRun(), self.credential == credential else { return }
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
        guard mayRun(), let quota, let credential,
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
        // Unless that pairing has gone, or another replaced it, since.
        guard credential?.token == token else { return }
        if error as? AntigravityHUDClient.Failure == .unauthorized {
            credential = nil
            telemetry = nil
            problem = nil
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
        guard mayRun() else { return nil }
        if let search { return await search.value }
        if !asked {
            if let port, credential != nil || isRecent(lastFound) { return port }
            if port == nil, isRecent(lastMiss) { return nil }
        }
        let client = client, lastPort = lastPort
        let search = Task { () -> Int? in
            let found = await client.findPort(tryingFirst: lastPort)
            // `stop()` has let go of this search.
            guard !Task.isCancelled else { return nil }
            self.search = nil
            guard mayRun() else { return nil }
            port = found
            if let found { self.lastPort = found }
            lastFound = found == nil ? nil : environment.now()
            lastMiss = found == nil ? environment.now() : nil
            hasLooked = true
            // What the last click came to was about the HUD as it was then.
            if !asked, credential == nil { problem = nil }
            updateLink()
            return found
        }
        self.search = search
        return await search.value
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
            next = hasLooked ? .notFound : .unknown
        }
        if link != next { link = next }
    }

    // MARK: - What the user does

    /// Asks the HUD to let CLI Pulse in, and waits for its user's click there.
    public func connect() { Task { await pair() } }

    /// Returns once it is all over: allowed, the limits sent and the session
    /// read, or not.
    func pair() async {
        guard mayRun(), !isConnecting else { return }
        let attempt = UUID()
        self.attempt = attempt
        isConnecting = true
        problem = nil
        do {
            let (credential, port) = try await askToBeAllowed(attempt)
            guard self.attempt == attempt else { return }
            await accept(credential, port: port)
        } catch {
            guard self.attempt == attempt else { return }
            endAttempt(error as? Problem ?? .failed)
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

    /// Throws the `Problem`, or anything at all once `attempt` is no longer
    /// the current one: nobody looks at it then.
    private func askToBeAllowed(_ attempt: UUID) async throws -> (AntigravityHUDCredential, Int) {
        func stillWanted() throws {
            if self.attempt != attempt || !mayRun() { throw CancellationError() }
        }
        guard let port = await findHUD(asked: true) else { throw Problem.notFound }
        try stillWanted()
        let nonce = UUID().uuidString
        let request = try await client.requestPairing(nonce: nonce, port: port)
        try stillWanted()
        code = request.code
        updateLink()

        let latest = environment.now().addingTimeInterval(Self.pairingLifetime)
        let deadline = min(request.expiresAt ?? latest, latest)
        while environment.now() < deadline {
            try await environment.sleep(Self.pairingPollInterval)
            try stillWanted()
            let answer: AntigravityHUDPairAnswer
            do {
                answer = try await client.pairingAnswer(request.requestID, nonce: nonce, port: port)
            } catch AntigravityHUDClient.Failure.unreachable {
                continue
            }
            try stillWanted()
            switch answer {
            case .pending: continue
            case .denied: throw Problem.denied
            case .expired: throw Problem.expired
            case .approved(let credential): return (credential, port)
            }
        }
        throw Problem.expired
    }

    private func accept(_ credential: AntigravityHUDCredential, port: Int) async {
        self.credential = credential
        credentialWasRead = true
        endAttempt(nil)
        let saved = await environment.credentials.save(credential)
        // Disconnected while it was being saved: that removal comes after it.
        guard self.credential == credential else { return }
        if !saved { problem = .keychain }
        await pushQuota(port)
        await readTelemetry()
    }

    /// Forgets the token. The HUD keeps its half, which opens nothing without
    /// it.
    public func disconnect() async {
        credential = nil
        credentialWasRead = true
        telemetry = nil
        endAttempt(nil)
        let removed = await environment.credentials.remove(quietly: false)
        // Said only while it is still about the last click.
        if !removed, credential == nil, !isConnecting { problem = .keychain }
    }

    /// CLI Pulse may not read this Mac any more: "Not now", Demo, signed out.
    /// What was read goes, and nothing is asked or told until that changes
    /// (`mayRun`). The pairing stays.
    func stop() {
        search?.cancel()
        search = nil
        quota = nil
        hasSeenAntigravity = false
        port = nil
        lastMiss = nil
        hasLooked = false
        telemetry = nil
        endAttempt(nil)
    }
}

/// Where the HUD's token is kept: one item in CLI Pulse's own keychain
/// service. Unless the user clicked, never with a dialog.
///
/// One change after another, in the order the bridge made them: a removal that
/// waits for a dialog must not take the token of a pairing made meanwhile. On
/// a queue of its own, for that wait would hold a thread of Swift's pool.
@MainActor
struct AntigravityHUDCredentialStore {
    nonisolated static let key = "cli_pulse_antigravity_hud_credential"
    static let queue = DispatchQueue(label: "cli-pulse.antigravity-hud.keychain", qos: .userInitiated)

    struct Read: Sendable { let credential: AntigravityHUDCredential? }

    nonisolated init() {}

    /// nil when the keychain would not say.
    func read() async -> Read? {
        await inOrder {
            switch KeychainHelper.read(key: Self.key, quiet: true) {
            case .value(let stored):
                return Read(credential: try? JSONDecoder().decode(
                    AntigravityHUDCredential.self, from: Data(stored.utf8)))
            case .absent: return Read(credential: nil)
            case .locked, .deferred, .failed: return nil
            }
        }
    }

    func save(_ credential: AntigravityHUDCredential) async -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        return await inOrder {
            KeychainHelper.save(key: Self.key, value: String(decoding: data, as: UTF8.self), quiet: true)
        }
    }

    func remove(quietly: Bool) async -> Bool {
        await inOrder { KeychainHelper.delete(key: Self.key, quiet: quietly) }
    }

    /// On the main actor up to the queue, so in the order of the calls.
    private func inOrder<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: work()) }
        }
    }
}
#endif
