#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): the words of "Finish setup", in every language. A text that
/// names a button must name the one on screen, so it is checked against that
/// button's own label.
final class MacSetupCopyTests: XCTestCase {
    private var savedOverride: String?

    override func setUp() {
        super.setUp()
        savedOverride = LocaleOverrideStore.shared.override
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedOverride)
        super.tearDown()
    }

    private static let messages: [MacSetupController.Message] = [
        .folderDone, .folderDoneEmpty, .folderCancelled, .folderWrong, .folderFailed, .folderWrongDirectory("~/.codex/"),
        .folderNotSaved(["~/.codex", "~/.claude"]), .toolFoldersNotSelected, .claudeAllowed, .claudeDeclined,
        .claudeUnanswered, .claudeExpired, .claudeNotFound, .toolsStillSignedOut,
    ]

    private var texts: [String] {
        let setup = L10n.finishSetup.self
        return Self.messages.map(\.text) + [
            setup.title, setup.folderTitle, setup.folderBody, setup.folderChooseHome, setup.folderChooseTools,
            setup.folderReading, setup.claudeTitle, setup.claudeWaiting, setup.toolsTitle("Codex"), setup.toolsSignedOut,
            setup.toolsNoAccess, setup.checkAgain, setup.checking, setup.notChecked,
            L10n.folderAccess.panelMessageHome("Grant"),
        ]
    }

    func testEveryTextIsThereInEveryLanguage() {
        LocaleOverrideStore.shared.set("en")
        let english = texts
        XCTAssertEqual(Set(english).count, english.count, "two states say the same")
        for language in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(language)
            for (text, original) in zip(texts, english) {
                XCTAssertFalse(text.contains("finish_setup.") || text.contains("folder_access."), "\(language): \(text)")
                XCTAssertFalse(text.contains("%"), "\(language): \(text)")
                if language != "en" { XCTAssertNotEqual(text, original, "\(language) shows English") }
            }
        }
    }

    func testATextNamesTheButtonOnScreen() {
        for language in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(language)
            let grant = L10n.folderAccess.panelPrompt
            XCTAssertTrue(L10n.folderAccess.panelMessageHome(grant).contains(grant), language)
            XCTAssertTrue(MacSetupController.Message.toolFoldersNotSelected.text.contains(grant), language)
            XCTAssertTrue(L10n.finishSetup.toolsSignedOut.contains(L10n.finishSetup.checkAgain), language)
            for text in [L10n.finishSetup.claudeUnanswered, L10n.finishSetup.claudeExpired, L10n.finishSetup.notChecked] {
                XCTAssertTrue(text.contains(L10n.common.refresh), "\(language): \(text)")
            }
            XCTAssertTrue(L10n.finishSetup.folderPanelTools(grant).contains(".claude"), language)
            XCTAssertTrue(L10n.finishSetup.folderPanelTools(grant).contains(".codex"), language)
        }
    }

    func testTwoToolsAreJoinedInTheSentencesLanguage() {
        LocaleOverrideStore.shared.set("en")
        XCTAssertEqual(L10n.finishSetup.toolsTitle(L10n.joinedList(["Codex", "Gemini"])), "Codex and Gemini: not connected yet")
        LocaleOverrideStore.shared.set("es")
        XCTAssertEqual(L10n.finishSetup.toolsTitle(L10n.joinedList(["Codex", "Gemini"])), "Codex y Gemini: sin conectar todavía")
        LocaleOverrideStore.shared.set("ja")
        XCTAssertFalse(L10n.joinedList(["Codex", "Gemini"]).contains(", "))
        XCTAssertEqual(L10n.joinedList(["Codex"]), "Codex")
    }

    // MARK: - Where the card puts them

    /// A row shows the step its own button started, and the answer to it.
    @MainActor
    func testEveryMessageHasItsRow() {
        let rows: [MacSetupChecklist.Row] = [
            .folderAccess, .claudeLogin(declined: false), .tools([.codex], .signedOut), .tools([.codex], .noAccess),
        ]
        for message in Self.messages {
            XCTAssertFalse(rows.filter { MacSetupCard.belongs(message, to: $0) }.isEmpty, "\(message) has no row")
        }
        XCTAssertTrue(MacSetupCard.belongs(.folderCancelled, to: rows[3]), "that row's button opens the same panel")
        XCTAssertFalse(MacSetupCard.belongs(.folderCancelled, to: rows[1]))
        XCTAssertFalse(MacSetupCard.belongs(.toolsStillSignedOut, to: rows[3]))

        XCTAssertFalse(rows.contains { MacSetupCard.shows(.choosingFolder, in: $0) }, "a click must find the panel again")
        XCTAssertEqual(rows.filter { MacSetupCard.shows(.readingLogs, in: $0) }, [rows[0], rows[3]])
        XCTAssertEqual(rows.filter { MacSetupCard.shows(.waitingForKeychain, in: $0) }, [rows[1]])
        XCTAssertEqual(rows.filter { MacSetupCard.shows(.checkingAgain, in: $0) }, [rows[2]])
    }
}
#endif
