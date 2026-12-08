import SwiftUI
import CLIPulseCore

struct SessionsTab: View {
    @EnvironmentObject var state: AppState
    /// P1: open the real per-session terminal window (value-keyed WindowGroup
    /// in CLIPulseBarApp). DEVID-only; the CTA is gated on the same probe.
    @Environment(\.openWindow) private var openWindow
    @State private var selectedManagedSessionId: String?
    @State private var promptText: String = ""
    /// User-explicit "Show output" toggle. Default OFF — output upload
    /// is happening regardless (helper writes events while RC is on),
    /// but rendering the tail is a privacy-visible choice the user
    /// has to make per detail view.
    @State private var showOutput: Bool = false
    /// Codex review on PR #17: surfacing local helper diagnostics in
    /// the UI so users (and Codex on review) can see resolved
    /// socket / token paths without opening Xcode logs.
    @State private var showLocalDiagnostics: Bool = false
    /// v1.58 (P1-6): "Hide personal information". The rows mask their own
    /// projects and titles; here it numbers them (`projectNameNumbers`) and
    /// starts the paths this tab shows with "~".
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    /// Phase 4 helper-bundling: in-flight gate for the "Install
    /// hook" button so a double-click can't race two parallel
    /// install_claude_hook UDS calls (which would noop the second
    /// one but still spin the spinner).
    @State private var installHookInFlight: Bool = false
    /// Phase 4: result from the most recent helper-driven install
    /// call. When non-nil, the "Approval hook not wired" banner
    /// renders a small "Last install: <action> — <path>" line so
    /// the user sees that something actually changed instead of
    /// only the banner disappearing.
    @State private var lastInstallHookResult: InstallClaudeHookResult?
    @State private var lastUninstallHookResult: UninstallClaudeHookResult?
    /// 1.66: the session notebook's switch, and "Not now" on its invitation.
    @ObservedObject private var privacy = PrivacySettings.shared
    @AppStorage(SessionNotebookInviteCard.dismissedKey) private var notebookInviteDismissed = false
    /// 1.66: the list below the notebook, closed until opened.
    @State private var showsListBelowNotebook = false
    /// Remote-routed start ids that may disappear from the active
    /// sessions RPC if the helper immediately marks them errored.
    /// Keep them long enough to fetch and render the helper's info
    /// event instead of leaving the UI as a silent pending/start no-op.

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                managedHeader
                managedBody
                Divider().padding(.vertical, 4)
                analyticsHeader
                notebookOrList
            }
            .padding(12)
        }
        .task {
            // Active polling while the Sessions tab is on screen. Everything
            // here now serves the LOCAL helper; the remote-plane calls that
            // used to share the tick were removed once `remoteSessionsEnabled`
            // became constant-false, because each of them guarded on it and
            // returned immediately. They were costing a wakeup to do nothing.
            while !Task.isCancelled {
                await state.refreshLocalSessionControlState()
                // Iter 2B: snapshot poll of local pending approvals
                // is the recovery path when a stream disconnects or
                // the user wakes the app with the Sessions tab
                // already on screen. Stream events override / amend
                // this map; the poll just guarantees freshness on
                // a deterministic cadence.
                if state.canStartLocalManagedSession,
                   state.localCapabilities?.approvals == true {
                    await state.refreshLocalPendingApprovals(sessionId: nil)
                }
                // M4.4c: keep the shell-integration toggle + wrapped-session
                // list fresh (best-effort; self-guards on reachable/enabled).
                await state.refreshWrappedSessionState()
                if showOutput, let sid = selectedManagedSessionId {
                    // Output comes from `subscribeToLocalEvents` only. The
                    // Supabase tail that used to serve non-local rows is gone
                    // with the session plane; a row that is not local-routed is
                    // now a row whose helper is unreachable, and there is
                    // nothing to fetch for it.
                    //
                    // v1.16 hotfix, still load-bearing: .onChange(of:
                    // showOutput) fires ONCE when the user toggles. If
                    // `shouldRouteSessionLocally` was false at that moment
                    // (list_sessions had not populated `localManagedSessions`
                    // yet), no subscribe was ever kicked off. So re-check every
                    // tick and start one if the row is local-routed now;
                    // `subscribeToLocalEvents` is idempotent.
                    if let row = state.displayedManagedSessions.first(where: { $0.id == sid }),
                       state.shouldRouteSessionLocally(row) {
                        state.subscribeToLocalEvents(sessionId: sid)
                    }
                }
                // One cadence. The 3s arm was reachable only with the session
                // plane on, so every user has been on the 10s path since it was
                // retired — collapsing this changes nothing that ships.
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        .onChange(of: selectedManagedSessionId) { newId in
            // Selection changed — reset the per-detail toggle so the
            // user has to opt in again for the new session. Avoids
            // surprise-rendering output for a session they didn't
            // explicitly enable. (Single-arg `.onChange` form because
            // the bar target deploys to macOS 13; the two-arg variant
            // is macOS 14+.)
            //
            // Iter 2B: also tear down any active local stream
            // subscription. We can't know the previous selection from
            // this single-arg API, so we cancel ALL local streams
            // (cheap, idempotent). The outer view re-subscribes when
            // showOutput flips back on for the newly-selected row.
            print("[stream-debug] SessionsTab onChange(selectedManagedSessionId) → \(newId ?? "nil")")
            showOutput = false
            state.unsubscribeAllLocalEvents()
            // When a row gets newly selected and there's already a
            // pending local approval cached, refresh it from
            // snapshot so the user sees Approve/Reject immediately
            // without waiting for the next .task tick.
            if let id = newId,
               state.canStartLocalManagedSession,
               state.localCapabilities?.approvals == true {
                Task { await state.refreshLocalPendingApprovals(sessionId: id) }
            }
        }
        .onChange(of: showOutput) { newValue in
            // Iter 2B: subscribe to the live event stream for the
            // currently-selected local-routed row when the user opts
            // into "Show output", and unsubscribe on hide.
            // Subscription is idempotent.
            print("[stream-debug] SessionsTab onChange(showOutput) → \(newValue) selectedSid=\(selectedManagedSessionId ?? "nil")")
            guard let sid = selectedManagedSessionId else { return }
            // Resolve the row's local-routing decision. If it's a
            // remote-routed row, the existing event-tail polling
            // handles output and we don't subscribe.
            guard let row = state.displayedManagedSessions.first(where: { $0.id == sid }),
                  state.shouldRouteSessionLocally(row) else { return }
            if newValue {
                state.subscribeToLocalEvents(sessionId: sid)
            } else {
                state.unsubscribeFromLocalEvents(sessionId: sid)
            }
        }
        .onDisappear {
            // v1.16 hotfix: do NOT unsubscribe on disappear. The
            // menu-bar popup tears down its view tree every time it
            // loses focus (clicked outside, app switch, screen lock),
            // so onDisappear fires constantly during normal use. The
            // pre-fix tear-down here cancelled streams seconds after
            // they started, hiding Claude's reply behind an empty
            // preview. Subscriptions are cheap (one UDS connection +
            // a 32 KB ring buffer per session) and the helper is the
            // one doing the PTY work — keeping the stream alive across
            // popup open/close lets the user re-open the popup and
            // immediately see what arrived while they were elsewhere.
            // The remaining tear-down sites (selection change, Hide
            // output, Stop, sign-out) are still authoritative.
            print("[stream-debug] SessionsTab onDisappear (subs preserved)")
        }
    }

    // MARK: - Managed sessions section

    private var managedHeader: some View {
        HStack {
            Text(ProviderDisplay.managedSectionHeader)
                .font(.system(size: 14, weight: .bold))
            // Status pill so the user sees local state without
            // having to read logs (Codex review on PR #17).
            localFastPathStatusPill
            Spacer()
            // The remote start path is gone: it required the session plane,
            // whose predicate has been constant-false since retirement. Only
            // the local fast path can start anything now.
            let canStartLocal = state.canStartLocalManagedSession
            if canStartLocal {
                // v1.15: pickable Menu for Claude / Codex / Gemini.
                // The helper advertises which CLIs it can actually
                // spawn via `localProviderAvailability` (set in
                // hello).
                //
                // Codex review (round 2): the prior empty-fallback
                // semantic was wrong — empty meant "all three" but
                // a pre-v1.15 helper only knows Claude. The corrected
                // semantic: empty list ⇒ the helper is pre-v1.15 (or
                // the spawner registry import broke); fall back to
                // CLAUDE-ONLY so we don't gray-bait users into
                // clicking Codex/Gemini items that the helper will
                // refuse. Cross-Mac still has no per-provider map, but
                // it does have helper_version; use that as the hard
                // compatibility gate until the v1.16 availability
                // column exists.
                // IIFE because SwiftUI's @ViewBuilder rejects an
                // inline if/else assignment block here. Returns a
                // tuple of (claudeOK, codexOK, geminiOK).
                let (claudeOK, codexOK, geminiOK): (Bool, Bool, Bool) = {
                    // The `!canStartLocal` arm asked the target Mac's
                    // `supportsManagedSessionProvider`; it is unreachable now
                    // that this Menu only renders when `canStartLocal`.
                    let avail = state.localProviderAvailability
                    if avail.isEmpty {
                        // Local helper but no advertised list ⇒
                        // pre-v1.15 helper that only knew Claude.
                        return (true, false, false)
                    }
                    return (
                        avail.contains("claude"),
                        avail.contains("codex"),
                        avail.contains("gemini")
                    )
                }()
                // v1.34 R1d: when the user opted into the strict block AND this
                // Mac's local helper (the one a local start would use) is below
                // the Claude-OAuth-injection floor, disable the Claude button so
                // they can't start a session that would run on the API not Max.
                // Local-only (`canStartLocal`); cross-Mac Claude is unaffected.
                let claudeHardBlocked = canStartLocal
                    && state.localHelperBelowOAuthFloor
                    && PrivacySettings.shared.blockClaudeOnOutdatedHelper
                // Warn (don't block) when a managed Codex session would run on the billed
                // OpenAI API instead of the user's ChatGPT plan — the helper reports this
                // via `provider_plan_status` (off_plan = api-key login). Local-only;
                // cross-Mac has no per-provider plan status.
                let codexOffPlan = canStartLocal
                    && state.localProviderPlanStatus["codex"] == "off_plan"
                Menu {
                    Button {
                        Task { await openManagedClaudeSession(provider: "claude") }
                    } label: {
                        Label("Claude", systemImage: "sparkles")
                    }
                    .disabled(!claudeOK || claudeHardBlocked)
                    Button {
                        Task { await openManagedClaudeSession(provider: "codex") }
                    } label: {
                        Label(
                            codexOffPlan ? L10n.sessions.newCodexOffPlan : "Codex",
                            systemImage: codexOffPlan ? "exclamationmark.triangle" : "chevron.left.slash.chevron.right")
                    }
                    .disabled(!codexOK)
                    Button {
                        Task { await openManagedClaudeSession(provider: "gemini") }
                    } label: {
                        Label("Gemini", systemImage: "diamond")
                    }
                    .disabled(!geminiOK)
                } label: {
                    Label(canStartLocal ? L10n.sessions.newLocal : L10n.sessions.newShort,
                          systemImage: "plus.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .help(openManagedHelpText(localAvailable: canStartLocal))
            }
        }
    }

    @ViewBuilder
    private var localFastPathStatusPill: some View {
        if localUIAvailable {
            let (text, color, systemImage) = localFastPathStatus()
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 9))
                Text(text)
                    .font(.system(size: 9, weight: .medium))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
            .help(L10n.sessions.localFastPathHelp)
        }
    }

    private func localFastPathStatus() -> (text: String, color: Color, systemImage: String) {
        if !state.localHelperReachable {
            return (L10n.sessions.localPillHelperNotRunning, .gray, "bolt.slash")
        }
        if state.localHelperError != nil {
            return (L10n.sessions.localPillError, .orange, "exclamationmark.triangle")
        }
        if state.localControlEnabled {
            return (L10n.sessions.localPillActive, .green, "bolt.fill")
        }
        return (L10n.sessions.localPillOff, .secondary, "bolt")
    }

    private func openManagedHelpText(localAvailable: Bool) -> String {
        localAvailable
            ? L10n.sessions.newLocalHelp
            : ""
    }

    @ViewBuilder
    private var managedBody: some View {
        // State surfaces (Codex review on PR #17 — manual verification
        // failed because the local UI surfaces never appeared). Render
        // EVERY local-control state explicitly so the user never has
        // to read Xcode logs to know what's going on:
        //
        //   1. selfDeviceId == nil          → defer to existing remote
        //                                     hints (helper not paired)
        //   2. !localHelperReachable        → "Helper not running" banner
        //                                     [Open Helper Setup, no auto-spawn]
        //   3. localHelperReachable
        //        + localHelperError != nil  → "Local helper reachable
        //                                     but failing: <error>" + diagnose
        //   4. localHelperReachable + gate off → toggle row prompting opt-in
        //   5. localHelperReachable + gate on  → toggle row (active) + active list
        //
        // Plus per-Codex: local UI is INDEPENDENT from `targetDevice
        // ForStart` — the local transport implicitly targets THIS Mac.
        let displayed = state.displayedManagedSessions
        let localStartAvailable = state.canStartLocalManagedSession

        if localUIAvailable {
            if !state.localHelperReachable {
                helperNotRunningBanner
            } else {
                // v1.34 R1d: warn-by-default whenever the helper that owns the
                // socket is below the Claude-OAuth-injection floor — managed
                // Claude would silently run on the API, not the user's Max/Pro
                // plan. Shown above the normal error/toggle row.
                if state.localHelperBelowOAuthFloor {
                    claudeOAuthFloorWarningBanner
                }
                if let err = state.localHelperError {
                    localHelperErrorBanner(message: err)
                } else {
                    localFastPathToggle
                }
            }
            // PR #18 follow-up: surface "approval hook not wired"
            // when the helper advertises structured approvals but
            // ~/.claude/settings.json doesn't route PermissionRequest
            // events through it. Without this banner the user sees
            // Claude's native PTY prompt and assumes CLI Pulse is
            // broken; the previous manual test produced exactly
            // that confusion.
            //
            // The banner has TWO variants depending on detector
            // status (Codex review on 7528084 — `parseError` was
            // initially hidden, but malformed settings.json blocks
            // approvals just as fully as a missing hook, AND we
            // can't safely run the install path against malformed
            // JSON anyway).
            if shouldShowApprovalHookInstallBanner {
                approvalHookNotWiredBanner
            } else if shouldShowApprovalHookInstalledBanner {
                // M1c: hook wired (the desired external-approve/deny state) —
                // show an "installed → Remove" affordance so the opt-in is
                // reversible in-app.
                approvalHookInstalledBanner
            } else if shouldShowApprovalHookFixSettingsBanner {
                approvalHookFixSettingsBanner
            }
        }

        if !localStartAvailable && displayed.isEmpty {
            // The "turn on Remote Control" half went with the session plane —
            // it pointed at a toggle that could not change the outcome. The
            // local-helper half is still true and still actionable.
            inlineHint(
                icon: "lock.shield",
                text: L10n.sessions.startHelperHint
            )
        } else {
            if displayed.isEmpty {
                inlineHint(
                    icon: "terminal.fill",
                    text: emptyStateText(localStartAvailable: localStartAvailable)
                )
            } else {
                VStack(spacing: 8) {
                    ForEach(displayed) { session in
                        ManagedSessionRow(
                            session: session,
                            deviceNumbers: state.deviceNameNumbers,
                            isSelected: selectedManagedSessionId == session.id,
                            routesLocally: state.shouldRouteSessionLocally(session),
                            isStaleLocal: state.isStaleLocalSession(session),
                            onSelect: {
                                selectedManagedSessionId = (selectedManagedSessionId == session.id)
                                    ? nil : session.id
                            }
                        )
                        if selectedManagedSessionId == session.id {
                            commandBar(for: session)
                        }
                    }
                }
            }
            detectedLocalSessionsSection
            wrappedSessionsSection
        }
    }

    // MARK: - M4.4c: shell integration + wrapped sessions

    /// The UDS verbs the socket-owner helper must advertise for this section to
    /// function — else an OLDER helper would only error on click (review: codex).
    private static let wrappedRequiredMethods: Set<String> = [
        "list_wrapped_sessions", "attach_wrapped_session",
        "shell_integration_status", "shell_integration_install", "shell_integration_uninstall",
    ]

    /// M4.4d: verbs the per-session cloud toggle needs. Deliberately NOT folded
    /// into `wrappedRequiredMethods` — a helper that has M4.4c's five verbs but
    /// not these two should keep its attach list and simply not offer the
    /// toggle, rather than lose the whole section.
    private static let wrappedCloudMethods: Set<String> = [
        "set_wrapped_session_cloud_shared", "wrapped_session_cloud_state",
    ]

    /// Opt-in toggle + attach list for EXTERNALLY-launched claude/codex that the
    /// shell integration wrapped into a CLI-Pulse tmux. Gated (review: codex) on:
    ///   * local fast path usable (helper reachable + local control on),
    ///   * `canHostInAppTerminal` — the whole point is to ATTACH + drive the
    ///     session in the in-app terminal, which is DEVID-only; a MAS build can't
    ///     host it, so wrapping there would be a dead end (hide, don't tease),
    ///   * the socket-owner helper actually advertising the 5 verbs (an older
    ///     helper → hide rather than error on click).
    @ViewBuilder
    private var wrappedSessionsSection: some View {
        if localUIAvailable, state.localHelperReachable, state.localControlEnabled,
           MASSandboxGate.canHostInAppTerminal,
           state.localSupportedMethods.isSuperset(of: Self.wrappedRequiredMethods) {
            VStack(alignment: .leading, spacing: 6) {
                Divider().padding(.vertical, 2)
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(L10n.sessions.wrapTerminalTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                shellIntegrationToggleRow
                let wrapped = state.wrappedSessions
                if !wrapped.isEmpty {
                    ForEach(wrapped, id: \.self) { name in
                        wrappedSessionRow(name)
                    }
                } else if state.shellIntegrationStatus?.installed == true {
                    Text(LocalizedStringKey(L10n.sessions.wrappedEmpty))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var shellIntegrationToggleRow: some View {
        let installed = state.shellIntegrationStatus?.installed ?? false
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: installed ? "checkmark.seal.fill" : "seal")
                .font(.system(size: 12))
                .foregroundStyle(installed ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(installed ? L10n.sessions.shellIntegrationOn : L10n.sessions.shellIntegrationOff)
                    .font(.system(size: 11, weight: .semibold))
                Text(installed
                     ? LocalizedStringKey(L10n.sessions.shellIntegrationOnDetail)
                     : LocalizedStringKey(L10n.sessions.shellIntegrationOffDetail(state.shellIntegrationStatus?.rcFilesWithBlock.first.map { ($0 as NSString).lastPathComponent } ?? "~/.zshrc")))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                Task {
                    if installed { _ = await state.uninstallShellIntegrationViaHelper() }
                    else { _ = await state.installShellIntegrationViaHelper() }
                    await state.refreshWrappedSessionState()
                }
            } label: {
                Text(installed ? L10n.sessions.turnOff : L10n.sessions.turnOn)
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func wrappedSessionRow(_ tmuxName: String) -> some View {
        // Provider from the wrapped session name `clipulse-<provider>-<pid>` —
        // match the EXACT provider prefix, not a substring (review: codex — a
        // stray `-codex-` elsewhere shouldn't misbrand). The shell integration
        // only ever wraps `claude`/`codex`, so any non-codex `clipulse-` name is
        // claude. `clipulse-` is the helper's ShellIntegration.sessionPrefix
        // (hardcoded here — it lives in HelperKit, not the app's CLIPulseCore).
        let provider: String = tmuxName.hasPrefix("clipulse-codex-") ? "codex" : "claude"
        // Same derivation the attach uses, so the row can key cloud state off it
        // before/after attaching without another round-trip.
        let sid = WrappedSessionID.sessionId(forTmuxName: tmuxName)
        let isAttached = state.localManagedSessions.contains { $0.id == sid }
        let isShared = state.wrappedCloudSharedSessionIds.contains(sid)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PulseTheme.providerColor(provider))
                VStack(alignment: .leading, spacing: 2) {
                    Text(ProviderDisplay.defaultLabel(for: provider))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(tmuxName)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                // Section is already gated on canHostInAppTerminal, so Attach is
                // always reachable here.
                Button {
                    Task {
                        if let sid = await state.attachWrappedSessionViaHelper(
                            tmuxName: tmuxName, provider: provider) {
                            // Deterministic session id → same window key on a
                            // re-attach, so a double-tap reuses the singleton window.
                            openWindow(value: TerminalSessionKey(sessionId: sid, provider: provider))
                        }
                        await state.refreshWrappedSessionState()
                    }
                } label: {
                    Label(isAttached ? L10n.sessions.wrappedOpen : L10n.sessions.wrappedAttach, systemImage: "arrow.right.circle")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            // M4.4d: only offer the cloud opt-in once CLI Pulse is actually
            // attached (there's nothing to share otherwise) and only if this
            // helper speaks the verbs.
            //
            // …and only while the session plane exists. This toggle says "read
            // and type from your phone", which is exactly what was retired —
            // and the helper no longer runs the cloud task that would carry it,
            // so flipping it would fail with `CloudShareArm`'s unattached
            // error. A live switch for a withdrawn promise is worse than no
            // switch. Gated on the predicate rather than deleted with the rest
            // of the plane, for the same reason as everything else here.
            if RemoteSessionPlane.isEnabled,
               isAttached, state.localSupportedMethods.isSuperset(of: Self.wrappedCloudMethods) {
                Divider().padding(.leading, 19)
                wrappedCloudShareToggle(sessionId: sid, isShared: isShared)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// M4.4d: the per-session cloud opt-in. This is the consent surface for
    /// shipping an EXTERNAL session's output off the machine, so it says plainly
    /// what happens, defaults to off, and is reversible in one click.
    private func wrappedCloudShareToggle(sessionId: String, isShared: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isShared ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                .font(.system(size: 11))
                .foregroundStyle(isShared ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 2) {
                Text("Show on my phone")
                    .font(.system(size: 10, weight: .medium))
                Text(isShared
                     ? "This session's output is syncing to your account so you can read and type from your phone. It updates every few seconds."
                     : "Off — this session stays on this Mac. Turn on to read and type from your phone.")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { isShared },
                set: { want in
                    Task {
                        await state.setWrappedSessionCloudSharedViaHelper(
                            sessionId: sessionId, shared: want)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
    }

    private func localHelperErrorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.helperFailingTitle)
                        .font(.system(size: 11, weight: .semibold))
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer()
                Button(L10n.sessions.diagnose) { showLocalDiagnostics.toggle() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if showLocalDiagnostics, let diag = state.localDiagnostics {
                localDiagnosticsPanel(diag)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// The row labels and yes/no values are English ON PURPOSE (decided 2026-09-16).
    /// This is a support snapshot — "Share this snapshot when reporting" — and
    /// it is read by whoever debugs the report, next to paths, inode notes and
    /// `NSHomeDirectory`, which have no translation. The localized hint below
    /// (`sessions.diagnostics_inode_hint`) quotes "Socket exists" and "no"
    /// verbatim in every locale; if these labels are ever localized, that key
    /// has to change with them.
    @ViewBuilder
    private func localDiagnosticsPanel(_ diag: LocalSessionControlClient.Diagnostics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().padding(.vertical, 2)
            diagnosticRow(label: "Resolved socket path", value: diag.resolvedSocketPath)
            diagnosticRow(label: "Socket exists",       value: diag.socketExists ? "yes" : "no")
            diagnosticRow(label: "Resolved token path", value: diag.resolvedTokenPath)
            diagnosticRow(label: "Token exists",        value: diag.tokenExists ? "yes" : "no")
            diagnosticRow(label: "Token readable",      value: diag.tokenReadable ? "yes" : "no")
            diagnosticRow(label: "App-group container", value: diag.appGroupContainerPath ?? "<nil>")
            diagnosticRow(label: "NSHomeDirectory",     value: diag.nsHomeDirectory)
            Text(L10n.sessions.diagnosticsInodeHint)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func diagnosticRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label + ":")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 150, alignment: .leading)
            Text(PersonalInfoMask.homeFolder(in: value, hidePersonalInfo: hidePersonalInfo))
                .font(.system(size: 9, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func emptyStateText(localStartAvailable: Bool) -> String {
        localStartAvailable
            ? L10n.sessions.managedEmpty
            : L10n.sessions.managedEmptyNoHelper
    }

    @ViewBuilder
    private var detectedLocalSessionsSection: some View {
        let detected = state.localDetectedSessions
        if !detected.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Divider().padding(.vertical, 2)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(L10n.sessions.detectedTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(detected.count)")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                ForEach(detected, id: \.id) { row in
                    detectedSessionRow(row)
                }
                Text(L10n.sessions.detectedFooter)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
    }

    private func detectedSessionRow(_ row: SessionControlSummary) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.system(size: 11))
                .foregroundStyle(PulseTheme.providerColor(row.provider))
            VStack(alignment: .leading, spacing: 2) {
                // 1.60 (C9): a label an iPhone set is its own name.
                Text(PersonalInfoMask.managedSessionTitle(
                    clientLabel: row.clientLabel, deviceName: nil, provider: row.provider,
                    numbers: state.deviceNameNumbers, hidePersonalInfo: hidePersonalInfo))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text(L10n.status.localized(row.status))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.remote.readOnly)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.10))
                .clipShape(Capsule())
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func errorHint(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(8)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Analytics sessions (existing read-only surface)

    private var analyticsHeader: some View {
        HStack {
            Text(L10n.sessions.title)
                .font(.system(size: 14, weight: .bold))
            Spacer()
            // Count only process-confirmed rows as "running" — JSONL-
            // synthesized rows hardcode `status: "Running"` regardless
            // of whether the process is alive, which previously made
            // the green pill say "3 运行中" even when all three rows
            // were JSONL-only "recent activity". One source of truth
            // (the FreshnessTier classifier) for both the header and
            // the row badges keeps the panel internally consistent.
            let now = state.sessionsClock()
            let runningCount = state.sessions.reduce(0) { acc, s in
                acc + (SessionFreshnessTierClassifier.classify(s, now: now) == .activeProcess ? 1 : 0)
            }
            if runningCount > 0 {
                StatusBadge(text: L10n.sessions.countRunning(runningCount), color: .green)
            }
        }
    }

    /// 1.66: the session notebook takes the list's place once it is on, and
    /// invites the user above the list until it is on or they say "Not now".
    @ViewBuilder
    private var notebookOrList: some View {
        switch SessionNotebookSurface.forTab(
            notebookOn: privacy.sessionNotebook,
            mayReadThisMac: state.mayReadThisMac,
            inviteDismissed: notebookInviteDismissed
        ) {
        case .board:
            SessionWorkbenchView(
                hidePersonalInfo: hidePersonalInfo,
                numbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo),
                usage: state.costUsageScanResult?.sessions ?? [],
                showsCost: state.showCost,
                onOpenWindow: {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: SessionWorkbenchView.windowID)
                }
            )
            // The notebook has only this Mac's Claude Code and Codex sessions;
            // the list also has other Macs' and other tools'.
            let shown = SessionFreshnessTierClassifier.partition(state.sessions, now: state.sessionsClock())
            let count = shown.active.count + shown.recent.count
            if count > 0 {
                DisclosureGroup(isExpanded: $showsListBelowNotebook) {
                    analyticsBody
                        .padding(.top, 6)
                } label: {
                    Text(L10n.sessionNotebook.allSessions(count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
        case .invite:
            SessionNotebookInviteCard(
                onTurnOn: {
                    privacy.sessionNotebook = true
                    notebookInviteDismissed = true
                },
                onNotNow: { notebookInviteDismissed = true }
            )
            analyticsBody
        case .list:
            analyticsBody
        }
    }

    /// After "Not now" no running tool is looked for.
    private var emptyHint: String {
        state.showsLocalScanDeclined ? L10n.localScanConsent.declinedBody : L10n.sessions.emptyHint
    }

    @ViewBuilder
    private var analyticsBody: some View {
        if state.sessions.isEmpty {
            EmptyStateView(
                icon: "terminal",
                title: L10n.sessions.noSessions,
                subtitle: emptyHint
            )
        } else {
            // Split analytics rows into Active and Recent sections by
            // FreshnessTier. Active = process-confirmed (still running)
            // and recent JSONL activity (≤ 5 min). Recent = JSONL
            // activity in the last 30 min that's no longer fresh
            // enough to call active. Older rows are hidden, same as
            // before.
            let now = state.sessionsClock()
            let buckets = SessionFreshnessTierClassifier.partition(
                state.sessions, now: now
            )
            VStack(alignment: .leading, spacing: 12) {
                if !buckets.active.isEmpty {
                    sessionSection(
                        header: L10n.sessions.sectionActive,
                        sessions: buckets.active,
                        now: now
                    )
                }
                if !buckets.recent.isEmpty {
                    sessionSection(
                        header: L10n.sessions.sectionRecent,
                        sessions: buckets.recent,
                        now: now
                    )
                }
                if buckets.active.isEmpty && buckets.recent.isEmpty {
                    EmptyStateView(
                        icon: "terminal",
                        title: L10n.sessions.noSessions,
                        subtitle: emptyHint
                    )
                }
                // v1.58: one line for each badge a row shows.
                if let legend = SessionFreshnessLegend.text(for: state.sessions, now: now) {
                    Text(legend)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func sessionSection(
        header: String,
        sessions: [SessionRecord],
        now: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(header)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("· \(sessions.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            // Once per section, not per row: the numbers rank this Mac's
            // projects over 30 days.
            let numbers = state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo)
            let deviceNumbers = state.deviceNameNumbers
            ForEach(sessions) { session in
                let tier = SessionFreshnessTierClassifier.classify(session, now: now)
                SessionRow(
                    session: session,
                    showCost: state.showCost,
                    projectNumbers: numbers,
                    deviceNumbers: deviceNumbers,
                    freshnessTier: tier
                )
            }
        }
    }

    // MARK: - Command bar

    private func commandBar(for session: RemoteSession) -> some View {
        let localPending = localPendingApproval(for: session)
        let isRunning = session.status.caseInsensitiveCompare("running") == .orderedSame
        let isPending = session.status.caseInsensitiveCompare("pending") == .orderedSame
        let routesLocally = state.shouldRouteSessionLocally(session)
        let isStaleLocal = state.isStaleLocalSession(session)
        let localSendUnsupported = routesLocally && (state.localCapabilities?.sendInput == false)
        // Iter 2B: approval-button visibility per row.
        //
        //   routesLocally + helper supports approvals + structured
        //   pending row exists → render Approve + Reject calling
        //   approveLocalAction. Hidden when no structured pending —
        //   the spec is clear: never light up an inactive button
        //   off PTY text matching, never bind ⌘↩ when there's
        //   nothing to confirm.
        //
        //   routesLocally + helper does NOT advertise approvals →
        //   keep the iter-2A "feature isn't here yet" UX (no
        //   button, hint copy explains).
        //
        //   !routesLocally → existing remote / Supabase Approve
        //   button surface (gated on remote pending).
        let localApprovalsAvailable = routesLocally
            && state.localCapabilities?.approvals == true
        // `!routesLocally` USED to mean "this row streams from Supabase". It
        // does not any more. `remoteSessions` is permanently empty since the
        // session plane was retired, so every row on screen is a LOCAL one
        // synthesised from `localManagedSessions` (see
        // `displayedManagedSessions`), and `shouldRouteSessionLocally` returns
        // false only when `localHelperReachable` / `localControlEnabled` drop.
        //
        // A helper death is the reachable case: `refreshLocalSessionControlState`
        // returns early on a `hello()` failure WITHOUT clearing
        // `localManagedSessions` — the clear lives in the gate-off branch,
        // which is only reached when hello SUCCEEDED. So stale rows keep
        // rendering, and they land here.
        let helperUnreachable = !routesLocally
        // Codex iter6/iter7 finding: while a Claude PermissionRequest
        // is in flight — through EITHER routing path — its PTY shows
        // the native `1. Yes / 2. Yes, allow / 3. No` numbered prompt
        // and any user-typed chars sent to the PTY during that wait
        // window get fed to THAT prompt rather than being interpreted
        // as a new turn (iter5 e2e captured the gibberish exactly).
        //
        // iter6 only locked the local path; iter7 closes the remote
        // half. The remote-routed row's `pending != nil` flag means
        // Claude on the OTHER Mac is parked waiting on the user's
        // decision (delivered via Supabase poll loop in
        // `remote_hook.py`). Until the user clicks the existing
        // remote *Approve* button, sending more input keeps the
        // race window open. Same lockout applies.
        let hasLocalPendingApproval = localApprovalsAvailable && localPending != nil
        // The remote term is gone, not merely false: `pending` reads
        // `state.remotePendingApprovals`, which nothing can fill now.
        let hasPendingApproval = hasLocalPendingApproval
        // PR #18 follow-up: stale same-Mac rows (helper restart) have
        // no PTY in the current helper. Send / Stop / Approve all
        // have to fail closed against this id. Disable inputs in the
        // expanded bar so the user gets a passive "this row is
        // orphaned" UX rather than clicking buttons that no-op.
        let promptDisabled = SessionControlPredicates.promptInputDisabled(
            isRunning: isRunning,
            localSendUnsupported: localSendUnsupported,
            isStaleLocal: isStaleLocal,
            hasPendingApproval: hasPendingApproval,
            helperUnreachable: helperUnreachable
        )
        // Stop gets the same treatment. It used to fall through to
        // `stopRemoteSession` when the row was not local-routed — a no-op
        // since the plane was retired, so the button looked live and did
        // nothing. Disabling it matches the hint the bar already shows.
        let stopDisabled = isStaleLocal || helperUnreachable
        // v1.15 codex review (round 3): pull the latest helper info
        // event for THIS row so we can surface the spawn-failure
        // detail above the showOutput gate. Local-routed rows skip
        // (their info path is the broker, different stream — and the
        // Local Sessions surface here doesn't render kind=='info'
        // payloads from the broker yet, so showing them in this banner
        // would be misleading).
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(
                    promptPlaceholder(
                        provider: session.provider,
                        isRunning: isRunning,
                        localSendUnsupported: localSendUnsupported,
                        hasPendingApproval: hasPendingApproval
                    ),
                    text: $promptText
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .disabled(promptDisabled)
                .onSubmit {
                    guard !promptDisabled else { return }
                    Task { await sendPrompt(for: session) }
                }
                Button(L10n.sessions.send) {
                    Task { await sendPrompt(for: session) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(promptDisabled || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if localApprovalsAvailable, let pendingApproval = localPending {
                    Button(L10n.remote.approve) {
                        Task {
                            await state.approveLocalAction(
                                sessionId: session.id,
                                approvalId: pendingApproval.approvalId,
                                decision: .approve
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(L10n.sessions.approveHelp)
                    Button(L10n.remote.reject) {
                        Task {
                            await state.approveLocalAction(
                                sessionId: session.id,
                                approvalId: pendingApproval.approvalId,
                                decision: .reject
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.sessions.rejectHelp)
                }
            }
            HStack(spacing: 8) {
            }
            HStack(spacing: 8) {
                Text(commandBarHintText(
                    isPending: isPending,
                    routesLocally: routesLocally,
                    localApprovalsAvailable: localApprovalsAvailable,
                    hasLocalPending: localPending != nil,
                    helperUnreachable: helperUnreachable,
                    isStaleLocal: isStaleLocal
                ))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Spacer()
                // P1: the real 1:1 terminal is the primary control surface for
                // a locally-routed managed session. DEVID-only (the in-app
                // terminal can't host inside the MAS sandbox) and only once the
                // session is running (there's a PTY to attach to). Opening is a
                // value-keyed window → per-session singleton; closing detaches
                // (the session keeps running).
                if MASSandboxGate.canHostInAppTerminal, routesLocally, isRunning {
                    Button {
                        openWindow(value: TerminalSessionKey(sessionId: session.id,
                                                             provider: session.provider))
                    } label: {
                        Label(L10n.sessions.openTerminal, systemImage: "terminal")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .help(L10n.sessions.openTerminalHelp)
                }
                Button {
                    if showOutput {
                        // Collapsing — drop the cache so the next reveal
                        // pulls fresh rather than from the previous run's
                        // tail. Local subscription teardown happens in
                        // `.onChange(of: showOutput)` above so toggling is
                        // the single point of truth. (There were two caches;
                        // the Supabase one went with the session plane.)
                        state.localOutputPreview.removeValue(forKey: session.id)
                    }
                    showOutput.toggle()
                } label: {
                    Label(
                        showOutput ? L10n.sessions.hideOutput : L10n.sessions.showOutput,
                        systemImage: showOutput ? "eye.slash" : "eye"
                    )
                    .font(.system(size: 10))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isPending)
                .help(isPending
                      ? L10n.sessions.outputPendingHelp
                      : (showOutput
                         ? L10n.sessions.hideOutputHelp
                         : L10n.sessions.showOutputHelp))
                Button(role: .destructive) {
                    Task {
                        // Codex review on PR #17 second manual verify:
                        // route by **ownership of the session id**,
                        // not by `session.device_id` equality. The
                        // Supabase row carries the HELPER's device_id
                        // which can drift from `selfDeviceId` if the
                        // two paired stores got out of sync — id-based
                        // ownership via `localManagedSessions` is the
                        // reliable signal. `shouldRouteSessionLocally`
                        // checks ownership-by-id first, falls back to
                        // device-id equality for fresh rows the local
                        // list hasn't seen yet.
                        if state.shouldRouteSessionLocally(session) {
                            // Iter 2B: tear down the live stream
                            // BEFORE the helper kills the PTY so we
                            // don't leave a hanging UDS connection
                            // waiting for events that will never come.
                            state.unsubscribeFromLocalEvents(sessionId: session.id)
                            _ = await state.stopLocalSession(sessionId: session.id)
                            state.localOutputPreview.removeValue(forKey: session.id)
                            state.localPendingApprovals.removeValue(forKey: session.id)
                        }
                        if selectedManagedSessionId == session.id {
                            selectedManagedSessionId = nil
                        }
                    }
                } label: {
                    Label(isPending ? L10n.common.cancel : L10n.remote.stop,
                          systemImage: isPending ? "xmark.circle" : "stop.circle")
                        .font(.system(size: 10))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(stopDisabled)
                .help(stopHelpText(
                    isPending: isPending,
                    isStaleLocal: isStaleLocal
                ))
            }

            // v1.15 codex review (round 3): the info-event banner has
            // to live OUTSIDE the showOutput gate, parity with iOS
            // round-2 fix. Otherwise the user has no way to see "spawn
            // failed: codex binary not on PATH" without expanding
            // live output, and on macOS a remote-routed row can drop
            // off the active list before the user thinks to expand it.
            if showOutput {
                outputPanel(for: session)
            }
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        // v1.15 codex review (round 3): one-shot event fetch when the
        // row transitions to a terminal state. Pre-fix the macOS
        // sessions tab only polled events when showOutput=true, so a
        // remote-routed Codex/Gemini spawn failure was invisible
        // unless the user happened to expand live output. `.task(id:
        // session.status)` re-fires whenever the status keying value
        // changes; we only fetch when entering a terminal state and
        // the cache is empty so we don't trample fresh polled data.
    }

    // MARK: - Helpers

    // MARK: - Output panel

    /// P3: demote the lossy stripped preview for sessions that now have the
    /// real 1:1 terminal. The owner's gripe was the garbled live `output_delta`
    /// summary (spinner churn like `Photosynthesizing…`); for any locally-routed
    /// session on a DEVID build the in-app terminal renders that output 1:1, so
    /// we DROP the live animation here and point to "Open Terminal" instead of
    /// regex-fighting the TUI (a scope trap both reviewers flagged). Remote /
    /// non-DEVID sessions — which have no terminal — keep the live preview as
    /// their only window into the session.
    @ViewBuilder
    private func outputPanel(for session: RemoteSession) -> some View {
        if MASSandboxGate.canHostInAppTerminal, state.shouldRouteSessionLocally(session) {
            demotedOutputPeek(for: session)
        } else {
            liveOutputPreview(for: session)
        }
    }

    /// Static, no-animation peek shown in place of the live transcript once the
    /// real terminal exists for this session.
    private func demotedOutputPeek(for session: RemoteSession) -> some View {
        let statusText: String = {
            switch session.status.lowercased() {
            case "running": return L10n.status.running
            case "pending": return L10n.sessions.statusStarting
            case "errored": return L10n.sessions.statusErrored
            case "stopped", "ended": return L10n.sessions.statusStopped
            default: return session.status.capitalized
            }
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(L10n.sessions.liveOutputInTerminal).font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(statusText).font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            Text(L10n.sessions.demotedOutputDetail)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    @ViewBuilder
    private func liveOutputPreview(for session: RemoteSession) -> some View {
        let routesLocally = state.shouldRouteSessionLocally(session)
        // Previews come from the live UDS stream (subscribeToLocalEvents).
        // The Supabase tail that served non-local rows is gone with the
        // session plane; a row that is not local-routed is one whose helper
        // is unreachable, and there is nothing to show for it.
        let localPreviewRaw = state.localOutputPreview[session.id] ?? ""
        // v1.15: route by `session.provider` so Codex / Gemini sessions
        // get their own marker recognition + chrome filter. Pre-v1.15
        // claude-only call sites used `ClaudeConversationPreviewFormatter`
        // directly; the router falls back to claude when the provider
        // string is unknown so legacy rows keep working.
        let providerKey = session.provider
        let transcriptFallback =
            ConversationPreviewRouter.emptyFallback(for: providerKey)
        let transcriptHeader =
            ConversationPreviewRouter.headerLabel(for: providerKey)
        // Both paths funnel through the same provider-aware router so
        // ANSI / CSI / TUI chrome are stripped and the user sees a
        // per-CLI marker rendering whether the row came from local UDS
        // or Supabase. Local previews come from the broker's already-
        // redacted output_delta payloads. IIFE because the outer
        // function is `@ViewBuilder` and an if-else assignment
        // statement would be misinterpreted as a View-producing branch.
        let transcript: String = localPreviewRaw.isEmpty
            ? transcriptFallback
            : ConversationPreviewRouter.format(
                provider: providerKey,
                eventPayloads: [localPreviewRaw]
            )
        // An unreachable helper shows the empty state rather than a stale
        // transcript from before it died.
        let hasContent = routesLocally && !localPreviewRaw.isEmpty
        // Note: round-2 added a kind=='info' banner here, but round-3
        // moved it to the parent `commandBar(for:)` so the banner is
        // visible without expanding Show output. The duplicate copy
        // inside outputPanel was removed — keep ONE banner per card.

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Text(transcriptHeader)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(L10n.sessions.previewDisclaimer)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        if !hasContent {
                            Text(emptyOutputText(routesLocally: routesLocally))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(6)
                        } else {
                            Text(transcript)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(
                                    transcript == transcriptFallback
                                        ? Color.secondary : Color.primary
                                )
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .id("claude-transcript-local-\(localPreviewRaw.count)")
                                .padding(6)
                        }
                    }
                }
                .frame(maxHeight: 200)
                // Byte count is the scroll trigger. The remote arm keyed on
                // the latest Supabase event id — monotonic, so it survived the
                // ring-buffer trimming that had frozen an earlier
                // `events.count` trigger. Both are gone with the tail they
                // read; the local path never had an event-id equivalent and
                // does not need one.
                .onChange(of: localPreviewRaw.count) { _ in
                    withAnimation(.linear(duration: 0.1)) {
                        proxy.scrollTo(
                            "claude-transcript-local-\(localPreviewRaw.count)",
                            anchor: .bottom
                        )
                    }
                }
            }
            .background(Color.black.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }

    @ViewBuilder

    private func sendPrompt(for session: RemoteSession) async {
        let text = promptText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Routing: ownership-by-id first (helper-owned → UDS),
        // device-id equality fallback for rows the local list
        // hasn't caught up to yet. Codex-reviewed: this fixes the
        // same regression class as Stop — `session.device_id` from
        // Supabase can disagree with `selfDeviceId` if the two
        // pairing stores drifted, and a strict device-id check
        // routes helper-owned sessions through Supabase by mistake.
        let routesLocally = state.shouldRouteSessionLocally(session)
        let ok: Bool
        // Not local-routed means the helper is unreachable; there is no
        // transport left. Send is disabled in that state, so this is a
        // defensive guard rather than a reachable path.
        guard routesLocally else { return }
        guard state.localCapabilities?.sendInput == true else { return }
        ok = await state.sendLocalSessionInput(sessionId: session.id, payload: text)
        if ok { promptText = "" }
    }

    private func promptPlaceholder(
        provider: String,
        isRunning: Bool,
        localSendUnsupported: Bool,
        hasPendingApproval: Bool
    ) -> String {
        if !isRunning { return L10n.sessions.placeholderWaiting }
        if localSendUnsupported {
            return L10n.sessions.placeholderSendUnsupported
        }
        if hasPendingApproval {
            // Codex iter6/iter7 lockout. Resolve the pending request
            // (Approve or Reject) before sending more — keystrokes
            // during Claude's PTY-side `1. Yes …` numbered prompt
            // would be interpreted as a reply to that prompt, not as
            // a new turn ("1Yes"-style gibberish). Same lockout
            // applies to local-routed AND remote-routed rows: in
            // both, Claude is parked waiting on a permission
            // decision and its PTY shows the native prompt.
            return L10n.sessions.placeholderResolveApproval
        }
        // v1.15 round-5: provider-aware placeholder. Pre-fix this
        // hardcoded "Prompt for Claude…" for every row regardless
        // of the actual session's provider — confusing when the
        // user just spawned Codex / Gemini.
        return L10n.sessions.placeholderPromptFor(ProviderDisplay.displayName(for: provider))
    }

    /// Status-line text under the prompt input. Branches on:
    ///   * pending: the session hasn't started yet (helper hasn't
    ///     consumed the start command).
    ///   * Iter 2B: local-routed row + local approvals capability +
    ///     a structured pending exists → show ⌘↩ hint for Approve.
    ///   * local-routed row + capability but no pending → "no
    ///     active approval; ⌘↩ inactive" so the user knows the
    ///     button absence is correct, not a bug.
    ///   * local-routed row + helper does NOT advertise approvals →
    ///     keep the iter-2A "next iteration" copy.
    ///   * remote-routed rows → existing ⌘↩ approve hint.
    /// Tooltip for the Stop / Cancel button. The stale-row case
    /// matters for UX: if we just gave a generic "Stop the running
    /// Claude session" hint while the button is disabled, the user
    /// would have no idea why clicking does nothing.
    private func stopHelpText(isPending: Bool, isStaleLocal: Bool) -> String {
        if isStaleLocal {
            return L10n.sessions.stopHelpStale
        }
        if isPending {
            return L10n.sessions.stopHelpPending
        }
        return L10n.sessions.stopHelpRunning
    }

    private func commandBarHintText(
        isPending: Bool,
        routesLocally: Bool,
        localApprovalsAvailable: Bool,
        hasLocalPending: Bool,
        helperUnreachable: Bool,
        isStaleLocal: Bool = false
    ) -> String {
        if isStaleLocal {
            return L10n.sessions.hintStale
        }
        if isPending {
            return L10n.sessions.hintPending
        }
        if localApprovalsAvailable {
            // Distinguish "no structured pending" from a generic
            // "no approval" so the user understands that PTY chat
            // text like `1. Yes, continue` is not a permission
            // request — Approve / Reject only render for real
            // Claude PermissionRequest hook events. PR #18 explicit
            // invariant: never parse PTY text to derive an
            // approval gate (would re-open the security hole this
            // iteration closed).
            //
            // Codex iter6/iter7: when a structured pending exists,
            // Send is disabled so the "Enter to send" prefix would
            // be misleading — surface the lockout instead.
            return hasLocalPending
                ? L10n.sessions.hintResolveApproval
                : L10n.sessions.hintNoPendingApproval
        }
        if routesLocally {
            // Local-routed but helper doesn't advertise the
            // approvals capability — older daemon, transport
            // missing broker / registry, etc.
            return L10n.sessions.hintApprovalsNotAdvertised
        }
        if helperUnreachable {
            // This used to offer "Enter to send · ⌘↩ to approve pending" —
            // two actions that cannot work when the helper is the thing that
            // is down. Say what is true, and what fixes it.
            return L10n.sessions.hintHelperUnreachable
        }
        return L10n.sessions.hintEnterToSend
    }

    /// Empty-state copy for the output panel.
    ///
    /// The non-local branch used to read "Remote Control is off — output won't
    /// stream", which sent the user to a switch that could not fix it: a row
    /// only stops routing locally when the HELPER stops answering, and Remote
    /// Control now gates machine controls alone.
    private func emptyOutputText(routesLocally: Bool) -> String {
        if routesLocally {
            return state.localCapabilities?.subscribeEvents == true
                ? L10n.sessions.outputEmpty
                : L10n.sessions.outputStreamingUnsupported
        }
        return L10n.sessions.outputHelperUnreachable
    }



    /// Iter 2B: structured local pending approval bound to this
    /// row's session id. Always nil for remote-routed rows. The
    /// macOS UI ONLY renders Approve / Reject when this returns
    /// non-nil — never on PTY output text. Pinned by tests in
    /// SessionControlIter2BTests.
    private func localPendingApproval(for session: RemoteSession) -> PendingApproval? {
        state.localPendingApprovals[session.id]?.first
    }


    /// Pick the most recently online Mac with the helper installed.
    /// iter 1 only spawns Claude on macOS helpers; the desktop-track
    /// Tauri helper will plug into the same RPC later.

    private func openManagedClaudeSession(provider: String = "claude") async {
        // Decision tree (Codex-reviewed twice):
        //   1. Local fast path available → UDS start. The local
        //      transport ALWAYS targets THIS Mac; `targetDevice
        //      ForStart` (which auto-picks the most recently-online
        //      paired Mac from Supabase) is irrelevant for local
        //      start — and *checking it* is what regressed start
        //      routing in the previous commit. Same-class bug as
        //      Stop: `state.isSelfDevice(<cross-device target>.id)`
        //      did strict device-id equality and silently failed
        //      when the helper's recorded `device_id` (from
        //      `~/.cli-pulse-helper.json`) and the macOS app's
        //      `helper_config.deviceId` (from app-group
        //      UserDefaults) drifted, even though the helper is
        //      reachable + gate is on.
        //   2. Else, if Remote Control is on AND a target exists
        //      → Supabase start.
        //   3. Else: nothing (Open button shouldn't have been
        //      visible).
        //
        // v1.16 hotfix — start-race recovery: cold-launch click can
        // reach this function before the first refreshLocalSessionControl
        // State tick has set localHelperReachable / localControlEnabled.
        // canStartLocalManagedSession reads false even though the helper
        // is in fact running, and we silently fall to the Supabase queue
        // (cross-cloud round-trip, defeats the "local fast path" promise).
        //
        // Strategy: when the user is paired (selfDeviceId set), ATTEMPT
        // the local UDS start directly. It returns within ~1 s if the
        // helper is up, or fails fast with a typed error if it's down.
        // Much better than blocking on the full refreshLocalSessionControl
        // State probe (hello + status + list_sessions = up to 25 s when
        // the helper is unreachable on flaky networks). On success, kick
        // a background refresh so the rest of the UI hydrates from the
        // now-confirmed-good helper. On failure, fall through to the
        // remote-queue path so the user still gets a session.
        var newSessionId: String? = nil
        let label = ProviderDisplay.localStartClientLabel(for: provider)

        if state.selfDeviceId != nil {
            switch await state.requestLocalClaudeSessionStart(
                provider: provider,
                clientLabel: label
            ) {
            case .started(let sid):
                newSessionId = sid
                Task { await state.refreshLocalSessionControlState() }
            case .blocked:
                // v1.34 R1d: hard-blocked by the OAuth-floor safety gate. Do NOT
                // fall through to the remote path — it could target this same
                // stale helper, defeating the opt-in block. The localHelperError
                // banner already explains why.
                return
            case .failed:
                break  // helper down / error → try the remote fallback below
            }
        }

        // The Supabase queue that used to catch a failed local start is gone.
        // Its own comment justified it as "so the user still gets a session",
        // which reads like removing it strands people. It does not: the
        // reachable failure return in `requestLocalClaudeSessionStart` sets
        // `localHelperError` (LocalSessionControlState.swift:605), and the
        // banner above renders that. The one silent return sits behind
        // `guard allowsLiveCollection`, which is TRUE on the production
        // channel — false only for `qa` / `unknown`.
        if let id = newSessionId {
            selectedManagedSessionId = id
            promptText = ""
        }
    }



    @MainActor



    /// True when this Mac has a paired helper but its UDS socket
    /// can't be reached. Drives the helper-not-running banner.
    /// The local transport always targets THIS Mac, so the banner
    /// availability never required a cross-device target — the picker that
    /// chose one belonged to the remote-start path and went with it.
    /// (Codex review on PR #17 caught the original coupling.)
    private var shouldShowHelperNotRunningBanner: Bool {
        guard state.selfDeviceId != nil else { return false }
        return !state.localHelperReachable
    }

    /// Local UI is for THIS Mac. Available whenever the user has a
    /// paired helper, regardless of whether `state.devices` (the
    /// Supabase-backed list) is fresh enough to surface a target.
    private var localUIAvailable: Bool {
        state.selfDeviceId != nil
    }

    private func inlineHint(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Phase 3 Iter 1 banner + local-fast-path toggle

    private var helperNotRunningBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "bolt.slash.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.helperNotRunningTitle)
                        .font(.system(size: 11, weight: .semibold))
                    // Was: "…falls back to the slower remote path until the
                    // helper is started." There is no remote path — the
                    // Supabase session plane is retired, and while this banner
                    // is up Send and Stop are DISABLED and New is absent. So
                    // control is gone, not slower, and "falls back … until"
                    // told the user to wait out a degradation that never
                    // resolves. That made it worse than the siblings fixed in
                    // #508: it actively suppressed the one action that works.
                    Text(L10n.sessions.helperNotRunningDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(L10n.sessions.diagnose) { showLocalDiagnostics.toggle() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(L10n.sessions.openHelperSetup) {
                    state.selectedTab = .settings
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.sessions.openHelperSetupHelp)
            }
            // Codex review on PR #17 manual verification: when the
            // helper IS running per terminal but the app sees ENOENT,
            // surfacing the resolved paths inline lets the user (and
            // Codex on review) ground the issue in concrete data
            // without capturing Xcode logs.
            if showLocalDiagnostics, let diag = state.localDiagnostics {
                localDiagnosticsPanel(diag)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// v1.34 R1d: shown when the helper owning the managed-session socket is
    /// below the Claude-OAuth-injection floor (1.20.0). Managed `claude` would
    /// run on the Claude API instead of the user's Max/Pro plan. Warn-by-default
    /// (the Claude button stays usable unless the user opted into the strict
    /// block in Privacy settings).
    private var claudeOAuthFloorWarningBanner: some View {
        let shown = state.localHelperVersion.isEmpty
            ? L10n.sessions.helperOldVersion : "v\(state.localHelperVersion)"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.oauthFloorTitle)
                        .font(.system(size: 11, weight: .semibold))
                    Text(L10n.sessions.oauthFloorDetail(shown, LocalSessionControlClient.oauthInjectionHelperFloor))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(L10n.sessions.updateHelper) {
                    state.selectedTab = .settings
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.sessions.updateHelperHelp)
            }
        }
        .padding(10)
        .background(Color.red.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// Common gate shared by both approval-hook banner variants.
    /// Without these guards the banner is meaningless (helper not
    /// reachable, gate off, or helper doesn't support approvals
    /// at all → no point asking the user to wire a hook for a
    /// feature they can't use).
    private var approvalHookBannerBaseGate: Bool {
        guard state.localHelperReachable, state.localControlEnabled else { return false }
        return state.localCapabilities?.approvals == true
    }

    /// Pre-iter10 this banner showed "Approval hook not wired"
    /// whenever `~/.claude/settings.json` was missing or didn't
    /// contain our PermissionRequest hook entry. iter10 retired
    /// the global hook install entirely — managed sessions inject
    /// the hook inline at spawn time via `claude --settings <json>`,
    /// and terminal-launched Claude is intentionally NOT
    /// instrumented. So `notWired` / `settingsMissing` are the
    /// EXPECTED happy-path state and surfacing a banner is
    /// actively misleading.
    ///
    /// Codex P2④ review fix: banner is suppressed for the
    /// happy-path states. The detector still runs (we keep
    /// `parseError` surfacing for malformed-settings-fix UX) and
    /// the existing `wired` / `notWired` enum stays compatible,
    /// but the install banner is never shown anymore. The
    /// stale-cleanup banner below replaces it for the narrow
    /// case where a user has a leftover hook from a pre-iter10
    /// CLI Pulse install (those entries no longer trigger the
    /// hook on managed sessions but DO break terminal-launched
    /// Claude — the fail-closed deny path in HookAdapter).
    /// M1c: RE-ENABLED (owner-approved reversal of the iter10 disable). External
    /// approve/deny needs the global ~/.claude/settings.json hook, so nudge the
    /// user to install it when it's NOT wired (or the file's missing). `.wired`
    /// (both events + our marker) is the desired state → no banner.
    private var shouldShowApprovalHookInstallBanner: Bool {
        guard approvalHookBannerBaseGate else { return false }
        switch state.claudeApprovalHookStatus {
        case .notWired, .settingsMissing:
            return true
        case .wired, .parseError, .none:
            return false
        }
    }

    /// M1c: when the hook IS wired (`.wired` — the desired state), surface a
    /// subtle "installed → Remove" affordance so the opt-in is reversible in-app
    /// (the reversible other half). Replaces the retired iter10 "stale cleanup"
    /// banner, whose premise (a wired hook is stale) is reversed now that the
    /// global install is the intended external-approve/deny path.
    private var shouldShowApprovalHookInstalledBanner: Bool {
        guard approvalHookBannerBaseGate else { return false }
        if case .wired = state.claudeApprovalHookStatus { return true }
        return false
    }

    /// "Settings malformed" fix-it banner — shown when the
    /// detector couldn't parse `~/.claude/settings.json`. Distinct
    /// from the install banner because:
    ///   1. the install path itself refuses to overwrite
    ///      malformed JSON (raises `ValueError`), so offering a
    ///      `Copy command` install button would just lead the
    ///      user into an error
    ///   2. malformed settings.json blocks approvals AND most
    ///      other Claude Code settings (permissions, model, etc.),
    ///      so it's worth surfacing prominently
    ///
    /// Codex review on 7528084 caught the original mistake — pre-
    /// fix, parseError was silently hidden and the user had no
    /// in-app signal that anything was wrong.
    private var shouldShowApprovalHookFixSettingsBanner: Bool {
        guard approvalHookBannerBaseGate else { return false }
        if case .parseError = state.claudeApprovalHookStatus {
            return true
        }
        return false
    }

    /// "Settings malformed" fix-it banner. Shown when the detector
    /// returned `.parseError`. Does NOT offer the install button —
    /// running the install on malformed JSON would just raise
    /// `ValueError` upstream, so we tell the user to repair the
    /// file by hand first. The detector's parse problem (e.g.
    /// settings.json is not valid JSON), rendered in the UI language,
    /// gives the user enough to find + fix the issue.
    private var approvalHookFixSettingsBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.hookParseErrorTitle)
                        .font(.system(size: 11, weight: .semibold))
                    if let problem = approvalHookParseProblem {
                        Text(PersonalInfoMask.homeFolder(
                            in: problem.localizedText, hidePersonalInfo: hidePersonalInfo))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        // The system's own read-failure text, kept but secondary.
                        if let detail = problem.technicalDetail {
                            Text(PersonalInfoMask.homeFolder(in: detail, hidePersonalInfo: hidePersonalInfo))
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    Text(L10n.sessions.hookParseErrorDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// Phase 4D iter12 (Codex P2⑤): cleanup banner shown when a
    /// pre-iter10 CLI Pulse install left a global PermissionRequest
    /// hook in `~/.claude/settings.json`. After iter10 the hook is
    /// injected at managed-session spawn time only — a leftover
    /// global entry will keep firing for terminal-launched Claude
    /// and the iter10 fail-closed adapter will deny every tool
    /// call with a diagnostic message. Bad UX. The banner gives
    /// the user a copy-paste command that surgically removes the
    /// stale entry.
    private var approvalHookInstalledBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.hookInstalledTitle)
                        .font(.system(size: 11, weight: .semibold))
                    // "or from your phone" removed with the session plane.
                    // The LOCAL half is untouched and still true:
                    // `localApprovalsAvailable` is `routesLocally &&
                    // localCapabilities?.approvals`, which never consulted
                    // remote control — so approving on this Mac still works,
                    // and terminal Claude is not left blocking on nobody.
                    Text(L10n.sessions.hookInstalledDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Show the INSTALL result here — after a successful install
                    // the detector flips to .wired and THIS installed banner is
                    // what remains on screen (review: codex).
                    if let lastInstall = lastInstallHookResult {
                        Text(L10n.sessions.hookInstallOutcome(
                            action: lastInstall.action,
                            settingsPath: PersonalInfoMask.homeFolder(
                                in: lastInstall.settingsPath, hidePersonalInfo: hidePersonalInfo)))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                Button(L10n.sessions.hookRemove) {
                    Task { await uninstallClaudeHookFromBanner() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(installHookInFlight)
                .help(L10n.sessions.hookRemoveHelp)
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// The detector's `.parseError(...)` problem, or nil for any other state
    /// (the surrounding view only renders the banner when the case matches,
    /// but the accessor is defensive).
    private var approvalHookParseProblem: ClaudeHookDetector.ParseProblem? {
        if case .parseError(let problem) = state.claudeApprovalHookStatus {
            return problem
        }
        return nil
    }

    /// One-time setup nudge: helper supports approvals, but
    /// `~/.claude/settings.json` isn't routing PermissionRequest
    /// events through it. Phase 4 helper-bundling: the primary
    /// affordance is now a one-click "Install hook" button that
    /// asks the helper to write the file (it has filesystem
    /// access; the sandboxed app does not). The legacy "Copy
    /// command" path stays available as a fallback for users
    /// running an older / manually-launched helper that doesn't
    /// support the `install_claude_hook` UDS method (capability
    /// flag missing OR the call returns
    /// `not_implemented` / `bundled_binary_missing`).
    private var approvalHookNotWiredBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 12))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.sessions.hookInstallTitle)
                        .font(.system(size: 11, weight: .semibold))
                    // The sibling banner 60 lines up (the INSTALLED variant)
                    // already dropped "or from your phone" and carries the
                    // receipt. This one — the variant that PITCHES the feature
                    // and owns the CTA — was missed, so the false promise
                    // showed exactly while the user was deciding, then flipped
                    // to honest copy the moment they installed. One predicate,
                    // two call sites, only one fixed.
                    Text(L10n.sessions.hookInstallDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Show the REMOVE result here — after a successful uninstall
                    // the detector flips to .notWired and THIS install banner is
                    // what remains on screen (review: codex).
                    if let lastUninstall = lastUninstallHookResult {
                        Text(L10n.sessions.hookUninstallOutcome(
                            action: lastUninstall.action, removed: lastUninstall.removed,
                            settingsPath: PersonalInfoMask.homeFolder(
                                in: lastUninstall.settingsPath, hidePersonalInfo: hidePersonalInfo)))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                VStack(spacing: 4) {
                    Button(L10n.sessions.hookInstall) {
                        Task { await installClaudeHookFromBanner() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(installHookInFlight)
                    .help(L10n.sessions.hookInstallHelp)
                    Button(L10n.sessions.hookCopyCommand) {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(
                            ClaudeHookDetector.installCommandTemplate,
                            forType: .string
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.sessions.hookCopyCommandHelp)
                }
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @MainActor
    private func installClaudeHookFromBanner() async {
        installHookInFlight = true
        defer { installHookInFlight = false }
        let result = await state.installClaudeHookViaHelper()
        if let result {
            lastInstallHookResult = result
            // Force-refresh the detector status so the banner
            // disappears immediately — without this the user
            // would see the green-checked confirmation but the
            // banner would stay until the next polling tick of
            // `claudeApprovalHookStatus`.
            await state.refreshClaudeApprovalHookStatus()
        }
    }

    @MainActor
    private func uninstallClaudeHookFromBanner() async {
        installHookInFlight = true
        defer { installHookInFlight = false }
        let result = await state.uninstallClaudeHookViaHelper()
        if let result {
            lastUninstallHookResult = result
            // Flip the detector immediately so the "installed" banner clears.
            await state.refreshClaudeApprovalHookStatus()
        }
    }

    private var localFastPathToggle: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "bolt.circle")
                .font(.system(size: 12))
                .foregroundStyle(state.localControlEnabled ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.sessions.localFastPathTitle)
                    .font(.system(size: 11, weight: .semibold))
                Text(state.localControlEnabled
                     ? L10n.sessions.localFastPathOnDetail
                     : L10n.sessions.localFastPathOffDetail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            // Titled for VoiceOver; `.labelsHidden()` hides the title from
            // sight only, since the Text above already shows it.
            Toggle(L10n.sessions.localFastPathTitle, isOn: Binding(
                get: { state.localControlEnabled },
                set: { newValue in
                    Task { await state.setLocalControlEnabled(newValue) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Managed session row

private struct ManagedSessionRow: View {
    let session: RemoteSession
    /// 1.60 (C9): the account's devices, numbered for "Device N".
    let deviceNumbers: DeviceNameNumbers
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    let isSelected: Bool
    /// True when the row's actions (prompt/stop) route through the
    /// local UDS path rather than Supabase. Drives the "Local"
    /// badge so the user can see at a glance which transport they
    /// will hit. (Codex review on PR #17 manual verification.)
    let routesLocally: Bool
    /// PR #18 follow-up (Codex iter4 manual test): same-Mac row
    /// whose original helper process is no longer alive. Drives a
    /// neutral "helper restarted · not controllable" pill instead
    /// of the green "Local" pill, and the expanded command bar
    /// disables Send / Stop / Approve so the user doesn't keep
    /// clicking buttons that have to fail closed.
    let isStaleLocal: Bool
    let onSelect: () -> Void

    /// Display label, with the duplicate-name workaround for
    /// helper-spawned sessions whose `client_label` and
    /// `device_name` are both "CLI Pulse Helper". Codex flagged
    /// the previous "CLI Pulse Helper · CLI Pulse Helper" rendering
    /// as confusing. The labels this app sends itself ("Local Claude
    /// session", "in-app-terminal") are translated there too.
    private var displayLabel: String {
        PersonalInfoMask.managedSessionTitle(
            clientLabel: session.client_label,
            deviceName: session.device_name,
            deviceID: session.device_id,
            provider: session.provider,
            numbers: deviceNumbers,
            hidePersonalInfo: hidePersonalInfo)
    }

    private var showSecondaryDevice: Bool {
        let label = session.client_label?.trimmingCharacters(in: .whitespaces) ?? ""
        let device = session.device_name?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !device.isEmpty else { return false }
        return label.caseInsensitiveCompare(device) != .orderedSame
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                // v1.15 round-4: per-provider glyph + tint. Pre-fix
                // every row got the orange Claude brain icon even for
                // Codex/Gemini.
                Image(systemName: ProviderDisplay.iconSymbol(for: session.provider))
                    .font(.system(size: 11))
                    .foregroundStyle(ProviderDisplay.color(for: session.provider))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(displayLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        if showSecondaryDevice, let device = PersonalInfoMask.deviceName(
                            session.device_name, id: session.device_id, numbers: deviceNumbers,
                            hidePersonalInfo: hidePersonalInfo) {
                            Text("·").foregroundStyle(.tertiary).font(.system(size: 11))
                            Text(device).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        // Transport badge — at-a-glance which path
                        // row actions use. Removes the "I don't
                        // know which row is local-controllable"
                        // confusion Codex flagged.
                        if routesLocally {
                            transportBadge(text: L10n.sessions.transportLocal, color: .green)
                                .help(L10n.sessions.transportLocalHelp)
                        } else if isStaleLocal {
                            // Stale row: helper restarted, no PTY
                            // for this id. Neutral grey pill plus
                            // a hover-tooltip explaining what
                            // happened — the user shouldn't think
                            // this is normal "running" state.
                            transportBadge(text: L10n.sessions.transportHelperRestarted, color: .secondary)
                                .help(L10n.sessions.transportStaleHelp)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(L10n.status.localized(session.status))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(statusColor)
                        // Affordance hint so the chevron isn't the
                        // only indication that a row expands into
                        // controls. Stale rows replace the affordance
                        // with an explanatory subtitle.
                        if !isSelected {
                            if isStaleLocal {
                                Text(L10n.sessions.rowNotControllable)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            } else {
                                Text(L10n.sessions.rowTapToControl)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                Spacer()
                Image(systemName: isSelected ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(8)
            .background(isSelected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func transportBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
    }

    private var statusColor: Color {
        switch session.status {
        case "running": return .green
        case "pending": return .yellow
        case "stopped": return .secondary
        case "errored": return .red
        default: return .secondary
        }
    }
}

// MARK: - Analytics session row (unchanged from prior iter)

struct SessionRow: View {
    let session: SessionRecord
    let showCost: Bool
    /// v1.58 (P1-6): the numbers "Project N" gives the projects this Mac's
    /// Projects lists (`AppState.projectNameNumbers`), so a row reads
    /// "Project 2" where Projects does.
    let projectNumbers: ProjectNameNumbers
    /// 1.60 (C9): the account's devices, numbered for "Device N".
    let deviceNumbers: DeviceNameNumbers
    /// Optional tier badge — Active vs Recent split passes its
    /// classifier result so the user can see whether the row is
    /// process-confirmed ("running") vs JSONL-only ("recent
    /// activity" / "recent"). Optional so older callers don't need
    /// to pass it; renders nothing when nil.
    let freshnessTier: FreshnessTier?
    /// With it on, the row's title and project are masked
    /// (`PersonalInfoMask.sessionTitle`, `sessionProject`).
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    init(
        session: SessionRecord, showCost: Bool, projectNumbers: ProjectNameNumbers,
        deviceNumbers: DeviceNameNumbers, freshnessTier: FreshnessTier? = nil
    ) {
        self.session = session
        self.showCost = showCost
        self.projectNumbers = projectNumbers
        self.deviceNumbers = deviceNumbers
        self.freshnessTier = freshnessTier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: session.providerKind?.iconName ?? "terminal")
                    .font(.system(size: 10))
                    .foregroundStyle(PulseTheme.providerColor(session.provider))

                Text(PersonalInfoMask.sessionTitle(
                    session, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)

                Spacer()

                // One badge per row, not two — the previous shape
                // showed both the helper-uploaded "running" status
                // pill AND a freshness tier chip, which over-claimed
                // process-running for JSONL-only rows.
                //
                //   * activeProcess    → green "running" status pill
                //                       (process is genuinely confirmed
                //                       by helper ps scan; freshness
                //                       chip would be redundant)
                //   * activeJsonl /
                //     recentJsonl      → blue / gray freshness chip
                //                       only — drop the status pill
                //                       so we don't claim "running"
                //                       when we only have JSONL mtime.
                //   * tier == nil      → legacy callers (iPad list,
                //                       cloud-only rows) keep the
                //                       original status pill behavior.
                if let tier = freshnessTier, tier.isVisible {
                    if tier == .activeProcess {
                        StatusBadge(
                            text: L10n.status.localized(session.status),
                            color: PulseTheme.statusColor(session.status)
                        )
                    } else {
                        StatusBadge(text: tier.badge, color: tierColor(tier))
                    }
                } else {
                    StatusBadge(
                        text: L10n.status.localized(session.status),
                        color: PulseTheme.statusColor(session.status)
                    )
                }
            }

            // A row with no figures to show (a scan row's are its runtime)
            // keeps its time on the details line, not on a line of its own.
            let showsFigures = !session.hasProcessHeuristicMetrics || session.error_count > 0

            // Details. A scan row's title already names its provider and
            // project ("Codex · cli-pulse-ios"), so the line keeps only the
            // device; no row shows a producer's placeholder project.
            HStack(spacing: 12) {
                if !session.titleNamesProviderAndProject {
                    Label(session.provider, systemImage: "cpu")
                    if let project = PersonalInfoMask.sessionProject(
                        session, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo) {
                        Label(project, systemImage: "folder")
                    }
                }
                if let device = PersonalInfoMask.deviceName(
                    session.device_name, numbers: deviceNumbers, hidePersonalInfo: hidePersonalInfo) {
                    Label(device, systemImage: "desktopcomputer")
                }
                if !showsFigures {
                    Spacer(minLength: 8)
                    lastActive
                }
            }
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .lineLimit(1)

            // Metrics. Process-scan rows (`local-` and `proc-`) have
            // heuristic-derived metrics (total_usage / cost / requests
            // are all functions of elapsed_seconds and CPU), so showing
            // "640 requests" next to an 8-hour Claude.app is misleading.
            // Hide the entire trio for those rows; the row label and
            // green "running" badge already convey "this is alive."
            // JSONL-synthesized + cloud rows show metrics as before.
            if showsFigures {
                HStack(spacing: 16) {
                    if !session.hasProcessHeuristicMetrics {
                        metricItem(label: L10n.detail.usage, value: CostFormatter.formatUsage(session.total_usage))
                        if showCost {
                            metricItem(label: L10n.detail.cost, value: CostFormatter.format(session.estimated_cost), color: .green)
                        }
                        if session.hasMeaningfulRequestCount {
                            metricItem(label: L10n.detail.requests, value: "\(session.requests)")
                        }
                    }
                    if session.error_count > 0 {
                        metricItem(label: L10n.detail.errors, value: "\(session.error_count)", color: .red)
                    }
                    Spacer()
                    lastActive
                }
            }
        }
        .padding(8)
        .background(PulseTheme.cardBackground.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(
                    session.status.caseInsensitiveCompare("failed") == .orderedSame ? Color.red.opacity(0.3) :
                    PulseTheme.providerColor(session.provider).opacity(0.15),
                    lineWidth: 1
                )
        )
    }

    private var lastActive: some View {
        Text(RelativeTime.format(session.last_active_at))
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
    }

    private func metricItem(label: String, value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    /// Confidence badge color: green for process-confirmed, blue for
    /// recent JSONL activity, gray for older Recent rows.
    private func tierColor(_ tier: FreshnessTier) -> Color {
        switch tier {
        case .activeProcess: return .green
        case .activeJsonl:   return .blue
        case .recentJsonl:   return .secondary
        case .hidden:        return .clear
        }
    }
}


/// 1.66: the session notebook's own window (`SessionWorkbenchView.windowID`).
/// It shows the workbench under the same rule as the Sessions tab; while the
/// notebook is off it offers the invitation again, and while CLI Pulse may not
/// read this Mac it says so.
struct SessionNotebookWindowContent: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var privacy = PrivacySettings.shared
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false
    @AppStorage(SessionNotebookInviteCard.dismissedKey) private var inviteDismissed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SessionNotebookWindow {
            if !state.mayReadThisMac {
                EmptyStateView(
                    icon: "note.text",
                    title: L10n.sessionNotebook.title,
                    subtitle: L10n.sessionNotebook.settingsNeedsScan
                )
            } else if privacy.sessionNotebook {
                SessionWorkbenchView(
                    hidePersonalInfo: hidePersonalInfo,
                    numbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo),
                    usage: state.costUsageScanResult?.sessions ?? [],
                    showsCost: state.showCost
                )
            } else {
                SessionNotebookInviteCard(
                    onTurnOn: {
                        privacy.sessionNotebook = true
                        inviteDismissed = true
                    },
                    onNotNow: {
                        inviteDismissed = true
                        dismiss()
                    }
                )
            }
        }
    }
}
