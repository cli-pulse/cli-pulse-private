import AuthenticationServices
import SwiftUI
import CLIPulseCore

/// What was typed into the sign-in form. Held by the screen around the form, not
/// by the form: in Settings a language switch rebuilds the form (`languageKeyed`),
/// and must not lose it.
struct MacSignInDraft: Equatable {
    var email = ""
    var code = ""
    var password = ""
    var usesPassword = false

    mutating func clearSecrets() {
        code = ""
        password = ""
        usesPassword = false
    }
}

/// The one Mac sign-in form: Settings and both setup wizards.
///
/// Apple, Google and GitHub go through `MacSignInFlow`, whose own window stays
/// open while the popover closes. Under them is the email part, in one of three
/// modes: a code by email, the code that was sent, and a password. The password
/// is mainly for App Review, whose demo mailbox receives no mail. A button's
/// label never changes with what is typed beside it.
struct MacSignInForm: View {
    enum Size {
        case settings, wizard

        var fontSize: CGFloat { self == .settings ? 11 : 13 }
        var alignment: HorizontalAlignment { self == .settings ? .leading : .center }
        var textAlignment: TextAlignment { self == .settings ? .leading : .center }
    }

    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var flow: MacSignInFlow
    @Binding var draft: MacSignInDraft
    let size: Size
    var offersApple = MacSignInMethod.offersApple
    /// Observed so a language switch redraws the form: the wizards around it
    /// hand it the same inputs, and SwiftUI would keep its old body. Apple's
    /// button draws its own text, in the language the app was launched in.
    @ObservedObject private var language = LocaleOverrideStore.shared
    /// A code or a password is on its way. `MacSignInFlow` starts nothing
    /// beside it, so the buttons must not look as if it would.
    @State private var emailSignInIsOut = false

    var body: some View {
        VStack(alignment: size.alignment, spacing: 10) {
            note(L10n.macSignIn.sameAccountHint)
            providerPart
            if !offersApple { note(L10n.macSignIn.appleElsewhereHint) }
            orDivider
            emailPart
                .disabled(isFinishing)
            if let error = state.lastError {
                note(error, color: .red)
            }
        }
    }

    // MARK: - Apple, Google, GitHub

    @ViewBuilder
    private var providerPart: some View {
        switch flow.phase {
        case .idle, .signedIn, .failed:
            VStack(spacing: 8) {
                ForEach(MacSignInMethod.offered(apple: offersApple), id: \.self) { method in
                    providerButton(method)
                }
            }
            .disabled(emailSignInIsOut)
        case .waiting(let method):
            HStack(spacing: 8) {
                progress(method == .apple ? L10n.macSignIn.waitingApple : L10n.macSignIn.waitingBrowser(method.brand))
                Button(L10n.common.cancel) { flow.cancel() }
                    .controlSize(.small)
            }
        case .finishing:
            progress(L10n.macSignIn.finishing)
        }
    }

    @ViewBuilder
    private func providerButton(_ method: MacSignInMethod) -> some View {
        switch method {
        case .apple:
            #if DEVID_BUILD
            EmptyView()
            #else
            AppleIDButton(style: colorScheme == .dark ? .white : .black) { flow.start(.apple) }
                .frame(maxWidth: .infinity)
                .frame(height: Self.providerButtonHeight)
                // The style can only be set when the button is made.
                .id(colorScheme)
            #endif
        case .google:
            webButton(.google, L10n.auth.signInGoogle, symbol: "globe")
        case .github:
            webButton(.github, L10n.auth.signInGithub, symbol: "chevron.left.forwardslash.chevron.right")
        }
    }

    private static let providerButtonHeight: CGFloat = 30
    private static let providerButtonRadius: CGFloat = 6

    /// Drawn here and not `.bordered`, whose height is the system's: every way
    /// in has the size of Apple's button.
    private func webButton(_ method: MacSignInMethod, _ title: String, symbol: String) -> some View {
        Button {
            flow.start(method)
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: Self.providerButtonHeight)
                .background(
                    RoundedRectangle(cornerRadius: Self.providerButtonRadius)
                        .fill(Color.primary.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Self.providerButtonRadius)
                        .strokeBorder(Color.primary.opacity(0.15))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var orDivider: some View {
        HStack(spacing: 8) {
            VStack { Divider() }
            Text(L10n.auth.or)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            VStack { Divider() }
        }
    }

    // MARK: - Email

    private var emailPart: some View {
        VStack(alignment: size.alignment, spacing: 8) {
            if draft.usesPassword {
                // No AutoFill in the sign-in path (1.60).
                NoAutoFillTextField(
                    placeholder: L10n.settings.email,
                    text: $draft.email,
                    voiceOverLabel: L10n.settings.email,
                    fontSize: size.fontSize,
                    singleLine: true,
                    onSubmit: signInWithPassword
                )
                .frame(maxWidth: .infinity, minHeight: 22)

                SecureField(L10n.auth.passwordLabel, text: $draft.password)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: size.fontSize))
                    .onSubmit(signInWithPassword)

                submitButton(L10n.auth.passwordSignIn, enabled: canSignInWithPassword, action: signInWithPassword)

                link(L10n.auth.useEmailCode) {
                    draft.usesPassword = false
                    draft.password = ""
                    state.lastError = nil
                }
            } else if state.otpSent {
                note(L10n.auth.codeSentTo(state.otpEmail))

                TextField(L10n.auth.codePlaceholder, text: $draft.code)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .onSubmit(verifyCode)

                submitButton(L10n.auth.verifyCode, enabled: canVerifyCode, action: verifyCode)

                HStack(spacing: 14) {
                    // Says where it goes: the wizards have a Back of their own.
                    link(L10n.onboardingWizard.backToEmail) {
                        draft.code = ""
                        state.resetOTP()
                    }
                    link(L10n.auth.resendCode) {
                        draft.code = ""
                        Task { await state.sendOTP(email: state.otpEmail) }
                    }
                    .disabled(isBusy)
                }
            } else {
                NoAutoFillTextField(
                    placeholder: L10n.settings.email,
                    text: $draft.email,
                    voiceOverLabel: L10n.settings.email,
                    fontSize: size.fontSize,
                    singleLine: true,
                    onSubmit: sendCode
                )
                .frame(maxWidth: .infinity, minHeight: 22)

                submitButton(L10n.auth.sendCode, enabled: canSendCode, action: sendCode)

                link(L10n.auth.usePassword) {
                    draft.usesPassword = true
                    state.lastError = nil
                }
            }
        }
    }

    /// Our server has the browser's code or Apple's token. An email code or a
    /// password is not sent beside it (`AppState.isBrowserSignInFinishing`).
    /// Asked of the flow as well as `isLoading`, which a refresh that ends
    /// meanwhile clears.
    private var isFinishing: Bool {
        if case .finishing = flow.phase { return true }
        return false
    }

    private var isBusy: Bool { state.isLoading || isFinishing }
    private var typedCode: String { draft.code.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSendCode: Bool { draft.email.contains("@") && !isBusy }
    private var canSignInWithPassword: Bool { canSendCode && !draft.password.isEmpty }
    private var canVerifyCode: Bool { !typedCode.isEmpty && !isBusy }

    private func sendCode() {
        guard canSendCode else { return }
        Task { await state.sendOTP(email: draft.email) }
    }

    private func verifyCode() {
        guard canVerifyCode else { return }
        emailSignInIsOut = true
        Task {
            await state.verifyOTP(code: typedCode)
            emailSignInIsOut = false
        }
    }

    private func signInWithPassword() {
        guard canSignInWithPassword else { return }
        emailSignInIsOut = true
        Task {
            await state.signInWithPassword(email: draft.email, password: draft.password)
            emailSignInIsOut = false
        }
    }

    // MARK: - Pieces

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(color)
            .multilineTextAlignment(size.textAlignment)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func submitButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                // While finishing, the spinner is above.
                if state.isLoading, !isFinishing { ProgressView().controlSize(.small) }
                Text(title)
                    .font(.system(size: size.fontSize, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(PulseTheme.accent)
        .disabled(!enabled)
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 10))
        }
        .buttonStyle(.link)
    }

    // MARK: - Apple's button

    #if !DEVID_BUILD
    /// AppKit's button, which only reports the click. SwiftUI's starts the
    /// request itself and hangs Apple's sheet on the popover, which closes
    /// under it.
    private struct AppleIDButton: NSViewRepresentable {
        let style: ASAuthorizationAppleIDButton.Style
        let action: () -> Void

        func makeNSView(context: Context) -> ASAuthorizationAppleIDButton {
            let button = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: style)
            button.cornerRadius = MacSignInForm.providerButtonRadius
            button.target = context.coordinator
            button.action = #selector(Coordinator.clicked)
            // As wide and as high as the form asks, not its own size.
            button.setContentHuggingPriority(.defaultLow, for: .horizontal)
            button.setContentHuggingPriority(.defaultLow, for: .vertical)
            return button
        }

        func updateNSView(_ nsView: ASAuthorizationAppleIDButton, context: Context) {
            context.coordinator.action = action
            nsView.isEnabled = context.environment.isEnabled
        }

        func makeCoordinator() -> Coordinator { Coordinator(action: action) }

        final class Coordinator: NSObject {
            var action: () -> Void
            init(action: @escaping () -> Void) { self.action = action }
            @objc func clicked() { action() }
        }
    }
    #endif
}
