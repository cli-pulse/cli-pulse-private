#if os(macOS)
import SwiftUI

/// What CLI Pulse cannot do without a permission, with a button that asks for
/// it (1.68): a line in Settings, in the Sessions tab and on Overview.
public struct MissingPermissionLine: View {
    private let text: String
    private let color: Color
    private let button: String
    private let action: () -> Void
    private let onNotNow: (() -> Void)?

    /// - Parameter onNotNow: nil where the line stays for as long as it is true.
    public init(
        text: String, color: Color = .secondary, button: String, action: @escaping () -> Void,
        onNotNow: (() -> Void)? = nil
    ) {
        self.text = text
        self.color = color
        self.button = button
        self.action = action
        self.onNotNow = onNotNow
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(button, action: action)
                if let onNotNow {
                    Button(L10n.sessionNotebook.inviteNotNow, action: onNotNow)
                }
            }
            .buttonStyle(.link)
        }
        .font(.system(size: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
