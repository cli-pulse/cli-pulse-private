#if os(macOS)
import AppKit
import Combine
import Foundation

/// 1.65 (A3): the steps behind the buttons of "Finish setup", one at a time,
/// and what came of the last one.
///
/// Outside the views on purpose. The folder panel and the keychain dialog take
/// the keyboard focus, and macOS then closes the popover the button was in. So
/// a step starts from `MacSetupWindow`, and its result is shown there and in
/// the popover's card, which both draw this object.
@MainActor
public final class MacSetupController: ObservableObject {
    public static let shared = MacSetupController()

    public enum Step: Equatable, Sendable {
        case choosingFolder, readingLogs, waitingForKeychain, checkingAgain

        /// nil while the folder panel is open: it speaks for itself.
        public var text: String? {
            switch self {
            case .choosingFolder: return nil
            case .readingLogs: return L10n.finishSetup.folderReading
            case .waitingForKeychain: return L10n.finishSetup.claudeWaiting
            case .checkingAgain: return L10n.finishSetup.checking
            }
        }
    }

    public enum Message: Equatable, Sendable {
        case folderDone, folderDoneEmpty, folderCancelled, folderWrong, folderFailed
        /// The folder that was asked for, as Settings writes it ("~/.codex/").
        case folderWrongDirectory(String)
        /// 1.65: the rest was kept, and macOS did not save these ("~/.codex").
        case folderNotSaved([String])
        case toolFoldersNotSelected
        case claudeAllowed, claudeDeclined, claudeUnanswered, claudeExpired, claudeNotFound
        case toolsStillSignedOut

        public var text: String {
            switch self {
            case .folderDone: return L10n.finishSetup.folderDone
            case .folderDoneEmpty: return L10n.finishSetup.folderDoneEmpty
            case .folderCancelled: return L10n.finishSetup.folderCancelled
            case .folderWrong: return L10n.finishSetup.folderWrong
            case .folderFailed: return L10n.finishSetup.folderFailed
            case .folderWrongDirectory(let path): return L10n.folderAccess.wrongDirectory(path)
            case .folderNotSaved(let folders): return L10n.finishSetup.folderNotSaved(L10n.joinedList(folders))
            case .toolFoldersNotSelected: return L10n.finishSetup.folderPanelTools(L10n.folderAccess.panelPrompt)
            case .claudeAllowed: return L10n.finishSetup.claudeAllowed
            case .claudeDeclined: return L10n.collectorStatus.keychainDeniedHint
            case .claudeUnanswered: return L10n.finishSetup.claudeUnanswered
            case .claudeExpired: return L10n.finishSetup.claudeExpired
            case .claudeNotFound: return L10n.providerConfig.claudeReadFailed
            case .toolsStillSignedOut: return L10n.finishSetup.toolsStill
            }
        }

        public var isSuccess: Bool {
            switch self {
            case .folderDone, .folderDoneEmpty, .claudeAllowed: return true
            default: return false
            }
        }

        /// Says how its row is now, not what a click did, so it goes with the
        /// row: somebody signed in since, or answered the dialog.
        public var needsItsRow: Bool {
            switch self {
            case .toolsStillSignedOut, .claudeUnanswered, .claudeDeclined: return true
            default: return false
            }
        }
    }

    @Published public private(set) var step: Step?
    @Published public private(set) var message: Message?
    /// A refresh that a step started has not finished.
    @Published public private(set) var isFollowingUp = false
    /// A collector pass has said how each tool is since the last step.
    @Published public private(set) var toolsWereChecked = false
    /// What was just given, until a collector pass that began after it has
    /// looked at its tools (`Settled.tools`).
    @Published public private(set) var settled: Set<MacSetupChecklist.Settled> = []

    /// The running step, so that tests can wait for it.
    private(set) var running: Task<Void, Never>?
    /// A step can start while the refresh after the one before still runs.
    private var followUps = 0 { didSet { isFollowingUp = followUps > 0 } }
    /// 1.65: what in `settled` the next collector pass may end. The refresh
    /// that ran when it was given has ended since, so that pass is newer.
    private var awaitingAPass: Set<MacSetupChecklist.Settled> = []
    /// 1.65: the collector passes, while something is settled. The
    /// controller's own, not the window's: the window may be closed by then,
    /// and the popover's card reads `settled` too.
    private var passes: AnyCancellable?

    init() {}

    /// What the steps act on: `AppState.setupActions` in the app, closures that
    /// record in tests.
    public struct Actions {
        /// This Mac may be read, by a runtime that reads it.
        var allowed: @MainActor () -> Bool
        /// Settings › Privacy does not keep CLI Pulse away from Claude Code's login.
        var mayAskForClaudeLogin: @MainActor () -> Bool
        /// Shows the window in front of every other app, and returns it.
        var showWindow: @MainActor () -> NSWindow
        /// Brings the window back if it is still open.
        var bringWindowBack: @MainActor () -> Void
        var askForFolder: @MainActor (FolderRequest, NSWindow) async -> FolderRequestAnswer
        var askForClaudeLogin: @Sendable () async -> ClaudeCredentials.LoginAnswer
        var folderAccessChanged: @MainActor () -> Void
        /// False when both tools' logs were read and held no usage
        /// (`mayHoldUsage`); nil when they may not be read.
        var rescanLogs: @MainActor () async -> Bool?
        /// Until the refresh that may be running has ended.
        var waitForRefresh: @MainActor () async -> Void
        var refresh: @MainActor () async -> Void
        /// 1.65: the outcomes of each collector pass from now on, as it
        /// publishes them. `refresh` may publish none: offline, out of time,
        /// or skipped behind another refresh.
        var collectorPasses: @MainActor () -> AnyPublisher<[ProviderKind: CollectorOutcome], Never>
        var toolsSignedOut: @MainActor () -> Bool
    }

    // MARK: - The steps

    public func chooseFolder(_ request: FolderRequest, _ actions: Actions) {
        guard begin(.choosingFolder, actions) else { return }
        let window = actions.showWindow()
        running = Task {
            let answer = await actions.askForFolder(request, window)
            switch answer {
            case .cancelled:
                finish(.folderCancelled)
            case .failed:
                finish(.folderFailed)
            case .wrongFolder:
                finish(Self.wrongFolder(request))
            case .grantedOther:
                // Kept: something else can be read now, if not what was asked for.
                settle(.folders, actions)
                actions.folderAccessChanged()
                finish(Self.wrongFolder(request))
                await followUp(actions)
            case .granted, .partlyGranted:
                settle(.folders, actions)
                actions.folderAccessChanged()
                step = .readingLogs
                let foundUsage = await actions.rescanLogs()
                finish(Self.granted(answer, request, foundUsage: foundUsage))
                if foundUsage != nil {
                    await followUp(actions)
                } else {
                    // nil: "Not now" was chosen meanwhile. The folder is kept
                    // and nothing is read: no pass comes, and no row is drawn.
                    unsettle(.folders)
                }
            }
        }
    }

    public func connectClaude(_ actions: Actions) {
        guard actions.mayAskForClaudeLogin(), begin(.waitingForKeychain, actions) else { return }
        _ = actions.showWindow()
        running = Task {
            let answer = await actions.askForClaudeLogin()
            // The dialog was another program's, and focus went there.
            actions.bringWindowBack()
            switch answer {
            case .allowed:
                settle(.claudeLogin, actions)
                finish(.claudeAllowed)
                await followUp(actions)
            case .declined: finish(.claudeDeclined)
            case .waiting: finish(.claudeUnanswered)
            case .expired:
                // The answer was given, and only Claude Code can renew the
                // login: its row must not go on asking for the click.
                settle(.claudeLogin, actions)
                finish(.claudeExpired)
                await followUp(actions)
            case .notFound: finish(.claudeNotFound)
            }
        }
    }

    /// Opens no window: no dialog of the system's comes with it, so the popover
    /// stays.
    public func checkAgain(_ actions: Actions) {
        guard begin(.checkingAgain, actions) else { return }
        running = Task {
            await lookAgain(actions)
            finish(actions.toolsSignedOut() ? .toolsStillSignedOut : nil)
        }
    }

    // MARK: - What the window tells

    func windowClosed() { message = nil }

    func outcomesArrived(_ outcomes: [ProviderKind: CollectorOutcome] = [:]) {
        toolsWereChecked = true
        // Somebody did what it says, ran claude and pressed ⌘R.
        if message == .claudeExpired, outcomes[.claude] == .producedData { message = nil }
    }

    // MARK: - Pieces

    /// "It found no Claude Code or Codex usage" may be said only when both could
    /// be read: somebody who chose .claude has not shown CLI Pulse Codex's logs.
    nonisolated static func mayHoldUsage(_ scan: CostUsageScanResult, unreadableLogs: Set<String>) -> Bool {
        !scan.entries.isEmpty || !unreadableLogs.isEmpty
    }

    /// False when the step may not start: nothing may be read, or one is
    /// running. A click then, a second one of a double click too, finds the
    /// window instead of a second panel or dialog.
    private func begin(_ next: Step, _ actions: Actions) -> Bool {
        guard actions.allowed() else { return false }
        guard step == nil else {
            if step != .checkingAgain { _ = actions.showWindow() }
            return false
        }
        step = next
        message = nil
        toolsWereChecked = false
        return true
    }

    private func finish(_ message: Message?) {
        self.message = message
        step = nil
    }

    /// 1.65: `what` was just given, and stays settled until a collector pass
    /// that began after it has looked at its tools. It used to end with the
    /// refresh the step started, and that refresh may publish no outcomes:
    /// offline it fails its health check. The denial from before came back
    /// next to "CLI Pulse can read your Claude Code login now".
    private func settle(_ what: MacSetupChecklist.Settled, _ actions: Actions) {
        settled.insert(what)
        // Given again: the refresh that is running now began before this.
        awaitingAPass.remove(what)
        // Every time: the tests give each step its own actions. In the app
        // they are the same `AppState`'s, and nothing is missed meanwhile.
        passes = actions.collectorPasses().sink { [weak self] outcomes in self?.passArrived(outcomes) }
    }

    private func unsettle(_ what: MacSetupChecklist.Settled) {
        settled.remove(what)
        awaitingAPass.remove(what)
        if settled.isEmpty { passes = nil }
    }

    /// A collector pass published its outcomes. One without a tool's outcome
    /// did not look at it: the tool is not set up, and has no row.
    private func passArrived(_ outcomes: [ProviderKind: CollectorOutcome]) {
        for what in awaitingAPass where what.tools.contains(where: { outcomes[$0] != nil }) {
            unsettle(what)
        }
    }

    /// What a grant is said to be.
    private static func granted(_ answer: FolderRequestAnswer, _ request: FolderRequest, foundUsage: Bool?) -> Message {
        // What was not saved first: nothing else on screen says it.
        if case .partlyGranted(let notSaved) = answer { return .folderNotSaved(notSaved) }
        // One named folder may hold no logs at all, so "no usage" would
        // answer a question nobody asked.
        if case .directory = request { return .folderDone }
        return foundUsage == false ? .folderDoneEmpty : .folderDone
    }

    /// A background refresh: it never shows a dialog, and the login or the
    /// folder it needed is there now.
    private func followUp(_ actions: Actions) async {
        followUps += 1
        await lookAgain(actions)
        followUps -= 1
    }

    /// Only what this refresh brings counts as a look. The one that was running
    /// began before the step, and knows nothing of it.
    private func lookAgain(_ actions: Actions) async {
        await actions.waitForRefresh()
        toolsWereChecked = false
        // All that is settled now was given before the refresh that starts
        // here, so any pass from now on may end it, this refresh's or a later
        // one's (the timer, Refresh).
        awaitingAPass = settled
        await actions.refresh()
    }

    private static func wrongFolder(_ request: FolderRequest) -> Message {
        switch request {
        case .home: return .folderWrong
        case .toolFolders: return .toolFoldersNotSelected
        case .directory(let directory): return .folderWrongDirectory(directory.path)
        }
    }
}

extension AppState {
    /// The buttons of "Finish setup", on this Mac.
    public func setupActions(privacy: PrivacySettings = .shared) -> MacSetupController.Actions {
        let runtimeEnvironment = self.runtimeEnvironment
        return MacSetupController.Actions(
            allowed: {
                runtimeEnvironment.capabilities.allowsLiveCollection && self.setupInputs(privacy: privacy).mayReadThisMac
            },
            mayAskForClaudeLogin: { !privacy.skipsClaudeKeychainOnItsOwn },
            showWindow: { MacSetupWindow.shared.show(self) },
            bringWindowBack: { MacSetupWindow.shared.bringBack() },
            askForFolder: { request, window in
                await BookmarkManager.shared.requestAccess(request, sheetOn: window)
            },
            askForClaudeLogin: {
                await RuntimeProtectedProviderAction.perform(runtimeEnvironment: runtimeEnvironment) {
                    await withCheckedContinuation { (answered: CheckedContinuation<ClaudeCredentials.LoginAnswer, Never>) in
                        // A GCD thread: the wait for the person's answer, up to
                        // two minutes, must not take one of the few that run
                        // every other task.
                        DispatchQueue.global(qos: .userInitiated).async {
                            answered.resume(returning: ClaudeCredentials.connectKeepingLogin())
                        }
                    }
                } ?? .notFound
            },
            folderAccessChanged: { self.updateScannerFolderAccess() },
            rescanLogs: {
                guard let scan = await self.rescanLogs() else { return nil }
                return MacSetupController.mayHoldUsage(
                    scan, unreadableLogs: CostUsageScanner.logProvidersWithoutUsableFolderAccess())
            },
            waitForRefresh: { _ = await self.waitForCurrentRefresh() },
            refresh: { await self.refreshAll() },
            // Without the outcomes already there: they are from before.
            collectorPasses: { self.$collectorOutcomes.dropFirst().eraseToAnyPublisher() },
            toolsSignedOut: {
                self.setupRows(on: .window, privacy: privacy).contains { row in
                    if case .tools(_, .signedOut) = row { return true }
                    return false
                }
            })
    }
}
#endif
