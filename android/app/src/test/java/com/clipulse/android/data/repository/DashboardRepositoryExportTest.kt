package com.clipulse.android.data.repository

import com.clipulse.android.data.DemoDataProvider
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.SessionContext
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import io.mockk.Called
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * AND-8: an export fetches its own rows for one session, and its file is written only while
 * that session is current. Exports used to read flows that nothing filled for sessions,
 * providers and alerts, so a signed-in account's CSV held only its header.
 */
class DashboardRepositoryExportTest {

    private val supabase = mockk<SupabaseClient>(relaxed = true)
    private val store = TokenStore(InMemorySharedPreferences())
    private val lifecycle = SessionLifecycle(
        store,
        FakeCacheDao(),
        CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
        Dispatchers.Unconfined,
    )
    // Writes inline (production writes on Dispatchers.IO), so the tests see them in order.
    private val repository = DashboardRepository(supabase, FakeCacheDao(), store, lifecycle, Dispatchers.Unconfined)

    private suspend fun signIn(user: String): String = lifecycle.install("access-$user", "refresh-$user", user)!!

    @Test
    fun `a sessions export fetches the sessions, and only them, for the current session`() = runTest {
        val id = signIn("A")
        val seen = mutableListOf<SessionContext?>()
        coEvery { supabase.sessions(captureNullable(seen)) } returns DemoDataProvider.sessions()

        val rows = repository.exportRows(ExportKind.Sessions)

        assertEquals(DemoDataProvider.sessions().size, rows.sessions.size)
        assertTrue("a signed-in export is not header-only", rows.sessions.isNotEmpty())
        assertEquals(id, rows.ctx.sessionId)
        assertEquals(id, seen.single()?.sessionId)
        coVerify(exactly = 0) { supabase.providers(any()) }
        coVerify(exactly = 0) { supabase.alerts(any()) }
        coVerify(exactly = 0) { supabase.dailyUsage(any(), any()) }
    }

    @Test
    fun `providers and alerts exports fetch their own rows`() = runTest {
        signIn("A")
        coEvery { supabase.providers(any()) } returns DemoDataProvider.providers()
        coEvery { supabase.alerts(any()) } returns DemoDataProvider.alerts()

        assertTrue(repository.exportRows(ExportKind.Providers).providers.isNotEmpty())
        assertTrue(repository.exportRows(ExportKind.Alerts).alerts.isNotEmpty())
    }

    @Test
    fun `the PDF fetches everything it shows for one and the same session`() = runTest {
        val id = signIn("A")
        val seen = mutableListOf<SessionContext?>()
        coEvery { supabase.dashboard(captureNullable(seen)) } returns DemoDataProvider.dashboard()
        coEvery { supabase.providers(captureNullable(seen)) } returns DemoDataProvider.providers()
        coEvery { supabase.sessions(captureNullable(seen)) } returns DemoDataProvider.sessions()
        coEvery { supabase.dailyUsage(any(), captureNullable(seen)) } returns DemoDataProvider.dailyUsage(30)

        val rows = repository.exportRows(ExportKind.PdfReport)

        assertEquals(4, seen.size)
        assertTrue("every fetch for the session the rows belong to", seen.all { it?.sessionId == id })
        assertTrue(rows.dashboard != null && rows.providers.isNotEmpty() && rows.sessions.isNotEmpty())
        assertTrue(rows.dailyUsage.isNotEmpty())
        coVerify(exactly = 0) { supabase.alerts(any()) }
    }

    @Test
    fun `an export file is written while its session is current`() = runTest {
        signIn("A")
        val rows = repository.exportRows(ExportKind.Alerts)

        val written = repository.writeExport(rows) { "file" }

        assertEquals("file", written)
        assertTrue(repository.isCurrent(rows))
    }

    @Test
    fun `an export file is not written once its session has ended`() = runTest {
        val id = signIn("A")
        val rows = repository.exportRows(ExportKind.Alerts)
        lifecycle.endIfCurrent(id, EndReason.UserSignedOut)

        var wrote = false
        try {
            repository.writeExport(rows) { wrote = true }
            fail("written for a session that ended")
        } catch (e: ApiError.SessionSuperseded) {
            // expected
        }
        assertFalse(wrote)
        assertFalse(repository.isCurrent(rows))
    }

    @Test
    fun `an export made for one account is not written for the next`() = runTest {
        val a = signIn("A")
        val rows = repository.exportRows(ExportKind.Sessions)
        lifecycle.endIfCurrent(a, EndReason.UserSignedOut)
        signIn("B")

        var wrote = false
        try {
            repository.writeExport(rows) { wrote = true }
            fail("A's export written while B is signed in")
        } catch (e: ApiError.SessionSuperseded) {
            // expected
        }
        assertFalse(wrote)
        assertFalse(repository.isCurrent(rows))
    }

    @Test
    fun `a demo export uses the demo rows and sends nothing`() = runTest {
        store.enterDemoMode()

        val rows = repository.exportRows(ExportKind.PdfReport)

        assertTrue(rows.ctx.isDemo)
        assertTrue(rows.sessions.isNotEmpty() && rows.providers.isNotEmpty() && rows.dailyUsage.isNotEmpty())
        verify { supabase wasNot Called }
    }

    @Test
    fun `a teardown that starts while an export is being written waits for it, then deletes it`() = runTest {
        // A real lock, not a mock: the writer holds SessionLifecycle's lock, so the sign-out's
        // teardown (which deletes the export files) can only run after the file is written.
        val events = mutableListOf<String>()
        val locked = SessionLifecycle(
            store,
            FakeCacheDao(),
            CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            Dispatchers.Unconfined,
        ) { events += "teardown deletes exports"; true }
        val repo = DashboardRepository(supabase, FakeCacheDao(), store, locked, Dispatchers.Unconfined)
        val id = locked.install("access-A", "refresh-A", "A")!!
        val rows = repo.exportRows(ExportKind.Alerts)
        events.clear()

        val release = CompletableDeferred<Unit>()
        val export = launch {
            repo.writeExport(rows) {
                events += "writing"
                release.await()
                events += "written"
            }
        }
        runCurrent()
        val signOut = launch { locked.endIfCurrent(id, EndReason.UserSignedOut) }
        runCurrent()
        assertEquals("the teardown waits for the writer", listOf("writing"), events)

        release.complete(Unit)
        export.join()
        signOut.join()

        assertEquals(listOf("writing", "written", "teardown deletes exports"), events)
        assertFalse(repo.isCurrent(rows))
    }

    /** Runs what it is given at once, and counts it. */
    private class RecordingDispatcher : CoroutineDispatcher() {
        var dispatched = 0
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            dispatched++
            block.run()
        }
    }

    @Test
    fun `the export file is written on the export dispatcher, not the caller's thread`() = runTest {
        val io = RecordingDispatcher()
        val repo = DashboardRepository(supabase, FakeCacheDao(), store, lifecycle, io)
        signIn("A")
        val rows = repo.exportRows(ExportKind.Alerts)

        val written = repo.writeExport(rows) { "file" }

        assertEquals("file", written)
        assertTrue("the writer ran on the export dispatcher (production: Dispatchers.IO)", io.dispatched > 0)
    }
}
