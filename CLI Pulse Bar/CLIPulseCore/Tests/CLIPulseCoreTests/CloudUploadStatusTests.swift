// 1.60: "Last cloud upload" on the Mac (Settings › General › Connection).
//
// Every `UploadOutcome.Reason` through the status: a success sets the time and
// clears a failure, a failure is kept until the next success, and an outcome
// that tried nothing or did not conclude changes nothing. What is kept is
// times, a reason token and an HTTP status, nothing else. The words are
// asserted in Simplified Chinese, where a broken lookup cannot pass.

import Foundation
import XCTest
@testable import CLIPulseCore

@MainActor
final class CloudUploadStatusTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var saved: String?

    override func setUp() {
        super.setUp()
        saved = LocaleOverrideStore.shared.override
        LocaleOverrideStore.shared.set("zh-Hans")
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(saved)
        super.tearDown()
    }

    func testEveryReasonChangesTheStatusAsItsKindSays() {
        // 1.65 (A4): a quota's time is its own upload's, and no outcome of the
        // daily usage moves it.
        let quota = Self.t0.addingTimeInterval(-600)
        let earlier = CloudUploadStatus(
            lastSuccess: Self.t0.addingTimeInterval(-3600),
            lastFailure: .init(at: Self.t0.addingTimeInterval(-60), reason: .networkFailed, status: nil),
            lastQuotaSuccess: quota)
        let now = Self.t0
        for reason in UploadOutcome.Reason.allCases {
            let outcome = UploadOutcomeTests.sample(for: reason)
            let next = earlier.recording(outcome, at: now)
            switch reason.kind {
            case .success:
                XCTAssertEqual(next, CloudUploadStatus(lastSuccess: now, lastQuotaSuccess: quota), "\(reason)")
            case .failure:
                XCTAssertEqual(next.lastSuccess, earlier.lastSuccess, "\(reason): the last success stands")
                XCTAssertEqual(next.lastFailure, .init(at: now, reason: reason, status: outcome.status), "\(reason)")
            case .finished:
                let shown: [UploadOutcome.Reason] = [.folderAccessMissing, .scanEmpty, .consentDeclined]
                XCTAssertEqual(
                    next,
                    CloudUploadStatus(
                        lastSuccess: earlier.lastSuccess, lastQuotaSuccess: quota,
                        lastIdle: shown.contains(reason) ? reason : nil),
                    "\(reason): the Mac no longer tries, so the failure line goes, and why it does not is said")
            case .inconclusive:
                XCTAssertEqual(next, earlier, "\(reason) did not conclude, so it says nothing")
            }
        }
    }

    // MARK: - 1.65 (A4): nothing to upload

    /// The quiet line, for every reason: what it says after a refresh that had
    /// nothing to send, and that any upload or failure takes it away.
    func testWhyNothingWasUploadedIsSaidUntilSomethingElseIs() {
        let words: [UploadOutcome.Reason: String] = [
            .folderAccessMissing: "没有可上传的内容：CLI\u{00A0}Pulse 还没有权限读取这台 Mac 上的 AI 工具日志。",
            .scanEmpty: "没有可上传的内容：这台 Mac 最近 30 天没有 Claude Code 或 Codex 用量。",
            .consentDeclined: "本地扫描已关闭",
        ]
        for reason in UploadOutcome.Reason.allCases {
            let after = CloudUploadStatus().recording(UploadOutcomeTests.sample(for: reason), at: Self.t0)
            XCTAssertEqual(after.idleText, words[reason], "\(reason)")
            XCTAssertEqual(after.asksForFolder, reason == .folderAccessMissing, "\(reason)")
        }
        let idle = CloudUploadStatus(lastIdle: .folderAccessMissing)
        for (outcome, what) in [
            (.uploaded(rows: 1, status: 200, afterTokenRefresh: false), "a success"),
            (.rejected(status: 500), "a failure"),
            (.nothingToUpload, "a refresh that found usage it need not send"),
        ] as [(UploadOutcome, String)] {
            let next = idle.recording(outcome, at: Self.t0)
            XCTAssertNil(next.idleText, what)
            XCTAssertFalse(next.asksForFolder, what)
        }
        XCTAssertEqual(idle.recording(.offline, at: Self.t0), idle, "it did not conclude, so it says nothing")
        // Both kept, as a status read from the defaults could be.
        let both = CloudUploadStatus(
            lastFailure: .init(at: Self.t0, reason: .rejected, status: 500), lastIdle: .folderAccessMissing)
        XCTAssertNil(both.idleText, "the failure is said instead")
        XCTAssertFalse(both.asksForFolder)
    }

    /// The scan turned on again in Settings: the line of the last refresh is
    /// false from then on, not from the next refresh that concludes.
    func testLocalScanIsOffIsNotSaidOnceItIsOn() {
        let off = CloudUploadStatus(lastQuotaSuccess: Self.t0, lastIdle: .consentDeclined)
        XCTAssertEqual(off.shown(mayScan: false), off)
        XCTAssertEqual(off.shown(mayScan: true), CloudUploadStatus(lastQuotaSuccess: Self.t0))
        for reason in [UploadOutcome.Reason.folderAccessMissing, .scanEmpty] {
            let idle = CloudUploadStatus(lastIdle: reason)
            XCTAssertEqual(idle.shown(mayScan: true), idle, "\(reason)")
        }
    }

    func testTheQuietLinesInEveryLanguage() {
        LocaleOverrideStore.shared.set("en")
        let english = [L10n.settings.uploadWaitingAccess, L10n.settings.uploadNothingFound, L10n.settings.unpairedSyncHint]
        XCTAssertEqual(Set(english).count, 3)
        for language in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(language)
            let texts = [L10n.settings.uploadWaitingAccess, L10n.settings.uploadNothingFound, L10n.settings.unpairedSyncHint]
            for (text, original) in zip(texts, english) {
                XCTAssertFalse(text.hasPrefix("settings."), "\(language): \(text)")
                if language != "en" { XCTAssertNotEqual(text, original, language) }
            }
        }
    }

    /// A quota that went up in the same refresh: "Nothing to upload" is false.
    /// A refresh skipped behind the one that sent it does not use that up.
    func testAQuotaUploadedInTheSameRefreshLeavesNoQuietLine() {
        let store = CloudUploadStatusStore(defaults: UploadOutcomeTests.freshDefaults())
        store.record(.scanEmpty, at: Self.t0, generation: store.generation)
        XCTAssertEqual(store.status.lastIdle, .scanEmpty, "control")

        store.recordQuotaUpload(at: Self.t0.addingTimeInterval(60), generation: store.generation)
        store.record(.refreshInFlight(seconds: 5), at: Self.t0.addingTimeInterval(61), generation: store.generation)
        store.record(.scanEmpty, at: Self.t0.addingTimeInterval(62), generation: store.generation)
        XCTAssertNil(store.status.idleText)
        XCTAssertEqual(store.status.lastQuotaSuccess, Self.t0.addingTimeInterval(60))

        store.record(.scanEmpty, at: Self.t0.addingTimeInterval(120), generation: store.generation)
        XCTAssertEqual(store.status.lastIdle, .scanEmpty, "the next refresh sent no quota")
    }

    // MARK: - 1.65 (A4): the account's badge

    /// The iPhone's rule (`OverviewSyncSetup.SyncStatus`): something arrived, a
    /// Mac is paired and nothing arrived, neither.
    func testTheBadgeSaysWhatHasHappened() {
        XCTAssertEqual(AccountSyncBadge.of(isThisMacSyncing: true, hasUploaded: true), .synced)
        XCTAssertEqual(AccountSyncBadge.of(isThisMacSyncing: true, hasUploaded: false), .connected, "nothing was sent yet")
        XCTAssertEqual(AccountSyncBadge.of(isThisMacSyncing: false, hasUploaded: true), .synced,
                       "a Mac that is not paired uploads at every refresh")
        XCTAssertEqual(AccountSyncBadge.of(isThisMacSyncing: false, hasUploaded: false), .notSynced)
        XCTAssertEqual([AccountSyncBadge.synced, .connected, .notSynced].map(\.text), ["已同步", "已连接", "未同步"])

        XCTAssertFalse(CloudUploadStatus().hasUploaded)
        XCTAssertTrue(CloudUploadStatus(lastSuccess: Self.t0).hasUploaded)
        XCTAssertTrue(CloudUploadStatus(lastQuotaSuccess: Self.t0).hasUploaded, "an account that only gets quotas")
    }

    /// "Synced" above "Last cloud upload: Not yet" would contradict itself. Once
    /// days have arrived, the row is theirs: fresh quotas must not hide that they
    /// stopped.
    func testAQuotaIsTheLastUploadOnlyWhileNoDaysHaveArrived() {
        let quota = Self.t0.addingTimeInterval(-300)
        XCTAssertEqual(CloudUploadStatus(lastQuotaSuccess: quota).lastUploadText(now: Self.t0), "5 分钟前")
        XCTAssertEqual(
            CloudUploadStatus(lastSuccess: Self.t0.addingTimeInterval(-7200), lastQuotaSuccess: quota)
                .lastUploadText(now: Self.t0),
            "2 小时前")
    }

    /// A refresh found stuck on every check keeps the time it was first found.
    func testAStuckRefreshKeepsWhenItWasFirstFound() {
        let stuck = UploadOutcome.refreshInFlight(seconds: UploadOutcome.stuckRefreshSeconds)
        let first = CloudUploadStatus().recording(stuck, at: Self.t0)
        let later = first.recording(.refreshInFlight(seconds: 5000), at: Self.t0.addingTimeInterval(3600))
        XCTAssertEqual(later.lastFailure?.at, Self.t0)
        XCTAssertEqual(later.recording(.rejected(status: 500), at: Self.t0.addingTimeInterval(7200)).lastFailure?.at,
                       Self.t0.addingTimeInterval(7200), "another failure is a new attempt")
    }

    /// An outcome recorded after a sign-out (or a switch of account) by a
    /// refresh that started before it is the previous account's.
    func testAnOutcomeFromBeforeAResetIsDropped() {
        let defaults = UploadOutcomeTests.freshDefaults()
        let tracker = UploadOutcomeTracker(
            reporter: RecordingUploadReporter(), defaults: defaults, now: { Self.t0 }, log: { _ in })
        let started = tracker.statusStore.generation
        tracker.statusStore.reset()   // signed out while the upload was in flight
        tracker.record(.uploaded(rows: 1, status: 200, afterTokenRefresh: false), route: .cloud,
                       statusGeneration: started)
        XCTAssertEqual(tracker.statusStore.status, CloudUploadStatus())
        tracker.record(.uploaded(rows: 1, status: 200, afterTokenRefresh: false), route: .cloud,
                       statusGeneration: tracker.statusStore.generation)
        XCTAssertEqual(tracker.statusStore.status.lastSuccess, Self.t0, "control: a current one counts")
    }

    /// A time ahead of now (the clock set back) reads "just now", never "in 5m".
    func testATimeAheadOfNowIsNotShownAsTheFuture() {
        let status = CloudUploadStatus(lastSuccess: Self.t0.addingTimeInterval(300))
        XCTAssertEqual(status.lastUploadText(now: Self.t0), L10n.time.justNow)
    }

    func testTheTrackerRecordsEveryOutcomeIntoTheStatus() {
        let defaults = UploadOutcomeTests.freshDefaults()
        var clock = Self.t0
        let tracker = UploadOutcomeTracker(
            reporter: RecordingUploadReporter(), defaults: defaults, now: { clock }, log: { _ in })
        XCTAssertEqual(tracker.statusStore.status, CloudUploadStatus())

        tracker.record(.uploaded(rows: 3, status: 201, afterTokenRefresh: false), route: .cloud)
        XCTAssertEqual(tracker.statusStore.status.lastSuccess, Self.t0)
        clock = Self.t0.addingTimeInterval(120)
        tracker.record(.rejected(status: 503), route: .cloud)
        XCTAssertEqual(tracker.statusStore.status.lastFailure?.status, 503)
        clock = Self.t0.addingTimeInterval(240)
        tracker.record(.offline, route: .cloud)
        XCTAssertEqual(tracker.statusStore.status.lastFailure?.at, Self.t0.addingTimeInterval(120),
                       "being offline is not a failed attempt")

        // Kept across a relaunch: a new store on the same defaults reads it.
        XCTAssertEqual(CloudUploadStatusStore(defaults: defaults).status, tracker.statusStore.status)
    }

    func testOnlyTimesAReasonTokenAndAStatusAreKept() {
        let defaults = UploadOutcomeTests.freshDefaults()
        let store = CloudUploadStatusStore(defaults: defaults)
        store.record(.uploaded(rows: 9, status: 200, afterTokenRefresh: true), at: Self.t0)
        store.record(.cloudReadFailed(status: 500), at: Self.t0.addingTimeInterval(60))
        let kept = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("cli_pulse_upload_last") }
        XCTAssertEqual(Set(kept.keys), [
            CloudUploadStatusStore.successKey, CloudUploadStatusStore.failureAtKey,
            CloudUploadStatusStore.failureReasonKey, CloudUploadStatusStore.failureStatusKey,
        ])
        XCTAssertEqual(kept[CloudUploadStatusStore.failureReasonKey] as? String, "cloud_read_failed")
        XCTAssertEqual(kept[CloudUploadStatusStore.failureStatusKey] as? Int, 500)
        XCTAssertNotNil(kept[CloudUploadStatusStore.successKey] as? Double)

        // The next success clears the failure from the defaults too.
        store.record(.uploaded(rows: 1, status: 200, afterTokenRefresh: false), at: Self.t0.addingTimeInterval(120))
        XCTAssertNil(defaults.object(forKey: CloudUploadStatusStore.failureAtKey))
        XCTAssertNil(defaults.object(forKey: CloudUploadStatusStore.failureStatusKey))

        // 1.65 (A4): a quota's time, and one of the three reasons.
        store.recordQuotaUpload(at: Self.t0.addingTimeInterval(180), generation: store.generation)
        store.record(.signedOut, at: Self.t0.addingTimeInterval(181))
        XCTAssertNil(defaults.object(forKey: CloudUploadStatusStore.idleReasonKey))
        store.record(.folderAccessMissing, at: Self.t0.addingTimeInterval(240))
        XCTAssertEqual(defaults.string(forKey: CloudUploadStatusStore.idleReasonKey), "folder_access_missing")
        XCTAssertNotNil(defaults.object(forKey: CloudUploadStatusStore.quotaSuccessKey) as? Double)
        XCTAssertEqual(CloudUploadStatusStore(defaults: defaults).status, store.status)
        for token in ["uploaded", "not_a_reason"] {
            defaults.set(token, forKey: CloudUploadStatusStore.idleReasonKey)
            XCTAssertNil(CloudUploadStatusStore(defaults: defaults).status.lastIdle, token)
        }

        store.reset()
        XCTAssertEqual(CloudUploadStatusStore(defaults: defaults).status, CloudUploadStatus())
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("cli_pulse_upload_last") })
    }

    // MARK: - The words

    func testTheRowSaysWhenAndWhetherTheLastAttemptFailed() {
        let now = Self.t0
        XCTAssertEqual(CloudUploadStatus().lastUploadText(now: now), "尚未上传")
        XCTAssertNil(CloudUploadStatus().failureText(now: now))

        let uploaded = CloudUploadStatus(lastSuccess: now.addingTimeInterval(-300))
        XCTAssertEqual(uploaded.lastUploadText(now: now), "5 分钟前")
        XCTAssertNil(uploaded.failureText(now: now))

        let rejected = uploaded.recording(.rejected(status: 503), at: now.addingTimeInterval(-120))
        XCTAssertEqual(rejected.lastUploadText(now: now), "5 分钟前")
        XCTAssertEqual(rejected.failureText(now: now), "最近一次尝试失败（HTTP 503，2 分钟前）")

        let unreachable = uploaded.recording(.serverUnreachable, at: now.addingTimeInterval(-7200))
        XCTAssertEqual(unreachable.failureText(now: now), "最近一次尝试失败（2 小时前）")
    }

    /// Each language's own words: a key missing from one catalogue would
    /// fall back to the English and pass a check for "not empty".
    func testTheWordsInEveryLanguage() {
        let expected: [String: [String]] = [
            "en": ["Last cloud upload", "Not yet", "Last attempt failed (X)", "Last attempt failed (HTTP 503, X)"],
            "zh-Hans": ["上次云端上传", "尚未上传", "最近一次尝试失败（X）", "最近一次尝试失败（HTTP 503，X）"],
            "zh-Hant": ["上次雲端上傳", "尚未上傳", "最近一次嘗試失敗（X）", "最近一次嘗試失敗（HTTP 503，X）"],
            "ja": ["前回のクラウドアップロード", "まだありません", "前回のアップロードに失敗しました（X）",
                   "前回のアップロードに失敗しました（HTTP 503、X）"],
            "ko": ["마지막 클라우드 업로드", "아직 없음", "마지막 시도에 실패했습니다 (X)",
                   "마지막 시도에 실패했습니다 (HTTP 503, X)"],
            "es": ["Última subida a la nube", "Todavía no", "El último intento falló (X)",
                   "El último intento falló (HTTP 503, X)"],
        ]
        for (language, words) in expected {
            LocaleOverrideStore.shared.set(language)
            XCTAssertEqual([L10n.settings.lastUpload, L10n.settings.lastUploadNever,
                            L10n.settings.lastUploadFailed("X"), L10n.settings.lastUploadFailedHTTP(503, "X")],
                           words, language)
        }
    }

    // MARK: - Where it is shown, and when it is forgotten

    private static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Under the connection's Status in Settings › General, signed in only.
    func testTheRowSitsUnderTheConnectionsStatus() throws {
        let general = try String(contentsOf: Self.appRoot.appendingPathComponent(
            "CLI Pulse Bar/GeneralSection.swift"), encoding: .utf8)
        let status = try XCTUnwrap(general.range(of: "Text(state.serverOnline ? L10n.settings.connected"))
        let row = try XCTUnwrap(general.range(of: "LastCloudUploadRow(store: CloudUploadStatusStore.shared)"))
        let cadence = try XCTUnwrap(general.range(of: "Text(L10n.settings.refreshCadence)"))
        XCTAssertTrue(status.upperBound < row.lowerBound && row.upperBound < cadence.lowerBound,
                      "the row is not between Status and the refresh cadence")
        XCTAssertTrue(general.contains("if state.isAuthenticated && !state.isDemoMode {\n                LastCloudUploadRow("),
                      "the row shows outside a signed-in account")
    }

    /// 1.65 (A4), source-level: the account card asks the badge's rule with both
    /// facts, and no longer words the badge from pairing alone; a signed-in Mac
    /// that is not paired is not told to sign in; the quiet line is under a
    /// failure, and its button asks for the home folder.
    func testSettingsReadsTheBadgeAndTheQuietLine() throws {
        func code(_ path: String) throws -> String {
            let text = try String(contentsOf: Self.appRoot.appendingPathComponent(path), encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            return lines.joined(separator: "\n").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let card = try code("CLI Pulse Bar/AccountCardView.swift")
        XCTAssertTrue(card.contains("AccountSyncBadge.of( isThisMacSyncing: authState.isThisMacSyncing, "
                                    + "hasUploaded: state.isDemoMode "
                                    + "|| (uploads.status.hasUploaded && authState.thisMacPairing != .deviceRemoved) )"), card)
        XCTAssertFalse(card.contains("isThisMacSyncing ?"), "the badge says \"Synced\" before anything was sent")
        XCTAssertTrue(card.contains("case .connected: StatusBadge(text: badge.text, color: .secondary)"))

        let pairing = try code("CLI Pulse Bar/PairingSection.swift")
        XCTAssertTrue(pairing.contains("if !authState.isAuthenticated || state.isDemoMode { "
                                       + "hint(L10n.onboarding.notSyncedHint) } else if state.mayScanThisMac { "
                                       + "hint(L10n.settings.unpairedSyncHint) }"))

        // "Detects AI tools running on this Mac" under "Local scan is off".
        XCTAssertTrue(pairing.contains("} else if state.isLocalMode, !state.showsLocalScanDeclined { "
                                       + "modeIndicator(icon: \"desktopcomputer\", text: L10n.onboarding.localModeDesc"))

        let general = try code("CLI Pulse Bar/GeneralSection.swift")
        XCTAssertTrue(general.contains("} else if let idle = status.idleText {"))
        XCTAssertTrue(general.contains("status: store.status.shown(mayScan: state.mayScanThisMac)"))
        XCTAssertTrue(general.contains("store.status.asksForFolder && state.setupInputs().mayReadThisMac "
                                       + "&& !CostUsageScanner.logProvidersWithoutFolderAccess().isEmpty"))
        XCTAssertTrue(general.contains("MacSetupController.shared.chooseFolder(.home, state.setupActions())"))
    }

    /// The status belongs to the account it was recorded for: a sign-out
    /// forgets it.
    func testASignOutForgetsIt() {
        let store = CloudUploadStatusStore.shared
        store.record(.uploaded(rows: 1, status: 200, afterTokenRefresh: false), at: Self.t0)
        XCTAssertNotNil(store.status.lastSuccess, "control: there was something to forget")
        let state = AppState(
            runtimeEnvironment: .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(),
            performLaunchSetup: false)
        state.applySignedOutState()
        XCTAssertEqual(store.status, CloudUploadStatus())
    }
}
