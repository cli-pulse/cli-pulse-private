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
}

#endif
