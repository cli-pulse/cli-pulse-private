// MacSignInWindow — the small window a sign-in with Apple, Google or GitHub
// happens next to (`MacSignInFlow`).
//
// It is what Apple's sheet and the browser session are anchored to, and it says
// what is going on while the popover is closed. A plain AppKit window for the
// reasons `FirstRunWelcomeController` gives, and one more: the flow needs the
// `NSWindow` itself, at once.

#if os(macOS)
import AppKit
import Combine
import SwiftUI

@MainActor
final class MacSignInWindowController: MacSignInWindowing {
    private var window: NSWindow?
    private var hosting: NSHostingView<Root>?
    private var contents: AnyCancellable?
    private let closeObserver = CloseObserver()

    var anchor: NSWindow? { window }

    func present(_ flow: MacSignInFlow) {
        guard window == nil else { return bringForward() }
        guard let authState = flow.state?.authState else { return }

        let hosting = NSHostingView(rootView: Root(
            phase: flow.phase, account: nil,
            onCancel: { [weak flow] in flow?.cancel() },
            onClose: { [weak self] in self?.close() }))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: MacSignInWindowView.width, height: 160)),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.title = L10n.macSignIn.windowTitle
        window.level = .normal
        // A menu bar app is often used over a full-screen app, and this window
        // has to come up there, not on another Space.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.delegate = closeObserver
        self.window = window
        self.hosting = hosting
        closeObserver.onClose = { [weak self, weak flow] in
            // First, so that a `close()` the flow answers with finds no window.
            self?.window = nil
            self?.hosting = nil
            self?.contents = nil
            flow?.windowClosed()
        }
        // The new values are handed over as they are published, so the content
        // and the window's size change together.
        contents = Publishers.CombineLatest(flow.$phase, authState.$userEmail)
            .sink { [weak self] phase, email in self?.show(phase, email: email) }
        window.center()
        bringForward()
    }

    func bringForward() {
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        // Both calls are needed: the app is LSUIElement, and without this the
        // window stays behind the browser.
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
    }

    private func show(_ phase: MacSignInPhase, email: String) {
        // Idle: the window is about to close.
        guard phase != .idle, let window, let hosting else { return }
        hosting.rootView.phase = phase
        hosting.rootView.account = email.isEmpty ? nil : email
        // As in `FirstRunWelcomeController`: the measured size only if it is
        // sane. The messages differ in length, so it is measured again for each.
        hosting.layoutSubtreeIfNeeded()
        let measured = hosting.fittingSize
        if measured.width >= 200, measured.height >= 80 { window.setContentSize(measured) }
    }

    struct Root: View {
        var phase: MacSignInPhase
        var account: String?
        let onCancel: () -> Void
        let onClose: () -> Void
        /// Watched here, so that turning the switch on takes the address off a
        /// window that is already open.
        @AppStorage(PersonalInfoMask.defaultsKey) var hidePersonalInfo = false

        var body: some View {
            MacSignInWindowView(
                phase: phase, account: hidePersonalInfo ? nil : account, onCancel: onCancel, onClose: onClose
            )
            .displayLocaleRoot()
        }
    }

    /// `NSWindowDelegate` has to be an `NSObject`, which this controller is not.
    private final class CloseObserver: NSObject, NSWindowDelegate {
        var onClose: (() -> Void)?
        func windowWillClose(_ notification: Notification) {
            let closed = onClose
            onClose = nil
            closed?()
        }
    }
}

/// Takes plain values, so every state can be drawn without a sign-in.
public struct MacSignInWindowView: View {
    static let width: CGFloat = 360

    private let phase: MacSignInPhase
    private let account: String?
    private let onCancel: () -> Void
    private let onClose: () -> Void
    @ObservedObject private var language = LocaleOverrideStore.shared

    /// - Parameter account: the address to show; nil when there is none, or
    ///   when personal information is hidden.
    public init(
        phase: MacSignInPhase, account: String?, onCancel: @escaping () -> Void, onClose: @escaping () -> Void
    ) {
        self.phase = phase
        self.account = account
        self.onCancel = onCancel
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 14) {
            switch phase {
            case .idle:
                EmptyView()
            case .waiting(let method):
                ProgressView().controlSize(.small)
                line(method == .apple ? L10n.macSignIn.waitingApple : L10n.macSignIn.waitingBrowser(method.brand))
                Button(L10n.common.cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
            case .finishing:
                ProgressView().controlSize(.small)
                line(L10n.macSignIn.finishing)
            case .signedIn:
                title(L10n.macSignIn.doneTitle, symbol: "checkmark.circle.fill", color: .green)
                if let account { line(L10n.macSignIn.doneAccount(account)).textSelection(.enabled) }
                line(L10n.macSignIn.doneBody)
                Button(L10n.common.done, action: onClose)
                    .keyboardShortcut(.defaultAction)
            case .failed(let message):
                title(L10n.macSignIn.failedTitle, symbol: "exclamationmark.triangle.fill", color: .orange)
                line(message).textSelection(.enabled)
                Button(L10n.common.close, action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: Self.width)
    }

    private func title(_ text: String, symbol: String, color: Color) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 28))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text).font(.headline)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
