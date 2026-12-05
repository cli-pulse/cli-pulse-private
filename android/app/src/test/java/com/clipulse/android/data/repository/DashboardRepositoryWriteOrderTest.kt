package com.clipulse.android.data.repository

import com.clipulse.android.data.DemoDataProvider
import com.clipulse.android.data.local.CachedDashboard
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.model.AlertRecord
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.model.DashboardSummary
import com.clipulse.android.data.model.DeviceRecord
import com.clipulse.android.data.model.ProviderUsage
import com.clipulse.android.data.model.SessionRecord
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import io.mockk.coEvery
import io.mockk.mockk
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * Answers come back in any order; each flow keeps the answer of the request that started last.
 * The shared repository used to write them as they arrived, so an older, empty dashboard that
 * came back after "Check again" covered Check again's figures, in memory and in Room, and
 * Check again then showed the zeros as its own.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class DashboardRepositoryWriteOrderTest {

    private val supabase = mockk<SupabaseClient>()
    private val store = TokenStore(InMemorySharedPreferences())
    private val cache = FakeCacheDao()
    private val lifecycle = SessionLifecycle(
        store,
        cache,
        CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
        Dispatchers.Unconfined,
    )
    private val repository = DashboardRepository(supabase, cache, store, lifecycle, Dispatchers.Unconfined)

    private val figures = DashboardSummary(totalUsageToday = 1_200, totalRequestsToday = 30, activeSessions = 1)
    private val days = listOf(
        DailyUsage(date = "2026-12-04", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 900),
        DailyUsage(date = "2026-12-05", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 300),
    )

    private suspend fun signIn(user: String): String =
        lifecycle.install("access-$user", "refresh-$user", user, userEmail = "$user@example.test")!!

    @Test
    fun `an older dashboard that comes back last does not cover the newer one, in memory or in Room`() = runTest {
        signIn("a")
        val older = CompletableDeferred<DashboardSummary>()
        coEvery { supabase.dashboard(any()) } coAnswers { older.await() }
        val first = async { repository.refreshDashboard() }
        runCurrent() // the older fetch is out

        coEvery { supabase.dashboard(any()) } returns figures
        repository.refreshDashboard()
        assertEquals("control: the newer one is written", figures, repository.dashboard.value)

        older.complete(DashboardSummary())
        first.await()

        assertEquals(figures, repository.dashboard.value)
        assertEquals("the older one wrote Room", 1, cache.calls.count { it == "saveDashboard" })
        assertEquals(1_200, JSONObject(cache.getDashboard()!!.json).getInt("totalUsageToday"))
    }

    @Test
    fun `an older day list that comes back last does not cover the newer one, in memory or in Room`() = runTest {
        signIn("a")
        val older = CompletableDeferred<List<DailyUsage>>()
        coEvery { supabase.dailyUsage(any(), any()) } coAnswers { older.await() }
        val first = async { repository.refreshDailyUsage(30) }
        runCurrent()

        coEvery { supabase.dailyUsage(any(), any()) } returns days
        repository.refreshDailyUsage(30)
        assertEquals("control: the newer one is written", days, repository.dailyUsage.value)

        older.complete(emptyList())
        first.await()

        assertEquals(days, repository.dailyUsage.value)
        assertEquals("the older one wrote Room", 1, cache.calls.count { it == "replaceDailyUsage" })
        assertEquals(days.size, cache.getDailyUsage().size)
    }

    @Test
    fun `each range of days is ordered on its own, so a caller reads its own range`() = runTest {
        signIn("a")
        // The Cost analysis tab's 7 days are out when Overview asks for its 30.
        val week = days.takeLast(1)
        val held = CompletableDeferred<List<DailyUsage>>()
        coEvery { supabase.dailyUsage(7, any()) } coAnswers { held.await() }
        val sevenDays = async { repository.refreshDailyUsage(7) }
        runCurrent()

        coEvery { supabase.dailyUsage(30, any()) } returns days
        repository.refreshDailyUsage(30)
        assertEquals("control: Overview's 30 days are written", days, repository.dailyUsage.value)

        held.complete(week)
        assertEquals("the 7-day caller read 30 days as its own", week, sevenDays.await())
        assertEquals(2, cache.calls.count { it == "replaceDailyUsage" })
    }

    @Test
    fun `an answer dropped for a newer one of its range returns that range, not the flow's`() = runTest {
        signIn("a")
        val week = days.takeLast(1)
        val older = CompletableDeferred<List<DailyUsage>>()
        coEvery { supabase.dailyUsage(7, any()) } coAnswers { older.await() }
        val first = async { repository.refreshDailyUsage(7) }
        runCurrent()
        // A newer 7 days is written, then another screen's 30 days.
        coEvery { supabase.dailyUsage(7, any()) } returns week
        assertEquals(week, repository.refreshDailyUsage(7))
        coEvery { supabase.dailyUsage(30, any()) } returns days
        assertEquals(days, repository.refreshDailyUsage(30))

        older.complete(emptyList())
        assertEquals("the dropped 7-day answer read the 30 days in the flow", week, first.await())
        assertEquals("control: the flow keeps the last range written", days, repository.dailyUsage.value)
    }

    @Test
    fun `an older answer that comes back first is shown until the newer one comes`() = runTest {
        signIn("a")
        val older = CompletableDeferred<DashboardSummary>()
        val newer = CompletableDeferred<DashboardSummary>()
        coEvery { supabase.dashboard(any()) } coAnswers { older.await() }
        val first = async { repository.refreshDashboard() }
        runCurrent()
        coEvery { supabase.dashboard(any()) } coAnswers { newer.await() }
        val second = async { repository.refreshDashboard() }
        runCurrent()

        older.complete(DashboardSummary())
        first.await()
        assertEquals("nothing newer has come back yet", DashboardSummary(), repository.dashboard.value)

        newer.complete(figures)
        second.await()
        assertEquals(figures, repository.dashboard.value)
        assertEquals(2, cache.calls.count { it == "saveDashboard" })
    }

    @Test
    fun `every flow keeps its newest request's answer`() = runTest {
        signIn("a")
        keepsNewest(
            "dashboard", "saveDashboard", DashboardSummary(), DemoDataProvider.dashboard(),
            { reply -> coEvery { supabase.dashboard(any()) } coAnswers { reply() } },
            { repository.refreshDashboard() }, { repository.dashboard.value },
        )
        keepsNewest(
            "providers", "replaceProviders", emptyList<ProviderUsage>(), DemoDataProvider.providers(),
            { reply -> coEvery { supabase.providers(any()) } coAnswers { reply() } },
            { repository.refreshProviders() }, { repository.providers.value },
        )
        keepsNewest(
            "sessions", "replaceSessions", emptyList<SessionRecord>(), DemoDataProvider.sessions(),
            { reply -> coEvery { supabase.sessions(any()) } coAnswers { reply() } },
            { repository.refreshSessions() }, { repository.sessions.value },
        )
        keepsNewest(
            "devices", "replaceDevices", emptyList<DeviceRecord>(), DemoDataProvider.devices(),
            { reply -> coEvery { supabase.devices(any()) } coAnswers { reply() } },
            { repository.refreshDevices() }, { repository.devices.value },
        )
        keepsNewest(
            "alerts", "replaceAlerts", emptyList<AlertRecord>(), DemoDataProvider.alerts(),
            { reply -> coEvery { supabase.alerts(any()) } coAnswers { reply() } },
            { repository.refreshAlerts() }, { repository.alerts.value },
        )
        keepsNewest(
            "daily usage", "replaceDailyUsage", emptyList<DailyUsage>(), DemoDataProvider.dailyUsage(30),
            { reply -> coEvery { supabase.dailyUsage(any(), any()) } coAnswers { reply() } },
            { repository.refreshDailyUsage(30) }, { repository.dailyUsage.value },
        )
    }

    /**
     * One flow: a fetch answering [older] is held while a newer one answers [newer] and is
     * written; then the older one comes back. [serve] stubs the flow's fetch.
     */
    private suspend fun <T> TestScope.keepsNewest(
        name: String,
        daoCall: String,
        older: T,
        newer: T,
        serve: (suspend () -> T) -> Unit,
        refresh: suspend () -> Unit,
        shown: () -> Any?,
    ) {
        val held = CompletableDeferred<T>()
        serve { held.await() }
        val first = async { refresh() }
        runCurrent()
        serve { newer }
        refresh()

        held.complete(older)
        first.await()

        assertEquals("$name: shown", newer, shown())
        assertEquals("$name: written to Room", 1, cache.calls.count { it == daoCall })
    }

    @Test
    fun `the next account's answers are written whatever the last one's numbers`() = runTest {
        val a = signIn("a")
        val older = CompletableDeferred<DashboardSummary>()
        coEvery { supabase.dashboard(any()) } coAnswers { older.await() }
        val first = async { runCatching { repository.refreshDashboard() } }
        runCurrent()
        coEvery { supabase.dashboard(any()) } returns figures
        repository.refreshDashboard()
        lifecycle.endIfCurrent(a, EndReason.UserSignedOut)
        assertNull("control: the end emptied the flow", repository.dashboard.value)

        signIn("b")
        val next = DashboardSummary(totalUsageToday = 40)
        coEvery { supabase.dashboard(any()) } returns next
        repository.refreshDashboard()
        assertEquals(next, repository.dashboard.value)

        older.complete(DashboardSummary())
        assertEquals(ApiError.SessionSuperseded, first.await().exceptionOrNull())
        assertEquals(next, repository.dashboard.value)
    }

    @Test
    fun `a cache load does not stop a fetch that started before it`() = runTest {
        signIn("a")
        // What an earlier run of this session left in Room.
        cache.saveDashboard(CachedDashboard(json = """{"totalUsageToday":5}"""))
        val fresh = CompletableDeferred<DashboardSummary>()
        coEvery { supabase.dashboard(any()) } coAnswers { fresh.await() }
        val fetch = async { repository.refreshDashboard() }
        runCurrent()

        repository.loadFromCache()
        assertEquals("control: the cached rows are shown meanwhile", DashboardSummary(totalUsageToday = 5), repository.dashboard.value)

        fresh.complete(figures)
        fetch.await()
        assertEquals(figures, repository.dashboard.value)
    }
}
