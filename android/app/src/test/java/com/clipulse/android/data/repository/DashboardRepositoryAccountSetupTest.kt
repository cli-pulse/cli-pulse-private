package com.clipulse.android.data.repository

import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.model.DeviceRecord
import com.clipulse.android.data.model.ProviderUsage
import com.clipulse.android.data.model.SessionRecord
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import io.mockk.Called
import io.mockk.coEvery
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/**
 * The check behind the setup card: which requests it takes to call an account empty, that "it has
 * data" is remembered for its session only, and that one account's answer never reaches the next.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class DashboardRepositoryAccountSetupTest {

    private val supabase = mockk<SupabaseClient>()
    private val store = TokenStore(InMemorySharedPreferences())
    private val lifecycle = SessionLifecycle(
        store,
        FakeCacheDao(),
        CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
        Dispatchers.Unconfined,
    )
    private val repository = DashboardRepository(supabase, FakeCacheDao(), store, lifecycle, Dispatchers.Unconfined)

    private val requests = mutableListOf<String>()

    private val claude = ProviderUsage(provider = "Claude", quota = 100, remaining = 40)
    private val madeUp = ProviderUsage(provider = "Cursor", quota = 100, remaining = 100)
    private val day = DailyUsage(date = "2026-05-20", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 100)
    private val session = SessionRecord(
        id = "s", name = "claude", provider = "Claude", project = "p", deviceName = "Mac",
        startedAt = "2026-05-20T09:00:00+00:00", lastActiveAt = "2026-05-20T10:00:00+00:00",
        status = "Ended", totalUsage = 0, estimatedCost = 0.0, costStatus = "Estimated",
        requests = 0, errorCount = 0,
    )
    private val mac = DeviceRecord(
        id = "d", name = "Studio", type = "macOS", system = "macOS 27", status = "Online",
        lastSyncAt = "2026-12-05T10:00:00+00:00", helperVersion = "", currentSessionCount = 0,
    )

    /** What the server has. [year] is only in an answer that covers more than the last 30 days. */
    private fun server(
        providers: List<ProviderUsage> = emptyList(),
        sessions: List<SessionRecord> = emptyList(),
        year: List<DailyUsage> = emptyList(),
        devices: List<DeviceRecord> = emptyList(),
    ) {
        coEvery { supabase.providers(any()) } coAnswers { requests += "providers"; providers }
        coEvery { supabase.sessions(any()) } coAnswers { requests += "sessions"; sessions }
        coEvery { supabase.dailyUsage(any(), any()) } coAnswers {
            requests += "days"
            if (firstArg<Int>() > 30) year else emptyList()
        }
        coEvery { supabase.devices(any()) } coAnswers { requests += "devices"; devices }
    }

    private suspend fun signIn(user: String): String =
        lifecycle.install("access-$user", "refresh-$user", user, userEmail = "$user@example.test")!!

    @Test
    fun `an account with a provider row needs nothing, and is asked about once`() = runTest {
        signIn("a")
        server(providers = listOf(claude))

        assertNull(repository.accountSetup())
        assertNull(repository.accountSetup())

        assertEquals(listOf("providers"), requests)
    }

    @Test
    fun `figures already on the phone answer without a request`() = runTest {
        signIn("a")
        server()
        coEvery { supabase.dailyUsage(30, any()) } returns listOf(day)
        repository.refreshDailyUsage(30)
        requests.clear()

        assertNull(repository.accountSetup())

        assertEquals(emptyList<String>(), requests)
    }

    @Test
    fun `an empty account is told which address to sign in with`() = runTest {
        signIn("a")
        server()

        assertEquals(AccountSetup.NoComputer("a@example.test"), repository.accountSetup())
        assertEquals(setOf("providers", "days", "devices"), requests.toSet())
        assertEquals(3, requests.size)

        // Empty is not remembered: usage can arrive at any time.
        server(providers = listOf(claude))
        assertNull(repository.accountSetup())
    }

    @Test
    fun `a made-up quota is not usage, a paired computer is named`() = runTest {
        signIn("a")
        server(providers = listOf(madeUp), devices = listOf(mac))

        assertEquals(AccountSetup.NothingSent("Studio", "2026-12-05T10:00:00+00:00"), repository.accountSetup())
    }

    @Test
    fun `a day of last spring is usage`() = runTest {
        signIn("a")
        server(year = listOf(day))

        assertNull(repository.accountSetup())
    }

    @Test
    fun `a session alone is not usage`() = runTest {
        signIn("a")
        server(sessions = listOf(session), devices = listOf(mac))

        assertEquals(AccountSetup.NothingSent("Studio", "2026-12-05T10:00:00+00:00"), repository.accountSetup())
    }

    @Test
    fun `demo mode is not an account`() = runTest {
        lifecycle.enterDemoMode()

        assertNull(repository.accountSetup())

        verify { supabase wasNot Called }
    }

    @Test
    fun `a check that failed says nothing, and the next one asks again`() = runTest {
        signIn("a")
        server()
        coEvery { supabase.dailyUsage(any(), any()) } throws IOException("offline")

        assertTrue(runCatching { repository.accountSetup() }.exceptionOrNull() is IOException)

        server()
        assertEquals(AccountSetup.NoComputer("a@example.test"), repository.accountSetup())
    }

    @Test
    fun `a check that waits for the devices while a newer one sees usage has no card`() = runTest {
        signIn("a")
        server()
        val devices = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices(any()) } coAnswers { devices.await() }
        val older = async { repository.accountSetup() }
        runCurrent()

        server(providers = listOf(claude))
        assertNull(repository.accountSetup())
        devices.complete(listOf(mac))

        assertNull("the card over the figures", older.await())
    }

    @Test
    fun `nor when a newer refresh has put the figures in memory, which is remembered`() = runTest {
        signIn("a")
        server()
        val devices = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices(any()) } coAnswers { devices.await() }
        val older = async { repository.accountSetup() }
        runCurrent()

        coEvery { supabase.dailyUsage(30, any()) } returns listOf(day)
        repository.refreshDailyUsage(30)
        devices.complete(emptyList())
        assertNull("the card over the figures", older.await())

        // A month later the days in memory are none. The account still has data.
        coEvery { supabase.dailyUsage(30, any()) } returns emptyList()
        repository.refreshDailyUsage(30)
        requests.clear()
        assertNull(repository.accountSetup())
        assertEquals(emptyList<String>(), requests)
    }

    @Test
    fun `the next account is asked about afresh`() = runTest {
        val a = signIn("a")
        server(providers = listOf(claude))
        assertNull(repository.accountSetup())
        lifecycle.endIfCurrent(a, EndReason.UserSignedOut)

        signIn("b")
        server()

        assertEquals(AccountSetup.NoComputer("b@example.test"), repository.accountSetup())
    }

    @Test
    fun `an answer for one account is not the next account's`() = runTest {
        // "It has data" comes back after the next account signed in ...
        signIn("a")
        server()
        val rows = CompletableDeferred<List<ProviderUsage>>()
        coEvery { supabase.providers(any()) } coAnswers { rows.await() }
        val check = async { runCatching { repository.accountSetup() } }
        runCurrent()
        signIn("b")
        rows.complete(listOf(claude))
        assertEquals(ApiError.SessionSuperseded, check.await().exceptionOrNull())

        // ... and so does "no computer".
        server()
        val devices = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices(any()) } coAnswers { devices.await() }
        val second = async { runCatching { repository.accountSetup() } }
        runCurrent()
        signIn("c")
        devices.complete(emptyList())
        assertEquals(ApiError.SessionSuperseded, second.await().exceptionOrNull())

        server()
        assertEquals(AccountSetup.NoComputer("c@example.test"), repository.accountSetup())
    }
}
