import Foundation
import HelperKit

/// `cli_pulse_helper` executable entry. Iter 1 of the Swift port:
/// minimal CLI with `daemon` (UDS server only — no Supabase
/// heartbeat / sync yet) and `version`. Later iters add the rest
/// of the Python helper's subcommands so this binary is a drop-in
/// replacement for the PyInstaller-frozen one.

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    cli_pulse_helper (Swift port)

    Usage:
      cli_pulse_helper daemon [--interval SECS]
                              [--cloud-tick-seconds SECS]
                              [--cloud-pull-max N]
                              [--legacy-python]
      cli_pulse_helper version
      cli_pulse_helper remote-approval-hook --provider {claude|codex}
      cli_pulse_helper remote-approvals {install,uninstall}-claude-hook
      cli_pulse_helper remote-approvals {install,uninstall}-codex-hook

    Phase 4E Slice 4: `daemon` now drives RemoteAgentCloud cloud
    sync alongside the local UDS server. `--legacy-python` opts
    out for the cutover safety net (one release cycle).

    """.utf8))
    exit(2)
}

/// Runs the SIGINT/SIGTERM stop body exactly once. Both signal
/// `DispatchSource`s fire on `.global()` and can execute concurrently, so a
/// simultaneous SIGINT+SIGTERM could otherwise double-run `server.stop()`
/// (which reads/closes `listenFD` without synchronization). 3-way review
/// hardening alongside the H-3 `sessionManager.shutdown()` wiring.
private final class StopOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty { usage() }

switch args[0] {
case "version":
    print("cli_pulse_helper \(kHelperVersion) (Swift port) — protocol \(kProtocolVersion)")

case "self-path":
    // Phase 4D iter11 (Codex P1④ smoke): print the path the
    // helper resolves itself to via _NSGetExecutablePath. This
    // is the path that ends up in the `claude --settings`
    // inline JSON's hook command. CI's signed-app job invokes
    // this with `exec -a cli_pulse_helper` to confirm the
    // helper still finds its true on-disk path even when
    // argv[0] is the launchd label, not the path.
    print(ExecutablePath.current() ?? "<unresolved>")

case "machine-snapshot":
    // v1.44. Two jobs, both deliberate:
    //
    //  1. Development: prints the exact dict `get_machine_snapshot` returns, so
    //     it can be diffed field-for-field against the Python helper's output
    //     without going through the socket, the app, or an auth token.
    //
    //  2. Build-time smoke (the important one). SensorKit resolves private
    //     IOReport / IOHID symbols via `-undefined dynamic_lookup`, and this
    //     binary ships signed with hardened runtime on BOTH the MAS and DEVID
    //     paths. `clipulse-sensors` already proves that combination works — but
    //     it is a standalone binary, so when it fails the user merely loses
    //     sensor readings. Here the symbols live in the helper itself: a load
    //     failure would take down sessions, hooks, everything. So
    //     embed_helper_in_archive.sh runs this against the SIGNED binary and
    //     fails the build if it cannot launch and emit JSON. If it can't run on
    //     the build machine it can't run on a user's Mac either.
    let snapshotDict = MachineSnapshotCollector.jsonSafeWireDict(MachineSnapshotCollector.collectSync())
    guard JSONSerialization.isValidJSONObject(snapshotDict),
          let snapshotJSON = try? JSONSerialization.data(
              withJSONObject: snapshotDict,
              options: [.prettyPrinted, .sortedKeys]
          )
    else {
        FileHandle.standardError.write(Data("error: machine snapshot is not JSON-encodable\n".utf8))
        exit(1)
    }
    FileHandle.standardOutput.write(snapshotJSON)
    FileHandle.standardOutput.write(Data("\n".utf8))

case "remote-approval-hook":
    // Phase 4D P1.1 (Codex): the installed Claude hook command is
    // `<binary> remote-approval-hook --provider claude`. Without
    // this subcommand the helper would fall into usage() and exit
    // before any approval flow runs. Reads stdin (Claude's hook
    // payload), routes through the local UDS via env vars Claude
    // sets at spawn time, emits an allow/deny decision JSON on
    // stdout. See HookAdapter.swift for the wire contract.
    var provider = "claude"
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--provider":
            if i + 1 < args.count {
                provider = args[i + 1]
                i += 2
            } else { i += 1 }
        default:
            i += 1
        }
    }
    let code = HookAdapter.run(provider: provider)
    exit(code)

case "remote-approvals":
    // M2p2 codex-Swift port: these were a Phase 4D iter10 deprecation no-op
    // ("global install breaks terminal Claude"). #18b/#18c REVERSED that stance
    // (owner-approved): the M1a runtime made external sessions fail OPEN
    // (ask/abstain — never auto-approve, never brick), so the global install is
    // now the deliberate opt-in path for controlling EXTERNAL sessions. The old
    // no-op text actively told users to REMOVE the hook — actively wrong post-
    // #18c. CLI parity with the Python helper's `remote-approvals` subcommands.
    // Exactly one verb, NO trailing arguments (review: codex P2). The Python
    // twin supports `--settings <path>`; this Swift CLI deliberately does not
    // (the UDS verbs' path override is a helper-side test seam only), so a
    // trailing `--settings /tmp/x` silently IGNORED would write the REAL
    // ~/.codex/hooks.json — and even an accidental `--help` would become a
    // live install. Reject anything unexpected instead.
    guard args.count == 2 else { usage() }

    /// Shared printer for install results (mirrors the Python CLI output).
    func printInstall(_ result: ClaudeSettingsInstaller.InstallResult, provider: String) {
        print("settings_path: \(result.settingsPath)")
        print("action:        \(result.action.rawValue)")
        if let prev = result.previousCommand, result.action != .noop {
            print("previous:      \(prev)")
        }
        print("new_command:   \(result.newCommand)")
        print("")
        if provider == "codex" {
            if result.action == .noop {
                print("# Hook already wired correctly in ~/.codex/hooks.json.")
            } else {
                print("# Wrote the CLI Pulse hook into ~/.codex/hooks.json.")
            }
            // ALWAYS surface the one-time trust step — even on noop the user
            // may not have completed it; the hook is inert until they do.
            print("# ONE-TIME STEP: in a Codex TUI, run `/hooks`, review the CLI Pulse")
            print("# command hook, and Trust it. Codex hash-pins the command and will")
            print("# SKIP an untrusted hook silently — this cannot be automated.")
        } else if result.action == .noop {
            print("# Hook already wired correctly. Nothing to do.")
        } else {
            print("# Restart Claude Code so it picks up the new hook entry.")
        }
    }

    func printUninstall(_ result: ClaudeSettingsInstaller.UninstallResult) {
        print("settings_path: \(result.settingsPath)")
        print("action:        \(result.action)")
        print("removed:       \(result.removed)")
    }

    guard let selfPath = ExecutablePath.current() else {
        FileHandle.standardError.write(Data("error: could not resolve helper executable path\n".utf8))
        exit(2)
    }
    do {
        switch args[1] {
        case "install-claude-hook":
            printInstall(try ClaudeSettingsInstaller.install(helperPath: selfPath), provider: "claude")
        case "uninstall-claude-hook":
            printUninstall(try ClaudeSettingsInstaller.uninstall())
        case "install-codex-hook":
            printInstall(try ClaudeSettingsInstaller.install(helperPath: selfPath, provider: "codex"),
                         provider: "codex")
        case "uninstall-codex-hook":
            printUninstall(try ClaudeSettingsInstaller.uninstall(provider: "codex"))
        default:
            usage()
        }
    } catch let err as ClaudeSettingsInstaller.InstallError {
        if case .malformedSettings(let msg) = err {
            FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
        } else {
            FileHandle.standardError.write(Data("error: \(err)\n".utf8))
        }
        exit(2)
    }

case "daemon":
    // Phase 4E Slice 4: argv parsing lives in HelperKit so it can
    // be unit-tested without spinning up signal sources / GCD
    // queues. `--legacy-python` (cutover safety net) exits 0 with
    // a diagnostic so the user can manually run the Python daemon
    // instead.
    let daemonConfig = DaemonConfig.parse(Array(args.dropFirst()))
    if daemonConfig.legacyPython {
        FileHandle.standardError.write(Data("""
        cli_pulse_helper --legacy-python (opt-out of Swift daemon)

        Phase 4E Slice 4 cutover safety net. The Swift LaunchAgent
        binary will not start cloud sync this session. To run the
        Python daemon directly:

          launchctl unload ~/Library/LaunchAgents/yyh.CLI-Pulse.helper.agent.plist
          python3 helper/cli_pulse_helper.py daemon --interval 120

        Remove `--legacy-python` from the plist + reload to flip back.

        \n
        """.utf8))
        exit(0)
    }

    // Run-user guard + identity log. The helper MUST run as the logged-in user
    // so it binds the socket in THAT user's group container
    // (~/Library/Group Containers/group.yyh.CLI-Pulse), where the sandboxed app
    // probes. If launchd ever starts it as root (uid 0) — e.g. a system
    // LaunchDaemon instead of a per-user LaunchAgent — `homeDirectoryForCurrent
    // User` resolves to /var/root and the socket binds where the app can never
    // reach it: the helper shows "running" in Activity Monitor but is
    // undetectable. Fail loudly + diagnosably rather than binding a dead path.
    FileHandle.standardError.write(Data(
        "cli_pulse_helper daemon starting: uid=\(getuid()) home=\(NSHomeDirectory()) runtimeRoot=\(RuntimeRoot.path().path)\n".utf8
    ))
    if getuid() == 0 {
        FileHandle.standardError.write(Data(
            "fatal: cli_pulse_helper must run as the logged-in user, not root (uid 0); a socket bound under /var/root is unreachable by the sandboxed app. Reinstall via the per-user LaunchAgent. Refusing to start.\n".utf8
        ))
        exit(78) // EX_CONFIG
    }

    // Token rotation: every helper start invalidates the
    // previous session's token. The macOS app re-reads it on
    // every request via the group container, so the rotation is
    // transparent.
    // Token rotation failure must NOT abort startup. Calling exit(1) here put
    // the daemon into a launchd throttle-restart loop — the helper flickers in
    // Activity Monitor but never binds/serves the socket, so the app reports
    // "not detected" while the process is visibly "running". hello() is
    // auth-free (liveness only) and gated RPCs fail closed when the token
    // doesn't match, so it's safe to start the server with an empty token and
    // loudly surface the rotation error instead of dying.
    //
    // The catch below has always encoded the right policy — but it only covers a
    // rotateToken that THROWS. A stalled container access never throws: it blocks
    // in `open(2)` inside a TCC consult, and this call used to run straight on the
    // MAIN thread, so the daemon hung there forever. Observed live 2026-07-17 on
    // the bundled helper: blocked for minutes (2564/2564 samples in `open`),
    // holding a "CLI Pulse would like to access data from other apps" prompt open
    // and re-asking every time it was dismissed. That's the permanent silent hang,
    // which is worse than the restart loop above — launchd cannot recover a hung
    // process. `rotateTokenBestEffort` bounds the wait and NEVER exits; see
    // ContainerAccess for the measured root cause.
    var token: String = ""
    do {
        // Waits out a TCC-stalled container instead of hanging the MAIN thread
        // inside open(2), which is what the pre-fix code did — it blocked there
        // for minutes (2564/2564 samples), unkillable-by-launchd and silent.
        //
        // It WAITS rather than retries, and rather than degrading onward, because
        // (review: agy + codex, independently) everything below touches the same
        // container: `socketPath`, and `configStore.cloudConfigSnapshot()`, whose
        // AppGroupConfigReader opens `UserDefaults(suiteName: "group.yyh.CLI-Pulse")`.
        // My first draft skipped only the bind and claimed "cloud sync keeps
        // running" — false twice: that read hangs identically, AND the pairing it
        // returns lives in the container, so there is no cloud config to sync with.
        // See ContainerAccess for why retrying (a second dialog + a fixed-tmp race)
        // and exiting (a 30s KeepAlive respawn loop) are both worse.
        token = try ContainerAccess.rotateTokenWaitingForContainer(log: { line in
            FileHandle.standardError.write(Data((line + "\n").utf8))
        })
    } catch {
        // A throw is NOT a stall — the container ANSWERED, it just refused or
        // failed. So binding is safe and the long-standing policy applies: start
        // anyway with an empty token and surface the error loudly. hello() is
        // auth-free and gated RPCs fail closed when the token doesn't match.
        FileHandle.standardError.write(Data(
            "error: rotateToken failed (continuing with empty token; gated RPCs will be unauthenticated until the next successful rotation): \(error)\n".utf8
        ))
    }
    // The rendezvous now lives in the helper's private runtime root, NOT the
    // app-group container. Binding a UDS inside the container was a
    // kTCCServiceSystemPolicyAppData consult on every launchd start — the source
    // of the recurring "CLI Pulse would like to access data from other apps"
    // prompt. `~/.clipulse` is under no protected prefix, so no consult is ever
    // generated. See RuntimeRoot for the measurements and the security checks.
    let socketPath = RuntimeRoot.path().appendingPathComponent("clipulse-helper.sock")
    let broker = EventBroker()
    let registry = ApprovalRegistry(broker: broker)
    // Remote-control M1a: nothing called `expireOld` before — a pending
    // approval outlived Claude's own 60 s fallback-to-deny and a late
    // Approve "succeeded". Sweep every 5 s; `decide`/`waitForDecision`
    // also expire on their own paths, this covers rows nobody touches.
    let approvalSweep = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "yyh.CLI-Pulse.approval-sweep"))
    approvalSweep.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
    approvalSweep.setEventHandler { [registry] in _ = registry.expireOld() }
    approvalSweep.resume()
    // Phase 4D iter10 (Codex P1③.A): managed sessions inject the
    // PermissionRequest hook via `claude --settings` at spawn time.
    // The hook command refs the running daemon's own absolute path
    // so it can route the hook subprocess back to this process'
    // UDS via the env vars (CLI_PULSE_LOCAL_*) the manager sets.
    //
    // Phase 4D iter11 (Codex P1④): use `_NSGetExecutablePath` via
    // `ExecutablePath.current()` instead of `CommandLine.arguments
    // .first`. Under launchd, argv[0] is the `ProgramArguments[0]`
    // label string (e.g. `cli_pulse_helper`), NOT the on-disk
    // binary path. `URL(fileURLWithPath: argv[0]).path` resolves
    // against launchd's cwd (typically `/`) and produces a
    // bogus path like `/cli_pulse_helper`. That bogus path was
    // landing in the `--settings` inline JSON as the hook
    // command, and Claude's hook subprocess fail-to-exec'd,
    // breaking structured approval. _NSGetExecutablePath is
    // launchd-safe.
    // Phase 4D P1.2 (Codex): persist the local-control kill switch
    // in the same `~/.cli-pulse-helper.json` file the Python helper
    // uses, so the macOS app's Sessions toggle survives across
    // helper restarts AND so flipping the toggle in either backend
    // takes effect in the other.
    //
    // v1.25 Phase 2c slice 4: configStore is also the source of
    // truth for `remote_realtime_enabled` (terminal-mirror kill
    // switch). It must be built BEFORE the broadcast publisher so
    // we know which sink to plug in, and the publisher in turn
    // must be passed to `ManagedSessionManager` at init time —
    // hence the construction order: configStore → publisher →
    // sessionManager.
    let configStore = HelperConfigStore()

    // v1.25 Phase 2c slice 4: build the terminal-broadcast
    // publisher when the helper is paired AND the kill switch
    // hasn't been flipped off. The publisher's `submit(...)` path
    // is fire-and-forget and rate-bounded; an unpaired or kill-
    // switched helper passes `nil` so the manager's drain loop
    // skips the broadcast hop entirely (no wasted redaction work).
    // PAIRING WITHOUT TOUCHING THE CONTAINER.
    //
    // `cloudConfigSnapshot()`'s default Layer-1 reader is
    // `AppGroupConfigReader.readPairing`, which reads
    // `UserDefaults(suiteName: "group.yyh.CLI-Pulse")` — i.e.
    // `~/Library/Group Containers/.../Library/Preferences/...`. That is the SAME
    // TCC-protected prefix as the socket we just moved, so leaving it in place
    // would have kept the "CLI Pulse would like to access data from other apps"
    // prompt alive no matter where the socket lives. Moving only the socket+token
    // would have fixed nothing.
    //
    // Passing a nil reader is a FUNCTIONAL NO-OP for this binary: Layer 1 needs
    // BOTH the UserDefaults deviceId AND the helperSecret from the app-group
    // Keychain, and this helper ships with EMPTY entitlements (verified:
    // `codesign -d --entitlements` prints an empty dict), so it has no app-group
    // keychain access and Layer 1 can never succeed here. We therefore fall
    // through to exactly where we already fell through to today — Layer 2, the
    // legacy `~/.cli-pulse-helper.json`, which lives OUTSIDE the container and
    // needs no consult — or Layer 3, unpaired.
    //
    // Deliberately NOT done: mirroring the pairing into `~/.clipulse`. That would
    // put a cloud credential in plaintext outside the container to enable a code
    // path this binary cannot use anyway.
    let pairingWithoutContainer: () -> AppGroupConfigReader.AppPairing? = { nil }

    let bootCloudCfg = configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer)
    // ⛔ ANDed with the RETIREMENT, not just the ops flag. `pterm:` streams a
    // terminal to the phone, and `RemoteSessionPlane` — mirrored in both
    // packages with a drift test — says the app offers no remote terminals and
    // the consumer was removed with the rest of that plane. Producing for it
    // would be redaction, batching and egress in service of nothing.
    //
    // This check was MISSING when the producer shipped (#549). The flag alone
    // would have turned it on.
    let privateBroadcastOn = RemoteSessionPlane.shouldRunPrivateTerminalProducer(
        configEnabled: configStore.privateTerminalBroadcastEnabled,
        isPaired: bootCloudCfg.isPaired)
    let broadcastPublisher: TerminalBroadcastPublisher?
    if bootCloudCfg.isPaired && configStore.remoteRealtimeEnabled {
        let provider: @Sendable () -> HelperConfigStore.CloudConfig = {
            configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer)
        }
        let publicSink = SupabaseRealtimeBroadcastSink(configProvider: provider)
        // R0: the `pterm:` producer, dark by default.
        //
        // With the gate OFF the manager never routes a private chunk at all
        // (see `privateBroadcastEnabled` below), so there is no `pterm:` chunk
        // for anything to refuse and the router is not built. An earlier
        // comment here credited the router's refusal with protecting the OFF
        // state; that was true of the first cut, which wrapped unconditionally
        // and gated only the sink. Gating at the branch is strictly better — no
        // redaction, no queue entry, no drop accounting — so the refusal is now
        // a defence-in-depth backstop against a mis-wiring rather than the
        // mechanism. It is pinned by
        // `PrivateTerminalBroadcastTests.test_routerRefusesPrivateChunkWhenPrivateSinkIsAbsent`.
        let privateSink: (any TerminalBroadcastSink)? =
            privateBroadcastOn ? EdgeRelayPrivateBroadcastSink(configProvider: provider) : nil
        let sink: any TerminalBroadcastSink = privateSink.map {
            PrivacyRoutingBroadcastSink(publicSink: publicSink, privateSink: $0)
        } ?? publicSink
        broadcastPublisher = TerminalBroadcastPublisher(sink: sink)
        FileHandle.standardError.write(Data(
            ("cli_pulse_helper (Swift): terminal Broadcast publisher active "
             + "(public=Supabase Realtime, private="
             + (privateSink == nil ? "OFF" : "edge relay") + ")\n").utf8
        ))
    } else {
        broadcastPublisher = nil
        let why = bootCloudCfg.isPaired
            ? "remote_realtime_enabled=false"
            : "unpaired"
        FileHandle.standardError.write(Data(
            "cli_pulse_helper (Swift): terminal Broadcast publisher inactive (\(why))\n".utf8
        ))
    }

    let sessionManager = ManagedSessionManager(
        transport: PtyTransport(),
        registry: registry,
        broker: broker,
        getHelperArgv0: { ExecutablePath.current() },
        broadcastPublisher: broadcastPublisher,
        // Off ⇒ the drain loop does not redact, enqueue, or account for a
        // private session's output at all. "Dark" has to mean the path is not
        // taken, not that its last hop is nil.
        privateBroadcastEnabled: privateBroadcastOn
    )
    // M4.4d: late-bound because RemoteAgentCloud is built AFTER the server, and
    // only when the helper is paired. Stays inert (verb → not_implemented) until
    // `attach` below runs.
    let cloudShareArm = CloudShareArm()
    let server = LocalSessionServer(
        config: LocalSessionServer.Configuration(socketPath: socketPath),
        hooks: LocalSessionServer.Hooks(
            getAuthToken: { token },
            isLocalControlEnabled: { configStore.localControlEnabled },
            setLocalControlEnabled: { v in
                // M4.4d (review: audit workflow): turning the local surface OFF
                // hides the wrapped-session toggle, so revoke first — otherwise
                // a shared external session keeps uploading with the user's only
                // means of stopping it now hidden behind the very gate they just
                // closed. Revoke BEFORE persisting, so a crash in between leaves
                // the gate on and the toggle reachable rather than the reverse.
                if !v { cloudShareArm.unshareAllBlocking() }
                configStore.setLocalControlEnabled(v)
            },
            getHelperArgv0: { ExecutablePath.current() },
            sessionManager: sessionManager,
            listDetectedSessions: { [] },
            approvalRegistry: registry,
            eventBroker: broker,
            setWrappedSessionCloudShared: { sid, shared in
                cloudShareArm.setShared(sid, shared)
            }
        )
    )
    do {
        try server.start()
    } catch LocalSessionServer.ServerError.alreadyRunning(let p) {
        // Another LIVE helper already owns the socket (update/restart overlap).
        // Defer to it and exit CLEANLY (exit 0) so we don't throttle-loop and,
        // critically, so we don't unlink the live instance's socket — that one
        // keeps serving and the app keeps detecting it.
        FileHandle.standardError.write(Data(
            "cli_pulse_helper: another live instance already owns \(p); exiting cleanly.\n".utf8
        ))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data(
            "error: server.start failed: \(error)\n".utf8
        ))
        exit(1)
    }
    let pid = getpid()
    FileHandle.standardError.write(Data(
        "cli_pulse_helper (Swift): listening on \(socketPath.path) (pid=\(pid))\n".utf8
    ))

    // Phase 4E Slice 4: cloud-sync wiring. Constructs
    // RemoteAgentCloud + EventUploader + SupabaseRPCCaller and
    // ticks every `cloudTickInterval` seconds (default 1 s) so
    // remote-queued commands reach the spawned `claude` within
    // ~1 s of being enqueued. Skipped silently if the helper is
    // unpaired (no device_id / helper_secret) — matches the
    // Python helper's behavior.
    //
    // Note: `helper_heartbeat` and `helper_sync` are NOT driven
    // from this loop; the macOS app's `HelperDaemon` already
    // owns those flows on the live runtime (see CLIPulseHelper/
    // HelperDaemon.swift). Slice 4 is exclusively the cloud
    // managed-session port — the cloud-sync layer of
    // helper/remote_agent.py.
    let cloudCfg = configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer)
    // The session plane is retired — see `RemoteSessionPlane` for the
    // measurements. Not starting this task is the whole retirement on the
    // helper side: it is the only caller of `remote_helper_pull_commands` and
    // the only driver of the event upload pump, whose retry leaves a failing
    // event at the front of the queue and re-posts it every tick (default 1 s)
    // forever, on every paired Mac.
    //
    // Machine controls are NOT affected. They never went through here —
    // `RemoteMachineExecutor` pulls them over the UDS socket from the app.
    let cloudTask: Task<Void, Never>?
    if RemoteSessionPlane.shouldStartCloudTask(isPaired: cloudCfg.isPaired) {
        let rpcCaller = SupabaseRPCCaller(
            configProvider: { configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer) }
        )
        let eventUploader = EventUploader(
            helperConfig: { configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer) },
            rpcCaller: rpcCaller
        )
        let remoteCloud = RemoteAgentCloud(
            helperConfig: { configStore.cloudConfigSnapshot(appGroupReader: pairingWithoutContainer) },
            rpcCaller: rpcCaller,
            sessionManager: sessionManager,
            uploader: eventUploader,
            broker: broker
        )
        // M4.4d: light up `set_wrapped_session_cloud_shared` now that a cloud
        // arm exists to serve it.
        cloudShareArm.attach(remoteCloud)
        let nanos = UInt64(daemonConfig.cloudTickSeconds * 1_000_000_000)
        let pullMax = daemonConfig.cloudPullMax
        cloudTask = Task { [remoteCloud, eventUploader] in
            await remoteCloud.startObservingBroker()
            while !Task.isCancelled {
                _ = await remoteCloud.tick(maxCommands: pullMax)
                try? await Task.sleep(nanoseconds: nanos)
            }
            // Best-effort flush on cancel — bounded by 5 s budget.
            _ = await eventUploader.flush()
            await remoteCloud.shutdown()
        }
        FileHandle.standardError.write(Data(
            "cli_pulse_helper (Swift): cloud sync active (device=\(cloudCfg.deviceId.prefix(8))…, pull-max=\(daemonConfig.cloudPullMax), tick=\(daemonConfig.cloudTickSeconds)s)\n".utf8
        ))
    } else {
        cloudTask = nil
        FileHandle.standardError.write(Data(
            "cli_pulse_helper (Swift): \(RemoteSessionPlane.startupNotice(isPaired: cloudCfg.isPaired))\n".utf8
        ))
    }

    // Trap SIGINT / SIGTERM for graceful shutdown.
    let sigSrcInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    let sigSrcTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    let stopSemaphore = DispatchSemaphore(value: 0)
    // Run the stop body once even if SIGINT and SIGTERM arrive together.
    let stopOnce = StopOnce()
    let handleStop: @Sendable () -> Void = {
        guard stopOnce.claim() else { return }
        FileHandle.standardError.write(Data("shutting down\n".utf8))
        // Phase 4E Slice 4 (Gemini 2.5 Pro P0): cancellation alone
        // doesn't wait for the in-flight flush + shutdown inside
        // cloudTask. Without this synchronous wait the process can
        // exit before the 5 s EventUploader.flush() budget runs,
        // dropping the last batch of stdout / status events.
        // Bound the wait at 4.5 s so launchd's 30 s
        // ThrottleInterval doesn't decide we're hung.
        if let task = cloudTask {
            task.cancel()
            let drainSem = DispatchSemaphore(value: 0)
            Task {
                _ = await task.value
                drainSem.signal()
            }
            _ = drainSem.wait(timeout: .now() + 4.5)
        }
        // H-3: terminate managed CLI subprocesses + close their PTYs before
        // exiting. Each managed session runs in its own process group, so the
        // daemon dying does NOT signal them — without this they orphan, holding
        // a PTY + fds across every stop/restart (launchd KeepAlive churns them).
        sessionManager.shutdown()
        server.stop()
        stopSemaphore.signal()
    }
    sigSrcInt.setEventHandler(handler: handleStop)
    sigSrcTerm.setEventHandler(handler: handleStop)
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    // SIGPIPE would KILL this daemon, and nothing here was disarming it.
    //
    // `Framing.writeAll` is a bare `Darwin.write` on the accepted UDS, until
    // 1.68 with no SO_NOSIGPIPE (`LocalSessionServer.start` sets it now; this
    // call stays for all other descriptors). Write a reply to a peer that has
    // already closed and the default disposition terminates the process — so
    // `sendResponse`'s `catch { return }`, which was written for EPIPE, never
    // runs: the process is gone before `write()` returns. Verified by
    // reproduction: server exits 141 (128 + SIGPIPE), and the catch never fires.
    //
    // The client closes its side on its own 5s watchdog, so any handler that
    // outruns that watchdog turns this from a race into a routine event.
    // `get_machine_snapshot` is the first one that does: measured 1.6-3.5s idle
    // and 2.8-5.9s under ordinary load, plus a structural worst case of
    // timeout + 1s SIGKILL grace per stalled oracle.
    //
    // The consequences are worse than a dropped reply. A signal death skips the
    // SIGTERM path entirely, so `sessionManager.shutdown()` never runs and every
    // managed CLI child orphans holding its PTY. KeepAlive is true, so launchd
    // respawns us, and the Machine tab's 2s poll immediately triggers it again —
    // a restart loop that sheds a fresh batch of orphans each cycle, and which
    // files no crash report, because SIGPIPE doesn't produce one.
    //
    // Ignoring it is the correct disposition for a socket server: `write` then
    // returns EPIPE and the existing error handling does its job.
    signal(SIGPIPE, SIG_IGN)
    sigSrcInt.resume()
    sigSrcTerm.resume()
    stopSemaphore.wait()

default:
    usage()
}
