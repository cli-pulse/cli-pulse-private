#if os(macOS)
import AppKit
import XCTest
@testable import CLIPulseCore

/// The real window beside a sign-in with Apple, Google or GitHub: that it
/// appears at a size a person can read, follows the flow, and that closing it
/// reaches the flow. The browser is a fake that never answers.
@MainActor
final class MacSignInWindowControllerTests: XCTestCase {

    private final class SilentSession: MacSignInSession {
        func start() -> Bool { true }
        func cancel() {}
    }

    private var savedLanguage: String?
    private var controller: MacSignInWindowController!
    private var state: AppState!
    private var flow: MacSignInFlow!
    private var answer: (@MainActor (URL?, Error?) -> Void)?

    override func setUp() async throws {
        savedLanguage = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("en")
        KeychainHelper.inMemoryStoreForTesting = [:]
        SessionRestoreStub.reset()
        SessionRestoreStub.respond { _ in .status(400, "{}") }
        controller = MacSignInWindowController()
        state = AppState(
            runtimeEnvironment: .init(
                channel: .production, bundleIdentifier: "test.mac-sign-in-window",
                fixedUserHome: nil, resolvedFixedUserHome: nil,
                capabilities: .init(
                    allowsTelemetry: false, allowsUnsandboxedMigration: false, allowsHelperRegistration: false,
                    allowsPermissionSnapshot: false, allowsStoreKitBootstrap: false, allowsLiveCollection: false,
                    allowsWidgetPublishing: false, allowsProductionCloudEndpoints: true,
                    allowsPassiveDiscovery: false, allowsInMemoryDemoRendering: false,
                    allowsBookmarkRestoration: false, allowsPetRestoration: false,
                    allowsHelperManifestRefresh: false, allowsAppUpdateRefresh: false,
                    allowsCurrencyNetworkRefresh: false, allowsCloudSessionRestore: false,
                    allowsBackgroundActivityAssertion: false),
                allowsProductionCloudEndpoints: true, shouldResetQAExperience: false),
            defaults: UploadOutcomeTests.freshDefaults(),
            api: APIClient(supabaseURL: "https://stub.cli-pulse.test", supabaseAnonKey: "anon",
                           session: SessionRestoreStub.session()),
            performLaunchSetup: false)
        flow = MacSignInFlow(state: state, seams: .init(
            window: controller,
            webSession: { [weak self] _, _, _, answered in
                self?.answer = answered
                return SilentSession()
            },
            appleRequest: nil, nonce: { "nonce" }))
    }

    override func tearDown() async throws {
        controller.close()
        controller = nil
        flow = nil
        state = nil
        answer = nil
        SessionRestoreStub.reset()
        KeychainHelper.inMemoryStoreForTesting = [:]
        LocaleOverrideStore.shared.set(savedLanguage)
    }

    private var visible: [NSWindow] {
        NSApplication.shared.windows.filter { $0.title == L10n.macSignIn.windowTitle && $0.isVisible }
    }

    func test_a_click_shows_a_window_a_person_can_read_and_close() throws {
        XCTAssertNil(controller.anchor)
        flow.start(.google)

        let window = try XCTUnwrap(visible.first, "no window")
        XCTAssertTrue(window === controller.anchor, "the window on screen is the anchor")
        XCTAssertGreaterThanOrEqual(window.frame.width, 200)
        XCTAssertGreaterThanOrEqual(window.frame.height, 100)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.collectionBehavior.contains([.moveToActiveSpace, .fullScreenAuxiliary]))
    }

    func test_a_second_click_does_not_stack_windows() {
        flow.start(.google)
        flow.start(.github)
        controller.present(flow)
        XCTAssertEqual(visible.count, 1)
    }

    /// The red button and Cmd-W.
    func test_closing_the_window_takes_the_sign_in_back() throws {
        flow.start(.google)
        try XCTUnwrap(visible.first).close()
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertNil(controller.anchor)
        XCTAssertEqual(visible.count, 0)

        flow.start(.google)
        XCTAssertEqual(visible.count, 1, "and the next click opens it again")
    }

    func test_cancel_closes_the_window() {
        flow.start(.google)
        flow.cancel()
        XCTAssertEqual(visible.count, 0)
        XCTAssertNil(controller.anchor)
    }

    /// The failure text is longer than the line before it, and is not cut off.
    func test_the_window_grows_with_its_text() async throws {
        flow.start(.google)
        let window = try XCTUnwrap(visible.first)
        let before = window.frame.height
        let deadline = Date().addingTimeInterval(5)
        while answer == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        let description = String(repeating: "word+", count: 40)
        answer?(URL(string: "clipulse://auth/callback?error=server_error&error_description=\(description)"), nil)
        guard case .failed = flow.phase else { return XCTFail("\(flow.phase)") }
        XCTAssertTrue(window.isVisible)
        XCTAssertGreaterThan(window.frame.height, before + 60)
    }

    /// `bringForward` is not `present`: a window the person closed stays closed.
    func test_bringing_a_closed_window_forward_opens_nothing() throws {
        flow.start(.google)
        try XCTUnwrap(visible.first).close()
        controller.bringForward()
        XCTAssertEqual(visible.count, 0)
    }

    /// Also when "Hide personal information" is turned on with the window open.
    func test_the_address_leaves_an_open_window_when_personal_information_is_hidden() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: PersonalInfoMask.defaultsKey)
        defer { defaults.set(saved, forKey: PersonalInfoMask.defaultsKey) }
        defaults.set(false, forKey: PersonalInfoMask.defaultsKey)

        flow.start(.google)
        let content = try XCTUnwrap(visible.first?.contentView)
        func height() -> CGFloat {
            content.layoutSubtreeIfNeeded()
            return content.fittingSize.height
        }
        func until(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        try await until { answer != nil }
        answer?(URL(string: "clipulse://auth/callback?code=code-1"), nil)
        // The account arrives before our server's answer, which the stub refuses.
        state.isAuthenticated = true
        XCTAssertEqual(flow.phase, .signedIn)

        let without = height()
        state.userEmail = "someone@example.test"
        try await until { height() > without }
        XCTAssertGreaterThan(height(), without, "control: the address has a line of its own")

        defaults.set(true, forKey: PersonalInfoMask.defaultsKey)
        try await until { height() == without }
        XCTAssertEqual(height(), without)
        XCTAssertEqual(visible.count, 1, "the rest of the window stays")
    }
}
#endif
