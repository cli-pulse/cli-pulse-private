#if os(macOS)
import SwiftUI

/// 1.65 (A3): "Finish setup": the rows of `MacSetupChecklist`, each with its
/// buttons, what the running step is doing, and what came of the last one.
///
/// Draws plain values, so the QA renderer can draw every state. In the app
/// `MacSetupSection` fills it in the popover and `MacSetupWindowBody` in the
/// window.
public struct MacSetupCard: View {
    public enum Style: Equatable, Sendable {
        /// A tinted card with a heading, in the popover's small type.
        case popover
        /// No border and no heading: the window has a title.
        case window
    }

    public enum Action: Equatable, Sendable {
        case chooseHome, chooseToolFolders, connectClaude, checkAgain
    }

    private let rows: [MacSetupChecklist.Row]
    private let step: MacSetupController.Step?
    private let message: MacSetupController.Message?
    private let style: Style
    private let onAction: (Action) -> Void

    public init(
        rows: [MacSetupChecklist.Row],
        step: MacSetupController.Step?,
        message: MacSetupController.Message?,
        style: Style,
        onAction: @escaping (Action) -> Void
    ) {
        self.rows = rows
        self.step = step
        self.message = message
        self.style = style
        self.onAction = onAction
    }

    private var titleSize: CGFloat { style == .window ? 13 : 11 }
    private var bodySize: CGFloat { style == .window ? 12 : 10 }

    public var body: some View {
        switch style {
        case .window:
            content
        case .popover:
            content
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(PulseTheme.accent.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(PulseTheme.accent.opacity(0.20), lineWidth: 1))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: style == .window ? 16 : 10) {
            if style == .popover {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PulseTheme.accent)
                        .accessibilityHidden(true)
                    Text(L10n.finishSetup.title)
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            ForEach(rows.indices, id: \.self) { index in
                rowView(rows[index])
            }
            // Once the folder is there its row is gone, and the logs are still
            // being read. What came of a click can outlive its row the same way.
            if let step, let text = step.text, !rows.contains(where: { Self.shows(step, in: $0) }) {
                MacSetupProgressLine(text: text, size: bodySize)
            }
            if let message, Self.drawsAlone(message, under: rows) {
                MacSetupMessageLine(message: message, size: bodySize, onAction: onAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowView(_ row: MacSetupChecklist.Row) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: Self.icon(row))
                .font(.system(size: titleSize))
                .foregroundStyle(PulseTheme.accent)
                .frame(width: titleSize + 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title(row))
                    .font(.system(size: titleSize, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail(row))
                    .font(.system(size: bodySize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let step, let text = step.text, Self.shows(step, in: row) {
                    MacSetupProgressLine(text: text, size: bodySize)
                } else {
                    buttons(row)
                        .padding(.top, 2)
                        // In the popover a click during another step brings the
                        // window forward; in the window it would do nothing.
                        // "Check Again" has no window.
                        .disabled(step == .checkingAgain || (style == .window && step != nil))
                }
                // After a "Deny" the row's own text already is the message.
                if let message, message != .claudeDeclined, Self.belongs(message, to: row) {
                    MacSetupMessageLine(message: message, size: bodySize)
                }
            }
        }
    }

    @ViewBuilder
    private func buttons(_ row: MacSetupChecklist.Row) -> some View {
        switch row {
        case .folderAccess:
            // One above the other, so that both fit in every language.
            VStack(alignment: .leading, spacing: 5) {
                prominent(L10n.finishSetup.folderChooseHome, .chooseHome)
                Button(L10n.finishSetup.folderChooseTools) { onAction(.chooseToolFolders) }
                    .buttonStyle(.link)
                    .font(.system(size: bodySize))
            }
        case .claudeLogin:
            prominent(L10n.providerConfig.connectClaudeCode, .connectClaude)
        case .tools(_, .noAccess):
            prominent(L10n.finishSetup.folderChooseHome, .chooseHome)
        case .tools(_, .signedOut):
            Button(L10n.finishSetup.checkAgain) { onAction(.checkAgain) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private func prominent(_ label: String, _ action: Action) -> some View {
        Button(label) { onAction(action) }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
    }

    // MARK: - What a row says

    private static func icon(_ row: MacSetupChecklist.Row) -> String {
        switch row {
        case .folderAccess: return "folder"
        case .claudeLogin: return "key"
        case .tools: return "terminal"
        }
    }

    private func title(_ row: MacSetupChecklist.Row) -> String {
        switch row {
        case .folderAccess: return L10n.finishSetup.folderTitle
        case .claudeLogin: return L10n.finishSetup.claudeTitle
        case .tools(let kinds, _): return L10n.finishSetup.toolsTitle(L10n.joinedList(kinds.map(\.rawValue)))
        }
    }

    private func detail(_ row: MacSetupChecklist.Row) -> String {
        switch row {
        case .folderAccess:
            return L10n.finishSetup.folderBody
        case .claudeLogin(let declined):
            // The outcome says "declined" from the next refresh on; the person
            // has just done it.
            return declined || message == .claudeDeclined
                ? L10n.collectorStatus.keychainDeniedHint
                : L10n.collectorStatus.keychainApprovalNeededHint
        case .tools(_, .signedOut):
            return L10n.finishSetup.toolsSignedOut
        case .tools(_, .noAccess):
            return L10n.finishSetup.toolsNoAccess
        }
    }

    /// Whether `row` shows the running step in place of its buttons. While the
    /// folder panel is open the popover's buttons work: a click finds the panel.
    static func shows(_ step: MacSetupController.Step, in row: MacSetupChecklist.Row) -> Bool {
        switch (step, row) {
        case (.readingLogs, .folderAccess), (.readingLogs, .tools(_, .noAccess)),
             (.waitingForKeychain, .claudeLogin), (.checkingAgain, .tools(_, .signedOut)):
            return true
        default:
            return false
        }
    }

    /// Whether `message` goes below the rows, because none of them has it.
    static func drawsAlone(_ message: MacSetupController.Message, under rows: [MacSetupChecklist.Row]) -> Bool {
        !message.needsItsRow && !rows.contains { belongs(message, to: $0) }
    }

    /// Whether `message` is an answer to one of `row`'s buttons.
    static func belongs(_ message: MacSetupController.Message, to row: MacSetupChecklist.Row) -> Bool {
        switch message {
        case .folderDone, .folderDoneEmpty, .folderCancelled, .folderWrong, .folderFailed,
             .folderWrongDirectory, .folderNotSaved, .toolFoldersNotSelected:
            switch row {
            case .folderAccess, .tools(_, .noAccess): return true
            default: return false
            }
        case .claudeAllowed, .claudeDeclined, .claudeUnanswered, .claudeExpired, .claudeNotFound:
            if case .claudeLogin = row { return true }
            return false
        case .toolsStillSignedOut:
            if case .tools(_, .signedOut) = row { return true }
            return false
        }
    }
}

/// A spinner and what the step is doing, or the follow-up refresh.
private struct MacSetupProgressLine: View {
    let text: String
    let size: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.system(size: size))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What came of the last click. Also under the folders in Settings.
struct MacSetupMessageLine: View {
    let message: MacSetupController.Message
    let size: CGFloat
    /// 1.65: for the button that tries again (`retry(after:)`). nil under a
    /// row and in Settings: their own buttons do it.
    var onAction: ((MacSetupCard.Action) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message.text)
                .font(.system(size: size, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            if let retry = Self.retry(after: message), let onAction {
                Button(L10n.common.retry) { onAction(retry) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    /// 1.65: what tries again after `message` when no row is left to do it.
    /// A folder macOS did not save, next to others it did: the folder row has
    /// gone, and so has the tools row once there is usage. Only the panel of
    /// `.toolFolders` takes several folders, so only it saves some of them.
    static func retry(after message: MacSetupController.Message) -> MacSetupCard.Action? {
        if case .folderNotSaved = message { return .chooseToolFolders }
        return nil
    }
}

extension MacSetupController {
    /// What a button of the card does, and the only way in from the card: no
    /// view starts a step by appearing.
    func perform(_ action: MacSetupCard.Action, _ actions: Actions) {
        switch action {
        case .chooseHome: chooseFolder(.home, actions)
        case .chooseToolFolders: chooseFolder(.toolFolders, actions)
        case .connectClaude: connectClaude(actions)
        case .checkAgain: checkAgain(actions)
        }
    }
}

/// The card at the top of a popover tab. Draws nothing while nothing is left
/// to do.
public struct MacSetupSection: View {
    private let surface: MacSetupChecklist.Surface
    @EnvironmentObject private var state: AppState
    // Parts of `state` that publish on their own.
    @EnvironmentObject private var authState: AuthState
    @EnvironmentObject private var providerState: ProviderState
    @ObservedObject private var controller = MacSetupController.shared
    @ObservedObject private var privacy = PrivacySettings.shared

    public init(surface: MacSetupChecklist.Surface) {
        self.surface = surface
    }

    public var body: some View {
        let rows = state.setupRows(on: surface, privacy: privacy)
        if !rows.isEmpty {
            MacSetupCard(
                rows: rows, step: controller.step, message: controller.message, style: .popover,
                onAction: { controller.perform($0, state.setupActions(privacy: privacy)) })
        }
    }
}

/// The content of `MacSetupWindow`, from plain values.
public struct MacSetupWindowBody: View {
    private let phase: MacSetupWindowPhase
    private let rows: [MacSetupChecklist.Row]
    private let step: MacSetupController.Step?
    private let message: MacSetupController.Message?
    private let onAction: (MacSetupCard.Action) -> Void
    private let onDone: () -> Void

    public init(
        phase: MacSetupWindowPhase,
        rows: [MacSetupChecklist.Row],
        step: MacSetupController.Step?,
        message: MacSetupController.Message?,
        onAction: @escaping (MacSetupCard.Action) -> Void,
        onDone: @escaping () -> Void
    ) {
        self.phase = phase
        self.rows = rows
        self.step = step
        self.message = message
        self.onAction = onAction
        self.onDone = onDone
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch phase {
            case .working, .rows:
                MacSetupCard(rows: rows, step: step, message: message, style: .window, onAction: onAction)
            case .checking:
                if let message, !message.needsItsRow {
                    MacSetupMessageLine(message: message, size: 12, onAction: onAction)
                }
                MacSetupProgressLine(text: L10n.finishSetup.checking, size: 12)
            case .answered:
                if let message { MacSetupMessageLine(message: message, size: 12, onAction: onAction) }
            case .done:
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        if let message, message.isSuccess { MacSetupMessageLine(message: message, size: 12) }
                        secondary(L10n.firstRun.body)
                    }
                }
            case .unchecked:
                if let message, message.isSuccess { MacSetupMessageLine(message: message, size: 12) }
                secondary(L10n.finishSetup.notChecked)
                // The button the text names: the popover with the other one
                // closed when this window opened.
                Button(L10n.common.refresh) { onAction(.checkAgain) }
                    .controlSize(.small)
                    .keyboardShortcut("r", modifiers: .command)
            case .closed:
                EmptyView()
            }
            HStack {
                Spacer()
                Button(L10n.common.done, action: onDone)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: MacSetupWindow.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func secondary(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
