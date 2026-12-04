// 1.60: the Mac sign-in email fields take AutoFill out of the path.
//
// The two Email fields of the sign-in form (the password form and the
// email-code form) are `NoAutoFillTextField`s, which set no content type and no
// text completion, instead of SwiftUI `TextField`s, which AppKit may offer
// Keychain / iCloud Password AutoFill on. Return still submits, through the
// component's `onSubmit`. Shipped as insurance: it removes AutoFill from the
// sign-in path; it is not claimed to be the cause of any particular freeze.
//
// 1.65: Settings and both setup wizards draw one form, `MacSignInForm`
// (`MacSignInSourceTests`), so there is one file to read.
//
// The view lives in the app target, which this package cannot compile, so the
// checks read the sources, as `HostNameMainThreadTests` does.
//
// macOS-gated: the files are the Mac target's.

#if os(macOS)
import Foundation
import XCTest
@testable import CLIPulseCore

final class SignInEmailFieldAutoFillTests: XCTestCase {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CLIPulseCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // CLIPulseCore
        .deletingLastPathComponent()   // CLI Pulse Bar
        .deletingLastPathComponent()   // repository root

    /// The file without its `//` comments, so a commented-out field counts for nothing.
    private func source(_ name: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent("CLI Pulse Bar/CLI Pulse Bar/\(name)")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let comment = line.range(of: "//") else { return String(line) }
            return String(line[..<comment.lowerBound])
        }.joined(separator: "\n")
    }

    /// The argument list of each call that starts with `prefix`, up to its
    /// matching parenthesis.
    private func calls(of prefix: String, in text: String) -> [String] {
        var out: [String] = []
        var from = text.startIndex
        while let found = text.range(of: prefix, range: from..<text.endIndex) {
            // Not part of a longer name (`NoAutoFillTextField(` for `TextField(`).
            if found.lowerBound > text.startIndex,
               let before = text[text.index(before: found.lowerBound)].unicodeScalars.first,
               CharacterSet.alphanumerics.contains(before) {
                from = found.upperBound
                continue
            }
            var depth = 1
            var index = found.upperBound
            while index < text.endIndex, depth > 0 {
                if text[index] == "(" { depth += 1 }
                if text[index] == ")" { depth -= 1 }
                index = text.index(after: index)
            }
            out.append(String(text[found.upperBound..<index]))
            from = index
        }
        return out
    }

    private func count(_ text: String, in source: String) -> Int {
        source.components(separatedBy: text).count - 1
    }

    func testBothSignInEmailFieldsAreNoAutoFillTextFields() throws {
        let form = try source("MacSignInForm.swift")
        let emailFields = calls(of: "NoAutoFillTextField(", in: form)
        XCTAssertEqual(emailFields.count, 2, "the password form and the email-code form each have an email field")
        for field in emailFields {
            XCTAssertTrue(field.contains("text: $draft.email"), field)
        }
        // No SwiftUI field takes an email: the only one is the one-time code.
        let swiftUIFields = calls(of: "TextField(", in: form)
        XCTAssertEqual(swiftUIFields.count, 1, "\(swiftUIFields)")
        XCTAssertTrue(swiftUIFields.first?.contains("$draft.code") == true, "\(swiftUIFields)")
        // And the screens around the form have no field of their own.
        for screen in ["SettingsTab.swift", "OnboardingWizardView.swift"] {
            let text = try source(screen)
            XCTAssertTrue(text.contains("MacSignInForm("), "control: \(screen) draws the form")
            for field in ["TextField(", "SecureField("] {
                XCTAssertFalse(text.contains(field), "\(screen): \(field)")
            }
        }
    }

    func testTheFieldsKeepTheirLabelSizeAndLayout() throws {
        let form = try source("MacSignInForm.swift")
        for field in calls(of: "NoAutoFillTextField(", in: form) {
            XCTAssertTrue(field.contains("placeholder: L10n.settings.email"), field)
            XCTAssertTrue(field.contains("voiceOverLabel: L10n.settings.email"),
                          "VoiceOver read the title of the SwiftUI field; the AppKit one needs it set")
            XCTAssertTrue(field.contains("fontSize: size.fontSize"), field)
            XCTAssertTrue(field.contains("singleLine: true"), "a SwiftUI field scrolls, it does not wrap")
        }
        XCTAssertTrue(form.contains("var fontSize: CGFloat { self == .settings ? 11 : 13 }"),
                      "11 pt in Settings, 13 pt in the wizards, as the SwiftUI fields were")
        XCTAssertEqual(count(".frame(maxWidth: .infinity, minHeight: 22)", in: form), 2, "a SwiftUI field fills the width")
    }

    /// Return submits each mode of the form: the mode's own action, once.
    func testReturnSubmitsEachMode() throws {
        let form = try source("MacSignInForm.swift")
        let emailFields = calls(of: "NoAutoFillTextField(", in: form)
        func submitting(_ action: String) -> Int {
            emailFields.filter {
                $0.range(of: #"onSubmit: "# + action + #"\b"#, options: .regularExpression) != nil
            }.count
        }
        XCTAssertEqual(submitting("sendCode"), 1, "the email-code form sends the code on Return")
        XCTAssertEqual(submitting("signInWithPassword"), 1, "the password form signs in on Return")
        XCTAssertEqual(count(".onSubmit(signInWithPassword)", in: form), 1, "from the password field too")
        XCTAssertEqual(count(".onSubmit(verifyCode)", in: form), 1, "the code field checks the code on Return")
    }

    /// The component's Return hook: Return (`insertNewline:`) runs
    /// `onSubmit` and is consumed; without one, the field behaves as before.
    func testTheComponentRunsOnSubmitOnReturn() throws {
        let file = try source("NoAutoFillFields.swift")
        let start = try XCTUnwrap(file.range(of: "struct NoAutoFillTextField"))
        let component = String(file[start.lowerBound...])
        XCTAssertTrue(component.contains("var onSubmit: (() -> Void)? = nil"))
        // The coordinator is the field's delegate, and holds the current
        // view (so the current closure) after every update.
        XCTAssertTrue(component.contains("field.delegate = context.coordinator"))
        let update = try XCTUnwrap(component.range(of: "func updateNSView"))
        let makeCoordinator = try XCTUnwrap(component.range(of: "func makeCoordinator", range: update.upperBound..<component.endIndex))
        XCTAssertTrue(component[update.upperBound..<makeCoordinator.lowerBound].contains("context.coordinator.parent = self"))
        // The exact delegate method: a near miss only warns, and never runs.
        let hook = try XCTUnwrap(component.range(
            of: "func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {"))
        let body = String(component[hook.upperBound...].prefix(400))
        XCTAssertTrue(body.contains("#selector(NSResponder.insertNewline(_:))"), body)
        XCTAssertTrue(body.contains("let onSubmit = parent.onSubmit"), body)
        XCTAssertTrue(body.contains("return false"), "no onSubmit: Return is left to the field")
        XCTAssertTrue(body.contains("onSubmit()"), body)
        XCTAssertTrue(body.contains("return true"), body)
    }

    func testTheComponentSuppressesAutoFillAndFollowsALanguageChange() throws {
        let file = try source("NoAutoFillFields.swift")
        let start = try XCTUnwrap(file.range(of: "struct NoAutoFillTextField"))
        let component = String(file[start.lowerBound...])
        XCTAssertTrue(component.contains("field.contentType = nil"))
        XCTAssertTrue(component.contains("field.isAutomaticTextCompletionEnabled = false"))
        // The Settings tab redraws in place on a language change, keeping what
        // was typed: the placeholder and the label are set again on update.
        let update = try XCTUnwrap(component.range(of: "func updateNSView"))
        let end = try XCTUnwrap(component.range(of: "func makeCoordinator", range: update.upperBound..<component.endIndex))
        XCTAssertTrue(component[update.upperBound..<end.lowerBound].contains("apply(to: nsView)"),
                      "updateNSView no longer refreshes the placeholder and the label")
        XCTAssertTrue(component.contains("field.placeholderString = placeholder"))
        XCTAssertTrue(component.contains("field.setAccessibilityLabel(voiceOverLabel)"))
    }

    /// The label and the placeholder come from `L10n.settings.email`; in every
    /// non-English language it is its own word, not the English fallback.
    func testTheFieldTextIsLocalised() {
        let saved = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(saved) }
        LocaleOverrideStore.shared.set("en")
        let english = L10n.settings.email
        XCTAssertEqual(english, "Email")
        for language in ["zh-Hans", "zh-Hant", "ja", "ko", "es"] {
            LocaleOverrideStore.shared.set(language)
            XCTAssertFalse(L10n.settings.email.isEmpty, language)
            XCTAssertNotEqual(L10n.settings.email, english, "\(language) fell back to English")
        }
    }
}
#endif
