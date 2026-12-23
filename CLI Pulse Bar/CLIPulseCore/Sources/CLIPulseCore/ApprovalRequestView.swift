import SwiftUI

extension PendingApproval {
    /// `summary` on one line, with nothing in it that hides something: a line
    /// break shows as "⏎" (in a shell it starts another command), and a control
    /// or invisible formatting character as "\u{FFFD}".
    var requestText: String {
        var text = String.UnicodeScalarView()
        for scalar in (summary.isEmpty ? title : summary).unicodeScalars {
            switch scalar.properties.generalCategory {
            case _ where scalar == "\t":
                text.append(" ")
            case _ where scalar == "\n" || scalar == "\r", .lineSeparator, .paragraphSeparator:
                text.append("⏎")
            case .control, .format:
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
    @State private var shownApprovalId: String?

    public init(approval: PendingApproval) {
        self.approval = approval
    }

    public var body: some View {
        if hidePersonalInfo, shownApprovalId != approval.approvalId {
            Button(L10n.sessions.approvalShowRequest) { shownApprovalId = approval.approvalId }
                .controlSize(.small)
        } else {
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
}
#endif
