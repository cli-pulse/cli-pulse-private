#if os(macOS)
import AppKit
import Combine
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): the steps behind "Finish setup": one at a time, each with an
/// answer, and nothing asked that nobody clicked for.
///
/// Every step runs on closures that record: no panel, no keychain, no log is
/// read. The tests that build an `AppState` stub its network and replace what
/// would ask macOS.
@MainActor
final class MacSetupControllerTests: XCTestCase {

    private var savedConsent: [(String, Any?)] = []
    private var privacySuites: [String] = []

    override func setUp() async throws {
        SessionRestoreStub.reset()
        SessionRestoreStub.respond { _ in .fail(URLError(.notConnectedToInternet)) }
        savedConsent = [LocalScanConsentStore.key, LocalScanConsentStore.v2Key].map {
            ($0, UserDefaults.standard.object(forKey: $0))
        }
    }

    override func tearDown() async throws {
        SessionRestoreStub.reset()
        for (key, value) in savedConsent {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        for suite in privacySuites { UserDefaults().removePersistentDomain(forName: suite) }
    }

    /// What the steps did, in order, and what they are told.
    @MainActor
    private final class Recorder {
        var calls: [String] = []
        var allowed = true
        var mayAsk = true
        var folder = FolderRequestAnswer.granted
        var login = ClaudeCredentials.LoginAnswer.allowed
        var foundUsage: Bool? = true
        var signedOut = false
        var onRefresh: () -> Void = {}
        /// While the refresh that was running goes on.
        var onWait: () -> Void = {}
        /// The collector passes, as `AppState.$collectorOutcomes` would send them.
        let passes = PassthroughSubject<[ProviderKind: CollectorOutcome], Never>()
        /// What `refresh` publishes. nil: nothing, as offline or out of time.
        var publishes: [ProviderKind: CollectorOutcome]?
        /// `MacSetupController.settled` when each of `calls` was made.
        var settled: () -> Set<MacSetupChecklist.Settled> = { [] }
        var settledAt: [String: Set<MacSetupChecklist.Settled>] = [:]
        /// While true, the folder panel stays open until `closePanel`.
        var holdsPanel = false
        private var panel: CheckedContinuation<Void, Never>?
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)

        init() { window.isReleasedWhenClosed = false }

        var panelIsOpen: Bool { panel != nil }
        func closePanel() {
            panel?.resume()
            panel = nil
        }

        func waitForPanel() async {
            for _ in 0..<1_000 where !panelIsOpen { await Task.yield() }
        }

        private func record(_ call: String) {
            calls.append(call)
            settledAt[call] = settled()
        }

        var actions: MacSetupController.Actions {
            MacSetupController.Actions(
                allowed: { self.allowed },
                mayAskForClaudeLogin: { self.mayAsk },
                showWindow: { self.calls.append("window"); return self.window },
                bringWindowBack: { self.calls.append("back") },
                askForFolder: { request, window in
                    XCTAssertTrue(window === self.window, "the panel is not on the setup window")
                    self.record("folder")
                    if self.holdsPanel { await withCheckedContinuation { self.panel = $0 } }
                    return self.folder
                },
                askForClaudeLogin: {
                    await MainActor.run { self.record("login") }
                    return await self.login
                },
                folderAccessChanged: { self.record("access") },
                rescanLogs: { self.record("rescan"); return self.foundUsage },
                waitForRefresh: { self.settledAt["wait"] = self.settled(); self.onWait() },
                refresh: {
                    self.record("refresh")
                    self.onRefresh()
                    if let outcomes = self.publishes { self.passes.send(outcomes) }
                },
                collectorPasses: { self.passes.eraseToAnyPublisher() },
                toolsSignedOut: { self.signedOut })
        }
    }

    private lazy var controller = MacSetupController()

    // MARK: - The folder

    func testAGrantIsReadAndAnsweredBeforeTheRefresh() async {
        let recorder = Recorder()
        recorder.onRefresh = { [controller] in
            XCTAssertEqual(controller.message, .folderDone, "the answer waits for the collectors")
            XCTAssertNil(controller.step)
            XCTAssertTrue(controller.isFollowingUp)
        }
        controller.chooseFolder(.home, recorder.actions)
        XCTAssertEqual(recorder.calls, ["window"], "the window must be up before the popover closes")
        XCTAssertEqual(controller.step, .choosingFolder)
        await controller.running?.value

        XCTAssertEqual(recorder.calls, ["window", "folder", "access", "rescan", "refresh"])
        XCTAssertEqual(controller.message, .folderDone)
        XCTAssertNil(controller.step)
        XCTAssertFalse(controller.isFollowingUp)
    }

    func testAGrantWithNoUsageBehindIt() async {
        let recorder = Recorder()
        recorder.foundUsage = false
        controller.chooseFolder(.toolFolders, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderDoneEmpty)
        XCTAssertEqual(recorder.calls.last, "refresh")

        // One named folder may hold no logs at all.
        controller.chooseFolder(.directory(Self.codexFolder), recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderDone)
    }

    /// "Not now", chosen while the panel was open: the folder is kept, nothing
    /// is read, and "no usage found" would be a guess.
    func testAGrantOnAMacThatMayNoLongerBeRead() async {
        let recorder = Recorder()
        recorder.foundUsage = nil
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderDone)
        XCTAssertEqual(recorder.calls, ["window", "folder", "access", "rescan"])
        XCTAssertNil(controller.step)
    }

    func testEveryOtherAnswerIsSaidAndNothingIsRead() async {
        let codex = FolderRequest.directory(Self.codexFolder)
        for (request, answer, message) in [
            (.home, .cancelled, .folderCancelled),
            (.home, .wrongFolder, .folderWrong),
            (.home, .failed, .folderFailed),
            (.toolFolders, .wrongFolder, .toolFoldersNotSelected),
            (codex, .cancelled, .folderCancelled),
            (codex, .wrongFolder, .folderWrongDirectory("~/.codex/")),
        ] as [(FolderRequest, FolderRequestAnswer, MacSetupController.Message)] {
            let recorder = Recorder()
            recorder.folder = answer
            controller.chooseFolder(request, recorder.actions)
            await controller.running?.value
            XCTAssertEqual(controller.message, message)
            XCTAssertNil(controller.step)
            XCTAssertEqual(recorder.calls, ["window", "folder"], "\(message)")
        }
    }

    /// Kept, so what it opens is looked at; and still not what was asked for.
    func testAnotherUsefulFolder() async {
        let recorder = Recorder()
        recorder.folder = .grantedOther
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderWrong)
        XCTAssertEqual(recorder.calls, ["window", "folder", "access", "refresh"])
    }

    /// .claude saved and .codex not. What was kept is read like any grant,
    /// and the answer names the folder, with a button that tries again: once
    /// there is usage, no row is left to do it.
    func testAFolderThatWasNotSavedIsNamed() async throws {
        let recorder = Recorder()
        recorder.folder = .partlyGranted(notSaved: ["~/.codex"])
        controller.chooseFolder(.toolFolders, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(recorder.calls, ["window", "folder", "access", "rescan", "refresh"])
        let message = try XCTUnwrap(controller.message)
        XCTAssertEqual(message, .folderNotSaved(["~/.codex"]))
        XCTAssertFalse(message.isSuccess, "a green check over a folder that cannot be read")
        XCTAssertFalse(message.needsItsRow)

        XCTAssertTrue(MacSetupCard.drawsAlone(message, under: []))
        XCTAssertEqual(
            MacSetupWindowPhase.of(
                mayReadThisMac: true, step: nil, hasRows: false, isFollowingUp: false, message: message,
                toolsWereChecked: true),
            .answered)
        XCTAssertEqual(MacSetupMessageLine.retry(after: message), .chooseToolFolders)
        for other: MacSetupController.Message in [.folderDone, .folderFailed, .folderCancelled, .claudeAllowed] {
            XCTAssertNil(MacSetupMessageLine.retry(after: other), "\(other): its row has the button")
        }
    }

    // MARK: - Claude Code's login

    func testEveryAnswerToTheKeychainDialogIsSaid() async {
        for (answer, message, refreshes) in [
            (.allowed, .claudeAllowed, true), (.declined, .claudeDeclined, false), (.waiting, .claudeUnanswered, false),
            (.expired, .claudeExpired, true), (.notFound, .claudeNotFound, false),
        ] as [(ClaudeCredentials.LoginAnswer, MacSetupController.Message, Bool)] {
            let recorder = Recorder()
            recorder.login = answer
            controller.connectClaude(recorder.actions)
            XCTAssertEqual(controller.step, .waitingForKeychain)
            await controller.running?.value
            XCTAssertEqual(controller.message, message)
            XCTAssertNil(controller.step)
            XCTAssertEqual(recorder.calls, ["window", "login", "back"] + (refreshes ? ["refresh"] : []), "\(message)")
        }
    }

    // MARK: - What was just given

    /// From the answer to the pass of the refresh after it, the rows know that
    /// the outcomes are older than the answer.
    func testWhatAStepSettledIsSettledUntilTheRefreshAfterIt() async {
        let recorder = Recorder()
        recorder.publishes = [.claude: .producedData, .codex: .producedData, .gemini: .producedData]
        recorder.settled = { [controller] in controller.settled }
        func settled(_ calls: [String]) -> [Set<MacSetupChecklist.Settled>?] { calls.map { recorder.settledAt[$0] } }

        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(
            settled(["folder", "access", "rescan", "wait", "refresh"]),
            [[], [.folders], [.folders], [.folders], [.folders]])
        XCTAssertEqual(controller.settled, [])

        recorder.settledAt = [:]
        recorder.folder = .grantedOther
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(settled(["folder", "access", "wait", "refresh"]), [[], [.folders], [.folders], [.folders]])
        XCTAssertEqual(controller.settled, [])

        // "Not now" meanwhile: no refresh comes to end it.
        recorder.settledAt = [:]
        recorder.folder = .granted
        recorder.foundUsage = nil
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertNil(recorder.settledAt["refresh"], "control")
        XCTAssertEqual(controller.settled, [])

        recorder.settledAt = [:]
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertEqual(settled(["login", "wait", "refresh"]), [[], [.claudeLogin], [.claudeLogin]])
        XCTAssertEqual(controller.settled, [])

        // "Always Allow" with a login past its date: the row would ask for the
        // same click again, above "Run claude in Terminal once".
        recorder.settledAt = [:]
        recorder.login = .expired
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertEqual(settled(["login", "wait", "refresh"]), [[], [.claudeLogin], [.claudeLogin]])
        XCTAssertEqual(controller.settled, [])
    }

    /// Offline, the refresh after a step fails its health check and publishes
    /// no outcomes. In #839 a step was settled only until that refresh ended,
    /// and the row from before came back beside its answer.
    func testWhatWasGivenStaysSettledUntilAPassLooksAtIt() async {
        let recorder = Recorder()
        let denied: [ProviderKind: CollectorOutcome] = [.claude: .notReady(.keychainDenied)]
        // From the refresh that was running at the answer: it began before it.
        recorder.onWait = { recorder.passes.send(denied) }
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertEqual(recorder.calls.last, "refresh", "control")
        XCTAssertEqual(controller.message, .claudeAllowed)
        XCTAssertFalse(controller.isFollowingUp)
        XCTAssertEqual(controller.settled, [.claudeLogin], "the refresh published nothing")

        recorder.passes.send([.codex: .producedData])
        XCTAssertEqual(controller.settled, [.claudeLogin], "that pass did not look at Claude")
        // The timer's, or Refresh: what it says is newer than the answer.
        recorder.passes.send(denied)
        XCTAssertEqual(controller.settled, [])

        // The folder, the same way.
        recorder.onWait = {}
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderDone)
        XCTAssertEqual(controller.settled, [.folders])
        recorder.passes.send([.claude: .producedData])
        XCTAssertEqual(controller.settled, [.folders], "Claude's outcome says nothing of Codex's folder")

        // Given again before a pass: the refresh that runs at the second
        // answer began before it, though after the first.
        recorder.onWait = { recorder.passes.send([.codex: .notReady(.folderAccess)]) }
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.settled, [.folders])
        recorder.passes.send([.codex: .notReady(.folderAccess)])
        XCTAssertEqual(controller.settled, [])
    }

    /// The same with the app's own rows: after "Always Allow" and a refresh
    /// that published nothing, the denial from before must not sit beside
    /// "CLI Pulse can read your Claude Code login now". The window says it
    /// could not check, and the next pass decides.
    func testAnAllowIsNotUndoneByARefreshThatPublishedNothing() async {
        let state = self.state()
        let switches = privacy()
        state.collectorOutcomes = [.claude: .notReady(.keychainDenied)]
        func rows() -> [MacSetupChecklist.Row] {
            state.setupRows(on: .window, privacy: switches, settled: controller.settled)
        }
        XCTAssertEqual(rows(), [.claudeLogin(declined: true)], "control")

        let recorder = Recorder()
        var actions = state.setupActions(privacy: switches)
        actions.showWindow = recorder.actions.showWindow
        actions.bringWindowBack = {}
        actions.askForClaudeLogin = recorder.actions.askForClaudeLogin
        actions.waitForRefresh = {}
        actions.refresh = { recorder.calls.append("refresh") }
        controller.connectClaude(actions)
        await controller.running?.value
        XCTAssertEqual(recorder.calls, ["window", "login", "refresh"])
        XCTAssertEqual(controller.message, .claudeAllowed)
        XCTAssertEqual(rows(), [])
        XCTAssertEqual(
            MacSetupWindowPhase.of(
                mayReadThisMac: true, step: controller.step, hasRows: false, isFollowingUp: controller.isFollowingUp,
                message: controller.message, toolsWereChecked: controller.toolsWereChecked),
            .unchecked)

        state.collectorOutcomes = [.codex: .producedData]
        XCTAssertEqual(controller.settled, [.claudeLogin], "that pass did not look at Claude")
        state.collectorOutcomes = [.claude: .notReady(.keychainDenied)]
        XCTAssertEqual(controller.settled, [])
        XCTAssertEqual(rows(), [.claudeLogin(declined: true)], "a pass that looked, and was refused again")
    }

    /// "Run claude in Terminal once, then click Refresh (⌘R)." Done, and the
    /// window still open: that refresh takes the sentence away.
    func testTheExpiredLoginsMessageGoesOnceTheLoginWorks() async {
        let setup = MacSetupWindow(controller: controller)
        defer { setup.close() }
        let state = self.state()
        setup.show(state)
        let recorder = Recorder()
        recorder.login = .expired
        recorder.onRefresh = { state.collectorOutcomes = [.claude: .notReady(.missingCredentials)] }
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertTrue(controller.toolsWereChecked, "control")
        XCTAssertEqual(controller.message, .claudeExpired)

        state.collectorOutcomes = [.claude: .producedData]
        XCTAssertNil(controller.message, "⌘R changed nothing in the window")
    }

    /// Only .claude was chosen, and it is empty: nothing is known of Codex.
    func testNoUsageIsSaidOnlyWhenBothLogsWereRead() throws {
        let empty = CostUsageScanResult(entries: [])
        XCTAssertFalse(MacSetupController.mayHoldUsage(empty, unreadableLogs: []))
        XCTAssertTrue(MacSetupController.mayHoldUsage(empty, unreadableLogs: ["Codex"]))
        let found = CostUsageScanResult(entries: [
            .init(date: "2026-12-05", provider: "Claude", model: "model",
                  inputTokens: 1, cachedTokens: 0, outputTokens: 1, costUSD: nil),
        ])
        XCTAssertTrue(MacSetupController.mayHoldUsage(found, unreadableLogs: []))

        // And the app's own step asks it, of the folders that really open.
        let source = try Self.source("MacSetupController.swift")
        XCTAssertTrue(source.contains("""
            return MacSetupController.mayHoldUsage( scan, \
            unreadableLogs: CostUsageScanner.logProvidersWithoutUsableFolderAccess())
            """))
    }

    /// `notChecked` names Refresh, and the popover with that button closed when
    /// the window opened.
    func testTheWindowHasTheRefreshItsTextNames() throws {
        let body = try Self.source("MacSetupCard.swift")
        let start = try XCTUnwrap(body.range(of: "case .unchecked:"))
        let end = try XCTUnwrap(body.range(of: "case .closed:", range: start.upperBound..<body.endIndex))
        XCTAssertTrue(body[start.upperBound..<end.lowerBound].contains("""
            secondary(L10n.finishSetup.notChecked) \
            Button(L10n.common.refresh) { onAction(.checkAgain) } \
            .controlSize(.small) .keyboardShortcut("r", modifiers: .command)
            """))
    }

    /// A Core source file without its comment lines, one space for every run of
    /// white space.
    private static func source(_ name: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/\(name)")
        return try String(contentsOf: file, encoding: .utf8)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Under another row, "Still not signed in" would be about nothing on
    /// screen, and no longer true.
    func testAMessageAboutItsRowGoesWithTheRow() {
        let claude = MacSetupChecklist.Row.claudeLogin(declined: false)
        for message: MacSetupController.Message in [.toolsStillSignedOut, .claudeUnanswered, .claudeDeclined] {
            for rows: [MacSetupChecklist.Row] in [[claude], [.folderAccess], []] {
                XCTAssertFalse(MacSetupCard.drawsAlone(message, under: rows), "\(message) under \(rows)")
            }
        }
        // What a click did stays true.
        for message: MacSetupController.Message in [.folderDone, .folderWrongDirectory("~/.codex/"), .folderCancelled] {
            XCTAssertTrue(MacSetupCard.drawsAlone(message, under: [claude]), "\(message)")
            XCTAssertFalse(MacSetupCard.drawsAlone(message, under: [.folderAccess]), "its row has it: \(message)")
        }
        XCTAssertTrue(MacSetupCard.drawsAlone(.claudeAllowed, under: [.folderAccess]))
    }

    // MARK: - Check Again

    func testCheckAgainOpensNoWindow() async {
        let recorder = Recorder()
        recorder.signedOut = true
        recorder.onRefresh = { [controller] in XCTAssertEqual(controller.step, .checkingAgain) }
        controller.checkAgain(recorder.actions)
        // Its button is off meanwhile; a click on another finds no window to raise.
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertEqual(recorder.calls, ["refresh"])
        XCTAssertEqual(controller.message, .toolsStillSignedOut)
        XCTAssertNil(controller.step)

        recorder.signedOut = false
        controller.checkAgain(recorder.actions)
        await controller.running?.value
        XCTAssertNil(controller.message)
    }

    // MARK: - One step at a time

    func testASecondClickFindsTheWindowAndAsksNothing() async {
        let recorder = Recorder()
        recorder.holdsPanel = true
        controller.chooseFolder(.home, recorder.actions)
        let first = controller.running
        await recorder.waitForPanel()
        XCTAssertTrue(recorder.panelIsOpen)

        controller.chooseFolder(.home, recorder.actions)
        controller.connectClaude(recorder.actions)
        controller.checkAgain(recorder.actions)
        XCTAssertEqual(recorder.calls, ["window", "folder", "window", "window", "window"])
        XCTAssertEqual(controller.step, .choosingFolder)

        recorder.closePanel()
        await first?.value
        XCTAssertEqual(recorder.calls.filter { $0 == "folder" || $0 == "login" }, ["folder"])
        XCTAssertNil(controller.step)
    }

    func testARuntimeThatReadsNothingAsksNothing() async {
        let recorder = Recorder()
        recorder.allowed = false
        controller.chooseFolder(.home, recorder.actions)
        controller.connectClaude(recorder.actions)
        controller.checkAgain(recorder.actions)
        XCTAssertNil(controller.running)
        XCTAssertNil(controller.step)
        XCTAssertEqual(recorder.calls, [])
    }

    /// The window may say "done" only when somebody looked after the last step.
    func testALookCountsOnlyAfterTheStep() async {
        let recorder = Recorder()
        controller.outcomesArrived()
        XCTAssertTrue(controller.toolsWereChecked)
        recorder.onRefresh = { [controller] in XCTAssertFalse(controller.toolsWereChecked) }
        controller.connectClaude(recorder.actions)
        XCTAssertFalse(controller.toolsWereChecked)
        // Before the answer, and from the refresh that was running: those passes
        // know nothing of it.
        controller.outcomesArrived()
        recorder.onWait = { [controller] in controller.outcomesArrived() }
        await controller.running?.value
        XCTAssertEqual(recorder.calls.last, "refresh")
        XCTAssertFalse(controller.toolsWereChecked, "the refresh brought no outcome")

        recorder.onRefresh = { [controller] in controller.outcomesArrived() }
        controller.connectClaude(recorder.actions)
        await controller.running?.value
        XCTAssertTrue(controller.toolsWereChecked, "control: its own refresh brought one")
    }

    // MARK: - With the app's own rules

    private func privacy(skip: Bool = false, strict: Bool = false) -> PrivacySettings {
        let suite = "test.mac-setup.privacy.\(UUID().uuidString)"
        privacySuites.append(suite)
        let settings = PrivacySettings(defaults: UserDefaults(suiteName: suite)!)
        settings.skipClaudeKeychain = skip
        if strict { settings.localOnlyMode = true }
        return settings
    }

    private func state(
        consent: LocalScanConsent = .granted, signedIn: Bool = false, local: Bool = true, demo: Bool = false, live: Bool = true
    ) -> AppState {
        LocalScanConsentStore.save(consent)
        let state = AppState(
            runtimeEnvironment: live
                ? RefreshAfterSessionRestoreTests.refreshOnlyRuntime
                : .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: APIClient(
                token: "", supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                session: SessionRestoreStub.session()),
            performLaunchSetup: false)
        state.isAuthenticated = signedIn
        state.isLocalMode = local && !signedIn
        state.isDemoMode = demo
        state.providerConfigs = [ProviderConfig(kind: .claude), ProviderConfig(kind: .codex)]
        return state
    }

    /// No dialog for Claude Code's login against the scan answer or Settings ›
    /// Privacy, whatever a card that has not redrawn yet still offers.
    func testTheClaudeButtonAsksOnlyWhenTheUsersAnswersAllowIt() async {
        func asks(_ state: AppState, _ privacy: PrivacySettings) async -> Int {
            let recorder = Recorder()
            let controller = MacSetupController()
            var actions = state.setupActions(privacy: privacy)
            actions.showWindow = recorder.actions.showWindow
            actions.bringWindowBack = {}
            actions.askForClaudeLogin = recorder.actions.askForClaudeLogin
            actions.waitForRefresh = {}
            actions.refresh = {}
            controller.connectClaude(actions)
            await controller.running?.value
            return recorder.calls.filter { $0 == "login" }.count
        }
        let allowed = await asks(state(), privacy())
        XCTAssertEqual(allowed, 1, "control: local mode")
        let signedIn = await asks(state(consent: .undecided, signedIn: true), privacy())
        XCTAssertEqual(signedIn, 1, "control: signed in")

        for (name, mac, switches) in [
            ("Skip Claude Code keychain access", state(), privacy(skip: true)),
            ("Strict privacy mode", state(), privacy(strict: true)),
            ("\"Not now\"", state(consent: .declined), privacy()),
            ("\"Not now\", signed in", state(consent: .declined, signedIn: true), privacy()),
            ("not asked yet", state(consent: .undecided), privacy()),
            ("signed out", state(local: false), privacy()),
            ("Demo", state(demo: true), privacy()),
            ("QA", state(live: false), privacy()),
        ] {
            let count = await asks(mac, switches)
            XCTAssertEqual(count, 0, name)
        }
    }

    /// The rule is fed from what is on screen.
    func testTheInputsAreWhatTheAppKnows() async {
        let state = self.state()
        state.providerConfigs.append(ProviderConfig(kind: .gemini, isEnabled: false))
        state.collectorOutcomes = [.claude: .notReady(.keychainApprovalNeeded)]
        var inputs = state.setupInputs(privacy: privacy())
        XCTAssertTrue(inputs.mayReadThisMac)
        XCTAssertFalse(inputs.lacksEveryLogFolder)
        XCTAssertEqual(inputs.enabledKinds, [.claude, .codex])
        XCTAssertEqual(inputs.shownKinds, [])
        XCTAssertFalse(inputs.scanFoundUsage)
        XCTAssertFalse(inputs.skipsClaudeKeychain)
        XCTAssertEqual(state.setupRows(on: .providers, privacy: privacy()), [.claudeLogin(declined: false)])
        XCTAssertEqual(state.setupRows(on: .providers, privacy: privacy(), settled: [.claudeLogin]), [])

        // A row a helper up to 1.64 left behind.
        state.providerConfigs.append(ProviderConfig(kind: .ollama))
        state.providers = [ProviderUsage(
            provider: "Ollama", today_usage: 0, week_usage: 0, estimated_cost_today: 0, estimated_cost_week: 0,
            cost_status_today: "Estimated", cost_status_week: "Estimated", quota: 100, remaining: 100,
            status_text: "Operational", trend: [], recent_sessions: [], recent_errors: [])]
        inputs = state.setupInputs(privacy: privacy())
        XCTAssertEqual(inputs.shownKinds, [.ollama], "control: it has a card")
        XCTAssertEqual(inputs.measuredKinds, [])
        state.providers = []

        state.needsScannerFolderAccess = true
        XCTAssertEqual(state.setupRows(on: .overview, privacy: privacy()), [.folderAccess, .claudeLogin(declined: false)])
        state.needsScannerFolderAccess = false

        await state.rescanLogs {
            CostUsageScanResult(entries: [
                .init(date: DateRange.ymd(Date()), provider: "Claude", model: "model",
                      inputTokens: 1_000, cachedTokens: 0, outputTokens: 200, costUSD: 1.5),
            ])
        }
        inputs = state.setupInputs(privacy: privacy(skip: true))
        XCTAssertEqual(inputs.shownKinds, [.claude])
        XCTAssertTrue(inputs.scanFoundUsage)
        XCTAssertTrue(inputs.skipsClaudeKeychain)
        XCTAssertEqual(state.setupRows(on: .providers, privacy: privacy()), [], "the Claude card has the button")

        for other in [self.state(consent: .declined), self.state(local: false), self.state(demo: true)] {
            XCTAssertFalse(other.setupInputs(privacy: privacy()).mayReadThisMac)
        }
    }

    /// 1.67: the card of a Codex that only waits has nothing on it, so it is not
    /// "something to show", and the row for another tool's folder stays.
    func testAnEmptyWaitingCardIsNotData() throws {
        let state = self.state()
        state.providerConfigs.append(ProviderConfig(kind: .gemini))
        state.collectorOutcomes = [.codex: .notReady(.loginExpired), .gemini: .notReady(.folderAccess)]
        state.providers = DataRefreshManager.localDisplayProviders(
            processRows: [], collectorRows: [], scan: nil, enabledKinds: [.codex, .gemini], keptKinds: [.codex])
        let inputs = state.setupInputs(privacy: privacy())
        XCTAssertEqual(inputs.shownKinds, [.codex], "control: it has a card")
        XCTAssertEqual(inputs.measuredKinds, [])
        XCTAssertEqual(state.setupRows(on: .overview, privacy: privacy()), [.tools([.gemini], .noAccess)])

        // With the last read's limits, or usage from the logs, it is data; and
        // so is an empty card that is not there for its reason.
        let empty = try XCTUnwrap(state.providers.first)
        for (quota, week) in [(100, 0), (nil, 500)] as [(Int?, Int)] {
            state.providers = [ProviderUsage(
                provider: "Codex", today_usage: 0, week_usage: week, estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "Estimated", cost_status_week: "Estimated", quota: quota, remaining: quota.map { $0 / 2 },
                status_text: "", trend: [], recent_sessions: [], recent_errors: [])]
            XCTAssertEqual(state.setupInputs(privacy: privacy()).measuredKinds, [.codex])
        }
        state.providers = [empty]
        state.collectorOutcomes[.codex] = .notReady(.missingCredentials)
        XCTAssertEqual(state.setupInputs(privacy: privacy()).measuredKinds, [.codex])
    }

    // MARK: - The window

    func testTheWindowOpensReadableOverAFullScreenAppAndAsksNothing() throws {
        let setup = MacSetupWindow(controller: controller)
        defer { setup.close() }
        let state = self.state()
        let window = setup.show(state)

        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.title, L10n.finishSetup.title)
        XCTAssertGreaterThanOrEqual(window.frame.width, MacSetupWindow.width)
        XCTAssertGreaterThanOrEqual(window.frame.height, 60)
        XCTAssertTrue(window.collectionBehavior.isSuperset(of: [.moveToActiveSpace, .fullScreenAuxiliary]))
        XCTAssertEqual(window.level, .normal)
        XCTAssertTrue(window.styleMask.contains(.closable))

        XCTAssertTrue(setup.show(state) === window, "a second click stacked another window")
        XCTAssertNil(controller.step, "showing the window started a step")
        XCTAssertNil(controller.running)
    }

    func testClosingTheWindowTakesItsMessageAway() async {
        let recorder = Recorder()
        recorder.folder = .cancelled
        controller.chooseFolder(.home, recorder.actions)
        await controller.running?.value
        XCTAssertEqual(controller.message, .folderCancelled, "control")

        let setup = MacSetupWindow(controller: controller)
        let state = self.state()
        setup.show(state).close()
        XCTAssertNil(controller.message)
        XCTAssertNil(setup.window)
        setup.bringBack()
        XCTAssertNil(setup.window, "the answer to a dialog reopened a window the person closed")
    }

    func testTheWindowHearsAboutACollectorPassWhileItIsOpen() {
        let setup = MacSetupWindow(controller: controller)
        let state = self.state()
        setup.show(state)
        XCTAssertFalse(controller.toolsWereChecked, "what was known before counts as a look")
        // The same outcomes again: a pass that found nothing new still looked.
        let outcomes = state.collectorOutcomes
        state.collectorOutcomes = outcomes
        XCTAssertTrue(controller.toolsWereChecked)
        setup.close()
    }

    func testTheWindowsTitleFollowsTheLanguage() {
        let saved = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(saved) }
        LocaleOverrideStore.shared.set("en")
        let setup = MacSetupWindow(controller: controller)
        defer { setup.close() }
        let window = setup.show(state())
        let english = window.title

        LocaleOverrideStore.shared.set("ja")
        let japanese = L10n.finishSetup.title
        XCTAssertNotEqual(japanese, english, "control")
        let deadline = Date().addingTimeInterval(3)
        while window.title != japanese, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(window.title, japanese)
    }

    /// "Not now" in Settings while the window is open: it has no subject left.
    func testTheWindowClosesWhenThisMacMayNoLongerBeRead() {
        let setup = MacSetupWindow(controller: controller)
        defer { setup.close() }
        let state = self.state()
        setup.show(state)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNotNil(setup.window, "control: it stays while the answer stands")

        state.localScanConsent = .declined
        let deadline = Date().addingTimeInterval(3)
        while setup.window != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(setup.window)
    }

    private static let codexFolder = BookmarkManager.KnownDirectory(
        id: "codex", path: "~/.codex/", displayName: "Codex CLI", detectionFile: "auth.json")
}
#endif
