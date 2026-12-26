import SwiftUI
import AppKit
import ServiceManagement
import CLIPulseCore
import os.log

private let logger = Logger(subsystem: "com.clipulse.bar", category: "AppLifecycle")

// The QA build (`Debug QA`) starts at `CLIPulseQAEntryPoint`
// (QASnapshotRenderer.swift), which calls `CLIPulseBarApp.main()` unless it
// was launched to render the views offscreen. Every other build starts here.
#if !CLIPULSE_QA_RENDER
@main
#endif
struct CLIPulseBarApp: App {
    @StateObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    /// Keeps the LSUIElement menu-bar app out of App Nap so the background
    /// refresh timer keeps firing and the run loop isn't throttled into
    /// false-positive Sentry app-hang reports. Held for the app's lifetime.
    private let backgroundActivity = BackgroundActivityAssertion()

    /// v1.45 anonymous install telemetry. Nil whenever the runtime forbids
    /// telemetry, so a QA or quarantine build simply has no sender.
    private let anonymousTelemetry: AnonymousTelemetryCoordinator?

    /// v1.49: whether THIS launch is a brand-new install that has never been
    /// shown where the app lives. Computed once in `init` because the signal it
    /// reads is destroyed by the app's own first writes — see the comment there.
    private let firstRunWelcome: Bool

    init() {
        let runtimeEnvironment = CLIPulseRuntimeEnvironment.current
        runtimeEnvironment.preconditionSafeLaunch()

        // W1-A: on the unsandboxed Developer-ID build, migrate per-app-container
        // UserDefaults (provider configs, onboarding flag, display prefs,
        // language override) from the old sandbox container to the real home
        // BEFORE AppState is constructed — AppState.init() reads
        // UserDefaults.standard immediately (loadProviderConfigs + legacy token
        // migration). @StateObject defers AppState() to first body render, but
        // assign it explicitly here AFTER the migration so the
        // migration-before-read ordering is obvious and robust against future
        // edits. No-op on sandboxed (MAS) builds and after the first DEVID run.
        if runtimeEnvironment.capabilities.allowsUnsandboxedMigration {
            UnsandboxedDataMigration.runIfNeeded()
        }

        // v1.49 first-run visibility. This exact position is load-bearing in
        // BOTH directions, so neither line below may be reordered casually.
        //
        // AFTER the migration above: `FirstRunPresentation` recognises a new
        // install by the ABSENCE of any app-owned preference. Before the
        // migration a Mac App Store -> Developer ID mover still has an empty
        // destination domain and would be misread as brand-new, greeted with a
        // "here is where the app lives" window they do not need. (The migration
        // writes its own done-flag unconditionally, which is why that one key is
        // excluded — see `FirstRunPresentation.ignoredKeys`.)
        //
        // BEFORE `AppState` and the telemetry coordinator: both write app-owned
        // defaults almost immediately — `UserDefaultsAnonymousTelemetryStore.init`
        // sets `privacy.anonymousTelemetryEnabled`. Reading after them would see
        // the app's own footprints, conclude every install was an upgrade, and
        // the window would never appear for anyone. Silently. Which is precisely
        // the class of defect this release exists to stop repeating.
        //
        // Quarantine builds are excluded: an unrecognised bundle identity must
        // not open a window on a real user's screen.
        let firstRunWelcome = runtimeEnvironment.isLaunchSafe
            && FirstRunPresentation.evaluateAndRecordLaunch(
                appVersion: (Bundle.main.infoDictionary?[
                    "CFBundleShortVersionString"
                ] as? String) ?? ""
            )
        self.firstRunWelcome = firstRunWelcome

        // 1.59 (59-16): the App Store build's rating prompt never asks in the
        // app's first session on this Mac, which is the launch the check above
        // calls a new install (or one it could not check). In memory only: it
        // writes nothing, so its position here does not affect that check.
        MacReviewPrompt.shared.begin(
            appVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "",
            isFirstSession: firstRunWelcome || !runtimeEnvironment.isLaunchSafe,
            isAppStoreBuild: MacReviewPromptPolicy.isAppStoreBuild(
                runtimeChannel: runtimeEnvironment.channel,
                distribution: DistributionChannel.detectCurrent()
            )
        )

        // After the migration, which carries the language override across, and
        // after the first-run check, which must see no app-written defaults.
        // Mirrors the in-app language into `AppleLanguages` so alert buttons,
        // open/save panels and system error text follow it from the next launch.
        LocaleOverrideStore.shared.mirrorToAppleLanguages()

        // v1.55: the LoginItem helper and the Companion CLI cannot read
        // Settings › Privacy's Claude keychain switches in this app's own
        // defaults. Copy them to the app group they read (`HelperPrivacyInputs`):
        // now, for switches set before this version, and on every change.
        // AFTER the migration, which carries the `privacy.` keys over from the
        // App Store container; read before it, both switches would be copied
        // as off. BEFORE `AppState`, which copies the local-scan answer and
        // tells the helper: a helper woken by that finds the switches there
        // too. It writes only to the app group, not to this app's defaults,
        // so the first-run check above is unaffected.
        PrivacySettings.shared.mirrorForHelpers(in: runtimeEnvironment)

        // 1.57: up to 1.56 the URL cache kept credentialed requests (tokens,
        // a sign-in's password) and their answers in Cache.db. Empty it and
        // the cookie jar once, before `AppState` sends anything; requests that
        // carry a credential now go through a session that keeps nothing
        // (`CredentialedURLSession`). Its done-flag has no app-owned prefix,
        // so the first-run check above would not count it in any position.
        CredentialedURLSession.purgeLegacyStorageIfNeeded()

        // 1.58: the background helper does the same for itself, but only when
        // it starts, and with background sync off it never does. Empty its
        // web cache and cookie file for it, once, where this app reaches them
        // (the Developer ID build), unless it already has, and only while it
        // is neither running nor able to start. Off the main thread: it can
        // remove a whole 1.56 cache, and it asks LaunchServices and
        // `SMAppService`. Started before `AppState`, which can turn the
        // LoginItem on; a helper started meanwhile is kept apart by the lock
        // both sides take (see `HelperCachePurge`), not by this order.
        // Production only: the files are the real helper's. Its done-flag
        // has no app-owned prefix either.
        if runtimeEnvironment.capabilities.allowsHelperRegistration {
            HelperCachePurge.purgeInBackground { outcome in
                logger.info("Helper cache purge: \(String(describing: outcome), privacy: .public)")
            }
        }

        // 1.67: up to 1.66 the copy of the sign-ins kept for the helper held
        // renewal tokens too. Remove it; a refresh writes the smaller one
        // (`CredentialBridge`). Before `AppState`, which starts the first
        // refresh. Live runtimes only: the item is the installed app's.
        if runtimeEnvironment.capabilities.allowsLiveCollection {
            CredentialBridge.clear()
        }

        let state = AppState(runtimeEnvironment: runtimeEnvironment)
        _appState = StateObject(wrappedValue: state)

        // 2026-11-24: when Claude Code's sign-in in its keychain item has
        // expired, this app (never the LoginItem helper) may start Claude Code
        // so it renews it, as Settings › Privacy allow (`ClaudeSignInRenewal`,
        // off by default). Only the Developer ID build, unsandboxed, in a live
        // runtime; elsewhere this does nothing. After a renewal, refresh, so
        // the Claude card shows it at once.
        ClaudeSignInRenewal.enableForThisApp(
            allowsLiveCollection: runtimeEnvironment.capabilities.allowsLiveCollection
        ) { [weak state] in
            Task { @MainActor in state?.requestRefresh() }
        }
        // 1.67: the Gemini card's button may start Antigravity's command-line
        // tool from now on, under the same conditions. Nothing else does.
        AntigravityUsageReader.enableForThisApp(
            allowsLiveCollection: runtimeEnvironment.capabilities.allowsLiveCollection)
        if runtimeEnvironment.capabilities.allowsTelemetry {
            SentryLogger.start(platform: .macOS)
            MainThreadStallProbe.shared.start()
            KeychainReports.installForMac()
        }
        // Subscribes to provider discovery rather than waiting for a view,
        // because MenuBarExtra builds its content lazily — a hook in the UI
        // would measure when the user opens the menu, not when the app first
        // had a number to show.
        anonymousTelemetry = AnonymousTelemetryCoordinator(
            runtimeEnvironment: runtimeEnvironment
        )
        anonymousTelemetry?.start(observing: state.providerState)
        // v0.76 funnel steps 2 and 4. Subscribed here for the same reason as
        // activation above: both sources are model state, and a hook in a view
        // inside the lazily-built MenuBarExtra would measure menu-opening.
        anonymousTelemetry?.observeCost(appState: state)
        anonymousTelemetry?.observeHelper(helperInstaller: state.helperInstaller)
        if runtimeEnvironment.capabilities.allowsBackgroundActivityAssertion {
            backgroundActivity.begin()
        }
        // 1.66: only while CLI Pulse may read this Mac (`mayUseAntigravityHUD`).
        AntigravityHUDBridge.shared.start(state: state)
        // 1.67: a click on a notification opens what it is about. Here, not in
        // the Task below: a click that launches the app reaches only a
        // delegate that is set before the launch ends.
        if runtimeEnvironment.capabilities.allowsLiveCollection {
            MacNotificationRouter.shared.start(state: state)
        }
        // v1.49: present the first-run window off the synchronous init path, for
        // the same reason bookmark restoration is deferred below — `init` runs
        // before the app is done launching, and ordering a window front from
        // inside it fights AppKit's own startup sequencing.
        //
        // `markShown` is wired to DISMISS rather than to presentation. If the app
        // dies with the window up the user never read it; the version sentinel
        // written above already stops a second attempt next launch, so the cost
        // of that is one missed nudge rather than a window that returns forever.
        if firstRunWelcome {
            Task { @MainActor in
                FirstRunWelcomeController.shared.present {
                    FirstRunPresentation.markShown()
                }
            }
        }
        // Resolve stored security-scoped bookmarks shortly AFTER launch — off
        // the synchronous init path. Each resolution does slow sandbox XPC, so
        // doing the batch synchronously here stalled startup on the main
        // thread; the deferred, yielding async version keeps launch responsive.
        if runtimeEnvironment.capabilities.allowsBookmarkRestoration
            || runtimeEnvironment.capabilities.allowsPetRestoration
            || runtimeEnvironment.capabilities.allowsLiveCollection
        {
            Task { @MainActor in
                if runtimeEnvironment.capabilities.allowsBookmarkRestoration {
                    await BookmarkManager.shared.resolveAllBookmarks()
                    // 1.65 (A3): a grant that no longer opens is removed there.
                    state.updateScannerFolderAccess()
                }
                // v1.42 Pulse Cat: re-show the floating companion at launch iff the
                // user had it on + Pulse Cat is enabled (startup bootstrap, Codex M2b#6).
                if runtimeEnvironment.capabilities.allowsPetRestoration {
                    PetPanelController.shared.restoreIfNeeded()
                }
                // 1.66: the session notebook's index, once the grants above
                // are open: in the App Store app it reads only through them.
                if runtimeEnvironment.capabilities.allowsLiveCollection {
                    SessionDigestFeed.shared.start(state: state)
                    // 1.67: the banners for sessions that wait for the user.
                    SessionBanners.shared.start(state: state)
                    ManagedApprovalBanners.shared.start(state: state)
                }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
                .environmentObject(appState.subscriptionManager)
                .environmentObject(appState.authState)
                .environmentObject(appState.alertState)
                .environmentObject(appState.providerState)
                // Every scene root below carries this too, so dates and times
                // format in the language picked in the menu, not the system's.
                .displayLocaleRoot()
        } label: {
            MenuBarLabel(
                appState: appState,
                authState: appState.authState,
                alertState: appState.alertState,
                providerState: appState.providerState
            )
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L10n.tab.overview) { appState.selectedTab = .overview }
                    .keyboardShortcut("1", modifiers: .command)
                Button(L10n.tab.providers) { appState.selectedTab = .providers }
                    .keyboardShortcut("2", modifiers: .command)
                Button(L10n.tab.sessions) { appState.selectedTab = .sessions }
                    .keyboardShortcut("3", modifiers: .command)
                Button(L10n.tab.alerts) { appState.selectedTab = .alerts }
                    .keyboardShortcut("4", modifiers: .command)
                Button(L10n.tab.settings) { appState.selectedTab = .settings }
                    .keyboardShortcut("5", modifiers: .command)
                Divider()
                Button(L10n.common.refreshAll) {
                    appState.requestManualRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            // v1.24 Phase 3 / W1-B — in-app terminal entry. The menu is
            // VISIBLE only on the Developer-ID build (`canHostInAppTerminal`,
            // which after the W1-A un-sandboxing means "this is the DEVID
            // channel"); MAS stays hidden (W5a). Within DEVID, the spawn
            // actions additionally require the background helper to be PAIRED
            // (selfDeviceId), reachable, AND Local Session Control enabled
            // (`canStartLocalManagedSession`, LocalSessionControlState). We
            // DISABLE the items when not ready
            // rather than hide the whole menu — hiding would flicker the menu
            // bar as the helper probe flaps, and disabled items don't fail
            // confusingly on tap. The App body already observes `appState`
            // (@StateObject), so reading the predicate here adds no new scene
            // invalidation.
            if MASSandboxGate.canHostInAppTerminal
                && appState.runtimeEnvironment.capabilities
                    .allowsLiveCollection
            {
                CommandMenu(L10n.inAppTerminal.menuTitle) {
                    let ready = appState.canStartLocalManagedSession
                    // v1.34 R1d: when the user opted into the strict block AND
                    // the socket-owner helper is below the Claude-OAuth floor,
                    // disable the Claude item (managed Claude would run on the
                    // API, not Max). Gemini/Codex are unaffected.
                    let claudeBlocked = appState.localHelperBelowOAuthFloor
                        && PrivacySettings.shared.blockClaudeOnOutdatedHelper
                    Button(L10n.inAppTerminal.newTerminal("Claude")) {
                        newTerminal(provider: "claude")
                    }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .disabled(!ready || claudeBlocked)
                    Button(L10n.inAppTerminal.newTerminal("Gemini (agy)")) {
                        newTerminal(provider: "gemini")
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(!ready)
                    Button(L10n.inAppTerminal.newTerminal("Codex")) {
                        newTerminal(provider: "codex")
                    }
                    .disabled(!ready)
                    if !ready {
                        Divider()
                        Button(L10n.inAppTerminal.helperNotReadyMenuItem) {
                            appState.selectedTab = .settings
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    }
                }
            }
        }

        Window(L10n.about.title, id: "about") {
            AboutView()
                .displayLocaleRoot()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(L10n.settings.subscription, id: "subscription") {
            SubscriptionView(manager: appState.subscriptionManager)
                .displayLocaleRoot()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Provider config editor lives in its own window so the system
        // Keychain AutoFill dialog (if it ever appears) cannot collapse the
        // MenuBarExtra popover when dismissed.
        Window(L10n.providerConfig.windowTitle, id: "provider-config") {
            ProviderConfigWindowContent()
                .environmentObject(appState)
                .environmentObject(appState.subscriptionManager)
                .environmentObject(appState.authState)
                .environmentObject(appState.alertState)
                .environmentObject(appState.providerState)
                .displayLocaleRoot()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // 1.67: what the popover shows, in a window: where a click on a
        // notification leads, since an app cannot open its own popover.
        Window(L10n.widget.appName, id: MacNotificationRouter.windowID) {
            MenuBarView()
                .environmentObject(appState)
                .environmentObject(appState.subscriptionManager)
                .environmentObject(appState.authState)
                .environmentObject(appState.alertState)
                .environmentObject(appState.providerState)
                .displayLocaleRoot()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // v1.40 PR-5 — the usage dashboard (year heatmap needs width, so it's a
        // real resizable Window, not a popover tab). Self-contained: reads the
        // durable DailyUsageArchive snapshot on appear, no env injection needed.
        Window(L10n.usageDashboard.title, id: UsageDashboardView.windowID) {
            UsageDashboardView()
                .displayLocaleRoot()
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)

        // 1.66: the session notebook in a window of its own, which can stay
        // on top while the user works in a terminal (Keep on Top).
        Window(L10n.sessionNotebook.windowTitle, id: SessionWorkbenchView.windowID) {
            SessionNotebookWindowContent()
                .environmentObject(appState)
                .displayLocaleRoot()
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)

        // v1.32.1 P1 — in-app terminal as the PRIMARY surface. A value-based
        // WindowGroup keyed by `TerminalSessionKey` gives a per-session
        // SINGLETON: `openWindow(value:)` with a key whose window is already
        // open brings it forward instead of spawning a second WKWebView on the
        // same session. The window ATTACHES to an already-running session (the
        // id is resolved before opening — spawned headlessly for "New", or the
        // existing id from the Sessions row). Closing detaches (P1-3); the
        // helper session keeps running. Registered unconditionally so
        // `openWindow(value:)` is a harmless no-op on MAS (menu hidden there).
        WindowGroup(for: TerminalSessionKey.self) { $key in
            if let key {
                TerminalAttachView(sessionId: key.sessionId, provider: key.provider)
                    .displayLocaleRoot()
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }

    /// "New Terminal — <provider>": pick a working directory, spawn the managed
    /// session headlessly, then open a window keyed by the helper-assigned id so
    /// the value-based WindowGroup singleton owns it. DEVID-only (the menu is
    /// gated by `MASSandboxGate.canHostInAppTerminal`). Spawn-first means the
    /// window always uses the attach-to-existing path (no spawn-on-appear),
    /// unifying "New" and "Open existing" on one code path.
    @MainActor
    private func newTerminal(provider: String) {
        guard appState.runtimeEnvironment.capabilities
            .allowsLiveCollection
        else {
            return
        }
        // W1-B readiness guard: the menu items are disabled when the helper
        // isn't ready, but guard here too in case the gate flipped between menu
        // render and tap. Surface a clear, actionable message instead of failing
        // deep in the spawn. Reads `appState` only in this action closure (no
        // scene-reactivity cost).
        guard appState.canStartLocalManagedSession else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L10n.inAppTerminal.notReadyTitle
            alert.informativeText = L10n.inAppTerminal.notReadyBody
            alert.alertStyle = .informational
            alert.addButton(withTitle: L10n.providers.openSettings)
            alert.addButton(withTitle: L10n.common.cancel)
            if alert.runModal() == .alertFirstButtonReturn {
                appState.selectedTab = .settings
            }
            return
        }
        // v1.34 R1d: Claude-on-Max safety gate. The in-app terminal spawns via
        // startManagedSession DIRECTLY (not requestLocalClaudeSessionStart), so
        // the gate must live here too. If the socket-owner helper is below the
        // OAuth-injection floor, managed Claude runs on the Claude API, not the
        // user's Max/Pro plan. Warn-by-default (Start Anyway); hard-block only
        // when the user opted in. Codex/Gemini are unaffected.
        if provider == "claude", appState.localHelperBelowOAuthFloor {
            NSApp.activate(ignoringOtherApps: true)
            let blocking = PrivacySettings.shared.blockClaudeOnOutdatedHelper
            let shown = appState.localHelperVersion.isEmpty
                ? L10n.sessions.helperOldVersion : "v\(appState.localHelperVersion)"
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = blocking
                ? L10n.inAppTerminal.claudeBlockedTitle
                : L10n.inAppTerminal.claudeApiWarningTitle
            alert.informativeText = L10n.inAppTerminal.claudeHelperOutdatedBody(shown, LocalSessionControlClient.oauthInjectionHelperFloor)
            if blocking {
                alert.addButton(withTitle: L10n.providers.openSettings)
                alert.addButton(withTitle: L10n.common.cancel)
                if alert.runModal() == .alertFirstButtonReturn {
                    appState.selectedTab = .settings
                }
                return  // hard-blocked
            }
            alert.addButton(withTitle: L10n.inAppTerminal.startAnyway)
            alert.addButton(withTitle: L10n.providers.openSettings)
            if alert.runModal() != .alertFirstButtonReturn {
                appState.selectedTab = .settings
                return  // user chose to update instead of starting
            }
            // "Start Anyway" → fall through and spawn on the API.
        }
        // Capture the action before the modal panel runs its nested runloop —
        // grabbing `self.openWindow` from inside the escaping completion can
        // otherwise pick up a stale environment reference (Gemini 3.1 Pro review).
        let windowAction = openWindow
        // Real home even if sandboxed (future MAS-helper support); a no-op
        // alias for homeDirectoryForCurrentUser on the unsandboxed DEVID build
        // where the terminal actually runs. Keeps one cwd flow for both paths.
        let home = UnsandboxedDataMigration.realUserHome()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.inAppTerminal.openTerminalHere
        panel.message = L10n.inAppTerminal.chooseWorkingDirectory(provider.capitalized)
        panel.directoryURL = home
        panel.begin { response in
            // Cancel cancels — don't headlessly spawn a CLI in HOME when the
            // user backed out (Codex review): spawn now happens before any
            // window appears, so a fallback-to-HOME would be an invisible
            // surprise session.
            guard response == .OK, let cwd = panel.url?.path else { return }
            Task { @MainActor in
                do {
                    let result = try await LocalSessionControlClient(
                        runtimeEnvironment: appState.runtimeEnvironment
                    ).startManagedSession(
                        provider: provider,
                        clientLabel: ProviderDisplay.inAppTerminalClientLabel,
                        cwdBasename: (cwd as NSString).lastPathComponent,
                        cwdHmac: nil,
                        cwd: cwd)
                    windowAction(value: TerminalSessionKey(sessionId: result.sessionId,
                                                           provider: provider))
                } catch {
                    // A menu command that silently does nothing reads as "the
                    // app is broken" (helper down / control off / missing
                    // binary / bad cwd). Tell the user why (both reviewers).
                    logger.error("newTerminal(\(provider)) spawn failed: \(error.localizedDescription)")
                    // LSUIElement apps aren't frontmost after the async gap, so
                    // a bare runModal() can open behind other apps and look like
                    // a hung menu — activate first (deep review).
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = L10n.inAppTerminal.startFailedTitle(provider.capitalized)
                    alert.informativeText = LocalSessionFailureText.message(for: error)
                    alert.alertStyle = .warning
                    // Explicit, so the button is in the app's language: with no
                    // button AppKit supplies "OK" in the system language.
                    alert.addButton(withTitle: L10n.common.ok)
                    alert.runModal()
                }
            }
        }
    }
}

// MARK: - Menu Bar Label

/// Observes `AppState`, `AuthState`, `AlertState`, and `ProviderState` so the
/// MenuBarExtra label re-renders when any field consumed by `menuBarReadout`
/// or its icon changes. Those read:
/// - `isAuthenticated` / `isPaired` — now on AuthState
/// - `alerts.filter { !$0.is_resolved }.count` — now on AlertState
/// - `mostUsedProvider` (reads `providers`, `costSummary` and
///   `enabledProviderNames`, which reads `providerConfigs`) — now on ProviderState
/// - `serverOnline` and `menuBarDisplayMode` — still on AppState
///
/// The backing `@Published` storage lives on the child ObservableObjects, not
/// on AppState, so the label closure must observe all four publishers to
/// pick up icon/badge/label changes.
private struct MenuBarLabel: View {
    @ObservedObject var appState: AppState
    @ObservedObject var authState: AuthState
    @ObservedObject var alertState: AlertState
    @ObservedObject var providerState: ProviderState
    /// Observed so the spoken label below follows a language switch from the
    /// popover's globe menu at once, as MenuBarView does. Without it the label
    /// stays in the old language until one of the four stores above publishes.
    @ObservedObject private var localeOverride = LocaleOverrideStore.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // One readout per render, so the icon, the text and its spoken label
        // cannot disagree (the pace verdict depends on the clock).
        let readout = appState.menuBarReadout
        HStack(spacing: 3) {
            Image(systemName: readout.iconName(serverOnline: appState.serverOnline))
                .symbolRenderingMode(.hierarchical)
            let label = readout.visibleText
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
        }
        // VoiceOver reads the menu-bar widget as one element. The visible
        // "3" / "72%" / "▲12%" carries no noun — its meaning is in the icon
        // and the display mode — so the label says what the number is, in
        // the user's language ("CLI Pulse, 3 open alerts, Offline").
        // `.ignore` + explicit label because we're entirely replacing the
        // readout — `.combine` + label would make the combine redundant.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(readout.accessibilityLabel(serverOnline: appState.serverOnline))
        // 1.67: only a view can open a window, and this is the one that is
        // there from launch: the popover's content waits for its first opening.
        .onAppear {
            MacNotificationRouter.shared.openWindow = { id in
                openWindow(id: id)
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
    }
}

// MARK: - Provider Config Window Content

/// Wraps the provider config editor in a View so the App Scene closure doesn't
/// need to read `appState.editingProviderAccountID` directly. Reading a @Published
/// property from inside a Scene closure can cause the App body to re-evaluate
/// on every state change, destabilizing MenuBarExtra.
///
/// Internal rather than private so the QA build's offscreen renderer can draw
/// the same window root.
struct ProviderConfigWindowContent: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var providerState: ProviderState

    var body: some View {
        Group {
            if let config = providerState.editingProviderConfig {
                ProviderConfigEditor(
                    accountID: config.accountID,
                    kind: config.kind,
                    state: state
                )
                .id(config.accountID)
            } else {
                Text(L10n.common.noProviderSelected)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 340, minHeight: 380)
    }
}

// MARK: - About Window

struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)

            VStack(spacing: 4) {
                Text(L10n.about.title)
                    .font(.system(size: 20, weight: .bold))
                Text("\(L10n.settings.version) \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("\(L10n.settings.build) \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            Text(L10n.about.description)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)

            Divider()
                .padding(.horizontal, 20)

            VStack(spacing: 6) {
                Link(L10n.settings.github, destination: URL(string: "https://github.com/jasonyeyuhe/cli-pulse")!)
                    .font(.system(size: 11))
                Link(L10n.about.reportIssue, destination: URL(string: "https://github.com/jasonyeyuhe/cli-pulse/issues")!)
                    .font(.system(size: 11))
            }

            Text(L10n.about.copyright)
                .font(.system(size: 9))
                .foregroundStyle(.quaternary)
        }
        .padding(30)
        .frame(width: 340)
    }
}

// MARK: - Launch at Login Helper

enum LaunchAtLogin {
    @available(macOS 13.0, *)
    private static func controller(
        runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) -> RuntimeProtectedSystemService {
        RuntimeProtectedSystemService(
            runtimeEnvironment: runtimeEnvironment,
            isEnabled: {
                SMAppService.mainApp.status == .enabled
            },
            register: {
                try SMAppService.mainApp.register()
            },
            unregister: {
                try SMAppService.mainApp.unregister()
            }
        )
    }

    /// Set the login item to an explicit state.
    ///
    /// v1.44 audit: the previous `toggle()` discarded the caller's intent and
    /// inferred direction from `isEnabled` — the LIVE status — while the
    /// Settings switch renders from a `@State` snapshot taken when the view was
    /// built. Anything that changes registration behind that snapshot inverts
    /// the control: the switch reads OFF, reality is ON, the user taps to turn
    /// it "on", and the inferred direction unregisters instead. W5 made that
    /// reachable without the user doing anything wrong, since it registers in
    /// the background mid-session.
    ///
    /// Taking the desired value removes the inference: tapping a stale switch
    /// now converges on what its label says instead of doing the opposite.
    @available(macOS 13.0, *)
    static func isEnabled(
        in runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) -> Bool {
        controller(runtimeEnvironment: runtimeEnvironment).isEnabled
    }

    @available(macOS 13.0, *)
    static func setEnabled(
        _ enabled: Bool,
        in runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) {
        guard runtimeEnvironment.capabilities.allowsHelperRegistration else {
            return
        }
        // Record an explicit user choice in either direction before attempting
        // registration. The first-value auto-enable path must never override it.
        UserDefaults.standard.set(
            true,
            forKey: FirstValueLaunchAtLogin.userTouchedToggleKey
        )
        do {
            try controller(
                runtimeEnvironment: runtimeEnvironment
            ).setEnabled(enabled)
        } catch {
            logger.error("LaunchAtLogin setEnabled failed: \(error.localizedDescription)")
        }
    }

    /// Flip from whatever the system currently reports. Retained for callers
    /// that genuinely have no desired-state to pass; prefer `setEnabled`.
    @available(macOS 13.0, *)
    static func toggle(
        in runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) {
        setEnabled(
            !isEnabled(in: runtimeEnvironment),
            in: runtimeEnvironment
        )
    }
}

// MARK: - Background Helper Login Item

enum HelperLogin {
    private static let identifier = "yyh.CLI-Pulse.helper"

    @available(macOS 13.0, *)
    private static func controller(
        runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) -> RuntimeProtectedSystemService {
        RuntimeProtectedSystemService(
            runtimeEnvironment: runtimeEnvironment,
            isEnabled: {
                SMAppService.loginItem(
                    identifier: identifier
                ).status == .enabled
            },
            register: {
                try SMAppService.loginItem(
                    identifier: identifier
                ).register()
            },
            unregister: {
                try SMAppService.loginItem(
                    identifier: identifier
                ).unregister()
            }
        )
    }

    @available(macOS 13.0, *)
    static func isEnabled(
        in runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) -> Bool {
        controller(runtimeEnvironment: runtimeEnvironment).isEnabled
    }

    @available(macOS 13.0, *)
    static func setEnabled(
        _ enabled: Bool,
        in runtimeEnvironment: CLIPulseRuntimeEnvironment
    ) {
        do {
            let changed = try controller(
                runtimeEnvironment: runtimeEnvironment
            ).setEnabled(enabled)
            if changed {
                logger.info(
                    "HelperLogin: \(enabled ? "registered" : "unregistered")"
                )
            }
        } catch {
            logger.error(
                "HelperLogin update error: \(error.localizedDescription)"
            )
        }
    }
}
