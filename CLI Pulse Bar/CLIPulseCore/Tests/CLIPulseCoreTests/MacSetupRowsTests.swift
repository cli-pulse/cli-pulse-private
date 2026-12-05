#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): which rows "Finish setup" draws, and what its window shows.
final class MacSetupRowsTests: XCTestCase {
    private typealias Row = MacSetupChecklist.Row
    private typealias Inputs = MacSetupChecklist.Inputs

    private static let enabled: Set<ProviderKind> = [.claude, .codex, .gemini, .cursor]

    private func inputs(
        mayRead: Bool = true, lacksFolders: Bool = false, _ outcomes: [ProviderKind: CollectorOutcome] = [:],
        enabled: Set<ProviderKind> = MacSetupRowsTests.enabled, shown: Set<ProviderKind> = [],
        measured: Set<ProviderKind>? = nil,
        foundUsage: Bool = false, skipsKeychain: Bool = false, settled: Set<MacSetupChecklist.Settled> = []
    ) -> Inputs {
        Inputs(
            mayReadThisMac: mayRead, lacksEveryLogFolder: lacksFolders, outcomes: outcomes, enabledKinds: enabled,
            shownKinds: shown, measuredKinds: measured, scanFoundUsage: foundUsage, skipsClaudeKeychain: skipsKeychain,
            settled: settled)
    }

    private func rows(_ inputs: Inputs, on surface: MacSetupChecklist.Surface = .overview) -> [Row] {
        MacSetupChecklist.rows(inputs, on: surface)
    }

    private let needsApproval: [ProviderKind: CollectorOutcome] = [.claude: .notReady(.keychainApprovalNeeded)]

    // MARK: - The rows

    func testTheFolderIsAskedForBeforeAnythingHasRun() {
        XCTAssertEqual(rows(inputs(lacksFolders: true)), [.folderAccess])
        XCTAssertEqual(rows(inputs()), [])
        // It stays while something else has figures: the logs are still unread.
        XCTAssertEqual(rows(inputs(lacksFolders: true, shown: [.cursor])), [.folderAccess])
    }

    func testNothingIsAskedOnAMacThatMayNotBeRead() {
        let everything = inputs(
            mayRead: false, lacksFolders: true,
            [.claude: .notReady(.keychainDenied), .codex: .notReady(.missingCredentials)])
        for surface in MacSetupChecklist.Surface.allCases {
            XCTAssertEqual(rows(everything, on: surface), [])
        }
        XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(everything))
    }

    func testTheClaudeRow() {
        XCTAssertEqual(rows(inputs(needsApproval)), [.claudeLogin(declined: false)])
        XCTAssertEqual(rows(inputs([.claude: .notReady(.keychainDenied)])), [.claudeLogin(declined: true)])
        XCTAssertEqual(rows(inputs(lacksFolders: true, needsApproval)), [.folderAccess, .claudeLogin(declined: false)])

        for outcome: CollectorOutcome in [
            .producedData, .ranButEmpty, .disabled, .failed(.auth), .notReady(.unknown), .notReady(.notInstalled),
            .notReady(.missingCredentials), .notReady(.sharedCredentialTaken), .notReady(.notConnected),
            .notReady(.strictPrivacyModeKeychain),
        ] {
            XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(inputs([.claude: outcome])), "\(outcome)")
        }
        XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(inputs()), "no pass has said how Claude is")
        // Another tool's item is not behind this button.
        XCTAssertEqual(rows(inputs([.codex: .notReady(.keychainApprovalNeeded)])), [])
    }

    /// The button on the Claude card asks `claudeLoginDeclined` too, so that a
    /// switch turned on, or Claude turned off, takes both away at once.
    func testTheClaudeButtonGoesWithTheSwitchAndTheProvider() {
        XCTAssertEqual(MacSetupChecklist.claudeLoginDeclined(inputs(needsApproval)), false, "control")
        XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(inputs(needsApproval, skipsKeychain: true)))
        XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(inputs(needsApproval, enabled: [.codex])))
        XCTAssertEqual(rows(inputs(needsApproval, skipsKeychain: true)), [])
        XCTAssertEqual(rows(inputs(needsApproval, enabled: [.codex])), [])
    }

    func testTheClaudeCardSaysItInstead() {
        let withCard = inputs(needsApproval, shown: [.claude], foundUsage: true)
        XCTAssertEqual(rows(withCard, on: .providers), [])
        for surface: MacSetupChecklist.Surface in [.overview, .settings, .window] {
            XCTAssertEqual(rows(withCard, on: surface), [.claudeLogin(declined: false)])
        }
        XCTAssertEqual(
            rows(inputs(needsApproval, shown: [.codex]), on: .providers), [.claudeLogin(declined: false)],
            "another tool's card does not say it")
    }

    func testTheToolsRow() {
        let signedOut: [ProviderKind: CollectorOutcome] = [
            .codex: .notReady(.missingCredentials), .gemini: .notReady(.missingCredentials),
        ]
        // Not Gemini: for most people its CLI has no sign-in left that works.
        XCTAssertEqual(rows(inputs(signedOut)), [.tools([.codex], .signedOut)])
        XCTAssertEqual(rows(inputs([.gemini: .notReady(.missingCredentials)])), [])

        let noAccess: [ProviderKind: CollectorOutcome] = [
            .codex: .notReady(.folderAccess), .gemini: .notReady(.folderAccess),
        ]
        XCTAssertEqual(rows(inputs(noAccess)), [.tools([.codex, .gemini], .noAccess)])
        XCTAssertEqual(
            rows(inputs([.codex: .notReady(.missingCredentials), .gemini: .notReady(.folderAccess)])),
            [.tools([.gemini], .noAccess)], "the folder helps both")
        XCTAssertEqual(rows(inputs(noAccess, enabled: [.claude, .gemini])), [.tools([.gemini], .noAccess)])

        XCTAssertEqual(rows(inputs(lacksFolders: true, noAccess)), [.folderAccess], "one button for one folder")
        // Someone with data is not told to sign in to a tool they do not use.
        XCTAssertEqual(rows(inputs(signedOut, shown: [.cursor])), [])
        XCTAssertEqual(rows(inputs(signedOut, foundUsage: true)), [])
        // A quota nobody measured draws a card and is not data.
        XCTAssertEqual(rows(inputs(signedOut, shown: [.cursor], measured: [])), [.tools([.codex], .signedOut)])
        XCTAssertEqual(rows(inputs(needsApproval, shown: [.claude], measured: []), on: .providers), [], "its card says it")
        // Cursor needs its own window, so it is never in this list.
        XCTAssertEqual(rows(inputs([.cursor: .notReady(.missingCredentials)])), [])
    }

    /// The outcomes are from before the step until the refresh after it ends.
    func testWhatWasJustGivenIsNotAskedForAgain() {
        // A new Mac's first pass, and then the home folder.
        let noAccess: [ProviderKind: CollectorOutcome] = [
            .codex: .notReady(.folderAccess), .gemini: .notReady(.folderAccess),
        ]
        XCTAssertEqual(rows(inputs(noAccess)), [.tools([.codex, .gemini], .noAccess)], "control")
        XCTAssertEqual(rows(inputs(noAccess, settled: [.claudeLogin])), [.tools([.codex, .gemini], .noAccess)])
        for surface in MacSetupChecklist.Surface.allCases {
            XCTAssertEqual(rows(inputs(noAccess, settled: [.folders]), on: surface), [])
        }
        XCTAssertEqual(rows(inputs([.codex: .notReady(.missingCredentials)], settled: [.folders])), [])
        // Another folder than the one the logs are in: still asked for.
        XCTAssertEqual(rows(inputs(lacksFolders: true, noAccess, settled: [.folders])), [.folderAccess])

        // "Always Allow". The Claude card's button goes with the row.
        for reason: CollectorNotReadyReason in [.keychainApprovalNeeded, .keychainDenied] {
            let before = inputs([.claude: .notReady(reason)], settled: [.folders])
            XCTAssertNotNil(MacSetupChecklist.claudeLoginDeclined(before), "control")
            let after = inputs([.claude: .notReady(reason)], settled: [.claudeLogin])
            XCTAssertNil(MacSetupChecklist.claudeLoginDeclined(after))
            XCTAssertEqual(rows(after), [])
        }
    }

    func testAtMostThreeRowsInTheSameOrder() {
        let claude: [CollectorOutcome?] = [
            nil, .producedData, .notReady(.keychainApprovalNeeded), .notReady(.keychainDenied), .notReady(.unknown),
        ]
        let tool: [CollectorOutcome?] = [nil, .notReady(.missingCredentials), .notReady(.folderAccess), .failed(.network)]
        func rank(_ row: Row) -> Int {
            switch row {
            case .folderAccess: return 0
            case .claudeLogin: return 1
            case .tools: return 2
            }
        }
        var most = 0
        for claudeOutcome in claude {
            for codex in tool {
                for gemini in tool {
                    for (lacksFolders, foundUsage, skips) in [
                        (false, false, false), (true, false, false), (false, true, false), (true, true, false), (false, false, true),
                    ] {
                        for shown: Set<ProviderKind> in [[], [.claude], [.cursor]] {
                            for surface in MacSetupChecklist.Surface.allCases {
                                var outcomes: [ProviderKind: CollectorOutcome] = [:]
                                outcomes[.claude] = claudeOutcome
                                outcomes[.codex] = codex
                                outcomes[.gemini] = gemini
                                let ranks = rows(
                                    inputs(lacksFolders: lacksFolders, outcomes, shown: shown, foundUsage: foundUsage,
                                           skipsKeychain: skips),
                                    on: surface).map(rank)
                                XCTAssertEqual(ranks, Array(Set(ranks)).sorted())
                                most = max(most, ranks.count)
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(most, 2, "the folder row stands for the tools' folders, so no more than two are ever up at once")
    }

    // MARK: - The window

    func testTheWindowsPhases() {
        func phase(
            mayRead: Bool = true, step: MacSetupController.Step? = nil, rows: Bool = false, following: Bool = false,
            message: MacSetupController.Message? = nil, checked: Bool = false
        ) -> MacSetupWindowPhase {
            .of(mayReadThisMac: mayRead, step: step, hasRows: rows, isFollowingUp: following, message: message,
                toolsWereChecked: checked)
        }
        XCTAssertEqual(phase(step: .choosingFolder, rows: true), .working)
        XCTAssertEqual(phase(step: .readingLogs, checked: true), .working)
        XCTAssertEqual(phase(rows: true, following: true, checked: true), .rows)
        XCTAssertEqual(phase(following: true, message: .folderDone), .checking)
        XCTAssertEqual(phase(following: true, checked: true), .checking, "it says it is done while a refresh runs")
        XCTAssertEqual(phase(message: .folderDone, checked: true), .done)
        // The pass timed out, or the Mac is offline: Claude was never looked at.
        XCTAssertEqual(phase(message: .folderDone), .unchecked)
        XCTAssertEqual(phase(), .unchecked)
        // Settings' own folder rows: a cancel is the answer, not a success.
        XCTAssertEqual(phase(message: .folderCancelled), .answered)
        XCTAssertEqual(phase(message: .claudeExpired, checked: true), .answered, "a green check over an expired login")
        XCTAssertEqual(phase(message: .folderNotSaved(["~/.codex"]), checked: true), .answered,
                       "a green check over a folder macOS did not save")
        // The row has gone since: somebody answered the dialog.
        XCTAssertEqual(phase(message: .claudeUnanswered, checked: true), .done)
        XCTAssertEqual(phase(message: .toolsStillSignedOut, checked: true), .done, "somebody signed in since")
        XCTAssertEqual(phase(message: .claudeDeclined), .unchecked)
        // Signed out, "Not now" or Demo while the window is open.
        XCTAssertEqual(phase(mayRead: false, rows: true, checked: true), .closed)
        XCTAssertEqual(phase(mayRead: false, message: .folderDone, checked: true), .closed)
        XCTAssertEqual(phase(mayRead: false, step: .waitingForKeychain), .working, "the panel or the dialog is still up")
    }
}
#endif
