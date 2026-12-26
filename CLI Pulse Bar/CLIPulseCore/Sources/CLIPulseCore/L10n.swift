import Foundation

/// Type-safe localization helper for CLIPulseCore.
///
/// Usage:
///     Text(L10n.tab.overview)
///     Text(L10n.dashboard.updated(timeAgo))
///
public enum L10n {
    /// Fallback bundle when the runtime override is `nil` (system default).
    private static let bundle: Bundle = {
        #if SWIFT_PACKAGE
        return .module
        #else
        return Bundle(for: BundleToken.self)
        #endif
    }()

    /// iter22: route through `LocaleOverrideStore` so the in-app
    /// language switcher (footer button on macOS) can swap the
    /// `.lproj` bundle at runtime. When `override == nil` the store
    /// returns the same default bundle, preserving prior behavior.
    ///
    /// Arguments format without a locale, on purpose. A locale would group
    /// every `%d` as well as `%f` ("status -25,308", "max 5,779 rpm",
    /// "expected 12.345.678"), and an OSStatus or a byte count that is grepped
    /// for must read as the number. A decimal the reader sees is formatted by
    /// its accessor with `DisplayFormat.decimal` and reaches the value as `%@`.
    private static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = displayFormat(key)
        return args.isEmpty ? format : String(format: format, arguments: args)
    }

    /// `tr` with a choice of language: the active locale, or English regardless of
    /// it. English is for text that is logged — a translated log line cannot be
    /// grepped for. Falls back to the active locale if the English table is missing.
    private static func tr(_ key: String, english: Bool, _ args: CVarArg...) -> String {
        let format: String
        if english, let en = LocaleOverrideStore.englishBundle {
            // Logged text keeps the catalogue's plain spaces: it is grepped, not laid out.
            format = NSLocalizedString(key, bundle: en, comment: "")
        } else {
            format = displayFormat(key)
        }
        return args.isEmpty ? format : String(format: format, arguments: args)
    }

    /// The catalogue text for `key` as it should be laid out on screen.
    ///
    /// Internal so `CompositionGrammarTests` can sweep every key in every locale
    /// through the path the accessors use.
    static func displayFormat(_ key: String) -> String {
        keepingBrandUnbroken(resolve(key))
    }

    /// "CLI Pulse" is one name, but SwiftUI may break a line at the space inside
    /// it. In Chinese and Japanese the brand is often the only space for a whole
    /// line, so the break lands there: "…登录同一 CLI" / "Pulse 账户。" on the
    /// iPhone Settings footer. Swapping in U+00A0 at lookup covers all ~86 values
    /// per locale at once, and keeps the invisible character out of the `.strings`
    /// files, where reviewers cannot see it and the next translator would not
    /// type it. Applied to the format before arguments go in, so user data that
    /// happens to contain the words (a device named "CLI Pulse Helper") is left alone.
    ///
    /// Runs on every lookup, inside SwiftUI body evaluation on every platform, and
    /// more than 1,500 of each catalogue's ~1,600 values have no brand in them. Those
    /// return as they came after one search, without building a replaced copy; the
    /// replacement starts at the first match, which is where the search stopped.
    static func keepingBrandUnbroken(_ text: String) -> String {
        guard let first = text.range(of: "CLI Pulse") else { return text }
        return text.replacingOccurrences(
            of: "CLI Pulse", with: "CLI\u{00A0}Pulse", range: first.lowerBound..<text.endIndex)
    }

    /// "Notifications and Accessibility" / "通知和辅助功能" / "通知、アクセシビリティ".
    /// ListFormatter in the language the catalogue is being read in, not the
    /// system's, so the list matches the sentence around it.
    static func joinedList(_ names: [String]) -> String {
        let formatter = ListFormatter()
        if let localization = LocaleOverrideStore.resolvedLocalization {
            formatter.locale = Locale(identifier: localization)
        }
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    /// Looks a key up in the active locale, falling back to **English
    /// copy** when that locale does not carry it.
    ///
    /// `NSLocalizedString` takes no `value:` here, so a missing key makes
    /// it echo the key back — which is how es/ko users came to see raw
    /// dotted identifiers such as `onboarding_wizard.step_progress` on the
    /// first-run screen. CFBundle does not fall back per-key: it picks one
    /// `.lproj` and a key absent from it is simply absent. This restores
    /// the fallback for every locale at once, so an untranslated string
    /// degrades to English instead of to debug output.
    ///
    /// Deliberately keyed off `format == key`: that is precisely
    /// `NSLocalizedString`'s "not found" signal, and no shipped value is
    /// ever equal to its own dotted key.
    ///
    /// Internal rather than private so `L10nFallbackTests` can sweep every
    /// key in every locale through the real production path.
    static func resolve(_ key: String) -> String {
        resolve(key, active: LocaleOverrideStore.shared.bundle, english: LocaleOverrideStore.englishBundle)
    }

    /// The lookup itself, with the two catalogues passed in so a test can exercise
    /// the fallback on a key it controls. The shipped catalogues are at parity, so no
    /// real key reaches the fallback branch any more.
    static func resolve(_ key: String, active activeBundle: Bundle, english: Bundle?) -> String {
        let format = NSLocalizedString(key, bundle: activeBundle, comment: "")
        guard format == key else { return format }
        guard let english, english !== activeBundle else {
            return format
        }
        return NSLocalizedString(key, bundle: english, comment: "")
    }

    /// Small all-caps captions (heatmap tiles, dashboard stats) are a Latin-script
    /// style. `uppercased()` on a Chinese caption changes only the Latin loanwords
    /// inside it, so "Token 總數" came out "TOKEN 總數". Scripts without case keep
    /// the catalogue's own text.
    public static func captionCase(_ text: String) -> String {
        let localization = LocaleOverrideStore.resolvedLocalization
        switch localization {
        case "ja", "ko", "zh-Hans", "zh-Hant":
            return text
        default:
            return text.uppercased(with: localization.map { Locale(identifier: $0) })
        }
    }

    /// A catalogue phrase standing on its own, where a sentence starts. Some
    /// keys are lowercase because they are also spliced into the middle of a
    /// sentence ("updated just now" in the pet's VoiceOver summary); shown
    /// alone they take a capital, in the reader's language. Scripts without
    /// case come back unchanged.
    public static func sentenceStart(_ text: String) -> String {
        guard let first = text.first else { return text }
        let locale = LocaleOverrideStore.resolvedLocalization.map { Locale(identifier: $0) }
        return String(first).uppercased(with: locale) + text.dropFirst()
    }

    // MARK: - Tabs

    public enum tab {
        public static var overview: String { tr("tab.overview") }
        public static var machine: String { tr("tab.machine") }
        public static var providers: String { tr("tab.providers") }
        public static var sessions: String { tr("tab.sessions") }
        public static var alerts: String { tr("tab.alerts") }
        public static var pet: String { tr("tab.pet") }
        public static var settings: String { tr("tab.settings") }
    }

    // MARK: - Pet (Pulse Cat, v1.42)

    public enum pet {
        public static var title: String { tr("pet.title") }
        public static var subtitle: String { tr("pet.subtitle") }
        public static var enable: String { tr("pet.enable") }
        public static var enabledToggle: String { tr("pet.enabled_toggle") }
        public static var disabledBody: String { tr("pet.disabled_body") }
        public static var sampleBadge: String { tr("pet.sample_badge") }
        public static var eggTitle: String { tr("pet.egg_title") }
        public static var eggBody: String { tr("pet.egg_body") }
        public static func eggProgress(_ active: String, _ needed: String) -> String { tr("pet.egg_progress", active, needed) }
        public static var hatchReady: String { tr("pet.hatch_ready") }
        public static var hatchButton: String { tr("pet.hatch_button") }
        public static var ownedThisWeek: String { tr("pet.owned_this_week") }
        public static var nameItTitle: String { tr("pet.name_it_title") }
        public static var namePlaceholder: String { tr("pet.name_placeholder") }
        public static var cattery: String { tr("pet.cattery") }
        public static func catteryCount(_ owned: String, _ total: String) -> String { tr("pet.cattery_count", owned, total) }
        public static var usageDiet: String { tr("pet.usage_diet") }
        public static var switchCompanion: String { tr("pet.switch_companion") }
        public static var whyHatched: String { tr("pet.why_hatched") }
        public static var locked: String { tr("pet.locked") }
        public static var comingSoon: String { tr("pet.coming_soon") }
        public static func ownedOn(_ date: String) -> String { tr("pet.owned_on", date) }
        // Vitals
        public static var energy: String { tr("pet.energy") }
        public static var hunger: String { tr("pet.hunger") }
        public static var mood: String { tr("pet.mood") }
        public static var vitalSleeping: String { tr("pet.vital_sleeping") }
        public static var vitalIdle: String { tr("pet.vital_idle") }
        public static var vitalWorking: String { tr("pet.vital_working") }
        public static var vitalSprint: String { tr("pet.vital_sprint") }
        public static var moodContent: String { tr("pet.mood_content") }
        public static var moodWatchful: String { tr("pet.mood_watchful") }
        public static var moodWindy: String { tr("pet.mood_windy") }
        public static var confLive: String { tr("pet.conf_live") }
        public static func confStale(_ ago: String) -> String { tr("pet.conf_stale", ago) }
        public static var confUnavailable: String { tr("pet.conf_unavailable") }
        public static var copySummary: String { tr("pet.copy_summary") }
        public static var companionToggle: String { tr("pet.companion_toggle") }
        public static var companionClickThrough: String { tr("pet.companion_clickthrough") }
        public static var companionClickThroughHint: String { tr("pet.companion_clickthrough_hint") }
        // Family + form display names
        public static var familyAnthropic: String { tr("pet.family_anthropic") }
        public static var familyOpenAI: String { tr("pet.family_openai") }
        public static var familyGoogle: String { tr("pet.family_google") }
        public static var familyOther: String { tr("pet.family_other") }
        public static func formName(_ form: PetForm) -> String { tr("pet.form_\(form.rawValue)") }
        public static func catteryActiveA11y(_ a0: String) -> String { tr("pet.cattery_active_a11y", a0) }
    }

    // MARK: - Machine (System Monitor)

    public enum machine {
        public static var subtitle: String { tr("machine.subtitle") }
        public static var deviceHealth: String { tr("machine.device_health") }
        public static var cpu: String { tr("machine.cpu") }
        public static var memory: String { tr("machine.memory") }
        public static var power: String { tr("machine.power") }
        public static var cpuTemp: String { tr("machine.cpu_temp") }
        public static var gpuTemp: String { tr("machine.gpu_temp") }
        public static var fan: String { tr("machine.fan") }
        public static var battery: String { tr("machine.battery") }
        public static var charge: String { tr("machine.charge") }
        public static var health: String { tr("machine.health") }
        public static var adapter: String { tr("machine.adapter") }
        public static var batteryTemp: String { tr("machine.battery_temp") }
        public static func cyclesFmt(_ n: String) -> String { tr("machine.cycles_fmt", n) }
        public static var topProcesses: String { tr("machine.top_processes") }
        /// VoiceOver name of the CPU / Memory segmented picker beside "Top
        /// Processes"; the picker is `.labelsHidden()`, so it is never shown.
        public static var sortBy: String { tr("machine.sort_by") }
        public static var noProcesses: String { tr("machine.no_processes") }
        public static var helperUnavailable: String { tr("machine.helper_unavailable") }
        /// v1.44: the helper answered but does not implement
        /// `get_machine_snapshot` — the bundled helper's method surface is
        /// session control only. Reachability is fine, so the old
        /// "helper not running" text was simply untrue.
        public static var helperLacksMachineHealth: String { tr("machine.helper_lacks_machine_health") }
        public static var helperUnauthenticated: String { tr("machine.helper_unauthenticated") }
        public static var noSensorsDevid: String { tr("machine.no_sensors_devid") }
        public static var masAffordance: String { tr("machine.mas_affordance") }
        public static var thermalNominal: String { tr("machine.thermal_nominal") }
        public static var thermalFair: String { tr("machine.thermal_fair") }
        public static var thermalSerious: String { tr("machine.thermal_serious") }
        public static var thermalCritical: String { tr("machine.thermal_critical") }
        public static var stateCharging: String { tr("machine.state_charging") }
        public static var stateDischarging: String { tr("machine.state_discharging") }
        public static var stateCharged: String { tr("machine.state_charged") }
        // Machine controls M1 (kill_process).
        public static var endProcess: String { tr("machine.end_process") }
        public static var killConfirmTitle: String { tr("machine.kill_confirm_title") }
        public static func killConfirmMessage(_ name: String, _ pid: String) -> String {
            tr("machine.kill_confirm_message", name, pid)
        }
        public static var killConfirmButton: String { tr("machine.kill_confirm_button") }
        public static var killErrProtected: String { tr("machine.kill_err_protected") }
        public static var killErrNotPermitted: String { tr("machine.kill_err_not_permitted") }
        public static var killErrNotFound: String { tr("machine.kill_err_not_found") }
        public static var killErrRateLimited: String { tr("machine.kill_err_rate_limited") }
        public static var killErrNotConfirmed: String { tr("machine.kill_err_not_confirmed") }
        public static var killErrGeneric: String { tr("machine.kill_err_generic") }
        public static var controlsToggle: String { tr("machine.controls_toggle") }
        public static var controlsHint: String { tr("machine.controls_hint") }
        // Remote machine control (v1.41 "Mobile Machine").
        public static var remoteControlToggle: String { tr("machine.remote_control_toggle") }
        public static var remoteControlHint: String { tr("machine.remote_control_hint") }
        // Machine controls v1.38.1 (Suspend/Resume).
        public static var suspend: String { tr("machine.suspend") }
        public static var resume: String { tr("machine.resume") }
        public static var pausedBadge: String { tr("machine.paused_badge") }
        public static var suspendConfirmTitle: String { tr("machine.suspend_confirm_title") }
        public static func suspendConfirmMessage(_ name: String, _ pid: String) -> String {
            tr("machine.suspend_confirm_message", name, pid)
        }
        public static var suspendConfirmButton: String { tr("machine.suspend_confirm_button") }
        public static var suspendErrProtected: String { tr("machine.suspend_err_protected") }
        public static var suspendErrNotPermitted: String { tr("machine.suspend_err_not_permitted") }
        public static var suspendErrNotFound: String { tr("machine.suspend_err_not_found") }
        public static var suspendErrRateLimited: String { tr("machine.suspend_err_rate_limited") }
        public static var suspendErrGeneric: String { tr("machine.suspend_err_generic") }
        // Process-list usability v1.38.1 (B2 — sort/expand).
        public static func showMore(_ n: String) -> String { tr("machine.show_more", n) }
        public static var showLess: String { tr("machine.show_less") }
        // Fan control (M3, boost-only — DEVID + root daemon).
        public static var fanControl: String { tr("machine.fan_control") }
        public static var fanBoosting: String { tr("machine.fan_boosting") }
        public static var fanAuto: String { tr("machine.fan_auto") }
        public static var fanCool: String { tr("machine.fan_cool") }
        public static var fanFull: String { tr("machine.fan_full") }
        public static var fanHint: String { tr("machine.fan_hint") }
        public static var fanConfirmTitle: String { tr("machine.fan_confirm_title") }
        public static var fanConfirmMessage: String { tr("machine.fan_confirm_message") }
        public static var fanConfirmButton: String { tr("machine.fan_confirm_button") }
        public static var fanErrGeneric: String { tr("machine.fan_err_generic") }
        public static var fanInstall: String { tr("machine.fan_install") }
        public static var fanInstallPrompt: String { tr("machine.fan_install_prompt") }
        public static var fanApprove: String { tr("machine.fan_approve") }
        public static var fanApprovePrompt: String { tr("machine.fan_approve_prompt") }
        // System metrics + Low Power Mode (v1.39).
        public static var system: String { tr("machine.system") }
        public static var uptime: String { tr("machine.uptime") }
        public static var load: String { tr("machine.load") }
        public static var memPressure: String { tr("machine.mem_pressure") }
        public static var disk: String { tr("machine.disk") }
        public static var swap: String { tr("machine.swap") }
        public static func freeOf(_ total: String) -> String { tr("machine.of_fmt", total) }
        public static var pressureNormal: String { tr("machine.pressure_normal") }
        public static var pressureElevated: String { tr("machine.pressure_elevated") }
        public static var pressureHigh: String { tr("machine.pressure_high") }
        public static var lowPower: String { tr("machine.low_power") }
        public static var on: String { tr("machine.on") }
        public static var off: String { tr("machine.off") }
        // v1.41 Mobile Machine (iOS read-only view).
        public static var fanBoost: String { tr("machine.fan_boost") }
        public static func lastUpdated(_ ago: String) -> String { tr("machine.last_updated_fmt", ago) }
        // v1.41 Mobile Machine (iOS remote controls, PR-6).
        public static var remoteControls: String { tr("machine.remote_controls") }
        public static var fanTarget: String { tr("machine.fan_target") }
        public static var auto: String { tr("machine.auto") }
        public static var holdDuration: String { tr("machine.hold_duration") }
        public static var applyBoost: String { tr("machine.apply_boost") }
        public static var revertAuto: String { tr("machine.revert_auto") }
        public static var boostConfirmTitle: String { tr("machine.boost_confirm_title") }
        public static func boostConfirmBody(_ name: String) -> String { tr("machine.boost_confirm_body_fmt", name) }
        public static var boostConfirmButton: String { tr("machine.boost_confirm_button") }
        public static var requesting: String { tr("machine.requesting") }
        public static func minutes(_ n: Int) -> String { tr("machine.min_fmt", String(n)) }
        // v1.42 Keep Awake (Mac card + iOS remote toggle).
        public static func hours(_ n: Int) -> String { tr("machine.hours_fmt", String(n)) }
        public static var keepAwake: String { tr("machine.keep_awake") }
        public static var keepAwakeHint: String { tr("machine.keep_awake_hint") }
        public static var keepAwakeOn: String { tr("machine.keep_awake_on") }
        public static var keepAwakeIndefinite: String { tr("machine.keep_awake_indefinite") }
        public static var keepAwakeLid: String { tr("machine.keep_awake_lid") }
        public static func keepAwakeEndsIn(_ span: String) -> String { tr("machine.keep_awake_ends_in_fmt", span) }
        public static var commandFailed: String { tr("machine.command_failed") }
        public static var noReadings: String { tr("machine.no_readings") }
        public static func fanMaxRpm(_ a0: Int) -> String { tr("machine.fan_max_rpm_fmt", a0) }
        public static func uptimeDaysHours(_ a0: Int, _ a1: Int) -> String { tr("machine.uptime_days_hours_fmt", a0, a1) }
        public static func uptimeHoursMinutes(_ a0: Int, _ a1: Int) -> String { tr("machine.uptime_hours_minutes_fmt", a0, a1) }
        public static func uptimeMinutes(_ a0: Int) -> String { tr("machine.uptime_minutes_fmt", a0) }
        public static func fanMax(_ a0: Int) -> String { tr("machine.fan_max_fmt", a0) }
    }

    // MARK: - Dashboard

    public enum dashboard {
        public static var title: String { tr("dashboard.title") }
        public static func updated(_ time: String) -> String { tr("dashboard.updated", time) }
        public static var serverOnline: String { tr("dashboard.server_online") }
        public static var serverOffline: String { tr("dashboard.server_offline") }
        public static var noData: String { tr("dashboard.no_data") }
        public static var connectHelper: String { tr("dashboard.connect_helper") }
        // iter17: dedicated empty-state copy for unauthenticated
        // local mode. iter18 moved this content into a richer
        // `LocalModeGuideCard` (see `localModeGuide` enum below) that
        // shows on Overview regardless of whether data is present.
        // These two keys are kept (still localised) but no longer
        // referenced from view code — preserved as a fallback string
        // pool for any future caller and to avoid orphaning .strings
        // entries already shipped on dev builds.
        public static var localModeReadyTitle: String { tr("dashboard.local_mode_ready_title") }
        public static var localModeReadyBody: String { tr("dashboard.local_mode_ready_body") }
        public static var usageToday: String { tr("dashboard.usage_today") }
        public static var costToday: String { tr("dashboard.cost_today") }
        public static var estCost: String { tr("dashboard.est_cost") }
        public static var requests: String { tr("dashboard.requests") }
        public static var activeSessions: String { tr("dashboard.active_sessions") }
        public static var onlineDevices: String { tr("dashboard.online_devices") }
        public static var unresolvedAlerts: String { tr("dashboard.unresolved_alerts") }
        public static var costSummary: String { tr("dashboard.cost_summary") }
        public static var today: String { tr("dashboard.today") }
        public static var thirtyDayEst: String { tr("dashboard.30day_est") }
        public static var providerUsage: String { tr("dashboard.provider_usage") }
        public static var topProjects: String { tr("dashboard.top_projects") }
        public static var riskSignals: String { tr("dashboard.risk_signals") }
        public static var activity: String { tr("dashboard.activity") }
        /// The iPhone Overview's hourly bar chart. Not `activity`: the heatmap
        /// card right above it is titled that, and macOS and the Watch keep
        /// `activity` for their only activity section.
        public static var hourlyActivity: String { tr("dashboard.hourly_activity") }
        public static var quickStats: String { tr("dashboard.quick_stats") }
        public static var monitor: String { tr("dashboard.monitor") }
        public static var manage: String { tr("dashboard.manage") }
        public static var noUnresolvedAlerts: String { tr("dashboard.no_unresolved_alerts") }
        public static var exportCostReport: String { tr("dashboard.export_cost_report") }
        /// First line of the cost report CSV (`ExportService.exportCostReportCSV`).
        /// Not `pdf.title`: that says "Monthly Report", and this file is not one.
        public static var costReportTitle: String { tr("dashboard.cost_report_title") }
        /// The label cell of the cost report CSV's "Generated,<ISO timestamp>"
        /// row. Not `pdf.generated`: that is "Generated: %@", one string, and
        /// the CSV keeps the timestamp in a cell of its own, as it always had.
        public static var costReportGenerated: String { tr("dashboard.cost_report_generated") }
        public static var exportSessions: String { tr("dashboard.export_sessions") }
        public static var exportProviders: String { tr("dashboard.export_providers") }
        public static var exportPdf: String { tr("dashboard.export_pdf") }
        public static var export: String { tr("dashboard.export") }
        public static var subscriptions: String { tr("dashboard.subscriptions") }
        public static var subscriptionUtilization: String { tr("dashboard.subscription_utilization") }
        public static var totalMonthly: String { tr("dashboard.total_monthly") }
        public static var noEnabledWithData: String { tr("dashboard.no_enabled_with_data") }
        public static func utilizedPercent(_ a0: Double) -> String {
            tr("dashboard.utilized_percent", DisplayFormat.decimal(a0, fractionDigits: 0))
        }
        public static func valueMultiplier(_ a0: String) -> String { tr("dashboard.value_multiplier", a0) }
        public static var apiEquivalent30d: String { tr("dashboard.api_equivalent_30d") }
        public static var allInMonthlyEst: String { tr("dashboard.all_in_monthly_est") }
        public static var allInMonthlyHelp: String { tr("dashboard.all_in_monthly_help") }
        /// The only risk-signal row anything raises (`DashboardRiskSignals`).
        /// `risk_signals` is display text shown verbatim, so it is resolved
        /// when the signal is made.
        public static var noAiToolsDetected: String { tr("dashboard.no_ai_tools_detected") }
    }

    // MARK: - Usage Dashboard (v1.40)

    public enum usageDashboard {
        public static var title: String { tr("usage_dashboard.title") }
        public static var open: String { tr("usage_dashboard.open") }
        public static var scope: String { tr("usage_dashboard.scope") }
        public static var empty: String { tr("usage_dashboard.empty") }
        /// The iPhone's captions. Its archive is the usage synced to the account
        /// (`AppState.refreshUsageArchive`), not a local scan, so `scope` and
        /// `empty`, which describe the Mac's local Claude + Codex history, were
        /// not true there.
        public static var scopeSynced: String { tr("usage_dashboard.scope_synced") }
        public static var emptySynced: String { tr("usage_dashboard.empty_synced") }
        // Stat tiles
        public static var totalTokens: String { tr("usage_dashboard.total_tokens") }
        public static var totalCostEstimate: String { tr("usage_dashboard.total_cost_est") }
        public static var costDisclaimer: String { tr("usage_dashboard.cost_disclaimer") }
        public static var activeDays: String { tr("usage_dashboard.active_days") }
        public static var currentStreak: String { tr("usage_dashboard.current_streak") }
        public static var longestStreak: String { tr("usage_dashboard.longest_streak") }
        public static var peakDay: String { tr("usage_dashboard.peak_day") }
        public static var favoriteModel: String { tr("usage_dashboard.favorite_model") }
        /// Heatmap cell hover text: date, token count, cost.
        public static func dayTooltip(_ date: String, _ tokens: String, _ cost: String) -> String {
            tr("usage_dashboard.day_tooltip", date, tokens, cost)
        }
        public static var messages: String { tr("usage_dashboard.messages") }
        // Sections
        public static var byModel: String { tr("usage_dashboard.by_model") }
        public static var byProvider: String { tr("usage_dashboard.by_provider") }
        public static var activity: String { tr("usage_dashboard.activity") }
        public static var trends: String { tr("usage_dashboard.trends") }
        // Heatmap legend + trend range
        public static var less: String { tr("usage_dashboard.less") }
        public static var more: String { tr("usage_dashboard.more") }
        public static var all: String { tr("usage_dashboard.all") }
        public static var tokensUnit: String { tr("usage_dashboard.tokens_unit") }
        public static var range7d: String { tr("usage_dashboard.range_7d") }
        public static var range30d: String { tr("usage_dashboard.range_30d") }
        public static var range90d: String { tr("usage_dashboard.range_90d") }
        public static var range1y: String { tr("usage_dashboard.range_1y") }
        public static var chartDay: String { tr("usage_dashboard.chart_day") }
        public static var chartTokens: String { tr("usage_dashboard.chart_tokens") }
        public static var chartProvider: String { tr("usage_dashboard.chart_provider") }
    }

    /// v1.57 (P1-2): the usage panel's provider mode, one provider's last 30
    /// days by day and model (`ProviderUsageDays`), and the day detail under
    /// the iPhone card's chart. "≥" and "≈" are symbols and stay as they are.
    public enum providerPanel {
        public static var title: String { tr("provider_panel.title") }
        /// The provider card's button that opens the panel: its tooltip and
        /// its VoiceOver name.
        public static var open: String { tr("provider_panel.open") }
        /// The provider card's chart button for VoiceOver, naming the
        /// provider: "Codex usage history".
        public static func openFor(_ provider: String) -> String { tr("provider_panel.open_for", provider) }
        public static func lastDays(_ days: Int) -> String { tr("provider_panel.last_days", days) }
        public static var metricTokens: String { tr("provider_panel.metric_tokens") }
        public static var metricCost: String { tr("provider_panel.metric_cost") }
        /// The Token / Cost picker's name for VoiceOver.
        public static var metricPicker: String { tr("provider_panel.metric_picker") }
        public static var scopeThisMac: String { tr("provider_panel.scope_this_mac") }
        public static var scopeAllDevices: String { tr("provider_panel.scope_all_devices") }
        /// The This Mac / All devices picker's name for VoiceOver.
        public static var scopePicker: String { tr("provider_panel.scope_picker") }
        public static var scopeThisMacHelp: String { tr("provider_panel.scope_this_mac_help") }
        public static var scopeAllDevicesHelp: String { tr("provider_panel.scope_all_devices_help") }
        /// v1.58: a day's cost in its line when none of it is known, on
        /// screen and to VoiceOver (`ProviderUsageDays.Day.summary`), and
        /// what Trends' grey stub is read as.
        public static var costUnknown: String { tr("provider_panel.cost_unknown") }
        /// v1.58: what the grey bar on a cost chart is: under the provider
        /// panel's, the iPhone card's and the Usage Dashboard's Trends chart,
        /// and in the Mac card's chart help.
        public static var costUnknownHelp: String { tr("provider_panel.cost_unknown_help") }
        /// The selected day: date, cost, tokens.
        public static func daySummary(_ day: String, _ cost: String, _ tokens: String) -> String {
            tr("provider_panel.day_summary", day, cost, tokens)
        }
        /// The selected day when costs are hidden: date, tokens.
        public static func dayTokens(_ day: String, _ tokens: String) -> String {
            tr("provider_panel.day_tokens", day, tokens)
        }
        /// A selected day counted in I/O tokens, as the cards count: the
        /// iPhone card's, and the Mac panel's opened from a provider card.
        public static func dayIOSummary(_ day: String, _ cost: String, _ tokens: String) -> String {
            tr("provider_panel.day_io_summary", day, cost, tokens)
        }
        public static func dayIOTokens(_ day: String, _ tokens: String) -> String {
            tr("provider_panel.day_io_tokens", day, tokens)
        }
        public static func noUsageDay(_ day: String) -> String { tr("provider_panel.no_usage_day", day) }
        public static func estTotal(_ days: Int) -> String { tr("provider_panel.est_total", days) }
        /// The window's total when costs are hidden: tokens are counted, not
        /// estimated.
        public static func total(_ days: Int) -> String { tr("provider_panel.total", days) }
        /// The window's total: cost, tokens.
        public static func totalValue(_ cost: String, _ tokens: String) -> String {
            tr("provider_panel.total_value", cost, tokens)
        }
        /// v1.57: the window's total when the panel counts I/O tokens, as it
        /// does opened from a provider card: cost, tokens.
        public static func totalIOValue(_ cost: String, _ tokens: String) -> String {
            tr("provider_panel.total_io_value", cost, tokens)
        }
        public static func topModel(_ model: String) -> String { tr("provider_panel.top_model", model) }
        public static func modelTokens(_ tokens: String) -> String { tr("provider_panel.model_tokens", tokens) }
        public static func modelIOTokens(_ tokens: String) -> String { tr("provider_panel.model_io_tokens", tokens) }
        public static var noRate: String { tr("provider_panel.no_rate") }
        public static var noRateHelp: String { tr("provider_panel.no_rate_help") }
        public static var atLeastHelp: String { tr("provider_panel.at_least_help") }
        public static var tokenBasis: String { tr("provider_panel.token_basis") }
        public static func empty(_ days: Int) -> String { tr("provider_panel.empty", days) }
        public static var allProviders: String { tr("provider_panel.all_providers") }
        /// The chart's name for VoiceOver: metric, days.
        public static func chartLabel(_ metric: String, _ days: Int) -> String {
            tr("provider_panel.chart_label", metric, days)
        }
        public static var closeDay: String { tr("provider_panel.close_day") }
        /// The iPhone chart's VoiceOver hint: how to move the selected day.
        public static var chartHint: String { tr("provider_panel.chart_hint") }
    }

    /// 1.60 (C9): device names with "Hide personal information" on.
    public enum devices {
        /// A device the surface numbers: "Device 2" (`DeviceNameNumbers`).
        public static func anonymous(_ number: Int) -> String { tr("devices.anonymous", number) }
        /// A device it cannot number: one the account's device list does not
        /// have, or whose name two devices share.
        public static var hidden: String { tr("devices.hidden") }
    }

    /// v1.58 (P1-4): the project lists (`ProjectUsageList`) in the usage
    /// panel's provider mode and on the Mac Overview's Top Projects card.
    public enum projects {
        /// The panel section's title.
        public static var title: String { tr("projects.title") }
        /// A project whose logs name no folder.
        public static var unknown: String { tr("projects.unknown") }
        /// A named project with "Hide personal information" on: "Project 2".
        /// `english: true` is "Project 2" whatever the UI language: inside an
        /// alert's stored English and in the English data exports (v1.58, P1-6).
        public static func anonymous(_ number: Int, english: Bool = false) -> String {
            tr("projects.anonymous", english: english, number)
        }
        /// v1.58 (P1-6): with "Hide personal information" on, a project
        /// known only by a folder name Projects gives no number (another
        /// device's, an older one, one two folders share): "Hidden project".
        public static var hidden: String { tr("projects.hidden") }
        /// `hidden` in English whatever the UI language, for the same places
        /// as `anonymous(_:english:)`.
        public static var hiddenEnglish: String { tr("projects.hidden", english: true) }
        /// Under a list cut short: "Top 5 of 12 projects".
        public static func shownOf(_ shown: Int, _ total: Int) -> String { tr("projects.shown_of", shown, total) }
        /// What a list counts, and that the list is not synced (only the
        /// list: a running session's folder name does sync while signed in
        /// and paired, as the scan's consent says).
        public static var help: String { tr("projects.help") }
        /// Hovering "Unknown".
        public static var unknownHelp: String { tr("projects.unknown_help") }
        /// With "Hide personal information" on: why a list's "Project N"
        /// can skip numbers or run out of order.
        public static var numberedHelp: String { tr("projects.numbered_help") }
        /// A provider whose log folder the App Store build may not read:
        /// "Claude's projects are not listed: …".
        public static func folderBlocked(_ provider: String) -> String { tr("projects.folder_blocked", provider) }
    }

    /// v1.58 (P1-5): the usage panel's Sessions list (`SessionUsageList`),
    /// one provider's sessions over the last 30 days. Its title is
    /// `sessions.title`; "Conversations" is not a word the app uses.
    public enum sessionHistory {
        /// How many sessions the list holds: "1 session", "12 sessions".
        public static func count(_ count: Int) -> String {
            guard count != 1 else { return tr("session_history.count_one") }
            let grouped: String = DisplayFormat.count(count)
            return tr("session_history.count_other", grouped)
        }
        /// A session's I/O tokens and, on top of them, its cached tokens
        /// (Claude, whose input leaves cache out): "1.2M I/O · 9.8M cached".
        public static func ioCached(_ io: String, _ cached: String) -> String {
            tr("session_history.io_cached", io, cached)
        }
        /// A session's I/O tokens and the cached part of them (Codex, whose
        /// input includes its cached input): "1.2M I/O, incl. 980K cached".
        public static func ioInclCached(_ io: String, _ cached: String) -> String {
            tr("session_history.io_incl_cached", io, cached)
        }
        /// A session's I/O tokens when it cached nothing: "1.2M I/O", as a
        /// model row says it.
        public static func io(_ io: String) -> String { providerPanel.modelIOTokens(io) }
        /// VoiceOver's "gpt-5.5 and 2 other models".
        public static func spokenModels(_ model: String, others: Int) -> String {
            others == 1
                ? tr("session_history.spoken_models_one", model)
                : tr("session_history.spoken_models_other", model, others)
        }
        /// VoiceOver's "1,234,567 input and output tokens".
        public static func spokenIO(_ io: String) -> String { tr("session_history.spoken_io", io) }
        /// VoiceOver's "1,234,567 input and output tokens, of which 980,123
        /// cached" (Codex).
        public static func spokenIOInclCached(_ io: String, _ cached: String) -> String {
            tr("session_history.spoken_io_incl_cached", io, cached)
        }
        /// VoiceOver's "1,234,567 input and output tokens, plus 9,876,543
        /// cached tokens" (Claude).
        public static func spokenIOPlusCached(_ io: String, _ cached: String) -> String {
            tr("session_history.spoken_io_plus_cached", io, cached)
        }
        /// Under a list that shows some of its sessions: "5 of 56 sessions".
        public static func shownOf(_ shown: Int, _ total: Int) -> String {
            let shownCount: String = DisplayFormat.count(shown)
            let totalCount: String = DisplayFormat.count(total)
            return tr("session_history.shown_of", shownCount, totalCount)
        }
        /// The button that shows more sessions: "Show 20 more".
        public static func showMore(_ count: Int) -> String {
            let grouped: String = DisplayFormat.count(count)
            return tr("session_history.show_more", grouped)
        }
        /// The button that goes back to the first five.
        public static var showLess: String { tr("session_history.show_less") }
        /// Hovering "Unknown" on a session's line.
        public static var unknownHelp: String { tr("session_history.unknown_help") }
        /// When the session's logs were last written: "Last active Oct 20 at 2:05 PM".
        public static func lastActive(_ moment: String) -> String { tr("session_history.last_active", moment) }
        /// "includes 3 subagents", after the last-active time.
        public static func subagents(_ count: Int) -> String {
            count == 1 ? tr("session_history.subagents_one") : tr("session_history.subagents_other", count)
        }
        /// The order picker's choice for latest activity first.
        public static var sortLatest: String { tr("session_history.sort_latest") }
        /// The order picker's name for VoiceOver.
        public static var sortPicker: String { tr("session_history.sort_picker") }
        /// What the list holds, and that it is not synced.
        public static var help: String { tr("session_history.help") }
    }

    // MARK: - Providers

    /// v1.44 W5: the notice shown once, after the app enables its own login
    /// item at first value. Undo must be one tap — a silent registration is
    /// the version of this feature that deserves to be rejected.
    public enum launchAtLoginNotice {
        public static var title: String { tr("launch_at_login_notice.title") }
        public static var body: String { tr("launch_at_login_notice.body") }
        public static var undo: String { tr("launch_at_login_notice.undo") }
        public static var keep: String { tr("launch_at_login_notice.keep") }
    }

    /// The dated card on the Overview that says Codex figures are counted
    /// differently now, and why, and the Usage Dashboard's line about the days
    /// still counted the old way. See `CodexEstimateChangeNote` for who sees
    /// them and which lines are shown. Every %@ is a day, formatted by
    /// `DisplayFormat.day`.
    public enum codexEstimateNote {
        public static func title(_ day: String) -> String { tr("codex_estimate_note.title", day) }
        public static var reasonCachedInputOnce: String { tr("codex_estimate_note.reason_cached_input_once") }
        public static var reasonSubagentSessions: String { tr("codex_estimate_note.reason_subagent_sessions") }
        /// Shown right after `reasonSubagentSessions`: what is still counted
        /// by simplified rules (`CodexEstimateChangeNote.Reason.caveat`).
        public static var subagentRulesSimplified: String { tr("codex_estimate_note.subagent_rules_simplified") }
        public static var reasonPublishedPrices: String { tr("codex_estimate_note.reason_published_prices") }
        /// The card, when every Codex day up to `day` is still counted the old way.
        public static func historyThrough(_ day: String) -> String { tr("codex_estimate_note.history_through", day) }
        /// The card, when some Codex days up to `day` are counted the new way.
        public static func historySomeThrough(_ day: String) -> String { tr("codex_estimate_note.history_some_through", day) }
        /// The Usage Dashboard, under the heatmap: every Codex day up to `day`.
        public static func dashboardThrough(_ day: String) -> String { tr("codex_estimate_note.dashboard_through", day) }
        /// The Usage Dashboard, under the heatmap: some Codex days up to `day`.
        public static func dashboardSomeThrough(_ day: String) -> String { tr("codex_estimate_note.dashboard_some_through", day) }
    }

    /// v1.44 W3: per-provider collector outcome labels + one concrete next
    /// step each. Kept in its own namespace rather than folded into
    /// `providers` because these are status vocabulary, reused by the Overview
    /// summary as well as the provider rows.
    public enum collectorStatus {
        public static var ok: String { tr("collector_status.ok") }
        public static var off: String { tr("collector_status.off") }
        public static var noQuotaSource: String { tr("collector_status.no_quota_source") }
        public static var noQuotaSourceHint: String { tr("collector_status.no_quota_source_hint") }
        public static var notInstalled: String { tr("collector_status.not_installed") }
        public static func notInstalledHint(_ provider: String) -> String {
            tr("collector_status.not_installed_hint", provider)
        }
        public static var notSignedIn: String { tr("collector_status.not_signed_in") }
        public static func notSignedInHint(_ provider: String) -> String {
            tr("collector_status.not_signed_in_hint", provider)
        }
        public static var sharedLoginTaken: String { tr("collector_status.shared_login_taken") }
        public static func sharedLoginTakenHint(_ provider: String) -> String {
            tr("collector_status.shared_login_taken_hint", provider)
        }
        /// 1.67: for Codex, whose account entry has no API key that is used.
        public static var sharedLoginTakenCodexHint: String { tr("collector_status.shared_login_taken_codex_hint") }
        /// v1.55: Strict privacy mode stopped the read this provider needs.
        public static var strictPrivacyMode: String { tr("collector_status.strict_privacy_mode") }
        public static func strictPrivacyModeCookieHint(_ provider: String) -> String {
            tr("collector_status.strict_privacy_mode_cookie_hint", provider)
        }
        public static func strictPrivacyModeKeychainHint(_ provider: String) -> String {
            tr("collector_status.strict_privacy_mode_keychain_hint", provider)
        }
        /// 1.59: the user declined macOS's keychain dialog for Claude Code's
        /// login (`CollectorNotReadyReason.keychainDenied`).
        public static var keychainDenied: String { tr("collector_status.keychain_denied") }
        /// Names Claude Code: Claude is the only producer of the reason.
        public static var keychainDeniedHint: String { tr("collector_status.keychain_denied_hint") }
        /// 1.64 (SEN-1): macOS has to ask before CLI Pulse reads Claude Code's
        /// login, and only a click lets it: Connect Claude Code, or Refresh
        /// (`CollectorNotReadyReason.keychainApprovalNeeded`).
        public static var keychainApprovalNeeded: String { tr("collector_status.keychain_approval_needed") }
        /// Names Claude Code, Connect Claude Code and Always Allow: Claude is the only producer.
        public static var keychainApprovalNeededHint: String { tr("collector_status.keychain_approval_needed_hint") }
        /// 1.67: the tool's sign-in has expired and only the tool renews it
        /// (`CollectorNotReadyReason.loginExpired`).
        public static func waitingFor(_ provider: String) -> String {
            tr("collector_status.waiting_for", provider)
        }
        /// Names Codex: it is the only producer of the reason.
        public static var waitingForCodexHint: String { tr("collector_status.waiting_for_codex_hint") }
        /// Takes a relative time ("3d ago"), already in the app's language.
        public static func lastRead(_ time: String) -> String {
            tr("collector_status.last_read", time)
        }
        /// 1.67: Antigravity is used and nothing else gives Gemini limits
        /// (`CollectorNotReadyReason.antigravityNotShown`).
        public static var antigravity: String { tr("collector_status.antigravity") }
        /// Names the command of Antigravity's own that shows them.
        public static var antigravityNotShownHint: String { tr("collector_status.antigravity_not_shown_hint") }
        public static var antigravityWaiting: String { tr("collector_status.antigravity_waiting") }
        /// Names the card's button (`antigravityLimits.read`), word for word.
        public static var antigravityWaitingHint: String { tr("collector_status.antigravity_waiting_hint") }
        public static var antigravityFailed: String { tr("collector_status.antigravity_failed") }
        public static var antigravityFailedHint: String { tr("collector_status.antigravity_failed_hint") }
        public static var notSetUp: String { tr("collector_status.not_set_up") }
        public static var notSetUpHint: String { tr("collector_status.not_set_up_hint") }
        public static var noData: String { tr("collector_status.no_data") }
        public static var noDataHint: String { tr("collector_status.no_data_hint") }
        public static var notRunning: String { tr("collector_status.not_running") }
        public static func notRunningHint(_ provider: String) -> String {
            tr("collector_status.not_running_hint", provider)
        }
        public static var needsKey: String { tr("collector_status.needs_key") }
        public static func needsKeyHint(_ provider: String) -> String {
            tr("collector_status.needs_key_hint", provider)
        }
        /// 1.65: read with a browser cookie, and this build, or the source
        /// chosen, imports none (`CollectorNotReadyReason.needsCookie`).
        public static var needsCookie: String { tr("collector_status.needs_cookie") }
        /// Names Cookie source and Manual as the provider editor does.
        public static func needsCookieHint(_ provider: String) -> String {
            tr("collector_status.needs_cookie_hint", provider)
        }
        /// 1.65: looked in this Mac's browsers and got no session
        /// (`CollectorNotReadyReason.noBrowserSession`).
        public static var noBrowserSession: String { tr("collector_status.no_browser_session") }
        /// Names Refresh (⌘R), Cookie source and Manual.
        public static func noBrowserSessionHint(_ provider: String) -> String {
            tr("collector_status.no_browser_session_hint", provider)
        }
        public static var authFailed: String { tr("collector_status.auth_failed") }
        public static func authFailedHint(_ provider: String) -> String {
            tr("collector_status.auth_failed_hint", provider)
        }
        /// 1.68: HTTP 403 (`CollectorFailureCategory.forbidden`).
        public static var forbidden: String { tr("collector_status.forbidden") }
        /// Names the possible causes: the status does not say which.
        public static func forbiddenHint(_ provider: String) -> String {
            tr("collector_status.forbidden_hint", provider)
        }
        public static var failedOtherHint: String { tr("collector_status.failed_other_hint") }
        public static var retiredForPersonalAccounts: String { tr("collector_status.retired_personal_accounts") }
        /// Same sentence as `collectorError.geminiCLIPersonalAccountsRetired`:
        /// the row and Test Connection must not tell two different stories.
        public static var geminiCLIRetiredHint: String { tr("collector_error.gemini_cli_personal_accounts_retired") }
        public static var accessBlocked: String { tr("collector_status.access_blocked") }
        public static var accessBlockedHint: String { tr("collector_status.access_blocked_hint") }
        public static var unreachable: String { tr("collector_status.unreachable") }
        public static var unreachableHint: String { tr("collector_status.unreachable_hint") }
        public static var cannotRead: String { tr("collector_status.cannot_read") }
        public static var cannotReadHint: String { tr("collector_status.cannot_read_hint") }
        public static var failed: String { tr("collector_status.failed") }
        public static var failedHint: String { tr("collector_status.failed_hint") }
        public static var zedSignInFromEditor: String { tr("collector_status.zed_sign_in_from_editor") }
        public static var zedKeychainNeedsApproval: String { tr("collector_status.zed_keychain_needs_approval") }
        public static func zedKeychainReadFailed(_ a0: Int) -> String { tr("collector_status.zed_keychain_read_failed", a0) }
        public static var zedCredentialsExpired: String { tr("collector_status.zed_credentials_expired") }
    }

    /// v1.57: the Mac provider card's usage row, what its scope means, its
    /// small chart and the sections that can be hidden
    /// (`ProviderCardSection`). The scope's own name is the usage panel's
    /// (`UsageDataScope.label`).
    public enum providerCard {
        public static var thirtyDays: String { tr("provider_card.thirty_days") }
        public static var scopeAllDevicesHelp: String { tr("provider_card.scope_all_devices_help") }
        public static var messagesThisMac: String { tr("provider_card.messages_this_mac") }
        public static func chartTokensHelp(_ highest: String) -> String { tr("provider_card.chart_tokens_help", highest) }
        public static func chartCostHelp(_ highest: String) -> String { tr("provider_card.chart_cost_help", highest) }
        /// v1.58: what the chart measures in Cost when no day's cost is
        /// known, so there is no highest day to name.
        public static var chartCostDescription: String { tr("provider_card.chart_cost_description") }
        /// v1.58: the grey bars on the card's chart in Cost.
        public static var chartCostUnknownHelp: String { providerPanel.costUnknownHelp }
        /// v1.58: the plan-and-source line on a card that shows a quota,
        /// "Quota source: This Mac" (`ProviderCardUsage.sourceLineText`).
        public static func quotaSource(_ source: String) -> String { tr("provider_card.quota_source", source) }
        /// v1.58: the merged source as the card names it, "Cloud + this
        /// Mac" (`ProviderCardUsage.sourceName`).
        public static var sourceMergedThisMac: String { tr("provider_card.source_merged_this_mac") }
        public static var sectionsMenu: String { tr("provider_card.sections_menu") }
        public static var sectionsAllShown: String { tr("provider_card.sections_all_shown") }
        public static func sectionsHiddenCount(_ count: Int) -> String { tr("provider_card.sections_hidden_count", count) }
        public static var showAllSections: String { tr("provider_card.show_all_sections") }
        public static var sectionsHint: String { tr("provider_card.sections_hint") }
        public static var sectionPlanAndSource: String { tr("provider_card.section_plan_and_source") }
        public static var sectionUsageTotals: String { tr("provider_card.section_usage_totals") }
        public static var sectionDailyChart: String { tr("provider_card.section_daily_chart") }
        /// 1.67: putting the cards in another order.
        public static var moveUp: String { tr("provider_card.move_up") }
        public static var moveDown: String { tr("provider_card.move_down") }
        public static var moveToTop: String { tr("provider_card.move_to_top") }
        public static var reorderHelp: String { tr("provider_card.reorder_help") }
    }

    public enum providers {
        public static var title: String { tr("providers.title") }
        public static var showAll: String { tr("providers.show_all") }
        public static var hideDisabled: String { tr("providers.hide_disabled") }
        public static var tracked: String { tr("providers.tracked") }
        public static var noProviders: String { tr("providers.no_providers") }
        public static var noData: String { tr("providers.no_data") }
        public static var emptyHint: String { tr("providers.empty_hint") }
        public static var allHidden: String { tr("providers.all_hidden") }
        public static var showAllHint: String { tr("providers.show_all_hint") }
        public static var searchPlaceholder: String { tr("providers.search_placeholder") }
        public static var noSearchMatch: String { tr("providers.no_search_match") }
        public static var serviceStatus: String { tr("providers.service_status") }
        /// VoiceOver label for a provider's status disclosure. Juxtaposing
        /// "Claude" + "Estado del servicio" reads backwards in Spanish.
        public static func serviceStatusFor(_ provider: String) -> String { tr("providers.service_status_for", provider) }
        public static var openStatusPage: String { tr("providers.open_status_page") }
        public static var thisWeek: String { tr("providers.this_week") }
        public static var quota: String { tr("providers.quota") }
        public static var status: String { tr("providers.status") }
        public static var configureHint: String { tr("providers.configure_hint") }
        public static var accountConfiguration: String { tr("providers.account_configuration") }
        public static func accountsCount(_ count: Int) -> String {
            count == 1
                ? tr("providers.accounts_count_one", count)
                : tr("providers.accounts_count", count)
        }
        public static var noAccountsConfigured: String { tr("providers.no_accounts_configured") }
        public static var addAccount: String { tr("providers.add_account") }
        public static var rerunAgentSetup: String { tr("providers.rerun_agent_setup") }
        public static var rerunAgentSetupHint: String { tr("providers.rerun_agent_setup_hint") }
        public static var defaultAccount: String { tr("providers.default_account") }
        public static func accountNumber(_ number: Int) -> String { tr("providers.account_number", number) }
        public static var planUnconfirmed: String { tr("providers.plan_unconfirmed") }
        public static var connected: String { tr("providers.connected") }
        public static var needsReconnect: String { tr("providers.needs_reconnect") }
        public static func monitorAccount(_ label: String) -> String { tr("providers.monitor_account", label) }
        public static func editAccount(_ label: String) -> String { tr("providers.edit_account", label) }
        public static var removeAccount: String { tr("providers.remove_account") }
        public static func removeNamedAccount(_ label: String) -> String { tr("providers.remove_named_account", label) }
        public static func removeAccountTitle(_ provider: String, _ label: String) -> String {
            tr("providers.remove_account_title", provider, label)
        }
        public static var removeAccountMessage: String { tr("providers.remove_account_message") }
        public static var providerLevelCost: String { tr("providers.provider_level_cost") }
        public static var mostConstrained: String { tr("providers.most_constrained") }
        public static func remainingPercent(_ percent: Int) -> String { tr("providers.remaining_percent", percent) }
        /// The card's plan-and-source line when the card shows no quota,
        /// "Source: This Mac" (`ProviderCardUsage.sourceLineText`).
        public static func sourceLabel(_ source: String) -> String { tr("providers.source_label", source) }
        public static func planSource(_ source: PlanEvidenceSource) -> String {
            switch source {
            case .providerAPI:
                return tr("providers.source_provider_api")
            case .accountMetadata:
                return tr("providers.source_account_metadata")
            case .localCredential:
                return tr("providers.source_local_credential")
            case .webFallback:
                return tr("providers.source_web_fallback")
            case .userConfirmed:
                return tr("providers.source_user_confirmed")
            case .unknown:
                return L10n.status.unknown
            }
        }
        public static var keySet: String { tr("providers.key_set") }
        public static var limitedFree: String { tr("providers.limited_free") }
        public static var disabledBadge: String { tr("providers.disabled_badge") }
        public static var grantAccessTitle: String { tr("providers.grant_access_title") }
        public static var grantAccessBody: String { tr("providers.grant_access_body") }
        public static var openSettings: String { tr("providers.open_settings") }
        public static var quotaDataUnavailable: String { tr("providers.quota_data_unavailable") }
        public static func claudeSignedInConnectHint(_ a0: String) -> String { tr("providers.claude_signed_in_connect_hint", a0) }
        public static var claudeQuotaUnavailableHint: String { tr("providers.claude_quota_unavailable_hint") }
        public static func trackedCount(_ count: Int) -> String {
            count == 1 ? tr("providers.tracked_count_one", count) : tr("providers.tracked_count", count)
        }
        /// Takes the count, not the formatted number, so it can pick "1 msg" over
        /// "1 msgs"; the compact K/M formatting still happens here.
        public static func messagesShort(_ count: Int) -> String {
            let formatted = CostFormatter.formatUsage(count)
            return count == 1
                ? tr("providers.messages_short_one", formatted)
                : tr("providers.messages_short", formatted)
        }
        public static var claudeMetricHelp: String { tr("providers.claude_metric_help") }
        public static var claudeNoScanHelp: String { tr("providers.claude_no_scan_help") }
        public static var codexIOTokensHelp: String { tr("providers.codex_io_tokens_help") }
        public static var claudeIOTokensHelp: String { tr("providers.claude_io_tokens_help") }
        public static var ioTokensHelp: String { tr("providers.io_tokens_help") }
        public static var noScanHelp: String { tr("providers.no_scan_help") }
        public static func percentUsed(_ a0: Int) -> String { tr("providers.percent_used", a0) }
        public static func resetsIn(_ a0: String) -> String { tr("providers.resets_in", a0) }

        /// "Connected" as a **provider/service** status.
        ///
        /// Deliberately not `providers.connected`, whose Spanish value is
        /// "Conectada" — feminine, because it was written for an account
        /// ("cuenta"). The subject here is a provider ("proveedor"), so the
        /// two cannot share a key without one of them reading wrong.
        public static var statusConnected: String { tr("providers.status_connected") }


        public static var planMultipleAccounts: String { tr("providers.plan_multiple_accounts") }
        public static var planAPIKey: String { tr("providers.plan_api_key") }
        public static var planPaid: String { tr("providers.plan_paid") }
        public static var planFree: String { tr("providers.plan_free") }
        public static var planLegacy: String { tr("providers.plan_legacy") }
        public static var planUnknown: String { tr("providers.plan_unknown") }
        public static var planLocal: String { tr("providers.plan_local") }
        public static var planCredits: String { tr("providers.plan_credits") }
        public static var planPayAsYouGo: String { tr("providers.plan_pay_as_you_go") }
        public static var planSelfHosted: String { tr("providers.plan_self_hosted") }
        public static var planAdminAPI: String { tr("providers.plan_admin_api") }
        public static var planUnlimited: String { tr("providers.plan_unlimited") }
        public static var planAccount: String { tr("providers.plan_account") }
        public static func planProjectCount(_ a0: Int) -> String { tr("providers.plan_project_count", a0) }

        /// Display text for a `plan_type`.
        ///
        /// The raw value stays English: it syncs, `SubscriptionPricing` looks
        /// prices up by it, and the views compare it against "Paid", "Free" and
        /// "Unknown". Only the rendering is mapped, and only for the closed set of
        /// words the app itself writes — "Multiple accounts" from `APIClient`, and
        /// the collectors' fallbacks when a vendor reports no plan name ("API key",
        /// "Credits", "Local", Deepgram's "3 projects"). Matched case-insensitively
        /// because some collectors `.capitalized` a vendor token ("unknown").
        /// A vendor's plan name ("Pro", "Max 5x", "Coding Plan") is not ours to
        /// translate and passes through.
        public static func planDisplay(_ raw: String) -> String {
            switch raw.lowercased() {
            case "multiple accounts": return planMultipleAccounts
            case "api key": return planAPIKey
            case "paid": return planPaid
            case "free": return planFree
            case "legacy": return planLegacy
            case "unknown": return planUnknown
            case "local": return planLocal
            case "credits": return planCredits
            case "pay-as-you-go": return planPayAsYouGo
            case "self-hosted": return planSelfHosted
            case "admin api": return planAdminAPI
            case "unlimited": return planUnlimited
            case "account": return planAccount
            default:
                // DeepgramCollector names a multi-project key "\(count) projects".
                if raw.hasSuffix(" projects"), let count = Int(raw.dropLast(" projects".count)) {
                    return planProjectCount(count)
                }
                return raw
            }
        }
        /// Display text for a provider or account `status_text`.
        ///
        /// `status_text` is a model field, not a display string: every device
        /// receives the producing device's bytes unchanged, and
        /// `ProviderAccountPresentation.enabledAccounts` hides accounts whose
        /// raw value is "Disabled". So the value itself stays English
        /// everywhere and only its *rendering* is translated, here, keyed on
        /// the closed set of sentinels that producers agree on.
        ///
        /// The lines collectors compose ("5h 60% left · Weekly 40% left") are
        /// built by `CollectorStatusText` and recognized by it here, segment by
        /// segment. Anything else passes through unchanged, which is required
        /// rather than merely tolerated: `APIClient` forwards any non-empty
        /// server value verbatim, and a vendor's own words must not be mangled.
        public static func localizedStatusText(_ raw: String) -> String {
            switch raw.lowercased() {
            case "operational": return L10n.status.operational
            case "disabled": return L10n.status.disabled
            case "unknown": return L10n.status.unknown
            case "connected": return statusConnected
            default:
                if let percent = percentUsedSentinel(raw) { return percentUsed(percent) }
                if raw == ClaudeStatusSentinel.quotaUnavailable { return claudeQuotaUnavailableHint }
                if raw.hasPrefix(ClaudeStatusSentinel.signedInPrefix), raw.hasSuffix(ClaudeStatusSentinel.signedInSuffix),
                   raw.count > ClaudeStatusSentinel.signedInPrefix.count + ClaudeStatusSentinel.signedInSuffix.count {
                    let email = String(raw.dropFirst(ClaudeStatusSentinel.signedInPrefix.count)
                        .dropLast(ClaudeStatusSentinel.signedInSuffix.count))
                    return claudeSignedInConnectHint(email)
                }
                return CollectorStatusText.localized(raw) ?? raw
            }
        }

        /// `"42% used"` -> `42`; `nil` for everything else.
        ///
        /// Anchored on both ends on purpose: "about 42% used" is not this
        /// sentinel, and neither is a composite line that merely contains one.
        private static func percentUsedSentinel(_ raw: String) -> Int? {
            let suffix = "% used"
            guard raw.hasSuffix(suffix) else { return nil }
            let digits = raw.dropLast(suffix.count)
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(digits)
        }
    }

    // MARK: - Collector status lines

    /// Renderings of the English segments `CollectorStatusText` builds. Only its
    /// recognizer calls these. Each key's English value is exactly what its
    /// builder writes, which `CollectorStatusTextTests` pins, so an English
    /// reader sees the stored line unchanged.
    public enum statusText {
        public static func percentLeft(_ a0: Int) -> String { tr("status_text.percent_left", a0) }
        public static func windowPercentLeft(_ a0: String, _ a1: Int) -> String { tr("status_text.window_percent_left", a0, a1) }
        public static func usedOf(_ a0: String, _ a1: String) -> String { tr("status_text.used_of", a0, a1) }
        public static func creditsUsedOf(_ a0: String, _ a1: String) -> String { tr("status_text.credits_used_of", a0, a1) }
        public static func keysOf(_ a0: String, _ a1: String) -> String { tr("status_text.keys_of", a0, a1) }
        public static func charactersOf(_ a0: String, _ a1: String) -> String { tr("status_text.characters_of", a0, a1) }
        public static func charactersOfWithOverage(_ a0: String, _ a1: String, _ a2: String, _ a3: String) -> String {
            tr("status_text.characters_of_overage", a0, a1, a2, a3)
        }
        public static func creditsLeftOf(_ a0: String, _ a1: String) -> String { tr("status_text.credits_left_of", a0, a1) }
        public static func unitsLeftOf(_ a0: String, _ a1: String, _ a2: String) -> String { tr("status_text.units_left_of", a0, a1, a2) }
        public static func poolCount(_ a0: String, _ a1: String, _ a2: String) -> String { tr("status_text.pool_count", a0, a1, a2) }
        public static func requestsLeft(_ count: Int) -> String {
            count == 1
                ? tr("status_text.requests_left_one", count)
                : tr("status_text.requests_left", count)
        }
        public static func creditsRemaining(_ a0: String) -> String { tr("status_text.credits_remaining", a0) }
        public static func creditsLeft(_ a0: String) -> String { tr("status_text.credits_left", a0) }
        public static func credits(_ a0: String) -> String { tr("status_text.credits", a0) }
        public static func credit(_ a0: String) -> String { tr("status_text.credit", a0) }
        public static func balance(_ a0: String) -> String { tr("status_text.balance", a0) }
        public static func balanceOf(_ a0: String) -> String { tr("status_text.balance_of", a0) }
        public static func balanceOfCredits(_ a0: String) -> String { tr("status_text.balance_of_credits", a0) }
        public static func thisMonth(_ a0: String) -> String { tr("status_text.this_month", a0) }
        public static func remaining(_ a0: String) -> String { tr("status_text.remaining", a0) }
        public static func amountOf(_ a0: String, _ a1: String) -> String { tr("status_text.amount_of", a0, a1) }
        public static func inDeficit(_ a0: String) -> String { tr("status_text.in_deficit", a0) }
        public static func uncollected(_ a0: String) -> String { tr("status_text.uncollected", a0) }
        public static func onDemand(_ a0: String) -> String { tr("status_text.on_demand", a0) }
        public static func today(_ a0: String) -> String { tr("status_text.today", a0) }
        public static func month(_ a0: String) -> String { tr("status_text.month", a0) }
        public static func deepSeekEmptyBalance(_ a0: String) -> String { tr("status_text.deepseek_empty_balance", a0) }
        public static func deepSeekBalance(_ a0: String, _ a1: String, _ a2: String) -> String { tr("status_text.deepseek_balance", a0, a1, a2) }
        /// A count as stored, grouped ("1,234"); the recognizer passes it through.
        public static func requests(_ a0: String) -> String { tr("status_text.requests", a0) }
        public static func requests(_ count: Int) -> String {
            count == 1
                ? tr("status_text.requests_one", count)
                : requests(CollectorStatusText.grouped(count))
        }
        public static func audioHours(_ a0: String) -> String { tr("status_text.audio_hours", a0) }
        public static func billableHours(_ a0: String) -> String { tr("status_text.billable_hours", a0) }
        public static func tokens(_ a0: String) -> String { tr("status_text.tokens", a0) }
        public static func ttsCharacters(_ a0: String) -> String { tr("status_text.tts_characters", a0) }
        public static func requestsShort(_ a0: String) -> String { tr("status_text.requests_short", a0) }
        public static func tokensShort(_ a0: String) -> String { tr("status_text.tokens_short", a0) }
        public static func requestsPerMinute(_ a0: String) -> String { tr("status_text.requests_per_minute", a0) }
        public static func tokensPerMinute(_ a0: String) -> String { tr("status_text.tokens_per_minute", a0) }
        public static func cachePerMinute(_ a0: String) -> String { tr("status_text.cache_per_minute", a0) }
        public static func modelsAvailable(_ count: Int) -> String {
            count == 1
                ? tr("status_text.models_available_one", count)
                : tr("status_text.models_available", count)
        }
        public static func modelsInstalled(_ count: Int) -> String {
            count == 1
                ? tr("status_text.models_installed_one", count)
                : tr("status_text.models_installed", count)
        }
        public static func runningInstalled(_ a0: Int, _ a1: Int) -> String { tr("status_text.running_installed", a0, a1) }
        public static func activeSessions(_ count: Int) -> String {
            count == 1
                ? tr("status_text.active_sessions_one", count)
                : tr("status_text.active_sessions", count)
        }
        public static var unlimited: String { tr("status_text.unlimited") }
        public static var balanceUnavailable: String { tr("status_text.balance_unavailable") }
        public static var balanceUnavailableForAPICalls: String { tr("status_text.balance_unavailable_api") }
        public static var creditsDataUnavailable: String { tr("status_text.credits_data_unavailable") }
        public static var noVeniceBalance: String { tr("status_text.no_venice_balance") }
        public static var autoTopUp: String { tr("status_text.auto_top_up") }
        public static var planExpired: String { tr("status_text.plan_expired") }
        public static var copilotSubscriptionEnded: String { tr("status_text.copilot_subscription_ended") }
        public static var overdueInvoices: String { tr("status_text.overdue_invoices") }
        public static func deployment(_ a0: String) -> String { tr("status_text.deployment", a0) }
        public static func model(_ a0: String) -> String { tr("status_text.model", a0) }
    }

    // MARK: - Remote Control Diagnostics

    public enum diagnostics {
        public static var title: String { tr("diagnostics.title") }
        public static var overallOk: String { tr("diagnostics.overall_ok") }
        public static var overallAttention: String { tr("diagnostics.overall_attention") }
        public static var copy: String { tr("diagnostics.copy") }

        public static var checkPaired: String { tr("diagnostics.check_paired") }
        public static var checkRemoteControl: String { tr("diagnostics.check_remote_control") }
        public static var checkMac: String { tr("diagnostics.check_mac") }
        public static var checkHelper: String { tr("diagnostics.check_helper") }
        public static var checkNotifications: String { tr("diagnostics.check_notifications") }
        public static var checkRealtime: String { tr("diagnostics.check_realtime") }

        public static var fixPaired: String { tr("diagnostics.fix_paired") }
        public static var fixRemoteControl: String { tr("diagnostics.fix_remote_control") }
        public static var fixMac: String { tr("diagnostics.fix_mac") }
        public static var fixHelper: String { tr("diagnostics.fix_helper") }
        public static var fixNotifications: String { tr("diagnostics.fix_notifications") }
        public static var fixRealtime: String { tr("diagnostics.fix_realtime") }
    }

    // MARK: - Sessions

    public enum sessions {
        public static var title: String { tr("sessions.title") }
        public static var select: String { tr("sessions.select") }
        public static var selectHint: String { tr("sessions.select_hint") }
        public static var noSessions: String { tr("sessions.no_sessions") }
        public static var emptyHint: String { tr("sessions.empty_hint") }
        public static var running: String { tr("sessions.running") }
        public static var details: String { tr("sessions.details") }
        public static func countRunning(_ count: Int) -> String { tr("sessions.count_running", count) }
        public static var newCodexOffPlan: String { tr("sessions.new_codex_off_plan") }
        public static var newLocal: String { tr("sessions.new_local") }
        public static var newShort: String { tr("sessions.new_short") }
        public static var localFastPathHelp: String { tr("sessions.local_fast_path_help") }
        public static var localPillHelperNotRunning: String { tr("sessions.local_pill_helper_not_running") }
        public static var localPillError: String { tr("sessions.local_pill_error") }
        public static var localPillActive: String { tr("sessions.local_pill_active") }
        public static var localPillOff: String { tr("sessions.local_pill_off") }
        public static var newLocalHelp: String { tr("sessions.new_local_help") }
        public static var startHelperHint: String { tr("sessions.start_helper_hint") }
        public static var wrapTerminalTitle: String { tr("sessions.wrap_terminal_title") }
        public static var wrappedEmpty: String { tr("sessions.wrapped_empty") }
        public static var shellIntegrationOn: String { tr("sessions.shell_integration_on") }
        public static var shellIntegrationOff: String { tr("sessions.shell_integration_off") }
        public static var shellIntegrationOnDetail: String { tr("sessions.shell_integration_on_detail") }
        public static func shellIntegrationOffDetail(_ a0: String) -> String { tr("sessions.shell_integration_off_detail", a0) }
        public static var turnOff: String { tr("sessions.turn_off") }
        public static var turnOn: String { tr("sessions.turn_on") }
        public static var wrappedOpen: String { tr("sessions.wrapped_open") }
        public static var wrappedAttach: String { tr("sessions.wrapped_attach") }
        public static var helperFailingTitle: String { tr("sessions.helper_failing_title") }
        public static var diagnose: String { tr("sessions.diagnose") }
        public static var managedEmpty: String { tr("sessions.managed_empty") }
        public static var managedEmptyNoHelper: String { tr("sessions.managed_empty_no_helper") }
        public static var detectedTitle: String { tr("sessions.detected_title") }
        public static var detectedFooter: String { tr("sessions.detected_footer") }
        public static var sectionActive: String { tr("sessions.section_active") }
        public static var sectionRecent: String { tr("sessions.section_recent") }
        /// v1.58: the legend under the Sessions list, one line for each
        /// badge the list shows (`SessionFreshnessLegend`).
        public static var legendRunning: String { tr("sessions.legend_running") }
        public static var legendRecentActivity: String { tr("sessions.legend_recent_activity") }
        public static var legendRecent: String { tr("sessions.legend_recent") }
        public static var send: String { tr("sessions.send") }
        public static var approveHelp: String { tr("sessions.approve_help") }
        public static var rejectHelp: String { tr("sessions.reject_help") }
        public static var openTerminal: String { tr("sessions.open_terminal") }
        public static var openTerminalHelp: String { tr("sessions.open_terminal_help") }
        public static var hideOutput: String { tr("sessions.hide_output") }
        public static var showOutput: String { tr("sessions.show_output") }
        public static var outputPendingHelp: String { tr("sessions.output_pending_help") }
        public static var hideOutputHelp: String { tr("sessions.hide_output_help") }
        public static var showOutputHelp: String { tr("sessions.show_output_help") }
        public static var statusStarting: String { tr("sessions.status_starting") }
        public static var statusErrored: String { tr("sessions.status_errored") }
        public static var statusStopped: String { tr("sessions.status_stopped") }
        public static var liveOutputInTerminal: String { tr("sessions.live_output_in_terminal") }
        public static var demotedOutputDetail: String { tr("sessions.demoted_output_detail") }
        public static var previewDisclaimer: String { tr("sessions.preview_disclaimer") }
        public static var placeholderWaiting: String { tr("sessions.placeholder_waiting") }
        public static var placeholderSendUnsupported: String { tr("sessions.placeholder_send_unsupported") }
        public static var placeholderResolveApproval: String { tr("sessions.placeholder_resolve_approval") }
        public static func placeholderPromptFor(_ a0: String) -> String { tr("sessions.placeholder_prompt_for", a0) }
        public static var stopHelpStale: String { tr("sessions.stop_help_stale") }
        public static var stopHelpPending: String { tr("sessions.stop_help_pending") }
        public static var stopHelpRunning: String { tr("sessions.stop_help_running") }
        public static var hintStale: String { tr("sessions.hint_stale") }
        public static var hintPending: String { tr("sessions.hint_pending") }
        public static var hintResolveApproval: String { tr("sessions.hint_resolve_approval") }
        public static var hintNoPendingApproval: String { tr("sessions.hint_no_pending_approval") }
        public static var approvalShowRequest: String { tr("sessions.approval_show_request") }
        public static var approvalCutShort: String { tr("sessions.approval_cut_short") }
        public static var hintApprovalsNotAdvertised: String { tr("sessions.hint_approvals_not_advertised") }
        public static var hintHelperUnreachable: String { tr("sessions.hint_helper_unreachable") }
        public static var hintEnterToSend: String { tr("sessions.hint_enter_to_send") }
        public static var outputEmpty: String { tr("sessions.output_empty") }
        public static var outputStreamingUnsupported: String { tr("sessions.output_streaming_unsupported") }
        public static var outputHelperUnreachable: String { tr("sessions.output_helper_unreachable") }
        public static var helperNotRunningTitle: String { tr("sessions.helper_not_running_title") }
        public static var helperNotRunningDetail: String { tr("sessions.helper_not_running_detail") }
        public static var openHelperSetup: String { tr("sessions.open_helper_setup") }
        public static var openHelperSetupHelp: String { tr("sessions.open_helper_setup_help") }
        public static var helperOldVersion: String { tr("sessions.helper_old_version") }
        public static var oauthFloorTitle: String { tr("sessions.oauth_floor_title") }
        public static func oauthFloorDetail(_ a0: String, _ a1: String) -> String { tr("sessions.oauth_floor_detail", a0, a1) }
        public static var updateHelper: String { tr("sessions.update_helper") }
        public static var updateHelperHelp: String { tr("sessions.update_helper_help") }
        public static var hookParseErrorTitle: String { tr("sessions.hook_parse_error_title") }
        public static var hookParseErrorDetail: String { tr("sessions.hook_parse_error_detail") }
        /// `ClaudeHookDetector.ParseProblem`: the path or file name is interpolated as is.
        public static func hookSettingsUnreadable(_ path: String) -> String { tr("sessions.hook_settings_unreadable", path) }
        public static func hookSettingsInvalidJSON(_ fileName: String) -> String { tr("sessions.hook_settings_invalid_json", fileName) }
        public static func hookSettingsRootNotObject(_ fileName: String) -> String {
            tr("sessions.hook_settings_root_not_object", fileName)
        }
        public static var hookInstalledTitle: String { tr("sessions.hook_installed_title") }
        public static var hookInstalledDetail: String { tr("sessions.hook_installed_detail") }
        public static var hookNotNeededTitle: String { tr("sessions.hook_not_needed_title") }
        public static var hookNotNeededDetail: String { tr("sessions.hook_not_needed_detail") }
        public static func hookInstallResult(_ a0: String, _ a1: String) -> String { tr("sessions.hook_install_result", a0, a1) }
        /// The Install result line. `action` is the helper's protocol token and stays
        /// as sent; only the sentence around it is chosen here. An unknown token (a
        /// newer helper) keeps the generic template, which at least shows what happened.
        public static func hookInstallOutcome(action: String, settingsPath: String) -> String {
            switch action {
            case "created": return tr("sessions.hook_install_created", settingsPath)
            case "added": return tr("sessions.hook_install_added", settingsPath)
            case "replaced": return tr("sessions.hook_install_replaced", settingsPath)
            case "noop": return tr("sessions.hook_install_noop", settingsPath)
            default: return hookInstallResult(action, settingsPath)
            }
        }
        /// The Remove result line. "noop" means nothing was installed, so it says so
        /// instead of "Removed: noop (0 hooks)".
        public static func hookUninstallOutcome(action: String, removed: Int, settingsPath: String) -> String {
            switch action {
            case "removed":
                return removed == 1
                    ? tr("sessions.hook_uninstall_removed_one", removed, settingsPath)
                    : tr("sessions.hook_uninstall_removed", removed, settingsPath)
            case "noop": return tr("sessions.hook_uninstall_noop", settingsPath)
            default: return hookUninstallResult(action, removed, settingsPath)
            }
        }
        public static var hookRemove: String { tr("sessions.hook_remove") }
        public static var hookRemoveHelp: String { tr("sessions.hook_remove_help") }
        public static var hookInstallTitle: String { tr("sessions.hook_install_title") }
        public static var hookInstallDetail: String { tr("sessions.hook_install_detail") }
        public static func hookUninstallResult(_ a0: String, _ a1: Int, _ a2: String) -> String { tr("sessions.hook_uninstall_result", a0, a1, a2) }
        public static var hookInstall: String { tr("sessions.hook_install") }
        public static var hookInstallHelp: String { tr("sessions.hook_install_help") }
        public static var hookCopyCommand: String { tr("sessions.hook_copy_command") }
        public static var hookCopyCommandHelp: String { tr("sessions.hook_copy_command_help") }
        public static var claudeFolderNeeded: String { tr("sessions.claude_folder_needed") }
        public static var claudeFolderChoose: String { tr("sessions.claude_folder_choose") }
        public static var localFastPathTitle: String { tr("sessions.local_fast_path_title") }
        public static var localFastPathOnDetail: String { tr("sessions.local_fast_path_on_detail") }
        public static var localFastPathOffDetail: String { tr("sessions.local_fast_path_off_detail") }
        /// `english: true`: "Codex session" whatever the UI language, for the
        /// English sessions export with "Hide personal information" on.
        public static func rowFallbackLabel(_ a0: String, english: Bool = false) -> String {
            tr("sessions.row_fallback_label", english: english, a0)
        }
        public static func rowLabelOnDevice(_ a0: String, _ a1: String) -> String { tr("sessions.row_label_on_device", a0, a1) }
        public static func rowLocalLabel(_ a0: String) -> String { tr("sessions.row_local_label", a0) }
        public static func rowInAppTerminalLabel(_ a0: String) -> String { tr("sessions.row_in_app_terminal_label", a0) }
        public static var transportLocal: String { tr("sessions.transport_local") }
        public static var transportLocalHelp: String { tr("sessions.transport_local_help") }
        public static var transportHelperRestarted: String { tr("sessions.transport_helper_restarted") }
        public static var transportStaleHelp: String { tr("sessions.transport_stale_help") }
        public static var rowNotControllable: String { tr("sessions.row_not_controllable") }
        public static var rowTapToControl: String { tr("sessions.row_tap_to_control") }
        public static var previewHeaderCodex: String { tr("sessions.preview_header_codex") }
        public static var previewHeaderGemini: String { tr("sessions.preview_header_gemini") }
        public static var previewHeaderClaude: String { tr("sessions.preview_header_claude") }
        public static var tierBadgeRecentActivity: String { tr("sessions.tier_badge_recent_activity") }
        public static var tierBadgeRecent: String { tr("sessions.tier_badge_recent") }
        /// `english: true` as for `rowFallbackLabel`.
        public static func rowProcessLabel(_ a0: String, english: Bool = false) -> String {
            tr("sessions.row_process_label", english: english, a0)
        }
        public static var managedSectionHeader: String { tr("sessions.managed_section_header") }
        public static var diagnosticsInodeHint: String { tr("sessions.diagnostics_inode_hint") }
        public static var previewEmptyClaude: String { tr("sessions.preview_empty_claude") }
        public static var previewThinkingClaude: String { tr("sessions.preview_thinking_claude") }
        public static var previewEmptyCodex: String { tr("sessions.preview_empty_codex") }
        public static var previewEmptyGemini: String { tr("sessions.preview_empty_gemini") }
        public static func oauthFloorBlocked(_ a0: String, _ a1: String) -> String { tr("sessions.oauth_floor_blocked", a0, a1) }
        public static func wrappedAttachFailed(_ a0: String) -> String { tr("sessions.wrapped_attach_failed", a0) }
        public static func actionHelperUnavailable(_ a0: String) -> String { tr("sessions.action_helper_unavailable", a0) }
        public static var approvalSessionNotOwned: String { tr("sessions.approval_session_not_owned") }
        // Mac-perspective failures of the Mac's OWN session control. The
        // `remote.*` equivalents are written for the iPhone ("This Mac lets this
        // iPhone watch only") and read wrong shown on the Mac about itself.
        public static var errRuntimeRestricted: String { tr("sessions.err_runtime_restricted") }
        public static var errUnauthenticated: String { tr("sessions.err_unauthenticated") }
        public static var errHelperNeedsUpdate: String { tr("sessions.err_helper_needs_update") }
        public static var errHelperConnectionLost: String { tr("sessions.err_helper_connection_lost") }
        public static var errNotControllable: String { tr("sessions.err_not_controllable") }
        public static var errApprovalGone: String { tr("sessions.err_approval_gone") }
    }

    /// 1.66: the session notebook on the Sessions tab and in its own window
    /// (`SessionWorkbenchView`), its invitation, and its switch in
    /// Settings › Privacy.
    public enum sessionNotebook {
        public static var title: String { tr("session_notebook.title") }
        public static var windowTitle: String { tr("session_notebook.window_title") }
        public static var inviteTitle: String { tr("session_notebook.invite_title") }
        public static var inviteBody: String { tr("session_notebook.invite_body") }
        public static var inviteReadsTitle: String { tr("session_notebook.invite_reads_title") }
        public static var inviteReads: String { tr("session_notebook.invite_reads") }
        public static var inviteStaysTitle: String { tr("session_notebook.invite_stays_title") }
        public static var inviteStays: String { tr("session_notebook.invite_stays") }
        public static var inviteTurnOn: String { tr("session_notebook.invite_turn_on") }
        public static var inviteNotNow: String { tr("session_notebook.invite_not_now") }
        public static var inviteLater: String { tr("session_notebook.invite_later") }
        public static func onlyWaiting(_ count: Int) -> String { tr("session_notebook.only_waiting", count) }
        public static var onlyWaitingHelp: String { tr("session_notebook.only_waiting_help") }
        public static func showAutomated(_ count: Int) -> String { tr("session_notebook.show_automated", count) }
        public static var showAutomatedHelp: String { tr("session_notebook.show_automated_help") }
        public static var filterPlaceholder: String { tr("session_notebook.filter_placeholder") }
        public static var openInWindow: String { tr("session_notebook.open_in_window") }
        public static var keepOnTop: String { tr("session_notebook.keep_on_top") }
        public static var noFolder: String { tr("session_notebook.no_folder") }
        public static func doneSection(_ count: Int) -> String { tr("session_notebook.done_section", count) }
        public static var worktree: String { tr("session_notebook.worktree") }
        public static var worktreeHelp: String { tr("session_notebook.worktree_help") }
        /// "Claude session", for a session with no title.
        public static func untitled(_ tool: String) -> String { tr("session_notebook.untitled", tool) }
        public static var stateWorking: String { tr("session_notebook.state_working") }
        public static var stateWorkingCodexHelp: String { tr("session_notebook.state_working_codex_help") }
        public static var stateNeedsApproval: String { tr("session_notebook.state_needs_approval") }
        public static var stateAskedQuestion: String { tr("session_notebook.state_asked_question") }
        public static var stateFinishedTurn: String { tr("session_notebook.state_finished_turn") }
        public static var stateInterrupted: String { tr("session_notebook.state_interrupted") }
        /// Claude Code says the session waits, but not for what.
        public static var stateNeedsYou: String { tr("session_notebook.state_needs_you") }
        public static var stateNeedsYouHelp: String { tr("session_notebook.state_needs_you_help") }
        public static var stateToolOrApproval: String { tr("session_notebook.state_tool_or_approval") }
        public static var stateToolOrApprovalHelp: String { tr("session_notebook.state_tool_or_approval_help") }
        public static var stateErrored: String { tr("session_notebook.state_errored") }
        public static var stateIdle: String { tr("session_notebook.state_idle") }
        public static var stateEnded: String { tr("session_notebook.state_ended") }
        public static func pullRequestNumber(_ number: Int) -> String { tr("session_notebook.pull_request_number", number) }
        public static var pullRequest: String { tr("session_notebook.pull_request") }
        /// "your prompt → its answer".
        public static func exchange(_ prompt: String, _ answer: String) -> String {
            tr("session_notebook.exchange", prompt, answer)
        }
        public static func contextPercent(_ percent: Int) -> String { tr("session_notebook.context_percent", percent) }
        public static func contextTokens(_ tokens: String) -> String { tr("session_notebook.context_tokens", tokens) }
        public static func contextHelp(_ tokens: String, _ window: String) -> String {
            tr("session_notebook.context_help", tokens, window)
        }
        public static var nextStepPlaceholder: String { tr("session_notebook.next_step_placeholder") }
        public static var notesHidden: String { tr("session_notebook.notes_hidden") }
        public static var projectNote: String { tr("session_notebook.project_note") }
        public static var projectNotePlaceholder: String { tr("session_notebook.project_note_placeholder") }
        public static var editProjectNote: String { tr("session_notebook.edit_project_note") }
        public static var pin: String { tr("session_notebook.pin") }
        public static var unpin: String { tr("session_notebook.unpin") }
        public static var markDone: String { tr("session_notebook.mark_done") }
        public static var markNotDone: String { tr("session_notebook.mark_not_done") }
        public static var actions: String { tr("session_notebook.actions") }
        public static var copyResume: String { tr("session_notebook.copy_resume") }
        public static var openInClaude: String { tr("session_notebook.open_in_claude") }
        public static var openInCodex: String { tr("session_notebook.open_in_codex") }
        public static var showFolder: String { tr("session_notebook.show_folder") }
        public static var openPullRequest: String { tr("session_notebook.open_pull_request") }
        public static var copySessionID: String { tr("session_notebook.copy_session_id") }
        public static var copyHandOff: String { tr("session_notebook.copy_hand_off") }
        /// The menu section over `copyHandOff`.
        public static var handOffWarning: String { tr("session_notebook.hand_off_warning") }
        public static var copied: String { tr("session_notebook.copied") }
        public static var showDetails: String { tr("session_notebook.show_details") }
        public static var hideDetails: String { tr("session_notebook.hide_details") }
        public static var lastPrompt: String { tr("session_notebook.last_prompt") }
        public static var lastAnswer: String { tr("session_notebook.last_answer") }
        public static var usage: String { tr("session_notebook.usage") }
        public static var readOnly: String { tr("session_notebook.read_only") }
        public static var saveFailed: String { tr("session_notebook.save_failed") }
        public static var empty: String { tr("session_notebook.empty") }
        public static var emptyWaiting: String { tr("session_notebook.empty_waiting") }
        public static var emptyFilter: String { tr("session_notebook.empty_filter") }
        public static var reading: String { tr("session_notebook.reading") }
        public static var emptyOnlyAutomated: String { tr("session_notebook.empty_only_automated") }
        public static func allSessions(_ count: Int) -> String { tr("session_notebook.all_sessions", count) }
        public static var pinned: String { tr("session_notebook.pinned") }
        public static var settingsToggle: String { tr("session_notebook.settings_toggle") }
        public static var settingsDetail: String { tr("session_notebook.settings_detail") }
        public static var settingsNeedsScan: String { tr("session_notebook.settings_needs_scan") }
        public static var deleteAll: String { tr("session_notebook.delete_all") }
        public static var deleteTitle: String { tr("session_notebook.delete_title") }
        public static var deleteBody: String { tr("session_notebook.delete_body") }
        public static var deleteBodyReadOnly: String { tr("session_notebook.delete_body_read_only") }
        public static var deleteFailed: String { tr("session_notebook.delete_failed") }
    }

    /// 1.67: the banners about sessions (`SessionBanners`, and `managed…` for
    /// those CLI Pulse started, `ManagedApprovalBanners`). `tool` is "Claude"
    /// or, for those, "Codex".
    public enum sessionBanner {
        public static func needsApproval(_ tool: String) -> String { tr("session_banner.needs_approval", tool) }
        public static func question(_ tool: String) -> String { tr("session_banner.question", tool) }
        public static func error(_ tool: String) -> String { tr("session_banner.error", tool) }
        public static func finished(_ tool: String) -> String { tr("session_banner.finished", tool) }
        public static func managedNeedsApproval(_ tool: String) -> String {
            tr("session_banner.managed_needs_approval", tool)
        }
        /// `project`, and that the helper denies what nobody answers.
        public static func managedBody(_ project: String) -> String { tr("session_banner.managed_body", project) }
    }


    // MARK: - Alerts

    public enum alerts {
        public static var title: String { tr("alerts.title") }
        public static var allClear: String { tr("alerts.all_clear") }
        public static var noAlerts: String { tr("alerts.no_alerts") }
        public static var noUnresolved: String { tr("alerts.no_unresolved") }
        public static var noMatching: String { tr("alerts.no_matching") }
        public static var open: String { tr("alerts.open") }
        public static var resolved: String { tr("alerts.resolved") }
        public static var all: String { tr("alerts.all") }
        public static var filter: String { tr("alerts.filter") }
        public static var ack: String { tr("alerts.ack") }
        public static var acknowledge: String { tr("alerts.acknowledge") }
        public static var resolve: String { tr("alerts.resolve") }
        public static var snooze: String { tr("alerts.snooze") }
        public static func snoozeMinutes(_ minutes: Int) -> String { tr("alerts.snooze_minutes", minutes) }
        public static var created: String { tr("alerts.created") }
        public static var related: String { tr("alerts.related") }
        public static var actions: String { tr("alerts.actions") }
        public static var severityCritical: String { tr("alerts.severity_critical") }
        public static var severityWarning: String { tr("alerts.severity_warning") }
        public static func unresolvedCount(_ count: Int) -> String { tr("alerts.unresolved_count", count) }
        public static var resolveAll: String { tr("alerts.resolve_all") }
        public static func snoozeShort(_ a0: Int) -> String { tr("alerts.snooze_short", a0) }
        public static func criticalCountBadge(_ a0: Int) -> String { tr("alerts.critical_count_badge", a0) }
        public static func warningCountBadge(_ a0: Int) -> String { tr("alerts.warning_count_badge", a0) }
    }

    // MARK: - Settings

    public enum settings {
        public static var title: String { tr("settings.title") }
        public static var account: String { tr("settings.account") }
        public static var general: String { tr("settings.general") }
        public static var server: String { tr("settings.server") }
        public static var serverName: String { tr("settings.server_name") }
        public static var status: String { tr("settings.status") }
        public static var connected: String { tr("settings.connected") }
        /// 1.60: the row under Status in Settings › General › Connection.
        public static var lastUpload: String { tr("settings.last_upload") }
        /// Its value before this Mac's first upload for the account.
        public static var lastUploadNever: String { tr("settings.last_upload_never") }
        /// The line under it when the last attempt failed: "(5m ago)".
        public static func lastUploadFailed(_ when: String) -> String { tr("settings.last_upload_failed", when) }
        /// The same with the HTTP status the server answered.
        public static func lastUploadFailedHTTP(_ status: Int, _ when: String) -> String {
            tr("settings.last_upload_failed_http", status, when)
        }
        /// 1.65: under it, why the last refresh sent no daily usage.
        public static var uploadWaitingAccess: String { tr("settings.upload_waiting_access") }
        public static var uploadNothingFound: String { tr("settings.upload_nothing_found") }
        /// 1.65: in Settings › Connection, signed in on a Mac that is not paired.
        public static var unpairedSyncHint: String { tr("settings.unpaired_sync_hint") }
        public static var disconnected: String { tr("settings.disconnected") }
        public static var paired: String { tr("settings.paired") }
        public static var notPaired: String { tr("settings.not_paired") }
        public static var connection: String { tr("settings.connection") }
        public static var refreshCadence: String { tr("settings.refresh_cadence") }
        public static var refreshInterval: String { tr("settings.refresh_interval") }
        public static var refreshAdaptive: String { tr("settings.refresh_adaptive") }
        /// One of the fixed refresh intervals, in minutes, as short as a segment
        /// needs: "5 min", "5 分钟", "5分", "5분".
        public static func refreshMinutesShort(_ minutes: Int) -> String { tr("settings.refresh_minutes_short", minutes) }
        public static var currency: String { tr("settings.currency") }
        public static var subscription: String { tr("settings.subscription") }
        public static var currentPlan: String { tr("settings.current_plan") }
        public static var manageSubscription: String { tr("settings.manage_subscription") }
        public static var upgradePro: String { tr("settings.upgrade_pro") }
        public static var providers: String { tr("settings.providers") }
        public static var devices: String { tr("settings.devices") }
        public static var dataRetention: String { tr("settings.data_retention") }
        public static var days: String { tr("settings.days") }
        public static var notifications: String { tr("settings.notifications") }
        public static var desktopNotifications: String { tr("settings.desktop_notifications") }
        public static var desktopNotificationsHint: String { tr("settings.desktop_notifications_hint") }
        public static var sessionQuotaNotifications: String { tr("settings.session_quota_notifications") }
        public static var sessionQuotaHint: String { tr("settings.session_quota_hint") }
        public static var sessionWaitingNotifications: String { tr("settings.session_waiting_notifications") }
        public static var sessionWaitingHint: String { tr("settings.session_waiting_hint") }
        public static var sessionFinishedNotifications: String { tr("settings.session_finished_notifications") }
        public static var sessionFinishedHint: String { tr("settings.session_finished_hint") }
        public static var sessionNotificationsNeedNotebook: String { tr("settings.session_notifications_need_notebook") }
        public static var notificationsDenied: String { tr("settings.notifications_denied") }
        public static var openNotificationSettings: String { tr("settings.open_notification_settings") }
        public static var notificationsNotAsked: String { tr("settings.notifications_not_asked") }
        public static var allowNotifications: String { tr("settings.allow_notifications") }
        public static var alertNotifications: String { tr("settings.alert_notifications") }
        public static var sessionQuotaAlerts: String { tr("settings.session_quota_alerts") }
        public static var checkProviderStatus: String { tr("settings.check_provider_status") }
        public static var costTracking: String { tr("settings.cost_tracking") }
        public static var display: String { tr("settings.display") }
        public static var showCostEstimates: String { tr("settings.show_cost_estimates") }
        public static var reorderProviders: String { tr("settings.reorder_providers") }
        public static var reorderHint: String { tr("settings.reorder_hint") }
        public static var firstAccountHint: String { tr("settings.first_account_hint") }
        public static var manageProviders: String { tr("settings.manage_providers") }
        public static var advanced: String { tr("settings.advanced") }
        public static var hidePersonalInfo: String { tr("settings.hide_personal_info") }
        /// The line under the switch on iPhone and iPad: what it hides there,
        /// and what it does not (the Mac's own line is `advanced.hidePersonalInfoHelp`).
        public static var hidePersonalInfoIPhoneHint: String { tr("settings.hide_personal_info_iphone_hint") }
        public static var forceRefresh: String { tr("settings.force_refresh") }
        public static var about: String { tr("settings.about") }
        public static var version: String { tr("settings.version") }
        public static var build: String { tr("settings.build") }
        public static var privacyPolicy: String { tr("settings.privacy_policy") }
        public static var termsOfUse: String { tr("settings.terms_of_use") }
        public static var github: String { tr("settings.github") }
        public static var signOut: String { tr("settings.sign_out") }
        public static var signIn: String { tr("settings.sign_in") }
        public static var signInEmail: String { tr("settings.sign_in_email") }
        public static var signInHint: String { tr("settings.sign_in_hint") }
        public static var appearance: String { tr("settings.appearance") }
        public static var appearanceSystem: String { tr("settings.appearance_system") }
        public static var appearanceLight: String { tr("settings.appearance_light") }
        public static var appearanceDark: String { tr("settings.appearance_dark") }
        public static var email: String { tr("settings.email") }
        public static var name: String { tr("settings.name") }
        public static var showCostSummary: String { tr("settings.show_cost_summary") }
        public static var showCostSummaryHint: String { tr("settings.show_cost_summary_hint") }
        public static var autoPollStatus: String { tr("settings.auto_poll_status") }
        public static var quotaAlertThresholds: String { tr("settings.quota_alert_thresholds") }
        public static var quotaAlertThresholdsHint: String { tr("settings.quota_alert_thresholds_hint") }
        public static func warningPct(_ pct: Int) -> String { tr("settings.warning_pct", pct) }
        public static func criticalPct(_ pct: Int) -> String { tr("settings.critical_pct", pct) }
        public static func warningThresholdPct(_ pct: Int) -> String { tr("settings.warning_threshold_pct", pct) }
        public static func criticalThresholdPct(_ pct: Int) -> String { tr("settings.critical_threshold_pct", pct) }
        public static var resetThresholdsDefaults: String { tr("settings.reset_thresholds_defaults") }
        public static var reset: String { tr("settings.reset") }
        public static var privacy: String { tr("settings.privacy") }
        public static var testWebhook: String { tr("settings.test_webhook") }
        public static var remoteControl: String { tr("settings.remote_control") }
        public static var remoteControlIPhoneHint: String { tr("settings.remote_control_iphone_hint") }
        public static var privacyRedactedHint: String { tr("settings.privacy_redacted_hint") }
        public static var localOnlyMode: String { tr("settings.local_only_mode") }
        public static var localOnlyModeHint: String { tr("settings.local_only_mode_hint") }
        public static var skipClaudeKeychain: String { tr("settings.skip_claude_keychain") }
        public static var skipClaudeKeychainForced: String { tr("settings.skip_claude_keychain_forced") }
        public static var skipClaudeKeychainHint: String { tr("settings.skip_claude_keychain_hint") }
        public static var renewClaudeSignIn: String { tr("settings.renew_claude_sign_in") }
        public static var renewClaudeSignInHint: String { tr("settings.renew_claude_sign_in_hint") }
        public static var renewClaudeSignInUnavailable: String { tr("settings.renew_claude_sign_in_unavailable") }
        /// Under the Claude keychain switches: the LoginItem helper said it skips
        /// the item too (`HelperClaudeKeychainConfirmation.confirmed`).
        public static var claudeKeychainHelperConfirmed: String { tr("settings.claude_keychain_helper_confirmed") }
        /// A switch is on and the helper runs, but it has not said so yet.
        public static var claudeKeychainHelperUnconfirmed: String { tr("settings.claude_keychain_helper_unconfirmed") }
        /// Under the Claude keychain switches, while a Companion CLI that does not
        /// read them answers on this Mac (`CompanionAnswerCoverage`). The argument
        /// is `CompanionAnswerCoverage.versionLabel`.
        public static func companionIgnoresSwitches(_ version: String) -> String { tr("settings.companion_ignores_switches", version) }
        public static var blockClaudeOnOutdatedHelper: String { tr("settings.block_claude_on_outdated_helper") }
        public static var blockClaudeOnOutdatedHelperHint: String { tr("settings.block_claude_on_outdated_helper_hint") }
        public static func pushRegistrationFailed(_ a0: String) -> String { tr("settings.push_registration_failed", a0) }
    }

    // MARK: - Auth

    public enum auth {
        public static var title: String { tr("auth.title") }
        public static var subtitle: String { tr("auth.subtitle") }
        public static var or: String { tr("auth.or") }
        public static var tryDemo: String { tr("auth.try_demo") }
        /// The account name Demo shows in Settings. A real account's name is
        /// the user's own data and never goes through here.
        public static var demoUserName: String { tr("auth.demo_user_name") }
        public static var welcome: String { tr("auth.welcome") }
        public static var watchHint: String { tr("auth.watch_hint") }
        public static var sendCode: String { tr("auth.send_code") }
        public static var verifyCode: String { tr("auth.verify_code") }
        public static var enterCode: String { tr("auth.enter_code") }
        public static var codeSent: String { tr("auth.code_sent") }
        public static func codeSentTo(_ email: String) -> String { tr("auth.code_sent_to", email) }
        public static var resendCode: String { tr("auth.resend_code") }
        public static var backToEmail: String { tr("auth.back_to_email") }
        public static var codePlaceholder: String { tr("auth.code_placeholder") }
        public static var passwordOptional: String { tr("auth.password_optional") }
        public static var passwordPlaceholder: String { tr("auth.password_placeholder") }
        public static var signInGoogle: String { tr("auth.sign_in_google") }
        public static var signInGithub: String { tr("auth.sign_in_github") }
        /// Apple's own button title, for the iPhone's line on how to sign in on
        /// the Mac (`MacSignInGuide`). The buttons themselves are Apple's.
        public static var signInApple: String { tr("auth.sign_in_apple") }
        /// Over the iPhone's and iPad's Overview in Demo, with a button that
        /// leaves it for the sign-in screen.
        public static var demoHint: String { tr("auth.demo_hint") }
        public static var signInCancelled: String { tr("auth.sign_in_cancelled") }
        public static var signInFailedGeneric: String { tr("auth.sign_in_failed_generic") }
        public static var signInFailedStateMismatch: String { tr("auth.sign_in_failed_state_mismatch") }
        public static var linkCancelled: String { tr("auth.link_cancelled") }
        public static var linkFailedGeneric: String { tr("auth.link_failed_generic") }
        public static var linkFailedStateMismatch: String { tr("auth.link_failed_state_mismatch") }
        public static var passwordSignIn: String { tr("auth.password_sign_in") }
        public static var useEmailCode: String { tr("auth.use_email_code") }
        public static var usePassword: String { tr("auth.use_password") }
        public static var passwordLabel: String { tr("auth.password_label") }
        // iter14: minimum-friction escape from the macOS signed-out
        // SettingsTab. iter17 renamed the keys from
        // `continue_without_account` → `use_local_mode` to match the
        // upgraded semantics: the button now actually opts the user
        // into the unauthenticated local scanner path
        // (`AppState.continueWithoutAccount()`), not just a tab switch.
        public static var useLocalMode: String { tr("auth.use_local_mode") }
        public static var useLocalModeHint: String { tr("auth.use_local_mode_hint") }
        public static var watchPhonePrompt: String { tr("auth.watch_phone_prompt") }
        public static var watchPhoneUnreachable: String { tr("auth.watch_phone_unreachable") }
        public static var watchCompleteSignIn: String { tr("auth.watch_complete_sign_in") }
        public static var watchEmailFallback: String { tr("auth.watch_email_fallback") }
        public static var appleNoToken: String { tr("auth.apple_no_token") }
        public static var appleNonceFailed: String { tr("auth.apple_nonce_failed") }
        public static var errorInvalidResponse: String { tr("auth.error_invalid_response") }
        public static var errorSessionExpired: String { tr("auth.error_session_expired") }
        public static var errorNotSignedIn: String { tr("auth.error_not_signed_in") }
        public static var errorKeychainDialogOpen: String { tr("auth.error_keychain_dialog_open") }
    }

    // MARK: - Signing in on the Mac

    /// `MacSignInFlow`'s window and the form beside it.
    public enum macSignIn {
        public static var sameAccountHint: String { tr("mac_sign_in.same_account_hint") }
        /// Developer ID only: Apple offers it no Sign in with Apple. Names the
        /// iPhone's Settings › Linked Accounts (`account.linkedAccounts`).
        public static var appleElsewhereHint: String { tr("mac_sign_in.apple_elsewhere_hint") }
        public static var windowTitle: String { tr("mac_sign_in.window_title") }
        public static func waitingBrowser(_ brand: String) -> String { tr("mac_sign_in.waiting_browser", brand) }
        public static var waitingApple: String { tr("mac_sign_in.waiting_apple") }
        public static var finishing: String { tr("mac_sign_in.finishing") }
        public static var doneTitle: String { tr("mac_sign_in.done_title") }
        public static func doneAccount(_ email: String) -> String { tr("mac_sign_in.done_account", email) }
        public static var doneBody: String { tr("mac_sign_in.done_body") }
        public static var failedTitle: String { tr("mac_sign_in.failed_title") }
    }

    // MARK: - Server errors

    /// `ServerErrorReason`: what a failed Supabase response means, instead of the
    /// response body. Session expiry reuses `auth.errorSessionExpired`.
    public enum serverError {
        public static var codeInvalidOrExpired: String { tr("server_error.code_invalid_or_expired") }
        public static var rateLimited: String { tr("server_error.rate_limited") }
        public static var invalidCredentials: String { tr("server_error.invalid_credentials") }
        public static var invalidEmail: String { tr("server_error.invalid_email") }
        public static var invalidInput: String { tr("server_error.invalid_input") }
        public static var identityAlreadyLinked: String { tr("server_error.identity_already_linked") }
        public static var lastIdentity: String { tr("server_error.last_identity") }
        public static var linkingDisabled: String { tr("server_error.linking_disabled") }
        public static var timeout: String { tr("server_error.timeout") }
        public static func unavailable(_ status: Int) -> String { tr("server_error.unavailable", status) }
        public static func failed(_ status: Int) -> String { tr("server_error.failed", status) }
        public static var network: String { tr("server_error.network") }
        /// `ServerErrorReason.deviceNotPaired`: only the Mac's helper hits it.
        /// Names the action (set up cloud sync), not a pairing button: Settings
        /// shows Set Up Cloud Sync only while `profiles.paired` is false, and the
        /// account can stay paired after this Mac's device row is gone.
        public static var deviceNotPaired: String { tr("server_error.device_not_paired") }
    }

    // MARK: - Subscription

    public enum subscription {
        public static var title: String { tr("subscription.title") }
        public static var proTitle: String { tr("subscription.pro_title") }
        public static var unlock: String { tr("subscription.unlock") }
        public static var monthly: String { tr("subscription.monthly") }
        public static var yearly: String { tr("subscription.yearly") }
        /// `percent` comes from `PaywallPricing.yearlySavingPercent`,
        /// never from a literal — see that type for what a literal cost.
        public static func yearlySave(_ percent: Int) -> String {
            tr("subscription.yearly_save", "\(percent)%")
        }
        public static var popular: String { tr("subscription.popular") }
        public static var notAvailable: String { tr("subscription.not_available") }
        public static var restore: String { tr("subscription.restore") }
        public static var free: String { tr("subscription.free") }
        public static var pro: String { tr("subscription.pro") }
        public static var team: String { tr("subscription.team") }
        public static var freeDescription: String { tr("subscription.free_description") }
        public static var proDescription: String { tr("subscription.pro_description") }
        public static var teamDescription: String { tr("subscription.team_description") }
        public static var everythingInPro: String { tr("subscription.everything_in_pro") }
        public static var unlimitedProviders: String { tr("subscription.unlimited_providers") }
        // v1.51 — the one paid benefit that a code path both withholds from
        // free AND can actually deliver to a payer:
        // `UsageOverviewWidget:30`, `ProviderUsageWidget:28`,
        // `LockScreenWidget:32`.
        //
        // `subscription.team_workspaces` was drafted here and pulled before
        // merge. `TeamView` really did gate on `isProOrAbove`, so it passed
        // the "is it withheld from free?" test — but a production check found
        // that of the nine team RPCs the client called, only `my_teams` was
        // deployed. `create_team`, `invite_member`, `accept_invite`,
        // `team_details`, `update_member_role`, `remove_member` and
        // `team_usage_summary` did not exist in the live database, so a Pro
        // subscriber who tapped "Create Team" would get an error. Withheld
        // from free is not the same as delivered to paid, and only the second
        // one makes a bullet honest. v1.52.1 deleted the view; the lesson is
        // why this comment stays.
        public static var homeScreenWidgets: String { tr("subscription.home_screen_widgets") }
        // v1.52 — shown to Developer ID / Homebrew installs, which are granted
        // Pro Lifetime by the channel rather than by a purchase.
        public static var channelGrant: String { tr("subscription.channel_grant") }
        // REMOVED in v1.51 — `subscription.priority_alerts`,
        // `subscription.cost_analytics`, `subscription.shared_alerts`,
        // `subscription.admin_controls`, `subscription.team_dashboards`
        // named features that do not exist, and
        // `subscription.up_to_5_devices`, `subscription.unlimited_devices`,
        // `subscription.data_retention_90`, `subscription.data_retention_365`
        // named limits that nothing enforces. Do not reintroduce a key here
        // without a matching entry in `scripts/paywall_claims.allow`.
        public static var perYear: String { tr("subscription.per_year") }
        public static var perMonth: String { tr("subscription.per_month") }
        public static var upgradePro: String { tr("subscription.upgrade_pro") }
        public static var switchPro: String { tr("subscription.switch_pro") }
        public static var loadingPlans: String { tr("subscription.loading_plans") }
        public static var unavailable: String { tr("subscription.unavailable") }
        public static var retry: String { tr("subscription.retry") }
        public static var viewAllPlans: String { tr("subscription.view_all_plans") }
        public static var billing: String { tr("subscription.billing") }
        // v1.14: Pro Lifetime IAP strings
        public static var lifetime: String { tr("subscription.lifetime") }
        public static var lifetimeDescription: String { tr("subscription.lifetime_description") }
        public static var lifetimeOwned: String { tr("subscription.lifetime_owned") }
        public static var oneTime: String { tr("subscription.one_time") }
        public static var oneTimeBadge: String { tr("subscription.one_time_badge") }
        public static var buyLifetime: String { tr("subscription.buy_lifetime") }
        public static func storePlansNotOffered(_ a0: Int) -> String { tr("subscription.store_plans_not_offered", a0) }
        public static var storeReturnedNoPlans: String { tr("subscription.store_returned_no_plans") }
        public static var storeRequestFailed: String { tr("subscription.store_request_failed") }
        public static var tierCheckInProgress: String { tr("subscription.tier_check_in_progress") }
        public static func tierCheckIncomplete(_ a0: String) -> String { tr("subscription.tier_check_incomplete", a0) }
        public static func storeDiagnostic(_ a0: String) -> String { tr("subscription.store_diagnostic", a0) }
        public static var proMonthly: String { tr("subscription.pro_monthly") }
        public static var proYearly: String { tr("subscription.pro_yearly") }
    }

    // MARK: - About

    public enum about {
        public static var title: String { tr("about.title") }
        public static var description: String { tr("about.description") }
        public static var copyright: String { tr("about.copyright") }
        public static var reportIssue: String { tr("about.report_issue") }
    }

    // MARK: - Widgets

    public enum widget {
        public static var usageTitle: String { tr("widget.usage_title") }
        public static var usageDescription: String { tr("widget.usage_description") }
        public static var overviewTitle: String { tr("widget.overview_title") }
        public static var overviewDescription: String { tr("widget.overview_description") }
        public static var appName: String { tr("widget.app_name") }
        public static var noData: String { tr("widget.no_data") }
        public static var noProviderData: String { tr("widget.no_provider_data") }
        public static var used: String { tr("widget.used") }
        public static var signInToView: String { tr("widget.sign_in_to_view") }
        /// Home Screen gauge widget. `usageDescription` says "on your Lock Screen"
        /// and belongs to the Lock Screen widget.
        public static var providerUsageDescription: String { tr("widget.provider_usage_description") }
        public static func alertsSummary(_ count: Int) -> String {
            count == 1 ? tr("widget.alerts_summary_one", count) : tr("widget.alerts_summary", count)
        }
        public static func percentLeft(_ name: String, _ pct: Int) -> String { tr("widget.percent_left", name, pct) }
        public static var quotaFallback: String { tr("widget.quota_fallback") }
        public static var proLockedTitle: String { tr("widget.pro_locked_title") }
        public static var proLockedSubtitle: String { tr("widget.pro_locked_subtitle") }
        // Countdown per-provider window labels (5h session / weekly)
        public static var window5h: String { tr("widget.window_5h") }
        public static var windowWeekly: String { tr("widget.window_weekly") }
        public static var complicationDescription: String { tr("widget.complication_description") }
    }

    // MARK: - Time

    public enum time {
        public static var justNow: String { tr("time.just_now") }
        public static var ago: String { tr("time.ago") }
        public static func seconds(_ a0: Int) -> String { tr("time.seconds_fmt", a0) }
        public static func minutesAgo(_ a0: Int) -> String { tr("time.minutes_ago", a0) }
        public static func hoursAgo(_ a0: Int) -> String { tr("time.hours_ago", a0) }
        public static func daysAgo(_ a0: Int) -> String { tr("time.days_ago", a0) }
        public static var inLessThanMinute: String { tr("time.in_less_than_minute") }
        public static func inMinutes(_ a0: Int) -> String { tr("time.in_minutes", a0) }
        public static func inHoursMinutes(_ a0: Int, _ a1: Int) -> String { tr("time.in_hours_minutes", a0, a1) }
        public static func inHours(_ a0: Int) -> String { tr("time.in_hours", a0) }
        public static func inDaysHours(_ a0: Int, _ a1: Int) -> String { tr("time.in_days_hours", a0, a1) }
        public static func inDays(_ a0: Int) -> String { tr("time.in_days", a0) }
    }

    // MARK: - Account

    public enum account {
        public static var deleteAccount: String { tr("account.delete_account") }
        public static var deleteConfirmTitle: String { tr("account.delete_confirm_title") }
        public static var deleteConfirmMessage: String { tr("account.delete_confirm_message") }
        public static var unlimited: String { tr("account.unlimited") }
        public static var linkedAccounts: String { tr("account.linked_accounts") }
        public static var linkedAccountsFooter: String { tr("account.linked_accounts_footer") }
        public static var unlinkConfirmTitle: String { tr("account.unlink_confirm_title") }
        public static func unlinkWithProvider(_ provider: String) -> String { tr("account.unlink_with_provider", provider) }
        public static func unlinkMessage(_ provider: String) -> String { tr("account.unlink_message", provider) }
        public static var linkedStatus: String { tr("account.linked_status") }
        public static var notLinkedStatus: String { tr("account.not_linked_status") }
        public static var unlink: String { tr("account.unlink") }
        public static var link: String { tr("account.link") }
        public static var deleteLongMessage: String { tr("account.delete_long_message") }
        public static var deleteContinue: String { tr("account.delete_continue") }
        public static var deleteConfirmStepTitle: String { tr("account.delete_confirm_step_title") }
        public static var deleteConfirmPlaceholder: String { tr("account.delete_confirm_placeholder") }
        public static var deleteConfirmButton: String { tr("account.delete_confirm_button") }
        public static var deleteConfirmStepMessage: String { tr("account.delete_confirm_step_message") }
        // iter10: shown when the delete-account RPC fails on the server.
        public static var deleteFailedTitle: String { tr("account.delete_failed_title") }
        public static var deleteFailedGeneric: String { tr("account.delete_failed_generic") }
        // iter11: shown after the delete-account flow detects a dead
        // session and signs the user out. Surfaced on the login screen
        // (via state.lastError) so the user understands why they were
        // bounced and what to do next.
        public static var deleteSessionExpired: String { tr("account.delete_session_expired") }
        public static var deleting: String { tr("account.deleting") }
    }

    // MARK: - Session Details

    public enum detail {
        public static var provider: String { tr("detail.provider") }
        public static var project: String { tr("detail.project") }
        public static var device: String { tr("detail.device") }
        public static var started: String { tr("detail.started") }
        public static var usage: String { tr("detail.usage") }
        public static var cost: String { tr("detail.cost") }
        public static var requests: String { tr("detail.requests") }
        public static var errors: String { tr("detail.errors") }
        public static var remaining: String { tr("detail.remaining") }
        public static func remainingValue(_ value: String) -> String { tr("detail.remaining_value", value) }
        public static func usageToday(_ value: String) -> String { tr("detail.usage_today", value) }
    }

    // MARK: - Quota Status

    public enum quota {
        public static var low: String { tr("quota.low") }
        public static var moderate: String { tr("quota.moderate") }
        public static var ok: String { tr("quota.ok") }
    }

    // MARK: - Login Placeholders

    public enum login {
        public static var emailPlaceholder: String { tr("login.email_placeholder") }
        public static var namePlaceholder: String { tr("login.name_placeholder") }
    }

    // MARK: - Display Mode

    public enum display {
        public static var icon: String { tr("display.icon") }
        public static var percent: String { tr("display.percent") }
        public static var pace: String { tr("display.pace") }
        public static var mostUsed: String { tr("display.most_used") }
        public static var mode: String { tr("display.mode") }
        public static var mergeMenuBarIcons: String { tr("display.merge_menu_bar_icons") }
        public static var mergeMenuBarHint: String { tr("display.merge_menu_bar_hint") }
        public static var windowBackground: String { tr("display.window_background") }
        public static var windowBackgroundClear: String { tr("display.window_background_clear") }
        public static var windowBackgroundSolid: String { tr("display.window_background_solid") }
        public static var windowBackgroundHint: String { tr("display.window_background_hint") }
        public static var sectionMenuBar: String { tr("display.section_menu_bar") }
        public static var iconDescription: String { tr("display.icon_description") }
        public static var percentDescription: String { tr("display.percent_description") }
        public static var paceDescription: String { tr("display.pace_description") }
        public static var mostUsedDescription: String { tr("display.most_used_description") }
    }

    // MARK: - Status

    public enum status {
        public static var running: String { tr("status.running") }
        public static var idle: String { tr("status.idle") }
        public static var failed: String { tr("status.failed") }
        public static var syncing: String { tr("status.syncing") }
        public static var online: String { tr("status.online") }
        public static var offline: String { tr("status.offline") }
        public static var degraded: String { tr("status.degraded") }
        public static var operational: String { tr("status.operational") }
        public static var down: String { tr("status.down") }
        public static var disabled: String { tr("status.disabled") }
        public static var ended: String { tr("status.ended") }
        public static var partialOutage: String { tr("status.partial_outage") }
        public static var majorOutage: String { tr("status.major_outage") }
        public static var maintenance: String { tr("status.maintenance") }
        public static var unknown: String { tr("status.unknown") }

        /// Map a server status string to its localized display text.
        public static func localized(_ raw: String) -> String {
            switch raw {
            case "Running", "running": return running
            case "Idle", "idle": return idle
            case "Failed", "failed": return failed
            case "Syncing", "syncing": return syncing
            case "Online", "online": return online
            case "Offline", "offline": return offline
            case "Degraded", "degraded": return degraded
            case "Operational", "operational": return operational
            case "Down", "down": return down
            case "Disabled", "disabled": return disabled
            case "Ended", "ended": return ended
            default: return raw
            }
        }
    }

    // MARK: - Badges

    public enum badge {
        public static var free: String { tr("badge.free") }
        public static var pro: String { tr("badge.pro") }
        public static var team: String { tr("badge.team") }
        public static var exact: String { tr("badge.exact") }
        public static var estimated: String { tr("badge.estimated") }
        public static var unavailable: String { tr("badge.unavailable") }
        public static var high: String { tr("badge.high") }
        public static var medium: String { tr("badge.medium") }
        public static var low: String { tr("badge.low") }
        /// The session collection-confidence badge. A bare "高" beside an icon does
        /// not say what is high, so the badge names the measure in every language.
        /// Unknown values keep the raw token, as before.
        public static func confidence(_ raw: String) -> String {
            switch raw {
            case "high": return tr("badge.confidence_high")
            case "medium": return tr("badge.confidence_medium")
            case "low": return tr("badge.confidence_low")
            default: return raw.capitalized
            }
        }
        public static var cloud: String { tr("badge.cloud") }
        public static var local: String { tr("badge.local") }
        public static var aggregator: String { tr("badge.aggregator") }
        public static var ide: String { tr("badge.ide") }
    }

    // MARK: - Local Mode Guide (iter18)

    /// Shown on the macOS Overview tab when the user is in
    /// unauthenticated local mode (post-iter17 "Use local mode"
    /// entry). See `LocalModeGuideCard.swift` for the rendered view.
    public enum localModeGuide {
        public static var title: String { tr("local_mode_guide.title") }
        public static var body: String { tr("local_mode_guide.body") }
        public static var bullet1: String { tr("local_mode_guide.bullet1") }
        public static var bullet3: String { tr("local_mode_guide.bullet3") }
        public static var signInCTA: String { tr("local_mode_guide.sign_in_cta") }
    }

    // MARK: - Welcome Mode Choice (iter19)

    /// Shown on the macOS Overview tab when the user has neither
    /// authenticated nor explicitly chosen local mode. See
    /// `WelcomeModeChoice.swift` for the rendered view.
    public enum welcomeChoice {
        public static var title: String { tr("welcome_choice.title") }
        public static var subtitle: String { tr("welcome_choice.subtitle") }
        public static var signInTitle: String { tr("welcome_choice.sign_in_title") }
        public static var signInBody: String { tr("welcome_choice.sign_in_body") }
        public static var localModeTitle: String { tr("welcome_choice.local_mode_title") }
        public static var localModeBody: String { tr("welcome_choice.local_mode_body") }
        public static var footnote: String { tr("welcome_choice.footnote") }
    }

    // MARK: - First-run visibility (v1.49)

    /// The first-launch window that tells a new user the app is alive and where
    /// it lives. See `FirstRunPresentation` for why silence here was costing
    /// most of the funnel.
    public enum firstRun {
        public static var title: String { tr("first_run.title") }
        public static var body: String { tr("first_run.body") }
        public static var dismiss: String { tr("first_run.dismiss") }
    }

    // MARK: - Onboarding / Sync Setup

    /// The iPhone's and iPad's setup card (`OverviewSyncSetup.MacStep`), and
    /// what a screen says while the account has nothing synced.
    public enum macSetup {
        public static var title: String { tr("mac_setup.title") }
        public static var intro: String { tr("mac_setup.intro") }
        public static var sendLink: String { tr("mac_setup.send_link") }
        /// Sent with the App Store link. Never the account's address.
        public static var shareMessage: String { tr("mac_setup.share_message") }
        public static var stepInstall: String { tr("mac_setup.step_install") }
        public static var stepSignIn: String { tr("mac_setup.step_sign_in") }
        public static var stepUse: String { tr("mac_setup.step_use") }
        public static var sameAppleAccount: String { tr("mac_setup.same_apple_account") }
        /// `section`: `account.linkedAccounts`. A parameter, because the parity
        /// gate cannot type `account.linkedAccounts` inside the `tr` call.
        public static func otherAppleAccount(_ section: String) -> String { tr("mac_setup.other_apple_account", section) }
        public static var silentTitle: String { tr("mac_setup.silent_title") }
        public static func lastSeen(_ when: String) -> String { tr("mac_setup.last_seen", when) }
        /// Also asks for the account: a Mac keeps its pairing through a
        /// sign-out, and sends nothing then.
        public static var stepOpen: String { tr("mac_setup.step_open") }
        public static func checked(_ when: String) -> String { tr("mac_setup.checked", when) }
        public static var emptyHint: String { tr("mac_setup.empty_hint") }
        public static var showSteps: String { tr("mac_setup.show_steps") }
    }

    public enum onboarding {
        public static var howItWorks: String { tr("onboarding.how_it_works") }
        public static var cloudSyncTitle: String { tr("onboarding.cloud_sync_title") }
        public static var setupStepsTitle: String { tr("onboarding.setup_steps_title") }
        public static var localModeTitle: String { tr("onboarding.local_mode_title") }
        public static var localModeDesc: String { tr("onboarding.local_mode_desc") }
        public static var cloudModeTitle: String { tr("onboarding.cloud_mode_title") }
        public static var cloudModeDesc: String { tr("onboarding.cloud_mode_desc") }
        public static var checkSync: String { tr("onboarding.check_sync") }
        public static var setUpSync: String { tr("onboarding.set_up_sync") }
        public static var syncedMode: String { tr("onboarding.synced_mode") }
        public static var notSyncedHint: String { tr("onboarding.not_synced_hint") }
        public static var helperNotConnectedYet: String { tr("onboarding.helper_not_connected_yet") }
    }

    // MARK: - Common

    // MARK: - Telemetry disclosure

    /// The consent basis for a switch that defaults ON.
    ///
    /// These lived as hardcoded English string literals in two SwiftUI views
    /// until v1.52.1 — so a Spanish, Korean or Japanese user was shown an
    /// English explanation of what the app sends, and then opted in by default.
    /// The app ships six catalogues; the one screen that has to be understood
    /// was the one that ignored them.
    ///
    /// `check_telemetry_disclosure_claims.py` binds every field of
    /// `AnonymousInstallPayload` to a phrase that must appear here.
    public enum telemetry {
        public static var disclosureTitle: String { tr("telemetry.disclosure_title") }
        public static var disclosureBody: String { tr("telemetry.disclosure_body") }
        public static var disclosureBodyLocalOnly: String { tr("telemetry.disclosure_body_local_only") }
        public static var notCollected: String { tr("telemetry.not_collected") }
        public static var toggle: String { tr("telemetry.toggle") }
        public static var toggleLocalOnly: String { tr("telemetry.toggle_local_only") }
        public static var gotIt: String { tr("telemetry.got_it") }
        public static var changeLater: String { tr("telemetry.change_later") }
        public static var settingsBody: String { tr("telemetry.settings_body") }
    }

    // MARK: - Integrations

    /// Remote-control M0 (LAN, read-only). en + zh-Hans shipped; the
    /// other four locales fall back to English per key until translated.
    public enum remote {
        public static var title: String { tr("remote.title") }
        public static var nearbyMacs: String { tr("remote.nearby_macs") }
        public static var pairWithMac: String { tr("remote.pair_with_mac") }
        public static var scanHint: String { tr("remote.scan_hint") }
        public static var pasteHint: String { tr("remote.paste_hint") }
        public static var compareCode: String { tr("remote.compare_code") }
        public static var approveOnMac: String { tr("remote.approve_on_mac") }
        public static var paired: String { tr("remote.paired") }
        public static var notPaired: String { tr("remote.not_paired") }
        public static var readyToPair: String { tr("remote.ready_to_pair") }
        public static var forget: String { tr("remote.forget") }
        public static var readOnly: String { tr("remote.read_only") }
        public static var connecting: String { tr("remote.connecting") }
        public static var connected: String { tr("remote.connected") }
        public static var disconnected: String { tr("remote.disconnected") }
        public static var noSessions: String { tr("remote.no_sessions") }
        public static var noMacs: String { tr("remote.no_macs") }
        public static var localNetworkDenied: String { tr("remote.local_network_denied") }
        public static var openSettings: String { tr("remote.open_settings") }
        public static var pairingSucceeded: String { tr("remote.pairing_succeeded") }
        public static var pairingFailed: String { tr("remote.pairing_failed") }
        public static var qrExpired: String { tr("remote.qr_expired") }
        public static var helperDown: String { tr("remote.helper_down") }
        public static var sessions: String { tr("remote.sessions") }
        public static var done: String { tr("remote.done") }
        public static var cancel: String { tr("remote.cancel") }
        public static var newSession: String { tr("remote.new_session") }
        public static var connectByAddress: String { tr("remote.connect_by_address") }
        public static var addressHint: String { tr("remote.address_hint") }
        public static var addressPlaceholder: String { tr("remote.address_placeholder") }
        public static var addressInvalid: String { tr("remote.address_invalid") }
        public static var savedAddress: String { tr("remote.saved_address") }
        public static var reachableAt: String { tr("remote.reachable_at") }
        public static var tailnetHint: String { tr("remote.tailnet_hint") }
        public static var lanOnlyHint: String { tr("remote.lan_only_hint") }
        public static var noSessionsControl: String { tr("remote.no_sessions_control") }
        public static var noProviders: String { tr("remote.no_providers") }
        public static var provider: String { tr("remote.provider") }
        public static var workingDirectory: String { tr("remote.working_directory") }
        public static var recentDirectories: String { tr("remote.recent_directories") }
        public static var alsoOpenOnClaude: String { tr("remote.also_open_on_claude") }
        public static var claudeTranscriptNotice: String { tr("remote.claude_transcript_notice") }
        public static var openOnClaude: String { tr("remote.open_on_claude") }
        public static var claudeSignInHint: String { tr("remote.claude_sign_in_hint") }
        public static var start: String { tr("remote.start") }
        public static var stop: String { tr("remote.stop") }
        public static var approve: String { tr("remote.approve") }
        public static var reject: String { tr("remote.reject") }
        public static var awaitingApproval: String { tr("remote.awaiting_approval") }
        public static var approvalExpired: String { tr("remote.approval_expired") }
        public static var controlOffOnMac: String { tr("remote.control_off_on_mac") }
        public static var watchOnlyLink: String { tr("remote.watch_only_link") }
        public static var startFailed: String { tr("remote.start_failed") }
        public static var sessionEnded: String { tr("remote.session_ended") }

        // Said instead of an error's own description. See
        // `LANRemoteFailureText`, which is the only caller.
        public static var errMacUnreachable: String { tr("remote.err_mac_unreachable") }
        public static var errPairingLost: String { tr("remote.err_pairing_lost") }
        public static var errPairingDeclined: String { tr("remote.err_pairing_declined") }
        public static var errInsecureConnection: String { tr("remote.err_insecure_connection") }
        public static var errMacNeedsUpdate: String { tr("remote.err_mac_needs_update") }
        public static var errTooFast: String { tr("remote.err_too_fast") }
        public static var errUnexpected: String { tr("remote.err_unexpected") }
        public static var errNotAPairingCode: String { tr("remote.err_not_a_pairing_code") }
        public static var allowPairedIphones: String { tr("remote.allow_paired_iphones") }
        public static var macPrivacyExplainer: String { tr("remote.mac_privacy_explainer") }
        public static var pairAnIphone: String { tr("remote.pair_an_iphone") }
        public static var copied: String { tr("remote.copied") }
        public static var copy: String { tr("remote.copy") }
        public static var controlToggle: String { tr("remote.control_toggle") }
        public static var controlToggleHelp: String { tr("remote.control_toggle_help") }
        public static var statusUnavailable: String { tr("remote.status_unavailable") }
        public static func countConnected(_ a0: Int) -> String { tr("remote.count_connected", a0) }
        public static func countPaired(_ a0: Int) -> String { tr("remote.count_paired", a0) }
        public static var pairQrHint: String { tr("remote.pair_qr_hint") }
        public static func expiresInSeconds(_ a0: Int) -> String { tr("remote.expires_in_seconds", a0) }
        public static var copyLink: String { tr("remote.copy_link") }
        public static func pairApprovalPrompt(_ a0: String) -> String { tr("remote.pair_approval_prompt", a0) }
        public static var decline: String { tr("remote.decline") }
        public static func peerIsPaired(_ a0: String) -> String { tr("remote.peer_is_paired", a0) }
        public static var tryAgain: String { tr("remote.try_again") }
        public static func identityCreateFailed(_ a0: String) -> String { tr("remote.identity_create_failed", a0) }
        public static func listenerSetupFailed(_ a0: String) -> String { tr("remote.listener_setup_failed", a0) }
        public static var turnOnFirst: String { tr("remote.turn_on_first") }
        public static var macQrExpired: String { tr("remote.mac_qr_expired") }
        public static func savePairingFailed(_ a0: String) -> String { tr("remote.save_pairing_failed", a0) }
        public static var macPairingDeclined: String { tr("remote.mac_pairing_declined") }
        public static func listenerFailed(_ a0: String) -> String { tr("remote.listener_failed", a0) }
    }

    public enum integrations {
        public static var title: String { tr("integrations.title") }
        public static var webhookNotifications: String { tr("integrations.webhook_notifications") }
        public static var webhookHint: String { tr("integrations.webhook_hint") }
        public static var webhookURLPlaceholder: String { tr("integrations.webhook_url_placeholder") }
        public static var testWebhook: String { tr("integrations.test_webhook") }
        public static var eventFilter: String { tr("integrations.event_filter") }
        public static var eventFilterHint: String { tr("integrations.event_filter_hint") }
        public static var filterSeverities: String { tr("integrations.filter_severities") }
        public static var filterTypes: String { tr("integrations.filter_types") }
        public static var filterProviders: String { tr("integrations.filter_providers") }
        public static var filterAll: String { tr("integrations.filter_all") }
        public static var eventTypeCostSpike: String { tr("integrations.event_type_cost_spike") }
        public static var eventTypeQuotaExceeded: String { tr("integrations.event_type_quota_exceeded") }
        public static var eventTypeSessionLong: String { tr("integrations.event_type_session_long") }
        public static var eventTypeDeviceOffline: String { tr("integrations.event_type_device_offline") }
        /// Under the type chips while the saved filter holds a type nothing raises any more.
        public static func eventTypeRetired(_ a0: String) -> String { tr("integrations.event_type_retired", a0) }
        /// Above the chips until the account's saved filter has been read.
        public static var eventFilterNotLoaded: String { tr("integrations.event_filter_not_loaded") }
        /// Above the chips while no account is signed in: the filter is the account's.
        public static var eventFilterSignedOut: String { tr("integrations.event_filter_signed_out") }
        /// Above the chips when the account holds a filter this build cannot read.
        public static var eventFilterUnreadable: String { tr("integrations.event_filter_unreadable") }
        public static func saveSettingsFailed(_ a0: String) -> String { tr("integrations.save_settings_failed", a0) }
        public static func testWebhookFailed(_ a0: String) -> String { tr("integrations.test_webhook_failed", a0) }
    }

    // MARK: - Forecast

    public enum forecast {
        public static var title: String { tr("forecast.title") }
        public static var monthEnd: String { tr("forecast.month_end") }
        public static var soFar: String { tr("forecast.so_far") }
        public static var confidence: String { tr("forecast.confidence") }
        public static var estimate: String { tr("forecast.estimate") }
        public static var insufficientData: String { tr("forecast.insufficient_data") }
    }

    // MARK: - Common

    public enum common {
        public static var online: String { tr("common.online") }
        public static var offline: String { tr("common.offline") }
        public static var refreshAll: String { tr("common.refresh_all") }
        public static var cancel: String { tr("common.cancel") }
        public static var done: String { tr("common.done") }
        public static var save: String { tr("common.save") }
        public static var delete: String { tr("common.delete") }
        public static var enabled: String { tr("common.enabled") }
        public static var today: String { tr("common.today") }
        public static var noData: String { tr("common.no_data") }
        public static var navigation: String { tr("common.navigation") }
        public static var data: String { tr("common.data") }
        public static var refresh: String { tr("common.refresh") }
        // iter10: dismiss button on simple notice/error alerts.
        public static var ok: String { tr("common.ok") }
        public static var retry: String { tr("common.retry") }
        public static var close: String { tr("common.close") }
        public static var disconnect: String { tr("common.disconnect") }
        public static var noProviderSelected: String { tr("common.no_provider_selected") }
        public static var disabled: String { tr("common.disabled") }
        public static var clearSearch: String { tr("common.clear_search") }
        public static var moreOptions: String { tr("common.more_options") }
    }

    // MARK: - Cost Section (iter22)

    public enum cost {
        public static var exact: String { tr("cost.exact") }
        public static var estimated: String { tr("cost.estimated") }
        public static func tokensSuffix(_ value: String) -> String { tr("cost.tokens_suffix", value) }
        public static func tokensShortSuffix(_ value: String) -> String { tr("cost.tokens_short_suffix", value) }
        public static var thirtyDayPrecise: String { tr("cost.thirty_day_precise") }
        public static func tokensValue(_ value: String) -> String { tr("cost.tokens_value", value) }
        public static func dayProgress(_ current: Int, _ total: Int) -> String { tr("cost.day_progress", current, total) }
        public static var byModel: String { tr("cost.by_model") }
        // v1.51 — pricing coverage. Rendered only when a local scan found
        // tokens it had no rate for; see `CostCoverage`.
        public static func coverageSummary(_ percent: Int, _ modelCount: Int) -> String {
            tr("cost.coverage_summary", percent, modelCount)
        }
        public static func coverageHelp(_ models: String) -> String {
            tr("cost.coverage_help", models)
        }
        public static var partial: String { tr("cost.partial") }
        // v1.56 — approximate prices. Rendered only when a local scan charged
        // some tokens at a rate borrowed from a neighbouring model; see
        // `CostCoverage.hasApproximatePrices`. The figures themselves carry
        // `CostFormatter.approximateMark`.
        public static var approximate: String { tr("cost.approximate") }
        public static func approximateSummary(_ modelCount: Int) -> String {
            tr("cost.approximate_summary", modelCount)
        }
        public static func approximateHelp(_ models: String) -> String {
            tr("cost.approximate_help", models)
        }
        /// The cost-card badge. Four states — see `CostSummary.fidelity` for
        /// why "Exact" alone was not honest.
        public static func fidelityLabel(_ fidelity: CostCoverage.Fidelity) -> String {
            switch fidelity {
            case .exact:       return exact
            case .approximate: return approximate
            case .partial:     return partial
            case .estimated:   return estimated
            }
        }
        /// `cost_status` ("Exact"/"Estimated"/"Unavailable", a server token) as plain
        /// text, such as the macOS cost tile's subtitle. Not `CostStatusBadge`'s
        /// words: those are all-caps capsule labels ("ESTIMATED", "ESTIMADO") that
        /// shout outside the capsule. An unknown token is shown as it arrived,
        /// which is what the subtitle did before.
        public static func statusLabel(_ token: String) -> String {
            switch token {
            case "Exact":       return exact
            case "Estimated":   return estimated
            case "Unavailable": return tr("cost.unavailable")
            default:            return token
            }
        }
        /// The Overview's I/O token help: the figure adds providers that count
        /// input differently (Claude leaves cache out, Codex's input already
        /// holds cached input), so the text says so per provider.
        public static var ioTokensHelp: String { tr("cost.io_tokens_help") }
    }

    // MARK: - PDF Report (CLIPulseCore shared generator)

    public enum pdf {
        public static var title: String { tr("pdf.title") }
        public static func generated(_ date: String) -> String { tr("pdf.generated", date) }
        public static var summary: String { tr("pdf.summary") }
        public static var todayUsage: String { tr("pdf.today_usage") }
        public static var todayEstimatedCost: String { tr("pdf.today_estimated_cost") }
        public static var activeSessions: String { tr("pdf.active_sessions") }
        public static var onlineDevices: String { tr("pdf.online_devices") }
        public static var unresolvedAlerts: String { tr("pdf.unresolved_alerts") }
        public static var costForecast: String { tr("pdf.cost_forecast") }
        public static var monthEndEstimate: String { tr("pdf.month_end_estimate") }
        public static var spentSoFar: String { tr("pdf.spent_so_far") }
        public static var confidenceRange: String { tr("pdf.confidence_range") }
        public static var progress: String { tr("pdf.progress") }
        public static func progressValue(_ current: Int, _ total: Int) -> String { tr("pdf.progress_value", current, total) }
        public static var providerBreakdown: String { tr("pdf.provider_breakdown") }
        public static var hProvider: String { tr("pdf.h_provider") }
        public static var hWeekUsage: String { tr("pdf.h_week_usage") }
        public static var hEstCost: String { tr("pdf.h_est_cost") }
        public static var hRemaining: String { tr("pdf.h_remaining") }
        public static var hQuota: String { tr("pdf.h_quota") }
        public static var na: String { tr("pdf.na") }
        public static var topSessions: String { tr("pdf.top_sessions") }
        public static var hProject: String { tr("pdf.h_project") }
        public static var hCost: String { tr("pdf.h_cost") }
        public static var hUsage: String { tr("pdf.h_usage") }
        public static var hStatus: String { tr("pdf.h_status") }
        public static var dailyTrend: String { tr("pdf.daily_trend") }
        public static func footer(_ version: String, _ date: String) -> String { tr("pdf.footer", version, date) }
    }

    // MARK: - Folder Access (CLIPulseCore FolderAccessView)

    public enum folderAccess {
        public static var title: String { tr("folder_access.title") }
        public static var intro: String { tr("folder_access.intro") }
        public static var granted: String { tr("folder_access.granted") }
        public static var notInstalled: String { tr("folder_access.not_installed") }
        public static var grant: String { tr("folder_access.grant") }
        public static var grantAll: String { tr("folder_access.grant_all") }
        public static var rescanTitle: String { tr("folder_access.rescan_title") }
        public static var rescanDetail: String { tr("folder_access.rescan_detail") }
        public static var forceRescan: String { tr("folder_access.force_rescan") }
        /// 1.65: above the folders while the local scan is off.
        public static var scanOff: String { tr("folder_access.scan_off") }
        public static var panelPrompt: String { tr("folder_access.panel_prompt") }
        public static func panelMessageDirectory(_ a0: String) -> String { tr("folder_access.panel_message_directory", a0) }
        /// `button`: `panelPrompt`, the panel's own button.
        public static func panelMessageHome(_ button: String) -> String { tr("folder_access.panel_message_home", button) }
        public static func wrongDirectory(_ path: String) -> String { tr("folder_access.wrong_directory", path) }
        public static var dirClipulseConfig: String { tr("folder_access.dir_clipulse_config") }
        public static var dirClipulseData: String { tr("folder_access.dir_clipulse_data") }
        public static var dirCodexSessionLogs: String { tr("folder_access.dir_codex_session_logs") }
        public static var dirCodexArchivedLogs: String { tr("folder_access.dir_codex_archived_logs") }
        public static var dirClaudeSessionLogs: String { tr("folder_access.dir_claude_session_logs") }
    }

    /// The Mac's "Finish setup" card and window (`MacSetupCard`, 1.65). Not
    /// `macSetup`: that is the iPhone's card about setting up a Mac.
    public enum finishSetup {
        public static var title: String { tr("finish_setup.title") }
        public static var folderTitle: String { tr("finish_setup.folder_title") }
        public static var folderBody: String { tr("finish_setup.folder_body") }
        public static var folderChooseHome: String { tr("finish_setup.folder_choose_home") }
        public static var folderChooseTools: String { tr("finish_setup.folder_choose_tools") }
        /// `button`: `folderAccess.panelPrompt`, the panel's own button.
        public static func folderPanelTools(_ button: String) -> String { tr("finish_setup.folder_panel_tools", button) }
        public static var folderReading: String { tr("finish_setup.folder_reading") }
        public static var folderDone: String { tr("finish_setup.folder_done") }
        public static var folderDoneEmpty: String { tr("finish_setup.folder_done_empty") }
        public static var folderCancelled: String { tr("finish_setup.folder_cancelled") }
        public static var folderWrong: String { tr("finish_setup.folder_wrong") }
        public static var folderFailed: String { tr("finish_setup.folder_failed") }
        /// `folders`: `joinedList` of the ones not saved, as "~/.codex".
        public static func folderNotSaved(_ folders: String) -> String { tr("finish_setup.folder_not_saved", folders) }
        public static var claudeTitle: String { tr("finish_setup.claude_title") }
        public static var claudeWaiting: String { tr("finish_setup.claude_waiting") }
        public static var claudeUnanswered: String { tr("finish_setup.claude_unanswered") }
        public static var claudeAllowed: String { tr("finish_setup.claude_allowed") }
        public static var claudeExpired: String { tr("finish_setup.claude_expired") }
        /// `tools`: `joinedList` of their names.
        public static func toolsTitle(_ tools: String) -> String { tr("finish_setup.tools_title", tools) }
        public static var toolsSignedOut: String { tr("finish_setup.tools_signed_out") }
        public static var toolsNoAccess: String { tr("finish_setup.tools_no_access") }
        public static var checkAgain: String { tr("finish_setup.check_again") }
        public static var toolsStill: String { tr("finish_setup.tools_still") }
        public static var checking: String { tr("finish_setup.checking") }
        public static var notChecked: String { tr("finish_setup.not_checked") }
    }

    // MARK: - Provider Configuration

    public enum providerConfig {
        public static var dataSource: String { tr("provider_config.data_source") }
        public static var accountLabel: String { tr("provider_config.account_label") }
        public static var accountPlaceholder: String { tr("provider_config.account_placeholder") }
        public static var manualPlan: String { tr("provider_config.manual_plan") }
        public static var manualPlanPlaceholder: String { tr("provider_config.manual_plan_placeholder") }
        public static var manualPlanHint: String { tr("provider_config.manual_plan_hint") }
        public static var apiKey: String { tr("provider_config.api_key") }
        public static var showKey: String { tr("provider_config.show_key") }
        public static var hideKey: String { tr("provider_config.hide_key") }
        public static var keychainNotice: String { tr("provider_config.keychain_notice") }
        public static var cookieSource: String { tr("provider_config.cookie_source") }
        public static var manualCookieHeader: String { tr("provider_config.manual_cookie_header") }
        public static var autoImportNote: String { tr("provider_config.auto_import_note") }
        public static var autoImportFailed: String { tr("provider_config.auto_import_failed") }
        /// v1.55: shown in place of `autoImportNote` while Strict privacy mode
        /// stops the browser import.
        public static var autoImportNoteStrict: String { tr("provider_config.auto_import_note_strict") }
        public static var capabilities: String { tr("provider_config.capabilities") }
        public static var capQuota: String { tr("provider_config.cap_quota") }
        public static var capExactCost: String { tr("provider_config.cap_exact_cost") }
        public static var capCredits: String { tr("provider_config.cap_credits") }
        public static var capStatusPoll: String { tr("provider_config.cap_status_poll") }
        public static var requiresHelperSync: String { tr("provider_config.requires_helper_sync") }
        public static var googleOAuth: String { tr("provider_config.google_oauth") }
        public static var disconnect: String { tr("provider_config.disconnect") }
        public static var connectGemini: String { tr("provider_config.connect_gemini") }
        public static var geminiUsesGoogle: String { tr("provider_config.gemini_uses_google") }
        // v1.23.0 G3 follow-on — CLI-probe fallback opt-in (macOS,
        // non-MAS). en/ja/zh-Hans coverage matches the rest of the
        // provider_config editor section (Phase-A G1 convention).
        public static var geminiCliFallback: String { tr("provider_config.gemini_cli_fallback") }
        public static var geminiCliFallbackNote: String { tr("provider_config.gemini_cli_fallback_note") }
        public static var claudeCode: String { tr("provider_config.claude_code") }
        public static var connectClaudeCode: String { tr("provider_config.connect_claude_code") }
        public static var claudeKeychainHint: String { tr("provider_config.claude_keychain_hint") }
        public static var claudeReadFailed: String { tr("provider_config.claude_read_failed") }
        public static var testConnection: String { tr("provider_config.test_connection") }
        public static var testing: String { tr("provider_config.testing") }
        public static var errorClaudeNoToken: String { tr("provider_config.error_claude_no_token") }
        public static func errorClaudeHttpStatus(_ a0: Int) -> String { tr("provider_config.error_claude_http_status", a0) }
        public static func errorClaudeParseFailed(_ a0: String) -> String { tr("provider_config.error_claude_parse_failed", a0) }
        public static var errorClaudeNoBinary: String { tr("provider_config.error_claude_no_binary") }
        public static var errorClaudeNoSessionKey: String { tr("provider_config.error_claude_no_session_key") }
        public static var errorClaudeUnauthorized: String { tr("provider_config.error_claude_unauthorized") }
        public static var errorClaudeTimedOut: String { tr("provider_config.error_claude_timed_out") }
        public static var errorClaudeProcessExited: String { tr("provider_config.error_claude_process_exited") }
        public static func errorClaudeRateLimitBackoff(_ a0: Int) -> String { tr("provider_config.error_claude_rate_limit_backoff", a0) }
        public static var errorGeminiNoCallback: String { tr("provider_config.error_gemini_no_callback") }
        public static var errorGeminiSessionStartFailed: String { tr("provider_config.error_gemini_session_start_failed") }
        public static var errorGeminiNoAuthCode: String { tr("provider_config.error_gemini_no_auth_code") }
        public static var errorGeminiStateMismatch: String { tr("provider_config.error_gemini_state_mismatch") }
        public static func errorGeminiTokenExchangeFailed(_ a0: Int) -> String { tr("provider_config.error_gemini_token_exchange_failed", a0) }
        public static var errorGeminiInvalidTokenResponse: String { tr("provider_config.error_gemini_invalid_token_response") }
        // Source and cookie-source display names. The raw values are stored
        // identifiers ("oauth", "merged") and were rendered directly.
        public static var sourceAuto: String { tr("provider_config.source_auto") }
        public static var sourceWeb: String { tr("provider_config.source_web") }
        public static var sourceCLI: String { tr("provider_config.source_cli") }
        public static var sourceOAuth: String { tr("provider_config.source_oauth") }
        public static var sourceAPI: String { tr("provider_config.source_api") }
        public static var cookieSourceAutomatic: String { tr("provider_config.cookie_source_automatic") }
        public static var cookieSourceManual: String { tr("provider_config.cookie_source_manual") }
        public static func errorGeminiTokenRefreshFailed(_ status: Int) -> String {
            tr("provider_config.error_gemini_token_refresh_failed", status)
        }
        public static var errorGeminiNoRefreshToken: String { tr("provider_config.error_gemini_no_refresh_token") }
        public static var errorGeminiClientNotConfigured: String { tr("provider_config.error_gemini_client_not_configured") }
        public static var errorGeminiAlreadyInProgress: String { tr("provider_config.error_gemini_already_in_progress") }
        public static var errorGeminiRandomGenerationFailed: String { tr("provider_config.error_gemini_random_generation_failed") }
        public static var errorGeminiCredentialPersistenceFailed: String { tr("provider_config.error_gemini_credential_persistence_failed") }
        public static var windowTitle: String { tr("provider_config.window_title") }
        public static var testOauthReady: String { tr("provider_config.test_oauth_ready") }
        public static var testStagedForRemoval: String { tr("provider_config.test_staged_for_removal") }
        public static var testNoCollector: String { tr("provider_config.test_no_collector") }
        public static func testOkRemaining(_ a0: Int, _ a1: String) -> String { tr("provider_config.test_ok_remaining", a0, a1) }
        public static func testOkCredits(_ a0: Int) -> String { tr("provider_config.test_ok_credits", a0) }
        public static func testOkStatus(_ a0: Int) -> String { tr("provider_config.test_ok_status", a0) }
        public static var prepareCredentialsFailed: String { tr("provider_config.prepare_credentials_failed") }
        public static var saveCredentialsFailed: String { tr("provider_config.save_credentials_failed") }
        public static var saveConfigurationFailed: String { tr("provider_config.save_configuration_failed") }
        public static var migrationFailed: String { tr("provider_config.migration_failed") }
    }

    // MARK: - Onboarding Wizard

    public enum onboardingWizard {
        public static var welcomeTitle: String { tr("onboarding_wizard.welcome_title") }
        public static var welcomeSubtitle: String { tr("onboarding_wizard.welcome_subtitle") }
        public static var welcomeAccountsBody: String { tr("onboarding_wizard.welcome_accounts_body") }
        /// Setup v2's welcome bullet about syncing or staying on this Mac. It
        /// used to reuse `welcome_choice.subtitle`, the lead-in to the two mode
        /// cards, which ends in a colon that introduced nothing here.
        public static var welcomeTrackingBody: String { tr("onboarding_wizard.welcome_tracking_body") }
        /// Setup v2's third welcome bullet. It used to reuse the privacy page's
        /// card title, which has no final stop, under two bullets that do.
        public static var welcomeKeysBody: String { tr("onboarding_wizard.welcome_keys_body") }
        public static var getStarted: String { tr("onboarding_wizard.get_started") }
        public static var whatDoes: String { tr("onboarding_wizard.what_does") }
        public static var `continue`: String { tr("onboarding_wizard.continue") }
        public static var back: String { tr("onboarding_wizard.back") }
        public static var privacyTitle: String { tr("onboarding_wizard.privacy_title") }
        public static var privacyBody: String { tr("onboarding_wizard.privacy_body") }
        public static var signInTitle: String { tr("onboarding_wizard.sign_in_title") }
        public static var signInSubtitle: String { tr("onboarding_wizard.sign_in_subtitle") }
        public static var skip: String { tr("onboarding_wizard.skip") }
        public static var backToEmail: String { tr("onboarding_wizard.back_to_email") }
        public static var allSetTitle: String { tr("onboarding_wizard.all_set_title") }
        public static var allSetBody: String { tr("onboarding_wizard.all_set_body") }
        public static var helperHint: String { tr("onboarding_wizard.helper_hint") }
        public static var done: String { tr("onboarding_wizard.done") }
        public static var close: String { tr("onboarding_wizard.close") }
        /// v1.50 W-B. The wizard's local-mode exit has existed since v1.44 and
        /// has never had a name — it is the unlabeled X in the corner, styled
        /// `.plain` with a secondary tint "so it doesn't draw attention away
        /// from the step's primary CTA". The action was right; hiding it was
        /// the part that measured badly.
        public static var useLocally: String { tr("onboarding_wizard.use_locally") }
        public static var useLocallyHint: String { tr("onboarding_wizard.use_locally_hint") }
        public static func stepProgress(
            current: Int,
            total: Int,
            name: String
        ) -> String {
            tr(
                "onboarding_wizard.step_progress",
                current,
                total,
                name
            )
        }
        public static var privacyKeysTitle: String { tr("onboarding_wizard.privacy_keys_title") }
        public static var privacyKeysDetail: String { tr("onboarding_wizard.privacy_keys_detail") }
        public static var privacyLogsTitle: String { tr("onboarding_wizard.privacy_logs_title") }
        public static var privacyLogsDetail: String { tr("onboarding_wizard.privacy_logs_detail") }
        public static var privacyMetricsTitle: String { tr("onboarding_wizard.privacy_metrics_title") }
        public static var privacyMetricsDetail: String { tr("onboarding_wizard.privacy_metrics_detail") }
        public static var findAgents: String { tr("onboarding_wizard.find_agents") }
        public static var setUpLater: String { tr("onboarding_wizard.set_up_later") }
        public static var privacyDirectTitle: String { tr("onboarding_wizard.privacy_direct_title") }
        public static var privacyDirectDetail: String { tr("onboarding_wizard.privacy_direct_detail") }
        public static var privacyRawTitle: String { tr("onboarding_wizard.privacy_raw_title") }
        public static var privacyRawDetail: String { tr("onboarding_wizard.privacy_raw_detail") }
        public static var discoveryTitle: String { tr("onboarding_wizard.discovery_title") }
        public static var discoverySubtitle: String { tr("onboarding_wizard.discovery_subtitle") }
        public static var scanning: String { tr("onboarding_wizard.scanning") }
        public static var scanAgain: String { tr("onboarding_wizard.scan_again") }
        public static var noAgentsTitle: String { tr("onboarding_wizard.no_agents_title") }
        public static var noAgentsBody: String { tr("onboarding_wizard.no_agents_body") }
        public static func undetectedProviders(_ count: Int) -> String {
            count == 1
                ? tr("onboarding_wizard.undetected_providers_one", count)
                : tr("onboarding_wizard.undetected_providers", count)
        }
        public static var reviewTitle: String { tr("onboarding_wizard.review_title") }
        public static var reviewSubtitle: String { tr("onboarding_wizard.review_subtitle") }
        public static var noAccountsSelected: String { tr("onboarding_wizard.no_accounts_selected") }
        public static var connectionTitle: String { tr("onboarding_wizard.connection_title") }
        public static var connectionSubtitle: String { tr("onboarding_wizard.connection_subtitle") }
        public static var connectionOptional: String { tr("onboarding_wizard.connection_optional") }
        public static var openAccountSettings: String { tr("onboarding_wizard.open_account_settings") }
        public static var modeTitle: String { tr("onboarding_wizard.mode_title") }
        public static var modeSubtitle: String { tr("onboarding_wizard.mode_subtitle") }
        public static var syncModeTitle: String { tr("onboarding_wizard.sync_mode_title") }
        public static var syncModeBody: String { tr("onboarding_wizard.sync_mode_body") }
        public static var localOnlyTitle: String { tr("onboarding_wizard.local_only_title") }
        public static var localOnlyBody: String { tr("onboarding_wizard.local_only_body") }
        public static var signedInReady: String { tr("onboarding_wizard.signed_in_ready") }
        public static var signInForSync: String { tr("onboarding_wizard.sign_in_for_sync") }
        public static var finishTitle: String { tr("onboarding_wizard.finish_title") }
        public static var finishBody: String { tr("onboarding_wizard.finish_body") }
        public static var finishLocalBody: String { tr("onboarding_wizard.finish_local_body") }
        public static var finishSyncBody: String { tr("onboarding_wizard.finish_sync_body") }
        public static var planUnconfirmed: String { tr("onboarding_wizard.plan_unconfirmed") }
        public static var defaultAccount: String { tr("onboarding_wizard.default_account") }
        public static var enableMonitoring: String { tr("onboarding_wizard.enable_monitoring") }
        public static var monitoringEnabled: String { tr("onboarding_wizard.monitoring_enabled") }
        public static var monitoringDisabled: String { tr("onboarding_wizard.monitoring_disabled") }
        public static var connect: String { tr("onboarding_wizard.connect") }
        public static var statusDetected: String { tr("onboarding_wizard.status_detected") }
        public static var statusConnected: String { tr("onboarding_wizard.status_connected") }
        public static var statusActionRequired: String { tr("onboarding_wizard.status_action_required") }
        public static var statusNotFound: String { tr("onboarding_wizard.status_not_found") }
        public static var signalCLI: String { tr("onboarding_wizard.signal_cli") }
        public static var signalConfig: String { tr("onboarding_wizard.signal_config") }
        public static var signalBookmark: String { tr("onboarding_wizard.signal_bookmark") }
        public static var signalExisting: String { tr("onboarding_wizard.signal_existing") }
        public static var signalConnected: String { tr("onboarding_wizard.signal_connected") }
        public static var upgradeTitle: String { tr("onboarding_wizard.upgrade_title") }
        public static var upgradeBody: String { tr("onboarding_wizard.upgrade_body") }
        public static var checkAccounts: String { tr("onboarding_wizard.check_accounts") }
        public static var later: String { tr("onboarding_wizard.later") }
        public static var featureUsageTitle: String { tr("onboarding_wizard.feature_usage_title") }
        public static var featureUsageDesc: String { tr("onboarding_wizard.feature_usage_desc") }
        public static var featureAlertsTitle: String { tr("onboarding_wizard.feature_alerts_title") }
        public static var featureAlertsDesc: String { tr("onboarding_wizard.feature_alerts_desc") }
        public static var featureDevicesTitle: String { tr("onboarding_wizard.feature_devices_title") }
        public static var featureDevicesDesc: String { tr("onboarding_wizard.feature_devices_desc") }
        public static var featureCostTitle: String { tr("onboarding_wizard.feature_cost_title") }
        public static var featureCostDesc: String { tr("onboarding_wizard.feature_cost_desc") }
    }

    // MARK: - Advanced Settings

    public enum advanced {
        public static var launchAtLogin: String { tr("advanced.launch_at_login") }
        public static var backgroundSync: String { tr("advanced.background_sync") }
        public static var backgroundSyncHint: String { tr("advanced.background_sync_hint") }
        /// v1.56: the hint in local mode, where the helper uploads nothing and
        /// `backgroundSyncHint`'s cloud sync is false. Chosen by
        /// `AdvancedUploadCopy`.
        public static var backgroundSyncHintLocalMode: String { tr("advanced.background_sync_hint_local_mode") }
        public static var fullDetails: String { tr("advanced.full_details") }
        /// The line under "Hide personal information" (Settings › Advanced):
        /// what the switch hides. v1.58 (P1-6): it said "Hide email addresses
        /// in the UI" while the switch came to cover projects, paths,
        /// session names and the exports.
        public static var hidePersonalInfoHelp: String { tr("advanced.hide_personal_info_help") }
        public static var trackGit: String { tr("advanced.track_git") }
        public static var trackGitHint: String { tr("advanced.track_git_hint") }
        public static var gitConsentTitle: String { tr("advanced.git_consent_title") }
        public static var enable: String { tr("advanced.enable") }
        public static var gitConsentBody: String { tr("advanced.git_consent_body") }
        public static var remoteControl: String { tr("advanced.remote_control") }
        public static var remoteControlHint: String { tr("advanced.remote_control_hint") }
        public static var remoteConsentTitle: String { tr("advanced.remote_consent_title") }
        // v1.21 D7: privacy-critical consent body — promises about what data
        // leaves the device when Remote Control is on. Per Gemini round 1
        // this MUST be human-translated before ASC re-submit; do not machine
        // translate non-en keys. en + zh-Hans landed in v1.21; es/ja/ko
        // intentionally still emit English (fallback) pending review.
        public static var remoteConsentBody: String { tr("advanced.remote_consent_body") }
        public static var token: String { tr("advanced.token") }
        public static var providersLoaded: String { tr("advanced.providers_loaded") }
        public static var lastRefresh: String { tr("advanced.last_refresh") }
        public static var never: String { tr("advanced.never") }
        public static var syncJustNow: String { tr("advanced.sync_just_now") }
        public static func syncMinutesAgo(_ minutes: Int) -> String { tr("advanced.sync_minutes_ago", minutes) }
        public static var helperRunning: String { tr("advanced.helper_running") }
        public static var helperNotRunning: String { tr("advanced.helper_not_running") }
        public static var helperPausedLocalScanOff: String { tr("advanced.helper_paused_local_scan_off") }
        public static var helperPausedSignedOut: String { tr("advanced.helper_paused_signed_out") }
        public static var helperRestartNeeded: String { tr("advanced.helper_restart_needed") }
        /// A helper sync error whose stored code this build does not recognise.
        public static var helperSyncFailed: String { tr("advanced.helper_sync_failed") }
        public static var privacyKeysTitle: String { tr("advanced.privacy_keys_title") }
        public static var privacyKeysDetail: String { tr("advanced.privacy_keys_detail") }
        /// The header over the where-your-data-goes rows. It said "Privacy",
        /// which is also the card at the top of every Settings page, so
        /// "Settings › Privacy" could mean either.
        public static var dataTitle: String { tr("advanced.data_title") }
        public static var privacyLogsTitle: String { tr("advanced.privacy_logs_title") }
        public static var privacyLogsDetail: String { tr("advanced.privacy_logs_detail") }
        /// v1.55: the running AI CLI sessions the background helper syncs, which
        /// the rows above left out.
        public static var privacySessionsTitle: String { tr("advanced.privacy_sessions_title") }
        public static var privacySessionsDetail: String { tr("advanced.privacy_sessions_detail") }
        public static var privacyMetricsTitle: String { tr("advanced.privacy_metrics_title") }
        public static var privacyMetricsDetail: String { tr("advanced.privacy_metrics_detail") }
        public static var privacyEmailTitle: String { tr("advanced.privacy_email_title") }
        public static var privacyEmailDetail: String { tr("advanced.privacy_email_detail") }
        public static var startup: String { tr("advanced.startup") }
        public static var backgroundHelper: String { tr("advanced.background_helper") }
        public static var debug: String { tr("advanced.debug") }
        public static var tokenNone: String { tr("advanced.token_none") }
        public static func trackGitSaveFailed(_ a0: String) -> String { tr("advanced.track_git_save_failed", a0) }
        public static func remoteControlSaveFailed(_ a0: String) -> String { tr("advanced.remote_control_save_failed", a0) }
    }

    // MARK: - Remote Approvals


    // MARK: - Language Switcher (iter22)

    public enum language {
        public static var title: String { tr("language.title") }
        public static var systemDefault: String { tr("language.system_default") }
        /// Shown under the language choices: macOS supplies some text itself
        /// (alert and panel buttons) and only switches it at launch.
        public static var systemTextAfterRestart: String { tr("language.system_text_after_restart") }
    }

    // MARK: - Yield Score

    public enum yield {
        public static var title: String { tr("yield.title") }
        public static var helpEstimated: String { tr("yield.help_estimated") }
        public static var emptyBody: String { tr("yield.empty_body") }
        public static var emptyEnableHint: String { tr("yield.empty_enable_hint") }
        public static var viewDetail: String { tr("yield.view_detail") }
        public static var detailTitle: String { tr("yield.detail_title") }
        public static var detailBody: String { tr("yield.detail_body") }
        public static var noCommits: String { tr("yield.no_commits") }
        public static var estimatedBadge: String { tr("yield.estimated_badge") }
        public static var rangePicker: String { tr("yield.range_picker") }
        public static var emptyNoAttribution: String { tr("yield.empty_no_attribution") }
        public static func detailSubtitle(_ rangeLabel: String) -> String { tr("yield.detail_subtitle", rangeLabel) }
        public static func commitsCount(_ count: Int) -> String {
            count == 1 ? tr("yield.commits_count_one", count) : tr("yield.commits_count", count)
        }
        public static func commitsCountDecimal(_ count: Double) -> String {
            tr("yield.commits_count_decimal", DisplayFormat.decimal(count, fractionDigits: 1))
        }
        public static func ambiguousCount(_ count: Int) -> String { tr("yield.ambiguous_count", count) }
        public static var rangeLast7Days: String { tr("yield.range_last_7_days") }
        public static var rangeLast30Days: String { tr("yield.range_last_30_days") }
        public static var rangeLast90Days: String { tr("yield.range_last_90_days") }
        public static func costPerCommit(_ a0: String) -> String { tr("yield.cost_per_commit", a0) }
    }

    // MARK: - Menu Bar

    public enum menuBar {
        /// 1.57: the one-time notice to someone who had Kimi K2 or CrossModel
        /// set up (`AppState.showsRetiredProviderNotice`).
        public static var retiredProvidersNotice: String { tr("menu_bar.retired_providers_notice") }
        public static func tierMigration(kept: Int, disabled: Int) -> String {
            // `kept` is the free plan's limit (3), so only `disabled` can be 1 —
            // and es must then say "Se desactivó 1: edítalo".
            disabled == 1
                ? tr("menu_bar.tier_migration_one", kept, disabled)
                : tr("menu_bar.tier_migration", kept, disabled)
        }
        // v1.51 — the two upgrade prompts. Both were hardcoded English
        // literals until now, in an app whose paywall ships six languages,
        // so the highest-intent copy in the product was the only copy a
        // ja/ko/es/zh user could not read.
        public static func overPlanLimits(
            _ tierName: String,
            _ activeProviders: Int,
            _ maxProviders: Int
        ) -> String {
            tr("menu_bar.over_plan_limits", tierName, activeProviders, maxProviders)
        }
        public static func providerLimitReached(
            _ tierName: String,
            _ maxProviders: Int
        ) -> String {
            tr("menu_bar.provider_limit_reached", tierName, maxProviders)
        }
        public static var edit: String { tr("menu_bar.edit") }
        public static func appVersion(_ version: String) -> String { tr("menu_bar.app_version", version) }
        public static var quit: String { tr("menu_bar.quit") }
        public static var quitFull: String { tr("menu_bar.quit_full") }
    }

    // MARK: - Pairing

    public enum pairing {
        public static var helperIntro: String { tr("pairing.helper_intro") }
        public static var setUpHelper: String { tr("pairing.set_up_helper") }
        public static var manualSetup: String { tr("pairing.manual_setup") }
        public static var yourCode: String { tr("pairing.your_code") }
        public static var copy: String { tr("pairing.copy") }
        public static var notConnected: String { tr("pairing.not_connected") }
        public static func errorParseFailed(_ a0: String) -> String { tr("pairing.error_parse_failed", a0) }
        public static func errorInvalidURL(_ a0: String) -> String { tr("pairing.error_invalid_url", a0) }
        public static var errorInvalidCode: String { tr("pairing.error_invalid_code") }
        public static var errorCodeExpired: String { tr("pairing.error_code_expired") }
        public static var errorRateLimited: String { tr("pairing.error_rate_limited") }
        public static var errorTooManyAttempts: String { tr("pairing.error_too_many_attempts") }
        /// `ThisMacPairing.State.deviceRemoved`: the account is paired, this
        /// Mac's own device is gone. The line above the Set Up Cloud Sync button.
        public static var thisMacRemoved: String { tr("pairing.this_mac_removed") }
        public static var thisMacRemovedHint: String { tr("pairing.this_mac_removed_hint") }
        /// `ThisMacPairing.State.notSetUp`: the account is paired from another
        /// device, and this Mac never was (or is paired to another account).
        public static var thisMacNotSetUp: String { tr("pairing.this_mac_not_set_up") }
        public static var thisMacNotSetUpHint: String { tr("pairing.this_mac_not_set_up_hint") }
    }

    // MARK: - Watch

    public enum watch {
        public static var couldntLoadData: String { tr("watch.couldnt_load_data") }
        public static var couldntLoadProviders: String { tr("watch.couldnt_load_providers") }
        public static var retry: String { tr("watch.retry") }
        public static var pullToRefresh: String { tr("watch.pull_to_refresh") }
        public static func unreadCount(_ count: Int) -> String { tr("watch.unread_count", count) }
        public static var snooze15: String { tr("watch.snooze_15") }
        public static var snooze30: String { tr("watch.snooze_30") }
        public static var snooze60: String { tr("watch.snooze_60") }
        // Redesign — Pulse home (P1)
        public static var pulseLabel: String { tr("watch.pulse_label") }
        public static func todayTokens(_ value: String) -> String { tr("watch.today_tokens", value) }
        public static var toggleCostHint: String { tr("watch.toggle_cost_hint") }
        public static func sessionsCount(_ count: Int) -> String {
            count == 1 ? tr("watch.sessions_count_one", count) : tr("watch.sessions_count", count)
        }
        public static func devicesCount(_ count: Int) -> String {
            count == 1 ? tr("watch.devices_count_one", count) : tr("watch.devices_count", count)
        }
        public static func alertsCount(_ count: Int) -> String {
            count == 1 ? tr("watch.alerts_count_one", count) : tr("watch.alerts_count", count)
        }
        // Redesign — Quota rings (P2)
        public static func providerLeft(_ name: String) -> String { tr("watch.provider_left", name) }
        public static func activeCount(_ count: Int) -> String {
            count == 1 ? tr("watch.active_count_one", count) : tr("watch.active_count", count)
        }
        public static var remaining: String { tr("watch.remaining") }
        public static var errors: String { tr("watch.errors") }
        // Redesign — Live sessions (P3)
        public static var live: String { tr("watch.live") }
        // Quota countdown tier bars (5h / Weekly)
        public static func percentLeft(_ pct: Int) -> String { tr("watch.percent_left", pct) }
        public static func tokensUsed(_ value: String) -> String { tr("watch.tokens_used", value) }
        public static func staleUpdated(_ value: String) -> String { tr("watch.stale_updated", value) }
        /// Stale with no observation time at all. A placeholder dash cannot go into
        /// the time slot: "%@更新" would read "—更新".
        public static var staleNoTimestamp: String { tr("watch.stale_no_timestamp") }
        public static func tightestAccount(_ value: String) -> String { tr("watch.tightest_account", value) }
        // Alert card VoiceOver value
        public static var unread: String { tr("watch.unread") }
        /// 1.61 (B1): a session from the iPhone whose renewal the iPhone could
        /// not give yet (`WatchCredentialRelayError`).
        public static var waitingForPhone: String { tr("watch.waiting_for_phone") }
    }

    /// v1.10 P3-2: accessibility labels for icon-only controls and
    /// compound views. Kept in a dedicated namespace so the P3-3
    /// accessibility pass has a single place to add VoiceOver strings
    /// without polluting `common` or per-screen namespaces.
    public enum a11y {
        public static var dismissError: String { tr("a11y.dismiss_error") }
        public static var dismissTierWarning: String { tr("a11y.dismiss_tier_warning") }
        public static var dismissRetiredProvidersNotice: String { tr("a11y.dismiss_retired_providers_notice") }
        public static func configureProvider(_ name: String) -> String {
            tr("a11y.configure_provider", name)
        }
        public static var configurationErrorTitle: String { tr("a11y.configuration_error_title") }
        public static var configurationErrorBody: String { tr("a11y.configuration_error_body") }

        /// One spoken label built from whole clauses, joined by the locale's own
        /// separator ("、" in ja, "，" in zh) — the same composition the Siri
        /// status reply uses, so no clause is ever glued to another in English
        /// word order. Empty clauses are dropped.
        public static func clauses(_ parts: [String]) -> String {
            parts.filter { !$0.isEmpty }.joined(separator: intents.clauseSeparator)
        }

        /// "Claude, 45% used". For rings and gauges that draw a bare number:
        /// they show the USED share while the countdown bars beside them show
        /// what is LEFT, and only the words can tell a listener which is which.
        /// `subject` is the provider or window the number belongs to, if any.
        public static func percentUsed(_ subject: String?, _ percent: Int) -> String {
            clauses([subject ?? "", providers.percentUsed(percent)])
        }

        /// "Weekly, 60% remaining". The counterpart of `percentUsed`.
        public static func percentRemaining(_ subject: String?, _ percent: Int) -> String {
            clauses([subject ?? "", providers.remainingPercent(percent)])
        }

        /// "Claude, 45% used", or "No data" when the widget snapshot has no
        /// provider. The label of the widgets' gauges up to 1.64; since 1.65
        /// they draw one only for a provider with a quota
        /// (`WidgetProviderData.hasQuota`) and label it themselves.
        public static func percentUsedOrNoData(_ provider: String?, _ percent: Int) -> String {
            guard let provider else { return widget.noData }
            return percentUsed(provider, percent)
        }

        /// "Claude, 45% used, 3 active sessions". The Lock Screen inline widget
        /// shows "Claude 45% • 3 sessions", which says neither that the share is
        /// used (the circular and rectangular families of the same widget now do)
        /// nor gets "1 sessions" right; this is what VoiceOver reads instead.
        public static func usageAndSessions(_ provider: String, percentUsed percent: Int, activeSessions: Int) -> String {
            clauses([percentUsed(provider, percent), intents.activeSessions(activeSessions)])
        }

        /// "Usage Today, 1.2M". The overview widgets draw today's totals as bare
        /// abbreviations; only the large widget puts a title above them.
        public static func usageToday(_ formatted: String) -> String {
            clauses([dashboard.usageToday, formatted])
        }

        /// "Cost Today, $1.25". The counterpart of `usageToday`.
        public static func costToday(_ formatted: String) -> String {
            clauses([dashboard.costToday, formatted])
        }

        /// "Usage, 120K, used". The single-provider widget's token count, which
        /// the screen follows with "used" only when the provider has a quota;
        /// the spoken form says the same, and never the bare "120K".
        public static func tokenUsage(_ formatted: String, showsUsed: Bool) -> String {
            clauses([widget.usageTitle, formatted, showsUsed ? widget.used : ""])
        }

        /// "1800 RPM", or "Auto, 1800 RPM" while the iPhone slider follows the
        /// live fan. The value of the fan target sliders, which VoiceOver would
        /// otherwise read as a position in their range ("40%"). The unit stays
        /// as it is printed beside them, in every language.
        public static func fanRPM(_ rpm: Int, auto: Bool = false) -> String {
            clauses([auto ? machine.auto : "", "\(rpm) RPM"])
        }
    }

    // CodexBar-parity Phase A / G4 — pace/forecast text. en-only this
    // train (D2); other locales land with the UI consumer follow-on.
    public enum usagePace {
        public static var onTrack: String { tr("usage_pace.on_track") }
        public static func inDeficit(_ delta: String) -> String { tr("usage_pace.in_deficit", delta) }
        public static func inReserve(_ delta: String) -> String { tr("usage_pace.in_reserve", delta) }
        public static var lastsUntilReset: String { tr("usage_pace.lasts_until_reset") }
        public static var runsOutNow: String { tr("usage_pace.runs_out_now") }
        public static func runsOutIn(_ duration: String) -> String { tr("usage_pace.runs_out_in", duration) }
        public static var projectedEmptyNow: String { tr("usage_pace.projected_empty_now") }
        public static func projectedEmptyIn(_ duration: String) -> String { tr("usage_pace.projected_empty_in", duration) }
        public static func runOutRisk(_ percent: String) -> String { tr("usage_pace.run_out_risk", percent) }
        public static func summaryWithRight(_ left: String, _ right: String) -> String {
            tr("usage_pace.summary_with_right", left, right)
        }
        public static func summaryLeftOnly(_ left: String) -> String {
            tr("usage_pace.summary_left_only", left)
        }
        // The countdown inside `runsOutIn` / `projectedEmptyIn`. Keys of their
        // own rather than `machine.uptime_*`, so rewording uptime cannot change
        // pace text.
        public static func etaDaysHours(_ days: Int, _ hours: Int) -> String {
            tr("usage_pace.eta_days_hours", days, hours)
        }
        public static func etaDays(_ days: Int) -> String { tr("usage_pace.eta_days", days) }
        public static func etaHoursMinutes(_ hours: Int, _ minutes: Int) -> String {
            tr("usage_pace.eta_hours_minutes", hours, minutes)
        }
        public static func etaHours(_ hours: Int) -> String { tr("usage_pace.eta_hours", hours) }
        public static func etaMinutes(_ minutes: Int) -> String { tr("usage_pace.eta_minutes", minutes) }
    }

    // MARK: - Codex limit reset credits (v1.57)

    /// The Codex card's reset-credits row (`CodexResetCreditsPresentation`,
    /// `CodexResetCreditsRow`). Countdown keys of their own, like
    /// `usagePace.eta*`, so rewording one cannot change the other.
    public enum resetCredits {
        public static var title: String { tr("reset_credits.title") }
        public static var availableOne: String { tr("reset_credits.available_one") }
        public static func available(_ count: Int) -> String { tr("reset_credits.available", count) }
        public static var noExpiry: String { tr("reset_credits.no_expiry") }
        public static func expiresIn(_ countdown: String) -> String { tr("reset_credits.expires_in", countdown) }
        public static var expiresNow: String { tr("reset_credits.expires_now") }
        public static var leftNow: String { tr("reset_credits.left_now") }
        public static func leftDaysHours(_ days: Int, _ hours: Int) -> String {
            tr("reset_credits.left_days_hours", days, hours)
        }
        public static func leftDaysMinutes(_ days: Int, _ minutes: Int) -> String {
            tr("reset_credits.left_days_minutes", days, minutes)
        }
        public static func leftDays(_ days: Int) -> String { tr("reset_credits.left_days", days) }
        public static func leftHoursMinutes(_ hours: Int, _ minutes: Int) -> String {
            tr("reset_credits.left_hours_minutes", hours, minutes)
        }
        public static func leftHours(_ hours: Int) -> String { tr("reset_credits.left_hours", hours) }
        public static func leftMinutes(_ minutes: Int) -> String { tr("reset_credits.left_minutes", minutes) }
        /// The tooltip's last line: what CLI Pulse does with them.
        public static var readOnlyNote: String { tr("reset_credits.read_only_note") }
        /// The App Store build's button when the Codex CLI folder is not granted.
        public static var allowCodexFolder: String { tr("reset_credits.allow_codex_folder") }
        public static var allowCodexFolderHelp: String { tr("reset_credits.allow_codex_folder_help") }
    }

    // MARK: - Antigravity's limits (1.67)

    /// The Gemini card's button (`AntigravityLimitsRow`) and why a click
    /// brought nothing (`AntigravityReadAnswer`).
    public enum antigravityLimits {
        public static var read: String { tr("antigravity_limits.read") }
        public static var reading: String { tr("antigravity_limits.reading") }
        public static var whatItStarts: String { tr("antigravity_limits.what_it_starts") }
        public static var stillRecent: String { tr("antigravity_limits.still_recent") }
        public static var notHere: String { tr("antigravity_limits.not_here") }
        public static var keychainDialog: String { tr("antigravity_limits.keychain_dialog") }
        public static var screenLocked: String { tr("antigravity_limits.screen_locked") }
        public static var keychainLocked: String { tr("antigravity_limits.keychain_locked") }
        public static var noAccount: String { tr("antigravity_limits.no_account") }
        public static var alreadyStarted: String { tr("antigravity_limits.already_started") }
    }

    // MARK: - Antigravity HUD (1.66)

    public enum antigravityHUD {
        /// The app's own name, the same in every language.
        public static var title: String { tr("antigravity_hud.title") }
        public static var sectionTitle: String { tr("antigravity_hud.section_title") }
        public static var connect: String { tr("antigravity_hud.connect") }
        public static var connectHelp: String { tr("antigravity_hud.connect_help") }
        /// 1.67: where CLI Pulse can read Antigravity's limits, the HUD gets them too.
        public static var connectHelpWithLimits: String { tr("antigravity_hud.connect_help_with_limits") }
        public static var connecting: String { tr("antigravity_hud.connecting") }
        public static var pairingHint: String { tr("antigravity_hud.pairing_hint") }
        public static var notRunning: String { tr("antigravity_hud.not_running") }
        public static var sharesNote: String { tr("antigravity_hud.shares_note") }
        public static var sharesNoteWithLimits: String { tr("antigravity_hud.shares_note_with_limits") }
        public static var guide: String { tr("antigravity_hud.guide") }
        public static var guideLink: String { tr("antigravity_hud.guide_link") }
        public static func context(_ percent: Int) -> String { tr("antigravity_hud.context", percent) }
        public static func perTurn(_ tokens: String) -> String { tr("antigravity_hud.per_turn", tokens) }
        public static var cache: String { tr("antigravity_hud.cache") }
        public static var sessionHelp: String { tr("antigravity_hud.session_help") }
        public static var problemNotFound: String { tr("antigravity_hud.problem_not_found") }
        public static var problemDenied: String { tr("antigravity_hud.problem_denied") }
        public static var problemExpired: String { tr("antigravity_hud.problem_expired") }
        public static var problemFailed: String { tr("antigravity_hud.problem_failed") }
        public static var problemKeychain: String { tr("antigravity_hud.problem_keychain") }
    }

    // MARK: - Local scan consent (v1.50 W-C)

    /// Localized in all six bundles rather than left as inline English like the
    /// telemetry card. That card describes something already switched on; this
    /// one asks a question and takes an answer, and an answer given to a
    /// sentence somebody could not read is not an answer.
    public enum localScanConsent {
        public static var title: String { tr("local_scan_consent.title") }
        public static var subtitle: String { tr("local_scan_consent.subtitle") }
        public static var filesTitle: String { tr("local_scan_consent.files_title") }
        public static var filesDetail: String { tr("local_scan_consent.files_detail") }
        /// 1.65: under `filesDetail` on a Mac that will be asked for the folder.
        public static var filesFolderNext: String { tr("local_scan_consent.files_folder_next") }
        public static var derivedTitle: String { tr("local_scan_consent.derived_title") }
        public static var derivedDetail: String { tr("local_scan_consent.derived_detail") }
        public static var networkTitle: String { tr("local_scan_consent.network_title") }
        public static var networkDetail: String { tr("local_scan_consent.network_detail") }
        public static var keychainTitle: String { tr("local_scan_consent.keychain_title") }
        public static var keychainDetail: String { tr("local_scan_consent.keychain_detail") }
        public static var telemetryTitle: String { tr("local_scan_consent.telemetry_title") }
        public static var telemetryDetail: String { tr("local_scan_consent.telemetry_detail") }
        public static var start: String { tr("local_scan_consent.start") }
        public static var notNow: String { tr("local_scan_consent.not_now") }
        public static var changeLater: String { tr("local_scan_consent.change_later") }
        public static var declinedTitle: String { tr("local_scan_consent.declined_title") }
        public static var declinedBody: String { tr("local_scan_consent.declined_body") }
        public static var settingsToggle: String { tr("local_scan_consent.settings_toggle") }
        public static var settingsToggleDetail: String { tr("local_scan_consent.settings_toggle_detail") }
        // v1.55 — disclosure v2: the read beyond the routine 30 days is its own answer.
        public static var lastThirtyDaysOnly: String { tr("local_scan_consent.last_30_days_only") }
        public static var firstAskHint: String { tr("local_scan_consent.first_ask_hint") }
        public static var v2Title: String { tr("local_scan_consent.v2_title") }
        public static var v2Subtitle: String { tr("local_scan_consent.v2_subtitle") }
        public static var includeHistory: String { tr("local_scan_consent.include_history") }
        public static var historyToggle: String { tr("local_scan_consent.history_toggle") }
        public static var historyToggleDetail: String { tr("local_scan_consent.history_toggle_detail") }
        // v1.55 — the way back from "Not now" for a signed-in Mac (Settings › Privacy).
        public static var settingsDeclinedDetail: String { tr("local_scan_consent.settings_declined_detail") }
        public static var chooseAgain: String { tr("local_scan_consent.choose_again") }
        /// The first ask's caption when "Choose again…" reopens it while signed
        /// in. Picked by `LocalScanQuestion.caption(isAuthenticated:)`.
        public static var firstAskHintSignedIn: String { tr("local_scan_consent.first_ask_hint_signed_in") }
        /// v1.55: under the answer, wherever it is asked or shown, while a
        /// Companion CLI that ignores it answers on this Mac
        /// (`CompanionAnswerCoverage`). The argument is
        /// `CompanionAnswerCoverage.versionLabel`.
        public static func companionNotCovered(_ version: String) -> String { tr("local_scan_consent.companion_not_covered", version) }
    }

    // MARK: - Previously hardcoded UI copy (2026-09-15 sweep)

    public enum helper {
        public static var title: String { tr("helper.title") }
        public static var notResponding: String { tr("helper.not_responding") }
        public static var installing: String { tr("helper.installing") }
        public static func runningVersion(_ a0: String) -> String { tr("helper.running_version", a0) }
        public static var builtIn: String { tr("helper.built_in") }
        public static func builtInVersion(_ a0: String) -> String { tr("helper.built_in_version", a0) }
        public static var installIntro: String { tr("helper.install_intro") }
        public static var waitingForInstaller: String { tr("helper.waiting_for_installer") }
        /// v1.55: a Companion CLI that says it is not paired. It is paired
        /// only by its own `pair` command, never by this app, so the hint
        /// sends nobody to a section that cannot pair it. Signed in, the
        /// section above sets up this Mac's sync, which does not pair it;
        /// without an account (local mode, where the sign-in form is above,
        /// or Demo mode) there is none to pair it with.
        public static func runningUnpairedHint(_ account: HelperAccountRecord) -> String {
            switch account {
            case .signedIn: return tr("helper.running_unpaired_hint")
            case .localMode, .signedOut: return tr("helper.running_unpaired_hint_no_account")
            }
        }
        public static var bundledHint: String { tr("helper.bundled_hint") }
        public static func updateAvailableBody(_ a0: String) -> String { tr("helper.update_available_body", a0) }
        public static var installButton: String { tr("helper.install_button") }
        public static var recheck: String { tr("helper.recheck") }
        public static var uninstall: String { tr("helper.uninstall") }
        public static var updateButton: String { tr("helper.update_button") }
        public static func unreachableDetail(_ a0: String) -> String { tr("helper.unreachable_detail", a0) }
        public static func uninstallerRevealManual(_ a0: String) -> String { tr("helper.uninstaller_reveal_manual", a0) }
        public static func pkgDownloadHttp(_ a0: Int) -> String { tr("helper.pkg_download_http", a0) }
        public static func pkgShaMismatch(_ a0: String, _ a1: String) -> String { tr("helper.pkg_sha_mismatch", a0, a1) }
        public static func notReadyTimeout(_ a0: Int) -> String { tr("helper.not_ready_timeout", a0) }
        public static func archMismatch(_ a0: String, _ a1: String, _ a2: String) -> String { tr("helper.arch_mismatch", a0, a1, a2) }
        public static func pkgVerifyFailed(_ a0: String) -> String { tr("helper.pkg_verify_failed", a0) }
        public static func pkgUrlInsecure(_ a0: String) -> String { tr("helper.pkg_url_insecure", a0) }
        public static func pkgUrlNotAllowed(_ a0: String) -> String { tr("helper.pkg_url_not_allowed", a0) }
        public static func pkgVersionMalformed(_ a0: String) -> String { tr("helper.pkg_version_malformed", a0) }
        public static func pkgDowngradeBlocked(_ a0: String, _ a1: String) -> String { tr("helper.pkg_downgrade_blocked", a0, a1) }
        public static func pkgNotSigned(_ a0: String) -> String { tr("helper.pkg_not_signed", a0) }
        public static func pkgNotNotarized(_ a0: String) -> String { tr("helper.pkg_not_notarized", a0) }
        public static func pkgTeamMismatch(_ a0: String) -> String { tr("helper.pkg_team_mismatch", a0) }
    }

    public enum appUpdater {
        public static var checking: String { tr("app_updater.checking") }
        public static func downloadingPercent(_ a0: Int) -> String { tr("app_updater.downloading_percent", a0) }
        public static func updateAvailableBadge(_ a0: String, _ a1: String) -> String { tr("app_updater.update_available_badge", a0, a1) }
        public static var errorBadge: String { tr("app_updater.error_badge") }
        public static var checkForUpdates: String { tr("app_updater.check_for_updates") }
        public static var title: String { tr("app_updater.title") }
        public static var permissionsRegrantTitle: String { tr("app_updater.permissions_regrant_title") }
        public static func permissionsRegrantBody(_ a0: String) -> String { tr("app_updater.permissions_regrant_body", a0) }
        public static func openPermission(_ a0: String) -> String { tr("app_updater.open_permission", a0) }
        /// The re-grant button for one permission id. The CJK templates quote the
        /// name (「通知」) with no space: the argument is always a translated name
        /// now, and a bare "打开通知" reads as "turn notifications on".
        public static func openPermissionButton(_ id: String) -> String { openPermission(permissionName(id)) }
        /// Display name for a permission id from `AppPermissionMigrationChecker`.
        /// The ids stay English: `systemSettingsURL(for:)` matches on them.
        public static func permissionName(_ id: String) -> String {
            switch id {
            case "Notifications": return tr("app_updater.permission_notifications")
            case "Accessibility": return tr("app_updater.permission_accessibility")
            default: return id
            }
        }
        public static func permissionList(_ ids: [String]) -> String { L10n.joinedList(ids.map(permissionName)) }
        public static var devidChannelTitle: String { tr("app_updater.devid_channel_title") }
        public static var masAutoUpdateWarning: String { tr("app_updater.mas_auto_update_warning") }
        public static var openAppStoreSettings: String { tr("app_updater.open_app_store_settings") }
        public static func upToDate(_ a0: String) -> String { tr("app_updater.up_to_date", a0) }
        public static var readyToInstall: String { tr("app_updater.ready_to_install") }
        public static func updateAvailableBody(_ a0: String) -> String { tr("app_updater.update_available_body", a0) }
        public static var installInstructions: String { tr("app_updater.install_instructions") }
        public static var downloadUpdate: String { tr("app_updater.download_update") }
        public static var installUpdateQuits: String { tr("app_updater.install_update_quits") }
        public static func errorManifestHttp(_ a0: Int) -> String { tr("app_updater.error_manifest_http", a0) }
        public static func verifySizeOutOfRange(_ a0: Int) -> String { tr("app_updater.verify_size_out_of_range", a0) }
        public static func verifySizeMismatch(_ a0: Int, _ a1: Int) -> String { tr("app_updater.verify_size_mismatch", a0, a1) }
        public static func verifyToolingUnavailable(_ a0: String) -> String { tr("app_updater.verify_tooling_unavailable", a0) }
        public static func errorServerUnreachable(_ a0: String) -> String { tr("app_updater.error_server_unreachable", a0) }
        public static var errorNotVerified: String { tr("app_updater.error_not_verified") }
        public static func errorInvalidManifestUrl(_ a0: String) -> String { tr("app_updater.error_invalid_manifest_url", a0) }
        public static func errorDmgHttp(_ a0: Int) -> String { tr("app_updater.error_dmg_http", a0) }
        public static func errorDmgShaMismatch(_ a0: String, _ a1: String) -> String { tr("app_updater.error_dmg_sha_mismatch", a0, a1) }
        public static func archUnavailable(_ a0: String, _ a1: String) -> String { tr("app_updater.arch_unavailable", a0, a1) }
        public static func verifyFailed(_ a0: String) -> String { tr("app_updater.verify_failed", a0) }
        public static func verifyInsecureScheme(_ a0: String) -> String { tr("app_updater.verify_insecure_scheme", a0) }
        public static func verifyUrlNotAllowed(_ a0: String) -> String { tr("app_updater.verify_url_not_allowed", a0) }
        public static func verifyDmgNotSigned(_ a0: String) -> String { tr("app_updater.verify_dmg_not_signed", a0) }
        public static func verifyDmgNotNotarized(_ a0: String) -> String { tr("app_updater.verify_dmg_not_notarized", a0) }
        public static func verifyMountFailed(_ a0: String) -> String { tr("app_updater.verify_mount_failed", a0) }
        public static var verifyNoApp: String { tr("app_updater.verify_no_app") }
        public static func verifyMultipleApps(_ a0: Int) -> String { tr("app_updater.verify_multiple_apps", a0) }
        public static func verifySymlink(_ a0: String) -> String { tr("app_updater.verify_symlink", a0) }
        public static func verifyAppNotSigned(_ a0: String) -> String { tr("app_updater.verify_app_not_signed", a0) }
        public static func verifyAppNotNotarized(_ a0: String) -> String { tr("app_updater.verify_app_not_notarized", a0) }
        public static var verifyInfoPlistUnreadable: String { tr("app_updater.verify_info_plist_unreadable") }
        public static func verifyVersionMismatch(_ a0: String, _ a1: String) -> String { tr("app_updater.verify_version_mismatch", a0, a1) }
        public static func verifyBuildMismatch(_ a0: String, _ a1: String) -> String { tr("app_updater.verify_build_mismatch", a0, a1) }
        public static func verifyNotUpgrade(_ a0: String, _ a1: String) -> String { tr("app_updater.verify_not_upgrade", a0, a1) }
    }

    public enum terminal {
        public static func windowTitle(_ a0: String) -> String { tr("terminal.window_title", a0) }
        public static var reconnect: String { tr("terminal.reconnect") }
        public static var disconnectedTitle: String { tr("terminal.disconnected_title") }
        public static func disconnectedMessage(_ a0: String) -> String { tr("terminal.disconnected_message", a0) }
        public static var sessionGoneTitle: String { tr("terminal.session_gone_title") }
        public static func sessionGoneMessage(_ a0: String) -> String { tr("terminal.session_gone_message", a0) }
        public static var helperUnreachableTitle: String { tr("terminal.helper_unreachable_title") }
        public static var helperUnreachableMessage: String { tr("terminal.helper_unreachable_message") }
        // xterm.js's two built-in English strings, handed to the web view by
        // `TerminalWebStrings`: the VoiceOver name of the terminal's input, and
        // what its screen-reader live region says when output floods it.
        public static var inputLabel: String { tr("terminal.input_label") }
        public static var tooMuchOutput: String { tr("terminal.too_much_output") }
    }

    public enum inAppTerminal {
        public static var menuTitle: String { tr("in_app_terminal.menu_title") }
        public static func newTerminal(_ a0: String) -> String { tr("in_app_terminal.new_terminal", a0) }
        public static var helperNotReadyMenuItem: String { tr("in_app_terminal.helper_not_ready_menu_item") }
        public static var notReadyTitle: String { tr("in_app_terminal.not_ready_title") }
        public static var notReadyBody: String { tr("in_app_terminal.not_ready_body") }
        public static var claudeBlockedTitle: String { tr("in_app_terminal.claude_blocked_title") }
        public static var claudeApiWarningTitle: String { tr("in_app_terminal.claude_api_warning_title") }
        public static func claudeHelperOutdatedBody(_ a0: String, _ a1: String) -> String { tr("in_app_terminal.claude_helper_outdated_body", a0, a1) }
        public static var startAnyway: String { tr("in_app_terminal.start_anyway") }
        public static var openTerminalHere: String { tr("in_app_terminal.open_terminal_here") }
        public static func chooseWorkingDirectory(_ a0: String) -> String { tr("in_app_terminal.choose_working_directory", a0) }
        public static func startFailedTitle(_ a0: String) -> String { tr("in_app_terminal.start_failed_title", a0) }
    }

    // MARK: - Quota tier names

    public enum quotaTier {
        public static var aiCredits: String { tr("quota_tier.ai_credits") }
        public static var billingCycle: String { tr("quota_tier.billing_cycle") }
        public static var bonus: String { tr("quota_tier.bonus") }
        public static var bonusCredits: String { tr("quota_tier.bonus_credits") }
        public static var cashBalance: String { tr("quota_tier.cash_balance") }
        public static var characters: String { tr("quota_tier.characters") }
        public static var credits: String { tr("quota_tier.credits") }
        public static var daily: String { tr("quota_tier.daily") }
        public static var `default`: String { tr("quota_tier.default") }
        public static var gemini5h: String { tr("quota_tier.gemini_5h") }
        public static var geminiWeekly: String { tr("quota_tier.gemini_weekly") }
        public static var claudeGPT5h: String { tr("quota_tier.claude_gpt_5h") }
        public static var claudeGPTWeekly: String { tr("quota_tier.claude_gpt_weekly") }
        public static var extraUsage: String { tr("quota_tier.extra_usage") }
        public static var hours4: String { tr("quota_tier.hours_4") }
        public static var hours5: String { tr("quota_tier.hours_5") }
        public static var keyLimit: String { tr("quota_tier.key_limit") }
        public static var monthly: String { tr("quota_tier.monthly") }
        public static var onDemand: String { tr("quota_tier.on_demand") }
        public static var openSource: String { tr("quota_tier.open_source") }
        public static var opusOnly: String { tr("quota_tier.opus_only") }
        public static var opusWeekly: String { tr("quota_tier.opus_weekly") }
        public static var otherModels: String { tr("quota_tier.other_models") }
        public static var overall: String { tr("quota_tier.overall") }
        public static var planIncluded: String { tr("quota_tier.plan_included") }
        public static var professionalVoices: String { tr("quota_tier.professional_voices") }
        public static var purchased: String { tr("quota_tier.purchased") }
        public static var quotaFallback: String { tr("quota_tier.quota_fallback") }
        public static var rateLimit5h: String { tr("quota_tier.rate_limit_5h") }
        public static var recurring: String { tr("quota_tier.recurring") }
        public static var refreshCredits: String { tr("quota_tier.refresh_credits") }
        public static var requests: String { tr("quota_tier.requests") }
        public static var rollingWindow: String { tr("quota_tier.rolling_window") }
        public static var session: String { tr("quota_tier.session") }
        public static var sonnetOnly: String { tr("quota_tier.sonnet_only") }
        public static var sonnetWeekly: String { tr("quota_tier.sonnet_weekly") }
        public static var tariffCredits: String { tr("quota_tier.tariff_credits") }
        public static var timeLimit: String { tr("quota_tier.time_limit") }
        public static var tokens: String { tr("quota_tier.tokens") }
        public static var voiceSlots: String { tr("quota_tier.voice_slots") }
        public static var voucherBalance: String { tr("quota_tier.voucher_balance") }
        public static var weekly: String { tr("quota_tier.weekly") }
        public static var window5h: String { tr("quota_tier.window_5h") }
        public static var windowFallback: String { tr("quota_tier.window_fallback") }

        /// "1,250 credits left", "1 credit left", "0 credits left": Codex's credits
        /// balance (`CodexCreditsBalance`). A count of credits, so no currency sign.
        /// Takes the number, not the formatted text, so it can pick the singular.
        public static func creditsLeft(_ credits: Double) -> String {
            let formatted = DisplayFormat.decimal(credits, upToFractionDigits: 2)
            let isOne = (credits * 100).rounded() == 100
            return isOne
                ? tr("quota_tier.credits_left_one", formatted)
                : tr("quota_tier.credits_left", formatted)
        }

        /// Display text for a quota tier name.
        ///
        /// The stored name is always English: it is uploaded to the cloud, used as
        /// the quota alert's `suppression_key`, used as a `ForEach` id, and
        /// `WatchRingMath.weeklyTier` finds the weekly window by matching "week"
        /// in it. Only the rendering is translated.
        ///
        /// Matched case-insensitively: producers disagree on capitalization
        /// ("Voice slots" and "Professional voices" really are lowercase
        /// mid-phrase), and no two names differ by case alone —
        /// `scripts/check_quota_tier_names.py` checks that.
        ///
        /// The 16 names deliberately NOT translated are vendor products, plans,
        /// models, coined units or currency codes; translating them would stop the
        /// row matching the vendor's own billing page. They are listed with their
        /// reasons in `scripts/quota_tier_names.json`.
        public static func localized(_ raw: String) -> String {
            switch raw.lowercased() {
            case "4-hour": return hours4
            case "5-hour": return hours5
            case "5h rate limit": return rateLimit5h
            case "5h window": return window5h
            case "ai credits": return aiCredits
            case "billing cycle": return billingCycle
            case "bonus": return bonus
            case "bonus credits": return bonusCredits
            case "cash": return cashBalance
            case "gemini (5h)": return gemini5h
            case "gemini (weekly)": return geminiWeekly
            case "claude & gpt (5h)": return claudeGPT5h
            case "claude & gpt (weekly)": return claudeGPTWeekly
            case "characters": return characters
            case "credits": return credits
            case "daily": return daily
            case "default": return `default`
            case "extra usage": return extraUsage
            case "key limit": return keyLimit
            case "monthly": return monthly
            case "on-demand": return onDemand
            case "open source": return openSource
            case "opus (weekly)": return opusWeekly
            case "opus only": return opusOnly
            case "other": return otherModels
            case "overall": return overall
            case "plan": return planIncluded
            case "professional voices": return professionalVoices
            case "purchased": return purchased
            case "quota": return quotaFallback
            case "recurring": return recurring
            case "refresh": return refreshCredits
            case "requests": return requests
            case "rolling": return rollingWindow
            case "session": return session
            case "sonnet (weekly)": return sonnetWeekly
            case "sonnet only": return sonnetOnly
            case "tariff credits": return tariffCredits
            case "time": return timeLimit
            case "tokens": return tokens
            case "voice slots": return voiceSlots
            case "voucher": return voucherBalance
            case "weekly": return weekly
            case "window": return windowFallback
            default: return raw
            }
        }
    }

    // MARK: - Collector errors

    /// The three wrappers `CollectorError.errorDescription` puts around a
    /// payload. They surface in macOS Settings under a provider's Test
    /// Connection result, so they are user-facing copy — but the gate could not
    /// see them until the `case ... let x` blind spot was fixed, which is how
    /// two of GeminiOAuthError's eleven cases stayed English while the other
    /// nine were localized.
    ///
    /// The interpolated payloads stay as they are: a URL, a provider name and a
    /// technical decoding fragment are not translatable, and mixing an English
    /// fragment inside a localized wrapper is the existing precedent
    /// (`provider_config.error_claude_parse_failed`).
    public enum collectorError {
        /// `english: true` renders the en.lproj text whatever the UI language, for logs.
        public static func invalidURL(_ url: String, english: Bool = false) -> String {
            tr("collector_error.invalid_url", english: english, url)
        }
        /// Positional: the provider name and the status code swap order in
        /// several of the six locales.
        public static func httpStatus(_ provider: String, _ status: Int, english: Bool = false) -> String {
            tr("collector_error.http_status", english: english, provider, status)
        }
        /// `CollectorError.errorCode`. Positional for the same reason.
        public static func errorCode(_ provider: String, _ code: Int, english: Bool = false) -> String {
            tr("collector_error.error_code", english: english, provider, code)
        }
        public static func parseFailed(_ detail: String, english: Bool = false) -> String {
            tr("collector_error.parse_failed", english: english, detail)
        }
        /// `CollectorError.noData`: setup problems the user can fix, not parse failures.
        public static func noProjectsForKey(_ provider: String, english: Bool = false) -> String {
            tr("collector_error.no_projects_for_key", english: english, provider)
        }
        public static func noQuotaForProject(_ provider: String, english: Bool = false) -> String {
            tr("collector_error.no_quota_for_project", english: english, provider)
        }
        /// `CollectorError.retired(.geminiCLIPersonalAccounts)`.
        public static func geminiCLIPersonalAccountsRetired(english: Bool = false) -> String {
            tr("collector_error.gemini_cli_personal_accounts_retired", english: english)
        }
    }

    // MARK: - Alert kinds

    /// Localized rendering for the alert templates the three generators emit.
    /// See `AlertPresentation` for why this is recovered from the English
    /// rather than read from a structured column.
    ///
    /// Every numeric parameter is a `%@`, not a `%d` or `%f`, on purpose: the
    /// captured text is passed through exactly as the producer formatted it.
    /// The Swift generator writes an integer percent, the Python helper writes
    /// one decimal place, and re-formatting here would make the same alert read
    /// differently depending on which machine raised it.
    public enum alertKind {
        public static var deviceCPUTitle: String { tr("alert_kind.device_cpu_title") }
        public static func deviceCPUMessage(_ percent: String) -> String {
            tr("alert_kind.device_cpu_message", percent)
        }

        public static func sessionCPUTitle(_ session: String) -> String {
            tr("alert_kind.session_cpu_title", session)
        }
        /// v1.58 (P1-6): the title when the alert's session is not named
        /// ("Hide personal information" on and no provider to name it by):
        /// "A session is consuming high CPU".
        public static var sessionCPUTitleUnnamed: String { tr("alert_kind.session_cpu_title_unnamed") }
        /// Swift `AlertGenerator`: normalized against total system capacity.
        public static func sessionCPUMessageSystem(_ percent: String, _ cores: String, _ provider: String) -> String {
            tr("alert_kind.session_cpu_message_system", percent, cores, provider)
        }
        /// Python helper: raw per-process CPU.
        public static func sessionCPUMessageProcess(_ percent: String, _ provider: String) -> String {
            tr("alert_kind.session_cpu_message_process", percent, provider)
        }
        /// Tauri desktop: raw per-process CPU, plus the project.
        public static func sessionCPUMessageProcessInProject(_ percent: String, _ provider: String, _ project: String) -> String {
            tr("alert_kind.session_cpu_message_process_in_project", percent, provider, project)
        }
        /// v1.58 (P1-6): the same with "Hide personal information" on and a
        /// project that has no number: "… for Codex in a hidden project.",
        /// worded for the sentence rather than the "Hidden project" label put
        /// into it.
        public static func sessionCPUMessageProcessInHiddenProject(_ percent: String, _ provider: String) -> String {
            tr("alert_kind.session_cpu_message_process_in_hidden_project", percent, provider)
        }

        public static func sessionLongTitle(_ session: String) -> String {
            tr("alert_kind.session_long_title", session)
        }
        /// v1.58 (P1-6): as `sessionCPUTitleUnnamed`: "A session has been
        /// running for a long time".
        public static var sessionLongTitleUnnamed: String { tr("alert_kind.session_long_title_unnamed") }
        public static var sessionLongMessage: String { tr("alert_kind.session_long_message") }

        public static func quotaTitle(_ provider: String, _ tier: String, _ used: String) -> String {
            tr("alert_kind.quota_title", provider, tier, used)
        }
        public static func quotaMessage(_ tier: String, _ used: String, _ remaining: String) -> String {
            tr("alert_kind.quota_message", tier, used, remaining)
        }
        public static func quotaMessageReset(_ tier: String, _ used: String, _ remaining: String, _ reset: String) -> String {
            tr("alert_kind.quota_message_reset", tier, used, remaining, reset)
        }

        public static func budgetDailyTitle(_ amount: String) -> String {
            tr("alert_kind.budget_daily_title", amount)
        }
        public static func budgetDailyMessage(_ spend: String, _ budget: String) -> String {
            tr("alert_kind.budget_daily_message", spend, budget)
        }
        public static func budgetWeeklyTitle(_ amount: String) -> String {
            tr("alert_kind.budget_weekly_title", amount)
        }
        public static func budgetWeeklyMessage(_ spend: String, _ budget: String) -> String {
            tr("alert_kind.budget_weekly_message", spend, budget)
        }

        /// The title of the local notification for an alert: the app's name and the
        /// severity word, "CLI Pulse: Critical". A key rather than an interpolation,
        /// so Chinese can use its full-width colon ("CLI Pulse：严重").
        public static func notificationTitle(_ severity: String) -> String {
            tr("alert_kind.notification_title", severity)
        }

        /// Title-case, for a severity shown on its own. Deliberately NOT
        /// `alerts.severity_critical`, whose value is the lowercase "critical"
        /// used mid-sentence in a count phrase.
        public static var severityCritical: String { tr("alert_kind.severity_critical") }
        public static var severityWarning: String { tr("alert_kind.severity_warning") }
        public static var severityInfo: String { tr("alert_kind.severity_info") }

        public static var sourceDevice: String { tr("alert_kind.source_device") }
        public static var sourceSession: String { tr("alert_kind.source_session") }
        /// "Session" in English whatever the UI language: what stands in for
        /// a session's stored name inside an alert's stored English with "Hide
        /// personal information" on and no provider to name it by (v1.58, P1-6).
        public static var sourceSessionEnglish: String { tr("alert_kind.source_session", english: true) }
        public static var sourceQuota: String { tr("alert_kind.source_quota") }
        public static var sourceBudget: String { tr("alert_kind.source_budget") }
        public static var sourceProvider: String { tr("alert_kind.source_provider") }
        public static var sourceProject: String { tr("alert_kind.source_project") }
        /// Retired kind; historical rows still carry it.
        public static var sourceSwarm: String { tr("alert_kind.source_swarm") }
    }

    /// 1.67: the notification for a limit that should be back
    /// (`QuotaResetNotices`). `limit` is the limit's name on the card.
    public enum quotaReset {
        public static func title(_ provider: String) -> String { tr("quota_reset.title", provider) }
        public static func body(_ limit: String) -> String { tr("quota_reset.body", limit) }
    }

    // MARK: - Siri / Shortcuts (runtime text)

    /// Text the App Intents build at RUNTIME — dialogs and the spoken summary.
    /// These can go through L10n because the intents are compiled into the iOS
    /// app target, which links CLIPulseCore.
    ///
    /// The intents' STATIC strings — titles, descriptions, parameter names and
    /// Shortcut phrases — cannot: the system reads those from the app bundle's
    /// own `Localizable.strings` / `AppShortcuts.strings`, sometimes before the
    /// app has run, so they live in `CLI Pulse Bar iOS/<locale>.lproj`.
    public enum intents {
        public static var noDataDialog: String { tr("intents.no_data_dialog") }
        public static var noDataValue: String { tr("intents.no_data_value") }

        /// The summary used to be one English string built by concatenation with
        /// inline plurals ("\(n) active \(n == 1 ? "session" : "sessions")"),
        /// which no translation can follow. It is now whole clauses joined by a
        /// locale's own separator, and reads identically in English.
        public static func statusToday(_ usage: String, _ cost: String) -> String {
            tr("intents.status_today", usage, cost)
        }
        public static func activeSessions(_ count: Int) -> String {
            count == 1 ? tr("intents.active_sessions_one", count) : tr("intents.active_sessions", count)
        }
        public static func openAlerts(_ count: Int) -> String {
            count == 1 ? tr("intents.open_alerts_one", count) : tr("intents.open_alerts", count)
        }
        public static var noOpenAlerts: String { tr("intents.no_open_alerts") }
        public static var clauseSeparator: String { tr("intents.clause_separator") }
        public static var sentenceEnd: String { tr("intents.sentence_end") }

        /// The whole spoken answer of "Get CLI Pulse Status": whole clauses joined
        /// by the locale's own separator.
        ///
        /// It lives here rather than in `GetStatusIntent.perform` so that
        /// `IntentSpeechTests` tests the code Siri actually runs. The intent is in
        /// the iOS app target, which `swift test` does not build, and the test used
        /// to assert on a private copy of this composition — which stays green
        /// whatever the intent does.
        public static func statusSummary(usage: String, cost: String, sessions: Int, alerts: Int) -> String {
            var clauses = [statusToday(usage, cost)]
            if sessions > 0 {
                clauses.append(activeSessions(sessions))
            }
            clauses.append(alerts > 0 ? openAlerts(alerts) : noOpenAlerts)
            return clauses.joined(separator: clauseSeparator) + sentenceEnd
        }
        public static var lessThanOneCent: String { tr("intents.less_than_one_cent") }
        /// "less than ¥0.01": the spoken small-cost floor for a currency other than
        /// the dollar, whose floor keeps its own words (`lessThanOneCent`).
        public static func lessThanAmount(_ amount: String) -> String {
            tr("intents.less_than_amount", amount)
        }

        public static func providerNotConfigured(_ provider: String) -> String {
            tr("intents.provider_not_configured", provider)
        }
        /// The whole spoken answer of "Get Provider Quota": the share that is
        /// left, as the cards show it, or without a measured quota what was used
        /// today. Up to 1.67 the intent subtracted today's tokens from a quota
        /// that is mostly a percentage, and Siri said "0 left".
        ///
        /// It lives here for the same reason as `statusSummary`.
        public static func providerQuota(
            _ provider: String, quota: Int?, percentUsed: Double?, used: String
        ) -> String {
            guard (quota ?? 0) > 0, let percentUsed else { return providerUsageNoQuota(provider, used) }
            return providerQuotaLeft(provider, QuotaPercent.usedAndLeft(usedFraction: percentUsed).left)
        }
        public static func providerQuotaLeft(_ provider: String, _ percent: Int) -> String {
            tr("intents.provider_quota_left", provider, percent)
        }
        public static func providerUsageNoQuota(_ provider: String, _ used: String) -> String {
            tr("intents.provider_usage_no_quota", provider, used)
        }
    }

    // MARK: - Collector credential problems

    /// See `CredentialProblem`. One switch, rendered in the active locale for the UI
    /// and in English for logs. Every key is written out as a string literal so the
    /// code-to-catalogue check in `check_apple_strings_parity.py` verifies it exists.
    public enum collectorCredential {
        static func text(_ issue: CredentialIssue, english: Bool) -> String {
            switch issue {
            case .noAPIKey: return tr("collector_credential.no_api_key", english: english)
            case .noAPIToken: return tr("collector_credential.no_api_token", english: english)
            case .noCredentials: return tr("collector_credential.no_credentials", english: english)
            case .noAPIKeyOrCookie: return tr("collector_credential.no_api_key_or_cookie", english: english)
            case .noAPIKeySetEnv(let a0): return tr("collector_credential.no_api_key_set_env", english: english, a0)
            case .noAPIKeySetEnvOrConfigure(let a0): return tr("collector_credential.no_api_key_set_env_or_configure", english: english, a0)
            case .noBaseURLSetEnv(let a0): return tr("collector_credential.no_base_url_set_env", english: english, a0)
            case .noDeploymentSetEnv(let a0): return tr("collector_credential.no_deployment_set_env", english: english, a0)
            case .noEndpointSetEnv(let a0): return tr("collector_credential.no_endpoint_set_env", english: english, a0)
            case .setEnvPair(let a0, let a1): return tr("collector_credential.set_env_pair", english: english, a0, a1)
            case .noFileFound(let a0): return tr("collector_credential.no_file_found", english: english, a0)
            case .noGCPProject(let a0): return tr("collector_credential.no_gcp_project", english: english, a0)
            case .gcloudADCNotFound(let a0): return tr("collector_credential.gcloud_adc_not_found", english: english, a0)
            case .adcNoRefreshToken: return tr("collector_credential.adc_no_refresh_token", english: english)
            case .adcMissingClient: return tr("collector_credential.adc_missing_client", english: english)
            case .serviceAccountNeedsGcloud(let a0): return tr("collector_credential.service_account_needs_gcloud", english: english, a0)
            case .couldNotDiscoverWorkspace(let a0, let a1): return tr("collector_credential.could_not_discover_workspace", english: english, a0, a1)
            case .developerIDBuildOnly: return tr("collector_credential.developer_id_build_only", english: english)
            case .orgAdminKeyRequired(let a0): return tr("collector_credential.org_admin_key_required", english: english, a0)
            case .noSessionCookieImportable: return tr("collector_credential.no_session_cookie_importable", english: english)
            case .noSessionCookie: return tr("collector_credential.no_session_cookie", english: english)
            case .noNamedSessionCookie(let a0): return tr("collector_credential.no_named_session_cookie", english: english, a0)
            case .noNamedCookie(let a0): return tr("collector_credential.no_named_cookie", english: english, a0)
            case .noAuthTokenImportable: return tr("collector_credential.no_auth_token_importable", english: english)
            case .cookieMissingField(let a0): return tr("collector_credential.cookie_missing_field", english: english, a0)
            case .cookieMissingValue(let a0): return tr("collector_credential.cookie_missing_value", english: english, a0)
            case .cookieMissingFieldLogIn(let a0): return tr("collector_credential.cookie_missing_field_log_in", english: english, a0)
            case .cookieMissingFieldNotSignedIn(let a0): return tr("collector_credential.cookie_missing_field_not_signed_in", english: english, a0)
            case .cookieNeedsFieldsLogInAt(let a0, let a1): return tr("collector_credential.cookie_needs_fields_log_in_at", english: english, a0, a1)
            case .pasteSessionBundleOrSetEnv(let a0, let a1): return tr("collector_credential.paste_session_bundle_or_set_env", english: english, a0, a1)
            case .signInAtOrSetEnv(let a0, let a1): return tr("collector_credential.sign_in_at_or_set_env", english: english, a0, a1)
            case .notSignedInOpenOrPaste(let a0): return tr("collector_credential.not_signed_in_open_or_paste", english: english, a0)
            case .botProtectionBlocked(let a0): return tr("collector_credential.bot_protection_blocked", english: english, a0)
            case .loginRequired: return tr("collector_credential.login_required", english: english)
            case .sessionExpiredOrUnauthorized: return tr("collector_credential.session_expired_or_unauthorized", english: english)
            case .sessionExpiredSignInAgain: return tr("collector_credential.session_expired_sign_in_again", english: english)
            case .sessionExpiredLogInAgain: return tr("collector_credential.session_expired_log_in_again", english: english)
            case .sessionExpiredInvalid: return tr("collector_credential.session_expired_invalid", english: english)
            case .sessionExpiredInvalidHint(let a0, let a1): return tr("collector_credential.session_expired_invalid_hint", english: english, a0, a1)
            case .unauthenticatedHint(let a0, let a1): return tr("collector_credential.unauthenticated_hint", english: english, a0, a1)
            case .unauthorized: return tr("collector_credential.unauthorized", english: english)
            case .apiKeyRejected: return tr("collector_credential.api_key_rejected", english: english)
            case .apiKeyRejectedStatus(let a0): return tr("collector_credential.api_key_rejected_status", english: english, a0)
            case .sessionRejected: return tr("collector_credential.session_rejected", english: english)
            case .redirectedOffOrigin: return tr("collector_credential.redirected_off_origin", english: english)
            case .credentialsRejectedBy(let a0): return tr("collector_credential.credentials_rejected_by", english: english, a0)
            case .tokenExpiredReconnectOAuth: return tr("collector_credential.token_expired_reconnect_oauth", english: english)
            case .tokenExpiredNoRefreshToken: return tr("collector_credential.token_expired_no_refresh_token", english: english)
            case .tokenExpiredSilenced(let a0): return tr("collector_credential.token_expired_silenced", english: english, a0)
            case .tokenRefreshFailedRun(let a0, let a1): return tr("collector_credential.token_refresh_failed_run", english: english, a0, a1)
            case .authFileMissingAccessToken(let a0): return tr("collector_credential.auth_file_missing_access_token", english: english, a0)
            case .apiKeyNotConfigured(let a0): return tr("collector_credential.api_key_not_configured", english: english, a0)
            case .serverMessage(let a0): return tr("collector_credential.detail", english: english, a0)
            case .zedSignInFromEditor: return tr("collector_status.zed_sign_in_from_editor", english: english)
            case .zedKeychainNeedsApproval: return tr("collector_status.zed_keychain_needs_approval", english: english)
            case .zedKeychainReadFailed(let a0): return tr("collector_status.zed_keychain_read_failed", english: english, a0)
            case .zedCredentialsExpired: return tr("collector_status.zed_credentials_expired", english: english)
            }
        }

        /// "Provider: message". Its own key because the separator differs by locale
        /// (full-width "：" in Chinese).
        static func withProvider(_ provider: String, _ body: String, english: Bool) -> String {
            tr("collector_credential.with_provider", english: english, provider, body)
        }
    }
}

#if !SWIFT_PACKAGE
private final class BundleToken {}
#endif
