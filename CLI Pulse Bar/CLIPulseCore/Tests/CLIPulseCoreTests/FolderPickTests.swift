#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): which of the chosen folders CLI Pulse keeps, and what it says.
/// Paths only: no panel, no bookmark, and the folders need not exist.
@MainActor
final class FolderPickTests: XCTestCase {
    private let home = "/Users/probe-1-65"

    private func roots(home: String) -> FolderPick.Roots {
        FolderPick.Roots(
            home: home,
            logs: [".codex/sessions", ".codex/archived_sessions", ".claude/projects", ".config/claude/projects"]
                .map { home + "/" + $0 },
            others: [".codex", ".claude", ".gemini"].map { home + "/" + $0 })
    }

    private func check(
        _ picked: [String], _ request: FolderRequest, keeps: [String], _ answer: FolderRequestAnswer, line: UInt = #line
    ) {
        let result = FolderPick.evaluate(picked, for: request, roots: roots(home: home))
        XCTAssertEqual(result.keep, keeps, "\(picked)", line: line)
        XCTAssertEqual(result.answer, answer, "\(picked)", line: line)
    }

    func testAskedForTheHomeFolder() {
        check([], .home, keeps: [], .cancelled)
        check([home], .home, keeps: [home], .granted)
        check([home + "/"], .home, keeps: [home + "/"], .granted)
        // A parent opens the home folder too.
        check(["/Users"], .home, keeps: ["/Users"], .granted)
        check(["/"], .home, keeps: ["/"], .granted)
        // One log folder is enough for a first number.
        check([home + "/.claude"], .home, keeps: [home + "/.claude"], .granted)
        check([home + "/.claude/projects"], .home, keeps: [home + "/.claude/projects"], .granted)

        check([home + "/Documents"], .home, keeps: [], .wrongFolder)
        // One project's, one day's: not the logs.
        check([home + "/.claude/projects/some-project"], .home, keeps: [], .wrongFolder)
        check([home + "/.codex/sessions/2026"], .home, keeps: [], .wrongFolder)
        // Another user's home, whose path begins with this one's.
        check([home + "-2"], .home, keeps: [], .wrongFolder)
        check(["/Users/probe-1-6"], .home, keeps: [], .wrongFolder)

        // Worth keeping, and not what was asked for.
        check([home + "/.gemini"], .home, keeps: [home + "/.gemini"], .grantedOther)
    }

    /// The person asked for less than the home folder.
    func testAskedForTheToolFoldersOnly() {
        let claude = home + "/.claude", codex = home + "/.codex"
        check([claude, codex], .toolFolders, keeps: [claude, codex], .granted)
        check([codex], .toolFolders, keeps: [codex], .granted)
        check([claude, home + "/Documents"], .toolFolders, keeps: [claude], .granted)

        check([home], .toolFolders, keeps: [], .wrongFolder)
        check(["/Users"], .toolFolders, keeps: [], .wrongFolder)
        check([home, claude], .toolFolders, keeps: [claude], .granted)
    }

    func testAskedForOneFolder() throws {
        let codex = try XCTUnwrap(BookmarkManager.knownDirectories.first { $0.id == "codex" })
        let realHome = realUserHome()
        func evaluate(_ picked: String) -> FolderRequestAnswer {
            FolderPick.evaluate([picked], for: .directory(codex), roots: roots(home: realHome)).answer
        }
        XCTAssertEqual(evaluate(realHome + "/.codex"), .granted)
        XCTAssertEqual(evaluate(realHome), .granted, "the folder is in it")
        XCTAssertEqual(evaluate(realHome + "/.codex/sessions"), .grantedOther, "the sign-in is not in there")
        XCTAssertEqual(evaluate(realHome + "/.claude"), .grantedOther)
        XCTAssertEqual(evaluate(realHome + "/Documents"), .wrongFolder)
    }

    /// The panel may name a folder by its real path while the app builds its
    /// paths through the link.
    func testAHomeFolderBehindALink() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("real"), link = base.appendingPathComponent("link")
        for folder in roots(home: real.path).logs + roots(home: real.path).others {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let picked = FolderPick.evaluate([real.path], for: .home, roots: roots(home: link.path))
        XCTAssertEqual(picked.answer, .granted)
        XCTAssertEqual(
            FolderPick.evaluate([real.path], for: .toolFolders, roots: roots(home: link.path)).answer, .wrongFolder,
            "the home folder was taken for a tool folder")
    }

    /// What the app asks about is what the scanner and the collectors read.
    func testTheRootsAreTheScannersAndTheCollectors() {
        let roots = FolderPick.Roots.thisMac
        XCTAssertEqual(roots.home, realUserHome())
        XCTAssertEqual(roots.logs.count, CostUsageScanner.sandboxScanRoots.count)
        XCTAssertTrue(roots.logs.allSatisfy { $0.hasPrefix(roots.home + "/.") && !$0.contains("~") }, "\(roots.logs)")
        XCTAssertTrue(Set(roots.others).isSuperset(of: BookmarkManager.knownDirectories.map(\.expandedPath)))
        // A grant of the home folder covers every one of them.
        XCTAssertTrue((roots.logs + BookmarkManager.knownDirectories.map(\.expandedPath))
            .allSatisfy { FolderPick.covers(roots.home, $0) })
    }
}
#endif
