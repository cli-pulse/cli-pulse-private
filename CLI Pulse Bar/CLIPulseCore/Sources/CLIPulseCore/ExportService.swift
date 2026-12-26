import Foundation

/// Generates CSV export files from CLI Pulse data.
/// Used by iOS, macOS, and watchOS for data export.
public enum ExportService {

    // MARK: - Sessions CSV

    /// Export sessions to a CSV file. Returns the temporary file URL.
    ///
    /// v1.58 (P1-6): with "Hide personal information" on, Name is the row's
    /// title as the Sessions tab shows it then ("Codex · Project 2", "Claude
    /// session"), never the stored name, which can be a command line with a
    /// path in it; and Project is the masked project ("Project 2", "Hidden
    /// project", or empty for none). Both are then words the app wrote, and
    /// in English whatever the reader's language: this is a data file, whose
    /// headers, Status and stored values are English too. With it off both
    /// columns are the stored values, as before.
    ///
    /// Usage, Cost and Requests are "N/A", as the provider export writes a
    /// value it does not have, on a row found by a process scan: its figures
    /// are its running time (`SessionRecord.hasProcessHeuristicMetrics`).
    public static func exportSessionsCSV(
        sessions: [SessionRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers
    ) -> URL? {
        writeTemp(
            sessionsCSV(sessions: sessions, hidePersonalInfo: hidePersonalInfo, projectNumbers: projectNumbers),
            name: "cli-pulse-sessions.csv")
    }

    static func sessionsCSV(
        sessions: [SessionRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers
    ) -> String {
        var csv = "ID,Name,Provider,Project,Status,Usage,Cost,Requests,Errors,Started,Last Active\n"
        for s in sessions {
            let name = hidePersonalInfo
                ? PersonalInfoMask.sessionTitle(s, numbers: projectNumbers, hidePersonalInfo: true, english: true)
                : s.name
            let project = hidePersonalInfo
                ? PersonalInfoMask.sessionProject(
                    s, numbers: projectNumbers, hidePersonalInfo: true, english: true) ?? ""
                : s.project
            let measured = !s.hasProcessHeuristicMetrics
            csv += "\(esc(s.id)),\(esc(name)),\(esc(s.provider)),\(esc(project)),"
            csv += "\(esc(s.status)),\(measured ? "\(s.total_usage)" : "N/A"),\(measured ? "\(s.estimated_cost)" : "N/A"),"
            csv += "\(measured ? "\(s.requests)" : "N/A"),\(s.error_count),\(esc(s.started_at)),\(esc(s.last_active_at))\n"
        }
        return csv
    }

    // MARK: - Provider Summary CSV

    /// Export provider usage summary to a CSV file.
    public static func exportProviderSummaryCSV(providers: [ProviderUsage]) -> URL? {
        var csv = "Provider,Today Usage,Week Usage,Est. Cost (Week),Remaining,Quota,Plan Type,Reset Time\n"
        for p in providers {
            csv += "\(esc(p.provider)),\(p.today_usage),\(p.week_usage),"
            csv += "\(p.estimated_cost_week),"
            csv += "\(p.remaining.map(String.init) ?? "N/A"),"
            csv += "\(p.quota.map(String.init) ?? "N/A"),"
            csv += "\(esc(p.plan_type ?? "")),\(esc(p.reset_time ?? ""))\n"
        }
        return writeTemp(csv, name: "cli-pulse-providers.csv")
    }

    // MARK: - Alerts CSV

    /// Export alerts to a CSV file.
    ///
    /// v1.58 (P1-6): with "Hide personal information" on, the stored English
    /// Title and Message have the session's stored name replaced by its
    /// provider and the project by "Project N" or "Hidden project"
    /// (`PersonalInfoMask.alertStoredText`), and Project is masked the same
    /// way: in English, as the rest of this data file is.
    public static func exportAlertsCSV(
        alerts: [AlertRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers
    ) -> URL? {
        writeTemp(
            alertsCSV(alerts: alerts, hidePersonalInfo: hidePersonalInfo, projectNumbers: projectNumbers),
            name: "cli-pulse-alerts.csv")
    }

    static func alertsCSV(
        alerts: [AlertRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers
    ) -> String {
        var csv = "ID,Type,Severity,Title,Message,Provider,Project,Created,Read,Resolved\n"
        for a in alerts {
            let text = PersonalInfoMask.alertStoredText(
                a, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo)
            let project = hidePersonalInfo
                ? PersonalInfoMask.projectName(
                    a.related_project_name, numbers: projectNumbers, hidePersonalInfo: true, english: true) ?? ""
                : a.related_project_name ?? ""
            csv += "\(esc(a.id)),\(esc(a.type)),\(esc(a.severity)),\(esc(text.title)),"
            csv += "\(esc(text.message)),\(esc(a.related_provider ?? "")),"
            csv += "\(esc(project)),\(esc(a.created_at)),"
            csv += "\(a.is_read),\(a.is_resolved)\n"
        }
        return csv
    }

    // MARK: - Cost Report CSV

    /// The rows of "Top Sessions by Cost", in the cost report and the PDF:
    /// not the ones found by a process scan. Such a row has no cost
    /// (`SessionRecord.hasProcessHeuristicMetrics`), and rows synced before
    /// 1.67 carry its running time at a flat rate as one. Both leave the
    /// section out when this is empty.
    static func topSessions(_ sessions: [SessionRecord], limit: Int) -> [SessionRecord] {
        Array(sessions.filter { !$0.hasProcessHeuristicMetrics }
            .sorted { $0.estimated_cost > $1.estimated_cost }
            .prefix(limit))
    }

    /// Export a combined cost report with dashboard + provider breakdown.
    public static func exportCostReportCSV(
        dashboard: DashboardSummary?,
        counts: DashboardCounts,
        providers: [ProviderUsage],
        sessions: [SessionRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers
    ) -> URL? {
        writeTemp(costReportCSV(dashboard: dashboard, counts: counts, providers: providers, sessions: sessions,
                                hidePersonalInfo: hidePersonalInfo, projectNumbers: projectNumbers),
                  name: "cli-pulse-cost-report.csv")
    }

    /// The two kinds of CSV in this file are localized differently, on purpose.
    ///
    /// The sessions / providers / alerts exports above are DATA files: their
    /// header rows are column identifiers that a script, an import or a pivot
    /// table keys on, so they stay English in every language.
    ///
    /// This cost report is a DOCUMENT: the CSV twin of the PDF report, offered
    /// beside it under the same translated Export menu, and read by a person in
    /// Numbers or Excel. So its title, section headings, row labels, column
    /// headers and "N/A" are translated, from the keys the PDF already uses
    /// (plus a title and a "Generated" label of its own; the PDF's versions are
    /// "Monthly Report" and a single "Generated: %@" string).
    /// Only the words are: every value cell stays raw — numbers unformatted so
    /// a spreadsheet can still sum them, the timestamp ISO 8601, and session
    /// status as the server sends it (the PDF keeps it raw too), so a filter on
    /// it does not depend on the language the file was exported in.
    ///
    /// It starts with a UTF-8 byte-order mark. Excel opens a CSV without one in
    /// the system's legacy code page, which would turn every translated heading
    /// into mojibake for exactly the ja/zh/ko readers this is for; Numbers and
    /// other readers skip the mark.
    ///
    /// v1.58 (P1-6): a top session's project is the session detail's Project
    /// field (`PersonalInfoMask.sessionDetailProject`): its folder's name,
    /// "Unknown" in the reader's language rather than a producer's English
    /// placeholder, and with "Hide personal information" on "Project N" or
    /// "Hidden project".
    ///
    /// 1.60 (59-05): Active Sessions and Online Devices are `counts`, counted
    /// from the rows at the time of the export, not the dashboard's figures.
    static func costReportCSV(
        dashboard: DashboardSummary?,
        counts: DashboardCounts,
        providers: [ProviderUsage],
        sessions: [SessionRecord],
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers,
        generatedAt: Date = Date()
    ) -> String {
        func row(_ cells: [String]) -> String {
            cells.joined(separator: ",") + "\n"
        }
        let na = esc(L10n.pdf.na)

        var csv = "\u{FEFF}" + row([esc(L10n.dashboard.costReportTitle)])
        // Label and timestamp in two cells, as the English report always had
        // them, so the timestamp stays a value a spreadsheet can read on its own.
        csv += row([esc(L10n.dashboard.costReportGenerated), sharedISO8601Formatter.string(from: generatedAt)]) + "\n"

        if let d = dashboard {
            csv += row([esc(L10n.pdf.summary)])
            csv += row([esc(L10n.pdf.todayUsage), "\(d.total_usage_today)"])
            csv += row([esc(L10n.pdf.todayEstimatedCost), "$\(d.total_estimated_cost_today)"])
            csv += row([esc(L10n.pdf.activeSessions), "\(counts.activeSessions)"])
            csv += row([esc(L10n.pdf.onlineDevices), "\(counts.onlineDevices)"])
            csv += row([esc(L10n.pdf.unresolvedAlerts), "\(d.unresolved_alerts)"]) + "\n"
        }

        csv += row([esc(L10n.pdf.providerBreakdown)])
        csv += row([L10n.pdf.hProvider, L10n.pdf.hWeekUsage, L10n.pdf.hEstCost,
                    L10n.pdf.hRemaining, L10n.pdf.hQuota].map(esc))
        for p in providers {
            csv += row([esc(p.provider), "\(p.week_usage)", "\(p.estimated_cost_week)",
                        p.remaining.map(String.init) ?? na, p.quota.map(String.init) ?? na])
        }

        let top = topSessions(sessions, limit: 20)
        guard !top.isEmpty else { return csv }
        csv += "\n" + row([esc(L10n.pdf.topSessions)])
        csv += row([L10n.pdf.hProvider, L10n.pdf.hProject, L10n.pdf.hCost,
                    L10n.pdf.hUsage, L10n.pdf.hStatus].map(esc))
        for s in top {
            let project = PersonalInfoMask.sessionDetailProject(
                s, numbers: projectNumbers, hidePersonalInfo: hidePersonalInfo)
            csv += row([esc(s.provider), esc(project), "\(s.estimated_cost)", "\(s.total_usage)", esc(s.status)])
        }
        return csv
    }

    // MARK: - PDF Report

    #if canImport(PDFKit) && !os(watchOS)
    /// Export a monthly PDF report. Returns the saved file URL.
    ///
    /// iter23: `destinationURL` lets a caller (e.g. the macOS
    /// `OverviewTab` Export menu) hand the user-selected URL from
    /// `NSSavePanel` straight through to the generator — the panel's
    /// security-scoped URL is what makes Downloads writes work
    /// inside the App Store sandbox. When `nil`, the generator
    /// resolves a Downloads-or-temp default.
    public static func exportPDFReport(
        dashboard: DashboardSummary?,
        counts: DashboardCounts,
        providers: [ProviderUsage],
        sessions: [SessionRecord],
        dailyUsage: [DailyUsage],
        costForecast: CostForecast?,
        hidePersonalInfo: Bool,
        projectNumbers: ProjectNameNumbers,
        destinationURL: URL? = nil
    ) -> URL? {
        PDFReportGenerator.generateReport(
            dashboard: dashboard,
            counts: counts,
            providers: providers,
            sessions: sessions,
            dailyUsage: dailyUsage,
            costForecast: costForecast,
            hidePersonalInfo: hidePersonalInfo,
            projectNumbers: projectNumbers,
            destinationURL: destinationURL
        )
    }
    #endif

    // MARK: - Save

    /// 1.68: puts an exported CSV where the Mac's save panel said, and removes
    /// the temporary file whatever happens. Throws what macOS says about a
    /// place it cannot write to; nil is an export that could not write its
    /// temporary file.
    public static func save(_ exported: URL?, to destination: URL) throws {
        guard let exported else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: exported) }
        try Data(contentsOf: exported).write(to: destination)
    }

    // MARK: - Helpers

    private static func esc(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    private static func writeTemp(_ content: String, name: String) -> URL? {
        // v1.10.6: prefix with a UUID so parallel callers (especially
        // `swift test --parallel`) don't clobber each other's output when
        // two tests both hit e.g. exportProviderSummaryCSV — race between
        // atomic writes silently produced stale reads and crashed consumers
        // that assumed their own data was on disk.
        let unique = UUID().uuidString
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(unique)-\(name)")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
