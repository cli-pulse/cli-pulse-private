import XCTest
@testable import CLIPulseCore

/// v1.55: the source-level half of "Settings › Privacy's Claude keychain
/// switches hold in every process that reads the item".
///
/// The behaviour is tested in `HelperPrivacyInputsTests`, including that
/// `ClaudeCredentials.readKeychainCredentialsIfAllowed` never calls its reader
/// under a switch. What those tests cannot see is a read that goes around that
/// guard, or wiring in the targets that have no unit tests (the app and the
/// LoginItem helper). The gap this closes is exactly that shape: the
/// collectors asked `PrivacySettings.shared`, and in the helper that object was
/// never told where the user's answer is.
final class ClaudeKeychainGateReferenceTests: XCTestCase {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CLIPulseCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // CLIPulseCore
        .deletingLastPathComponent()   // CLI Pulse Bar
        .deletingLastPathComponent()   // repo root

    private static let coreSources = repoRoot
        .appendingPathComponent("CLI Pulse Bar/CLIPulseCore/Sources/CLIPulseCore")
    private static let helperSources = repoRoot
        .appendingPathComponent("CLI Pulse Bar/CLIPulseHelper")
    /// Every target the Xcode project builds: the app, the LoginItem helper,
    /// iOS, Watch, Widgets, and CLIPulseCore (tests left out).
    private static let appProjectSources = repoRoot
        .appendingPathComponent("CLI Pulse Bar")
    /// The bundled Swift helper (Developer ID only).
    private static let helperSwiftSources = repoRoot
        .appendingPathComponent("HelperSwift/Sources")

    /// A `.swift` file, read for the checks below.
    private struct SourceFile {
        /// The file's name, e.g. `PrivacySettings.swift`.
        let name: String
        let url: URL
        /// Its lines, `//` comments removed so prose can name the calls freely.
        let lines: [String]

        func location(_ index: Int) -> String { "\(url.path):\(index + 1)" }
    }

    /// Every `.swift` file under `dir`, leaving out tests and build output.
    private func swiftFiles(under dir: URL) throws -> [SourceFile] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else {
            XCTFail("cannot list \(dir.path)")
            return []
        }
        var out: [SourceFile] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let components = Set(url.pathComponents)
            if !components.isDisjoint(with: ["Tests", ".build", "DerivedData"]) { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n").map { line -> String in
                guard let comment = line.range(of: "//") else { return line }
                return String(line[..<comment.lowerBound])
            }
            out.append(SourceFile(name: url.lastPathComponent, url: url, lines: lines))
        }
        XCTAssertFalse(out.isEmpty, "no sources under \(dir.path)")
        return out
    }

    /// All production Swift in the repo that could read the item.
    private func productionFiles() throws -> [SourceFile] {
        try swiftFiles(under: Self.appProjectSources) + swiftFiles(under: Self.helperSwiftSources)
    }

    func testOnlyTheGuardAndTheConnectButtonCallTheRawRead() throws {
        // `readKeychainCredentials(` opens the item with no question asked.
        // Everything that reads it on its own must go through
        // `readKeychainCredentialsIfAllowed`, which asks the switches; only the
        // "Connect Claude Code" buttons, a read the user just asked for, call
        // it directly.
        var rawCallers: [String: Int] = [:]
        var rawLocations: [String] = []
        var guardedCalls = 0
        for file in try productionFiles() {
            for (index, line) in file.lines.enumerated() {
                if line.contains("readKeychainCredentialsIfAllowed("),
                   !line.contains("func readKeychainCredentialsIfAllowed(") {
                    guardedCalls += 1
                }
                guard line.contains("readKeychainCredentials("),
                      !line.contains("func readKeychainCredentials(")
                else { continue }
                rawCallers[file.name, default: 0] += 1
                rawLocations.append(file.location(index))
                if file.name == "ProviderConfigEditor.swift" {
                    let window = file.lines[index...min(file.lines.count - 1, index + 3)].joined(separator: "\n")
                    XCTAssertTrue(
                        window.contains("bypassCooldown: true"),
                        "\(file.location(index)): the Connect button's read is the user-initiated one"
                    )
                }
            }
        }
        // 2026-11-24: the second in ClaudeSourceStrategy.swift is the quiet
        // read behind the same guard (`readKeychainCredentialsQuietlyIfAllowed`,
        // pinned by the next test but one). 1.65: the third is the setup
        // card's button (`connectKeepingLogin`, pinned by the next test).
        XCTAssertEqual(
            rawCallers,
            ["ClaudeSourceStrategy.swift": 3, "ProviderConfigEditor.swift": 1],
            "only the guard's own readers and the Connect buttons may open Claude Code's keychain "
                + "item without asking Settings › Privacy's switches. A new caller needs a person's click: \(rawLocations)"
        )
        // The token resolver and the two rate-limit tier lookups. A lower count
        // means this scan stopped seeing them, not that they are gone.
        XCTAssertGreaterThanOrEqual(guardedCalls, 3)
    }

    /// 1.65 (A3): `connectKeepingLogin` may show macOS's dialog, so it starts
    /// from a click on the setup card and from nothing else: not from a view
    /// that appears, nor from showing the window. And it waits for the answer,
    /// so never on the main thread or one of the few that run every task.
    func testTheSetupCardsReadStartsFromAClickOnly() throws {
        func sites(_ call: String) throws -> [(file: SourceFile, index: Int)] {
            try productionFiles().flatMap { file in
                file.lines.indices
                    .filter { file.lines[$0].contains(call) && !file.lines[$0].contains("func \(call)") }
                    .map { (file: file, index: $0) }
            }
        }
        let reads = try sites("connectKeepingLogin(")
        XCTAssertEqual(reads.map { $0.file.name }, ["MacSetupController.swift"])
        if let read = reads.first {
            XCTAssertTrue(read.file.lines[max(0, read.index - 1)].contains("DispatchQueue.global("),
                          "\(read.file.location(read.index)): waits for the person on the wrong thread")
        }
        // The controller's step, which asks the scan answer and the switches:
        // for the card, and for the button on the Claude card (Providers).
        let steps = try sites("connectClaude(")
        XCTAssertEqual(steps.map { $0.file.name }.sorted(), ["MacSetupCard.swift", "ProvidersTab.swift"])
        for step in steps {
            let line = step.file.lines[step.index]
            if step.file.name == "MacSetupCard.swift" {
                XCTAssertTrue(line.contains("case .connectClaude:"), step.file.location(step.index))
                continue
            }
            // Offered under the setup card's own rule, not for the outcome
            // alone: that stays "approval needed" after "Not now" and after a
            // Privacy switch is turned on, until the next pass.
            XCTAssertTrue(
                step.file.lines[max(0, step.index - 1)].contains(
                    "onConnectClaude: MacSetupChecklist.claudeLoginDeclined(inputs) == nil ? nil : {"),
                step.file.location(step.index))
            let buttons = step.file.lines.filter { $0.contains("onConnectClaude()") }
            XCTAssertEqual(buttons.count, 1)
            XCTAssertTrue(buttons.allSatisfy { $0.contains("Button(") }, "\(buttons)")
        }
        // What runs the step: the card's own callback…
        let performs = try sites("controller.perform(")
        XCTAssertEqual(Set(performs.map { $0.file.name }), ["MacSetupCard.swift", "MacSetupWindow.swift"])
        XCTAssertTrue(performs.allSatisfy { $0.file.lines[$0.index].contains("onAction: {") })
        // …which only its buttons call.
        let card = try XCTUnwrap(try swiftFiles(under: Self.coreSources).first { $0.name == "MacSetupCard.swift" })
        let callbacks = card.lines.filter { $0.contains("onAction(") }
        // 1.65: the fifth is Retry, under a folder macOS did not save.
        XCTAssertEqual(callbacks.count, 5)
        XCTAssertTrue(callbacks.allSatisfy { $0.contains("Button(") }, "\(callbacks)")
    }

    func testTheGuardAsksTheProcessAwareSwitchBeforeItReads() throws {
        let strategy = try XCTUnwrap(
            try swiftFiles(under: Self.coreSources).first { $0.name == "ClaudeSourceStrategy.swift" }
        )
        let text = strategy.lines.joined(separator: "\n")
        let start = try XCTUnwrap(text.range(of: "func readKeychainCredentialsIfAllowed("))
        let body = text[start.lowerBound...].prefix(600)
        let ask = try XCTUnwrap(body.range(of: "guard !privacy.skipsClaudeKeychainOnItsOwn else { return nil }"))
        let read = try XCTUnwrap(body.range(of: "return reader()"))
        XCTAssertLessThan(ask.lowerBound, read.lowerBound)
        // Its default reader is the raw read, the one caller counted above.
        XCTAssertTrue(body.contains("reader: () -> Creds? = { ClaudeCredentials.readKeychainCredentials() }"))
    }

    /// 2026-11-24: `ClaudeSignInRenewal` checks Claude Code's renewal with a
    /// read that never shows a dialog, and watches the item's date. Both ask
    /// the same switch first.
    func testTheRenewalsReadsAskTheSwitchBeforeTheyRead() throws {
        let strategy = try XCTUnwrap(
            try swiftFiles(under: Self.coreSources).first { $0.name == "ClaudeSourceStrategy.swift" }
        )
        let text = strategy.lines.joined(separator: "\n")
        // 1.64 (SEN-1): the date read takes the reader once (`readItemDate`)
        // and holds the item first, so its window is longer.
        for (function, call) in [
            ("func readKeychainCredentialsQuietlyIfAllowed(", "return readKeychainCredentials(quietOnly: true)"),
            ("func keychainItemModifiedIfAllowed(", "return readItemDate()"),
        ] {
            let start = try XCTUnwrap(text.range(of: function), function)
            let body = text[start.lowerBound...].prefix(600)
            let ask = try XCTUnwrap(
                body.range(of: "guard !privacy.skipsClaudeKeychainOnItsOwn else { return nil }"), function)
            let read = try XCTUnwrap(body.range(of: call), function)
            XCTAssertLessThan(ask.lowerBound, read.lowerBound, function)
        }
    }

    func testNoCollectorAsksTheAppOnlySwitch() throws {
        // `skipClaudeKeychain` is this process's own stored switch. In the
        // LoginItem helper it is never written, so a collector asking it reads
        // "off" whatever the user chose.
        for file in try swiftFiles(under: Self.coreSources) where file.name != "PrivacySettings.swift" {
            for (index, line) in file.lines.enumerated()
            where line.range(of: #"PrivacySettings\.shared\.skipClaudeKeychain\b"#, options: .regularExpression) != nil {
                XCTFail("\(file.location(index)) asks the app-only switch; use skipsClaudeKeychainOnItsOwn")
            }
        }
    }

    func testOnlyOneFunctionOpensTheItem() throws {
        // Everything else goes through `readKeychainCredentials`, so the check
        // above covers every read. The bundled Swift helper spells the name too,
        // for a quota fetcher nothing in production runs (next test).
        var openers: [String] = []
        var locations: [String] = []
        for file in try productionFiles() {
            for (index, line) in file.lines.enumerated() where line.contains("\"Claude Code-credentials\"") {
                openers.append(file.name)
                locations.append(file.location(index))
            }
        }
        XCTAssertEqual(openers.sorted(), ["ClaudeQuotaFetcher.swift", "ClaudeSourceStrategy.swift"], "\(locations)")
    }

    func testTheItemsDateIsReadOnlyBehindTheSwitches() throws {
        // 2026-11-23: the item's modification date decides whether the app's
        // copy is still Claude Code's login. Reading it shows no dialog, but it
        // is still a look at the item: only `readKeychainCredentials`, which
        // the guard covers, may ask for it.
        // 1.64 (SEN-1): each read takes the reader once, at its start
        // (`let readItemDate = keychainItemModified`), and calls that; its
        // declaration (`keychainItemModified:`) is not a read.
        var callers: [String] = []
        for file in try productionFiles() {
            for (index, line) in file.lines.enumerated()
            where line.range(of: #"\bkeychainItemModified\b(?!\s*:)"#, options: .regularExpression) != nil {
                callers.append(file.location(index))
            }
        }
        // `readKeychainCredentials`, and since 2026-11-24
        // `keychainItemModifiedIfAllowed` (behind the guard, test above).
        XCTAssertEqual(callers.count, 2, "\(callers)")
        XCTAssertTrue(callers.allSatisfy { $0.contains("ClaudeSourceStrategy.swift") }, "\(callers)")
    }

    /// 1.64 (SEN-1): every keychain call goes through `KeychainInteraction`,
    /// which is what keeps macOS's dialog away from a quiet one and keeps the
    /// process's dialog switch still while any call runs. A call made
    /// elsewhere would do neither, and would run with the switch wherever
    /// someone else's call had put it.
    ///
    /// Call sites, not files: a new one fails here in a listed file too. The
    /// list is what is left, with the reason.
    func test_everyKeychainCall_goesThroughKeychainInteraction_orIsListed() throws {
        let listed: [String: [String: Int]] = [
            "KeychainInteraction.swift": [
                "SecItemCopyMatching": 1, "SecItemUpdate": 1, "SecItemAdd": 1, "SecItemDelete": 1,
                "SecKeychainSetUserInteractionAllowed": 1,
                // Whether the login keychain is locked: no item, and no dialog.
                "SecKeychainGetStatus": 1,
            ],
            // The data-protection keychain, which has no access-list dialog (checked below).
            "CredentialBridge.swift": [
                "SecItemCopyMatching": 1, "SecItemUpdate": 1, "SecItemAdd": 1, "SecItemDelete": 1,
            ],
            // The bundled helper does not link CLIPulseCore. Not safe: an access
            // group does not keep the legacy keychain's dialog away. Reading it
            // quietly needs a "needs approval" answer its callers do not have
            // yet (follow-up SEN-1b).
            "AppGroupConfigReader.swift": ["SecItemCopyMatching": 1],
        ]
        // Any mention in code: a call, or the function handed to something that calls it.
        let keychainFunction = try NSRegularExpression(pattern: #"\bSec(?:Item|Keychain)[A-Z]\w*"#)
        var found: [String: [String: Int]] = [:]
        var locations: [String] = []
        for file in try productionFiles() {
            for (index, line) in file.lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                for match in keychainFunction.matches(in: line, range: range) {
                    let name = String(line[try XCTUnwrap(Range(match.range, in: line))])
                    found[file.name, default: [:]][name, default: 0] += 1
                    if listed[file.name]?[name] == nil { locations.append("\(file.location(index)): \(name)") }
                }
            }
        }
        XCTAssertEqual(found, listed, "call the keychain through `KeychainInteraction`, in the mode it needs: \(locations)")

        let core = try swiftFiles(under: Self.coreSources)
        let bridge = try XCTUnwrap(core.first { $0.name == "CredentialBridge.swift" }).lines.joined(separator: "\n")
        XCTAssertTrue(bridge.contains("query[kSecUseDataProtectionKeychain as String] = true"),
                      "CredentialBridge left the data-protection keychain: it needs `KeychainInteraction` now")
        XCTAssertEqual(bridge.components(separatedBy: "keychainQuery()").count - 1, 4,
                       "a CredentialBridge call no longer starts from the data-protection query")

        // Who calls the boundary. A new caller brings a test that its reads are
        // quiet, or are ones a person asked for (`KeychainQuietReadTests`).
        // (`isDialogUp` is a question, not a call.)
        let callers = Set(try productionFiles()
            .filter { file in
                file.name != "KeychainInteraction.swift" && file.lines.contains {
                    $0.range(of: #"KeychainInteraction\.shared(?!\.isDialogUp)"#, options: .regularExpression) != nil
                }
            }
            .map(\.name))
        XCTAssertEqual(callers, [
            "KeychainHelper.swift", "UserSecret.swift", "ZedCollector.swift",
            "ClaudeSourceStrategy.swift", "ChromeCookieImporter.swift",
        ])
    }

    /// 1.64 (SEN-1): how the reads that may show macOS's dialog, and the quiet
    /// reads of the same items, are put together around `KeychainDialogGate`.
    /// What each does at the keychain is `KeychainQuietReadTests`.
    func test_readsOfAnItemWithADialog_goThroughTheGate() throws {
        let core = try swiftFiles(under: Self.coreSources)

        // Nothing decides from a look at the gate and reads later: that is the
        // gap a dialog can open in. Readers take a hold (`admit`, `quietly`)
        // or go through `read`; `isPending` is for tests.
        for file in core where file.name != "KeychainDialogGate.swift" {
            for (index, line) in file.lines.enumerated() where line.contains("isPending(") {
                XCTFail("\(file.location(index)): decides from a snapshot of the gate; take a hold instead")
            }
        }

        // Claude Code's item: one hold for the whole read, taken before the
        // item's date; the read that may ask goes through the gate on that
        // hold; the one read outside the gate is the quiet one.
        let strategy = try XCTUnwrap(core.first { $0.name == "ClaudeSourceStrategy.swift" })
        let text = strategy.lines.joined(separator: "\n")
        let start = try XCTUnwrap(text.range(of: "public static func readKeychainCredentials("))
        let end = try XCTUnwrap(text.range(of: "private static func takeItemAnswer(", range: start.upperBound..<text.endIndex))
        let read = text[start.upperBound..<end.lowerBound]
        let admitted = try XCTUnwrap(read.range(of: "let hold = gate.admit(item: claudeCodeItemService)"),
                                     "the read no longer holds the item")
        let dated = try XCTUnwrap(read.range(of: "readItemDate()"), "the item's date is no longer read")
        XCTAssertLessThan(admitted.lowerBound, dated.lowerBound, "the date is read before the item is held")
        let mayAsk = try XCTUnwrap(read.range(of: "if read == .mayAsk {"), "the dialog read is no longer told apart")
        let gated = try XCTUnwrap(read.range(of: "gate.read("), "the dialog read no longer goes through the gate")
        let converted = try XCTUnwrap(read.range(of: "converting: hold,"), "the dialog read does not start from this read's hold")
        let quietBranch = try XCTUnwrap(read.range(of: "} else {\n            answer = copyItem(query as CFDictionary, .quiet)"),
                                        "the read outside the gate is no longer the quiet branch")
        XCTAssertTrue(mayAsk.upperBound <= gated.lowerBound && gated.upperBound <= converted.lowerBound
                      && converted.upperBound <= quietBranch.lowerBound)
        // `{ copyItem(itemQuery, .open) }` inside `gate.read(`, and the quiet branch.
        XCTAssertEqual(read.components(separatedBy: "copyItem(").count - 1, 2,
                       "Claude Code's item is read outside the gate somewhere else")
        XCTAssertFalse(read.contains("copyKeychainItem("), "the read uses the reader it took at its start")
        let demotion = try XCTUnwrap(read.range(of: "if dialogHeldBack { read = .quiet }"),
                                     "a background read is no longer made quiet")
        XCTAssertLessThan(demotion.lowerBound, mayAsk.lowerBound)

        // The app's copy of it: the app and the LoginItem helper share the
        // service, and the copy is in the legacy keychain, so each read and
        // each update of it is quiet.
        for (callee, atLeast) in [("KeychainHelper.load(", 2), ("KeychainHelper.read(", 1), ("KeychainHelper.save(", 2)] {
            let found = Self.calls(to: callee, in: text)
            XCTAssertGreaterThanOrEqual(found.count, atLeast, "the scan no longer sees the copy's \(callee)")
            for call in found {
                XCTAssertTrue(call.contains("quiet: true"), "the copy is handled with the dialog allowed: \(call)")
            }
        }

        // Chrome Safe Storage: the live lookup goes through the gate, for the
        // quiet read and the dialog read (`ChromeSafeStorageOrderTests` pins the call itself).
        let chrome = try XCTUnwrap(core.first { $0.name == "ChromeCookieImporter.swift" })
        let chromeText = chrome.lines.joined(separator: "\n")
        let lookup = try XCTUnwrap(chromeText.range(of: "static func gatedPasswordLookup("))
        let lookupBody = chromeText[lookup.upperBound...].prefix(900)
        XCTAssertTrue(lookupBody.contains("gate.quietly("), "the Safe Storage quiet read no longer holds the item")
        XCTAssertTrue(lookupBody.contains("gate.read("), "the Safe Storage dialog read no longer goes through the gate")
    }

    /// 1.64 (SEN-1): while a keychain dialog of the app is up, its other
    /// keychain calls wait for the answer, so nothing that runs on its own makes
    /// one on the main thread (`KeychainInteraction`). The places that did, up
    /// to 1.63.4: the helper's secret at the end of every refresh and in views
    /// and menus on every redraw, the session's token in Settings › Advanced,
    /// the Gemini sign-in in the provider list.
    func test_noViewAndNoRefresh_readsTheKeychainOnTheMainThread() throws {
        // The helper's secret: the LoginItem helper's own process reads it, and
        // in the app only `loadIfMatchesQuietly` does.
        var loaders: Set<String> = []
        for file in try productionFiles() where file.name != "HelperConfig.swift" {
            let reads = file.lines.contains {
                $0.contains("HelperConfig.load(") || $0.contains("HelperConfig.loadIfMatches(")
            }
            if reads { loaders.insert(file.name) }
        }
        XCTAssertEqual(loaders, ["HelperDaemon.swift"], "use recordedDevice, pairedDeviceId or loadIfMatchesQuietly")

        // What the Mac app's views ask for while they are drawn.
        let views = try swiftFiles(under: Self.appProjectSources.appendingPathComponent("CLI Pulse Bar"))
        XCTAssertTrue(views.contains { $0.name == "AdvancedSection.swift" }, "the scan no longer sees the views")
        for file in views {
            for (index, line) in file.lines.enumerated() {
                for read in ["storedToken", "storedRefreshToken", "KeychainHelper.", ".isConnected("]
                where line.contains(read) {
                    XCTFail("\(file.location(index)) reads the keychain (\(read)) on the main thread")
                }
            }
        }
    }

    /// The text of each call to `callee` (which ends in `(`), up to its
    /// matching `)`, so a call spread over several lines is read whole.
    private static func calls(to callee: String, in text: String) -> [Substring] {
        var found: [Substring] = []
        var from = text.startIndex
        while let call = text.range(of: callee, range: from..<text.endIndex) {
            var depth = 1
            var index = call.upperBound
            while index < text.endIndex, depth > 0 {
                switch text[index] {
                case "(": depth += 1
                case ")": depth -= 1
                default: break
                }
                index = text.index(after: index)
            }
            found.append(text[call.lowerBound..<index])
            from = index
        }
        return found
    }

    func testTheBundledSwiftHelperNeverRunsItsKeychainQuotaFetcher() throws {
        // `ClaudeQuotaFetcher` reads the item through `KeychainReader`
        // (`security find-generic-password`) and asks no switch: the bundled
        // helper must not open the app group, so it cannot read the app's copy.
        // It is safe only while nothing in production constructs it, or the
        // `SystemCollector` that does. A caller added later fails here, and has
        // to bring the switches with it.
        let patterns: [(pattern: String, allowedIn: Set<String>)] = [
            (#"\bSystemCollector\("#, []),
            (#"\bClaudeQuotaFetcher\("#, ["SystemCollector.swift"]),
            (#"\bkeychainServiceName\b"#, ["ClaudeQuotaFetcher.swift"]),
        ]
        for file in try swiftFiles(under: Self.helperSwiftSources) {
            for (index, line) in file.lines.enumerated() {
                for (pattern, allowedIn) in patterns
                where !allowedIn.contains(file.name)
                    && line.range(of: pattern, options: .regularExpression) != nil {
                    XCTFail("\(file.location(index)) reaches Claude Code's keychain item through the bundled helper's quota fetcher, which asks no switch")
                }
            }
        }
    }

    func testTheLoginItemFollowsTheAppsCopyBeforeItsDaemonStarts() throws {
        let delegate = try String(
            contentsOf: Self.helperSources.appendingPathComponent("HelperAppDelegate.swift"),
            encoding: .utf8
        )
        let follow = try XCTUnwrap(
            delegate.range(of: "PrivacySettings.shared.followAppCopy(in: UserDefaults(suiteName: HelperIPC.suiteName))"),
            "the helper no longer takes the switches from the app group"
        )
        let start = try XCTUnwrap(delegate.range(of: "daemon.start()"))
        XCTAssertLessThan(follow.lowerBound, start.lowerBound, "the first cycle would run on the helper's own defaults")
    }

    func testTheLoginItemReportsWhenTheAppChangesASwitchOrAsks() throws {
        // Without this the report waited for the helper's next collecting
        // cycle (a sync interval), and the app's launch-time request, which
        // replaces a report an earlier helper left, went unanswered.
        let delegate = try String(
            contentsOf: Self.helperSources.appendingPathComponent("HelperAppDelegate.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(delegate.contains("daemon.reportClaudeKeychainAccess(announce: true)"), "no report at launch")
        XCTAssertTrue(delegate.contains("daemon?.reportClaudeKeychainAccess(announce: true)"), "no report on request")
        XCTAssertTrue(delegate.contains("HelperInputs.didChangeNotificationName"), "a switch change is not observed")
        XCTAssertTrue(delegate.contains("HelperPrivacyInputs.reportRequestNotificationName"), "the app's request is not observed")

        let daemon = try String(
            contentsOf: Self.helperSources.appendingPathComponent("HelperDaemon.swift"),
            encoding: .utf8
        )
        let collect = try XCTUnwrap(daemon.range(of: "private func collectProviderQuotas() async -> ProviderQuotaCollection {"))
        XCTAssertTrue(
            daemon[collect.upperBound...].prefix(200).contains("reportClaudeKeychainAccess()"),
            "a collecting cycle no longer reports"
        )
        XCTAssertTrue(daemon.contains("HelperInputs.postDidReport()"))

        let settings = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("CLI Pulse Bar/CLI Pulse Bar/PrivacySettingsSection.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(settings.contains(".publisher(for: HelperPrivacyInputs.didReportNotificationName)"),
                      "Settings does not re-read the report when the helper answers")
    }

    func testTheAppWritesTheCopyAtLaunch() throws {
        let app = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("CLI Pulse Bar/CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8
        )
        let mirror = try XCTUnwrap(
            app.range(of: "PrivacySettings.shared.mirrorForHelpers(in: runtimeEnvironment)"),
            "the app no longer copies the switches for the helpers at launch"
        )
        // After the Developer ID migration, which carries the `privacy.` keys
        // over: before it, both switches would be copied as off.
        let migration = try XCTUnwrap(app.range(of: "UnsandboxedDataMigration.runIfNeeded()"))
        XCTAssertLessThan(migration.lowerBound, mirror.lowerBound)
        // Before AppState, whose consent copy wakes the helper.
        let appState = try XCTUnwrap(app.range(of: "AppState(runtimeEnvironment: runtimeEnvironment)"))
        XCTAssertLessThan(mirror.lowerBound, appState.lowerBound)
    }

    func testTheLoginItemTellsHelloItsCycleMayRead() throws {
        // `hello` reads ~/.codex/auth.json only when told the answer allows it
        // (`LocalSessionControlClient.hello(localScanAllowed:)`). The helper
        // says what `HelperCycleRunner` asked just before the heartbeat step
        // (`HelperCycleRunnerTests.testEachUploadStepIsHandedTheQuestionThatAllowedIt`),
        // not a constant, and calls `hello` nowhere else.
        let daemon = try String(
            contentsOf: Self.helperSources.appendingPathComponent("HelperDaemon.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(daemon.contains(".hello(localScanAllowed: cycle.reads)"))
        XCTAssertFalse(daemon.contains("localScanAllowed: true"), "a literal yes that no question gave")
        XCTAssertFalse(daemon.contains("LocalSessionControlClient().hello()"))
        XCTAssertEqual(daemon.components(separatedBy: ".hello(").count - 1, 1, "hello is called outside the heartbeat step")
        // The heartbeat is reached only as an upload step, with its question.
        XCTAssertEqual(daemon.components(separatedBy: "self.sendHeartbeat(").count - 1, 1)
        XCTAssertTrue(daemon.contains("try await self.sendHeartbeat(collection, config: config, cycle: cycle)"))
    }
}
