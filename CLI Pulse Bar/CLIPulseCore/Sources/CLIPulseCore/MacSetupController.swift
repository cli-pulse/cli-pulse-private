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
    /// What was just given, until the refresh after it has looked at the tools.
    @Published public private(set) var settled: Set<MacSetupChecklist.Settled> = []

    /// The running step, so that tests can wait for it.
    private(set) var running: Task<Void, Never>?
    /// A step can start while the refresh after the one before still runs.
    private var followUps = 0 { didSet { isFollowingUp = followUps > 0 } }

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
                settled.insert(.folders)
                actions.folderAccessChanged()
                finish(Self.wrongFolder(request))
                await followUp(actions)
                settled.remove(.folders)
            case .granted:
                settled.insert(.folders)
                actions.folderAccessChanged()
                step = .readingLogs
                let foundUsage = await actions.rescanLogs()
                // One named folder may hold no logs at all, so "no usage" would
                // answer a question nobody asked.
                var askedForLogs = true
                if case .directory = request { askedForLogs = false }
                finish(askedForLogs && foundUsage == false ? .folderDoneEmpty : .folderDone)
                // nil: "Not now" was chosen meanwhile. The folder is kept and
                // nothing is read.
                if foundUsage != nil { await followUp(actions) }
                settled.remove(.folders)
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
                settled.insert(.claudeLogin)
                finish(.claudeAllowed)
                await followUp(actions)
                settled.remove(.claudeLogin)
            case .declined: finish(.claudeDeclined)
            case .waiting: finish(.claudeUnanswered)
            case .expired:
                // The answer was given, and only Claude Code can renew the
                // login: its row must not go on asking for the click.
                settled.insert(.claudeLogin)
                finish(.claudeExpired)
                await followUp(actions)
                settled.remove(.claudeLogin)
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
            toolsSignedOut: {
                self.setupRows(on: .window, privacy: privacy).contains { row in
                    if case .tools(_, .signedOut) = row { return true }
                    return false
                }
            })
    }
}
#endif
