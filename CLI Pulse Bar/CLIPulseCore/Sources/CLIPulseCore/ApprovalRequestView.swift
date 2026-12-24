import SwiftUI

extension PendingApproval {
    /// `summary` on one line, with nothing in it that hides something: a line
    /// break shows as "⏎" (in a shell it starts another command), and a control
    /// or invisible character as "\u{FFFD}".
    var requestText: String {
        var text = String.UnicodeScalarView()
        for scalar in (summary.isEmpty ? title : summary).unicodeScalars {
            switch scalar.properties.generalCategory {
            case _ where scalar == "\t":
                text.append(" ")
            case _ where scalar == "\n" || scalar == "\r", .lineSeparator, .paragraphSeparator:
                text.append("⏎")
            case .control, .format,
                 _ where scalar.properties.isDefaultIgnorableCodePoint:
                text.append("\u{FFFD}")
            default:
                text.append(scalar)
            }
        }
        return String(text)
    }

    /// Both helpers end a summary they had to shorten (256 characters) with "…".
    var isCutShort: Bool { summary.hasSuffix("…") }
}

#if !os(watchOS)
/// What Approve and Reject answer. Every place with those two buttons shows
/// this above them. With "Hide personal information" on it waits for a click,
/// since a command can name a project's folder anywhere in it.
public struct ApprovalRequestView: View {
    private let approval: PendingApproval
    @AppStorage(PersonalInfoMask.defaultsKey) private var hidePersonalInfo = false

    public init(approval: PendingApproval) {
        self.approval = approval
    }

    public var body: some View {
        Group {
            if hidePersonalInfo {
                // A new request, or the switch turned off and on, hides it again.
                ShownOnClick { request }.id(approval.approvalId)
            } else {
                request
            }
        }
        #if os(macOS)
        // What the user sees here gets no banner (`ManagedApprovalBanners`).
        .background(OnScreenMark(shown: .request(approval.approvalId)))
        #endif
    }

    private var request: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(approval.requestText)
                .textSelection(.enabled)
            if approval.isCutShort {
                Text(L10n.sessions.approvalCutShort)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ShownOnClick<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var shown = false

    var body: some View {
        if shown {
            content()
        } else {
            Button(L10n.sessions.approvalShowRequest) { shown = true }
                .controlSize(.small)
        }
    }
}
#endif
