package com.clipulse.android.ui.alerts

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.AlertRecord
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.repository.DashboardRepository
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.mockk
import kotlinx.coroutines.CompletableDeferred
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
class AlertsViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>(relaxed = true)
    // Relaxed, so its accountSetup() would otherwise be an invented card.
    private val repository = mockk<DashboardRepository>(relaxed = true) {
        coEvery { accountSetup() } returns null
    }

    private val testAlerts = listOf(
        AlertRecord(
            id = "a1", type = "Usage Spike", severity = "Critical",
            title = "Claude usage spike", message = "2x normal usage",
            createdAt = "2026-04-14T10:00:00Z", isRead = false, isResolved = false,
        ),
        AlertRecord(
            id = "a2", type = "Quota Low", severity = "Warning",
            title = "Gemini quota low", message = "90% used",
            createdAt = "2026-04-14T09:00:00Z", isRead = true, isResolved = false,
        ),
    )

    @Test
    fun `initial state is loading`() = runTest {
        // Suspend the only suspending call inside `init { refresh() }` so
        // the test can observe the transient `isLoading = true` state.
        // Without this hang, UnconfinedTestDispatcher runs `refresh()`
        // synchronously and flips the flag to `false` before the assertion.
        coEvery { supabase.alerts() } coAnswers { awaitCancellation() }
        val vm = AlertsViewModel(supabase, repository)
        assertTrue(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh success populates alerts`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertEquals(2, state.alerts.size)
        assertEquals("a1", state.alerts[0].id)
        assertEquals("Critical", state.alerts[0].severity)
        assertFalse(state.alerts[0].isRead)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh failure sets error`() = runTest {
        coEvery { supabase.alerts() } throws RuntimeException("server error")
        val vm = AlertsViewModel(supabase, repository)
        

        assertEquals(UiError.Unknown("server error"), vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `acknowledge calls supabase and refreshes`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)
        

        vm.acknowledge("a1")
        

        coVerify { supabase.acknowledgeAlert("a1") }
        coVerify(atLeast = 2) { supabase.alerts() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `acknowledge failure sets mutation error`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        coEvery { supabase.acknowledgeAlert("a1") } throws RuntimeException("forbidden")
        val vm = AlertsViewModel(supabase, repository)
        

        vm.acknowledge("a1")
        

        assertEquals(
            UiError.ActionFailed(UiError.Action.Acknowledge, UiError.Unknown("forbidden")),
            vm.state.value.mutationError,
        )
        vm.viewModelScope.cancel()
    }

    @Test
    fun `resolve calls supabase and refreshes`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)
        

        vm.resolve("a2")
        

        coVerify { supabase.resolveAlert("a2") }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `snooze calls supabase with minutes`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)
        

        vm.snooze("a1", 120)
        

        coVerify { supabase.snoozeAlert("a1", 120) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `snooze default is 60 minutes`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)
        

        vm.snooze("a1")
        

        coVerify { supabase.snoozeAlert("a1", 60) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `clearMutationError resets mutation error`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        coEvery { supabase.acknowledgeAlert("a1") } throws RuntimeException("fail")
        val vm = AlertsViewModel(supabase, repository)
        

        vm.acknowledge("a1")
        
        assertNotNull(vm.state.value.mutationError)

        vm.clearMutationError()
        assertNull(vm.state.value.mutationError)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `empty alerts list is valid`() = runTest {
        coEvery { supabase.alerts() } returns emptyList()
        val vm = AlertsViewModel(supabase, repository)
        

        assertTrue(vm.state.value.alerts.isEmpty())
        assertNull(vm.state.value.error)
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
        coEvery { supabase.alerts() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = AlertsViewModel(supabase, repository)
        assertTrue(vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)

        coEvery { supabase.alerts() } throws IOException("offline")
        vm.refresh()

        assertFalse("offline is not empty", vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check of the account that failed is a failed load`() = runTest {
        coEvery { supabase.alerts() } returns emptyList()
        coEvery { repository.accountSetup() } throws IOException("offline")
        val vm = AlertsViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `with rows the account is not asked about`() = runTest {
        coEvery { supabase.alerts() } returns testAlerts
        val vm = AlertsViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        coVerify(exactly = 0) { repository.accountSetup() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the card goes by itself when usage arrives`() = runTest {
        coEvery { supabase.alerts() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = AlertsViewModel(supabase, repository)

        // The account has usage, and this list stays empty.
        coEvery { repository.accountSetup() } returns null
        aPollLater()
        assertNull(vm.state.value.setup)
        assertTrue(vm.state.value.isEmpty)

        // Rows for this list.
        coEvery { supabase.alerts() } returns testAlerts
        aPollLater()
        assertFalse(vm.state.value.isEmpty)
        assertEquals(testAlerts, vm.state.value.alerts)
        vm.viewModelScope.cancel()
    }

    // ── loads that end out of order ─────────────────────────────────

    @Test
    fun `an automatic check that ends after Check again does not take the rows away`() = runTest {
        // The 1.65 emulator run: the poll reads an empty list and its answer is held; an alert
        // arrives and Check again shows it; then the held empty answer comes back.
        coEvery { supabase.alerts() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = AlertsViewModel(supabase, repository)
        val late = CompletableDeferred<List<AlertRecord>>()
        coEvery { supabase.alerts() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.alerts() } returns testAlerts
        coEvery { repository.accountSetup() } returns null
        vm.refresh()
        assertEquals("control: Check again shows the rows", testAlerts, vm.state.value.alerts)
        late.complete(emptyList())
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the older empty answer replaced the rows", testAlerts, vm.state.value.alerts)
        assertFalse(vm.state.value.isEmpty)
        assertNull(vm.state.value.setup)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a load that fails after a newer one worked takes nothing away`() = runTest {
        val late = CompletableDeferred<List<AlertRecord>>()
        coEvery { supabase.alerts() } coAnswers { late.await() }
        val vm = AlertsViewModel(supabase, repository)

        coEvery { supabase.alerts() } returns testAlerts
        vm.refresh()
        assertEquals("control: the newer one worked", testAlerts, vm.state.value.alerts)
        late.completeExceptionally(IOException("offline"))
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals(testAlerts, vm.state.value.alerts)
        assertTrue(vm.state.value.loaded)
        assertNull("the older error covers the rows", vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `rows that arrive after a newer load failed are shown`() = runTest {
        coEvery { supabase.alerts() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = AlertsViewModel(supabase, repository)
        val late = CompletableDeferred<List<AlertRecord>>()
        coEvery { supabase.alerts() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.alerts() } throws IOException("offline")
        vm.refresh()
        assertEquals("control: Check again failed", UiError.Offline, vm.state.value.error)
        late.complete(testAlerts)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the failed load showed nothing these could cover", testAlerts, vm.state.value.alerts)
        assertTrue(vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }
}
