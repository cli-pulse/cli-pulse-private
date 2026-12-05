// MacSignInFlow — signing in on the Mac the way the same person did on the
// iPhone: Apple (App Store build), Google or GitHub.
//
// All three leave the popover. Apple's sheet and the browser take key focus, and
// the popover closes when it loses it. So the session, its PKCE verifier and
// what the person is told live here, for as long as the app does, and the
// anchor is a window of our own (`MacSignInWindowController`), never the popover.

#if os(macOS)
import AppKit
import AuthenticationServices
import Combine
import Foundation

/// The ways into an account that leave the popover.
public enum MacSignInMethod: String, CaseIterable, Sendable {
    case apple, google, github

    /// Apple offers no Sign in with Apple capability to Developer ID apps, and
    /// an app that carries the entitlement without a profile that grants it is
    /// killed at launch. So that build has no Apple button and no Apple code.
    public static var offersApple: Bool {
        #if DEVID_BUILD
        return false
        #else
        return true
        #endif
    }

    /// In drawing order. Apple first wherever it exists (guideline 4.8).
    public static func offered(apple: Bool = MacSignInMethod.offersApple) -> [MacSignInMethod] {
        apple ? [.apple, .google, .github] : [.google, .github]
    }

    /// A name, the same in every language.
    public var brand: String {
        switch self {
        case .apple: return "Apple"
        case .google: return "Google"
        case .github: return "GitHub"
        }
    }
}

public enum MacSignInPhase: Equatable, Sendable {
    case idle
    /// Apple's sheet or the browser is open.
    case waiting(MacSignInMethod)
    /// Our server has the code or the token. It cannot be taken back.
    case finishing(MacSignInMethod)
    case signedIn
    case failed(String)

    public var isBusy: Bool {
        switch self {
        case .waiting, .finishing: return true
        case .idle, .signedIn, .failed: return false
        }
    }
}

/// What the end of a browser session means.
enum WebSignInAnswer: Equatable {
    /// The person closed it.
    case dismissed
    case failed(String)
    case code(String)

    static let callbackScheme = "clipulse"

    /// Stricter than the iPhone's `OAuthCallbackParser`, which looks at no
    /// scheme, host or path. Only the address this app asked for counts
    /// (`clipulse://auth/callback`), with one code in the query, where Supabase
    /// puts a PKCE code, and no token anywhere: this flow never asks for one,
    /// so a token was put there by someone else. An error wins over a code.
    /// Anything that is not that answer gets the app's own line, nothing from
    /// the URL, and no request.
    static func read(callbackURL: URL?, error: Error?) -> WebSignInAnswer {
        let generic = L10n.auth.signInFailedGeneric
        if let error {
            return WebAuthSessionFailure.signInMessage(for: error).map(failed) ?? .dismissed
        }
        guard
            let callbackURL,
            let parts = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
            parts.scheme == callbackScheme, parts.host == "auth", parts.path == "/callback",
            parts.user == nil, parts.password == nil, parts.port == nil
        else { return .failed(generic) }

        let query = parts.queryItems ?? []
        var fragmentParts = URLComponents()
        fragmentParts.query = parts.fragment
        let all = query + (fragmentParts.queryItems ?? [])
        guard !all.contains(where: { $0.name.lowercased().contains("token") }) else {
            return .failed(generic)
        }

        func value(_ name: String) -> String? {
            all.first { $0.name == name && $0.value?.isEmpty == false }?.value
        }
        if let refusal = value("error") {
            if refusal == "access_denied" { return .failed(L10n.auth.signInCancelled) }
            // As on the iPhone. Supabase writes the spaces as plus signs. Cut off,
            // because the window grows with its text.
            let detail = (value("error_description") ?? refusal).replacingOccurrences(of: "+", with: " ")
            return .failed("\(generic) (\(detail.prefix(200)))")
        }

        guard
            all.filter({ $0.name == "code" }).count == 1,
            let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty
        else { return .failed(generic) }
        return .code(code)
    }
}

/// What Apple's sheet returned.
struct AppleIDAnswer: Equatable, Sendable {
    let identityToken: String?
    let fullName: String?
    let email: String?
}

/// A browser session or an Apple request that is out. The system holds their
/// delegates and context providers weakly, so the flow keeps the owner alive.
@MainActor protocol MacSignInSession: AnyObject {
    func start() -> Bool
    func cancel()
}

@MainActor protocol MacSignInWindowing: AnyObject {
    var anchor: NSWindow? { get }
    func present(_ flow: MacSignInFlow)
    /// Only when it is still open: a window the person closed stays closed.
    func bringForward()
    func close()
}

@MainActor
public final class MacSignInFlow: ObservableObject {
    @Published public private(set) var phase: MacSignInPhase = .idle

    struct Seams {
        var window: MacSignInWindowing
        var webSession: @MainActor (
            _ url: URL, _ scheme: String, _ anchor: NSWindow,
            _ answered: @escaping @MainActor (URL?, Error?) -> Void
        ) -> MacSignInSession
        /// nil in a Developer ID build, which has no Apple code.
        var appleRequest: (@MainActor (
            _ nonceHash: String, _ anchor: NSWindow,
            _ answered: @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void
        ) -> MacSignInSession)?
        var nonce: () throws -> String
    }

    private(set) weak var state: AppState?
    private let seams: Seams
    /// Which click an answer belongs to. Every start and every end moves it on,
    /// so an answer from a session that was cancelled is never taken for the
    /// next one's.
    private var attempt: UInt64 = 0
    private var session: MacSignInSession?
    private var signInWatch: AnyCancellable?
    @Published private var emailSignInsOut = 0

    init(state: AppState, seams: Seams) {
        self.state = state
        self.seams = seams
    }

    public func start(_ method: MacSignInMethod) {
        guard let state else { return }
        guard !phase.isBusy else {
            seams.window.bringForward()
            return
        }
        guard !state.isAuthenticated, !emailSignInIsOut else { return }
        state.lastError = nil
        attempt &+= 1
        let mine = attempt
        phase = .waiting(method)
        seams.window.present(self)
        signInWatch = state.authState.$isAuthenticated
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in self?.signedIn() }

        // A QA or quarantined build: no browser, nothing asked of Apple.
        guard state.runtimeEnvironment.capabilities.allowsProductionCloudEndpoints else {
            return fail(L10n.auth.signInFailedGeneric)
        }
        switch method {
        case .apple: askApple(mine)
        case .google, .github: Task { await openBrowser(for: method, mine) }
        }
    }

    /// From `.waiting`: takes the sign-in back. While our server is answering
    /// there is nothing to take back, and only the window goes.
    public func cancel() {
        guard case .waiting = phase else {
            seams.window.close()
            return
        }
        let open = session
        endAttempt()
        phase = .idle
        open?.cancel()
        seams.window.close()
    }

    /// The window's close button, Cmd-W, Done and Close.
    func windowClosed() {
        switch phase {
        case .waiting: cancel()
        case .signedIn, .failed: phase = .idle
        case .idle, .finishing: break
        }
    }

    // MARK: - An email code or a password meanwhile

    /// Two sign-ins must not be out at once. Each installs its session in the
    /// API client, reads the profile, and only then writes the Keychain and the
    /// app's state, so two that overlap can leave the client holding one
    /// account and the app showing the other, and then no refresh works until
    /// a relaunch. Submitting an email code or a password therefore takes the
    /// open browser or Apple sheet back, and no new one starts until the
    /// server has answered (`AppState.emailSignIn`). Once the server has the
    /// browser's code or Apple's token there is nothing to take back, and the
    /// email code or password is not sent (`isFinishing`).
    func emailSignInBegan() {
        emailSignInsOut += 1
        if case .waiting = phase { cancel() }
    }

    func emailSignInEnded() {
        emailSignInsOut -= 1
    }

    /// `start` does nothing while this is true, so the form's buttons must not
    /// look as if it would. Kept here, because the form is rebuilt by a tab or a
    /// language switch while the request is out.
    public var emailSignInIsOut: Bool { emailSignInsOut > 0 }

    /// Asked here and not of `AppState.isLoading`: a refresh that ends
    /// meanwhile clears that flag.
    var isFinishing: Bool {
        if case .finishing = phase { return true }
        return false
    }

    // MARK: - Google and GitHub

    private func openBrowser(for method: MacSignInMethod, _ mine: UInt64) async {
        // A verifier of its own for every click. It lives in this closure only,
        // so it can only be used with the code its own session returned.
        let authorize = await state?.oauthURL(provider: method.rawValue)
        guard isWaiting(mine) else { return }
        guard let (url, codeVerifier) = authorize, let anchor = seams.window.anchor else {
            return fail(L10n.auth.signInFailedGeneric)
        }
        let session = seams.webSession(
            Self.page(url, for: method), WebSignInAnswer.callbackScheme, anchor
        ) { [weak self] callbackURL, error in
            guard let self, self.isWaiting(mine) else { return }
            switch WebSignInAnswer.read(callbackURL: callbackURL, error: error) {
            case .dismissed: self.cancel()
            case .failed(let message): self.fail(message)
            case .code(let code):
                self.finish(method, mine) { await $0.exchangeOAuthCode(code: code, codeVerifier: codeVerifier) }
            }
        }
        begin(session, mine)
    }

    /// Google shows its account list first. The session shares the browser's
    /// cookies, and a Mac is often signed in to a work account already: without
    /// the list Google would take that one without a question. Supabase passes
    /// extra query items on to the provider.
    private static func page(_ url: URL, for method: MacSignInMethod) -> URL {
        guard method == .google, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "prompt", value: "select_account")]
        return parts.url ?? url
    }

    // MARK: - Apple

    private func askApple(_ mine: UInt64) {
        guard let appleRequest = seams.appleRequest, let anchor = seams.window.anchor else {
            return fail(L10n.auth.signInFailedGeneric)
        }
        guard let nonce = try? seams.nonce() else { return fail(L10n.auth.appleNonceFailed) }
        // Apple signs the hash into the token; our server gets the value itself.
        let request = appleRequest(CryptoHelpers.sha256HexUtf8(nonce), anchor) { [weak self] result in
            guard let self, self.isWaiting(mine) else { return }
            switch result {
            case .failure(let error):
                if let message = AppleSignInFailure.signInMessage(for: error) {
                    self.fail(message)
                } else {
                    self.cancel()
                }
            case .success(let answer):
                guard let token = answer.identityToken, !token.isEmpty else {
                    return self.fail(L10n.auth.appleNoToken)
                }
                self.finish(.apple, mine) {
                    await $0.signInWithApple(
                        identityToken: token, nonce: nonce, fullName: answer.fullName, email: answer.email)
                }
            }
        }
        begin(request, mine)
    }

    // MARK: - Both

    /// Whether an answer still belongs to the sign-in that is out. Anything
    /// else is a late or a second answer and is dropped without a word.
    private func isWaiting(_ mine: UInt64) -> Bool {
        guard mine == attempt, case .waiting = phase else { return false }
        return state?.isAuthenticated == false
    }

    private func begin(_ session: MacSignInSession, _ mine: UInt64) {
        self.session = session
        if !session.start(), isWaiting(mine) { fail(L10n.auth.signInFailedGeneric) }
    }

    private func finish(
        _ method: MacSignInMethod, _ mine: UInt64, _ exchange: @escaping @MainActor (AppState) async -> Void
    ) {
        guard let state else { return }
        session = nil
        phase = .finishing(method)
        seams.window.bringForward()
        Task {
            await exchange(state)
            // Still finishing: the account never became current, so it failed.
            guard mine == attempt, case .finishing = phase else { return }
            fail(state.lastError ?? L10n.auth.signInFailedGeneric)
        }
    }

    /// The app has an account now. Read from `isAuthenticated`, not from the
    /// end of the exchange: that returns only after the subscription was looked
    /// up and the account's provider list was sent.
    private func signedIn() {
        switch phase {
        case .finishing:
            // The one our server was asked for: meanwhile no kept session is
            // restored (`AppState.isSignInOut`), and a Mac has no Try Demo.
            endAttempt()
            phase = .signedIn
            signInWatch = state?.authState.$isAuthenticated
                .dropFirst()
                .filter { !$0 }
                .sink { [weak self] _ in self?.signedOut() }
            seams.window.bringForward()
        case .waiting:
            // Another way in was faster: a restored session, or Demo.
            cancel()
        case .idle, .signedIn, .failed:
            break
        }
    }

    /// Signed out again with the window still open: it must not go on saying
    /// the opposite.
    private func signedOut() {
        guard phase == .signedIn else { return }
        signInWatch = nil
        phase = .idle
        seams.window.close()
    }

    /// In the window and in the form: the popover may be closed or open.
    private func fail(_ message: String) {
        endAttempt()
        state?.lastError = message
        phase = .failed(message)
        seams.window.bringForward()
    }

    private func endAttempt() {
        attempt &+= 1
        session = nil
        signInWatch = nil
    }
}

// MARK: - The real browser session and the real Apple request

extension MacSignInFlow.Seams {
    @MainActor static var live: Self {
        Self(
            window: MacSignInWindowController(),
            webSession: { LiveWebSignInSession(url: $0, scheme: $1, anchor: $2, answered: $3) },
            appleRequest: liveAppleRequest,
            nonce: { try AuthNonce.random() })
    }
}

/// Owns the system's session and is its context provider, which the session
/// holds weakly.
@MainActor
private final class LiveWebSignInSession: NSObject, MacSignInSession, ASWebAuthenticationPresentationContextProviding {
    private let session: ASWebAuthenticationSession
    private let anchor: NSWindow

    init(url: URL, scheme: String, anchor: NSWindow, answered: @escaping @MainActor (URL?, Error?) -> Void) {
        self.anchor = anchor
        session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callbackURL, error in
            Task { @MainActor in answered(callbackURL, error) }
        }
        super.init()
        session.presentationContextProvider = self
        // As on the iPhone: the browser's own sign-in may be used.
        session.prefersEphemeralWebBrowserSession = false
    }

    func start() -> Bool { session.start() }
    func cancel() { session.cancel() }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
}

#if DEVID_BUILD
private let liveAppleRequest: (@MainActor (
    String, NSWindow, @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void
) -> MacSignInSession)? = nil
#else
@MainActor private func liveAppleRequest(
    nonceHash: String, anchor: NSWindow, answered: @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void
) -> MacSignInSession {
    LiveAppleIDRequest(nonceHash: nonceHash, anchor: anchor, answered: answered)
}

/// Owns the controller and is its delegate and context provider, which the
/// controller holds weakly.
@MainActor
private final class LiveAppleIDRequest: NSObject, MacSignInSession,
    ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let controller: ASAuthorizationController
    private let anchor: NSWindow
    private let answered: @MainActor (Result<AppleIDAnswer, Error>) -> Void

    init(
        nonceHash: String, anchor: NSWindow, answered: @escaping @MainActor (Result<AppleIDAnswer, Error>) -> Void
    ) {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.fullName, .email]
        request.nonce = nonceHash
        controller = ASAuthorizationController(authorizationRequests: [request])
        self.anchor = anchor
        self.answered = answered
        super.init()
        controller.delegate = self
        controller.presentationContextProvider = self
    }

    func start() -> Bool {
        controller.performRequests()
        return true
    }

    func cancel() { controller.cancel() }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { anchor }

    func authorizationController(
        controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        let credential = authorization.credential as? ASAuthorizationAppleIDCredential
        answered(.success(AppleIDAnswer(
            identityToken: credential?.identityToken.flatMap { String(data: $0, encoding: .utf8) },
            fullName: AppleSignInName.fullName(from: credential?.fullName),
            email: credential?.email)))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        answered(.failure(error))
    }
}
#endif
#endif
