package com.clipulse.android.ui.sessions

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.SessionRecord
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.repository.DashboardRepository
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.mockk
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.IOException

@OptIn(ExperimentalCoroutinesApi::class)
class SessionsViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>()
    private val repository = mockk<DashboardRepository> {
        coEvery { accountSetup() } returns null
    }

    private val testSessions = listOf(
        SessionRecord(
            id = "s1", name = "claude-code", provider = "Claude",
            project = "cli-pulse", deviceName = "MacBook",
            startedAt = "2026-04-14T10:00:00Z", lastActiveAt = "2026-04-14T12:00:00Z",
            status = "Running", totalUsage = 200, estimatedCost = 5.00,
            costStatus = "Estimated", requests = 50, errorCount = 0,
        ),
        SessionRecord(
            id = "s2", name = "gemini-cli", provider = "Gemini",
            project = "other", deviceName = "MacBook",
            startedAt = "2026-04-14T09:00:00Z", lastActiveAt = "2026-04-14T11:00:00Z",
            status = "Ended", totalUsage = 80, estimatedCost = 0.0,
            costStatus = "Estimated", requests = 20, errorCount = 2,
        ),
    )

    @Test
    fun `initial state is loading`() = runTest {
        // Suspend the only suspending call inside `init { refresh() }` so
        // the test can observe the transient `isLoading = true` state.
        // Without this hang, UnconfinedTestDispatcher runs `refresh()`
        // synchronously and flips the flag to `false` before the assertion.
        coEvery { supabase.sessions() } coAnswers { awaitCancellation() }
        val vm = SessionsViewModel(supabase, repository)
        assertTrue(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh success populates sessions`() = runTest {
        coEvery { supabase.sessions() } returns testSessions
        val vm = SessionsViewModel(supabase, repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertNull(state.error)
        assertEquals(2, state.sessions.size)
        assertEquals("s1", state.sessions[0].id)
        assertEquals("Running", state.sessions[0].status)
        assertEquals(200, state.sessions[0].totalUsage)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh failure sets error`() = runTest {
        coEvery { supabase.sessions() } throws RuntimeException("connection refused")
        val vm = SessionsViewModel(supabase, repository)
        

        assertFalse(vm.state.value.isLoading)
        assertEquals(UiError.Unknown("connection refused"), vm.state.value.error)
        assertTrue(vm.state.value.sessions.isEmpty())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `empty sessions list is valid`() = runTest {
        coEvery { supabase.sessions() } returns emptyList()
        val vm = SessionsViewModel(supabase, repository)
        

        assertTrue(vm.state.value.sessions.isEmpty())
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `session with errors is preserved`() = runTest {
        coEvery { supabase.sessions() } returns testSessions
        val vm = SessionsViewModel(supabase, repository)
        

        val failedSession = vm.state.value.sessions[1]
        assertEquals(2, failedSession.errorCount)
        assertEquals("Ended", failedSession.status)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh clears previous error on success`() = runTest {
        coEvery { supabase.sessions() } throws RuntimeException("fail")
        val vm = SessionsViewModel(supabase, repository)
        
        assertNotNull(vm.state.value.error)

        coEvery { supabase.sessions() } returns testSessions
        vm.refresh()
        

        assertNull(vm.state.value.error)
        assertEquals(2, vm.state.value.sessions.size)
        vm.viewModelScope.cancel()
    }

    // ── empty, or not known (the setup card) ────────────────────────

    private val noMac = AccountSetup.NoComputer("a@example.test")

    private fun aPollLater() {
        mainDispatcherRule.testDispatcher.scheduler.advanceTimeBy(30_001)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()
    }

    @Test
    fun `a failed load is not an empty list, also after one that worked`() = runTest {
        coEvery { supabase.sessions() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = SessionsViewModel(supabase, repository)
        assertTrue(vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)

        coEvery { supabase.sessions() } throws IOException("offline")
        vm.refresh()

        assertFalse("offline is not empty", vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check of the account that failed is a failed load`() = runTest {
        coEvery { supabase.sessions() } returns emptyList()
        coEvery { repository.accountSetup() } throws IOException("offline")
        val vm = SessionsViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `with rows the account is not asked about`() = runTest {
        coEvery { supabase.sessions() } returns testSessions
        val vm = SessionsViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        coVerify(exactly = 0) { repository.accountSetup() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the card goes by itself when usage arrives`() = runTest {
        coEvery { supabase.sessions() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = SessionsViewModel(supabase, repository)

        // The account has usage, and this list stays empty.
        coEvery { repository.accountSetup() } returns null
        aPollLater()
        assertNull(vm.state.value.setup)
        assertTrue(vm.state.value.isEmpty)

        // Rows for this list.
        coEvery { supabase.sessions() } returns testSessions
        aPollLater()
        assertFalse(vm.state.value.isEmpty)
        assertEquals(testSessions, vm.state.value.sessions)
        vm.viewModelScope.cancel()
    }
}
