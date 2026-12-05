import SwiftUI
import CLIPulseCore

/// v1.50 W-C — the disclosure that precedes any read of this Mac.
///
/// WHY A BLOCKING CHOICE, WHEN THE TELEMETRY CARD DELIBERATELY IS NOT
/// ------------------------------------------------------------------
/// `AnonymousTelemetryDisclosureCard` argues, correctly, that a modal on first
/// launch buys consent that is really impatience, and it states its case inline
/// with a switch and gets out of the way. It can afford that because what it
/// discloses is two booleans with no file paths in them.
///
/// This is not that. Behind this screen are: 30 days of session logs (and, if
/// the person allows it, one read of up to a year of older ones), the
/// absolute paths and project folders derived from them, calls to OpenAI and
/// Anthropic using credentials another program stored on this Mac, a rewrite of
/// that program's credential file when a token needs renewing, and a cross-app
/// Keychain read. Those start the moment collection starts, so there is no
/// "alongside" to put the disclosure in — either it comes first or it comes too
/// late. On 2026-08-24 it came too late: a fresh install rotated its owner's
/// OpenAI credentials 1.5 s after the onboarding wizard's step-0 close button,
/// with the wizard's own privacy card never shown.
///
/// The two buttons carry equal weight on purpose. "Start local scan" is tinted
/// because it is the path most people want, but "Not now" is a real button next
/// to it, not a link underneath — and it is sticky. `LocalCollectionPolicy`
/// refuses to let a later sign-in quietly overturn it.
///
/// This screen is the second line, not the first. The gate that actually stops
/// the reads lives at the top of `refreshLocal`, so a bug that skipped this view
/// entirely would still collect nothing.
///
/// v1.55 — DISCLOSURE v2
/// ---------------------
/// v1 said "Session logs, last 30 days" while the one-time usage-history backfill
/// read up to a year. v2 says both, and makes the part beyond 30 days its own
/// answer, so the screen has two shapes:
///
///   * `.firstAsk` — no answer about the scan itself is on file, or a
///     signed-in "Not now" asked to choose again. Three answers: everything
///     ("Start local scan"), the 30-day scan alone, or nothing. Shown to a
///     local-mode Mac with nothing on file, including one that was read before
///     (a signed-in user who answered only the older-logs question and then
///     signed out), and to a signed-in Mac through "Choose again…", which gets
///     its own caption (`LocalScanQuestion.caption(isAuthenticated:)`).
///   * `.olderLogs` — the routine scan is already running (a v1 yes, or a
///     signed-in account) and the older logs have no answer. Two answers, and
///     both keep the 30-day scan: refusing v2 is not taking back v1. There is
///     no "Not now" here because it would mean something much bigger than the
///     question being asked. Switching the scan off stays where it was: the
///     Settings switch in local mode, and signing out for a signed-in user,
///     who has no scan switch (1.50: the account implies the scan). Only the
///     older-logs answer is stored from this screen; see
///     `LocalCollectionPolicy.answering(_:to:consent:consentV2:)`.
///
/// `.firstAsk` is also what "Choose again…" in Settings › Privacy reopens for a
/// signed-in Mac whose answer is "Not now" (`AppState.chooseLocalScanAgain`).
///
/// Both shapes carry the whole disclosure, not only the new line: the signed-in
/// users who see `.olderLogs` were let through on the strength of their account
/// in 1.50 and have never been shown what the scan reads.
struct LocalScanConsentView: View {
    typealias Mode = LocalScanQuestion

    @EnvironmentObject var state: AppState
    var mode: Mode = .firstAsk
    /// 1.65 (A3): whether the files row says that a folder is asked for next.
    /// nil: worked out from this Mac's saved grants. The QA build is not
    /// sandboxed and sets it, to draw the sentence.
    var asksForFolderNext: Bool?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    row(
                        icon: "doc.text.magnifyingglass",
                        title: L10n.localScanConsent.filesTitle,
                        detail: L10n.localScanConsent.filesDetail,
                        next: folderComesNext ? L10n.localScanConsent.filesFolderNext : nil
                    )
                    row(
                        icon: "function",
                        title: L10n.localScanConsent.derivedTitle,
                        detail: L10n.localScanConsent.derivedDetail
                    )
                    row(
                        icon: "network",
                        title: L10n.localScanConsent.networkTitle,
                        detail: L10n.localScanConsent.networkDetail
                    )
                    row(
                        icon: "key",
                        title: L10n.localScanConsent.keychainTitle,
                        detail: L10n.localScanConsent.keychainDetail
                    )
                    row(
                        icon: "chart.bar.doc.horizontal",
                        title: L10n.localScanConsent.telemetryTitle,
                        detail: L10n.localScanConsent.telemetryDetail
                    )
                    // v1.55: the first ask is the answer the Companion CLI
                    // 1.30.0 and earlier ignores; say so while one answers here.
                    if mode == .firstAsk {
                        CompanionNotCoveredNote(installer: state.helperInstaller, fontSize: 11)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 8)
            }

            Divider()

            VStack(spacing: 8) {
                switch mode {
                case .firstAsk:
                    firstAskButtons
                case .olderLogs:
                    olderLogsButtons
                }

                // Signed in, the first ask is the one "Choose again…" reopened,
                // and its caption says what Settings can and cannot change then.
                Text(mode.caption(isAuthenticated: state.isAuthenticated))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The three answers stack instead of sharing a row: three large buttons do
    /// not fit 380 points in Spanish or Japanese, and a row that wraps would
    /// break the equal weight the two original buttons were given on purpose.
    /// "Not now" stays a full button, the same size as the other two.
    ///
    /// 1.50 gave "Start local scan" the Return key. It no longer has it: the
    /// button now includes the read of up to a year of older logs, and
    /// Return should not be the way someone agrees to that — on either screen.
    private var firstAskButtons: some View {
        VStack(spacing: 6) {
            Button {
                // The answers are state, not a one-shot: flipping them is what
                // lets the next refresh through. `answerLocalScanDisclosure`
                // kicks one off only so the answer produces a visible result
                // instead of a wait for the next tick.
                state.answerLocalScanDisclosure(.scanWithHistory, to: .firstAsk)
            } label: {
                Text(L10n.localScanConsent.start).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                state.answerLocalScanDisclosure(.last30DaysOnly, to: .firstAsk)
            } label: {
                Text(L10n.localScanConsent.lastThirtyDaysOnly).frame(maxWidth: .infinity)
            }

            Button {
                state.answerLocalScanDisclosure(.notNow, to: .firstAsk)
            } label: {
                Text(L10n.localScanConsent.notNow).frame(maxWidth: .infinity)
            }
        }
        .controlSize(.large)
    }

    /// Stacked like the first ask, for the same reason: side by side, the two
    /// labels are cut off in Spanish. No default action, as on the first ask.
    private var olderLogsButtons: some View {
        VStack(spacing: 6) {
            Button {
                state.answerLocalScanDisclosure(.scanWithHistory, to: .olderLogs)
            } label: {
                Text(L10n.localScanConsent.includeHistory).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                state.answerLocalScanDisclosure(.last30DaysOnly, to: .olderLogs)
            } label: {
                Text(L10n.localScanConsent.lastThirtyDaysOnly).frame(maxWidth: .infinity)
            }
        }
        .controlSize(.large)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(mode == .firstAsk
                 ? L10n.localScanConsent.title
                 : L10n.localScanConsent.v2Title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(mode == .firstAsk
                 ? L10n.localScanConsent.subtitle
                 : L10n.localScanConsent.v2Subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// On the first ask only: the other screen is shown while a scan already
    /// runs. Looks the saved grants up and opens none.
    private var folderComesNext: Bool {
        mode == .firstAsk && (asksForFolderNext
            ?? CostUsageScanner.lacksEveryLogFolder(CostUsageScanner.logProvidersWithoutFolderAccess()))
    }

    private func row(icon: String, title: String, detail: String, next: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(PulseTheme.accent)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let next {
                    Text(next)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Shown on Overview after "Not now", so the answer stays visible and reversible
/// without re-presenting the sheet somebody already dismissed. Re-showing a
/// consent prompt to a person who said no is how a prompt becomes a nag, and how
/// people learn to click the tinted button without reading.
///
/// 1.65: signed in as well, and in Settings (`AppState.showsLocalScanDeclined`).
/// Signed in, it says that this did not change the answer: "nothing to show" is
/// not true of an account with data from another Mac. And its button reopens
/// the question, as "Choose again…" in Settings › Privacy does, since a
/// signed-in Mac has no scan switch to turn the scan off with afterwards.
struct LocalScanDeclinedCard: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject private var authState: AuthState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(L10n.localScanConsent.declinedTitle)
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
            }
            Text(authState.isAuthenticated
                 ? L10n.localScanConsent.settingsDeclinedDetail
                 : L10n.localScanConsent.declinedBody)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CompanionNotCoveredNote(installer: state.helperInstaller)
            if authState.isAuthenticated {
                Button(L10n.localScanConsent.chooseAgain) {
                    state.chooseLocalScanAgain()
                }
                .controlSize(.small)
            } else {
                Button(L10n.localScanConsent.start) {
                    // Turns the 30-day scan back on and leaves the older-logs
                    // answer as it was, instead of a card this small deciding a
                    // year of reads. Unanswered, the popover asks about them next
                    // with the whole disclosure in view (`.olderLogs`). An earlier
                    // answer stands: a no keeps it to 30 days, and a yes given
                    // before the scan was turned off lets the one-time read resume
                    // — the yes that "Start local scan" meant on the first ask.
                    state.localScanConsent = .granted
                    state.requestRefresh()
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.08))
        )
    }
}

/// v1.55 — what CLI Pulse's answers do not reach. Companion CLI 1.30.0 and
/// earlier read neither the local-scan answer, the account nor the Privacy
/// switches: while installed and paired, it collects every 2 minutes and
/// uploads to the account it was paired with. Shown under the answer (the first
/// ask, Overview's declined card, Settings › Privacy) and under the Claude
/// keychain switches, only while such a Companion answers on this Mac
/// (`HelperInstaller.companionIgnoringAnswerVersion`, decided by
/// `CompanionAnswerCoverage`), so a Mac without one reads nothing extra.
///
/// Observes the installer itself: `AppState` does not republish its changes.
struct CompanionNotCoveredNote: View {
    enum Subject {
        /// The local-scan answer and signing out.
        case answer
        /// Strict privacy mode and "Skip Claude Code keychain access".
        case switches
    }

    @ObservedObject var installer: HelperInstaller
    var subject: Subject = .answer
    var fontSize: CGFloat = 10

    var body: some View {
        if let version = installer.companionIgnoringAnswerVersion {
            let label = CompanionAnswerCoverage.versionLabel(version)
            HStack(alignment: .top, spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: fontSize))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(subject == .answer
                     ? L10n.localScanConsent.companionNotCovered(label)
                     : L10n.settings.companionIgnoresSwitches(label))
                    .font(.system(size: fontSize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
