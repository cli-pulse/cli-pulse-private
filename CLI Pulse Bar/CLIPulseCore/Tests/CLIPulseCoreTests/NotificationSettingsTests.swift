import UserNotifications
import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// 1.67: a Mac that is signed out or not paired has alerts too, and had
/// neither the switches for their notifications nor the notifications.
final class NotificationSettingsTests: XCTestCase {

    // MARK: - The switches

    func testEveryMacThatReadsSomethingHasTheSwitches() {
        for signedIn in [false, true] {
            for paired in [false, true] {
                for localMode in [false, true] {
                    let sections = SettingsAccountSections(
                        isAuthenticated: signedIn, isPaired: paired, isLocalMode: localMode,
                        runtimeOffersCompanionCLI: true, runtimeOffersBackgroundSync: true)
                    let route = RefreshRouter.decide(
                        isAuthenticated: signedIn, isDemoMode: false, isPaired: paired, isLocalMode: localMode,
                        isMacOS: true)
                    // General, under the picker, has them for a paired account.
                    let places = [sections.pairedAccountSettings, sections.notifications].filter { $0 }.count
                    XCTAssertEqual(
                        places, route == .noOp ? 0 : 1, "signed in \(signedIn), paired \(paired), local mode \(localMode)")
                }
            }
        }
    }

    private static let app = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("CLI Pulse Bar")

    private func source(_ file: String) throws -> String {
        try String(contentsOf: Self.app.appendingPathComponent(file), encoding: .utf8)
    }

    /// The part of a view's source from `start` to the end of that member.
    private func member(_ start: String, of source: String) throws -> Substring {
        let begin = try XCTUnwrap(source.range(of: start), start)
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: begin.upperBound..<source.endIndex))
        return source[begin.upperBound..<end.lowerBound]
    }

    func testTheBlockIsDrawnOnceInEachState() throws {
        let block = "NotificationSettingsRows()"
        let settings = try source("SettingsTab.swift")
        for branch in ["private var signedOutSections: some View {", "private var authenticatedSection: some View {"] {
            let view = try member(branch, of: settings)
            XCTAssertEqual(view.components(separatedBy: block).count, 2, branch)
            XCTAssertTrue(
                view.contains("if accountSections.notifications {\n                Divider()\n                \(block)"), branch)
        }
        XCTAssertEqual(settings.components(separatedBy: block).count, 3)
        XCTAssertEqual(try source("GeneralSection.swift").components(separatedBy: block).count, 2)
    }

    // MARK: - Asking macOS

    func testEachSwitchAsksWhenTurnedOn() throws {
        let general = try source("GeneralSection.swift")
        let start = try XCTUnwrap(general.range(of: "struct NotificationSettingsRows: View {"))
        let end = try XCTUnwrap(general.range(of: "\n}\n", range: start.upperBound..<general.endIndex))
        let rows = String(general[start.upperBound..<end.lowerBound])
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: ").count, 3, "the switches")
        XCTAssertEqual(rows.components(separatedBy: "Toggle(isOn: asking($state.").count, 3, "each of them")
        // When one is turned on, and never because Settings is on screen.
        let asking = try member("private func asking(", of: rows)
        XCTAssertTrue(asking.contains("guard $0, state.notificationsEnabled else { return }"))
        XCTAssertTrue(asking.contains("MacNotificationPermission.ask()"))
        XCTAssertEqual(rows.components(separatedBy: "MacNotificationPermission.ask()").count, 2)
        XCTAssertTrue(rows.contains(".task(id: controlActiveState) { isAllowed = await MacNotificationPermission.current() }"))
    }

    /// The Alerts tab asks too. The iPhone's sign-in rule is for its push
    /// token; a Mac in local mode has alerts and no account.
    @MainActor
    func testTheAlertsTabMayAskInLocalMode() {
        let state = MacNotificationRouterTests.inertState()
        for (signedIn, localMode) in [(false, false), (false, true), (true, false)] {
            state.isAuthenticated = signedIn
            state.isLocalMode = localMode
            XCTAssertEqual(state.mayAskToNotify, signedIn || localMode, "signed in \(signedIn), local mode \(localMode)")
        }
    }

    @MainActor
    func testOnlyADenialIsANo() async {
        XCTAssertNil(MacNotificationPermission.allowed(.notDetermined))
        XCTAssertEqual(MacNotificationPermission.allowed(.denied), false)
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            XCTAssertEqual(MacNotificationPermission.allowed(status), true)
        }
        let answer = await MacNotificationPermission.ask()
        XCTAssertNil(answer, "a test run asks nobody")
    }
}

#endif
