#if os(macOS)
import XCTest

/// What a unit test cannot see running: which Apple code is compiled into a
/// Developer ID build, which control starts an Apple sign-in on the Mac, and
/// that every screen draws the one form (`MacSignInForm`, in the app target).
final class MacSignInSourceTests: XCTestCase {

    private var barRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // CLIPulseCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // CLIPulseCore
            .deletingLastPathComponent()  // CLI Pulse Bar
    }

    /// The lines of `source` that are code and that a Developer ID build compiles.
    private func developerIDLines(_ source: String) -> [String] {
        var kept: [String] = []
        // For each open #if: whether a Developer ID build takes this branch.
        var branches: [Bool] = []
        for line in source.components(separatedBy: "\n") {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("#if") {
                branches.append(code != "#if !DEVID_BUILD")
            } else if code.hasPrefix("#else") {
                // Only a DEVID_BUILD condition splits a file here into two
                // branches of which one is certainly not compiled.
                if let open = branches.popLast() { branches.append(!open) }
            } else if code.hasPrefix("#endif") {
                _ = branches.popLast()
            } else if !branches.contains(false), !code.hasPrefix("//") {
                kept.append(code)
            }
        }
        return kept
    }

    func test_the_developer_id_build_compiles_no_apple_code() throws {
        for (path, apple, other) in [
            ("CLIPulseCore/Sources/CLIPulseCore/MacSignInFlow.swift",
             "ASAuthorizationAppleIDProvider()", "ASWebAuthenticationSession(url:"),
            ("CLI Pulse Bar/MacSignInForm.swift",
             "ASAuthorizationAppleIDButton(authorizationButtonType:", "flow.start(method)"),
        ] {
            let source = try String(contentsOf: barRoot.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains(apple), "control: the App Store build has it: \(path)")
            let lines = developerIDLines(source)
            XCTAssertTrue(lines.contains { $0.contains(other) }, "control: it has the browser: \(path)")
            XCTAssertEqual(lines.filter { $0.contains("ASAuthorization") || $0.contains("start(.apple)") }, [], path)
        }
    }

    /// SwiftUI's own button starts the request itself and hangs Apple's sheet on
    /// the popover, which closes under it.
    func test_the_mac_never_uses_swiftuis_apple_button() throws {
        var read = 0
        for folder in ["CLI Pulse Bar", "CLIPulseCore/Sources/CLIPulseCore"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: barRoot.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                read += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                XCTAssertFalse(source.contains("SignInWithAppleButton("), file.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(read, 100, "control: the sources were found")
    }

    // MARK: - One form

    /// The app target's sources by file name, without `//` comments.
    private func appCode() throws -> [String: String] {
        let folder = barRoot.appendingPathComponent("CLI Pulse Bar")
        var code: [String: String] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            code[file.lastPathComponent] = try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: "\n")
                .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
                .joined(separator: "\n")
        }
        return code
    }

    private func count(_ text: String, in source: String) -> Int {
        source.components(separatedBy: text).count - 1
    }

    private func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Settings and both wizards had a form each, and the three had drifted
    /// apart. Whoever signs in from a screen of its own passes by what the form
    /// does about a browser sign-in that is open.
    func test_every_screen_draws_the_one_form() throws {
        let code = try appCode()
        XCTAssertGreaterThan(code.count, 30, "control: the sources were found")
        XCTAssertEqual(
            code.mapValues { count("MacSignInForm(", in: $0) }.filter { $0.value > 0 },
            ["SettingsTab.swift": 1, "OnboardingWizardView.swift": 2])
        for call in [".sendOTP(", ".verifyOTP(", ".signInWithPassword(", ".resetOTP("] {
            XCTAssertEqual(
                code.filter { $0.value.contains(call) }.map(\.key), ["MacSignInForm.swift"], call)
        }
    }

    /// Every button goes through the flow, which has the window, the one
    /// attempt and the Developer ID rule. The form starts nothing itself.
    func test_the_form_signs_in_through_the_flow() throws {
        let form = try XCTUnwrap(try appCode()["MacSignInForm.swift"])
        XCTAssertTrue(form.contains("ForEach(MacSignInMethod.offered(apple: offersApple), id: \\.self)"))
        XCTAssertTrue(form.contains("var offersApple = MacSignInMethod.offersApple"))
        XCTAssertEqual(count("flow.start(", in: form), 2, "Apple's button, and the one Google and GitHub share")
        XCTAssertTrue(
            form.contains("if !offersApple { note(L10n.macSignIn.appleElsewhereHint) }"),
            "the note is there exactly where Apple's button is not")
        XCTAssertTrue(
            form.contains(".disabled(flow.emailSignInIsOut)"),
            "the flow starts nothing beside an email sign-in, also after the form was rebuilt")
        for other in ["ASAuthorizationController", "performRequests", "ASWebAuthenticationSession", "oauthURL"] {
            XCTAssertFalse(form.contains(other), other)
        }
    }

    /// The setup wizards redraw in place on a language switch and hand the form
    /// the same inputs, so it has to watch the language itself.
    func test_the_form_follows_a_language_switch() throws {
        let form = try XCTUnwrap(try appCode()["MacSignInForm.swift"])
        XCTAssertTrue(form.contains("@ObservedObject private var language = LocaleOverrideStore.shared"))
    }

    /// The typed password and code are gone once someone is signed in: the
    /// screens outlive the sign-in, and the form comes back after a sign-out.
    func test_a_sign_in_clears_what_was_typed() throws {
        let code = try appCode()
        XCTAssertTrue(
            squeezed(try XCTUnwrap(code["SettingsTab.swift"])).contains(
                ".onChange(of: authState.isAuthenticated) { isAuthenticated in if isAuthenticated { signInDraft = MacSignInDraft() } }"))
        let wizards = squeezed(try XCTUnwrap(code["OnboardingWizardView.swift"]))
        XCTAssertTrue(wizards.contains(
            ".onChange(of: authState.isAuthenticated) { isAuthenticated in guard isAuthenticated else { return } signInDraft.clearSecrets()"))
        XCTAssertTrue(wizards.contains(
            ".onChange(of: authState.isAuthenticated) { isAuth in if isAuth { signInDraft.clearSecrets()"))
        XCTAssertTrue(
            squeezed(try XCTUnwrap(code["MacSignInForm.swift"])).contains(
                "mutating func clearSecrets() { code = \"\" password = \"\" usesPassword = false }"))
    }
}
#endif
