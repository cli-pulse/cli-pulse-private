#if os(macOS)
import XCTest

/// What a unit test cannot see running: which Apple code is compiled into a
/// Developer ID build, and which control starts an Apple sign-in on the Mac.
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

    func test_the_developer_id_build_compiles_no_apple_request() throws {
        let flow = barRoot.appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/MacSignInFlow.swift")
        let source = try String(contentsOf: flow, encoding: .utf8)
        XCTAssertTrue(source.contains("ASAuthorizationAppleIDProvider()"), "control: the App Store build has it")
        let lines = developerIDLines(source)
        XCTAssertTrue(lines.contains { $0.contains("ASWebAuthenticationSession(url:") }, "control: it has the browser")
        XCTAssertEqual(lines.filter { $0.contains("ASAuthorization") }, [])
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
}
#endif
