import Foundation
import Darwin

/// Glue layer between `PtyTransport` (subprocess + PTY) and the
/// in-memory state (`ApprovalRegistry` + `EventBroker`). Owns the
/// drain loop that reads PTY output and publishes `output_delta`
/// events. Every public method is thread-safe.
///
/// Swift port of the relevant chunk of
/// `helper/remote_agent.py:RemoteAgentManager`. Iter 3 covers the
/// session lifecycle that the macOS app's Sessions tab depends on:
/// start / list / stop / send_input. Iter 4+ will fold in
/// hook ingress / approval-driven events.
public final class ManagedSessionManager: @unchecked Sendable {

    public struct Config: Sendable {
        /// How often the drain loop polls the PTY for output.
        /// 50 ms is fast enough that interactive Claude output
        /// feels instant in the macOS app's preview, slow enough
        /// that an idle session doesn't burn cycles.
        public var drainIntervalMs: UInt32 = 50
        /// Per-read max from the PTY master fd. 4 KB matches the
        /// Python implementation; sized to fit a typical Supabase
        /// event row's redacted body.
        public var drainChunkBytes: Int = 4096
        /// Remote-control M1a: how long after spawn a `--remote-control`
        /// session may take to print its banner (URL or refusal) before
        /// the outcome is recorded as `unavailable(timeout)`. Claude
        /// registers the session with Anthropic first, so this is
        /// generous; the phone hides the entry either way.
        public var remoteControlBannerDeadlineSeconds: TimeInterval = 90

        public init() {}
    }

    /// Remote-control M1a: the delegation outcome carried on a session
    /// row. `status` ∈ `requested` (still scanning) / `ready` (`url` set) /
    /// `unavailable` (`reason` set, see `RemoteControlBannerScanner.Reason`).
    /// Absent on sessions that never asked.
    public struct RemoteControlSummary: Sendable, Equatable {
        public let status: String
        public let url: String?
        public let reason: String?

        public var wireDict: [String: Any] {
            var d: [String: Any] = ["status": status]
            if let url { d["url"] = url }
            if let reason { d["reason"] = reason }
            return d
        }
    }

    public struct Summary: Sendable, Equatable {
        public let sessionId: String
        public let provider: String
        public let clientLabel: String?
        public let pid: pid_t
        public let spawnedAtMono: TimeInterval
        public var status: String   // "running" / "stopped" / "errored"
        public var remoteControl: RemoteControlSummary? = nil
        /// M4.4a/M4.4d, surfaced for remote-control M1: an ATTACHED
        /// (hand-launched, tmux-parked) session and whether it is still
        /// local-only. A phone must not be handed a session the helper
        /// does not own unless the user opted it in.
        public var attached: Bool = false
        public var localOnly: Bool = false
    }

    private let config: Config
    private let transport: PtyTransport
    /// M4.4a: the transport that owns a record's handle — the per-session
    /// override (an attached tmux `TmuxTransport`) if set, else the shared
    /// `PtyTransport` (spawned sessions). Every handle-scoped I/O call routes
    /// through this so attached + spawned sessions share the same drain / input
    /// / reap loops. Mirrors Python `_sess_transport`.
    private func sessTransport(_ rec: ManagedSessionRecord) -> any SessionTransport {
        rec.transportOverride ?? transport
    }
    private let registry: ApprovalRegistry?
    private let broker: EventBroker?
    /// v1.24 Phase 2c slice 2: optional terminal Broadcast publisher.
    /// When non-nil, each stdout chunk is also handed off to the
    /// publisher (which redacts + ships to the configured sink).
    /// Default `nil` = no Broadcast traffic, matching v1.24.0's
    /// "ship the seam, light it up later" plan §2d feature-flag
    /// posture. Real sinks (e.g. Supabase Realtime POST) are passed
    /// in by the daemon wire-up.
    private let broadcastPublisher: TerminalBroadcastPublisher?
    /// `remote_private_terminal_broadcast_enabled`. FALSE means this manager
    /// behaves exactly as it did before the `pterm:` producer existed — no
    /// redaction work, no queue entry, no drop accounting for private
    /// sessions. The first cut gated only the SINK, which left the drain loop
    /// enqueueing and discarding every attached session's output on every
    /// install: "ships dark" has to mean the code path is not taken, not that
    /// its last hop is nil.
    private let privateBroadcastEnabled: Bool
    /// Phase 4D iter10 (Codex P1③.A): hook is no longer installed
    /// globally in `~/.claude/settings.json`. Instead the helper
    /// injects an ephemeral settings JSON at spawn time via
    /// `claude --settings <json>`, so:
    ///
    ///   - Managed sessions get the hook → structured approvals.
    ///   - Terminal-launched Claude (NOT spawned by the helper)
    ///     never sees the hook → behaves exactly as if CLI Pulse
    ///     weren't installed. No global "approve all" / "deny all"
    ///     hijack.
    ///
    /// This callable resolves the helper's own absolute path so
    /// the injected hook's `command` points at the right binary.
    /// Daemon main wires `os.path.abspath(sys.argv[0])`-equivalent
    /// here. Returning nil disables hook injection (managed
    /// sessions still spawn but no structured approvals — used by
    /// unit tests that don't need approvals wired).
    private let getHelperArgv0: @Sendable () -> String?
    /// v1.15 multi-CLI: the registry resolves provider → spawner.
    /// Default standard registry wires Claude with the inline-settings
    /// hook injection so structured approvals continue to fire for
    /// managed Claude sessions — same byte-for-byte behaviour as
    /// pre-v1.15 Phase 4D.
    private let providerRegistry: ProviderSpawnerRegistry
    /// Resolves the Claude subscription OAuth access token injected into managed
    /// `claude` sessions so they run on the user's plan (e.g. Max) instead of
    /// "Claude API" pay-per-token. Returns nil → no injection (claude's own
    /// ambient auth, unchanged behaviour). Overridable so tests don't read the
    /// real credentials file / hit the network.
    private let claudeTokenResolver: @Sendable () -> String?
    private let lock = NSLock()
    private var sessions: [String: ManagedSessionRecord] = [:]
    private var stopFlag = AtomicBool()
    /// M4.4d: monotonic source for `ManagedSessionRecord.attachEpoch`. Governed
    /// by `lock`.
    private var attachEpochCounter = 0

    private final class ManagedSessionRecord: @unchecked Sendable {
        let sessionId: String
        let provider: String
        let clientLabel: String?
        let handle: SessionHandle
        /// M4.4a: per-session transport override. `nil` ⇒ the manager's shared
        /// `PtyTransport` (spawned sessions). An ATTACHED tmux-wrapped session
        /// carries its own `TmuxTransport` here so every handle-scoped I/O call
        /// routes to the right transport (`_sessTransport`). Mirrors Python
        /// `_ManagedSession.transport`.
        let transportOverride: (any SessionTransport)?
        /// M4.4a: true for an ATTACHED wrapped (external) session — one the
        /// USER launched in their own terminal and the shell integration parked
        /// inside a CLI-Pulse tmux. The helper doesn't own its lifecycle.
        /// Distinct from `realtimePrivate` (which only governs the PUBLIC
        /// Realtime sink).
        let attached: Bool
        /// M4.4d: the user EXPLICITLY opted this attached session into the
        /// cloud plane (`set_wrapped_session_cloud_shared`). Default false —
        /// an attached session is LOCAL-ONLY until the user says otherwise, so
        /// output from a session CLI Pulse didn't start never leaves the
        /// machine by default. Meaningless for a spawned session (already
        /// cloud-wired); only `attached` records ever flip it.
        ///
        /// Governed by `ManagedSessionManager.lock` — read it via
        /// `isLocalOnly`/`attachedPolicyRefuses` (both lock-held), never bare.
        var cloudShared: Bool = false
        /// M4.4d: identifies THIS attach. Session ids are deterministic per tmux
        /// name (see `WrappedSessionID`), so a detach + re-attach reuses the
        /// SAME id — the epoch is what distinguishes the two, letting a
        /// suspended share refuse to apply the user's consent to a DIFFERENT
        /// session that happens to share the id (review: codex).
        let attachEpoch: Int
        let spawnedAtMono: TimeInterval
        /// R0 (S2): the session's `realtime_private` from the cloud start
        /// payload — `false` = positively public, `true` = private, `nil` =
        /// UNKNOWN (a local/UDS session, or a pre-v0.61 payload without the
        /// flag). Governs the fail-closed public-broadcast gate below.
        let realtimePrivate: Bool?
        // Mutable fields below are governed by `ManagedSessionManager.lock`.
        // `status` is read/written only under that lock. `drainThread` is
        // assigned once before the record is published into `sessions` and
        // never mutated afterward (see startSession), so post-publication
        // it is effectively immutable.
        var status: String = "running"
        var drainThread: Thread?
        /// Remote-control M1a. Governed by `ManagedSessionManager.lock`.
        /// nil for sessions that did not ask for `--remote-control`.
        var remoteControl: RemoteControlState?
        /// v1.24 Phase 2c slice 1: fixed-capacity tail buffer for
        /// `get_tail_snapshot` (Gemini HIGH from in-app-terminal plan).
        /// When an iOS WKWebView returns from background, the client
        /// fetches the last N bytes of this buffer instead of replaying
        /// the full event stream. 64 KB ≈ several screens of terminal
        /// output; bytes are stored verbatim and redacted at read time.
        let tailBuffer = TerminalRingBuffer(capacity: 65536)

        /// R0 fail-closed: mirror to the PUBLIC `term:` sink ONLY when the
        /// session is POSITIVELY known public. Private OR unknown => mute, so a
        /// private session's output can never leak on the public channel and
        /// "public" is never *inferred* from a missing flag (Codex fail-closed
        /// invariant).
        var allowsPublicBroadcast: Bool {
            ManagedSessionManager.allowsPublicBroadcast(realtimePrivate: realtimePrivate)
        }

        // DELIBERATELY NOT a `broadcastVisibility` property on the record.
        // The answer depends on `cloudShared`, which is mutable and must be
        // read under the manager's `lock`, and on a config gate the record
        // knows nothing about. A convenience accessor here would read
        // `cloudShared` unlocked and would silently drop the feature gate —
        // exactly the two mistakes the first cut of this made.
        // Use `ManagedSessionManager.broadcastVisibility(realtimePrivate:localOnly:privateEnabled:)`.

        init(
            sessionId: String,
            provider: String,
            clientLabel: String?,
            handle: SessionHandle,
            transportOverride: (any SessionTransport)? = nil,
            attached: Bool = false,
            attachEpoch: Int = 0,
            spawnedAtMono: TimeInterval,
            realtimePrivate: Bool?
        ) {
            self.sessionId = sessionId
            self.provider = provider
            self.clientLabel = clientLabel
            self.handle = handle
            self.transportOverride = transportOverride
            self.attached = attached
            self.attachEpoch = attachEpoch
            self.spawnedAtMono = spawnedAtMono
            self.realtimePrivate = realtimePrivate
        }
    }

    /// Remote-control M1a: per-session delegation state machine. Only
    /// `requested` is mutable in effect — the drain loop moves it to one of
    /// the two terminal states exactly once and publishes that transition.
    enum RemoteControlState {
        case requested(scanner: RemoteControlBannerScanner, deadlineMono: TimeInterval)
        case ready(url: String)
        case unavailable(reason: String)

        var summary: RemoteControlSummary {
            switch self {
            case .requested: return RemoteControlSummary(status: "requested", url: nil, reason: nil)
            case .ready(let url): return RemoteControlSummary(status: "ready", url: url, reason: nil)
            case .unavailable(let reason): return RemoteControlSummary(status: "unavailable", url: nil, reason: reason)
            }
        }
    }

    /// R0 (S2) fail-closed public-broadcast gate (pure, unit-testable). Returns
    /// true ONLY for a session POSITIVELY known public (`realtime_private ==
    /// false`). A `nil` (unknown — local session / pre-v0.61 payload) or `true`
    /// (private) => false, so a private session's redacted output is NEVER
    /// POSTed to the public `term:<sid>` topic.
    ///
    /// This governs the PUBLIC topic ONLY, and the distinction now matters:
    /// since the `pterm:` producer landed, `false` here no longer means "no
    /// realtime mirror at all", it means "not on the public channel". A
    /// positively-private session (`realtimePrivate == true`) gets the private
    /// mirror instead; see `broadcastVisibility`.
    ///
    /// `nil` — UNKNOWN privacy — stays muted on BOTH topics. That is the
    /// fail-closed half: a record whose privacy we cannot name must not be
    /// guessed onto either channel.
    static func allowsPublicBroadcast(realtimePrivate: Bool?) -> Bool {
        realtimePrivate == false
    }

    /// Which topic family a record's output may go to, or `nil` for "neither".
    ///
    /// The three-way return is the point. A `Bool` here would have to collapse
    /// UNKNOWN into one of the two live answers, and both collapses are wrong:
    /// treating `nil` as public leaks an external session onto a UUID-secrecy
    /// channel, and treating it as private publishes to a topic whose RLS
    /// policy may not admit anyone. Muting is the only safe reading of "we do
    /// not know".
    /// - Parameters:
    ///   - realtimePrivate: the record's privacy flag.
    ///   - localOnly: `isLocalOnly(record)` — an ATTACHED session the user has
    ///     not opted into the cloud (M4.4d). MUST be read under `lock`.
    ///   - privateEnabled: the `remote_private_terminal_broadcast_enabled` gate.
    ///
    /// ⚠️ THE `localOnly` PARAMETER IS THE WHOLE POINT OF THIS SIGNATURE, and
    /// leaving it out was a real privacy defect in the first cut of the
    /// `pterm:` producer. Read this before "simplifying" it away:
    ///
    /// `attachWrappedSession` stamps `realtimePrivate: true` on EVERY attached
    /// external session, at attach time, before any consent exists — because
    /// privacy there means "never advertise on the public `term:` topic"
    /// (v0.69). Consent is a DIFFERENT field: `cloudShared`, flipped by
    /// `set_wrapped_session_cloud_shared`.
    ///
    /// While no `pterm:` producer existed, `allowsPublicBroadcast` collapsed
    /// `true` and `nil` into the same silence, so the local-only invariant held
    /// BY ACCIDENT — nothing on the broadcast path ever consulted consent
    /// because nothing on that path could publish a private session at all.
    /// Giving `true` a real destination turned that accident into a leak: an
    /// attached session the user never shared, or explicitly UN-shared, would
    /// stream off the machine. `unshareAttachedSession`'s own contract —
    /// "from that instant... nothing further uploads" — would have become false.
    ///
    /// So consent is now consulted explicitly, on the same latch the broker
    /// frame below already uses, rather than inherited from a coincidence.
    static func broadcastVisibility(
        realtimePrivate: Bool?,
        localOnly: Bool,
        privateEnabled: Bool
    ) -> TerminalBroadcastVisibility? {
        switch realtimePrivate {
        case .some(false):
            // Unchanged from before the private producer existed. A spawned
            // session is never `attached`, so `localOnly` is false here in
            // practice; the check costs nothing and removes the need to reason
            // about that being permanently true.
            return localOnly ? nil : .publicTopic
        case .some(true):
            // Two independent reasons to stay silent, both required.
            guard privateEnabled else { return nil }
            guard !localOnly else { return nil }
            return .privateTopic
        case .none:
            return nil
        }
    }

    /// Resolve a LIVE session's visibility using THIS manager's gate and the
    /// record's current consent. Takes `lock` itself.
    ///
    /// Exists so the instance wiring is reachable from a test. The static above
    /// is pure and fully covered by a truth table, but covering it proves
    /// nothing about whether `privateBroadcastEnabled` is actually consulted at
    /// the call sites — and a test aimed at `publishTailSnapshot` could not
    /// tell the gate states apart either, because both return false on the
    /// empty-buffer check further down. Measured: mutating
    /// `privateEnabled: privateBroadcastEnabled` to a hardcoded `true` left the
    /// entire 794-test suite green. This method is what makes that mutation
    /// detectable, which is the only reason it exists.
    func resolvedBroadcastVisibility(sessionId: String) -> TerminalBroadcastVisibility? {
        lock.lock(); defer { lock.unlock() }
        guard let rec = sessions[sessionId] else { return nil }
        return ManagedSessionManager.broadcastVisibility(
            realtimePrivate: rec.realtimePrivate,
            localOnly: isLocalOnly(rec),
            privateEnabled: privateBroadcastEnabled)
    }

    /// M4.4d: how an op treats an ATTACHED wrapped (external) session.
    ///
    /// Replaces #362's `refuseAttached: Bool`, which could only express
    /// "attached ⇒ refuse". Once the user can OPT an external session into the
    /// cloud plane, three distinct policies exist and conflating them is a
    /// privacy or a correctness bug depending on which way you collapse them.
    ///
    /// Whichever policy applies, it is evaluated ATOMICALLY under `lock` — that
    /// is what closes the TOCTOU codex flagged in #362 (a cloud command checks
    /// "not attached", a local attach then registers the same id, and the op
    /// drives the user's real session anyway).
    public enum AttachedPolicy: Sendable {
        /// The LOCAL app path: the user is sitting at the Mac driving their own
        /// session through the app's terminal surface. Attached sessions are
        /// exactly what that surface is for, so never refuse.
        case allow
        /// The CLOUD path: act only on an attached session the user EXPLICITLY
        /// opted in (`cloudShared`). An un-opted attached session is local-only
        /// and the cloud has no legitimate way to reach it.
        case requireCloudShared
        /// The CLOUD `stop` path: refuse an attached session ALWAYS — even a
        /// shared one.
        ///
        /// NOT because it protects the session from the phone — it doesn't, and
        /// claiming so would be theatre (review: codex). Sharing deliberately
        /// grants INPUT, and input includes `interrupt` (tmux `send-keys C-c`)
        /// and a raw `0x03`; a phone that can type into a session can end it.
        /// That is what "read and type from your phone" means and what the user
        /// opted into.
        ///
        /// The reason is that `stop` on a non-owning attach is a LIE. Attach is
        /// NON-OWNING, so `TmuxTransport.terminate` no-ops the kill: we would
        /// drop our record and detach, report `stopped` to the phone, and the
        /// user's real `claude` would keep running with nothing watching it.
        /// The phone would show a stopped session that isn't. Detaching is a
        /// Mac-side decision (revoke sharing, close the window); an op whose
        /// only honest outcome is a false status has no business succeeding.
        case refuseAttached
    }

    /// True when `policy` forbids acting on `rec`. Caller MUST hold `lock`.
    /// A nil/non-attached record is never refused — the policy only ever
    /// narrows access to ATTACHED sessions.
    private func attachedPolicyRefuses(_ policy: AttachedPolicy, _ rec: ManagedSessionRecord?) -> Bool {
        guard let rec, rec.attached else { return false }
        switch policy {
        case .allow: return false
        case .requireCloudShared: return !rec.cloudShared
        case .refuseAttached: return true
        }
    }

    /// True when this record's frames must never leave the machine: an attached
    /// session the user hasn't opted into the cloud. Caller MUST hold `lock`.
    private func isLocalOnly(_ rec: ManagedSessionRecord) -> Bool {
        rec.attached && !rec.cloudShared
    }

    public init(
        transport: PtyTransport = PtyTransport(),
        registry: ApprovalRegistry? = nil,
        broker: EventBroker? = nil,
        config: Config = Config(),
        getHelperArgv0: @escaping @Sendable () -> String? = { nil },
        providerRegistry: ProviderSpawnerRegistry? = nil,
        broadcastPublisher: TerminalBroadcastPublisher? = nil,
        privateBroadcastEnabled: Bool = false,
        claudeTokenResolver: @escaping @Sendable () -> String? = { ClaudeOAuthInjector.resolveAccessToken() }
    ) {
        self.config = config
        self.transport = transport
        self.registry = registry
        self.broker = broker
        self.broadcastPublisher = broadcastPublisher
        self.privateBroadcastEnabled = privateBroadcastEnabled
        self.getHelperArgv0 = getHelperArgv0
        self.claudeTokenResolver = claudeTokenResolver
        // v1.15: default registry wires Claude with inline-settings
        // injection (same hook semantics as Phase 4D iter10) +
        // Codex/Gemini spawners. Tests can pass a custom registry
        // (e.g. all spawners stubbed) via the explicit param.
        self.providerRegistry = providerRegistry ?? ProviderSpawnerRegistry.standard(
            buildClaudeInlineSettings: { helperPath in
                Self.buildInlineSettingsForManagedSession(helperPath: helperPath)
            }
        )
    }

    /// Public access for `LocalSessionServer.handleHello` so the UDS
    /// `provider_availability` field reflects the same registry the
    /// manager actually consults at spawn time.
    public func availableProviders() -> [String] {
        providerRegistry.availableProviderNames()
    }

    /// Per-provider plan-auth status ("on_plan"/"off_plan") for the hello reply's
    /// `provider_plan_status`, so the picker can warn before silently launching an
    /// off-plan (billed) managed session. Keyed off the same getpwuid home used at spawn.
    public func providerPlanStatus() -> [String: String] {
        providerRegistry.planAuthStatuses(resolvedHome: HelperEnvironment.resolvedUserHome())
    }

    /// Derive the spawn env from a provider's `envPatch`: overlay `set` onto `env` and
    /// return the keys to `remove` (which PtyTransport deletes AFTER merging the parent
    /// env). Extracted as a pure static so the manager's patch-derivation glue — not just
    /// the spawner's patch in isolation — is unit-tested (e.g. that a Codex spawn forwards
    /// the OPENAI_API_KEY removal to the transport). See ManagedEnvSeamTests.
    static func applyProviderEnvPatch(
        _ spawner: ProviderSpawner,
        env: [String: String],
        extraEnv: [String: String],
        resolvedHome: String?
    ) -> (env: [String: String], remove: Set<String>) {
        var env = env
        let patch = spawner.envPatch(extraEnv: extraEnv, resolvedHome: resolvedHome)
        for (k, v) in patch.set { env[k] = v }
        return (env, patch.remove)
    }

    /// Build the inline JSON Claude Code's `--settings` flag
    /// accepts, populated with our hook entry pointing at
    /// `helperPath`. Returns nil only if JSON serialisation fails
    /// (which shouldn't happen for the statically-shaped dict
    /// below). Public so unit tests can pin the exact wire shape.
    ///
    /// M1 (review: codex): registers our hook under BOTH events —
    /// PreToolUse (fires for EVERY tool call) as well as
    /// PermissionRequest (which a broad allowlist suppresses).
    /// Without PreToolUse, a managed session whose allowlist
    /// pre-approves a tool would run it WITHOUT CLI Pulse approval.
    /// Same both-events shape the global `ClaudeSettingsInstaller`
    /// install writes.
    public static func buildInlineSettingsForManagedSession(helperPath: String) -> String? {
        let hookCommand = ClaudeSettingsInstaller.recommendedHookCommand(
            helperPath: helperPath
        )
        let entry = ClaudeSettingsInstaller.canonicalHookEntry(command: hookCommand)
        let inlineSettings: [String: Any] = [
            "hooks": [
                "PermissionRequest": [entry],
                "PreToolUse": [entry],
            ],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: inlineSettings,
            options: []
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stop every running session + their drain loops. Called by
    /// the daemon's shutdown path.
    public func shutdown() {
        stopFlag.set(true)
        let snapshot: [ManagedSessionRecord]
        lock.lock()
        snapshot = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        for rec in snapshot {
            let t = sessTransport(rec)
            t.terminate(rec.handle)
            t.close(rec.handle)
            registry?.unregisterSession(rec.sessionId)
        }
    }

    // MARK: - lifecycle

    public enum ManagerError: Error, Equatable {
        case unsupportedProvider(String)
        case spawnFailed(String)
        case sessionNotFound(String)
        case writeFailed(String)
    }

    /// Spawn a managed Claude session. `provider` decides the argv
    /// (currently Claude only — Codex / shell follow in iter 7).
    /// Publishes `session_started` to the broker on success and
    /// kicks off the drain loop.
    ///
    /// `forcedSessionId` (Phase 4E Slice 3): when non-nil, use the
    /// caller-supplied UUID instead of a freshly-generated one.
    /// Required for the Supabase-driven `start` command — the
    /// macOS app already created the `remote_sessions` row with
    /// that id and the helper's spawn must bind to the same row
    /// so subsequent `prompt`/`stop`/`interrupt` commands resolve.
    @discardableResult
    public func startSession(
        provider: String,
        clientLabel: String?,
        cwd: String? = nil,
        extraEnv: [String: String] = [:],
        forcedSessionId: String? = nil,
        realtimePrivate: Bool? = nil,
        claudeRemoteControl: Bool = false
    ) throws -> Summary {
        // Remote-control M1a: opt-in, per session, Claude only. The flag
        // rides in `extraEnv` (the established per-spawn channel) so the
        // spawner appends `--remote-control`; the record remembers the
        // request so the drain loop knows to scan for the banner.
        var extraEnv = extraEnv
        let remoteControlRequested = claudeRemoteControl && provider.lowercased() == "claude"
        if remoteControlRequested {
            extraEnv[ClaudeSpawner.remoteControlEnvKey] = "1"
        }
        // v1.15 multi-CLI dispatch: resolve provider → spawner via
        // the registry. Pre-v1.15 this was a hardcoded
        // `switch provider { case "claude": ... default: throw }`
        // which immediately rejected codex/gemini even though the
        // SQL allowlist + iOS picker were already plumbing those
        // through. Registry lookup keeps Claude's inline-settings
        // hook injection intact (the standard registry wires
        // ClaudeSpawner with `buildInlineSettingsForManagedSession`).
        guard let spawner = providerRegistry.spawner(for: provider) else {
            throw ManagerError.unsupportedProvider(provider)
        }
        let argv = spawner.argv(
            extraEnv: extraEnv,
            helperArgv0: getHelperArgv0()
        )

        let sessionId = forcedSessionId?.lowercased() ?? UUID().uuidString.lowercased()

        // Pre-register with the approval registry so the spawned
        // child's hook subprocess sees the capability token in env.
        let capToken = registry?.registerSession(sessionId, claudePid: nil)

        var env = extraEnv
        if let capToken {
            env["CLI_PULSE_LOCAL_HOOK_TOKEN"] = capToken
            env["CLI_PULSE_LOCAL_SESSION_ID"] = sessionId
            // MUST match where the daemon actually binds (RuntimeRoot), not the
            // app-group container (review: agy — CRITICAL). Pointing the hook at
            // the container was doubly wrong: the hook is an unsandboxed binary,
            // so connecting there re-triggers the very
            // kTCCServiceSystemPolicyAppData prompt this change exists to
            // eliminate — and it would fail to connect anyway, since the daemon
            // now listens in the private root, silently breaking remote approvals
            // for every managed session.
            env["CLI_PULSE_LOCAL_HELPER_SOCK"] = RuntimeRoot.path()
                .appendingPathComponent("clipulse-helper.sock").path
        }

        // v1.35: per-provider env patch (set + REMOVE). Lets a spawner pin a config
        // dir (Codex `CODEX_HOME`) and DELETE an inherited var (scrub `OPENAI_API_KEY`
        // so managed Codex can't silently fall back to the pay-per-token API). The
        // `set` overlays here; `remove` is applied by PtyTransport AFTER it merges the
        // parent (launchd) env — a dict merge alone can't delete an inherited key.
        let resolvedHome = HelperEnvironment.resolvedUserHome()
        let patched = Self.applyProviderEnvPatch(
            spawner, env: env, extraEnv: extraEnv, resolvedHome: resolvedHome)
        env = patched.env

        // Run managed `claude` on the user's subscription (e.g. Max) instead of
        // "Claude API": hand over the sign-in from Claude Code's file, if it has
        // time left, over an inherited fd (leak-safe — not in the env / tool
        // subprocs / `ps eww`). nil: claude uses, and renews, its own sign-in.
        var inheritedFD: (envVar: String, data: Data)? = nil
        if provider.lowercased() == "claude",
           let token = claudeTokenResolver(), !token.isEmpty {
            inheritedFD = (ClaudeOAuthInjector.fdEnvVar, Data(token.utf8))
        }

        let handle: PtyTransport.Handle
        do {
            handle = try transport.start(
                sessionId: sessionId, argv: argv, env: env, cwd: cwd,
                inheritedFD: inheritedFD, envRemove: patched.remove
            )
        } catch {
            // Roll back the registry register so we don't keep a
            // ghost cap token for a session that never spawned.
            registry?.unregisterSession(sessionId)
            throw ManagerError.spawnFailed("\(error)")
        }
        registry?.updateSessionPid(sessionId, claudePid: Int(handle.pid))

        let record = ManagedSessionRecord(
            sessionId: sessionId,
            provider: provider,
            clientLabel: clientLabel,
            handle: handle,
            spawnedAtMono: ProcessInfo.processInfo.systemUptime,
            realtimePrivate: realtimePrivate
        )
        if remoteControlRequested {
            record.remoteControl = .requested(
                scanner: RemoteControlBannerScanner(),
                deadlineMono: record.spawnedAtMono + config.remoteControlBannerDeadlineSeconds)
        }

        // Build the drain thread and stash its handle on the record
        // BEFORE the record is published into `sessions`. Once it's in
        // the dict the record is shared with listSessions / stopSession /
        // the drain loop, and from that point every mutable field
        // (`status`) is touched only under `lock`. Initializing
        // `drainThread` pre-publication keeps the record fully formed
        // before it becomes visible, so there's no unlocked write to an
        // already-shared object.
        let drain = Thread { [weak self] in
            self?.drainLoop(record: record)
        }
        drain.name = "cli-pulse-drain-\(sessionId)"
        record.drainThread = drain

        lock.lock()
        sessions[sessionId] = record
        lock.unlock()

        broker?.publish([
            "event": "session_started",
            "session_id": sessionId,
            "provider": provider,
            "client_label": clientLabel ?? NSNull(),
        ])

        // Start AFTER publication: a fast-exiting child's drain loop must
        // find the record in `sessions` (=== identity check) when it
        // flips status to stopped/errored, else the status write is lost.
        drain.start()

        return Summary(
            sessionId: sessionId,
            provider: provider,
            clientLabel: clientLabel,
            pid: handle.pid,
            spawnedAtMono: record.spawnedAtMono,
            status: "running",
            remoteControl: record.remoteControl?.summary,
            attached: false,
            localOnly: false
        )
    }

    public func listSessions() -> [Summary] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.map { rec in
            Summary(
                sessionId: rec.sessionId,
                provider: rec.provider,
                clientLabel: rec.clientLabel,
                pid: rec.handle.pid,
                spawnedAtMono: rec.spawnedAtMono,
                status: rec.status,
                remoteControl: rec.remoteControl?.summary,
                attached: rec.attached,
                localOnly: isLocalOnly(rec)
            )
        }
    }

    /// Remote-control M1a: the first byte of user input closes the banner
    /// scan window. A URL printed after that is whatever the session was
    /// asked to print, not Claude's start-up banner.
    private func closeRemoteControlWindowOnInput(_ record: ManagedSessionRecord) {
        lock.lock()
        guard case .requested? = record.remoteControl else { lock.unlock(); return }
        let next = RemoteControlState.unavailable(reason: RemoteControlBannerScanner.Reason.inputBeforeBanner.rawValue)
        record.remoteControl = next
        lock.unlock()
        var event: [String: Any] = [
            "event": "session_remote_control",
            "session_id": record.sessionId,
            "ts": Date().timeIntervalSince1970,
        ]
        for (k, v) in next.summary.wireDict { event[k] = v }
        broker?.publish(event)
    }

    // MARK: - Remote-control M1a: banner outcome

    /// Called from the drain loop with every chunk (and with nil on idle
    /// ticks so the deadline is honoured even when the child is silent).
    /// Moves `requested` to a terminal state at most once and publishes
    /// `session_remote_control` for that one transition.
    private func observeRemoteControl(record: ManagedSessionRecord, chunk: Data?) {
        lock.lock()
        guard case let .requested(scanner, deadlineMono)? = record.remoteControl else {
            lock.unlock(); return
        }
        lock.unlock()
        // Scanning happens outside the lock — it is regex work over up to
        // 16 KB and must not hold up listSessions / stopSession.
        var outcome: RemoteControlBannerScanner.Outcome? = nil
        if let chunk { outcome = scanner.feed(chunk) }
        if outcome == nil, ProcessInfo.processInfo.systemUptime >= deadlineMono {
            outcome = .unavailable(.timeout)
        }
        guard let outcome else { return }
        let next: RemoteControlState
        switch outcome {
        case .ready(let url): next = .ready(url: url)
        case .unavailable(let reason): next = .unavailable(reason: reason.rawValue)
        }
        lock.lock()
        // Re-check under the lock: another observer (there is only the
        // drain thread today, but this is the invariant) may have moved it.
        guard case .requested? = record.remoteControl else { lock.unlock(); return }
        record.remoteControl = next
        lock.unlock()
        var event: [String: Any] = [
            "event": "session_remote_control",
            "session_id": record.sessionId,
            "ts": Date().timeIntervalSince1970,
        ]
        for (k, v) in next.summary.wireDict { event[k] = v }
        broker?.publish(event)
    }

    // MARK: - M4.4a: attach an externally-launched wrapped tmux session

    /// Enumerate CLI-Pulse-wrapped tmux sessions the shell integration created.
    /// Best-effort — [] if the socket/server isn't up.
    public func listWrappedSessions() -> [String] {
        ShellIntegration.listWrappedSessions()
    }

    /// Attach to an EXTERNAL wrapped tmux session and register it so the app's
    /// EXISTING terminal surface (subscribe_events / send_input_raw / resize /
    /// get_tail_snapshot) drives it verbatim — no new I/O path. Swift port of
    /// `RemoteAgentManager._attach_wrapped_session_impl`.
    ///
    /// NON-OWNING: the registered record carries its own `TmuxTransport` (via
    /// `transportOverride`), and `TmuxTransport.terminate`/`close` no-op the
    /// kill-session for `owns_session=false`, so stop/detach NEVER kills the
    /// user's real `claude`. Unlike a spawn we do NOT inject auth, mint a
    /// capability token, or write a cloud row: the session starts LOCAL-ONLY
    /// (`cloudShared == false`) and stays that way until the user explicitly
    /// opts it in (M4.4d, `setCloudShared`). Returns false on any failure (the
    /// UDS layer maps that to `attach_failed`).
    @discardableResult
    public func attachWrappedSession(
        sessionId: String,
        tmuxSessionName: String,
        provider: String = "claude",
        clientLabel: String? = nil,
        tmuxBin: String? = nil,
        socketPath: String? = nil
    ) -> Bool {
        // Idempotent: already attached → success (don't double-register).
        lock.lock()
        let already = sessions[sessionId] != nil
        lock.unlock()
        if already { return true }

        let sock = socketPath ?? ShellIntegration.sockPath()
        let resolvedTmux = ShellIntegration.resolveTmuxBin(explicit: tmuxBin)
        let transport = TmuxTransport(socketPath: sock, tmuxBin: resolvedTmux)

        let handle: TmuxTransport.Handle
        do {
            handle = try transport.attachExisting(sessionId: sessionId, tmuxSessionName: tmuxSessionName)
        } catch {
            return false
        }
        // Verify the tmux session actually EXISTS. attachExisting spawns a
        // control client for ANY name; a stale/wrong/exited session yields a
        // client that dies immediately. Without this guard we'd register a
        // doomed row the reaper drops one tick later ("attached then instantly
        // stopped"). Close the dead control client + report a clean failure.
        if !transport.isAlive(handle) {
            transport.close(handle)
            return false
        }

        lock.lock()
        attachEpochCounter += 1
        let epoch = attachEpochCounter
        lock.unlock()

        let record = ManagedSessionRecord(
            sessionId: sessionId,
            provider: provider,
            clientLabel: clientLabel,
            handle: handle,
            transportOverride: transport,   // route all I/O through the tmux transport
            attached: true,                 // local-only until the user opts in (M4.4d)
            attachEpoch: epoch,
            spawnedAtMono: ProcessInfo.processInfo.systemUptime,
            // M4.4d: PRIVATE, positively. Pre-M4.4d this was `nil` (UNKNOWN),
            // which the fail-closed gate mutes identically — but once we can
            // mint a cloud row we pass `p_realtime_private = true` alongside,
            // and the helper's in-memory flag must MATCH the column it wrote.
            // A disagreement is a silent blackhole: the phone picks its topic
            // from the column (`pterm:` vs `term:`) while the helper picks its
            // producer from this flag, and a mismatch means the phone joins a
            // topic nobody publishes to.
            realtimePrivate: true
        )
        // Build the drain thread pre-publication (same discipline as spawn).
        let drain = Thread { [weak self] in
            self?.drainLoop(record: record)
        }
        drain.name = "cli-pulse-drain-\(sessionId)"
        record.drainThread = drain

        lock.lock()
        // Re-check under lock: a concurrent attach for the same id could have
        // won the race between our early check and here.
        if sessions[sessionId] != nil {
            lock.unlock()
            transport.close(handle)   // ours is the loser — detach (non-owning, safe)
            return true
        }
        sessions[sessionId] = record
        lock.unlock()

        broker?.publish([
            "event": "session_started",
            "session_id": sessionId,
            "provider": provider,
            "client_label": clientLabel ?? NSNull(),
            "attached": true,          // distinguishes an attach from a spawn
            // Fresh attach ⇒ not yet opted in ⇒ the cloud observer must skip
            // this frame. Opting in later doesn't republish this frame (see
            // `setCloudShared`); the cloud arm registers its own state directly,
            // and every SUBSEQUENT frame latches the new value.
            "local_only": true,
        ])
        drain.start()
        return true
    }

    /// M4.4d: what an attached session is, and which attach it is.
    public struct AttachedInfo: Sendable {
        public let provider: String
        public let clientLabel: String?
        /// Identifies THIS attach, so a caller that suspends can tell on resume
        /// whether it's still talking about the same one. See `attachEpoch`.
        public let epoch: Int
    }

    /// M4.4d: read an ATTACHED session's identity without flipping anything, so
    /// the cloud arm can mint its row BEFORE opting it in. Returns nil when the
    /// id is unknown or isn't attached.
    public func attachedSessionInfo(_ sessionId: String) -> AttachedInfo? {
        lock.lock(); defer { lock.unlock() }
        guard let rec = sessions[sessionId], rec.attached else { return nil }
        return AttachedInfo(provider: rec.provider, clientLabel: rec.clientLabel, epoch: rec.attachEpoch)
    }

    /// M4.4d: the outcome of a `setCloudShared` call.
    public struct CloudShareChange: Sendable {
        public let provider: String
        public let clientLabel: String?
        /// What the flag was BEFORE this call. Lets the caller skip work that
        /// only makes sense for a session that really was shared — notably
        /// posting a `stopped` status, which would otherwise target a cloud row
        /// that was never minted and WEDGE the uploader queue behind the
        /// resulting 'Session not found for device' (review: codex).
        public let previouslyShared: Bool
    }

    /// M4.4d: flip an ATTACHED session's cloud opt-in. Returns nil when the id
    /// is unknown, is NOT attached (a spawned session is already cloud-wired,
    /// and flipping this flag on one would imply an opt-in surface that doesn't
    /// actually govern it), or when `expectedEpoch` doesn't match the live
    /// attach.
    ///
    /// `expectedEpoch` (review: codex): ids are DETERMINISTIC per tmux name, so
    /// an attach that exits and is re-attached reuses the SAME id. A share that
    /// suspended on its register RPC would otherwise resume and opt the
    /// REPLACEMENT session in — consent given for one session, applied to
    /// another. Pass the epoch from `attachedSessionInfo` to bind the flip to
    /// the attach the user actually consented to; pass nil to skip the check
    /// (the local revoke path, which is fail-safe in any direction).
    ///
    /// Deliberately publishes NOTHING. The broker feeds the app's local
    /// `subscribe_events` stream as well as the cloud observer, so a synthetic
    /// `session_started`/`session_stopped` here would tell the app's own
    /// terminal window that the user's session restarted or ended — it didn't;
    /// only the cloud's view of it changed. `RemoteAgentCloud` updates its own
    /// per-session state directly instead, which it can do safely because
    /// share/unshare is a synchronous call into the actor rather than a
    /// deferred broker frame (the #362 ordering hazard doesn't apply).
    ///
    /// From the instant this returns, the drain loop latches the new
    /// `local_only` onto every subsequent frame.
    @discardableResult
    public func setCloudShared(
        _ sessionId: String, _ shared: Bool, expectedEpoch: Int? = nil
    ) -> CloudShareChange? {
        lock.lock(); defer { lock.unlock() }
        guard let rec = sessions[sessionId], rec.attached else { return nil }
        if let expectedEpoch, rec.attachEpoch != expectedEpoch { return nil }
        let was = rec.cloudShared
        rec.cloudShared = shared
        if !shared {
            // REVOKE. The visibility gate stops NEW chunks the instant
            // `cloudShared` flips, but anything already buffered in the relay
            // sink would still be POSTed by its next flush — one coalescing
            // window, plus whatever a slow relay was holding. Drop it.
            //
            // Fire-and-forget on purpose: this method holds `lock` and returns
            // a value callers act on synchronously, so it must not await. The
            // race that leaves is benign in the safe direction — the purge can
            // only run after the flag is already false, so the gate has already
            // stopped new chunks; the purge only shortens the tail.
            if let publisher = broadcastPublisher {
                let sid = sessionId
                Task { await publisher.purge(sessionId: sid) }
            }
        }
        return CloudShareChange(provider: rec.provider, clientLabel: rec.clientLabel, previouslyShared: was)
    }

    /// `attachedPolicy` governs whether this op may touch an ATTACHED wrapped
    /// session; it is evaluated ATOMICALLY under the lock (review: codex —
    /// closes the TOCTOU where a cloud command checks not-attached, a local
    /// attach then registers the same id, and the op tears down the user's real
    /// session). Cloud `stop` passes `.refuseAttached`: see the enum for why a
    /// non-owning stop is never right, shared or not.
    @discardableResult
    public func stopSession(_ sessionId: String, attachedPolicy: AttachedPolicy = .allow) -> Bool {
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return false }
        let rec = sessions.removeValue(forKey: sessionId)
        let localOnly = rec.map(isLocalOnly) ?? true
        lock.unlock()
        guard let rec else { return false }
        sessTransport(rec).terminate(rec.handle)
        // Drain loop notices the close and exits; the close()
        // call happens there so we don't double-close.
        registry?.unregisterSession(sessionId)
        broker?.publish([
            "event": "session_stopped",
            "session_id": sessionId,
            "attached": rec.attached,
            "local_only": localOnly,   // frame-latched (review: codex)
        ])
        return true
    }

    /// Phase 4E Slice 3: send SIGINT to the session's process
    /// group. Used by `RemoteAgentCloud.tick()` for the
    /// `kind=interrupt` command. Returns true if the session was
    /// owned + the signal dispatched, false when the helper
    /// doesn't own the id (caller marks the queued command
    /// `failed`).
    @discardableResult
    public func interruptSession(_ sessionId: String, attachedPolicy: AttachedPolicy = .allow) -> Bool {
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return false }
        let rec = sessions[sessionId]
        lock.unlock()
        guard let rec else { return false }
        sessTransport(rec).interrupt(rec.handle)
        return true
    }

    /// Returns true iff this manager currently owns a session
    /// with the given id. Phase 4E Slice 3 — RemoteAgentCloud
    /// uses this for the fail-closed posture on `stop` /
    /// `interrupt` for unknown sessions (PR #18 lesson: marking
    /// `delivered` on no-ops obscured stale-row bugs).
    public func ownsSession(_ sessionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessions[sessionId] != nil
    }

    /// M4.4a: true while `sessionId` is a registered ATTACHED wrapped (external)
    /// session — the cloud observer queries this to SKIP it entirely (local-only:
    /// no cloud row / upload). Ordering-independent: the record is present from
    /// attach-registration through drain-removal, so a `session_started` or
    /// `output_delta` event (both published while the record is live) always
    /// sees `true` regardless of which observer Task runs first.
    public func isAttached(_ sessionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessions[sessionId]?.attached ?? false
    }

    /// M4.4d: true while `sessionId` is an attached session the user opted into
    /// the cloud plane. Safe for a COMMAND path (the record is live for the
    /// duration of a command targeting it) but NOT for the broker-event path —
    /// there the frame's own `local_only` is authoritative, because events are
    /// handled on a deferred Task that races record removal (the #362 lesson).
    public func isCloudShared(_ sessionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let rec = sessions[sessionId] else { return false }
        return rec.attached && rec.cloudShared
    }

    /// M4.4d: clear the cloud opt-in on EVERY attached session at once, under a
    /// single lock acquisition, and return the ids that were actually flipped.
    ///
    /// This is the part of "turn it all off" that must NOT depend on the network:
    /// the flag is what the drain loop latches, so once this returns, nothing
    /// further uploads — no matter how long the cloud-side row cleanup takes or
    /// whether it succeeds at all. Callers then retire the returned rows
    /// best-effort.
    public func revokeAllCloudShares() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var revoked: [String] = []
        for (sid, rec) in sessions where rec.attached && rec.cloudShared {
            rec.cloudShared = false
            revoked.append(sid)
        }
        // The "Local Session Control off" kill switch. `setCloudShared` purges
        // the broadcast tail on a single revoke and this — the GLOBAL revoke,
        // the one whose whole purpose is "stop everything now" — did not. Same
        // fire-and-forget shape and the same reasoning: this method holds
        // `lock` and must not await, and the purge can only run after the flags
        // are already false, so it shortens the tail rather than gating it.
        if let publisher = broadcastPublisher, !revoked.isEmpty {
            let ids = revoked
            Task { for sid in ids { await publisher.purge(sessionId: sid) } }
        }
        return revoked.sorted()
    }

    /// M4.4d: ids of every attached session currently opted into the cloud.
    /// One round-trip for the app's per-session toggle state, instead of an
    /// `isCloudShared` call per row.
    public func cloudSharedSessionIds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.filter { $0.attached && $0.cloudShared }.map(\.sessionId).sorted()
    }

    /// Write to the PTY master, normalising the trailing
    /// terminator to `\r` (matches the Python helper —
    /// Claude Code's TUI is a raw-mode app with bracketed-paste
    /// enabled; sending `\n` is treated as "more text being
    /// pasted" rather than as Enter, so we coerce to CR).
    @discardableResult
    public func sendInput(sessionId: String, payload: String, attachedPolicy: AttachedPolicy = .allow) throws -> Bool {
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return false }
        let rec = sessions[sessionId]
        lock.unlock()
        guard let rec else { return false }
        closeRemoteControlWindowOnInput(rec)
        var body = Data(payload.utf8)
        if body.last == 0x0a {                              // LF
            // Replace trailing \n with \r.
            body[body.count - 1] = 0x0d
            // If preceding byte is \r (so original was \r\n),
            // strip the \r so we don't end up with \r\r.
            if body.count >= 2 && body[body.count - 2] == 0x0d {
                body.removeLast(1)
            }
        } else if body.last != 0x0d {
            body.append(0x0d)
        }
        let n: Int
        do {
            n = try sessTransport(rec).writeStdin(rec.handle, body)
        } catch {
            throw ManagerError.writeFailed("\(error)")
        }
        if n == 0 {
            return false   // child gone
        }
        // Remote-control M1a: a short write is lost input — say so.
        if n < body.count {
            throw ManagerError.writeFailed("short write: \(n)/\(body.count) bytes accepted by the pty")
        }
        return true
    }

    /// Raw byte write to the PTY master with NO payload transformation.
    /// v1.24 Phase 2a (Codex MEDIUM M3) — for the in-app terminal path
    /// where the JS xterm.js viewport sends individual keystrokes and
    /// control bytes (e.g. `0x03` Ctrl-C, `0x04` Ctrl-D, arrow ESC
    /// sequences). The legacy `sendInput` CR-appends, which would
    /// corrupt these bytes (turning Ctrl-C into `0x03\r`).
    @discardableResult
    public func sendInputRaw(sessionId: String, bytes: Data, attachedPolicy: AttachedPolicy = .allow) throws -> Bool {
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return false }
        let rec = sessions[sessionId]
        lock.unlock()
        guard let rec else { return false }
        guard !bytes.isEmpty else { return true }
        closeRemoteControlWindowOnInput(rec)
        let n: Int
        do {
            n = try sessTransport(rec).writeStdin(rec.handle, bytes)
        } catch {
            throw ManagerError.writeFailed("\(error)")
        }
        // A short write is lost input. Say so instead of returning true —
        // the caller (a phone, the Mac terminal) can retry or tell the user.
        if n < bytes.count {
            throw ManagerError.writeFailed("short write: \(n)/\(bytes.count) bytes accepted by the pty")
        }
        return true
    }

    /// Forward a window-size update to the underlying PTY for the
    /// in-app terminal viewport (v1.24 Phase 2b). The kernel side
    /// effect sends SIGWINCH to the child so ratatui / ncurses CLIs
    /// re-flow their layout. Returns false if `sessionId` isn't owned
    /// or the underlying ioctl failed.
    @discardableResult
    public func resize(sessionId: String, cols: UInt16, rows: UInt16, attachedPolicy: AttachedPolicy = .allow) -> Bool {
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return false }
        let rec = sessions[sessionId]
        lock.unlock()
        guard let rec else { return false }
        do {
            try sessTransport(rec).setWinsize(rec.handle, cols: cols, rows: rows)
            return true
        } catch {
            return false
        }
    }

    /// Return up to `maxBytes` of the most recent stdout for the
    /// session, with `Redactor.redact` applied (v1.24 Phase 2c slice 1,
    /// Gemini HIGH). Powers the iOS WKWebView's foreground-recovery
    /// path — when the WebView resumes after a network blip, fetch the
    /// last N bytes and `term.write()` it directly, skipping full
    /// event replay (which would risk WebKit OOM on backlog burst).
    ///
    /// Returns `nil` if the session isn't owned. Empty `Data` if
    /// there's nothing buffered yet (brand-new session). Cutting at
    /// `maxBytes` can split the first character — acceptable for a
    /// best-effort "catch-up snapshot." A character still incomplete at
    /// the end is left out: the next live event brings it whole.
    /// Redaction matches the `EventUploader` /
    /// `RemoteAgentCloud.swift:456` path so secrets never leak through
    /// this RPC.
    public func getTailSnapshot(sessionId: String, maxBytes: Int, attachedPolicy: AttachedPolicy = .allow) -> Data? {
        let cappedMax = max(0, min(maxBytes, 65536))
        lock.lock()
        if attachedPolicyRefuses(attachedPolicy, sessions[sessionId]) { lock.unlock(); return nil }
        let rec = sessions[sessionId]
        lock.unlock()
        guard let rec else { return nil }
        var raw = rec.tailBuffer.tail(maxBytes: cappedMax)
        raw.removeLast(UTF8Boundary.heldBack(raw))
        if raw.isEmpty { return Data() }
        // Decode → redact → re-encode. Lossy UTF-8 is the right
        // failure mode for terminal content: a half-finished codepoint
        // at the leading boundary becomes a Unicode replacement, which
        // xterm.js renders as ▯ — a visible-but-harmless artifact.
        let text = String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
        let redacted = Redactor.redact(text)
        return Data(redacted.utf8)
    }

    /// v1.26 Phase B2: publish a tail-snapshot over the Realtime
    /// broadcast channel as event `tail_snapshot_result`. Reads
    /// from the ring buffer via `getTailSnapshot` (already redacted)
    /// and hands off to the `TerminalBroadcastPublisher` (Phase 2c
    /// slice 2), which re-runs redaction (idempotent) and POSTs.
    ///
    /// Returns `true` when a publish was attempted (publisher present
    /// AND session owned), `false` otherwise. The publisher itself
    /// is fire-and-forget — a `true` return doesn't guarantee
    /// delivery. iOS times out at 2 s if no broadcast arrives.
    @discardableResult
    public func publishTailSnapshot(sessionId: String, maxBytes: Int) async -> Bool {
        guard let publisher = broadcastPublisher else { return false }
        // R0 (S2) fail-closed, on the SAME gate the drain loop uses.
        //
        // This used to read `allowsPublicBroadcast` alone, which silently meant
        // "private sessions get no snapshot". That was consistent while there
        // was no private producer, and became a contradiction the moment there
        // was one: `EdgeRelayPrivateBroadcastSink` cites the phone's reconnect
        // tail-snapshot as the recovery path for the chunks it drops, and for a
        // private session that path did not exist. A recovery path that is only
        // wired for the sessions that were not dropping chunks is not a
        // recovery path.
        //
        // A gone session → nil record → nil visibility → muted, as before.
        guard let visibility = resolvedBroadcastVisibility(sessionId: sessionId) else {
            return false
        }
        guard let snapshot = getTailSnapshot(sessionId: sessionId, maxBytes: maxBytes) else {
            return false
        }
        // Empty snapshot for a brand-new session: don't publish.
        // The iOS side will time out at 2 s and drain its (also
        // empty) buffer — same UX as the v1.25 baseline.
        if snapshot.isEmpty { return false }
        await publisher.submit(
            sessionId: sessionId,
            channel: "tail_snapshot_result",
            chunk: snapshot,
            visibility: visibility)
        return true
    }

    // MARK: - drain loop

    /// How many more reads a session gets once its child is gone: about five
    /// seconds at the default pace. What the child left normally takes far
    /// fewer, but a process it started can hold the terminal open and write on.
    /// At the default size this is about 400 KB; a tmux session that ends with
    /// more than that unread loses the rest.
    private static let maxReadsAfterExit = 100

    /// Hand a piece of terminal output to the broadcast publisher and the
    /// event broker, under the consent flags of this moment.
    private func publishOutput(record: ManagedSessionRecord, bytes: Data) {
        // v1.24 Phase 2c slice 2: also hand off to the
        // terminal Broadcast publisher when configured.
        // Publisher redacts + ships to sink; this call
        // is fire-and-forget (actor handles its own
        // queue/drop policy).
        //
        // R0 (S2) fail-closed, now with BOTH topics wired.
        //
        // `broadcastVisibility` is three-valued on purpose:
        //   false -> .publicTopic   `term:<sid>`, anon-key fanout
        //   true  -> .privateTopic  `pterm:<sid>`, edge-relay + RLS
        //   nil   -> MUTE           privacy unknown, guess nothing
        //
        // The old code mirrored only `allowsPublicBroadcast`, which
        // collapsed true and nil into the same silence. That was
        // correct while no `pterm:` producer existed and is wrong
        // now: a positively-private session has a real destination,
        // and only UNKNOWN should be muted. The publisher stamps the
        // topic from this value and the routing sink dispatches on
        // that topic, so a private session cannot reach the public
        // channel even if this branch were mis-edited later.
        //
        // The consent latch is read ONCE here, under the lock, and
        // used by BOTH the broadcast branch and the broker frame
        // below. Previously the broker read it and the broadcast
        // path did not, which is precisely how the private branch
        // shipped without a consent check.
        lock.lock()
        let localOnly = isLocalOnly(record)
        lock.unlock()

        if let visibility = ManagedSessionManager.broadcastVisibility(
                realtimePrivate: record.realtimePrivate,
                localOnly: localOnly,
                privateEnabled: privateBroadcastEnabled),
           let publisher = broadcastPublisher {
            let sid = record.sessionId
            let payload = bytes
            Task {
                await publisher.submit(
                    sessionId: sid, chunk: payload, visibility: visibility)
            }
        }
        let text = String(data: bytes, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self)
        // Latch local_only onto the FRAME (review: codex) — the cloud
        // observer handles events on a DEFERRED per-event Task, so it
        // can't reliably query live manager state (the record may be
        // removed by then). The flag travels with the event →
        // ordering-independent skip. `localOnly` was read above,
        // under the lock, for exactly this reason: M4.4d made
        // `cloudShared` mutable, so a bare read would race
        // `setCloudShared`.
        broker?.publish([
            "event": "output_delta",
            "session_id": record.sessionId,
            "payload": text,
            "ts": Date().timeIntervalSince1970,
            "attached": record.attached,
            "local_only": localOnly,
        ])
    }

    private func drainLoop(record: ManagedSessionRecord) {
        let intervalNs = UInt32(config.drainIntervalMs * 1000)
        // M4.4a: resolve the record's transport ONCE — an attached tmux session
        // reads/reaps through its TmuxTransport, a spawned one through the PTY.
        let t = sessTransport(record)
        // The start of a character whose rest has not been read yet.
        var pending = Data()
        // Reads left since the child was found gone; nil while it lives.
        var readsLeft: Int?
        while !stopFlag.get() {
            // Has the session been removed from the map (stop
            // called)? Then it is over at once: no further read.
            lock.lock()
            let stillManaged = sessions[record.sessionId] === record
            lock.unlock()
            if !stillManaged {
                break
            }
            var chunk = Data()
            do {
                chunk = try t.readStdout(record.handle, maxBytes: config.drainChunkBytes)
                if !chunk.isEmpty {
                    // v1.24 Phase 2c slice 1: feed the tail buffer
                    // for get_tail_snapshot foreground-recovery.
                    // Stored verbatim; redaction at read time.
                    record.tailBuffer.append(chunk)
                    observeRemoteControl(record: record, chunk: chunk)
                    // `publishOutput` decodes each piece on its own, so a
                    // character cut by the end of this read waits for the
                    // read that completes it.
                    var ready = pending + chunk
                    pending = Data(ready.suffix(UTF8Boundary.heldBack(ready)))
                    ready.removeLast(pending.count)
                    if !ready.isEmpty { publishOutput(record: record, bytes: ready) }
                }
            } catch {
                // Drain errors typically mean the child went away
                // mid-read; let the next isAlive check confirm.
            }
            observeRemoteControl(record: record, chunk: nil)
            // An exit does not mean that all output has been read. So the loop
            // goes on as before, until a read comes back empty: the terminal
            // has nothing more, or it is closed.
            if let left = readsLeft, left <= 1 || chunk.isEmpty {
                // The rest of a held character never came. Send what there is
                // while the session is still listed and before `session_stopped`.
                if !pending.isEmpty { publishOutput(record: record, bytes: pending) }
                // Phase 4E Slice 3: capture exit code so
                // RemoteAgentCloud can decide stopped vs errored
                // status. `waitChild(timeoutSec: 0)` is a poll —
                // returns nil if reaping isn't possible (already
                // reaped / errno=ECHILD).
                let exitStatus = t.waitChild(record.handle, timeoutSec: 0)
                let exitCode: Int32? = exitStatus.map { (status: Int32) -> Int32 in
                    // POSIX wstatus → exit code if normal exit.
                    if (status & 0x7f) == 0 {
                        return (status >> 8) & 0xff
                    }
                    return -1   // signaled / dumped
                }
                lock.lock()
                // Latch BEFORE the removal — after it, `cloudShared` is still
                // readable off `record` but the session is gone, and reading it
                // outside the lock would race `setCloudShared`.
                let localOnly = isLocalOnly(record)
                if sessions[record.sessionId] === record {
                    record.status = (exitCode == 0) ? "stopped" : "errored"
                    sessions.removeValue(forKey: record.sessionId)
                }
                lock.unlock()
                var stoppedEvent: [String: Any] = [
                    "event": "session_stopped",
                    "session_id": record.sessionId,
                    "attached": record.attached,
                    "local_only": localOnly,   // frame-latched (review: codex)
                ]
                if let exitCode {
                    stoppedEvent["exit_code"] = Int(exitCode)
                }
                broker?.publish(stoppedEvent)
                registry?.unregisterSession(record.sessionId)
                break
            }
            if let left = readsLeft {
                readsLeft = left - 1
            } else if !t.isAlive(record.handle) {
                readsLeft = Self.maxReadsAfterExit
            }
            usleep(intervalNs)
        }
        t.close(record.handle)
    }
}
