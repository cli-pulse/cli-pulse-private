// QA build only. Every line below is compiled out of Debug, Release, the Mac
// App Store and Developer ID builds: only the app target's `Debug QA`
// configuration defines CLIPULSE_QA_RENDER, and scripts/ci_check_qa_scheme.py
// fails CI if any other configuration does.
#if CLIPULSE_QA_RENDER
import AppKit
import CryptoKit
import PDFKit
import SwiftUI
import CLIPulseCore

// MARK: - Entry point

/// Where the QA build starts. Every other build starts at `CLIPulseBarApp`,
/// whose `@main` is compiled out here.
///
/// A launch without `-CLIPulseRenderSnapshots` goes straight to
/// `CLIPulseBarApp.main()`, which is what `@main` on the app would have
/// called. With it, the process draws the Mac views offscreen, writes PNGs and
/// a manifest, and exits without ever becoming a menu-bar app. The launch
/// contract is `QARenderSnapshot.resolve`; how to run it is
/// docs/qa/macos-offscreen-renders.md.
@main
enum CLIPulseQAEntryPoint {
    @MainActor
    static func main() {
        switch QARenderSnapshot.resolve(
            arguments: CommandLine.arguments,
            runtime: .current
        ) {
        case .notRequested:
            CLIPulseBarApp.main()
        case .refused(let reason):
            QASnapshotRenderer.log("refused: \(reason)")
            exit(64)
        case .render(let request):
            QASnapshotRenderer.run(request)
        }
    }
}

// MARK: - View hooks

/// Where a view starts when the renderer draws it, for pages a user reaches
/// by clicking inside a view (a Settings section, a setup page) rather than
/// through app state. Views read it through `qaRenderViewState`; that
/// property and the code reading it exist only in the QA build.
struct QARenderViewState: Equatable {
    /// `LegacyOnboardingWizardView` page, 0-based.
    var legacyOnboardingStep: Int?
    /// `SettingsTab.SettingsSection` raw value.
    var settingsSection: String?
    /// The signed-out sign-in form in its password mode.
    var usePasswordLogin = false
    /// The sign-in form in Settings with or without Apple's button; nil as
    /// this build has it.
    var offersApple: Bool?
    /// Setup v2: discover accounts on appear, as they would have been for a
    /// user who reached this page through the discovery page.
    var onboardingRunsDiscovery = false
    /// Setup v2: cloud sync chosen on the last page, which is where its
    /// sign-in form is.
    var onboardingChoosesSync = false
    /// Setup v2: show the finish page, in this mode.
    var onboardingFinish: QARenderFinishMode?
    /// Settings › General: the webhook event filter open.
    var webhookFilterExpanded = false
}

private struct QARenderViewStateKey: EnvironmentKey {
    static let defaultValue: QARenderViewState? = nil
}

extension EnvironmentValues {
    var qaRenderViewState: QARenderViewState? {
        get { self[QARenderViewStateKey.self] }
        set { self[QARenderViewStateKey.self] = newValue }
    }
}

// MARK: - Renderer

/// Draws every `QARenderSnapshot.catalog` surface into an offscreen window
/// that is never ordered in, one PNG per page, and writes `manifest.json`.
///
/// What keeps it off the screen of the person using the Mac:
/// * the activation policy is `.prohibited` (no Dock icon, no menu bar, never
///   frontmost), and `CLIPulseBarApp`, which owns the status item, is never
///   created;
/// * windows are created borderless and never ordered in, and no view is
///   drawn that presents a sheet, alert or popover by itself;
/// * views are told they are in the key window (`controlActiveState`), as
///   the open popover is, so SwiftUI-drawn controls such as prominent buttons
///   take their accent colour. AppKit-drawn switches and segmented controls
///   still draw their inactive tint: an app that may never be activated
///   cannot have active controls;
/// * the Alerts tab would ask macOS for notification permission, so
///   notifications are switched off for the run (`forcedSettings`).
///
/// What keeps it off everything else: the QA runtime already refuses the
/// helper, collectors, StoreKit, telemetry, widgets and production endpoints.
/// On top of that, provider status checks are switched off, every request
/// through `URLSession.shared` or the credentialed requests' session
/// (`CredentialedURLSession.shared`) is refused and listed in the manifest, and
/// the QA defaults domain is emptied for a reproducible run and restored as it
/// was before the process exits.
@MainActor
final class QASnapshotRenderer: NSObject, NSApplicationDelegate {
    private static var current: QASnapshotRenderer?

    nonisolated static func log(_ message: String) {
        FileHandle.standardError.write(Data("[qa-render] \(message)\n".utf8))
    }

    static func run(_ request: QARenderSnapshot.Request) -> Never {
        startWatchdog()
        URLProtocol.registerClass(QARenderRefusingURLProtocol.self)
        // `registerClass` reaches `URLSession.shared` only; the collectors'
        // session is handed the refuser before anything uses it.
        if !CredentialedURLSession.installInterceptor(QARenderRefusingURLProtocol.self) {
            log("warning: the credentialed requests' session was made before the renderer started; its requests are not refused")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(
            named: request.appearance == .dark ? .darkAqua : .aqua
        )
        let renderer = QASnapshotRenderer(request: request)
        current = renderer
        app.delegate = renderer
        app.run()
        exit(70)
    }

    /// A hung render must not outlive the shell that started it.
    private static func startWatchdog() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 900) {
            log("watchdog: still running after 15 minutes; exiting")
            exit(70)
        }
    }

    private let request: QARenderSnapshot.Request
    private let defaults = UserDefaults.standard
    private let domain: String
    private var savedDomain: [String: Any]?
    private var domainCleared = false
    /// Created on first use, which `renderAll` makes come after the QA
    /// defaults are emptied: `AppState.init` seeds them.
    private lazy var state = AppState(runtimeEnvironment: .current)
    private var manifest: QARenderManifest
    private var enteredDemo = false

    /// The setup wizard's marker for provider configs it seeded itself
    /// (`OnboardingWizardView.seededConfigsKey`, and
    /// `AgentSetupStateStore.wizardSeededConfigsKey` in CLIPulseCore).
    private static let wizardSeededConfigsKey =
        "cli_pulse_agent_setup_seeded_provider_configs_v2"
    private static let notificationsKey = "cli_pulse_notifications"
    private static let providerStatusKey = "cli_pulse_check_provider_status"

    private init(request: QARenderSnapshot.Request) {
        let domain = Bundle.main.bundleIdentifier ?? "app.clipulse.qa.local"
        self.request = request
        self.domain = domain
        self.manifest = Self.initialManifest(for: request, domain: domain)
    }

    /// What the run knows before it draws anything: the language as the
    /// argument domain, the catalogue and AppKit each see it, and the app.
    private static func initialManifest(
        for request: QARenderSnapshot.Request,
        domain: String
    ) -> QARenderManifest {
        let probe = QARenderSnapshot.localizationProbe()
        let info = Bundle.main.infoDictionary ?? [:]
        let dataSource = request.set == .store
            ? "DemoDataProvider, the same demo data as the iPhone app's Try Demo, entered "
                + "the way the QA build enters local mode, with the five sample accounts "
                + "switched on. The local usage history behind the Activity card and the "
                + "usage panel is QARenderSnapshot.storeLocalScanSample (Claude and Codex, "
                + "what the scanner records), written into the QA home before the app read it."
            : "Setup and signed-out screens: the QA build's five sample "
                + "accounts (QAExperienceSeed). Everything after: DemoDataProvider, the "
                + "same demo data as the iPhone app's Try Demo, entered the way the QA "
                + "build enters local mode (continueWithoutAccount), with all five "
                + "sample accounts switched on as finishing setup with them would."
        return QARenderManifest(
            set: request.set,
            language: request.language,
            appleLanguages: UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? [],
            localeOverride: LocaleOverrideStore.shared.override,
            resolvedLocalization: LocaleOverrideStore.resolvedLocalization,
            appKitLocalization: Bundle.main.preferredLocalizations.first,
            displayLocale: LocaleOverrideStore.shared.displayLocale.identifier,
            localizationActive: QARenderSnapshot.localizationIsActive(
                language: request.language, probes: probe
            ),
            localizationProbe: probe,
            appearance: request.appearance,
            scale: request.scale,
            windowBackingScale: nil,
            app: .init(
                bundleIdentifier: domain,
                version: info["CFBundleShortVersionString"] as? String ?? "",
                build: info["CFBundleVersion"] as? String ?? ""
            ),
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            dataSource: dataSource,
            forcedSettings: [
                notificationsKey: "false: the Alerts tab would otherwise ask macOS "
                    + "for notification permission, a prompt on the screen of whoever "
                    + "is using the Mac. Settings > General shows the switch off.",
                providerStatusKey: "false: provider status badges would otherwise "
                    + "fetch public status pages. They draw nothing unless a provider "
                    + "has an incident.",
                PopoverBackground.defaultsKey: "0: the popover's frosted backdrop blurs "
                    + "what is behind its window, which an offscreen render does not "
                    + "have. At 0 it draws nothing, so the popover renders as it did "
                    + "before the Window background setting.",
            ]
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let status: Int32
            switch self.request.set {
            case .review: status = await self.renderAll()
            case .store: status = await self.renderStore()
            }
            self.restoreDefaults()
            Self.log("done, exit \(status)")
            exit(status)
        }
    }

    // MARK: Run

    /// What every run does before it draws: an empty output directory, the
    /// language in effect, and empty QA defaults. An exit status when the run
    /// cannot go on, nil when it can.
    private func beginRun() -> Int32? {
        guard prepareOutputDirectory() else { return 73 }

        let language = request.language
        guard manifest.localeOverride == language,
              manifest.resolvedLocalization == language,
              manifest.localizationActive
        else {
            Self.log(
                "the \(language) catalogue is not in effect (override "
                    + "\(manifest.localeOverride ?? "none"), resolved "
                    + "\(manifest.resolvedLocalization ?? "none"), probe active "
                    + "\(manifest.localizationActive)); nothing rendered"
            )
            return 65
        }

        // A reproducible run starts from empty QA defaults. The domain is
        // this build's own (`app.clipulse.qa.local`), never production's, and
        // it is put back as it was before the process exits.
        savedDomain = defaults.persistentDomain(forName: domain)
        defaults.removePersistentDomain(forName: domain)
        domainCleared = true
        defaults.set(false, forKey: Self.notificationsKey)
        defaults.set(false, forKey: Self.providerStatusKey)
        defaults.set(0.0, forKey: PopoverBackground.defaultsKey)

        if manifest.appKitLocalization != language {
            manifest.warnings.append(
                "AppKit chose \(manifest.appKitLocalization ?? "none") for the app "
                    + "bundle, so text AppKit supplies may not be in \(language)"
            )
        }
        return nil
    }

    private func renderAll() async -> Int32 {
        if let status = beginRun() { return status }
        _ = state  // seeds the emptied defaults
        manifest.skipped = skippedSurfaces()
        checkSettingsSectionCoverage()

        let catalog = QARenderSnapshot.catalog
        for (index, surface) in catalog.enumerated() {
            Self.log("\(index + 1)/\(catalog.count) \(surface.id)")
            await render(surface, index: index)
        }
        await captureLanguageMenu(index: catalog.count)

        manifest.blockedRequests = QARenderRefusingURLProtocol.refused
        if !manifest.blockedRequests.isEmpty {
            manifest.warnings.append(
                "\(manifest.blockedRequests.count) network request(s) were refused; see blockedRequests"
            )
        }
        guard writeManifest() else { return 74 }
        let blank = manifest.renders.filter(\.suspectBlank).map(\.file)
        if !blank.isEmpty {
            Self.log("renders that look blank: \(blank.joined(separator: ", "))")
            return 3
        }
        if manifest.warnings.contains(where: { $0.hasPrefix("privacy:") }) { return 6 }
        return manifest.warnings.contains(where: { $0.hasPrefix("coverage:") }) ? 4 : 0
    }

    private func writeManifest() -> Bool {
        let name = request.set.manifestFileName
        do {
            try manifest.encoded().write(
                to: request.outputDirectory.appendingPathComponent(name),
                options: .atomic
            )
            return true
        } catch {
            Self.log("could not write \(name): \(error)")
            return false
        }
    }

    // MARK: The store set

    private static let menuBarHeightKey = "cli_pulse_menubar_height"

    /// The Mac App Store screenshots (`QARenderSnapshot.storeCatalog`): one
    /// PNG per shot, the page it names, at 3x, plus the usage panel beside
    /// the usage-history shot (the Usage Dashboard) and the projects shot
    /// (Codex's provider mode, framed), and `render.json`. Stricter than the review
    /// set: any warning, refused request, blank-looking render or local
    /// history the scanner could not have produced fails the run, because
    /// these files are what the App Store listing is composed from.
    private func renderStore() async -> Int32 {
        #if DEVID_BUILD
        // The store set shows what the Mac App Store build has. A build that
        // compiles the Developer ID-only UI in must not draw it at all.
        Self.log("refused: the store set is drawn only by a build without DEVID_BUILD")
        return 64
        #else
        if let status = beginRun() { return status }
        manifest.forcedSettings[Self.menuBarHeightKey] = "\(Int(QARenderSnapshot.storePopoverHeight)): "
            + "the popover's default height, pinned; users can drag it between 400 and 900."
        defaults.set(QARenderSnapshot.storePopoverHeight, forKey: Self.menuBarHeightKey)
        manifest.skipped = []

        // The sample local history goes in before anything reads the archive:
        // `DailyUsageArchiveManager` loads it once, on first use, and
        // `AppState` is not created yet.
        guard await seedLocalScanArchive() else { return 66 }
        _ = state  // seeds the emptied defaults

        var shots: [QARenderManifest.StoreShot] = []
        var panelSettled = false
        var panelLuminance = 1.0
        var panelsDrawn = 0
        for (index, shot) in QARenderSnapshot.storeCatalog.enumerated() {
            if let problem = QARenderSnapshot.storeSurfaceProblem(shot) {
                Self.log("refused: \(problem)")
                return 67
            }
            guard case .demo(let tab) = shot.surface else { return 67 }
            Self.log("\(index + 1)/\(QARenderSnapshot.storeCatalog.count) \(shot.id)")
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            UserDefaultsAnonymousTelemetryStore().hasSeenDisclosure = true
            state.selectedTab = tab
            guard var record = await captureStoreShot(shot) else { continue }
            if shot.companionPanel {
                guard let panel = await captureStorePanel(shot) else { continue }
                record.panelFile = panel.file
                record.panelMD5 = panel.md5
                record.panelProvider = panel.frame?.provider
                record.panelHeight = panel.frame?.height
                record.panelScrolledTo = panel.frame?.scrolledTo
                // Every panel of the set settled, and the brightest backdrop
                // is the one render.json holds to the limit.
                panelSettled = (panelsDrawn == 0 || panelSettled) && panel.settled
                panelLuminance = panelsDrawn == 0 ? panel.backdropLuminance
                    : max(panelLuminance, panel.backdropLuminance)
                panelsDrawn += 1
            }
            shots.append(record)
        }
        manifest.shots = shots

        let archive = await DailyUsageArchiveManager.shared.snapshot()
        for problem in QARenderSnapshot.storeLocalScanProblems(archive) {
            manifest.warnings.append("local usage history after drawing: \(problem)")
        }
        manifest.variant = .init(
            devidBuild: false,
            debugBuild: Self.isDebugBuild,
            sandboxed: MASSandboxGate.isSandboxed,
            channel: state.runtimeEnvironment.channel.rawValue,
            remoteControlAvailable: RemoteControlFeature.isAvailable(),
            popoverWidth: QARenderSnapshot.storePopoverWidth,
            popoverHeight: QARenderSnapshot.storePopoverHeight,
            panelWidth: QARenderSnapshot.storePanelWidth,
            panelSettleSeconds: QARenderSnapshot.storePanelSettleSeconds,
            panelSettled: panelSettled,
            localScanDays: archive.days.count,
            localScanProviders: Set(archive.days.values.flatMap { $0.perProvider.keys }).sorted(),
            localScanMessages: DailyUsageStats.totalMessages(archive),
            scrollerStyle: NSScroller.preferredScrollerStyle == .overlay ? "overlay" : "legacy",
            panelBackdropLuminance: (panelLuminance * 1000).rounded() / 1000
        )
        if manifest.variant?.scrollerStyle != "overlay" {
            manifest.warnings.append(
                "scroll bars are the legacy style (AppleShowScrollBars), so every scrolling "
                    + "tab reserves a gutter the offscreen drawing leaves empty; render with "
                    + "-AppleShowScrollBars WhenScrolling (render_macos_qa_views.sh does)"
            )
        }
        if panelLuminance > QARenderSnapshot.storePanelMaxBackdropLuminance {
            manifest.warnings.append(
                "the usage panel's backdrop drew at luminance \(panelLuminance), a flat gray "
                    + "rather than the dark HUD it is over a desktop"
            )
        }
        if manifest.variant?.remoteControlAvailable == true {
            manifest.warnings.append("remote control is available in this build; the Mac App Store build has none")
        }
        if !panelSettled {
            manifest.warnings.append("a usage panel was still changing when it was drawn")
        }
        if shots.count != QARenderSnapshot.storeCatalog.count {
            manifest.warnings.append(
                "drew \(shots.count) of \(QARenderSnapshot.storeCatalog.count) store shots"
            )
        }
        manifest.blockedRequests = QARenderRefusingURLProtocol.refused
        if !manifest.blockedRequests.isEmpty {
            manifest.warnings.append(
                "\(manifest.blockedRequests.count) network request(s) were refused; see blockedRequests"
            )
        }
        guard writeManifest() else { return 74 }
        let blank = manifest.renders.filter(\.suspectBlank).map(\.file)
        if !blank.isEmpty {
            Self.log("renders that look blank: \(blank.joined(separator: ", "))")
            return 3
        }
        if !manifest.warnings.isEmpty {
            Self.log("warnings: \(manifest.warnings.joined(separator: " | "))")
            return 5
        }
        return 0
        #endif
    }

    private static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Writes the store set's sample local history where the app reads it,
    /// and only inside the QA home: `CFFIXED_USER_HOME` moves Application
    /// Support there, and this proves it did before anything is written, so
    /// the real user's history is never touched. Then reads it back through
    /// the app's own archive manager.
    private func seedLocalScanArchive() async -> Bool {
        // Compared as realpath(3) gives them: /tmp is a symlink to
        // /private/tmp, and Foundation's own resolving strips /private again.
        let root = QARenderSnapshot.qaHomeRoot + "/"
        let file = DailyUsageArchiveIO.fileURL()
        let directory = file.deletingLastPathComponent()
        do {
            guard let home = Self.realPathOfDeepestExisting(URL(fileURLWithPath: NSHomeDirectory())),
                  (home + "/").hasPrefix(root),
                  let existing = Self.realPathOfDeepestExisting(directory),
                  (existing + "/").hasPrefix(root)
            else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let created = Self.realPathOfDeepestExisting(directory),
                  (created + "/").hasPrefix(root)
            else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } catch {
            Self.log(
                "refused: the local usage history would be written to \(file.path), "
                    + "outside \(QARenderSnapshot.qaHomeRoot)"
            )
            return false
        }
        var archive = QARenderSnapshot.storeLocalScanArchive()
        archive.lastUpdatedUnixMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        guard DailyUsageArchiveIO.save(archive) else {
            Self.log("could not write the sample local usage history to \(file.path)")
            return false
        }
        let loaded = await DailyUsageArchiveManager.shared.snapshot()
        let problems = QARenderSnapshot.storeLocalScanProblems(loaded)
        guard problems.isEmpty, loaded.days == archive.days else {
            Self.log(
                "the app did not load the sample local usage history: "
                    + (problems.isEmpty ? "it loaded other days" : problems.joined(separator: "; "))
            )
            return false
        }
        return true
    }

    /// realpath(3) of `url`, or of its nearest ancestor that exists.
    private static func realPathOfDeepestExisting(_ url: URL) -> String? {
        var current = url.standardizedFileURL
        while true {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                return String(cString: resolved)
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    /// One store shot's popover, the page it names. A `.lastAligned` page is
    /// drawn once at the pinned height to find the card to open on
    /// (`QARenderSnapshot.alignedCard`: the first card its first page did not
    /// show whole, or the one above it when that needs a popover under 400
    /// points), then again in a popover shortened by
    /// `QARenderSnapshot.alignedTrim` so the page scrolled to the end opens just
    /// above that card, and must then cut through nothing drawn. A
    /// `.firstClear` page is drawn again, when its bottom edge would cut a
    /// line of text or an icon, in a popover shortened by
    /// `QARenderSnapshot.firstPageTrim`, and must then cut none.
    private func captureStoreShot(_ shot: QARenderStoreShot) async -> QARenderManifest.StoreShot? {
        var height = QARenderSnapshot.storePopoverHeight
        guard var drawn = await drawStorePopover(shot) else { return nil }
        if shot.page == .lastAligned {
            guard let layout = drawn.layout,
                  let trim = QARenderSnapshot.alignedTrim(
                      cards: layout.cards, contentHeight: layout.contentHeight,
                      viewportHeight: layout.viewportHeight
                  ),
                  let card = QARenderSnapshot.alignedCard(
                      layout.cards, contentHeight: layout.contentHeight,
                      viewportHeight: layout.viewportHeight
                  )
            else {
                manifest.warnings.append(
                    "\(shot.id): no card reaching below the first page that the last page can "
                        + "open above (\(drawn.layout?.cards.count ?? 0) cards measured)"
                )
                return nil
            }
            if trim > 0 {
                height -= Double(trim)
                guard height >= QARenderSnapshot.storePopoverMinHeight else {
                    manifest.warnings.append(
                        "\(shot.id): aligning the page needs a \(height)-point popover, "
                            + "under the \(QARenderSnapshot.storePopoverMinHeight) users can set"
                    )
                    return nil
                }
                defaults.set(height, forKey: Self.menuBarHeightKey)
                let again = await drawStorePopover(shot)
                defaults.set(QARenderSnapshot.storePopoverHeight, forKey: Self.menuBarHeightKey)
                guard let again else { return nil }
                drawn = again
            }
            guard alignedPageIsClean(drawn, card: card, id: shot.id, height: height) else { return nil }
        }
        if shot.page == .firstClear {
            guard let layout = drawn.layout else {
                manifest.warnings.append("\(shot.id): the first page's content could not be measured")
                return nil
            }
            let trim = QARenderSnapshot.firstPageTrim(
                spans: layout.drawn, cards: layout.cards, viewportHeight: layout.viewportHeight)
            if trim > 0 {
                height -= Double(trim)
                guard height >= QARenderSnapshot.storePopoverMinHeight else {
                    manifest.warnings.append(
                        "\(shot.id): ending the first page clear of every line needs a \(height)-point "
                            + "popover, under the \(QARenderSnapshot.storePopoverMinHeight) users can set"
                    )
                    return nil
                }
                defaults.set(height, forKey: Self.menuBarHeightKey)
                let again = await drawStorePopover(shot)
                defaults.set(QARenderSnapshot.storePopoverHeight, forKey: Self.menuBarHeightKey)
                guard let again else { return nil }
                drawn = again
            }
            guard let final = drawn.layout else {
                manifest.warnings.append("\(shot.id): in a \(height)-point popover the content could not be measured")
                return nil
            }
            let cut = QARenderSnapshot.cutByBottomEdge(final.viewportHeight, spans: final.drawn, cards: final.cards)
            if !cut.isEmpty {
                let spans = cut.prefix(3).map { "\($0.top)-\($0.bottom)" }.joined(separator: ", ")
                manifest.warnings.append(
                    "\(shot.id): in a \(height)-point popover the first page's bottom edge, "
                        + "\(final.viewportHeight) points down the content, cuts through \(cut.count) "
                        + "drawn layer(s) (\(spans))"
                )
                return nil
            }
        }
        let pageIndex = shot.page == .first || shot.page == .firstClear ? 1 : drawn.pages.count
        let page = drawn.pages[pageIndex - 1]
        let expected = NSSize(width: QARenderSnapshot.storePopoverWidth, height: height)
        if page.size != expected {
            manifest.warnings.append(
                "\(shot.id): the popover is \(page.size.width)x\(page.size.height) points, "
                    + "not \(expected.width)x\(expected.height)"
            )
        }
        guard let md5 = writeStoreFile(page, name: shot.fileName, id: shot.id, pageIndex: pageIndex,
                                       pageCount: drawn.pages.count, kind: .popover) else {
            return nil
        }
        if height != QARenderSnapshot.storePopoverHeight, shot.page == .firstClear {
            manifest.forcedSettings[Self.menuBarHeightKey + " (" + shot.id + ")"] = "\(Int(height)): "
                + "this shot's popover, shortened from \(Int(QARenderSnapshot.storePopoverHeight)) "
                + "so its first page ends \(Int(QARenderSnapshot.storeAlignedClearance)) points above "
                + "the line of text its bottom edge would have cut through, rather than through it "
                + "(QARenderSnapshot.firstPageTrim). Users can drag the popover between 400 and 900."
        } else if height != QARenderSnapshot.storePopoverHeight {
            manifest.forcedSettings[Self.menuBarHeightKey + " (" + shot.id + ")"] = "\(Int(height)): "
                + "this shot's popover, shortened from \(Int(QARenderSnapshot.storePopoverHeight)) "
                + "so the page scrolled to the end opens just above a card (the first one the "
                + "first page did not show whole, or the one above it when that would need a "
                + "popover under 400: QARenderSnapshot.alignedCard) and cuts through nothing. "
                + "Users can drag the popover between 400 and 900."
        }
        return .init(
            id: shot.id, surface: shot.surface.id, page: shot.page,
            pageIndex: pageIndex, pageCount: drawn.pages.count,
            file: shot.fileName, md5: md5,
            popoverHeight: height == QARenderSnapshot.storePopoverHeight ? nil : height
        )
    }

    private struct StorePopover {
        let pages: [NSBitmapImageRep]
        /// The main scroll view's content, measured once every page was drawn.
        let layout: ScrollLayout?
    }

    private func drawStorePopover(_ shot: QARenderStoreShot) async -> StorePopover? {
        let root = MenuBarView()
            .environmentObject(state)
            .environmentObject(state.subscriptionManager)
            .environmentObject(state.authState)
            .environmentObject(state.alertState)
            .environmentObject(state.providerState)
            .background(Color(nsColor: .windowBackgroundColor))
        guard let drawn = await drawPages(root, id: shot.id, settle: 0.8) else { return nil }
        drawn.window.contentView = nil
        guard !drawn.pages.isEmpty else {
            manifest.warnings.append("\(shot.id): nothing was drawn")
            return nil
        }
        return StorePopover(pages: drawn.pages, layout: drawn.layout)
    }

    /// Whether the last page of `drawn` opens aligned above `card`: its top
    /// edge cuts through nothing drawn, and the first card at or below the
    /// edge is `card`, at most the clearance (and a point of rounding) below
    /// it. Says why not in the manifest's warnings.
    private func alignedPageIsClean(
        _ drawn: StorePopover, card: QARenderSpan, id: String, height: Double
    ) -> Bool {
        let prefix = "\(id): in a \(height)-point popover"
        guard let layout = drawn.layout else {
            manifest.warnings.append("\(prefix) the page's content could not be measured")
            return false
        }
        let top = QARenderSnapshot.lastPageTop(
            contentHeight: layout.contentHeight, viewportHeight: layout.viewportHeight
        )
        let cut = QARenderSnapshot.cutByTopEdge(top, spans: layout.drawn)
        if !cut.isEmpty {
            let spans = cut.prefix(3).map { "\($0.top)-\($0.bottom)" }.joined(separator: ", ")
            manifest.warnings.append(
                "\(prefix) the page's top edge, \(top) points down the content, cuts through "
                    + "\(cut.count) drawn layer(s) (\(spans))"
            )
            return false
        }
        let opening = layout.cards.filter { $0.top >= top - 0.5 }.min(by: { $0.top < $1.top })
        guard let opening, abs(opening.top - card.top) < 0.5,
              opening.top - top <= QARenderSnapshot.storeAlignedClearance + 1
        else {
            manifest.warnings.append(
                "\(prefix) the page opens \(top) points down the content, not just above the "
                    + "card at \(card.top) it was aligned to"
            )
            return false
        }
        return true
    }

    /// One pixel as RGBA, alpha in the low byte; y counts from the top.
    private func rgba(_ rep: NSBitmapImageRep, x: Int, y: Int) -> UInt32 {
        var pixel = [Int](repeating: 0, count: max(4, rep.samplesPerPixel))
        rep.getPixel(&pixel, atX: x, y: y)
        func byte(_ index: Int) -> UInt32 { UInt32(max(0, min(255, pixel[index]))) }
        return byte(0) << 24 | byte(1) << 16 | byte(2) << 8 | (rep.samplesPerPixel > 3 ? byte(3) : 255)
    }

    /// Mean relative luminance (0...1) of the square of `rep` from `x`,`y`
    /// points, `side` points on each side.
    private func luminance(_ rep: NSBitmapImageRep, x: Double, y: Double, side: Double) -> Double {
        let scale = Double(request.scale)
        var total = 0.0
        var count = 0.0
        for py in Int(y * scale)..<min(rep.pixelsHigh, Int((y + side) * scale)) {
            for px in Int(x * scale)..<min(rep.pixelsWide, Int((x + side) * scale)) {
                let p = rgba(rep, x: px, y: py)
                let r = Double(p >> 24 & 0xFF), g = Double(p >> 16 & 0xFF), b = Double(p >> 8 & 0xFF)
                total += (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
                count += 1
            }
        }
        return count > 0 ? total / count : 1
    }

    /// The usage panel as `DashboardPanelController.present` builds it: the
    /// non-scrolling dashboard from the local usage history the app loaded,
    /// 520 points wide, always dark, with its close button. Its see-through
    /// HUD backdrop is blended within the window over an opaque dark fill
    /// (`blendHUDWithinWindow`), and it is drawn only once two drawings half a
    /// second apart agree. Its headline does not count up here (`drawPages`).
    private struct StorePanel {
        let file: String
        let md5: String
        let settled: Bool
        let backdropLuminance: Double
        /// A framed provider panel's frame; nil for the dashboard, drawn whole.
        let frame: (provider: String, height: Double, scrolledTo: Double)?
    }

    private func captureStorePanel(_ shot: QARenderStoreShot) async -> StorePanel? {
        switch shot.panel {
        case .usageDashboard?:
            return await captureStoreDashboardPanel(shot)
        case .provider(let kind)?:
            return await captureStoreProviderPanel(shot, kind: kind)
        case nil:
            return nil
        }
    }

    private func captureStoreDashboardPanel(_ shot: QARenderStoreShot) async -> StorePanel? {
        guard let name = shot.panelFileName else { return nil }
        let archive = await DailyUsageArchiveManager.shared.snapshot()
        let panel = UsageDashboardView(archive: archive, scrollable: false)
            .frame(width: QARenderSnapshot.storePanelWidth)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        guard let drawn = await drawPages(
            panel, id: name, settle: QARenderSnapshot.storePanelSettleSeconds, scrolls: false,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: name) }
        ), let page = drawn.pages.first else {
            manifest.warnings.append("\(name): nothing was drawn")
            return nil
        }
        await settle(drawn.hosting, seconds: 0.5)
        let again = snapshot(drawn.hosting)
        drawn.window.contentView = nil
        let settled = again.map { Self.sameBitmap($0, page) } ?? false
        if page.size.width != QARenderSnapshot.storePanelWidth {
            manifest.warnings.append("\(name): the panel is \(page.size.width) points wide")
        }
        guard let md5 = writeStoreFile(page, name: name, id: shot.id + "-panel", pageIndex: 1,
                                       pageCount: 1, kind: .panel) else {
            return nil
        }
        // The backdrop between the panel's corner and its title.
        return StorePanel(file: name, md5: md5, settled: settled,
                          backdropLuminance: luminance(page, x: 4, y: 4, side: 6), frame: nil)
    }

    /// v1.58: one provider's usage panel as clicking its card on the
    /// Providers tab opens it (`providerCardPanelContent`: Demo's synced rows
    /// and this Mac's scan, with the Projects and Sessions cards), 520 points
    /// wide like the dashboard's, framed as a laptop shows it. The panel
    /// scrolls there (`UsagePanelRootView`: its content in a scroll view, the
    /// close button over the panel's corner, outside it). It is drawn once
    /// as tall as a 900-point screen gives it, to measure its content, then
    /// in a panel shortened so its page scrolled to the end opens just above
    /// a card (`QARenderSnapshot.providerPanelFrame`), and that page is the
    /// picture. It must cut through nothing drawn but the panel's own
    /// backdrop, and be the same half a second later.
    private func captureStoreProviderPanel(_ shot: QARenderStoreShot, kind: ProviderKind) async -> StorePanel? {
        guard let name = shot.panelFileName else { return nil }
        let laptop = QARenderSnapshot.storeProviderPanelLaptopHeight
        guard let measured = await drawStoreProviderPanel(kind, height: laptop, id: name) else { return nil }
        measured.window.contentView = nil
        guard let layout = measured.layout else {
            manifest.warnings.append("\(name): the \(kind.rawValue) panel does not scroll in a \(Int(laptop))-point "
                                        + "panel, or its content could not be measured")
            return nil
        }
        guard let frame = QARenderSnapshot.providerPanelFrame(cards: layout.cards, contentHeight: layout.contentHeight)
        else {
            manifest.warnings.append("\(name): no card of the \(kind.rawValue) panel (\(layout.cards.count) measured, "
                                        + "\(Int(layout.contentHeight)) points of content) to open on in a panel "
                                        + "\(Int(QARenderSnapshot.storeProviderPanelMinHeight))-\(Int(laptop)) points tall")
            return nil
        }
        guard let drawn = await drawStoreProviderPanel(kind, height: frame.height, id: name),
              let page = drawn.pages.last
        else {
            manifest.warnings.append("\(name): nothing was drawn")
            return nil
        }
        await settle(drawn.hosting, seconds: 0.5)
        let again = snapshot(drawn.hosting)
        drawn.window.contentView = nil
        let settled = again.map { Self.sameBitmap($0, page) } ?? false

        let prefix = "\(name): in a \(Int(frame.height))-point panel"
        guard let final = drawn.layout else {
            manifest.warnings.append("\(prefix) the content could not be measured")
            return nil
        }
        let top = QARenderSnapshot.lastPageTop(
            contentHeight: final.contentHeight, viewportHeight: final.viewportHeight)
        let cut = QARenderSnapshot.panelCutByTopEdge(top, spans: final.drawn, contentHeight: final.contentHeight)
        if !cut.isEmpty {
            let spans = cut.prefix(3).map { "\($0.top)-\($0.bottom)" }.joined(separator: ", ")
            manifest.warnings.append("\(prefix) the page's top edge, \(top) points down the content, cuts "
                                        + "through \(cut.count) drawn layer(s) (\(spans))")
            return nil
        }
        if abs(final.contentHeight - layout.contentHeight) > 0.5 || abs(final.viewportHeight - frame.height) > 0.5
            || abs(frame.card.top - top - QARenderSnapshot.storeAlignedClearance) > 1 {
            manifest.warnings.append("\(prefix) the page opens \(top) points down \(final.contentHeight) of content, "
                                        + "not just above the card at \(frame.card.top) it was framed on")
            return nil
        }
        if page.size.width != CGFloat(QARenderSnapshot.storePanelWidth) || abs(page.size.height - frame.height) > 0.5 {
            manifest.warnings.append("\(name): the panel is \(page.size.width)x\(page.size.height) points")
        }
        guard let md5 = writeStoreFile(page, name: name, id: shot.id + "-panel", pageIndex: drawn.pages.count,
                                       pageCount: drawn.pages.count, kind: .panel) else {
            return nil
        }
        manifest.forcedSettings["usage panel height (" + shot.id + ")"] = "\(Int(frame.height)): the "
            + "\(kind.rawValue) panel framed as a laptop shows it, scrolled to its end, opening "
            + "\(Int(QARenderSnapshot.storeAlignedClearance)) points above the card at \(Int(frame.card.top)) "
            + "of \(Int(final.contentHeight)) points of content (QARenderSnapshot.providerPanelFrame). The "
            + "panel is the screen's visible height less 24 points; a \(Int(laptop))-point one opens through "
            + "the chart."
        return StorePanel(file: name, md5: md5, settled: settled,
                          backdropLuminance: luminance(page, x: 4, y: 4, side: 6),
                          frame: (kind.rawValue, frame.height, top))
    }

    /// The provider panel of `captureStoreProviderPanel` in a panel `height`
    /// points tall, drawn page by page down its scroll view.
    private func drawStoreProviderPanel(_ kind: ProviderKind, height: Double, id: String) async -> DrawnPages? {
        let width = CGFloat(QARenderSnapshot.storePanelWidth)
        let panel = ScrollView(.vertical) {
            providerCardPanelContent(kind, width: width).panel
                .fixedSize(horizontal: false, vertical: true)
        }
        .scrollIndicators(.automatic)
        .frame(width: width, height: CGFloat(height))
        .overlay(alignment: .topTrailing) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .padding(8)
        }
        .environment(\.colorScheme, .dark)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        return await drawPages(
            panel, id: id, settle: QARenderSnapshot.storePanelSettleSeconds, scrolls: true,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: id) })
    }

    /// `HUDWindowBackground` blends behind the window: over a desktop it is
    /// the dark frosted HUD, but an offscreen window has nothing behind it and
    /// it draws a flat mid-gray. Blending within the window instead puts the
    /// same material over the opaque dark fill the renderer gives the panel.
    private func blendHUDWithinWindow(_ root: NSView, id: String) {
        var changed = 0
        func visit(_ view: NSView) {
            if let effect = view as? NSVisualEffectView {
                effect.blendingMode = .withinWindow
                changed += 1
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        if changed == 0 {
            manifest.warnings.append("\(id): the panel's HUD backdrop was not found")
        }
    }

    private static func sameBitmap(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh,
              let left = a.representation(using: .png, properties: [:]),
              let right = b.representation(using: .png, properties: [:])
        else {
            return false
        }
        return left == right
    }

    /// Writes one store PNG and records it in `renders`; its md5, or nil.
    private func writeStoreFile(
        _ page: NSBitmapImageRep, name: String, id: String,
        pageIndex: Int, pageCount: Int, kind: QARenderSurface.Kind
    ) -> String? {
        let url = request.outputDirectory.appendingPathComponent(name)
        do {
            try write(page, to: url)
        } catch {
            manifest.warnings.append("\(name): \(error)")
            return nil
        }
        manifest.renders.append(.init(
            id: id, kind: kind, file: name, page: pageIndex, pageCount: pageCount,
            width: Double(page.size.width), height: Double(page.size.height),
            pixelWidth: page.pixelsWide, pixelHeight: page.pixelsHigh,
            suspectBlank: looksBlank(page)
        ))
        guard let data = try? Data(contentsOf: url) else {
            manifest.warnings.append("\(name): written but unreadable")
            return nil
        }
        return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func prepareOutputDirectory() -> Bool {
        let fileManager = FileManager.default
        let directory = request.outputDirectory
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let existing = try fileManager.contentsOfDirectory(atPath: directory.path)
                .filter { !$0.hasPrefix(".") }
            guard existing.isEmpty else {
                Self.log(
                    "\(directory.path) is not empty; give each run a new directory "
                        + "so no render from an earlier run is mistaken for this one"
                )
                return false
            }
            return true
        } catch {
            Self.log("cannot use \(directory.path): \(error)")
            return false
        }
    }

    private func restoreDefaults() {
        guard domainCleared else { return }
        if let savedDomain {
            defaults.setPersistentDomain(savedDomain, forName: domain)
        } else {
            defaults.removePersistentDomain(forName: domain)
        }
        defaults.synchronize()
    }

    // MARK: Surfaces

    private func render(_ surface: QARenderSurface, index: Int) async {
        if surface.kind == .popover {
            UserDefaultsAnonymousTelemetryStore().hasSeenDisclosure = surface != .firstLaunch
        }
        switch surface {
        case .firstLaunch:
            shapeNewInstall(onboardingV2: false, progress: nil)
            await capturePopover(surface, index: index)

        case .legacyOnboarding(let step):
            shapeNewInstall(onboardingV2: false, progress: nil)
            await capturePopover(
                surface, index: index,
                viewState: QARenderViewState(legacyOnboardingStep: step)
            )

        case .onboarding(let step):
            await captureOnboardingV2(surface, index: index, step: step, finish: nil)

        case .onboardingFinished(let mode):
            await captureOnboardingV2(surface, index: index, step: .syncMode, finish: mode)

        case .localScanConsent:
            shapeExistingUser(onboardingV2: false)
            state.isLocalMode = true
            await capturePopover(surface, index: index)
            state.isLocalMode = false

        case .setupOverview:
            // Both answers and the flag are put back, as below.
            shapeExistingUser(onboardingV2: false)
            let savedConsent = state.localScanConsent
            let savedConsentV2 = state.localScanConsentV2
            state.localScanConsent = .granted
            state.localScanConsentV2 = .declined
            state.isLocalMode = true
            state.needsScannerFolderAccess = true
            state.selectedTab = .overview
            await capturePopover(surface, index: index)
            state.needsScannerFolderAccess = false
            state.isLocalMode = false
            state.localScanConsent = savedConsent
            state.localScanConsentV2 = savedConsentV2

        case .localScanConsentOlderLogs:
            // Someone who said yes to disclosure v1 and has not answered v2.
            // Both answers are put back afterwards: the signed-out surfaces
            // that follow must not inherit a scan somebody agreed to here.
            shapeExistingUser(onboardingV2: false)
            let savedConsent = state.localScanConsent
            let savedConsentV2 = state.localScanConsentV2
            state.localScanConsent = .granted
            state.localScanConsentV2 = .undecided
            state.isLocalMode = true
            await capturePopover(surface, index: index)
            state.isLocalMode = false
            state.localScanConsent = savedConsent
            state.localScanConsentV2 = savedConsentV2

        case .folderAccessScanOff:
            // Before Demo, which never shows the line. The answer is put back,
            // as above.
            shapeExistingUser(onboardingV2: false)
            let savedConsent = state.localScanConsent
            state.localScanConsent = .declined
            state.isLocalMode = true
            await captureWindow(
                FolderAccessView()
                    .environmentObject(state)
                    .padding(12)
                    .frame(width: 380),
                surface: surface, index: index,
                note: "Settings › Advanced › CLI Tool Access (1.65) with the local scan answered \"Not now\","
                    + " 380 points wide. Its line must wrap, not be cut, and Force Rescan is disabled."
                    + " The QA build lists no folders."
            )
            state.isLocalMode = false
            state.localScanConsent = savedConsent

        case .signedOut(let tab):
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = tab
            await capturePopover(surface, index: index)

        case .signedOutPasswordSignIn:
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .settings
            await capturePopover(
                surface, index: index,
                viewState: QARenderViewState(usePasswordLogin: true)
            )

        case .signedOutDeveloperIDSignIn:
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .settings
            await capturePopover(
                surface, index: index,
                viewState: QARenderViewState(offersApple: false),
                note: "The sign-in form as the Developer ID build draws it: no Apple button, and the note"
                    + " for people who signed up with Apple."
            )

        case .demo(let tab):
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = tab
            await capturePopover(surface, index: index)

        case .demoSettings(let section):
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .settings
            await capturePopover(
                surface, index: index,
                viewState: QARenderViewState(settingsSection: section.rawValue)
            )

        case .demoUpgradePrompt:
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: true)
            state.selectedTab = .overview
            await capturePopover(surface, index: index)

        case .demoAgentSetupRerun:
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: true, completedV2: true)
            state.selectedTab = .settings
            await capturePopover(surface, index: index)

        case .demoRetiredProviderNotice:
            // Shown only to someone whose saved Kimi K2 or CrossModel key a
            // launch found; the QA seed has none, so it is switched on here
            // and off again, never recorded as owed or dismissed.
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .overview
            state.showsRetiredProviderNotice = true
            await capturePopover(surface, index: index)
            state.showsRetiredProviderNotice = false

        case .demoSettingsWebhookFilter:
            // Webhooks on, with an example URL, and the filter open, as Demo
            // mode shows it (App Review's path): Demo has no account, so no
            // saved filter is read and the chips cannot change. Every other
            // state is on `webhookEventFilterStates`' strips. The switch and
            // URL are put back afterwards (the run's defaults are restored at
            // exit too).
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .settings
            let enabled = state.webhookEnabled
            let url = state.webhookURL
            state.webhookEnabled = true
            state.webhookURL = QAWebhookEventFilterStates.exampleURL
            await capturePopover(
                surface, index: index,
                viewState: QARenderViewState(
                    settingsSection: QARenderSettingsSection.general.rawValue,
                    webhookFilterExpanded: true
                ),
                note: "Settings › General in Demo mode with webhook notifications on and the event"
                    + " filter open: Demo has no account, so the chips are dimmed under the line"
                    + " that says the filter is saved to the account. The URL is an example."
            )
            state.webhookEnabled = enabled
            state.webhookURL = url

        case .about:
            await captureWindow(
                AboutView(), surface: surface, index: index,
                note: windowNote(L10n.about.title) + " The window hides its title bar."
            )

        case .subscription:
            // A resizable window sized by SwiftUI to a scroll view; the size
            // here is the renderer's choice, and later pages show the rest.
            await captureWindow(
                SubscriptionView(manager: state.subscriptionManager)
                    .frame(width: 460, height: 700),
                surface: surface, index: index,
                note: windowNote(L10n.settings.subscription)
                    + " Drawn at 460x700 points."
            )

        case .providerEditor(let kind):
            guard let config = state.providerConfigs.first(where: { $0.kind == kind }) else {
                manifest.skipped.append(.init(
                    id: surface.id, reason: "no \(kind.rawValue) account in the QA seed"
                ))
                return
            }
            state.editingProviderAccountID = config.accountID
            await captureWindow(
                ProviderConfigWindowContent()
                    .environmentObject(state)
                    .environmentObject(state.subscriptionManager)
                    .environmentObject(state.authState)
                    .environmentObject(state.alertState)
                    .environmentObject(state.providerState),
                surface: surface, index: index,
                note: windowNote(L10n.providerConfig.windowTitle)
                    + " Account: \(config.accountLabel ?? kind.rawValue)."
            )
            state.editingProviderAccountID = nil

        case .usageDashboardPanel:
            enterDemoIfNeeded()
            await state.refreshUsageArchive(force: true)
            await captureUsageDashboardPanel(surface, index: index)

        case .usageDashboardPanelCost:
            // v1.58: the same panel with Trends in Cost, the choice the
            // panel remembers for both of its modes.
            enterDemoIfNeeded()
            await state.refreshUsageArchive(force: true)
            await withChartMetric(.cost) {
                await captureUsageDashboardPanel(surface, index: index)
            }

        case .providerUsagePanel(let kind):
            await captureProviderUsagePanel(kind, surface: surface, index: index)

        case .providerUsagePanelLaptop:
            await captureProviderUsagePanel(.codex, surface: surface, index: index, laptopHeight: 876)

        case .providerCardPanel(let kind):
            enterDemoIfNeeded()
            await captureProviderCardPanel(kind, surface: surface, index: index)

        case .providerUsageCardHistory:
            await captureProviderCardHistory(surface, index: index)

        case .firstRunWelcome:
            await captureWindow(
                FirstRunWelcomeView(onDismiss: {}), surface: surface, index: index,
                note: windowNote(L10n.firstRun.title) + " The title is hidden."
            )

        case .setupStates:
            await captureWindow(
                QASetupStates().environmentObject(state).environmentObject(state.authState),
                surface: surface, index: index,
                note: "Finish setup (1.65). Left, the popover's card at its width (356 points): the folder"
                    + " row; the Claude row before and after a Deny; Codex and Gemini without access and"
                    + " Codex signed out; each running step; each message under its row, and a folder"
                    + " macOS did not save, with Retry. Right, the window"
                    + " (420 points): rows, the same with their buttons off while the keychain dialog is"
                    + " up, a step whose row has gone, checking, done, not checked after a folder and after"
                    + " Always Allow, a message alone, and the folder not saved with Retry. Two folder"
                    + " buttons must fit in every language, and no text be cut."
                    + " Below the window, the Claude card's reason line with the same button, before and"
                    + " after a Deny; the account's three badges (green, grey, orange); the three quiet"
                    + " lines under \"Last cloud upload\", the first with a folder link; and the first ask"
                    + " with the sentence that the folder comes next."
            )

        case .codexResetCreditsStates:
            await captureWindow(
                QAResetCreditsStates(now: Date()), surface: surface, index: index,
                note: "The Codex card's limit-reset-credits line, each state on a card-wide strip"
                    + " (356 points, as in the 380-point popover): Demo mode's two credits; six"
                    + " credits, of which four countdowns are shown and \"+2\"; five day-and-hour"
                    + " countdowns, as many as fit and \"+N\"; a credit without an expiry; the"
                    + " App Store build without the Codex CLI folder grant; and, last, the line in"
                    + " its production place, under 5-hour and Weekly bars whose detail says when"
                    + " each resets (Demo's Weekly bar has no reset time)."
            )

        case .antigravityHUDStates:
            await captureWindow(
                QAAntigravityHUDStates(now: Date()), surface: surface, index: index,
                note: "Antigravity HUD (1.66). First the Gemini card's line, each state on a strip as"
                    + " wide as the card (356 points): a HUD to connect to; its code; the code not"
                    + " allowed in time; a session with context, tokens per turn and the cache's"
                    + " countdown; the same with a cold cache; and one under the last quota bar. Then"
                    + " the section in Settings › Providers › Gemini: no HUD found, one found, looking,"
                    + " its code, connected, connected while the HUD is not running, and connected with"
                    + " the keychain refusing. No text may be cut."
            )

        case .collectorReasons:
            await captureWindow(
                QACollectorReasons(), surface: surface, index: index,
                note: "The provider card's reason line (1.65), each on a strip as wide as the card"
                    + " (356 points): Codex in the App Store build before its folder is granted;"
                    + " Gemini not installed; Cursor where no browser is read; Cursor when the"
                    + " browsers held no session. The long hints must wrap, not be cut."
            )

        case .webhookEventFilterStates:
            await captureWindow(
                QAWebhookEventFilterStates(), surface: surface, index: index,
                note: "Settings › Integrations › Event Filter, open, each state on a strip as wide as"
                    + " the popover's content (356 points): signed out, and Demo mode (the filter is"
                    + " the account's); before the account's saved filter has been read (chips cannot"
                    + " be changed); a saved filter this build cannot read (chips cannot be changed);"
                    + " no filter saved; a saved filter of two"
                    + " severities and two types; a filter saved with \"Long session\", which nothing"
                    + " raises any more, shown selected with the line that says so."
            )

        case .signInWindowStates:
            await captureWindow(
                QASignInWindowStates(), surface: surface, index: index,
                note: windowNote(L10n.macSignIn.windowTitle) + " Each phase on a strip of its own:"
                    + " waiting for the browser, waiting for Apple's sheet, our server answering, signed in"
                    + " with a sample address, signed in with Hide personal information on, failed."
            )

        case .costUnknownDays:
            await withChartMetric(.cost) {
                await captureWindow(
                    QACostUnknownDays(sample: QARenderSnapshot.costUnknownSample()),
                    surface: surface, index: index,
                    note: "v1.58: a day with usage and no known cost, in Cost, on strips, from the"
                        + " Claude sample as synced rows with two days whose every row arrived with a cost"
                        + " of 0 (QARenderSnapshot.costUnknownSample): the Mac card's small chart; the iPhone"
                        + " card's history, the panel's chart, with the later of the two days tapped (its"
                        + " line reads \"cost unknown\"); the Usage Dashboard's Trends (30 calendar days)"
                        + " with the line under it saying what a grey bar is. Each unknown day is a short,"
                        + " outlined grey stub on the baseline, not an empty slot."
                )
            }

        case .claudeCardThisMacMessages:
            enterDemoIfNeeded()
            await captureClaudeCardWithMessages(surface, index: index)

        case .costUnknownEveryDay:
            let rows = QARenderSnapshot.costAllUnknownSample()
            let todayKey = DayKey.string(from: Date())
            let days = Set(rows.map(\.date)).filter { $0 < todayKey }.sorted(by: >)
            await withChartMetric(.cost) {
                await captureWindow(
                    QACostUnknownDays(sample: (rows: rows, unknownDays: days)),
                    surface: surface, index: index,
                    note: "v1.58: the same strips with no day's cost known (every synced row arrived with a"
                        + " cost of 0, QARenderSnapshot.costAllUnknownSample): the charts draw stubs only,"
                        + " on an axis without figures; the card chart's help has no highest day; the"
                        + " latest day is tapped on the iPhone card's chart."
                )
            }

        case .providerPanelCostUnknown:
            let sample = QARenderSnapshot.costUnknownSample()
            let data = ProviderUsageDays.fromCloud(
                sample.rows, provider: ProviderKind.claude.rawValue, todayKey: DayKey.string(from: Date()))
            await withChartMetric(.cost) {
                await captureProviderPanel(
                    data, scopes: [.thisMac, .allDevices], selection: sample.unknownDays.first,
                    surface: surface, index: index,
                    note: "v1.58: the usage panel's provider mode (dark, as always) in Cost, All devices, over"
                        + " the Claude sample as synced rows with two unknown-cost days"
                        + " (QARenderSnapshot.costUnknownSample), the later one selected as hovering selects"
                        + " it: its stub drawn in the selected style, its line \"cost unknown\", the other"
                        + " stub unselected beside dimmed bars.")
            }

        case .providerPanelNoRateDay:
            let sample = QARenderSnapshot.noRateDaySample()
            let data = ProviderUsageDays.fromScan(
                sample.rows, provider: ProviderKind.claude.rawValue, todayKey: DayKey.string(from: Date()))
            await withChartMetric(.cost) {
                await captureProviderPanel(
                    data, scopes: [.thisMac, .allDevices], selection: sample.day,
                    surface: surface, index: index,
                    note: "v1.58: the usage panel's provider mode (dark) in Cost, This Mac, over the Claude"
                        + " sample scan with one day none of whose models had a rate here"
                        + " (QARenderSnapshot.noRateDaySample), selected: every model reads \"No rate\","
                        + " the day is a stub, and its line says \"cost unknown\" where its cost alone is"
                        + " \"≥$0.00\".")
            }

        case .usageDashboardPanelCostUnknown:
            var archive = DailyUsageArchive()
            archive.mergeCloudDays(QARenderSnapshot.costUnknownSample().rows.map(CloudEntry.init(archiving:)))
            await withChartMetric(.cost) {
                await captureUsageDashboardPanel(
                    surface, index: index, archive: archive,
                    note: "v1.58: the usage dashboard panel (dark) over the Claude sample as synced rows with"
                        + " two unknown-cost days (QARenderSnapshot.costUnknownSample), Trends in Cost: each"
                        + " unknown day an outlined grey stub, the line under the chart saying what one is.")
            }

        case .demoSessionsWithLogs:
            enterDemoIfNeeded()
            shapeExistingUser(onboardingV2: false)
            state.selectedTab = .sessions
            let saved = state.sessions
            state.sessions = saved + QARenderSnapshot.logSessionsSample(now: state.sessionsClock())
            defer { state.sessions = saved }
            await capturePopover(
                surface, index: index,
                note: "v1.58: the Demo Sessions tab with two sessions from this Mac's own logs put in"
                    + " (QARenderSnapshot.logSessionsSample, written 2 and 12 minutes before Demo's"
                    + " clock): Running, Recent activity and Recent rows, and the legend's line for each.")

        case .cardSourceLines:
            enterDemoIfNeeded()
            await captureCardSourceLines(surface, index: index)

        case .topProjectsStates:
            await captureWindow(
                QATopProjectsStates(), surface: surface, index: index,
                note: "The Overview's Top Projects card (v1.58), each state at the card's width"
                    + " (356 points, as in the 380-point popover), from the sample rows split by project"
                    + " (QARenderSnapshot.providerPanelProjectsSample, Codex and Claude), tokens in I/O as"
                    + " the Cost Summary counts them: names with their cost and tokens; Hide personal"
                    + " information on (Project N, no path on hover); both hidden; costs hidden (ranked by"
                    + " tokens); and three Codex projects, one with no rate, with the App Store build's"
                    + " note for Claude's log folder (never reached by the unsandboxed QA build)."
                    + " The Demo Overview draws Demo's own."
            )

        case .panelProjectsStates:
            // On the panel's opaque dark fill. The strip has no HUD backdrop
            // to blend (the panel's is behind its whole content, not its
            // cards), so nothing is prepared.
            await capture(
                QAPanelProjectsStates()
                    .environment(\.colorScheme, .dark)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.12)),
                surface: surface, index: index,
                note: "The usage panel's Projects card (v1.58) in the states the panel renders do not"
                    + " show, dark as the panel always is, at the 440-point panel's card width (388"
                    + " points): Codex and Claude with Hide personal information on (the only part of"
                    + " the panel the switch changes; numbers are each project's place among all of"
                    + " this Mac's projects, so a provider's list can skip or reorder them), Claude with"
                    + " costs hidden too, three Codex projects with one that has no rate, and the App"
                    + " Store build's note in the card's place for Claude's log folder."
            )

        case .panelSessionsMoreStates:
            await capture(
                QAPanelSessionsMoreStates()
                    .environment(\.colorScheme, .dark)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.12)),
                surface: surface, index: index, scrolls: false,
                note: "More of the Sessions card's states (v1.58, P1-5), dark, at the 440-point panel's card"
                    + " width: Codex with Hide personal information on and 25 rows shown (\"Show 20 more\""
                    + " pressed once), so \"Show less\" too, and an \"Unknown\" row among \"Project N\" ones;"
                    + " two Codex sessions, one in a folder whose name is cut in the middle beside a"
                    + " four-figure cost that is a lower bound; and a single Claude session (\"1 session\","
                    + " no order picker), from QARenderSnapshot.sessionsEdgeSample."
            )

        case .panelSessionsStates:
            // On the panel's opaque dark fill, as the Projects strip.
            await capture(
                QAPanelSessionsStates()
                    .environment(\.colorScheme, .dark)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.12)),
                surface: surface, index: index, scrolls: false,
                note: "The usage panel's Sessions card (v1.58, P1-5) in the states the panel renders do"
                    + " not show, dark as the panel always is, at the 440-point panel's card width (388"
                    + " points), from the sample rows cut into sessions"
                    + " (QARenderSnapshot.providerPanelSessionsSample): Codex latest first; Claude with Hide"
                    + " personal information on (Project N, the number Projects gives the folder, no path on"
                    + " hover); Claude with costs hidden too (ranked by I/O tokens, the picker reads"
                    + " Tokens); and three Codex sessions with one that has no rate."
            )

        case .sessionNotebookStates:
            await captureWindow(
                QASessionNotebookStates(now: Date()), surface: surface, index: index,
                note: "The session notebook (1.66), from a made-up sample"
                    + " (QARenderSnapshot.sessionWorkbenchSample), at the 380-point popover's content width"
                    + " (356 points): the invitation the Sessions tab shows while it is off; the workbench,"
                    + " its filter field on top,"
                    + " with the first card opened (last prompt, last answer, usage) and the session marked"
                    + " done shown, its badges naming why a session waits (needs approval, asked a question,"
                    + " finished its turn, error) beside \"Tool or approval\";"
                    + " the same with Hide personal information on (\"Project N\", no titles,"
                    + " progress or notes, no filter field, and no editing); a notes file a newer version wrote (read-only)"
                    + " with \"Waiting for you\" on and nothing waiting; the workbench at its window's"
                    + " width (436 points; the window's Keep on Top toolbar is not drawn offscreen);"
                    + " its rows in Settings › Privacy, switched on while this Mac may not be read; the line"
                    + " that asks for the .claude folder (1.68, App Store build); and the lines about"
                    + " notifications: never asked, on Overview and in Settings, and denied."
            )

        case .hidePersonalInfo(let which):
            await captureHidingPersonalInfo(which, surface: surface, index: index)
        }
    }

    /// v1.58: provider cards' plan-and-source line in the states Demo mode
    /// does not draw (Demo on the Mac is local mode: every card reads "Quota
    /// source: This Mac"): a signed-in Codex card reading its quota from the
    /// API, with a long account label and a plan badge; Claude merged from
    /// the cloud and this Mac; Kiro, a tool with no quota source, whose line
    /// stays neutral; 1.67, Gemini where only Antigravity is used, which
    /// says that its limits are not shown and warns of nothing; and, 1.68,
    /// Mistral, which has no figures by day and says its month's total. Built
    /// from Demo's details, changed for the picture; the collector outcomes put in
    /// for Kiro and Gemini are taken out again.
    private func captureCardSourceLines(_ surface: QARenderSurface, index: Int) async {
        let providerState = state.providerState
        func detail(_ kind: ProviderKind) -> ProviderDetail? {
            providerState.providerDetails.first { $0.provider.provider == kind.rawValue }
        }
        guard var codex = detail(.codex), var claude = detail(.claude) else {
            manifest.warnings.append("\(surface.id): the Demo has no Codex or Claude card")
            return
        }
        codex.sourceType = .api
        codex.accountEmail = "long.sample.account.name@example.com"
        codex.planType = codex.planType ?? "Paid"
        claude.sourceType = .merged
        func withoutQuota(_ kind: ProviderKind, metadata: ProviderMetadata? = nil) -> ProviderDetail {
            ProviderDetail(
                provider: ProviderUsage(
                    provider: kind.rawValue, today_usage: 0, week_usage: 0,
                    estimated_cost_today: 0, estimated_cost_week: 0,
                    cost_status_today: "Unavailable", cost_status_week: "Unavailable",
                    quota: nil, remaining: nil, status_text: "Operational",
                    trend: [], recent_sessions: [], recent_errors: [], metadata: metadata),
                config: ProviderConfig(kind: kind),
                sourceType: .local)
        }
        let kiro = withoutQuota(.kiro)
        let gemini = withoutQuota(
            .gemini, metadata: ProviderMetadata(display_name: ProviderKind.gemini.rawValue, category: "cloud"))
        let mistral = ProviderDetail(
            provider: QARenderSnapshot.monthlyTotalSample(), config: ProviderConfig(kind: .mistral), sourceType: .merged)
        let savedOutcomes = state.collectorOutcomes
        state.collectorOutcomes[.kiro] = .unsupported
        state.collectorOutcomes[.gemini] = .notReady(.antigravityNotShown)
        defer { state.collectorOutcomes = savedOutcomes }
        let showCost = state.showCost
        let cards = VStack(alignment: .leading, spacing: 12) {
            ForEach([codex, claude, kiro, gemini, mistral]) { detail in
                // Codex as a single-account card, the only kind that names
                // its account on this line.
                let configs = providerState.configs(for: detail.config.kind)
                    .filter { detail.config.kind != .codex || $0.accountID == detail.config.accountID }
                EnhancedProviderCard(
                    detail: detail,
                    showCost: showCost,
                    accountConfigs: configs,
                    accountUsages: providerState.providerAccounts.filter {
                        $0.provider == detail.config.kind && configs.map(\.accountID).contains($0.id)
                    },
                    onAccountToggle: { _, _ in })
            }
        }
            .environmentObject(state)
            .environmentObject(providerState)
            // As the Providers tab lays it out in the 380-point popover.
            .padding(12)
            .frame(width: 380, alignment: .topLeading)
        await captureWindow(
            cards, surface: surface, index: index,
            note: "v1.58: the plan-and-source line in states Demo does not draw, 380 points wide: Codex"
                + " signed in with one account, its quota read from the API, with a long sample account"
                + " label and a plan badge (\"Quota source: API\"; the label takes a line of its own where"
                + " the row does not fit); Claude merged (\"Quota source: Cloud + this Mac\"); Kiro, a tool"
                + " with no quota API, with \"No quota source\", the neutral line (\"Source: This Mac\")"
                + " and no quota badge; Gemini where only Antigravity is used (1.67), with the line that its"
                + " limits are not shown and no \"Quota data unavailable\"; Mistral (1.68), no figures by day and its"
                + " own total on one line (\"€1.2345 this month · 1,234 tokens\"). Demo's details, changed for the picture."
        )
    }

    /// Runs `body` with the usage charts' Token / Cost choice set to
    /// `metric`, and puts the choice back afterwards.
    private func withChartMetric(_ metric: UsageChartMetric, _ body: () async -> Void) async {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: UsageChartMetric.defaultsKey)
        defaults.set(metric.rawValue, forKey: UsageChartMetric.defaultsKey)
        await body()
        defaults.set(previous, forKey: UsageChartMetric.defaultsKey)
    }

    /// v1.58: the Demo Claude card as a signed-in Mac that scans its logs
    /// sees it: this Mac's message counts beside every device's tokens and
    /// cost, the note saying so, and the layout that fits (the chart beside
    /// the figures where it does). This Mac's scan is the QA sample
    /// (`QARenderSnapshot.claudeMessagesScanSample`), put in for this picture
    /// and taken out again; Demo mode has none.
    private func captureClaudeCardWithMessages(_ surface: QARenderSurface, index: Int) async {
        let saved = state.costUsageScanResult
        state.costUsageScanResult = CostUsageScanResult(entries: QARenderSnapshot.claudeMessagesScanSample())
        defer { state.costUsageScanResult = saved }
        let providerState = state.providerState
        guard let detail = providerState.providerDetails.first(where: {
            $0.provider.provider == ProviderKind.claude.rawValue
        }) else {
            manifest.warnings.append("\(surface.id): the Demo has no Claude card")
            return
        }
        let card = EnhancedProviderCard(
            detail: detail,
            showCost: state.showCost,
            accountConfigs: providerState.configs(for: detail.config.kind),
            accountUsages: providerState.providerAccounts.filter { $0.provider == detail.config.kind },
            onAccountToggle: { _, _ in })
            .environmentObject(state)
            .environmentObject(providerState)
            // As the Providers tab lays it out in the 380-point popover.
            .padding(12)
            .frame(width: 380, alignment: .topLeading)
        await captureWindow(
            card, surface: surface, index: index,
            note: "v1.58: the Demo Claude card with this Mac's scan put in (the QA sample's Claude rows and"
                + " message counts, QARenderSnapshot.claudeMessagesScanSample), as a signed-in Mac that"
                + " scans its logs sees it: messages (this Mac's) lead, tokens and cost are every device's"
                + " (\"All devices\"), and the note says the messages are this Mac's. 380 points, as in the"
                + " popover. The figures are the sample's, not Demo's."
        )
    }

    /// Setup v2 pages. Welcome and privacy exist only for a new install;
    /// discovery onwards is drawn as the existing-user flow, whose discovery
    /// lists all five QA accounts, with three of them chosen.
    private func captureOnboardingV2(
        _ surface: QARenderSurface,
        index: Int,
        step: AgentSetupStep,
        finish: QARenderFinishMode?
    ) async {
        let newUserOnly: Set<AgentSetupStep> = [.welcome, .privacy]
        if newUserOnly.contains(step) {
            shapeNewInstall(
                onboardingV2: true,
                progress: AgentSetupProgress(
                    version: AgentSetupState.currentVersion,
                    step: step,
                    selectedAccountIDs: [],
                    completedAt: nil,
                    origin: .newUser
                )
            )
            await capturePopover(surface, index: index)
            return
        }
        shapeExistingUser(
            onboardingV2: true,
            progress: AgentSetupProgress(
                version: AgentSetupState.currentVersion,
                step: step,
                selectedAccountIDs: chosenAccountIDs(),
                completedAt: nil,
                origin: .existingUserUpgrade
            ),
            upgradePromptDismissed: true
        )
        let choosesSync = step == .syncMode && finish == nil
        var note = "Existing-user flow (four pages). "
        if step != .discovery { note += "Accounts discovered as on arrival from the discovery page." }
        if choosesSync { note += " Cloud sync chosen, which opens the sign-in form." }
        await capturePopover(
            surface, index: index,
            viewState: QARenderViewState(
                onboardingRunsDiscovery: step != .discovery,
                onboardingChoosesSync: choosesSync,
                onboardingFinish: finish
            ),
            note: note
        )
    }

    /// Codex · Personal and both Claude accounts: two providers, and two
    /// accounts of one provider, which is what the multi-account cards are for.
    private func chosenAccountIDs() -> Set<UUID> {
        let configs = state.providerConfigs
        var chosen = Set(configs.filter { $0.kind == .claude }.map(\.accountID))
        if let codex = configs.first(where: { $0.kind == .codex }) {
            chosen.insert(codex.accountID)
        }
        return chosen
    }

    private func skippedSurfaces() -> [QARenderManifest.Skipped] {
        var skipped: [QARenderManifest.Skipped] = [
            .init(id: "menu-bar-status-item",
                  reason: "The render mode never creates a status item; its label is numbers and an icon."),
            .init(id: "terminal-window",
                  reason: "TerminalAttachView attaches to a running helper session, which the QA build does not have."),
            .init(id: "in-app-terminal-menu",
                  reason: "Offered only by Developer ID builds with live collection."),
            .init(id: "confirmation-alerts",
                  reason: "Remove-account, delete-account, sign-out and git-tracking confirmations are alerts or sheets, which need a window on screen."),
            .init(id: "pet-naming-sheet",
                  reason: "A sheet shown only after a pet hatches."),
            .init(id: "settings-companion-cli",
                  reason: "Hidden in the QA build, which may not install the helper."),
            .init(id: "settings-app-updater",
                  reason: "Developer ID builds only; the QA build is not one."),
            .init(id: "settings-pairing",
                  reason: "Shown to a signed-in account that is not paired, which needs a real sign-in."),
        ]
        if !MacControlRequests.areHonoredByThisBuild {
            skipped.append(.init(
                id: "settings-advanced-mac-control-requests",
                reason: "Advanced shows the Mac control requests switch only in a build that acts on those requests (Developer ID)."
            ))
        }
        if !RemoteControlFeature.isAvailable() {
            skipped.append(.init(
                id: "settings-remote-control",
                reason: "This build does not offer remote control, so Settings has no remote-control card."
            ))
        }
        return skipped
    }

    private func checkSettingsSectionCoverage() {
        let app = Set(SettingsTab.SettingsSection.allCases.map(\.rawValue))
        let drawn = Set(QARenderSettingsSection.allCases.map(\.rawValue))
        if app != drawn {
            manifest.warnings.append(
                "coverage: Settings sections \(app.sorted()) differ from the rendered "
                    + "\(drawn.sorted()); update QARenderSettingsSection"
            )
        }
    }

    /// The window's localized title, which a content-only render leaves out.
    private func windowNote(_ localizedTitle: String) -> String {
        "Window content only; the window's title is \"\(localizedTitle)\"."
    }

    // MARK: App state

    private func setOnboardingV2(_ enabled: Bool) {
        defaults.set(enabled, forKey: AgentSetupFeatureFlags.newUsersDefaultsKey)
        defaults.set(enabled, forKey: AgentSetupFeatureFlags.existingUsersDefaultsKey)
    }

    /// A new install: nothing `AgentSetupStateStore` counts as prior use. The
    /// QA seed's provider configs carry the setup wizard's own marker, as the
    /// configs a new user's wizard seeds do.
    private func shapeNewInstall(onboardingV2: Bool, progress: AgentSetupProgress?) {
        precondition(!enteredDemo, "signed-out surfaces must be drawn before Demo mode")
        setOnboardingV2(onboardingV2)
        defaults.removeObject(forKey: AgentSetupStateStore.legacyCompletedKey)
        defaults.removeObject(forKey: AppState.localModeEnabledKey)
        defaults.removeObject(forKey: LocalScanConsentStore.key)
        defaults.removeObject(forKey: LocalScanConsentStore.v2Key)
        defaults.set(true, forKey: Self.wizardSeededConfigsKey)
        saveSetup(progress: progress, legacyCompleted: false,
                  upgradePromptDismissed: false, onboardingV2: onboardingV2)
    }

    /// Someone who has used the app before: the seed's provider configs are
    /// theirs, and the production setup wizard is behind them.
    private func shapeExistingUser(
        onboardingV2: Bool,
        progress: AgentSetupProgress? = nil,
        upgradePromptDismissed: Bool = false,
        completedV2: Bool = false
    ) {
        setOnboardingV2(onboardingV2)
        defaults.removeObject(forKey: Self.wizardSeededConfigsKey)
        defaults.set(true, forKey: AgentSetupStateStore.legacyCompletedKey)
        saveSetup(progress: progress, legacyCompleted: true,
                  upgradePromptDismissed: upgradePromptDismissed, onboardingV2: onboardingV2)
        if completedV2 {
            let store = AgentSetupStateStore()
            var setup = AgentSetupState(
                storedState: store.load(),
                featureFlags: AgentSetupFeatureFlags.load()
            )
            setup.complete()
            store.save(setup)
        }
    }

    private func saveSetup(
        progress: AgentSetupProgress?,
        legacyCompleted: Bool,
        upgradePromptDismissed: Bool,
        onboardingV2: Bool
    ) {
        let store = AgentSetupStateStore()
        store.resetProgress()
        store.save(AgentSetupState(
            storedState: AgentSetupStoredState(
                legacyCompleted: legacyCompleted,
                onboardingVersion: nil,
                progress: progress,
                upgradePromptDismissed: upgradePromptDismissed
            ),
            featureFlags: AgentSetupFeatureFlags(
                newUsersV2: onboardingV2,
                existingUsersV2: onboardingV2
            )
        ))
    }

    /// The QA build's local mode is Demo mode (`RuntimeExperiencePolicy`),
    /// entered the way the app enters it. There is no way back out, which is
    /// why the catalog draws every signed-out surface first.
    ///
    /// All five sample accounts are switched on first, as finishing setup with
    /// them chosen would (`OnboardingWizardView.applySelectedAccounts`), so the
    /// Providers tab and the Settings account list have cards to show. The
    /// seed leaves them off.
    private func enterDemoIfNeeded() {
        guard !enteredDemo else { return }
        var configs = state.providerState.providerConfigs
        for index in configs.indices {
            configs[index].isEnabled = true
        }
        state.providerState.providerConfigs = configs
        _ = state.saveProviderConfigMetadata()
        state.continueWithoutAccount(startRefreshing: false)
        enteredDemo = true
    }

    // MARK: Drawing

    private func capturePopover(
        _ surface: QARenderSurface,
        index: Int,
        viewState: QARenderViewState? = nil,
        note: String? = nil
    ) async {
        await capture(popoverRoot(viewState: viewState), surface: surface, index: index, note: note)
    }

    /// The same root and environment the MenuBarExtra scene gives it. The
    /// popover's own background is a window material the offscreen window
    /// does not have, so an opaque window background stands in for it.
    private func popoverRoot(viewState: QARenderViewState? = nil) -> some View {
        MenuBarView()
            .environmentObject(state)
            .environmentObject(state.subscriptionManager)
            .environmentObject(state.authState)
            .environmentObject(state.alertState)
            .environmentObject(state.providerState)
            .environment(\.qaRenderViewState, viewState)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    @discardableResult
    private func captureWindow<Content: View>(
        _ content: Content,
        surface: QARenderSurface,
        index: Int,
        readsText: Bool = false,
        note: String?
    ) async -> [String] {
        await capture(
            content.background(Color(nsColor: .windowBackgroundColor)),
            surface: surface, index: index, readsText: readsText, note: note
        )
    }

    /// The panel `DashboardPanelController` slides out of the popover, built
    /// the way it builds it: the non-scrolling dashboard at a width between
    /// 440 and 520 points, always dark, with a close button. Its see-through
    /// HUD backdrop is drawn over an opaque dark fill here.
    private func captureUsageDashboardPanel(
        _ surface: QARenderSurface, index: Int, archive: DailyUsageArchive? = nil, note: String? = nil
    ) async {
        // `onSelectProvider` as the panel passes it: its By Provider rows open
        // that provider's history and carry a chevron saying so.
        let panel = UsageDashboardView(
            archive: archive ?? state.usageArchive, scrollable: false, onSelectProvider: { _ in })
            .frame(width: 480)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        await capture(
            panel, surface: surface, index: index,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
            note: note ?? ("Panel content with the Demo archive (DemoDataProvider.dailyUsage), 480 points wide."
                + " The Demo archive is cloud-shaped and includes Gemini; the real panel reads this Mac's"
                + " local-scan archive, which holds only what the scanner records (Claude and Codex),"
                + " so the \"Claude + Codex\" caption is true there. The headline is drawn at its settled"
                + " figure: the renderer turns its 2.2-second count-up off.")
        )
    }

    /// v1.58: the usage panel's provider mode over `data`, as
    /// `DashboardPanelController` shows it (dark, 480 points), with
    /// `selection` selected as hovering selects a day.
    private func captureProviderPanel(
        _ data: ProviderUsageDays, scopes: [UsageDataScope], selection: String?,
        surface: QARenderSurface, index: Int, note: String
    ) async {
        let panel = ProviderUsagePanelView(
            data: data, availableScopes: scopes, scope: .constant(data.scope),
            needsFolderAccess: false, onShowAllProviders: {}, initialSelection: selection)
            .frame(width: 480)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        await capture(
            panel, surface: surface, index: index,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
            note: note)
    }

    /// v1.57: the usage panel's provider mode as `DashboardPanelController`
    /// shows it, always dark, from the deterministic sample rows
    /// (`QARenderSnapshot.providerPanelSample`), more models and days than
    /// Demo's. Codex is drawn with its chart in tokens, one scope, 480 points
    /// wide.
    /// Claude is drawn in cost as a signed-in Mac with synced rows sees it,
    /// with the This Mac | All devices switch, at 440 points, the narrowest
    /// the panel gets, where that header is tightest.
    ///
    /// v1.58 (P1-5): with `laptopHeight`, the Codex panel at 440 points in a
    /// panel that tall, scrolling as `UsagePanelRootView` scrolls a panel
    /// taller than the screen, drawn page by page: what a laptop shows.
    private func captureProviderUsagePanel(
        _ kind: ProviderKind, surface: QARenderSurface, index: Int, laptopHeight: CGFloat? = nil
    ) async {
        let metric = QARenderSnapshot.providerPanelMetric(kind)
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: UsageChartMetric.defaultsKey)
        defaults.set(metric.rawValue, forKey: UsageChartMetric.defaultsKey)
        defer { defaults.set(previous, forKey: UsageChartMetric.defaultsKey) }

        let data = ProviderUsageDays.fromScan(
            QARenderSnapshot.providerPanelSample(kind), provider: kind.rawValue,
            todayKey: DayKey.string(from: Date()))
        // Claude's render selects the latest day with a model that has no
        // rate, so its "No rate" row and the day's "≥" are reviewed too.
        let day = kind == .claude
            ? data.days.last { day in day.models.contains { $0.hasNoRate } }?.dateKey
            : nil
        let scopes: [UsageDataScope] = kind == .claude ? [.thisMac, .allDevices] : [.thisMac]
        let width: CGFloat = kind == .claude || laptopHeight != nil ? 440 : 480
        // v1.58: both providers' sample rows by project, as the panel gets
        // every provider's (`UsagePanelModel.scanProjects`).
        let projects = QARenderSnapshot.providerPanelKinds.flatMap { QARenderSnapshot.providerPanelProjectsSample($0) }
        // v1.58 (P1-5): and by session, every provider's, as the panel gets
        // them (`UsagePanelModel.scanSessions`).
        let sessions = QARenderSnapshot.providerPanelKinds.map { QARenderSnapshot.providerPanelSessionsSample($0) }
        let panel = ProviderUsagePanelView(
            data: data, projects: projects,
            sessions: sessions.flatMap(\.entries), sessionDetails: sessions.flatMap(\.details),
            availableScopes: scopes, scope: .constant(.thisMac),
            needsFolderAccess: false, onShowAllProviders: {}, initialSelection: day)
            .frame(width: width)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        if let laptopHeight {
            await capture(
                ScrollView(.vertical) { panel }
                    .frame(width: width, height: laptopHeight)
                    .environment(\.colorScheme, .dark)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.12)),
                surface: surface, index: index,
                prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
                note: "The Codex panel of panel-provider-usage-codex at 440 points, the narrowest the panel"
                    + " gets, in a panel \(Int(laptopHeight)) points tall: DashboardPanelController caps the"
                    + " panel at the screen's visible height less 24, and this is a 900-point laptop screen's."
                    + " The panel scrolls as a whole, a page per picture; the Sessions card has no scroll view"
                    + " of its own, so the panel's scrolling reaches its footnote.")
            return
        }
        await capture(
            panel, surface: surface, index: index, scrolls: false,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
            note: "The usage panel's provider mode, \(Int(width)) points wide, from sample scan rows"
                + " (QARenderSnapshot.providerPanelSample), chart in \(metric.rawValue), scopes "
                + scopes.map(\.rawValue).joined(separator: " + ") + "; "
                + (day == nil ? "the latest day with usage" : "the latest day with a model that has no rate")
                + " is selected. Projects: the same rows split across sample folders"
                + " (QARenderSnapshot.providerPanelProjectsSample); Sessions: the project rows cut into"
                + " sessions (QARenderSnapshot.providerPanelSessionsSample), most expensive first. The real"
                + " panel reads this Mac's scan."
        )
    }

    /// v1.57: the usage panel's provider mode as clicking a Demo provider
    /// card's small chart opens it. The panel's model follows the state the
    /// card reads (Demo's synced rows, and since 1.58 its Mac scan, the same
    /// rows with their projects: `DemoDataProvider.macScan`) and is opened
    /// on the scope the card's figures are labelled with and counting tokens
    /// as the card does (I/O), as
    /// `DashboardPanelController.toggle(provider:state:scope:basis:)` opens
    /// it, with the chart in what the card's chart shows (the stored
    /// Token/Cost choice). 480 points wide, the latest day with usage
    /// selected.
    private func captureProviderCardPanel(_ kind: ProviderKind, surface: QARenderSurface, index: Int) async {
        let (panel, note) = providerCardPanel(kind)
        await capture(
            panel, surface: surface, index: index, scrolls: false,
            prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
            note: note)
    }

    /// The panel `captureProviderCardPanel` draws, and its note.
    private func providerCardPanel(_ kind: ProviderKind) -> (some View, String) {
        let (content, note) = providerCardPanelContent(kind, width: 480)
        let panel = content
            .overlay(alignment: .topTrailing) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        return (panel, note)
    }

    /// The panel's content as clicking the Demo `kind` card opens it,
    /// `width` points wide, without the close button and the dark fill the
    /// panel lays around it, and the review set's note on it.
    private func providerCardPanelContent(_ kind: ProviderKind, width: CGFloat) -> (panel: some View, note: String) {
        let provider = kind.rawValue
        // As `EnhancedProviderCard.cardUsage` builds it.
        let usage = state.providers.first { $0.provider == provider }
        let card = ProviderCardUsageBuilder.build(
            provider: provider,
            usage: usage,
            scanEntries: state.costUsageScanResult?.entries ?? [],
            cloudRows: state.dailyUsage,
            readsCloud: state.isAuthenticated
        )
        let metric = ProviderCardUsage.chartMetric(
            storedMetric: UserDefaults.standard.string(forKey: UsageChartMetric.defaultsKey),
            showsCost: state.showCost)
        let model = UsagePanelModel()
        model.follow(state)
        model.open(provider, scope: card.scope, basis: ProviderCardUsage.tokenBasis)
        model.mode = .provider(provider)
        let scope = model.scope(for: provider)
        let panel = ProviderUsagePanelView(
            data: model.days(for: provider, in: scope),
            projects: model.scanProjects,
            sessions: model.scanSessions,
            sessionDetails: model.scanSessionDetails,
            availableScopes: model.availableScopes(for: provider),
            scope: .constant(scope),
            needsFolderAccess: model.needsFolderAccess, onShowAllProviders: {})
            .frame(width: width)
            .environment(\.colorScheme, .dark)
        return (panel, "The usage panel as clicking the Demo \(provider) card's small chart opens it, \(Int(width)) points"
                + " wide: Demo's synced rows, opened on the card's scope (\(card.scope.rawValue), shown:"
                + " \(scope.rawValue)), chart in \(metric.rawValue) as the card's is, tokens counted as the"
                + " card counts them (I/O, as the panel says under its total): its days and total are the"
                + " card's figures.")
    }

    /// v1.57: the iPhone provider card's history section with a day tapped,
    /// drawn here at an iPhone card's width from the Claude sample rows
    /// counted in I/O tokens, as the card counts them. A component on the Mac,
    /// not the iPhone screen.
    private func captureProviderCardHistory(_ surface: QARenderSurface, index: Int) async {
        // As the iPhone gets them: synced rows (`get_daily_usage`), the cost
        // each device uploaded, every device's ("All devices"). A model with
        // no rate arrives with a cost of 0 (`APIClient.syncDailyUsage`), so
        // the latest day with one is tapped: its cost shows as unknown.
        let synced = QARenderSnapshot.providerPanelSample(.claude).map {
            DailyUsage(date: $0.date, provider: $0.provider, model: $0.model,
                       inputTokens: $0.inputTokens, cachedTokens: $0.cachedTokens,
                       outputTokens: $0.outputTokens, cost: $0.costUSD ?? 0)
        }
        let data = ProviderUsageDays.fromCloud(
            synced, provider: ProviderKind.claude.rawValue,
            basis: .inputOutput, todayKey: DayKey.string(from: Date()))
        let day = data.days.last { day in day.models.contains { $0.costIsUnknown } }?.dateKey
            ?? data.latestActiveDayKey
        let section = ProviderUsageHistorySection(
            days: data, accent: PulseTheme.providerColor(ProviderKind.claude.rawValue),
            showCost: true, initialSelection: day)
            .padding()
            .background(PulseTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(16)
            .frame(width: 375)
        await captureWindow(
            section, surface: surface, index: index,
            note: "The iPhone card's usage-history section (ProviderUsageHistorySection), 375 points wide,"
                + " from the Claude sample rows as synced rows, in I/O tokens, the latest day with a model"
                + " whose synced cost is unknown tapped. Drawn on the Mac."
        )
    }

    private struct DrawnPages {
        let pages: [NSBitmapImageRep]
        let hosting: NSView
        let window: NSWindow
        /// The main scroll view's content, measured once every page was
        /// drawn; nil when nothing scrolls.
        let layout: ScrollLayout?
        /// v1.58 (P1-6): with `readsText`, every string the drawn view's
        /// accessibility tree held, page by page (`accessibilityTexts`).
        var texts: [String] = []
    }

    /// A scroll view's content, in points from its top: how tall it is, how
    /// much of it one page shows, where its cards are and where every layer
    /// that draws something is. `QARenderSnapshot.alignedTrim` frames a page
    /// scrolled to the end with it.
    private struct ScrollLayout {
        let contentHeight: Double
        let viewportHeight: Double
        /// `glassCard`'s frosted glass: one backdrop layer per card, the
        /// card's own frame (its shadow is drawn outside it).
        let cards: [QARenderSpan]
        /// Every layer without sublayers: a line of text, an image, a
        /// backdrop, a shape.
        let drawn: [QARenderSpan]
    }

    /// Measures `scrollView`'s content from its layer tree. SwiftUI draws each
    /// run of text or shape into a layer of its own, and a material into a
    /// backdrop layer the size of what it fills.
    private func scrollLayout(_ scrollView: NSScrollView) -> ScrollLayout? {
        guard let document = scrollView.documentView, let root = document.layer else { return nil }
        let contentHeight = Double(document.frame.height)
        var cards: [QARenderSpan] = []
        var drawn: [QARenderSpan] = []
        func visit(_ layer: CALayer) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            let frame = layer.convert(layer.bounds, to: root)
            let top = document.isFlipped ? Double(frame.minY) : contentHeight - Double(frame.maxY)
            let span = QARenderSpan(top: top, bottom: top + Double(frame.height))
            let sublayers = layer.sublayers ?? []
            if NSStringFromClass(type(of: layer)).contains("Backdrop") { cards.append(span) }
            if sublayers.isEmpty, frame.width > 0, frame.height > 0 { drawn.append(span) }
            sublayers.forEach(visit)
        }
        (root.sublayers ?? []).forEach(visit)
        return ScrollLayout(
            contentHeight: contentHeight,
            viewportHeight: Double(scrollView.contentView.bounds.height),
            cards: cards,
            drawn: drawn
        )
    }

    /// Lays `content` out in an offscreen window at its fitting size and
    /// draws it page by page (unless `scrolls` is false). The caller empties
    /// `window.contentView` when it is done with the view.
    private func drawPages<Content: View>(
        _ content: Content,
        id: String,
        settle firstSettle: Double,
        scrolls: Bool = true,
        readsText: Bool = false,
        prepare: ((NSView) -> Void)? = nil
    ) async -> DrawnPages? {
        // Every root gets `displayLocaleRoot()`, as every scene root of the
        // app does, and is told it is in the key window. A count-up headline
        // (the usage panel's) shows its settled figure at once: a page is
        // drawn about 1.2 s after it appears, before a 2.2 s count-up ends,
        // which caught the review set's headline part of the way up. Render
        // only; the app still counts up (`UsageDashboardCountUpTests`).
        let hosting = NSHostingView(
            rootView: content
                .displayLocaleRoot()
                .environment(\.controlActiveState, .key)
                .environment(\.countsUp, false)
        )
        let window = offscreenWindow(holding: hosting, size: NSSize(width: 420, height: 600))
        if let prepare {
            // Early, once the first layout pass has made the AppKit views, so
            // whatever the change sets off is over by the time it is drawn.
            await settle(hosting, seconds: 0.3)
            prepare(hosting)
        }
        await settle(hosting, seconds: firstSettle)

        let fitting = hosting.fittingSize
        guard fitting.width >= 1, fitting.height >= 1 else {
            manifest.warnings.append("\(id): the view has no size (\(fitting))")
            window.contentView = nil
            return nil
        }
        window.setContentSize(fitting)
        await settle(hosting, seconds: 0.4)
        manifest.windowBackingScale = Double(window.backingScaleFactor)

        var pages: [NSBitmapImageRep] = []
        var layout: ScrollLayout?
        var texts: [String] = []
        if let first = snapshot(hosting) { pages.append(first) }
        if readsText { texts += accessibilityTexts(of: hosting) }
        if scrolls, let scrollView = mainScrollView(in: hosting), let document = scrollView.documentView {
            var offset = 0.0
            while pages.count < QARenderSnapshot.maxPages,
                  let next = QARenderSnapshot.nextPageOffset(
                      after: offset,
                      contentHeight: Double(document.frame.height),
                      viewportHeight: Double(scrollView.contentView.bounds.height)
                  )
            {
                offset = next
                scrollTo(scrollView, offsetFromTop: offset)
                await settle(hosting, seconds: 0.35)
                if let page = snapshot(hosting) { pages.append(page) }
                if readsText { texts += accessibilityTexts(of: hosting) }
            }
            if QARenderSnapshot.nextPageOffset(
                after: offset,
                contentHeight: Double(document.frame.height),
                viewportHeight: Double(scrollView.contentView.bounds.height)
            ) != nil {
                manifest.warnings.append(
                    "\(id): stopped after \(QARenderSnapshot.maxPages) pages; the rest is not drawn"
                )
            }
            layout = scrollLayout(scrollView)
        }
        return DrawnPages(pages: pages, hosting: hosting, window: window, layout: layout, texts: texts)
    }

    /// - Parameter scrolls: whether a view taller than its window is drawn
    ///   page by page through its largest scroll view. Off for the usage
    ///   panel drawn whole: its only scroll views are lists inside a card (a
    ///   day's models), and paged it would be such a list that scrolled, a
    ///   page a few rows on, with the panel around it again each time.
    ///   `panel-provider-usage-codex-laptop` draws the panel scrolling.
    ///   `readsText` (v1.58, P1-6): returns the text the drawn view held
    ///   (`DrawnPages.texts`); empty otherwise.
    @discardableResult
    private func capture<Content: View>(
        _ content: Content,
        surface: QARenderSurface,
        index: Int,
        scrolls: Bool = true,
        readsText: Bool = false,
        prepare: ((NSView) -> Void)? = nil,
        note: String?
    ) async -> [String] {
        guard let drawn = await drawPages(
            content, id: surface.id, settle: 0.8, scrolls: scrolls, readsText: readsText, prepare: prepare) else {
            return []
        }
        drawn.window.contentView = nil
        let pages = drawn.pages

        for (pageIndex, page) in pages.enumerated() {
            let number = pageIndex + 1
            let file = QARenderSnapshot.fileName(index: index, surface: surface, page: number)
            do {
                try write(page, to: request.outputDirectory.appendingPathComponent(file))
            } catch {
                manifest.warnings.append("\(file): \(error)")
                continue
            }
            manifest.renders.append(.init(
                id: surface.id,
                kind: surface.kind,
                file: file,
                page: number,
                pageCount: pages.count,
                width: Double(page.size.width),
                height: Double(page.size.height),
                pixelWidth: page.pixelsWide,
                pixelHeight: page.pixelsHigh,
                suspectBlank: looksBlank(page),
                note: note
            ))
        }
        return drawn.texts
    }

    /// A borderless window holding `view`. It is never ordered in, so it is
    /// never on screen; it exists so the view has a window to lay out and
    /// draw in.
    private func offscreenWindow(holding view: NSView, size: NSSize) -> NSWindow {
        let window = QARenderWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.renderScale = CGFloat(request.scale)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        window.contentView = view
        return window
    }

    /// Lets SwiftUI run `onAppear`, `.task` and the layout passes they cause.
    private func settle(_ view: NSView, seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        view.layoutSubtreeIfNeeded()
    }

    /// The largest scroll view with more content than it shows: the tab or
    /// window body, rather than a list nested inside it.
    private func mainScrollView(in root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        var bestArea: CGFloat = 0
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView,
               let document = scroll.documentView,
               document.frame.height > scroll.contentView.bounds.height + 1
            {
                let area = scroll.frame.width * scroll.frame.height
                if area > bestArea {
                    best = scroll
                    bestArea = area
                }
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return best
    }

    private func scrollTo(_ scrollView: NSScrollView, offsetFromTop: Double) {
        guard let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let y = document.isFlipped
            ? CGFloat(offsetFromTop)
            : max(0, document.frame.height - clip.bounds.height - CGFloat(offsetFromTop))
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    /// The view at the run's scale (`QARenderSnapshot.RenderSet.scale`) in
    /// pixels per point, whatever the backing scale of the screen the
    /// offscreen window would belong to.
    private func snapshot(_ view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        let scale = CGFloat(request.scale)
        guard bounds.width >= 1, bounds.height >= 1,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int((bounds.width * scale).rounded()),
                  pixelsHigh: Int((bounds.height * scale).rounded()),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              )
        else {
            return nil
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    private func write(_ rep: NSBitmapImageRep, to url: URL) throws {
        let output = rep.converting(to: .sRGB, renderingIntent: .default) ?? rep
        guard let data = output.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
    }

    private func looksBlank(_ rep: NSBitmapImageRep) -> Bool {
        let steps = 64
        var samples: [UInt32] = []
        samples.reserveCapacity(steps * steps)
        for row in 0..<steps {
            for column in 0..<steps {
                let x = (rep.pixelsWide - 1) * column / (steps - 1)
                let y = (rep.pixelsHigh - 1) * row / (steps - 1)
                guard let colour = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                func byte(_ value: CGFloat) -> UInt32 {
                    UInt32(max(0, min(255, (value * 255).rounded())))
                }
                samples.append(
                    byte(colour.redComponent) << 24 | byte(colour.greenComponent) << 16
                        | byte(colour.blueComponent) << 8 | byte(colour.alphaComponent)
                )
            }
        }
        return QARenderSnapshot.looksBlank(rgbaSamples: samples)
    }

    // MARK: Hide personal information (v1.58, P1-6)

    /// One `hide-personal-info-*` surface: Demo with the privacy samples put
    /// in (other devices' sessions and alerts whose stored names carry a
    /// path), read once with the switch off as the control, then drawn with
    /// it on, and both readings checked against every project name, folder
    /// path and session name of that data (`QARenderSnapshot.privacyCheck`).
    /// A failed check is a "privacy:" warning, and the run exits 6.
    private func captureHidingPersonalInfo(
        _ which: QARenderPrivacySurface, surface: QARenderSurface, index: Int
    ) async {
        enterDemoIfNeeded()
        shapeExistingUser(onboardingV2: false)
        // SwiftUI builds a view's accessibility tree only when an assistive
        // app asks for one; this says one does, as VoiceOver would.
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        let now = state.sessionsClock()
        let savedSessions = state.sessions
        let savedAlerts = state.alertState.alerts
        state.sessions = savedSessions + QARenderSnapshot.logSessionsSample(now: now)
            + QARenderSnapshot.privacySessionsSample(now: now)
        state.alertState.alerts = savedAlerts + QARenderSnapshot.privacyAlertsSample(now: now)
        defer {
            state.sessions = savedSessions
            state.alertState.alerts = savedAlerts
            state.hidePersonalInfo = false
            NSApp.setValue(false, forKey: "accessibilityEnhancedUserInterface")
        }
        let needles = which == .notebook
            ? QARenderSnapshot.sessionNotebookPersonalStrings(now: now)
            : QARenderSnapshot.personalStrings(
                sessions: state.sessions, alerts: state.alertState.alerts, scan: state.costUsageScanResult)
        let data = "Demo with QARenderSnapshot.logSessionsSample, privacySessionsSample and"
            + " privacyAlertsSample put in (another Mac's Companion CLI row named by the start of a command"
            + " line, a row named by a command line with a path, and their session alerts)."

        func check(_ source: String, on: [String], off: [String]) {
            let result = QARenderSnapshot.privacyCheck(
                id: surface.id, source: source, needles: needles, textsOn: on, textsOff: off)
            manifest.privacyChecks = (manifest.privacyChecks ?? []) + [result]
            if let problem = QARenderSnapshot.privacyProblem(result) {
                manifest.warnings.append(problem)
                Self.log(problem)
            }
        }

        switch which {
        case .overview, .sessions, .alerts:
            let tab: AppState.Tab = which == .overview ? .overview : which == .sessions ? .sessions : .alerts
            state.selectedTab = tab
            state.hidePersonalInfo = false
            let off = await readTexts(of: popoverRoot(), id: surface.id)
            state.hidePersonalInfo = true
            let on = await capture(
                popoverRoot(), surface: surface, index: index, readsText: true,
                note: "v1.58 (P1-6): the \(tab.rawValue) tab with Hide personal information on. \(data)"
                    + " Its text (every label, value and hover text the drawn view exposes) was read back and"
                    + " holds none of the data's project names, folder paths or session names; the same tab"
                    + " read with the switch off held them (render.json privacyChecks).")
            check("accessibility", on: on, off: off)

        case .panel:
            state.hidePersonalInfo = false
            let off = await readTexts(of: providerCardPanel(.codex).0, id: surface.id)
            state.hidePersonalInfo = true
            let (panel, note) = providerCardPanel(.codex)
            let on = await capture(
                panel, surface: surface, index: index, scrolls: false, readsText: true,
                prepare: { [weak self] in self?.blendHUDWithinWindow($0, id: surface.id) },
                note: "v1.58 (P1-6), Hide personal information on: " + note
                    + " Projects and Sessions name \"Project N\" with no path on hover; its text was read"
                    + " back and checked (render.json privacyChecks).")
            check("accessibility", on: on, off: off)

        case .notebook:
            let store = QASessionNotebookStates.store("privacy", contents: nil)
            let off = await readTexts(
                of: QASessionNotebookPrivacy(now: now, store: store, masked: false), id: surface.id)
            let on = await captureWindow(
                QASessionNotebookPrivacy(now: now, store: store, masked: true), surface: surface, index: index,
                readsText: true,
                note: "1.66: the session notebook's workbench with Hide personal information on, at its window's"
                    + " width (436 points), from its made-up sample (QARenderSnapshot.sessionWorkbenchSample),"
                    + " the first card opened and the sessions marked done shown. Its text"
                    + " was read back and holds none of the sample's titles, branches, prompts, answers,"
                    + " summaries, links, folders or notes; the same view read with the switch off held them"
                    + " (render.json privacyChecks).")
            check("accessibility", on: on, off: off)

        case .exports:
            state.hidePersonalInfo = false
            let off = exportTexts()
            state.hidePersonalInfo = true
            let on = exportTexts()
            for name in on.keys.sorted() {
                check(name, on: on[name]?.texts ?? [], off: off[name]?.texts ?? [])
            }
            for (_, file) in off { try? FileManager.default.removeItem(at: file.url) }
            for name in on.keys.sorted() {
                guard let file = on[name] else { continue }
                let stem = (QARenderSnapshot.fileName(index: index, surface: surface, page: 1) as NSString)
                    .deletingPathExtension
                let kept = request.outputDirectory.appendingPathComponent("\(stem)-\(name)")
                try? FileManager.default.removeItem(at: kept)
                do {
                    try FileManager.default.moveItem(at: file.url, to: kept)
                } catch {
                    manifest.warnings.append("\(surface.id): could not keep \(name): \(error)")
                }
                if name.hasSuffix(".pdf") {
                    drawFirstPage(ofPDF: kept, surface: surface, index: index, note:
                        "v1.58 (P1-6): the PDF report's first page, exported with Hide personal information on"
                            + " (\(kept.lastPathComponent), kept beside it with the three CSVs). \(data) The text"
                            + " of every file was read back and holds none of the data's project names, folder"
                            + " paths or session names; with the switch off it held them (render.json"
                            + " privacyChecks).")
                }
            }
        }
    }

    /// The text `content` holds, drawn offscreen and read through its
    /// accessibility tree, without writing a picture.
    private func readTexts<Content: View>(of content: Content, id: String) async -> [String] {
        guard let drawn = await drawPages(content, id: id, settle: 0.8, scrolls: true, readsText: true) else {
            return []
        }
        drawn.window.contentView = nil
        return drawn.texts
    }

    /// Every label, title, value and help (hover) text in `view`'s
    /// accessibility tree, depth first.
    private func accessibilityTexts(of view: NSView) -> [String] {
        var texts: [String] = []
        var seen = Set<ObjectIdentifier>()
        let selectors = [
            #selector(NSAccessibilityProtocol.accessibilityLabel),
            #selector(NSAccessibilityProtocol.accessibilityTitle),
            #selector(NSAccessibilityProtocol.accessibilityValue),
            #selector(NSAccessibilityProtocol.accessibilityHelp),
        ]
        let children = #selector(NSAccessibilityProtocol.accessibilityChildren)
        func string(_ object: NSObject, _ selector: Selector) -> String? {
            guard object.responds(to: selector) else { return nil }
            let value = object.perform(selector)?.takeUnretainedValue()
            if let text = value as? String { return text }
            if let text = value as? NSAttributedString { return text.string }
            return nil
        }
        func visit(_ element: Any, depth: Int) {
            guard depth < 120, let object = element as? NSObject,
                  seen.insert(ObjectIdentifier(object)).inserted else { return }
            for selector in selectors {
                if let text = string(object, selector), !text.isEmpty { texts.append(text) }
            }
            if object.responds(to: children),
               let kids = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for kid in kids { visit(kid, depth: depth + 1) }
            }
        }
        visit(view, depth: 0)
        return texts
    }

    /// The four files the Export menu writes, made from Demo's state as the
    /// menu makes them, with the switch as it is now; and each one's text
    /// (the CSV's lines, the PDF's text as PDFKit reads it).
    private func exportTexts() -> [String: (url: URL, texts: [String])] {
        let hide = PersonalInfoMask.isOn()
        let numbers = state.projectNameNumbers(hidePersonalInfo: hide)
        let pdf = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString)-cli-pulse-report.pdf")
        let files: [(String, URL?)] = [
            ("cost-report.csv", ExportService.exportCostReportCSV(
                dashboard: state.dashboard, counts: state.dashboardCounts(),
                providers: state.providerState.providers, sessions: state.sessions,
                hidePersonalInfo: hide, projectNumbers: numbers)),
            ("sessions.csv", ExportService.exportSessionsCSV(
                sessions: state.sessions, hidePersonalInfo: hide, projectNumbers: numbers)),
            ("alerts.csv", ExportService.exportAlertsCSV(
                alerts: state.alertState.alerts, hidePersonalInfo: hide, projectNumbers: numbers)),
            ("report.pdf", ExportService.exportPDFReport(
                dashboard: state.dashboard, counts: state.dashboardCounts(),
                providers: state.providerState.providers, sessions: state.sessions,
                dailyUsage: state.dailyUsage, costForecast: state.costForecast,
                hidePersonalInfo: hide, projectNumbers: numbers, destinationURL: pdf)),
        ]
        var result: [String: (url: URL, texts: [String])] = [:]
        for (name, url) in files {
            guard let url else {
                manifest.warnings.append("privacy: the \(name) export was not written")
                continue
            }
            let text = name.hasSuffix(".pdf")
                ? PDFDocument(url: url)?.string ?? ""
                : (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            result[name] = (url, text.components(separatedBy: .newlines).filter { !$0.isEmpty })
        }
        return result
    }

    /// A PDF's first page, drawn white-backed at the run's scale, as a
    /// `document` render.
    private func drawFirstPage(ofPDF url: URL, surface: QARenderSurface, index: Int, note: String) {
        guard let page = PDFDocument(url: url)?.page(at: 0) else {
            manifest.warnings.append("\(surface.id): \(url.lastPathComponent) has no page to draw")
            return
        }
        let bounds = page.bounds(for: .mediaBox)
        let scale = CGFloat(request.scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return }
        // In pixels: the context is made before `size` says points.
        let cg = context.cgContext
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        cg.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        page.draw(with: .mediaBox, to: cg)
        NSGraphicsContext.restoreGraphicsState()
        rep.size = bounds.size
        let file = QARenderSnapshot.fileName(index: index, surface: surface, page: 1)
        do {
            try write(rep, to: request.outputDirectory.appendingPathComponent(file))
        } catch {
            manifest.warnings.append("\(file): \(error)")
            return
        }
        manifest.renders.append(.init(
            id: surface.id, kind: surface.kind, file: file, page: 1, pageCount: 1,
            width: Double(bounds.width), height: Double(bounds.height),
            pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh,
            suspectBlank: looksBlank(rep), note: note))
    }

    // MARK: Language menu

    /// The globe menu in the popover footer. SwiftUI builds its items only
    /// when the menu is about to open; the popup button's delegate does that
    /// in `popUpButtonCell:willShowMenu:`, which fills the real `NSMenu`
    /// without showing it. If that hook is missing (a different SwiftUI), the
    /// items are rebuilt the way `LanguagePickerMenu` builds them, and the
    /// manifest says so.
    private func captureLanguageMenu(index: Int) async {
        enterDemoIfNeeded()
        shapeExistingUser(onboardingV2: false)
        state.selectedTab = .overview
        let hosting = NSHostingView(
            rootView: MenuBarView()
                .environmentObject(state)
                .environmentObject(state.subscriptionManager)
                .environmentObject(state.authState)
                .environmentObject(state.alertState)
                .environmentObject(state.providerState)
                .displayLocaleRoot()
                .environment(\.controlActiveState, .key)
        )
        let window = offscreenWindow(holding: hosting, size: NSSize(width: 380, height: 580))
        await settle(hosting, seconds: 0.8)

        let nativeNames = Set(LocaleOverrideStore.languageOptions.map(\.nativeName))
        var menuItems: [QARenderManifest.MenuItem]?
        var menuFontSize: Double?
        var popups: [NSPopUpButton] = []
        func visit(_ view: NSView) {
            if let popup = view as? NSPopUpButton { popups.append(popup) }
            view.subviews.forEach(visit)
        }
        visit(hosting)
        let fill = NSSelectorFromString("popUpButtonCell:willShowMenu:")
        for popup in popups {
            guard let menu = popup.menu else { continue }
            if let delegate = menu.delegate as? NSObject, delegate.responds(to: fill) {
                _ = delegate.perform(fill, with: popup.cell, with: menu)
            }
            let titles = Set(menu.items.map(\.title))
            guard nativeNames.isSubset(of: titles) else { continue }
            let font: NSFont? = menu.font
            menuFontSize = font.map { Double($0.pointSize) }
            menuItems = menu.items.map {
                QARenderManifest.MenuItem(
                    title: $0.title,
                    checked: $0.state == .on,
                    separator: $0.isSeparatorItem,
                    enabled: $0.isEnabled
                )
            }
            break
        }
        window.contentView = nil

        let menu: QARenderManifest.LanguageMenu
        if let menuItems {
            menu = .init(
                source: "nsmenu",
                note: "Read from the NSMenu the popover footer's globe button builds, filled "
                    + "without opening it. Titles in menu order; checked is the menu's own "
                    + "checkmark. The picture is drawn from these items, not a screenshot "
                    + "of the open menu; fontPointSize is the size the real menu draws them in.",
                items: menuItems,
                fontPointSize: menuFontSize
            )
            // The picture cannot show the size the real menu opens in, so check
            // it here: `.controlSize(.mini)` on the globe once made it 9 pt.
            if let menuFontSize, menuFontSize < Double(NSFont.systemFontSize) {
                manifest.warnings.append(
                    "language menu: its items are drawn at \(menuFontSize) pt, below the "
                        + "system's \(Double(NSFont.systemFontSize)) pt")
            } else if menuFontSize == nil {
                manifest.warnings.append("language menu: the real NSMenu has no font to check")
            }
        } else {
            let override = LocaleOverrideStore.shared.override
            var items: [QARenderManifest.MenuItem] = [
                .init(title: L10n.language.systemDefault, checked: override == nil,
                      separator: false, enabled: true),
                .init(title: "", checked: false, separator: true, enabled: false),
            ]
            items += LocaleOverrideStore.languageOptions.map {
                .init(title: $0.nativeName, checked: $0.id == override,
                      separator: false, enabled: true)
            }
            items += [
                .init(title: "", checked: false, separator: true, enabled: false),
                .init(title: L10n.language.systemTextAfterRestart, checked: false,
                      separator: false, enabled: false),
            ]
            menu = .init(
                source: "languageOptions-fallback",
                note: "FALLBACK: the globe button's NSMenu could not be filled offscreen "
                    + "(found \(popups.count) popup button(s)). These items are rebuilt "
                    + "the way LanguagePickerMenu builds them, from "
                    + "LocaleOverrideStore.languageOptions and the catalogue, and are not "
                    + "read from the real menu.",
                items: items
            )
            manifest.warnings.append("language menu: fallback used; the real NSMenu was not reachable")
        }
        manifest.languageMenu = menu

        let surfaceID = menu.source == "nsmenu" ? "language-menu" : "language-menu-fallback"
        let file = String(format: "%02d", index + 1) + "-\(surfaceID).png"
        let pictureHost = NSHostingView(
            rootView: QARenderMenuPicture(items: menu.items)
                .displayLocaleRoot()
                .background(Color(nsColor: .windowBackgroundColor))
        )
        let pictureWindow = offscreenWindow(holding: pictureHost, size: NSSize(width: 260, height: 300))
        await settle(pictureHost, seconds: 0.3)
        pictureWindow.setContentSize(pictureHost.fittingSize)
        await settle(pictureHost, seconds: 0.2)
        if let rep = snapshot(pictureHost) {
            do {
                try write(rep, to: request.outputDirectory.appendingPathComponent(file))
                manifest.languageMenu?.image = file
                manifest.renders.append(.init(
                    id: surfaceID,
                    kind: .menu,
                    file: file,
                    page: 1,
                    pageCount: 1,
                    width: Double(rep.size.width),
                    height: Double(rep.size.height),
                    pixelWidth: rep.pixelsWide,
                    pixelHeight: rep.pixelsHigh,
                    suspectBlank: looksBlank(rep),
                    note: menu.note
                ))
            } catch {
                manifest.warnings.append("\(file): \(error)")
            }
        }
        pictureWindow.contentView = nil
    }
}

/// The offscreen window, at the run's scale whatever screen the Mac has.
///
/// Views rasterize their layers at their window's backing scale, and a window
/// that is never ordered in takes that of the main screen: 1 on a Mac whose
/// main display is not Retina (or while its display sleeps), where a 3x
/// snapshot came out as 1x text blown up threefold. Drawing into a bitmap of
/// the run's scale is not enough; the window has to report it too.
final class QARenderWindow: NSWindow {
    var renderScale: CGFloat = 2

    override var backingScaleFactor: CGFloat { renderScale }
}

/// A picture of menu items: checkmark column, title, separators. Leading,
/// trailing and repeated separators are dropped, as AppKit does when it shows
/// a menu.
private struct QARenderMenuPicture: View {
    let items: [QARenderManifest.MenuItem]

    private var visibleItems: [QARenderManifest.MenuItem] {
        var result: [QARenderManifest.MenuItem] = []
        for item in items {
            if item.separator {
                guard let last = result.last, !last.separator else { continue }
            }
            result.append(item)
        }
        while result.last?.separator == true { result.removeLast() }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(visibleItems.enumerated()), id: \.offset) { _, item in
                if item.separator {
                    Divider().padding(.vertical, 4)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(item.checked ? 1 : 0)
                            .accessibilityHidden(true)
                        Text(verbatim: item.title)
                            .font(.system(size: 13))
                            .foregroundStyle(item.enabled ? .primary : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 260, alignment: .leading)
    }
}

/// Refuses every request made through `URLSession.shared` or
/// `CredentialedURLSession.shared` while the renderer runs, and remembers
/// where it would have gone (scheme, host and path; never the query). The QA
/// runtime already blocks production endpoints and collectors; this lists what
/// reached either session anyway. It does not see other sessions built from
/// their own configuration, such as APIClient's, so an empty list is not
/// proof that nothing went out; the process's sockets are
/// (docs/qa/macos-offscreen-renders.md).
final class QARenderRefusingURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var refusedURLs: [String] = []

    static var refused: [String] {
        lock.lock()
        defer { lock.unlock() }
        return refusedURLs
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.query = nil
            components?.fragment = nil
            components?.user = nil
            components?.password = nil
            Self.lock.lock()
            Self.refusedURLs.append(components?.string ?? url.absoluteString)
            Self.lock.unlock()
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

/// v1.58: the cost charts' grey stub for a day with usage and no known
/// cost (`ProviderUsageDays.Day.costIsUnknown`), on strips, from
/// `QARenderSnapshot.costUnknownSample`. The caller sets the charts to Cost.
private struct QACostUnknownDays: View {
    let sample: (rows: [DailyUsage], unknownDays: [String])

    private var claude: String { ProviderKind.claude.rawValue }
    private var accent: Color { PulseTheme.providerColor(claude) }

    var body: some View {
        let card = ProviderCardUsageBuilder.build(
            provider: claude, usage: nil, scanEntries: [], cloudRows: sample.rows, readsCloud: true)
        let chart = card.chart(.cost)
        let days = ProviderUsageDays.fromCloud(
            sample.rows, provider: claude, basis: ProviderCardUsage.tokenBasis,
            todayKey: DayKey.string(from: Date()))
        var archive = DailyUsageArchive()
        archive.mergeCloudDays(sample.rows.map(CloudEntry.init(archiving:)))
        return VStack(alignment: .leading, spacing: 8) {
            // The Mac card's small chart, at the size it has beside the
            // figures, and what it says on hover and to VoiceOver.
            strip {
                VStack(alignment: .trailing, spacing: 6) {
                    ProviderUsageSparkline(days: chart.bars, metric: .cost, accent: accent)
                        .frame(width: 160, height: 28)
                    Text(ProviderCardUsage.chartHelp(chart))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            // The iPhone card's history, the chart the Mac panel draws too,
            // with the later unknown day tapped.
            strip {
                ProviderUsageHistorySection(
                    days: days, accent: accent, showCost: true, initialSelection: sample.unknownDays.first)
            }
            // Trends at about the width it has in the usage panel (its
            // content at the panel's 480 points), not a card's: narrower,
            // its heading wraps beside the range picker, which the panel
            // never shows.
            strip(width: 400) {
                DashboardTrends(archive: archive)
            }
        }
        .padding(12)
        .frame(width: 424, alignment: .leading)
    }

    private func strip<Content: View>(width: CGFloat = 356, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(width: width, alignment: .leading)
            .background(PulseTheme.cardBackground.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// v1.58: what `QARenderSurface.topProjectsStates` draws: the Overview's Top
/// Projects card, built the way `OverviewTab` builds it
/// (`ProjectUsageList.overview`), in each state.
private struct QATopProjectsStates: View {
    private var entries: [CostUsageScanResult.ProjectEntry] {
        QARenderSnapshot.providerPanelKinds.flatMap { QARenderSnapshot.providerPanelProjectsSample($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            card(entries, showsCost: true, masked: false)
            // Hide personal information on: the switch's state for this strip
            // only (the gate in scripts/check_personal_info_mask.py keeps the
            // app's own reads of the switch on its defaults key).
            card(entries, showsCost: true, masked: true)
            card(entries, showsCost: false, masked: true)
            card(entries, showsCost: false, masked: false)
            // A project with no rate, and Claude's folder not allowed (the
            // App Store build): Codex's projects only, and the note.
            card(QARenderSnapshot.projectsNoRateSample(), showsCost: true, masked: false,
                 folderNote: ProjectUsageList.overviewFolderNote(unreadable: [ProviderKind.claude.rawValue]))
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
    }

    private func card(
        _ entries: [CostUsageScanResult.ProjectEntry], showsCost: Bool, masked: Bool, folderNote: String? = nil
    ) -> some View {
        TopProjectsCard(
            list: ProjectUsageList.overview(
                entries, todayKey: DayKey.string(from: Date()), showsCost: showsCost, hidePersonalInfo: masked),
            folderNote: folderNote)
            .frame(width: 356, alignment: .leading)
    }
}

/// v1.58: what `QARenderSurface.panelProjectsStates` draws: the usage
/// panel's Projects card, built the way `ProviderUsagePanelView` builds it
/// (each token once, as a By Provider row opens the panel), in the states
/// the panel renders do not show.
private struct QAPanelProjectsStates: View {
    private var entries: [CostUsageScanResult.ProjectEntry] {
        QARenderSnapshot.providerPanelKinds.flatMap { QARenderSnapshot.providerPanelProjectsSample($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Hide personal information on, for this strip only, as above.
            card(entries, provider: .codex, showsCost: true, masked: true)
            card(entries, provider: .claude, showsCost: true, masked: true)
            card(entries, provider: .claude, showsCost: false, masked: true)
            card(QARenderSnapshot.projectsNoRateSample(), provider: .codex, showsCost: true, masked: false)
            // The App Store build without Claude's log folder: nothing to
            // list, and the note with the way to Settings in its place.
            ProviderProjectsCard(
                list: ProjectUsageList(lines: [], projectCount: 0),
                days: ProjectUsageRanking.windowDays,
                folderNote: ProjectUsageList.folderNote(
                    provider: ProviderKind.claude.rawValue, unreadable: [ProviderKind.claude.rawValue]),
                onOpenSettings: {})
        }
        .frame(width: 388, alignment: .leading)
        .padding(26)
    }

    private func card(
        _ entries: [CostUsageScanResult.ProjectEntry], provider: ProviderKind, showsCost: Bool, masked: Bool
    ) -> some View {
        ProviderProjectsCard(
            list: ProjectUsageList.build(
                entries, provider: provider.rawValue, basis: .eachOnce, todayKey: DayKey.string(from: Date()),
                showsCost: showsCost, hidePersonalInfo: masked),
            days: ProjectUsageRanking.windowDays, folderNote: nil)
    }
}

/// v1.58 (P1-5): what `QARenderSurface.panelSessionsStates` draws: the usage
/// panel's Sessions card, built the way `ProviderUsagePanelView` builds it,
/// in the states the panel renders do not show.
private struct QAPanelSessionsStates: View {
    private var projects: [CostUsageScanResult.ProjectEntry] {
        QARenderSnapshot.providerPanelKinds.flatMap { QARenderSnapshot.providerPanelProjectsSample($0) }
    }

    private var sessions: [(entries: [CostUsageScanResult.SessionEntry], details: [CostUsageScanResult.SessionDetail])] {
        QARenderSnapshot.providerPanelKinds.map { QARenderSnapshot.providerPanelSessionsSample($0) }
    }

    var body: some View {
        let all = sessions
        let entries = all.flatMap(\.entries)
        let details = all.flatMap(\.details)
        let noRate = QARenderSnapshot.sessionsNoRateSample()
        VStack(alignment: .leading, spacing: 12) {
            card(entries, details, projects, provider: .codex, showsCost: true, masked: false, order: .latest)
            // Hide personal information on: the switch's state for this
            // strip only (the gate in scripts/check_personal_info_mask.py
            // keeps the app's own reads of the switch on its defaults key).
            card(entries, details, projects, provider: .claude, showsCost: true, masked: true, order: .cost)
            card(entries, details, projects, provider: .claude, showsCost: false, masked: true, order: .cost)
            card(noRate.entries, noRate.details, QARenderSnapshot.projectsNoRateSample(),
                 provider: .codex, showsCost: true, masked: false, order: .cost)
        }
        .frame(width: 388, alignment: .leading)
        .padding(26)
    }

    private func card(
        _ entries: [CostUsageScanResult.SessionEntry], _ details: [CostUsageScanResult.SessionDetail],
        _ projects: [CostUsageScanResult.ProjectEntry], provider: ProviderKind, showsCost: Bool, masked: Bool,
        order: SessionUsageRanking.Order
    ) -> some View {
        ProviderSessionsCard(
            sessions: entries, details: details, projects: projects, provider: provider.rawValue,
            todayKey: DayKey.string(from: Date()), showsCost: showsCost, hidePersonalInfo: masked,
            initialOrder: order)
    }
}

/// v1.58 (P1-5): what `QARenderSurface.panelSessionsMoreStates` draws.
private struct QAPanelSessionsMoreStates: View {
    var body: some View {
        let kinds = QARenderSnapshot.providerPanelKinds
        let sample = kinds.map { QARenderSnapshot.providerPanelSessionsSample($0) }
        let projects = kinds.flatMap { QARenderSnapshot.providerPanelProjectsSample($0) }
        let edge = QARenderSnapshot.sessionsEdgeSample()
        let today = DayKey.string(from: Date())
        VStack(alignment: .leading, spacing: 12) {
            // Hide personal information on: the switch's state for this
            // strip only, as in QAPanelSessionsStates.
            card(sample.flatMap(\.entries), sample.flatMap(\.details), projects, provider: .codex, today: today,
                 masked: true, shown: SessionUsageList.firstPage + SessionUsageList.pageStep)
            card(edge.entries, edge.details, edge.projects, provider: .codex, today: today, masked: false)
            card(edge.entries, edge.details, edge.projects, provider: .claude, today: today, masked: false)
        }
        .frame(width: 388, alignment: .leading)
        .padding(26)
    }

    private func card(
        _ entries: [CostUsageScanResult.SessionEntry], _ details: [CostUsageScanResult.SessionDetail],
        _ projects: [CostUsageScanResult.ProjectEntry], provider: ProviderKind, today: String, masked: Bool,
        shown: Int = SessionUsageList.firstPage
    ) -> some View {
        ProviderSessionsCard(
            sessions: entries, details: details, projects: projects, provider: provider.rawValue,
            todayKey: today, showsCost: true, hidePersonalInfo: masked, initialShown: shown)
    }
}

/// What `QARenderSurface.antigravityHUDStates` draws.
private struct QAAntigravityHUDStates: View {
    let now: Date

    var body: some View {
        let session = AntigravityHUDTelemetry(
            contextPercent: 42.5, tokensPerTurn: 12_400, cacheExpiresAt: now.addingTimeInterval(252), receivedAt: now)
        let cold = AntigravityHUDTelemetry(
            contextPercent: 87, tokensPerTurn: 3_100, cacheExpiresAt: nil, receivedAt: now)
        VStack(alignment: .leading, spacing: 8) {
            strip { row(.canConnect) }
            strip { row(.connecting) }
            strip { row(.pairing(code: "4821")) }
            strip { row(.failed(.expired)) }
            strip { row(.session(session)) }
            strip { row(.session(cold)) }
            strip {
                VStack(alignment: .leading, spacing: 8) {
                    UsageBar(label: L10n.quotaTier.localized("Claude & GPT (Weekly)"), value: 0.66, color: .green,
                             detail: L10n.watch.percentLeft(66))
                    row(.session(session))
                }
            }
            Divider()
            strip { settings(.notFound) }
            strip { settings(.found) }
            strip { settings(.found, isConnecting: true) }
            strip { settings(.pairing(code: "4821"), isConnecting: true) }
            strip { settings(.paired(running: true)) }
            strip { settings(.paired(running: false)) }
            strip { settings(.paired(running: true), problem: .keychain) }
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
    }

    private func row(_ state: AntigravityHUDCardState) -> some View {
        AntigravityHUDRow(state: state, onConnect: {}, onCancel: {})
    }

    private func settings(
        _ link: AntigravityHUDBridge.Link, problem: AntigravityHUDBridge.Problem? = nil, isConnecting: Bool = false
    ) -> some View {
        AntigravityHUDSettingsRows(
            link: link, problem: problem, isConnecting: isConnecting,
            onConnect: {}, onCancel: {}, onDisconnect: {})
    }

    private func strip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(width: 356, alignment: .leading)
            .background(PulseTheme.cardBackground.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// The rows `QARenderSurface.codexResetCreditsStates` draws, built the way the
/// card builds them (`CodexResetCreditsCardState.resolve`), from fixed
/// readings relative to `now`.
private struct QAResetCreditsStates: View {
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, state in
                strip { CodexResetCreditsRow(state: state, onAllowCodexFolder: {}) }
            }
            // As the card stacks it (`EnhancedProviderCard`): the tier bars at
            // 4 points, then the line 2 points further down. Production's
            // bars say when each resets, which Demo's Weekly bar does not, so
            // this is where the line must not read as a reset time.
            strip {
                VStack(alignment: .leading, spacing: 4) {
                    UsageBar(label: L10n.quotaTier.localized("5h Window"), value: 0.92, color: .green,
                             detail: tierDetail(left: 92, resetsIn: 2 * 3_600 + 10 * 60))
                    UsageBar(label: L10n.quotaTier.localized("Weekly"), value: 0.08, color: .red,
                             detail: tierDetail(left: 8, resetsIn: 3 * 86_400 + 4 * 3_600))
                    CodexResetCreditsRow(state: resolve(nil, demo: true), onAllowCodexFolder: {})
                        .padding(.top, 2)
                }
            }
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
    }

    private func strip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(width: 356, alignment: .leading)
            .background(PulseTheme.cardBackground.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// The card's tier detail (`EnhancedProviderCard.tierDetail`): "92% left ·
    /// Resets in 2h 10m".
    private func tierDetail(left: Int, resetsIn: TimeInterval) -> String {
        let iso = ISO8601DateFormatter().string(from: now.addingTimeInterval(resetsIn))
        let reset = RelativeTime.formatReset(iso).map { " · " + L10n.providers.resetsIn($0) } ?? ""
        return L10n.watch.percentLeft(left) + reset
    }

    private var states: [CodexResetCreditsCardState] {
        let day: TimeInterval = 86_400
        let hour: TimeInterval = 3_600
        return [
            resolve(nil, demo: true),
            resolve(snapshot((1...6).map { Double($0) * day })),
            // Day-and-hour countdowns: four of them do not fit the card in
            // every language, so the row shows as many as fit and "+N".
            resolve(snapshot([
                6 * day + 4 * hour, 13 * day + 2 * hour, 21 * day + 9 * hour,
                29 * day + 16 * hour, 30 * day + hour,
            ])),
            resolve(snapshot([30 * hour, nil])),
            resolve(nil, sandboxedWithoutGrant: true),
        ]
    }

    private func resolve(
        _ snapshot: CodexRateLimitResetCreditsSnapshot?,
        demo: Bool = false,
        sandboxedWithoutGrant: Bool = false
    ) -> CodexResetCreditsCardState {
        CodexResetCreditsCardState.resolve(
            snapshot: snapshot,
            // Without the grant the Codex collector cannot read the sign-in
            // and declines to run; with it, the pass produced data.
            latestOutcome: sandboxedWithoutGrant ? .notReady(.folderAccess) : .producedData,
            isSandboxed: sandboxedWithoutGrant,
            hasCodexFolderAccess: { !sandboxedWithoutGrant },
            isDemoMode: demo,
            now: now
        )
    }

    private func snapshot(_ expiries: [TimeInterval?]) -> CodexRateLimitResetCreditsSnapshot {
        CodexRateLimitResetCreditsSnapshot(
            credits: expiries.enumerated().map { index, expiresIn in
                CodexRateLimitResetCredit(
                    id: "qa-reset-credit-\(index)",
                    resetType: "codex_rate_limits",
                    status: .available,
                    grantedAt: now,
                    expiresAt: expiresIn.map { now.addingTimeInterval($0) },
                    redeemStartedAt: nil,
                    redeemedAt: nil,
                    title: nil,
                    description: nil
                )
            },
            availableCount: expiries.count,
            updatedAt: now
        )
    }
}

/// What `QARenderSurface.setupStates` draws: the card of "Finish setup" and
/// its window's content, given each state a person can meet.
struct QASetupStates: View {
    private typealias Message = MacSetupController.Message
    private typealias Step = MacSetupController.Step

    private static let claude = MacSetupChecklist.Row.claudeLogin(declined: false)
    private static let signedOut = MacSetupChecklist.Row.tools([.codex], .signedOut)

    private static let cards: [(rows: [MacSetupChecklist.Row], step: Step?, message: Message?)] = [
        ([.folderAccess, claude], nil, nil),
        ([.claudeLogin(declined: true), .tools([.codex, .gemini], .noAccess)], nil, nil),
        ([signedOut], nil, .toolsStillSignedOut),
        ([signedOut], .checkingAgain, nil),
        ([claude], .waitingForKeychain, nil),
        ([claude], .readingLogs, nil),
        ([.folderAccess], nil, .folderCancelled),
        ([.folderAccess], nil, .folderWrong),
        ([.folderAccess], nil, .toolFoldersNotSelected),
        ([.folderAccess], nil, .folderFailed),
        ([claude], nil, .folderDone),
        ([claude], nil, .folderNotSaved(["~/.codex"])),
        ([claude], nil, .claudeUnanswered),
        ([claude], nil, .claudeExpired),
        ([claude], nil, .claudeNotFound),
    ]

    private static let windows: [(phase: MacSetupWindowPhase, rows: [MacSetupChecklist.Row], step: Step?, message: Message?)] = [
        (.rows, [.folderAccess, claude], nil, nil),
        (.working, [.folderAccess, claude], .waitingForKeychain, nil),
        (.working, [], .readingLogs, nil),
        (.checking, [], nil, .folderDone),
        (.done, [], nil, .folderDoneEmpty),
        (.done, [], nil, .claudeAllowed),
        (.unchecked, [], nil, .folderDone),
        (.unchecked, [], nil, .claudeAllowed),
        (.answered, [], nil, .folderWrongDirectory("~/.codex/")),
        (.answered, [], nil, .folderNotSaved(["~/.codex"])),
    ]

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.cards.indices, id: \.self) { index in
                    let card = Self.cards[index]
                    MacSetupCard(
                        rows: card.rows, step: card.step, message: card.message, style: .popover, onAction: { _ in })
                        .frame(width: 356)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.windows.indices, id: \.self) { index in
                    let window = Self.windows[index]
                    MacSetupWindowBody(
                        phase: window.phase, rows: window.rows, step: window.step, message: window.message,
                        onAction: { _ in }, onDone: {})
                        .background(PulseTheme.cardBackground.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                // The Claude card's own line, as `ClaudeOutcomeRow` fills it.
                ForEach([CollectorNotReadyReason.keychainApprovalNeeded, .keychainDenied], id: \.self) { reason in
                    CollectorOutcomeRow(
                        outcome: .notReady(reason), providerName: ProviderKind.claude.rawValue, onConnectClaude: {})
                        .frame(width: 332)
                }
                // Settings (A4): the account's badge, and "Last cloud upload" with
                // each reason for having nothing to send.
                HStack(spacing: 8) {
                    ForEach([AccountSyncBadge.synced, .connected, .notSynced], id: \.self) { badge in
                        AccountSyncBadgeView(badge: badge)
                    }
                }
                ForEach(CloudUploadStatus.shownIdleReasons, id: \.self) { reason in
                    CloudUploadLines(
                        status: CloudUploadStatus(lastIdle: reason), now: Date(),
                        onChooseFolder: reason == .folderAccessMissing ? {} : nil)
                        .frame(width: 332)
                }
                LocalScanConsentView(mode: .firstAsk, asksForFolderNext: true)
                    .frame(width: 380, height: 1100)
            }
        }
        .padding(12)
    }
}

/// The reason lines `QARenderSurface.collectorReasons` draws: the card's own
/// row (`CollectorOutcomeRow`) for the reasons told apart since 1.65; and,
/// 1.67, the Gemini card's row that reads Antigravity's limits, in each state.
struct QACollectorReasons: View {
    static let rows: [(kind: ProviderKind, reason: CollectorNotReadyReason)] = [
        (.codex, .folderAccess),
        (.gemini, .notInstalled),
        (.cursor, .needsCookie),
        (.cursor, .noBrowserSession),
        (.codex, .loginExpired),
        (.gemini, .antigravityNotShown),
        (.gemini, .antigravityWaiting),
        (.gemini, .antigravityFailed),
    ]

    private static var limitsRows: [(lastRead: Date?, isReading: Bool, message: String?)] {
        [
            (nil, false, nil),
            (nil, true, nil),
            (nil, false, L10n.antigravityLimits.keychainLocked),
            (Date().addingTimeInterval(-3 * 3600), false, nil),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.rows.indices, id: \.self) { index in
                let row = Self.rows[index]
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.kind.rawValue)
                        .font(.system(size: 12, weight: .semibold))
                    CollectorOutcomeRow(
                        outcome: .notReady(row.reason),
                        providerName: row.kind.rawValue,
                        lastRead: row.reason == .loginExpired ? Date().addingTimeInterval(-12 * 86_400) : nil)
                }
                .padding(10)
                .frame(width: 356, alignment: .leading)
                .background(PulseTheme.cardBackground.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            ForEach(Self.limitsRows.indices, id: \.self) { index in
                let row = Self.limitsRows[index]
                AntigravityLimitsRow(
                    lastRead: row.lastRead, isReading: row.isReading, message: row.message, onRead: {})
                    .padding(10)
                    .frame(width: 356, alignment: .leading)
                    .background(PulseTheme.cardBackground.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
    }
}

/// The sign-in window `QARenderSurface.signInWindowStates` draws, given each
/// phase that has one. `.idle` has none.
private struct QASignInWindowStates: View {
    private let states: [(phase: MacSignInPhase, account: String?)] = [
        (.waiting(.google), nil),
        (.waiting(.apple), nil),
        (.finishing(.google), nil),
        (.signedIn, "someone@example.com"),
        (.signedIn, nil),
        (.failed(L10n.auth.signInFailedGeneric), nil),
    ]

    var body: some View {
        VStack(spacing: 8) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, state in
                MacSignInWindowView(phase: state.phase, account: state.account, onCancel: {}, onClose: {})
                    .background(PulseTheme.cardBackground.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
    }
}

/// The event filter `QARenderSurface.webhookEventFilterStates` draws: the
/// view Settings shows (`WebhookEventFilterDisclosure`), open, given each
/// state a person can meet.
struct QAWebhookEventFilterStates: View {
    /// An example, never a real endpoint.
    static let exampleURL = "https://hooks.example.com/services/demo"
    static let savedFilter = WebhookEventFilter(
        severities: ["Critical", "Warning"], types: ["cost_spike", "device_offline"])

    private var states: [(filter: WebhookEventFilter, status: WebhookEventFilterStatus, isSignedIn: Bool)] {
        [
            // Signed out; Demo mode draws the same (`GeneralSection`).
            (WebhookEventFilter(), .notRead, false),
            (WebhookEventFilter(), .notRead, true),
            (WebhookEventFilter(), .unreadable, true),
            (WebhookEventFilter(), .read, true),
            (Self.savedFilter, .read, true),
            (WebhookEventFilter(severities: ["Critical"], types: ["session_long"]), .read, true),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, state in
                // 356 points: the popover's 380 less Settings' 12-point margins.
                WebhookEventFilterDisclosure(
                    filter: state.filter, status: state.status, isSignedIn: state.isSignedIn,
                    isExpanded: .constant(true))
                    .frame(width: 356, alignment: .leading)
                    .padding(8)
                    .background(PulseTheme.cardBackground.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
    }
}

/// 1.66: what `hide-personal-info-session-notebook` reads, with the switch
/// off (the control) and on: the workbench at its window's width, the first
/// card opened and the sessions marked done shown.
@MainActor
private struct QASessionNotebookPrivacy: View {
    let now: Date
    let store: SessionNotebookStore
    let masked: Bool

    var body: some View {
        SessionWorkbenchBoard(
            workbench: QARenderSnapshot.sessionWorkbenchSample(now: now, hidePersonalInfo: masked),
            store: store,
            onlyWaiting: .constant(false), showAutomated: .constant(false),
            hidePersonalInfo: masked,
            usage: QARenderSnapshot.sessionWorkbenchUsageSample(now: now), showsCost: true, now: now,
            onOpenWindow: {},
            expanded: QARenderSnapshot.sessionWorkbenchExpandedCards,
            openDone: QARenderSnapshot.sessionWorkbenchOpenDone)
            .padding(10)
            .frame(width: 436, alignment: .leading)
    }
}

/// 1.66: what `QARenderSurface.sessionNotebookStates` draws. Its notes stores
/// are in temporary folders: an empty one, and one holding a file whose
/// version is newer than this app's, so the store is read-only.
@MainActor
private struct QASessionNotebookStates: View {
    let now: Date
    private let notes: SessionNotebookStore
    private let readOnly: SessionNotebookStore
    private let privacy: PrivacySettings

    init(now: Date) {
        self.now = now
        notes = Self.store("notes", contents: nil)
        readOnly = Self.store("read-only", contents: Data(#"{"version": 99}"#.utf8))
        // Never the app's own defaults: the switch is turned on below. The
        // suite is nil only for the app's bundle id or the global domain.
        privacy = PrivacySettings(defaults: UserDefaults(suiteName: "qa-session-notebook")!)
        privacy.sessionNotebook = true
    }

    static func store(_ name: String, contents: Data?) -> SessionNotebookStore {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("qa-session-notebook-" + name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let contents {
            try? contents.write(to: folder.appendingPathComponent(SessionNotebookStore.fileName))
        }
        return SessionNotebookStore(directory: folder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            strip(356) { SessionNotebookInviteCard(onTurnOn: {}, onNotNow: {}) }
            strip(356) {
                board(store: notes, masked: false,
                      expanded: QARenderSnapshot.sessionWorkbenchExpandedCards,
                      openDone: QARenderSnapshot.sessionWorkbenchOpenDone)
            }
            // Hide personal information on: the switch's state for this
            // strip only, as in QAPanelSessionsStates.
            strip(356) { board(store: notes, masked: true) }
            // "Waiting for you" on, and nothing waiting.
            strip(356) { board(store: readOnly, masked: false, empty: true) }
            strip(436) { board(store: notes, masked: false) }
            strip(356) { SessionNotebookSettingsRows(privacy: privacy, store: readOnly, mayReadThisMac: false) }
            // 1.68: what the App Store build says without the .claude folder.
            strip(356) {
                MissingPermissionLine(
                    text: L10n.sessions.claudeFolderNeeded, button: L10n.sessions.claudeFolderChoose,
                    action: {}, onNotNow: {})
            }
            // 1.68: notifications macOS never asked about, on Overview and in
            // Settings, and denied ones.
            strip(356) {
                VStack(alignment: .leading, spacing: 14) {
                    MissingPermissionLine(
                        text: L10n.settings.notificationsNotAsked, button: L10n.settings.allowNotifications,
                        action: {}, onNotNow: {})
                    MissingPermissionLine(
                        text: L10n.settings.notificationsNotAsked, color: .orange,
                        button: L10n.settings.allowNotifications, action: {})
                    MissingPermissionLine(
                        text: L10n.settings.notificationsDenied, color: .orange,
                        button: L10n.settings.openNotificationSettings, action: {})
                }
            }
        }
        .padding(12)
    }

    private func board(
        store: SessionNotebookStore, masked: Bool, empty: Bool = false,
        expanded: Set<String> = [], openDone: Set<String> = []
    ) -> some View {
        SessionWorkbenchBoard(
            workbench: empty ? .empty : QARenderSnapshot.sessionWorkbenchSample(now: now, hidePersonalInfo: masked),
            store: store,
            onlyWaiting: .constant(empty), showAutomated: .constant(false),
            hidePersonalInfo: masked,
            usage: QARenderSnapshot.sessionWorkbenchUsageSample(now: now), showsCost: true, now: now,
            onOpenWindow: {}, expanded: expanded, openDone: openDone)
    }

    private func strip<Content: View>(_ width: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(width: width, alignment: .leading)
            .background(PulseTheme.cardBackground.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

#endif
