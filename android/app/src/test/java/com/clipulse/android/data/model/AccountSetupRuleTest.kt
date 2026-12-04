package com.clipulse.android.data.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * When an account counts as empty, and what it is told to do next. The Apple apps' rule
 * (OverviewSyncSetupTests) with what this app fetches.
 */
class AccountSetupRuleTest {

    private fun providerRow(
        today: Int = 0,
        week: Int = 0,
        costToday: Double = 0.0,
        costWeek: Double = 0.0,
        cost30: Double = 0.0,
        quota: Int? = 100,
        remaining: Int? = 100,
        plan: String? = null,
        reset: String? = null,
        tiers: List<TierDTO> = emptyList(),
    ) = ProviderUsage(
        provider = "Cursor",
        todayUsage = today,
        weekUsage = week,
        estimatedCostToday = costToday,
        estimatedCostWeek = costWeek,
        estimatedCost30Day = cost30,
        quota = quota,
        remaining = remaining,
        planType = plan,
        resetTime = reset,
        tiers = tiers,
    )

    private val session = SessionRecord(
        id = "s", name = "claude", provider = "Claude", project = "p", deviceName = "Mac",
        startedAt = "2026-12-05T09:00:00+00:00", lastActiveAt = "2026-12-05T10:00:00+00:00",
        status = "Ended", totalUsage = 0, estimatedCost = 0.0, costStatus = "Estimated",
        requests = 0, errorCount = 0,
    )

    private val day = DailyUsage(date = "2026-12-05", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 1)

    private fun breakdown(usage: Int, cost: Double) =
        DashboardSummary(providerBreakdown = listOf(ProviderBreakdown("Cursor", usage, cost, "Estimated", 100)))

    private fun device(
        id: String,
        type: String = "macOS",
        name: String = "Studio",
        system: String = "macOS 27",
        seen: String? = null,
    ) = DeviceRecord(
        id = id, name = name, type = type, system = system, status = "Offline",
        lastSyncAt = seen, helperVersion = "", currentSessionCount = 0,
    )

    // ── a quota nobody measured ─────────────────────────────

    /** The same table as `testOnlyTheMadeUpRowIsAPlaceholder` in the Apple apps. */
    @Test
    fun `only the made-up row is a placeholder`() {
        val tier = TierDTO(name = "Weekly", quota = 100, remaining = 100)
        val cases = listOf(
            Triple("100 of 100 and nothing else", providerRow(), true),
            Triple("the same with a plan name", providerRow(plan = "Pro"), true),
            Triple("part of the quota used", providerRow(remaining = 99), false),
            Triple("another quota, unused", providerRow(quota = 500, remaining = 500), false),
            Triple("no quota", providerRow(quota = null, remaining = null), false),
            Triple("a window", providerRow(tiers = listOf(tier)), false),
            Triple("a reset time", providerRow(reset = "2026-12-06T00:00:00Z"), false),
            Triple("a token today", providerRow(today = 1), false),
            Triple("a token this week", providerRow(week = 1), false),
            Triple("a cost today", providerRow(costToday = 0.01), false),
            Triple("a cost this week", providerRow(costWeek = 0.01), false),
            Triple("a cost in 30 days", providerRow(cost30 = 0.01), false),
        )
        for ((what, row, isPlaceholder) in cases) {
            assertEquals(what, isPlaceholder, row.isPlaceholderQuota)
        }
    }

    // ── nothing synced ──────────────────────────────────────

    @Test
    fun `zeros, online devices, alerts and made-up quotas are not synced data`() {
        assertTrue(AccountSetupRule.nothingSynced())
        assertTrue(AccountSetupRule.nothingSynced(dashboard = DashboardSummary()))
        assertTrue(
            AccountSetupRule.nothingSynced(
                dashboard = DashboardSummary(onlineDevices = 3, unresolvedAlerts = 2, alertSummary = AlertSummaryDTO(info = 2)),
            ),
        )
        assertTrue(AccountSetupRule.nothingSynced(providers = listOf(providerRow())))
        assertTrue("a provider's name alone", AccountSetupRule.nothingSynced(dashboard = breakdown(usage = 0, cost = 0.0)))
    }

    @Test
    fun `anything synced counts, each on its own`() {
        val cases = listOf(
            "usage today" to AccountSetupRule.nothingSynced(dashboard = DashboardSummary(totalUsageToday = 1)),
            "usage past Int.MAX_VALUE" to AccountSetupRule.nothingSynced(dashboard = DashboardSummary(totalUsageToday = -5)),
            "cost today" to AccountSetupRule.nothingSynced(dashboard = DashboardSummary(totalEstimatedCostToday = 0.01)),
            "requests today" to AccountSetupRule.nothingSynced(dashboard = DashboardSummary(totalRequestsToday = 1)),
            "an active session" to AccountSetupRule.nothingSynced(dashboard = DashboardSummary(activeSessions = 1)),
            "a provider's usage on the dashboard" to AccountSetupRule.nothingSynced(dashboard = breakdown(usage = 1, cost = 0.0)),
            "a provider's cost on the dashboard" to AccountSetupRule.nothingSynced(dashboard = breakdown(usage = 0, cost = 0.01)),
            "a provider row" to AccountSetupRule.nothingSynced(providers = listOf(providerRow(remaining = 40))),
            "a real quota beside a made-up one" to
                AccountSetupRule.nothingSynced(providers = listOf(providerRow(), providerRow(remaining = 40))),
            "a day" to AccountSetupRule.nothingSynced(dailyUsage = listOf(day)),
            "a session" to AccountSetupRule.nothingSynced(sessions = listOf(session)),
        )
        for ((what, nothing) in cases) {
            assertFalse("an account with $what is called empty", nothing)
        }
    }

    // ── the next step ───────────────────────────────────────

    @Test
    fun `a phone is not a computer, every other device is`() {
        assertEquals(AccountSetup.NoComputer(null), AccountSetupRule.setupFor(emptyList(), null))
        for (type in listOf("Android", "android")) {
            assertEquals(type, AccountSetup.NoComputer(null), AccountSetupRule.setupFor(listOf(device("a", type)), null))
        }
        for (type in listOf("macOS", "Mac", "Windows", "Linux", "something new")) {
            assertEquals(
                type,
                AccountSetup.NothingSent("Studio", null),
                AccountSetupRule.setupFor(listOf(device("a", "Android", name = "Phone", seen = "2026-12-05T10:00:00+00:00"), device("b", type)), null),
            )
        }
    }

    @Test
    fun `the computer seen last is named`() {
        val older = device("a", name = "Older", seen = "2026-12-01T10:00:00+00:00")
        // How the server writes a time with a fraction.
        val newer = device("c", name = "Newer", seen = "2026-12-03T10:00:00.123456+00:00")
        val never = device("b", name = "Never")
        // The server's own order puts a row without a time first.
        for (order in listOf(listOf(never, newer, older), listOf(older, never, newer), listOf(newer, older, never))) {
            assertEquals(
                AccountSetup.NothingSent("Newer", "2026-12-03T10:00:00.123456+00:00"),
                AccountSetupRule.setupFor(order, null),
            )
        }
    }

    @Test
    fun `two rows with the same time always name the same computer`() {
        val twins = listOf(
            device("e", name = "E", seen = "2026-12-03T10:00:00+00:00"),
            device("d", name = "D", seen = "2026-12-03T10:00:00+00:00"),
        )
        for (order in listOf(twins, twins.reversed())) {
            assertEquals("D", (AccountSetupRule.setupFor(order, null) as AccountSetup.NothingSent).computerName)
        }
    }

    @Test
    fun `a computer without a name goes by its system, then its type`() {
        fun named(d: DeviceRecord) = (AccountSetupRule.setupFor(listOf(d), null) as AccountSetup.NothingSent).computerName
        assertEquals("macOS 27", named(device("a", name = " ")))
        assertEquals("macOS", named(device("a", name = "", system = "")))
    }

    @Test
    fun `the card gives an address only if someone would type it`() {
        fun address(email: String?) = (AccountSetupRule.setupFor(emptyList(), email) as AccountSetup.NoComputer).signInEmail
        assertEquals("a@example.test", address(" a@example.test "))
        assertEquals(null, address(null))
        assertEquals(null, address("  "))
        assertEquals(null, address("x1y2@privaterelay.appleid.com"))
        assertEquals(null, address("x1y2@PrivateRelay.AppleID.com"))
    }
}
