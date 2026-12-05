#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// 1.65 (A3): the window the steps of "Finish setup" start from.
///
/// The popover closes when another window takes the keyboard focus, and the
/// folder panel and the keychain dialog both do. Started from the popover,
/// their result landed in a popover nobody was looking at. This window stays,
/// carries the folder panel as a sheet, and shows what came of it. It opens
/// from a click on one of the card's buttons, never by itself.
///
/// An AppKit window for the reason `FirstRunWelcomeController` gives: it is
/// opened from outside any scene.
@MainActor
public final class MacSetupWindow {
    public static let shared = MacSetupWindow()
    nonisolated static let width: CGFloat = 420

    private(set) var window: NSWindow?
    private let controller: MacSetupController
    private var outcomes: AnyCancellable?
    private var language: AnyCancellable?
    private let closeObserver = CloseObserver()

    init(controller: MacSetupController = .shared) {
        self.controller = controller
    }

    /// The window, in front of every other app's. Asks for nothing itself.
    @discardableResult
    public func show(_ state: AppState) -> NSWindow {
        let window = self.window ?? makeWindow(state)
        self.window = window
        window.title = L10n.finishSetup.title
        bringBack()
        return window
    }

    /// In front again, if it is still open: closing it is an answer too.
    func bringBack() {
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        // `makeKeyAndOrderFront` alone leaves an LSUIElement app's window
        // behind the frontmost app.
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func close() { window?.close() }

    private func makeWindow(_ state: AppState) -> NSWindow {
        let hosting = NSHostingController(
            rootView: MacSetupWindowContent(controller: controller, onClose: { [weak self] in self?.close() })
                .environmentObject(state)
                .environmentObject(state.authState)
                .environmentObject(state.providerState)
                .displayLocaleRoot()
        )
        // The height follows the content: rows come and go while it is open.
        hosting.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize, .preferredContentSize]

        let fallback = NSSize(width: Self.width, height: 260)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: fallback),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hosting
        // Lay out first, then adopt the measured size if it is sane
        // (`FirstRunWelcomeController`): a hosting view that has never been in
        // a window can measure zero, and that is no window at all.
        hosting.view.layoutSubtreeIfNeeded()
        let measured = hosting.view.fittingSize
        window.setContentSize(measured.width >= 200 && measured.height >= 60 ? measured : fallback)
        window.level = .normal
        // Over a full-screen app too, where a menu bar app is often used: a
        // plain window would switch Spaces.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = closeObserver

        outcomes = state.$collectorOutcomes.dropFirst().sink { [controller] outcomes in
            controller.outcomesArrived(outcomes)
        }
        // The content is drawn again in the new language; the title is AppKit's.
        // On the next turn, because `$override` publishes before it changes.
        language = LocaleOverrideStore.shared.$override.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak window] _ in window?.title = L10n.finishSetup.title }
        closeObserver.onClose = { [weak self] in
            guard let self else { return }
            self.window = nil
            self.outcomes = nil
            self.language = nil
            self.controller.windowClosed()
        }
        return window
    }

    private final class CloseObserver: NSObject, NSWindowDelegate {
        var onClose: (() -> Void)?
        func windowWillClose(_ notification: Notification) {
            onClose?()
            onClose = nil
        }
    }
}

/// `MacSetupWindowBody` with what the app knows now.
struct MacSetupWindowContent: View {
    @EnvironmentObject private var state: AppState
    // Parts of `state` that publish on their own.
    @EnvironmentObject private var authState: AuthState
    @EnvironmentObject private var providerState: ProviderState
    @ObservedObject var controller: MacSetupController
    @ObservedObject private var privacy = PrivacySettings.shared
    @ObservedObject private var language = LocaleOverrideStore.shared
    let onClose: () -> Void

    init(controller: MacSetupController, onClose: @escaping () -> Void) {
        self.controller = controller
        self.onClose = onClose
    }

    var body: some View {
        let inputs = state.setupInputs(privacy: privacy, settled: controller.settled)
        let rows = MacSetupChecklist.rows(inputs, on: .window)
        let phase = MacSetupWindowPhase.of(
            mayReadThisMac: inputs.mayReadThisMac, step: controller.step, hasRows: !rows.isEmpty,
            isFollowingUp: controller.isFollowingUp, message: controller.message,
            toolsWereChecked: controller.toolsWereChecked)
        MacSetupWindowBody(
            phase: phase, rows: rows, step: controller.step, message: controller.message,
            onAction: { controller.perform($0, state.setupActions(privacy: privacy)) },
            onDone: onClose)
            .languageKeyed(language.override)
            .onChange(of: phase) { phase in
                // Signed out, "Not now" or Demo: the window has no subject. Not
                // here and now: this runs while the window's view is updating.
                if phase == .closed { Task { onClose() } }
            }
    }
}
#endif
