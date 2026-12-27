#if os(macOS)
import AppKit
import SwiftUI

// The session notebook's views (1.66): the invitation that turns it on, the
// workbench on the Sessions tab and in its own window, and its rows in
// Settings › Privacy. They show sessions only through `SessionWorkbench`,
// which leaves out everything personal while "Hide personal information" is
// on; the notes are edited only while it is off.

// MARK: - Invitation

/// The card at the top of the Sessions tab while the notebook is off: what it
/// does, everything it reads and where that stays. A Mac that is signed in
/// and never answered the scan question counts as having said yes to it, so
/// this card cannot leave the telling to that question.
public struct SessionNotebookInviteCard: View {
    /// Set by "Not now": the Sessions tab stops showing the invitation.
    public static let dismissedKey = "session_notebook.invite_dismissed"

    private let onTurnOn: () -> Void
    private let onNotNow: () -> Void

    public init(onTurnOn: @escaping () -> Void, onNotNow: @escaping () -> Void) {
        self.onTurnOn = onTurnOn
        self.onNotNow = onNotNow
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "note.text")
                    .font(.system(size: 12))
                    .foregroundStyle(PulseTheme.accent)
                Text(L10n.sessionNotebook.inviteTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(L10n.sessionNotebook.inviteBody)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            point(icon: "text.bubble", title: L10n.sessionNotebook.inviteReadsTitle,
                  detail: L10n.sessionNotebook.inviteReads)
            point(icon: "lock", title: L10n.sessionNotebook.inviteStaysTitle,
                  detail: L10n.sessionNotebook.inviteStays)
            HStack(spacing: 8) {
                Button(L10n.sessionNotebook.inviteTurnOn, action: onTurnOn)
                    .buttonStyle(.borderedProminent)
                Button(L10n.sessionNotebook.inviteNotNow, action: onNotNow)
            }
            .controlSize(.small)
            Text(L10n.sessionNotebook.inviteLater)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PulseTheme.cardBackground.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(PulseTheme.accent.opacity(0.25), lineWidth: 1))
    }

    private func point(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                Text(detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Where it shows

/// What the Sessions tab shows where its list of today's sessions was.
public enum SessionNotebookSurface: Equatable, Sendable {
    /// The workbench, in place of the list.
    case board
    /// The invitation, above the list.
    case invite
    /// The list alone, as before 1.66.
    case list

    /// The list alone whenever CLI Pulse may not read this Mac
    /// (`AppState.mayReadThisMac`: "Not now", Demo, or signed out and not in
    /// local mode), whatever the switch says, so Demo and screenshots never
    /// show the notebook.
    public static func forTab(notebookOn: Bool, mayReadThisMac: Bool, inviteDismissed: Bool) -> Self {
        guard mayReadThisMac else { return .list }
        if notebookOn { return .board }
        return inviteDismissed ? .list : .invite
    }
}

// MARK: - Workbench

/// The workbench for this Mac's sessions, as the feed and the notes have them
/// now. The filters are kept between launches and shared with the window; the
/// text typed to filter by is neither.
public struct SessionWorkbenchView: View {
    /// The notebook's window (`Window` in the app).
    public static let windowID = "session-notebook"
    public static let onlyWaitingKey = "session_notebook.only_waiting"
    public static let showAutomatedKey = "session_notebook.show_automated"

    @ObservedObject private var feed: SessionDigestFeed
    @ObservedObject private var store: SessionNotebookStore
    @ObservedObject private var router = MacNotificationRouter.shared
    @AppStorage(SessionWorkbenchView.onlyWaitingKey) private var onlyWaiting = false
    @AppStorage(SessionWorkbenchView.showAutomatedKey) private var showAutomated = false
    @State private var query = ""
    private let hidePersonalInfo: Bool
    private let numbers: ProjectNameNumbers
    private let usage: [CostUsageScanResult.SessionEntry]
    private let showsCost: Bool
    private let onOpenWindow: (() -> Void)?

    /// - Parameters:
    ///   - numbers: the numbers Projects gives this Mac's projects, for
    ///     "Project N" while personal information is hidden.
    ///   - usage: this Mac's scan rows by session
    ///     (`CostUsageScanResult.sessions`), for a card's tokens and cost.
    ///   - showsCost: Settings › Display.
    ///   - onOpenWindow: opens the notebook's window; nil in the window.
    public init(
        hidePersonalInfo: Bool,
        numbers: ProjectNameNumbers,
        usage: [CostUsageScanResult.SessionEntry],
        showsCost: Bool,
        onOpenWindow: (() -> Void)? = nil
    ) {
        _feed = ObservedObject(wrappedValue: .shared)
        _store = ObservedObject(wrappedValue: .shared)
        self.hidePersonalInfo = hidePersonalInfo
        self.numbers = numbers
        self.usage = usage
        self.showsCost = showsCost
        self.onOpenWindow = onOpenWindow
    }

    public var body: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { context in
            let workbench = SessionWorkbench.make(feed: feed, store: store, options: .init(
                showAutomated: showAutomated, onlyWaiting: onlyWaiting,
                hidePersonalInfo: hidePersonalInfo, numbers: numbers, query: query))
            SessionWorkbenchBoard(
                workbench: workbench,
                store: store,
                onlyWaiting: $onlyWaiting,
                showAutomated: $showAutomated,
                hidePersonalInfo: hidePersonalInfo,
                usage: usage,
                showsCost: showsCost,
                now: context.date,
                onOpenWindow: onOpenWindow,
                // Only the window: the popover's board would take the card
                // before the window that opens for it is there.
                focus: onOpenWindow == nil ? $router.focusedCard : .constant(nil),
                reading: !feed.hasRead,
                // Asked only when there is nothing to show.
                lacksFolderAccess: workbench.projects.isEmpty
                    && CostUsageScanner.lacksEveryLogFolder(CostUsageScanner.logProvidersWithoutFolderAccess()),
                query: $query)
        }
        // A file that could not be read when the store was made may be
        // readable now.
        .onAppear { store.retryIfReadOnly() }
    }
}

/// The workbench drawn from a `SessionWorkbench` that is given: the live view
/// above, and the QA renders' samples.
public struct SessionWorkbenchBoard: View {
    private let workbench: SessionWorkbench
    @ObservedObject private var store: SessionNotebookStore
    @Binding private var onlyWaiting: Bool
    @Binding private var showAutomated: Bool
    private let hidePersonalInfo: Bool
    private let usage: [CostUsageScanResult.SessionEntry]
    private let showsCost: Bool
    private let now: Date
    private let onOpenWindow: (() -> Void)?
    @Binding private var focus: String?
    private let reading: Bool
    private let lacksFolderAccess: Bool
    @Binding private var query: String
    @FocusState private var searching: Bool
    @State private var expanded: Set<String>
    @State private var openDone: Set<String>
    @State private var editingNote: String?
    /// The project note being edited. Kept here, not in the editor: the
    /// lazy list drops a section's state when it scrolls away.
    @State private var noteDraft = ""

    /// `expanded` (card ids) and `openDone` (project ids) are where the view
    /// starts; QA renders open some. `focus`: a card to open and scroll to,
    /// nil again once that is done. `reading`: the logs have not been read
    /// yet since the notebook started. `lacksFolderAccess`: the App Store
    /// build may read none of the log folders. `query`: what `workbench` was
    /// filtered by.
    public init(
        workbench: SessionWorkbench,
        store: SessionNotebookStore,
        onlyWaiting: Binding<Bool>,
        showAutomated: Binding<Bool>,
        hidePersonalInfo: Bool,
        usage: [CostUsageScanResult.SessionEntry],
        showsCost: Bool,
        now: Date,
        onOpenWindow: (() -> Void)? = nil,
        focus: Binding<String?> = .constant(nil),
        reading: Bool = false,
        lacksFolderAccess: Bool = false,
        expanded: Set<String> = [],
        openDone: Set<String> = [],
        query: Binding<String> = .constant("")
    ) {
        self.workbench = workbench
        _store = ObservedObject(wrappedValue: store)
        _onlyWaiting = onlyWaiting
        _showAutomated = showAutomated
        self.hidePersonalInfo = hidePersonalInfo
        self.usage = usage
        self.showsCost = showsCost
        self.now = now
        self.onOpenWindow = onOpenWindow
        _focus = focus
        self.reading = reading
        self.lacksFolderAccess = lacksFolderAccess
        _expanded = State(initialValue: expanded)
        _openDone = State(initialValue: openDone)
        _query = query
    }

    /// Notes are edited only while they are shown and can be saved.
    private var canEdit: Bool { !hidePersonalInfo && !store.isReadOnly }

    public var body: some View {
        let step = Self.focusStep(
            focus, in: workbench, filtering: !query.isEmpty, onlyWaiting: onlyWaiting, reading: reading)
        ScrollViewReader { proxy in
            board
                .onAppear { follow(step, proxy) }
                .onChange(of: step) { follow($0, proxy) }
        }
    }

    /// What the card to go to asks of the board.
    enum FocusStep: Equatable {
        /// There is none, or it may come once the logs are read.
        case nothing
        case show(card: String, project: String, done: Bool)
        /// What is typed in the filter may hide it.
        case clearFilter
        /// It doesn't wait any more, and only waiting sessions are shown.
        case showAll
        /// It is not there any more.
        case forget
    }

    static func focusStep(
        _ focus: String?, in workbench: SessionWorkbench, filtering: Bool, onlyWaiting: Bool, reading: Bool
    ) -> FocusStep {
        guard let focus else { return .nothing }
        for project in workbench.projects {
            for (cards, done) in [(project.cards, false), (project.done, true)]
            where cards.contains(where: { $0.id == focus }) {
                return .show(card: focus, project: project.id, done: done)
            }
        }
        if reading { return .nothing }
        if filtering { return .clearFilter }
        return onlyWaiting ? .showAll : .forget
    }

    private func follow(_ step: FocusStep, _ proxy: ScrollViewProxy) {
        switch step {
        case .nothing:
            break
        case .show(let card, let project, let done):
            expanded.insert(card)
            if done { openDone.insert(project) }
            // In two steps: a lazy list has no cards until it built the
            // section they are in.
            proxy.scrollTo(project)
            DispatchQueue.main.async { proxy.scrollTo(card, anchor: .center) }
            focus = nil
        // Each in a turn of its own: SwiftUI stops calling `onChange` for a
        // value that keeps changing within one frame, and the card is the
        // third step when both filters hide it.
        case .clearFilter:
            DispatchQueue.main.async { query = "" }
        case .showAll:
            DispatchQueue.main.async { onlyWaiting = false }
        case .forget:
            focus = nil
        }
    }

    private var board: some View {
        VStack(alignment: .leading, spacing: 10) {
            filters
            // Not while personal information is hidden: the workbench then
            // ignores the text too.
            if !hidePersonalInfo && (!workbench.projects.isEmpty || !query.isEmpty) {
                searchField
            }
            if hidePersonalInfo {
                banner(icon: "eye.slash", text: L10n.sessionNotebook.notesHidden, color: .secondary)
            }
            if store.isReadOnly {
                banner(icon: "lock", text: L10n.sessionNotebook.readOnly, color: .orange)
            } else if store.lastSaveFailed {
                banner(icon: "exclamationmark.triangle", text: L10n.sessionNotebook.saveFailed, color: .red)
            }
            if workbench.projects.isEmpty {
                Text(emptyText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            } else {
                // Lazy: a Mac can have hundreds of sessions in 30 days.
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(workbench.projects) { project in
                        projectSection(project)
                    }
                }
            }
        }
        // Delete All Notes: an editor left open must not write one back.
        .onChange(of: store.deletions) { _ in
            editingNote = nil
            noteDraft = ""
        }
    }

    private var emptyText: String {
        Self.emptyText(
            reading: reading, lacksFolderAccess: lacksFolderAccess,
            filtering: !hidePersonalInfo && query.contains { !$0.isWhitespace }, onlyWaiting: onlyWaiting,
            hiddenAutomated: workbench.hiddenAutomated)
    }

    /// Why there is nothing to show: not "no sessions" while the logs are
    /// still being read or none of their folders may be.
    static func emptyText(
        reading: Bool, lacksFolderAccess: Bool, filtering: Bool, onlyWaiting: Bool, hiddenAutomated: Int
    ) -> String {
        if reading { return L10n.sessionNotebook.reading }
        if lacksFolderAccess { return L10n.providers.grantAccessBody }
        if filtering { return L10n.sessionNotebook.emptyFilter }
        if onlyWaiting { return L10n.sessionNotebook.emptyWaiting }
        if hiddenAutomated > 0 { return L10n.sessionNotebook.emptyOnlyAutomated }
        return L10n.sessionNotebook.empty
    }

    private var filters: some View {
        HStack(spacing: 6) {
            Toggle(isOn: $onlyWaiting) {
                Label(L10n.sessionNotebook.onlyWaiting(workbench.waiting), systemImage: "hand.raised")
            }
            .help(L10n.sessionNotebook.onlyWaitingHelp)
            if showAutomated || workbench.hiddenAutomated > 0 {
                Toggle(isOn: $showAutomated) {
                    Label(L10n.sessionNotebook.showAutomated(workbench.hiddenAutomated), systemImage: "gearshape.2")
                }
                .help(L10n.sessionNotebook.showAutomatedHelp)
            }
            Spacer(minLength: 0)
            if let onOpenWindow {
                Button(action: onOpenWindow) {
                    Image(systemName: "macwindow.on.rectangle")
                }
                .buttonStyle(.borderless)
                .help(L10n.sessionNotebook.openInWindow)
                .accessibilityLabel(L10n.sessionNotebook.openInWindow)
            }
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .font(.system(size: 10))
    }

    /// Filters while the user types. Command-F puts the cursor in it, Escape
    /// clears it.
    private var searchField: some View {
        HStack(spacing: 6) {
            Button { searching = true } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel(L10n.sessionNotebook.filterPlaceholder)
            // The prompt is coloured as in ProvidersTab, which says why.
            TextField(
                text: $query,
                prompt: Text(L10n.sessionNotebook.filterPlaceholder)
                    .foregroundColor(Color(nsColor: .tertiaryLabelColor))
            ) {
                Text(L10n.sessionNotebook.filterPlaceholder)
            }
            .textFieldStyle(.plain)
            .font(.system(size: 11))
            .focused($searching)
            // With nothing typed Escape does what it does elsewhere.
            .onExitCommand(perform: query.isEmpty ? nil : { query = "" })
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.common.clearSearch)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func banner(icon: String, text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 10))
        .foregroundStyle(color)
    }

    private func projectSection(_ project: SessionWorkbench.Project) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: project.name == nil ? "tray" : "folder")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(project.name ?? L10n.sessionNotebook.noFolder)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(project.cards.count + project.done.count, format: .number)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if canEdit && editingNote != project.id {
                    Button {
                        noteDraft = project.note ?? ""
                        editingNote = project.id
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.sessionNotebook.editProjectNote)
                    .accessibilityLabel(L10n.sessionNotebook.editProjectNote)
                }
            }
            if editingNote == project.id && canEdit {
                ProjectNoteEditor(text: $noteDraft) { text in
                    if let text { store.setProjectNote(text, for: project) }
                    editingNote = nil
                }
            } else if let note = project.note {
                Text(note)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(L10n.sessionNotebook.projectNote)
                    .accessibilityValue(note)
            }
            ForEach(project.cards) { card in
                cardView(card)
            }
            if !project.done.isEmpty {
                DisclosureGroup(isExpanded: Binding(
                    get: { openDone.contains(project.id) },
                    set: { if $0 { openDone.insert(project.id) } else { openDone.remove(project.id) } }
                )) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(project.done) { card in
                            cardView(card)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text(L10n.sessionNotebook.doneSection(project.done.count))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func cardView(_ card: SessionWorkbench.Card) -> some View {
        SessionWorkbenchCardView(
            card: card,
            store: store,
            canEdit: canEdit,
            usage: expanded.contains(card.id) ? card.usage(
                in: usage, todayKey: DayKey.string(from: now), showsCost: showsCost) : nil,
            now: now,
            expanded: Binding(
                get: { expanded.contains(card.id) },
                set: { if $0 { expanded.insert(card.id) } else { expanded.remove(card.id) } }))
            // What the user sees here gets no banner (`SessionBanners`).
            .background { if card.waitReason != nil { OnScreenMark(shown: .card(card.id)) } }
            .id(card.id)
    }
}

// MARK: - Card

/// When a card's next-step field writes, and when it takes a note changed
/// elsewhere (the other window, Delete All Notes). `baseline` is the note the
/// draft last matched.
enum NextStepDraft {
    /// What to write when the field is left or the card goes: nothing unless
    /// the user typed something different from `baseline`, so a field left
    /// open never writes an old note back over a newer one.
    static func toWrite(draft: String, baseline: String, canEdit: Bool) -> String? {
        guard canEdit, draft != baseline else { return nil }
        return draft
    }

    /// Takes the stored note unless the user is typing something of their own.
    static func follows(draft: String, baseline: String, editing: Bool) -> Bool {
        !editing || draft == baseline
    }
}

struct SessionWorkbenchCardView: View {
    let card: SessionWorkbench.Card
    @ObservedObject var store: SessionNotebookStore
    let canEdit: Bool
    /// Looked up only while the card is expanded.
    let usage: SessionWorkbench.Card.Usage?
    let now: Date
    @Binding var expanded: Bool
    @State private var draft = ""
    /// The note the draft last matched: what is typed is written only when
    /// it differs from this (`NextStepDraft`).
    @State private var baseline = ""
    @State private var copied = false
    @FocusState private var editing: Bool

    private var kind: ProviderKind { card.tool == .claude ? .claude : .codex }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            header
            details
            if let progress = card.progress {
                progressLine(progress)
            }
            if canEdit || card.nextStep != nil {
                nextStep
            } else {
                controls
            }
            if expanded {
                more
            }
        }
        .padding(8)
        .background(PulseTheme.cardBackground.opacity(card.done ? 0.3 : 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))
        .onAppear {
            draft = card.nextStep ?? ""
            baseline = draft
        }
        .onChange(of: card.nextStep) { step in
            if NextStepDraft.follows(draft: draft, baseline: baseline, editing: editing) {
                draft = step ?? ""
                baseline = draft
            }
        }
        .onChange(of: editing) { isEditing in
            if !isEditing { commit() }
        }
        .onChange(of: store.deletions) { _ in
            draft = ""
            baseline = ""
        }
        // The card can go while its field still holds a step: marked done or
        // continued from the other window, or the popover closed.
        .onDisappear(perform: commit)
    }

    private var border: Color {
        if card.done { return Color.secondary.opacity(0.15) }
        switch card.state {
        case .errored: return .red.opacity(0.35)
        case .needsYou, .toolOrApproval: return .orange.opacity(0.35)
        default: return PulseTheme.providerColor(kind.rawValue).opacity(0.15)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: kind.iconName)
                .font(.system(size: 10))
                .foregroundStyle(PulseTheme.providerColor(kind.rawValue))
            Text(card.title ?? L10n.sessionNotebook.untitled(kind.rawValue))
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            if card.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.sessionNotebook.pinned)
            }
            if card.isWorktree {
                Text(L10n.sessionNotebook.worktree)
                    .font(.system(size: 8, weight: .medium))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.4), lineWidth: 0.5))
                    .foregroundStyle(.secondary)
                    .help(L10n.sessionNotebook.worktreeHelp)
            }
            Spacer(minLength: 4)
            StatusBadge(text: card.badgeText, color: card.state.notebookColor)
                .help(card.badgeHelp)
        }
    }

    private var details: some View {
        HStack(spacing: 10) {
            if let branch = card.branch {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let context = contextText {
                Text(context.text)
                    .help(context.help)
            }
            Spacer(minLength: 4)
            Text(RelativeTime.format(card.lastActivity, now: now))
                .foregroundStyle(.tertiary)
        }
        .font(.system(size: 9))
        .foregroundStyle(.secondary)
    }

    private var contextText: (text: String, help: String)? {
        guard let tokens = card.contextTokens, tokens > 0 else { return nil }
        let used = CostFormatter.formatUsage(tokens)
        guard let window = card.contextWindow, window > 0 else {
            return (L10n.sessionNotebook.contextTokens(used), "")
        }
        let percent = min(100, Int((Double(tokens) / Double(window) * 100).rounded()))
        return (L10n.sessionNotebook.contextPercent(percent),
                L10n.sessionNotebook.contextHelp(used, CostFormatter.formatUsage(window)))
    }

    @ViewBuilder
    private func progressLine(_ progress: SessionWorkbench.Progress) -> some View {
        switch progress {
        case .waiting(let text):
            line(icon: "exclamationmark.bubble", text: text, color: .orange)
        case .pullRequest(let url, let number):
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                line(icon: "arrow.triangle.pull",
                     text: number.map(L10n.sessionNotebook.pullRequestNumber) ?? L10n.sessionNotebook.pullRequest,
                     color: PulseTheme.accent)
            }
            .buttonStyle(.plain)
            .help(url.absoluteString)
        case .summary(let text):
            line(icon: "text.alignleft", text: text, color: .primary)
        case .exchange(let prompt, let answer):
            line(icon: "bubble.left.and.bubble.right", text: Self.exchangeText(prompt: prompt, answer: answer),
                 color: .primary)
        }
    }

    /// "prompt → answer", or whichever of the two there is.
    static func exchangeText(prompt: String?, answer: String?) -> String {
        if let prompt, let answer { return L10n.sessionNotebook.exchange(prompt, answer) }
        return prompt ?? answer ?? ""
    }

    private func line(icon: String, text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(color == .orange ? .primary : color)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var nextStep: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            if canEdit {
                TextField(L10n.sessionNotebook.nextStepPlaceholder, text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                    .focused($editing)
                    .onSubmit(commit)
            } else {
                Text(card.nextStep ?? "")
                    .font(.system(size: 10))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if !canEdit { Spacer(minLength: 0) }
            if copied {
                Text(L10n.sessionNotebook.copied)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            if canEdit {
                iconButton(card.pinned ? "pin.slash" : "pin",
                           label: card.pinned ? L10n.sessionNotebook.unpin : L10n.sessionNotebook.pin) {
                    store.setPinned(!card.pinned, for: card)
                }
                iconButton(card.done ? "checkmark.circle.fill" : "checkmark.circle",
                           label: card.done ? L10n.sessionNotebook.markNotDone : L10n.sessionNotebook.markDone) {
                    store.setDone(!card.done, for: card)
                }
            }
            if !card.actions.isEmpty {
                Menu {
                    ForEach(Array(card.actions.enumerated()), id: \.offset) { _, action in
                        actionButton(action)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.sessionNotebook.actions)
                .accessibilityLabel(L10n.sessionNotebook.actions)
            }
            iconButton(expanded ? "chevron.up" : "chevron.down",
                       label: expanded ? L10n.sessionNotebook.hideDetails : L10n.sessionNotebook.showDetails) {
                expanded.toggle()
            }
        }
        .font(.system(size: 10))
    }

    private func iconButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func actionButton(_ action: SessionWorkbench.Action) -> some View {
        switch action {
        case .copyResumeCommand(let command):
            Button(L10n.sessionNotebook.copyResume) { copy(command) }
        case .openInClaude(let url):
            Button(L10n.sessionNotebook.openInClaude) { NSWorkspace.shared.open(url) }
        case .openInCodex(let url):
            Button(L10n.sessionNotebook.openInCodex) { NSWorkspace.shared.open(url) }
        case .openFolder(let url):
            Button(L10n.sessionNotebook.showFolder) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .openPullRequest(let url):
            Button(L10n.sessionNotebook.openPullRequest) { NSWorkspace.shared.open(url) }
        case .copySessionID(let id):
            Button(L10n.sessionNotebook.copySessionID) { copy(id) }
        case .copyHandOff(let handOff):
            Section(L10n.sessionNotebook.handOffWarning) {
                Button(L10n.sessionNotebook.copyHandOff) {
                    // Opening the menu does not end the editing: the step in
                    // the field counts, saved or not.
                    commit()
                    copy(handOff.prompt(nextStep: draft))
                }
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private func commit() {
        guard let text = NextStepDraft.toWrite(draft: draft, baseline: baseline, canEdit: canEdit) else { return }
        store.setNextStep(text, for: card)
        baseline = text
    }

    private var more: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let prompt = card.lastPrompt {
                labelled(L10n.sessionNotebook.lastPrompt, prompt)
            }
            if let answer = card.lastAnswer {
                labelled(L10n.sessionNotebook.lastAnswer, answer)
            }
            if let usage {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L10n.sessionNotebook.usage)
                        .foregroundStyle(.tertiary)
                    // Two lines rather than an "…" inside a figure (Spanish).
                    Text(usage.text)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let cost = usage.costText {
                        Spacer(minLength: 4)
                        Text(cost)
                            .foregroundStyle(.green)
                            .help(usage.costHelp)
                    }
                }
                .font(.system(size: 9))
            }
        }
        .padding(.top, 2)
    }

    private func labelled(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(6)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

extension SessionWorkbench.Card {
    /// What the session waits for; its state when it doesn't wait, or when
    /// Claude Code doesn't say for what.
    var badgeText: String { waitReason?.notebookText ?? state.notebookText }

    /// What the badge cannot say in a word: what isn't known.
    var badgeHelp: String {
        switch state {
        case .toolOrApproval: return L10n.sessionNotebook.stateToolOrApprovalHelp
        case .needsYou where waitReason == nil: return L10n.sessionNotebook.stateNeedsYouHelp
        case .working where tool == .codex: return L10n.sessionNotebook.stateWorkingCodexHelp
        default: return ""
        }
    }
}

extension SessionWaitReason {
    var notebookText: String {
        switch self {
        case .approval: return L10n.sessionNotebook.stateNeedsApproval
        case .question: return L10n.sessionNotebook.stateAskedQuestion
        case .finished: return L10n.sessionNotebook.stateFinishedTurn
        case .interrupted: return L10n.sessionNotebook.stateInterrupted
        case .error: return L10n.sessionNotebook.stateErrored
        }
    }
}

extension SessionDigestState {
    var notebookText: String {
        switch self {
        case .working: return L10n.sessionNotebook.stateWorking
        case .needsYou: return L10n.sessionNotebook.stateNeedsYou
        case .toolOrApproval: return L10n.sessionNotebook.stateToolOrApproval
        case .errored: return L10n.sessionNotebook.stateErrored
        case .idle: return L10n.sessionNotebook.stateIdle
        case .ended: return L10n.sessionNotebook.stateEnded
        }
    }

    var notebookColor: Color {
        switch self {
        case .working: return .green
        case .needsYou, .toolOrApproval: return .orange
        case .errored: return .red
        case .idle, .ended: return .secondary
        }
    }
}

// MARK: - Project note

/// A project's note being edited: Done keeps it, Cancel drops the edit
/// (`onEnd(nil)`).
struct ProjectNoteEditor: View {
    @Binding private var text: String
    private let onEnd: (String?) -> Void

    init(text: Binding<String>, onEnd: @escaping (String?) -> Void) {
        _text = text
        self.onEnd = onEnd
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            TextEditor(text: $text)
                .font(.system(size: 10))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 56, maxHeight: 120)
                .padding(4)
                .background(PulseTheme.cardBackground.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(L10n.sessionNotebook.projectNotePlaceholder)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(L10n.sessionNotebook.projectNote)
            HStack(spacing: 6) {
                Button(L10n.common.cancel) { onEnd(nil) }
                // Return starts a new line in the note; Command-Return saves.
                Button(L10n.common.done) { onEnd(text) }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Window

/// The notebook in a window of its own, which can stay above other windows.
public struct SessionNotebookWindow<Content: View>: View {
    public static var keepOnTopKey: String { "session_notebook.keep_on_top" }

    @AppStorage(SessionNotebookWindow.keepOnTopKey) private var keepOnTop = false
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        ScrollView(.vertical) {
            content
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 360, idealWidth: 460, minHeight: 280, idealHeight: 640)
        .toolbar {
            ToolbarItem {
                Toggle(isOn: $keepOnTop) {
                    Label(L10n.sessionNotebook.keepOnTop, systemImage: keepOnTop ? "pin.fill" : "pin")
                }
                .help(L10n.sessionNotebook.keepOnTop)
            }
        }
        .background(WindowLevelSetter(floating: keepOnTop))
    }
}

/// Puts the window that holds it above other apps' windows, or back.
private struct WindowLevelSetter: NSViewRepresentable {
    let floating: Bool

    func makeNSView(context: Context) -> LevelView { LevelView() }

    func updateNSView(_ view: LevelView, context: Context) {
        view.floating = floating
    }

    /// Sets the level whenever it changes and whenever the view joins a
    /// window: a window opened again with Keep on Top saved has no window yet
    /// at the first update.
    final class LevelView: NSView {
        var floating = false {
            didSet { apply() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            window?.level = floating ? .floating : .normal
        }
    }
}

// MARK: - Settings › Privacy

/// The notebook's switch and "Delete All Notes…" in Settings › Privacy.
public struct SessionNotebookSettingsRows: View {
    @ObservedObject private var privacy: PrivacySettings
    @ObservedObject private var store: SessionNotebookStore
    private let mayReadThisMac: Bool
    @State private var confirmingDelete = false
    @State private var deleteFailed = false
    @AppStorage(SessionNotebookInviteCard.dismissedKey) private var inviteDismissed = false

    /// `mayReadThisMac`: CLI Pulse may read this Mac's logs
    /// (`AppState.mayReadThisMac`); without it the switch does nothing yet.
    public init(
        privacy: PrivacySettings = .shared,
        store: SessionNotebookStore = .shared,
        mayReadThisMac: Bool
    ) {
        _privacy = ObservedObject(wrappedValue: privacy)
        _store = ObservedObject(wrappedValue: store)
        self.mayReadThisMac = mayReadThisMac
    }

    public var body: some View {
        // Styled as the rows of Settings › Privacy around it.
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { privacy.sessionNotebook },
                set: { on in
                    privacy.sessionNotebook = on
                    // Turned on here: the Sessions tab need not invite again
                    // once it is turned off.
                    if on { inviteDismissed = true }
                }
            )) {
                Text(L10n.sessionNotebook.settingsToggle)
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            // The switch turns it on without the invitation, so it says
            // everything the invitation says.
            ForEach([
                L10n.sessionNotebook.settingsDetail,
                L10n.sessionNotebook.inviteReads,
                L10n.sessionNotebook.inviteStays,
            ], id: \.self) { text in
                Text(text)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if privacy.sessionNotebook && !mayReadThisMac {
                Text(L10n.sessionNotebook.settingsNeedsScan)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .padding(.leading, 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(L10n.sessionNotebook.deleteAll, role: .destructive) {
                    confirmingDelete = true
                }
                .controlSize(.small)
                if deleteFailed {
                    Text(L10n.sessionNotebook.deleteFailed)
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                }
            }
            .padding(.bottom, 2)
        }
        .alert(L10n.sessionNotebook.deleteTitle, isPresented: $confirmingDelete) {
            Button(L10n.common.delete, role: .destructive) {
                deleteFailed = !store.deleteAll()
            }
            Button(L10n.common.cancel, role: .cancel) {}
        } message: {
            Text(store.isReadOnly ? L10n.sessionNotebook.deleteBodyReadOnly : L10n.sessionNotebook.deleteBody)
        }
    }
}
#endif
