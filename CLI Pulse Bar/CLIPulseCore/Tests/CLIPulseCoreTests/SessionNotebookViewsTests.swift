#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// What the session notebook's views (1.66) are built from: a card's usage,
/// the folder checks the live workbench caches, and the QA renders' sample.
/// Every key, folder and text here is made up.
final class SessionNotebookViewsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    private func card(
        key: String, tool: SessionTool = .claude, aliases: [String] = [],
        state: SessionDigestState = .idle, waitReason: SessionWaitReason? = nil
    ) throws -> SessionWorkbench.Card {
        let digest = SessionDigest(
            key: key, aliasKeys: aliases, tool: tool, sessionId: "s1", cwd: "/work/app",
            state: state, stateSince: now, waitReason: waitReason, lastActivity: now, origin: .terminal, logPaths: [])
        let workbench = SessionWorkbench.make(
            digests: [digest], options: .init(), note: { _, _ in .init() }, projectNote: { _ in "" },
            folderExists: { _ in false })
        return try XCTUnwrap(workbench.projects.first?.cards.first)
    }

    private func entry(
        _ provider: ProviderKind, _ session: String, daysAgo: Int = 0, input: Int, output: Int, cost: Double?
    ) -> CostUsageScanResult.SessionEntry {
        CostUsageScanResult.SessionEntry(
            provider: provider.rawValue, session: session,
            date: DayKey.string(from: now.addingTimeInterval(-Double(daysAgo) * 86_400)),
            model: "model-a", inputTokens: input, cachedTokens: 0, outputTokens: output, costUSD: cost)
    }

    // MARK: - Badge

    @MainActor
    func testEveryReasonHasItsOwnBadge() throws {
        var texts: Set<String> = [L10n.sessionNotebook.stateNeedsYou]
        for reason in SessionWaitReason.allCases {
            let card = try card(key: "claude:x/a", state: reason == .error ? .errored : .needsYou, waitReason: reason)
            XCTAssertEqual(card.badgeText, reason.notebookText)
            XCTAssertEqual(card.badgeHelp, "", "\(reason): the badge says it")
            texts.insert(card.badgeText)
        }
        XCTAssertEqual(texts.count, SessionWaitReason.allCases.count + 1, "each its own, none \"Your turn\"")
        for state in SessionDigestState.allCases {
            XCTAssertEqual(try card(key: "claude:x/a", state: state).badgeText, state.notebookText, "\(state)")
        }
    }

    /// What isn't known is said: a wait with no reason, a tool that may be an
    /// approval, and a Codex session, whose log has no approval prompts.
    @MainActor
    func testTheBadgesHelpSaysWhatIsNotKnown() throws {
        func help(_ state: SessionDigestState, _ tool: SessionTool) throws -> String {
            try card(key: "x", tool: tool, state: state).badgeHelp
        }
        XCTAssertEqual(try help(.needsYou, .claude), L10n.sessionNotebook.stateNeedsYouHelp)
        XCTAssertEqual(try help(.toolOrApproval, .claude), L10n.sessionNotebook.stateToolOrApprovalHelp)
        XCTAssertEqual(try help(.working, .codex), L10n.sessionNotebook.stateWorkingCodexHelp)
        XCTAssertEqual(try help(.working, .claude), "", "Claude Code records its approval prompts")
        XCTAssertEqual(try help(.idle, .codex), "")
    }

    // MARK: - Usage

    @MainActor
    func testACardsUsageIsItsOwnAndItsEarlierLogsOverThePanelsDays() throws {
        let card = try card(key: "claude:x/new", aliases: ["claude:x/old"])
        let entries = [
            entry(.claude, "claude:x/new", input: 100, output: 50, cost: 1.0),
            // The first day of the window: today and the 29 before.
            entry(.claude, "claude:x/old", daysAgo: SessionUsageRanking.windowDays - 1, input: 10, output: 5, cost: 0.5),
            // Not the card's: another session, the same key under another
            // tool, and a day past the panel's window.
            entry(.claude, "claude:x/other", input: 9_000, output: 9_000, cost: 90),
            entry(.codex, "claude:x/new", input: 7_000, output: 7_000, cost: 70),
            entry(.claude, "claude:x/new", daysAgo: SessionUsageRanking.windowDays,
                  input: 5_000, output: 5_000, cost: 50),
        ]
        let usage = try XCTUnwrap(card.usage(in: entries, todayKey: DayKey.string(from: now), showsCost: true))
        XCTAssertEqual(usage.text, "model-a · " + L10n.sessionHistory.io(CostFormatter.formatUsage(165)))
        XCTAssertEqual(usage.costText, CostFormatter.format(1.5, approximate: false, atLeast: false))
        XCTAssertEqual(usage.costHelp, "")

        let hidden = try XCTUnwrap(card.usage(in: entries, todayKey: DayKey.string(from: now), showsCost: false))
        XCTAssertNil(hidden.costText, "no cost while costs are hidden")
        XCTAssertNil(card.usage(in: [], todayKey: DayKey.string(from: now), showsCost: true))
    }

    @MainActor
    func testACodexCardsUsageIsCodexs() throws {
        let card = try card(key: "codex:t1", tool: .codex)
        let usage = card.usage(
            in: [entry(.codex, "codex:t1", input: 20, output: 2, cost: nil)],
            todayKey: DayKey.string(from: now), showsCost: true)
        XCTAssertEqual(usage?.costText, L10n.providerPanel.noRate, "tokens with no rate")
    }

    // MARK: - Folder checks

    @MainActor
    func testAFolderIsCheckedAgainOnlyAfterItsTimeIsUp() {
        var clock = now
        var checks: [String] = []
        var there: Set<String> = ["/work/app"]
        let cache = SessionFolderChecks(check: { checks.append($0); return there.contains($0) }, now: { clock })
        XCTAssertTrue(cache.exists("/work/app"))
        XCTAssertFalse(cache.exists("/work/gone"))
        there = []
        clock = now.addingTimeInterval(SessionFolderChecks.lifetime - 1)
        XCTAssertTrue(cache.exists("/work/app"), "kept")
        XCTAssertEqual(checks, ["/work/app", "/work/gone"])
        clock = now.addingTimeInterval(SessionFolderChecks.lifetime)
        XCTAssertFalse(cache.exists("/work/app"), "checked again")
        // A clock set back does not keep an answer for longer.
        clock = now.addingTimeInterval(-60)
        there = ["/work/app"]
        XCTAssertTrue(cache.exists("/work/app"))
        XCTAssertEqual(checks.count, 4)
    }

    @MainActor
    func testTheFolderChecksForgetEverythingPastTheirLimit() {
        var checks = 0
        let cache = SessionFolderChecks(check: { _ in checks += 1; return true }, now: { self.now })
        for index in 0..<SessionFolderChecks.limit { _ = cache.exists("/work/\(index)") }
        _ = cache.exists("/work/0")
        XCTAssertEqual(checks, SessionFolderChecks.limit, "all kept up to the limit")
        _ = cache.exists("/work/new")
        _ = cache.exists("/work/1")
        XCTAssertEqual(checks, SessionFolderChecks.limit + 2, "forgotten past it")
    }

    // MARK: - Where it shows

    func testTheTabShowsTheNotebookOnlyWhileThisMacMayBeRead() {
        for on in [false, true] {
            for dismissed in [false, true] {
                XCTAssertEqual(
                    SessionNotebookSurface.forTab(notebookOn: on, mayReadThisMac: false, inviteDismissed: dismissed),
                    .list, "on \(on), dismissed \(dismissed)")
            }
        }
        XCTAssertEqual(SessionNotebookSurface.forTab(notebookOn: true, mayReadThisMac: true, inviteDismissed: false), .board)
        XCTAssertEqual(SessionNotebookSurface.forTab(notebookOn: true, mayReadThisMac: true, inviteDismissed: true), .board)
        XCTAssertEqual(SessionNotebookSurface.forTab(notebookOn: false, mayReadThisMac: true, inviteDismissed: false), .invite)
        XCTAssertEqual(SessionNotebookSurface.forTab(notebookOn: false, mayReadThisMac: true, inviteDismissed: true), .list)
    }

    /// The Sessions tab and the window ask the same question before they show
    /// anything: whether CLI Pulse may read this Mac now.
    func testTheTabAndTheWindowGoByWhetherThisMacMayBeRead() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("CLI Pulse Bar")
        let tab = try String(contentsOf: app.appendingPathComponent("SessionsTab.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(tab.contains("switch SessionNotebookSurface.forTab( notebookOn: privacy.sessionNotebook, "
            + "mayReadThisMac: state.mayReadThisMac, inviteDismissed: notebookInviteDismissed )"))
        XCTAssertEqual(tab.components(separatedBy: "SessionWorkbenchView(").count - 1, 2, "the tab and the window")
        XCTAssertEqual(tab.components(separatedBy: "SessionWorkbenchView( hidePersonalInfo: hidePersonalInfo, "
            + "numbers: state.projectNameNumbers(hidePersonalInfo: hidePersonalInfo),").count - 1, 2,
            "both follow Hide personal information")
        let window = try XCTUnwrap(tab.range(of: "struct SessionNotebookWindowContent: View {"))
        XCTAssertTrue(tab[window.upperBound...].contains(
            "@AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false"))
        XCTAssertTrue(tab[window.upperBound...].contains(
            "SessionNotebookWindow { if !state.mayReadThisMac { EmptyStateView("))
        let scenes = try String(contentsOf: app.appendingPathComponent("CLIPulseBarApp.swift"), encoding: .utf8)
        XCTAssertTrue(scenes.contains("Window(L10n.sessionNotebook.windowTitle, id: SessionWorkbenchView.windowID)"))
        let privacy = try String(contentsOf: app.appendingPathComponent("PrivacySettingsSection.swift"), encoding: .utf8)
        XCTAssertTrue(privacy.contains("SessionNotebookSettingsRows(mayReadThisMac: state.mayReadThisMac)"))
    }

    /// Turned on anywhere, the notebook doesn't invite again once it is
    /// turned off; and the live board knows when the logs are still being read.
    func testTurningTheNotebookOnAnywhereEndsTheInvitation() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let app = tests.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CLI Pulse Bar")
        func read(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let tab = try read(app.appendingPathComponent("SessionsTab.swift"))
        XCTAssertTrue(tab.contains("onTurnOn: { privacy.sessionNotebook = true notebookInviteDismissed = true }"))
        XCTAssertTrue(tab.contains("onTurnOn: { privacy.sessionNotebook = true inviteDismissed = true }"))
        let views = try read(tests.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionNotebookViews.swift"))
        XCTAssertTrue(views.contains("set: { on in privacy.sessionNotebook = on"))
        XCTAssertTrue(views.contains("if on { inviteDismissed = true }"))
        XCTAssertTrue(views.contains("reading: !feed.hasRead,"))
        XCTAssertTrue(views.contains("lacksFolderAccess: workbench.projects.isEmpty && "
            + "CostUsageScanner.lacksEveryLogFolder(CostUsageScanner.logProvidersWithoutFolderAccess()),"))
    }

    /// The live board passes on what is typed, and neither draws the field nor
    /// says "no match" while personal information is hidden.
    func testTheFieldFiltersTheBoardUnlessPersonalInformationIsHidden() throws {
        let views = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionNotebookViews.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(views.contains("hidePersonalInfo: hidePersonalInfo, numbers: numbers, query: query))"))
        XCTAssertTrue(views.contains("query: $query)"))
        XCTAssertTrue(views.contains(
            "if !hidePersonalInfo && (!workbench.projects.isEmpty || !query.isEmpty) { searchField }"))
        XCTAssertEqual(views.components(separatedBy: "searchField").count - 1, 2, "declared, and drawn there only")
        XCTAssertTrue(views.contains("filtering: !hidePersonalInfo && query.contains { !$0.isWhitespace }"))
    }

    /// What is typed is not lost when its card or section scrolls away: the
    /// next step is written as it goes, the project note's draft is kept on
    /// the board.
    func testTypedTextOutlivesTheLazyList() throws {
        let views = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionNotebookViews.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(views.contains(".onDisappear(perform: commit)"))
        XCTAssertTrue(views.contains("noteDraft = project.note ?? \"\" editingNote = project.id"))
        XCTAssertTrue(views.contains("ProjectNoteEditor(text: $noteDraft)"))
        XCTAssertTrue(views.contains("struct ProjectNoteEditor: View { @Binding private var text: String"))
    }

    /// The hand-off prompt carries the next step in the card's field, also
    /// one still being typed: the menu opens without ending the editing.
    func testTheHandOffPromptCarriesTheStepInTheField() throws {
        let views = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionNotebookViews.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(views.contains("commit() copy(handOff.prompt(nextStep: draft)) }"))
        // The stored step when nothing is typed.
        XCTAssertTrue(views.contains(".onAppear { draft = card.nextStep ?? \"\" baseline = draft }"))
    }

    /// Delete All Notes empties every open editor: none writes a deleted note
    /// back.
    func testDeletingAllNotesEmptiesTheOpenEditors() throws {
        let views = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore/SessionNotebookViews.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(views.contains(".onChange(of: store.deletions) { _ in editingNote = nil noteDraft = \"\" }"))
        XCTAssertTrue(views.contains(".onChange(of: store.deletions) { _ in draft = \"\" baseline = \"\" }"))
    }

    /// An exchange line with only one side shows that side, without an arrow.
    @MainActor
    func testTheExchangeLineShowsWhicheverSideThereIs() {
        func text(_ prompt: String?, _ answer: String?) -> String {
            SessionWorkbenchCardView.exchangeText(prompt: prompt, answer: answer)
        }
        XCTAssertEqual(text("Ask", "Answer"), L10n.sessionNotebook.exchange("Ask", "Answer"))
        XCTAssertEqual(text("Ask", nil), "Ask")
        XCTAssertEqual(text(nil, "Answer"), "Answer")
        XCTAssertEqual(text(nil, nil), "")
    }

    /// The empty board says why: still reading, no folder it may read, the
    /// text typed, then the filters, before "no sessions".
    @MainActor
    func testTheEmptyBoardSaysWhyItIsEmpty() {
        func text(_ reading: Bool, _ noAccess: Bool, _ filtering: Bool, _ waiting: Bool, _ automated: Int) -> String {
            SessionWorkbenchBoard.emptyText(
                reading: reading, lacksFolderAccess: noAccess, filtering: filtering, onlyWaiting: waiting,
                hiddenAutomated: automated)
        }
        XCTAssertEqual(text(true, true, true, true, 1), L10n.sessionNotebook.reading)
        XCTAssertEqual(text(false, true, true, true, 1), L10n.providers.grantAccessBody)
        XCTAssertEqual(text(false, false, true, true, 1), L10n.sessionNotebook.emptyFilter)
        XCTAssertEqual(text(false, false, false, true, 1), L10n.sessionNotebook.emptyWaiting)
        XCTAssertEqual(text(false, false, false, false, 1), L10n.sessionNotebook.emptyOnlyAutomated)
        XCTAssertEqual(text(false, false, false, false, 0), L10n.sessionNotebook.empty)
        XCTAssertEqual(Set([text(true, false, false, false, 0), text(false, true, false, false, 0),
                            text(false, false, true, false, 0), text(false, false, false, true, 0),
                            text(false, false, false, false, 1), text(false, false, false, false, 0)]).count, 6)
    }

    @MainActor
    func testTheFolderChecksForgetTheExpiredOnesFirst() {
        var clock = now
        var checks: [String] = []
        let cache = SessionFolderChecks(check: { checks.append($0); return true }, now: { clock })
        for index in 0..<(SessionFolderChecks.limit - 1) { _ = cache.exists("/work/\(index)") }
        clock = now.addingTimeInterval(SessionFolderChecks.lifetime - 1)
        _ = cache.exists("/work/fresh")
        clock = now.addingTimeInterval(SessionFolderChecks.lifetime + 0.5)
        _ = cache.exists("/work/new")
        checks = []
        _ = cache.exists("/work/fresh")
        XCTAssertEqual(checks, [], "a folder checked a moment ago is kept")
    }

    // MARK: - Next step

    func testTheNextStepIsWrittenOnlyWhenTheUserTypedSomethingNew() {
        XCTAssertEqual(NextStepDraft.toWrite(draft: "b", baseline: "a", canEdit: true), "b")
        XCTAssertEqual(NextStepDraft.toWrite(draft: "", baseline: "a", canEdit: true), "", "cleared")
        XCTAssertNil(NextStepDraft.toWrite(draft: "a", baseline: "a", canEdit: true),
                     "unchanged: an old note is not written back over a newer one")
        XCTAssertNil(NextStepDraft.toWrite(draft: "b", baseline: "a", canEdit: false), "hidden or read-only")
    }

    func testTheNextStepFieldFollowsTheNoteUntilTheUserTypes() {
        XCTAssertTrue(NextStepDraft.follows(draft: "a", baseline: "a", editing: false))
        XCTAssertTrue(NextStepDraft.follows(draft: "a", baseline: "a", editing: true),
                      "focused but untouched: Delete All Notes empties it")
        XCTAssertTrue(NextStepDraft.follows(draft: "b", baseline: "a", editing: false))
        XCTAssertFalse(NextStepDraft.follows(draft: "b", baseline: "a", editing: true), "what is typed is kept")
    }

    // MARK: - QA sample

    @MainActor
    func testTheQASampleShowsEveryStateAndEveryKindOfProgress() {
        let workbench = QARenderSnapshot.sessionWorkbenchSample(now: now)
        let cards = workbench.projects.flatMap { $0.cards + $0.done }
        XCTAssertEqual(Set(cards.map(\.state)), [.working, .needsYou, .toolOrApproval, .errored, .idle, .ended])
        XCTAssertEqual(Set(cards.compactMap(\.waitReason)), [.approval, .question, .finished, .error])
        for card in cards {
            XCTAssertEqual(card.waitReason != nil, card.waitsForUser, "\(card.key): a reason with every wait, no other")
            XCTAssertFalse(card.tool == .codex && card.state == .toolOrApproval, "\(card.key): never Codex, which logs no tool's start")
        }
        var kinds: Set<String> = []
        for card in cards {
            switch card.progress {
            case .waiting?: kinds.insert("waiting")
            case .pullRequest?: kinds.insert("pull request")
            case .summary?: kinds.insert("summary")
            case .exchange?: kinds.insert("exchange")
            case nil: break
            }
        }
        XCTAssertEqual(kinds, ["waiting", "pull request", "summary", "exchange"])
        XCTAssertTrue(workbench.projects.contains { $0.name == nil }, "a session with no folder")
        XCTAssertTrue(workbench.projects.contains { $0.note != nil }, "a project note")
        XCTAssertTrue(cards.contains(where: \.isWorktree))
        XCTAssertTrue(cards.contains(where: \.pinned))
        XCTAssertTrue(workbench.projects.contains { !$0.done.isEmpty })
        XCTAssertEqual(workbench.hiddenAutomated, 1)
        XCTAssertGreaterThan(workbench.waiting, 0)

        let opened = cards.filter { QARenderSnapshot.sessionWorkbenchExpandedCards.contains($0.id) }
        XCTAssertEqual(opened.count, 1)
        XCTAssertNotNil(opened.first?.lastPrompt)
        XCTAssertNotNil(opened.first?.usage(
            in: QARenderSnapshot.sessionWorkbenchUsageSample(now: now), todayKey: DayKey.string(from: now),
            showsCost: true), "the opened card shows usage")
        XCTAssertTrue(workbench.projects.contains {
            QARenderSnapshot.sessionWorkbenchOpenDone.contains($0.id) && !$0.done.isEmpty
        })
    }

    @MainActor
    func testTheQASampleWithPersonalInformationHiddenHasNoTitleProgressOrNote() {
        let workbench = QARenderSnapshot.sessionWorkbenchSample(now: now, hidePersonalInfo: true)
        let numbers = ProjectNameNumbers(numbersByName: ["demo-app": 1, "sample-service": 2])
        let masked = Set(["demo-app", "sample-service"].compactMap {
            PersonalInfoMask.projectName($0, numbers: numbers, hidePersonalInfo: true)
        })
        XCTAssertEqual(masked.count, 2)
        XCTAssertFalse(masked.contains("demo-app"))
        XCTAssertEqual(Set(workbench.projects.compactMap(\.name)), masked)
        for card in workbench.projects.flatMap({ $0.cards + $0.done }) {
            XCTAssertNil(card.title)
            XCTAssertNil(card.branch)
            XCTAssertNil(card.progress)
            XCTAssertNil(card.lastPrompt)
            XCTAssertNil(card.lastAnswer)
            XCTAssertNil(card.nextStep)
        }
        XCTAssertTrue(workbench.projects.allSatisfy { $0.note == nil })
    }

    func testTheReviewSetDrawsTheNotebook() {
        XCTAssertTrue(QARenderSnapshot.catalog.contains(.sessionNotebookStates))
        XCTAssertEqual(QARenderSurface.sessionNotebookStates.id, "session-notebook-states")
        XCTAssertEqual(QARenderSurface.sessionNotebookStates.kind, .window)
    }
}
#endif
