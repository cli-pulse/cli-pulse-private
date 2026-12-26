import XCTest
@testable import CLIPulseCore

#if os(macOS)

final class AlertGeneratorTests: XCTestCase {

    // MARK: - Helpers

    private func makeSession(id: String = "s1", requests: Int = 0) -> SessionRecord {
        SessionRecord(
            id: id, name: "Test Session", provider: "Claude",
            project: "test-project", device_name: "Mac",
            started_at: "2026-04-20T10:00:00Z",
            last_active_at: "2026-04-20T10:00:00Z",
            status: "active", total_usage: 100,
            estimated_cost: 0.01, cost_status: "normal",
            requests: requests, error_count: 0
        )
    }

    private func makeProvider(
        provider: String = "Claude",
        today_usage: Int = 0,
        estimated_cost_week: Double = 0,
        quota: Int? = nil,
        remaining: Int? = nil,
        tiers: [TierDTO] = []
    ) -> ProviderUsage {
        ProviderUsage(
            provider: provider, today_usage: today_usage, week_usage: 0,
            estimated_cost_today: 0, estimated_cost_week: estimated_cost_week,
            cost_status_today: "normal", cost_status_week: "normal",
            quota: quota, remaining: remaining,
            tiers: tiers,
            status_text: "ok",
            trend: [], recent_sessions: [], recent_errors: []
        )
    }

    // MARK: - generate(): device CPU rule

    func testNoAlertsWhenCPULowAndNoSessions() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 50, memoryUsage: 40)
        let alerts = AlertGenerator.generate(device: snap, sessions: [])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testCpuAlertFiresAtThreshold() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 85, memoryUsage: 40)
        let alerts = AlertGenerator.generate(device: snap, sessions: [])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["type"] as? String, "Usage Spike")
        XCTAssertEqual(alerts[0]["severity"] as? String, "Warning")
        XCTAssertEqual(alerts[0]["source_kind"] as? String, "device")
    }

    // Iter3 (post-Codex review on PR #18) — cpu-spike id must NOT
    // rotate hourly. The previous hourly bucket caused
    // resolved / snoozed alerts to re-fire as new unresolved rows
    // every hour the device stayed above 85%, with no Settings
    // knob to silence it. Stable id lets the existing suppression
    // infra (client `suppressedAlertIDs` + server `is_resolved`)
    // do its job: once the user dismisses, the row stays
    // dismissed across hours.
    func testCpuSpikeIdStableAcrossHours() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 90, memoryUsage: 40)
        // Pin three timestamps spanning multiple hours.
        let t1 = Date(timeIntervalSince1970: 1_770_000_000)            // hour N
        let t2 = Date(timeIntervalSince1970: 1_770_000_000 + 3600)     // hour N+1
        let t3 = Date(timeIntervalSince1970: 1_770_000_000 + 7200)     // hour N+2
        let alertsT1 = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t1)
        let alertsT2 = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t2)
        let alertsT3 = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t3)
        XCTAssertEqual(alertsT1.count, 1)
        XCTAssertEqual(alertsT2.count, 1)
        XCTAssertEqual(alertsT3.count, 1)
        let id1 = alertsT1[0]["id"] as? String
        let id2 = alertsT2[0]["id"] as? String
        let id3 = alertsT3[0]["id"] as? String
        XCTAssertEqual(id1, id2,
                       "cpu-spike id must be stable across hours; suppression keys by id")
        XCTAssertEqual(id2, id3,
                       "cpu-spike id must be stable across hours; suppression keys by id")
        XCTAssertEqual(id1, "cpu-spike-dev-A")
        // suppression_key matches id so client + server suppression
        // infra agree.
        XCTAssertEqual(alertsT1[0]["suppression_key"] as? String, id1)
        XCTAssertEqual(alertsT3[0]["suppression_key"] as? String, id3)
    }

    /// Resolving / snoozing the cpu-spike alert via the existing
    /// suppression infra MUST cause subsequent generation cycles
    /// to NOT re-introduce it as a new unresolved row, even when
    /// the device is still over 85%. The infra works by id; the
    /// stable id makes this work.
    func testCpuSpikeSuppressionBlocksReFireAcrossHours() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 90, memoryUsage: 40)
        let t1 = Date(timeIntervalSince1970: 1_770_000_000)
        let alertsT1 = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t1)
        let id = alertsT1[0]["id"] as? String ?? ""
        XCTAssertFalse(id.isEmpty)

        // Simulate the user resolving / snoozing the alert. The
        // app's `AppState.suppressedAlertIDs` is the client-side
        // half; the prune helper produces a Set<String> of "active
        // suppressions" keyed by the same id we just emitted.
        let suppressedAt = t1
        let entry = AppState.SuppressionEntry(
            until: Date.distantFuture,
            dismissedAt: suppressedAt
        )
        let pruned = AppState.prunedSuppressions(
            [id: entry], now: suppressedAt
        )
        XCTAssertTrue(pruned.active.contains(id))

        // 4 hours later the device is STILL over 85%. The new
        // generation cycle emits the same id — and the existing
        // suppression set still contains it, so the UI filter (the
        // app applies `pruned.active` against incoming alerts and
        // drops matches) keeps it suppressed.
        let t2 = Date(timeIntervalSince1970: 1_770_000_000 + 4 * 3600)
        let alertsT2 = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t2)
        let id2 = alertsT2[0]["id"] as? String ?? ""
        XCTAssertEqual(id2, id,
                       "subsequent CPU spikes on the same device produce the same alert id — suppression survives")
        XCTAssertTrue(pruned.active.contains(id2),
                      "id is still in the suppression set so the UI filters it out")
    }

    func testCpuSpikeIdScopedByDevice() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 90, memoryUsage: 40)
        let t = Date(timeIntervalSince1970: 1_770_000_000)
        let alertsA = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-A", now: t)
        let alertsB = AlertGenerator.generate(device: snap, sessions: [], deviceID: "dev-B", now: t)
        XCTAssertEqual(alertsA[0]["id"] as? String, "cpu-spike-dev-A")
        XCTAssertEqual(alertsB[0]["id"] as? String, "cpu-spike-dev-B")
        XCTAssertNotEqual(alertsA[0]["id"] as? String, alertsB[0]["id"] as? String,
                          "two devices must produce independent cpu-spike ids")
        XCTAssertEqual(alertsA[0]["suppression_key"] as? String, alertsA[0]["id"] as? String)
        XCTAssertEqual(alertsB[0]["grouping_key"] as? String, "Usage Spike:device:dev-B")
    }

    func testCpuAlertNotFiredBelow85() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 84, memoryUsage: 40)
        let alerts = AlertGenerator.generate(device: snap, sessions: [])
        XCTAssertTrue(alerts.isEmpty)
    }

    // MARK: - generate(): session CPU rule

    // v1.10.5: Rule 2 is now "session using ≥40% of total system CPU capacity"
    // (capacity = cores * 100). A raw per-process pcpu of 80 means 80% of one
    // core, which on a 14-core Mac is only 5.7% of system — harmless. Tests
    // scale inputs by processorCount so they pass regardless of hardware.

    func testSessionCpuAlertFires() {
        let cores = ProcessInfo.processInfo.processorCount
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let session = makeSession(id: "s1")
        // 60% of total capacity clearly crosses the 40% threshold.
        let pcpu = Double(cores) * 100.0 * 0.6
        let alerts = AlertGenerator.generate(device: snap, sessions: [session], sessionCPU: ["s1": pcpu])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["type"] as? String, "Usage Spike")
        XCTAssertEqual(alerts[0]["source_kind"] as? String, "session")
    }

    func testSessionCpuAlertNotFiredBelowThreshold() {
        let cores = ProcessInfo.processInfo.processorCount
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let session = makeSession(id: "s1")
        // 30% of total capacity — below the 40% fire threshold.
        let pcpu = Double(cores) * 100.0 * 0.3
        let alerts = AlertGenerator.generate(device: snap, sessions: [session], sessionCPU: ["s1": pcpu])
        XCTAssertTrue(alerts.isEmpty)
    }

    /// The figure is an average over the process's whole life, so a compiler's
    /// first seconds would raise an alert for each new process.
    func testAProcessYoungerThanAMinuteRaisesNoCPUAlert() throws {
        let cores = ProcessInfo.processInfo.processorCount
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let session = makeSession(id: "local-4242")
        let started = try XCTUnwrap(sharedISO8601Parse(session.started_at))
        func alerts(_ session: SessionRecord, age: TimeInterval) -> [String] {
            AlertGenerator.generate(
                device: snap, sessions: [session],
                sessionCPU: [session.id: Double(cores) * 100.0 * 0.6],
                now: started.addingTimeInterval(age)
            ).compactMap { $0["type"] as? String }
        }
        XCTAssertEqual(alerts(session, age: 59), [], "a process that has just started raised an alert")
        XCTAssertEqual(alerts(session, age: 61), ["Usage Spike"], "the same process never raises one")

        let undated = SessionRecord(
            id: session.id, name: session.name, provider: session.provider,
            project: session.project, device_name: session.device_name,
            started_at: "", last_active_at: session.last_active_at,
            status: session.status, total_usage: 100, estimated_cost: 0, cost_status: "normal",
            requests: 0, error_count: 0)
        XCTAssertEqual(alerts(undated, age: 61), [], "a process of unknown age raised an alert")
    }

    // MARK: - generate(): long-run session rule

    /// A session the way `LocalScanner.scan()` writes it, the only kind the
    /// LoginItem helper passes: `local-<pid>-<start>`, a request per 45 s of runtime,
    /// so five hours is 400.
    private func makeLocalScannerSession(
        id: String = "\(LocalScanner.sessionIDPrefix)4242-1776661200", hours: Int = 5
    ) -> SessionRecord {
        let runtime = hours * 3600
        return SessionRecord(
            id: id, name: "Claude", provider: "Claude",
            project: "Claude.app", device_name: "Mac",
            started_at: "2026-04-20T05:00:00Z",
            last_active_at: "2026-04-20T10:00:00Z",
            status: "Running", total_usage: max(500, runtime * 2),
            estimated_cost: 0, cost_status: "normal",
            requests: max(1, runtime / 45), error_count: 0,
            collection_confidence: "high"
        )
    }

    // `s1` is not a process-scan id. No production caller passes such a
    // session (see the rule), so this is the rule's only firing path.
    func testLongRunAlertFires() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let session = makeSession(id: "s1", requests: 400)
        let alerts = AlertGenerator.generate(device: snap, sessions: [session])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["type"] as? String, "Session Too Long")
        XCTAssertEqual(alerts[0]["severity"] as? String, "Info")
    }

    func testLongRunAlertNotFiredBelow400() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let session = makeSession(id: "s1", requests: 399)
        let alerts = AlertGenerator.generate(device: snap, sessions: [session])
        XCTAssertTrue(alerts.isEmpty)
    }

    /// v1.16.1 skipped `proc-` rows only, and LocalScanner's are `local-`, so
    /// on a Mac every process open five hours (Claude.app included) raised
    /// "Session Too Long".
    func testLongRunAlertSkipsALocalScannerSession() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let scanned = makeLocalScannerSession()
        XCTAssertEqual(scanned.id, "local-4242-1776661200", "LocalScanner's ids changed; recheck the rule's skip")
        XCTAssertEqual(scanned.requests, 400, "the session is not at the threshold; this test checks less than it says")

        let alerts = AlertGenerator.generate(device: snap, sessions: [scanned])
        XCTAssertEqual(alerts.compactMap { $0["id"] as? String }, [],
                       "a LocalScanner row raised an alert; its request count is only runtime / 45")

        // Positive control: the same session under a non-scan id does fire, so
        // nothing but the id keeps the scan row out.
        let real = makeLocalScannerSession(id: "s1")
        XCTAssertEqual(AlertGenerator.generate(device: snap, sessions: [real]).compactMap { $0["type"] as? String },
                       ["Session Too Long"])
    }

    func testLongRunAlertSkipsAProcRow() {
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let alerts = AlertGenerator.generate(device: snap, sessions: [makeSession(id: "proc-4242", requests: 400)])
        XCTAssertEqual(alerts.compactMap { $0["id"] as? String }, [])
    }

    /// The skip is the long-running rule's alone: a scan row busy enough still
    /// raises its CPU alert.
    func testALocalScannerSessionStillRaisesItsCPUAlert() {
        let cores = ProcessInfo.processInfo.processorCount
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        let scanned = makeLocalScannerSession()
        let alerts = AlertGenerator.generate(
            device: snap, sessions: [scanned],
            sessionCPU: [scanned.id: Double(cores) * 100.0 * 0.6])
        XCTAssertEqual(alerts.compactMap { $0["type"] as? String }, ["Usage Spike"])
    }

    func testResultsCappedAtSix() {
        let cores = ProcessInfo.processInfo.processorCount
        let snap = DeviceMetrics.Snapshot(cpuUsage: 10, memoryUsage: 40)
        // 4 sessions each triggering both CPU + long-run = 8 alerts, but capped at 6
        let sessions = (1...4).map { makeSession(id: "s\($0)", requests: 400) }
        // Push each session above the 40%-of-system threshold so the CPU rule fires.
        let pcpu = Double(cores) * 100.0 * 0.6
        let cpu = Dictionary(uniqueKeysWithValues: (1...4).map { ("s\($0)", pcpu) })
        let alerts = AlertGenerator.generate(device: snap, sessions: sessions, sessionCPU: cpu)
        XCTAssertEqual(alerts.count, 6)
    }

    // MARK: - evaluateBudgetAlerts()

    func testNoBudgetAlertsWhenThresholdZero() {
        let p = makeProvider(estimated_cost_week: 100)
        let alerts = AlertGenerator.evaluateBudgetAlerts(providers: [p], budgetThreshold: 0)
        XCTAssertTrue(alerts.isEmpty)
    }

    func testBudgetAlertFiresWhenOverThreshold() {
        let p = makeProvider(estimated_cost_week: 20)
        let alerts = AlertGenerator.evaluateBudgetAlerts(providers: [p], budgetThreshold: 10)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["type"] as? String, "Project Budget Exceeded")
    }

    func testNoBudgetAlertWhenUnderThreshold() {
        let p = makeProvider(estimated_cost_week: 9)
        let alerts = AlertGenerator.evaluateBudgetAlerts(providers: [p], budgetThreshold: 10)
        let budgetAlerts = alerts.filter { $0["type"] as? String == "Project Budget Exceeded" }
        XCTAssertTrue(budgetAlerts.isEmpty)
    }

    func testCostSpikeAlertFires() {
        // today_usage * 0.001 = 11.0 > yesterday(5.0) * 2
        let p = makeProvider(today_usage: 11_000)
        let alerts = AlertGenerator.evaluateBudgetAlerts(providers: [p], budgetThreshold: 1000, yesterdayCost: 5.0)
        let spikeAlerts = alerts.filter { $0["type"] as? String == "Cost Spike" }
        XCTAssertEqual(spikeAlerts.count, 1)
        XCTAssertEqual(spikeAlerts[0]["severity"] as? String, "Warning")
    }

    func testNoSpikeAlertWhenYesterdayBelowMinimum() {
        let p = makeProvider(today_usage: 11_000)
        let alerts = AlertGenerator.evaluateBudgetAlerts(providers: [p], budgetThreshold: 1000, yesterdayCost: 0.5)
        let spikeAlerts = alerts.filter { $0["type"] as? String == "Cost Spike" }
        XCTAssertTrue(spikeAlerts.isEmpty)
    }

    // MARK: - evaluateQuotaAlerts()

    func testEmptyThresholdsReturnsEmpty() {
        let p = makeProvider(quota: 100, remaining: 10)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testQuotaAlertFiresAt80Percent() {
        // 80 used out of 100 = 80%
        let p = makeProvider(quota: 100, remaining: 20)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [80, 95])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["severity"] as? String, "Warning")
        XCTAssertEqual(alerts[0]["type"] as? String, "Quota Warning")
    }

    func testQuotaAlertCriticalAt95Percent() {
        // 95 used out of 100 = 95%
        let p = makeProvider(quota: 100, remaining: 5)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [80, 95])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["severity"] as? String, "Critical")
    }

    func testNoAlertBelowLowestThreshold() {
        // 79 used out of 100 = 79%
        let p = makeProvider(quota: 100, remaining: 21)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [80, 95])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testQuotaAlertUsesHighestCrossedThreshold() {
        // 96 used = 96%; should cross 95, not 80 (highest-first sort)
        let p = makeProvider(quota: 100, remaining: 4)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [80, 95])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts[0]["severity"] as? String, "Critical")
    }

    // P1-1: severity should be positional against the provided thresholds,
    // not against hard-coded 95%/80% cutoffs. When a user configures
    // [60, 85], a tier at 87% has crossed the "critical" (85) threshold
    // and must render as Critical — even though 87 < 95.
    func testQuotaAlertSeverityPositionalForCustomThresholds() {
        let pHit85 = makeProvider(quota: 100, remaining: 13)  // 87% used
        let critical = AlertGenerator.evaluateQuotaAlerts(
            providers: [pHit85], thresholds: [60, 85]
        )
        XCTAssertEqual(critical.count, 1)
        XCTAssertEqual(critical[0]["severity"] as? String, "Critical")

        let pHit60 = makeProvider(quota: 100, remaining: 35)  // 65% used
        let warning = AlertGenerator.evaluateQuotaAlerts(
            providers: [pHit60], thresholds: [60, 85]
        )
        XCTAssertEqual(warning.count, 1)
        XCTAssertEqual(warning[0]["severity"] as? String, "Warning")
    }

    func testQuotaAlertFromTiers() {
        let tier = TierDTO(name: "5h Window", quota: 100, remaining: 10)
        let p = makeProvider(tiers: [tier])
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [80])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertTrue((alerts[0]["id"] as? String)?.contains("5h Window") == true)
    }

    // M-2 (2026-06-07 review): the "remaining" parenthetical printed the
    // raw absolute count with a `%` suffix — quota 200000 / remaining
    // 60000 rendered as "80% used (60000% remaining)". Must show the
    // remaining *percentage* (100 - usedPct), not the token count.
    func testQuotaAlertMessageShowsRemainingPercentNotRawCount() {
        // 140000 of 200000 used = 70% used, 30% remaining.
        let p = makeProvider(quota: 200_000, remaining: 60_000)
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [50])
        XCTAssertEqual(alerts.count, 1)
        let message = alerts[0]["message"] as? String ?? ""
        XCTAssertTrue(message.contains("70% used"), "got: \(message)")
        XCTAssertTrue(message.contains("30% remaining"), "got: \(message)")
        // The raw count must never appear as a bogus percentage.
        XCTAssertFalse(message.contains("60000%"), "raw count leaked as %: \(message)")
    }

    // 3-way review nit (2026-06-07): over-quota (negative `remaining` →
    // usedPct > 100) must not render a negative remaining percentage like
    // "(-20% remaining)". Clamp at 0.
    func testQuotaAlertMessageClampsRemainingAtZeroWhenOverQuota() {
        let p = makeProvider(quota: 100, remaining: -20)  // 120% used
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [p], thresholds: [50])
        XCTAssertEqual(alerts.count, 1)
        let message = alerts[0]["message"] as? String ?? ""
        XCTAssertTrue(message.contains("120% used"), "got: \(message)")
        XCTAssertTrue(message.contains("0% remaining"), "got: \(message)")
        XCTAssertFalse(message.contains("-"), "remaining % must not be negative: \(message)")
    }

    // P3 — Designs and Daily Routines on Claude must NOT generate quota
    // alerts even when 99% used. The brief explicitly excludes them this
    // round. Weekly at 99% in the same provider still alerts (Critical),
    // proving the suppression is tier-name scoped, not a global mute.
    func testClaudeDesignsAndDailyRoutinesDoNotGenerateQuotaAlerts() {
        let designs = TierDTO(name: "Designs", quota: 100, remaining: 1)            // 99% used
        let routines = TierDTO(name: "Daily Routines", quota: 100, remaining: 1)    // 99% used
        let weekly = TierDTO(name: "Weekly", quota: 100, remaining: 1)              // 99% used
        let claude = makeProvider(provider: "Claude", tiers: [weekly, designs, routines])
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [claude], thresholds: [80, 95])

        let alertedNames = alerts.compactMap { $0["title"] as? String }
        XCTAssertFalse(alertedNames.contains { $0.contains("Designs") },
                       "Designs must not surface a quota alert on Claude")
        XCTAssertFalse(alertedNames.contains { $0.contains("Daily Routines") },
                       "Daily Routines must not surface a quota alert on Claude")
        XCTAssertEqual(alerts.count, 1, "Only the Weekly tier should alert")
        XCTAssertEqual(alerts[0]["severity"] as? String, "Critical")
        XCTAssertTrue((alerts[0]["title"] as? String)?.contains("Weekly") == true)
    }

    // P3 — Suppression is provider-scoped: a non-Claude provider that
    // happens to ship a tier literally named "Designs" must still alert.
    func testNonClaudeDesignsTierStillAlerts() {
        let designs = TierDTO(name: "Designs", quota: 100, remaining: 1) // 99% used
        let other = makeProvider(provider: "Cursor", tiers: [designs])
        let alerts = AlertGenerator.evaluateQuotaAlerts(providers: [other], thresholds: [80, 95])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertTrue((alerts[0]["title"] as? String)?.contains("Designs") == true)
        XCTAssertEqual(alerts[0]["severity"] as? String, "Critical")
    }

    /// 1.67: the windows the alerts look at are also those a limit's notice
    /// is planned for (`AlertGenerator.quotaWindows`). Recorded before the two
    /// shared them.
    func testTheAlertsWindowsDidNotChange() {
        func row(_ provider: String, quota: Int? = nil, remaining: Int? = nil, reset: String? = nil,
                 _ tiers: [TierDTO] = []) -> ProviderUsage {
            ProviderUsage(
                provider: provider, today_usage: 0, week_usage: 0,
                estimated_cost_today: 0, estimated_cost_week: 0,
                cost_status_today: "normal", cost_status_week: "normal",
                quota: quota, remaining: remaining, reset_time: reset, tiers: tiers,
                status_text: "ok", trend: [], recent_sessions: [], recent_errors: [])
        }
        let alerts = AlertGenerator.evaluateQuotaAlerts(
            providers: [
                row("Claude", quota: 100, remaining: 1, [
                    TierDTO(name: "5h Window", quota: 100, remaining: 4, reset_time: "2026-04-20T15:00:00Z"),
                    TierDTO(name: "Weekly", quota: 100, remaining: 15),
                    TierDTO(name: "Designs", quota: 100, remaining: 0),
                    TierDTO(name: "Daily Routines", quota: 100, remaining: 0),
                    TierDTO(name: "Opus only", quota: 100, remaining: 60),
                    TierDTO(name: "Empty", quota: 0, remaining: 0),
                ]),
                row("Cursor", [TierDTO(name: "Designs", quota: 200, remaining: -20)]),
                row("Warp", quota: 100, remaining: 0, [TierDTO(name: "Credits", quota: 0, remaining: 0)]),
                row("Kilo", quota: 300, remaining: 30, reset: "in 5 days"),
                row("Ollama", quota: 100),
                row("OpenRouter", quota: 0, remaining: 0),
            ],
            thresholds: [80, 95],
            now: Date(timeIntervalSince1970: 1_776_679_200))

        XCTAssertEqual(alerts.map { "\($0["id"] ?? "")|\($0["severity"] ?? "")|\($0["title"] ?? "")|\($0["message"] ?? "")" }, [
            "quota-Claude-5h Window-95|Critical|Claude 5h Window at 96%|"
                + "Quota window '5h Window' is 96% used (4% remaining) (resets 2026-04-20T15:00:00Z).",
            "quota-Claude-Weekly-80|Warning|Claude Weekly at 85%|"
                + "Quota window 'Weekly' is 85% used (15% remaining).",
            "quota-Cursor-Designs-95|Critical|Cursor Designs at 110%|"
                + "Quota window 'Designs' is 110% used (0% remaining).",
            "quota-Kilo-Overall-80|Warning|Kilo Overall at 90%|"
                + "Quota window 'Overall' is 90% used (10% remaining) (resets in 5 days).",
        ])
        XCTAssertEqual(alerts.map { "\($0["related_provider"] ?? "") \($0["created_at"] ?? "")" }, [
            "Claude 2026-04-20T10:00:00Z", "Claude 2026-04-20T10:00:00Z",
            "Cursor 2026-04-20T10:00:00Z", "Kilo 2026-04-20T10:00:00Z",
        ])
    }

    // MARK: - makeAlertRecord()

    func testMakeAlertRecordFromValidDict() {
        let dict: [String: Any] = [
            "id": "test-id",
            "type": "Usage Spike",
            "severity": "Warning",
            "title": "High CPU",
            "message": "CPU is at 90%",
            "created_at": "2026-04-20T10:00:00Z",
            "source_kind": "device",
        ]
        let record = AlertGenerator.makeAlertRecord(from: dict)
        XCTAssertNotNil(record)
        XCTAssertEqual(record?.id, "test-id")
        XCTAssertEqual(record?.type, "Usage Spike")
        XCTAssertEqual(record?.severity, "Warning")
        XCTAssertEqual(record?.source_kind, "device")
    }

    func testMakeAlertRecordReturnsNilWhenMissingId() {
        let dict: [String: Any] = [
            "type": "Usage Spike",
            "severity": "Warning",
            "title": "High CPU",
            "message": "CPU is at 90%",
            "created_at": "2026-04-20T10:00:00Z",
        ]
        XCTAssertNil(AlertGenerator.makeAlertRecord(from: dict))
    }
}

#endif
