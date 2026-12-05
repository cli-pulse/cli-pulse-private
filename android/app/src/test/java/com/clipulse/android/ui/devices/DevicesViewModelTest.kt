package com.clipulse.android.ui.devices

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.DeviceRecord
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
class DevicesViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>()
    private val repository = mockk<DashboardRepository> {
        coEvery { accountSetup() } returns null
    }

    private val testDevices = listOf(
        DeviceRecord(
            id = "d1", name = "MacBook Pro", type = "macOS",
            system = "macOS 15.4", status = "Online",
            lastSyncAt = "2026-04-14T12:00:00Z", helperVersion = "0.2.0",
            currentSessionCount = 3,
        ),
        DeviceRecord(
            id = "d2", name = "Linux Server", type = "Linux",
            system = "Ubuntu 24.04", status = "Offline",
            lastSyncAt = "2026-04-13T08:00:00Z", helperVersion = "0.1.9",
            currentSessionCount = 0,
        ),
    )

    @Test
    fun `initial state is loading`() = runTest {
        // Suspend the only suspending call inside `init { refresh() }` so
        // the test can observe the transient `isLoading = true` state.
        // Without this hang, UnconfinedTestDispatcher runs `refresh()`
        // synchronously and flips the flag to `false` before the assertion.
        coEvery { supabase.devices() } coAnswers { awaitCancellation() }
        val vm = DevicesViewModel(supabase, repository)
        assertTrue(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh success populates devices`() = runTest {
        coEvery { supabase.devices() } returns testDevices
        val vm = DevicesViewModel(supabase, repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertNull(state.error)
        assertEquals(2, state.devices.size)
        assertEquals("MacBook Pro", state.devices[0].name)
        assertEquals("Online", state.devices[0].status)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh failure sets error`() = runTest {
        coEvery { supabase.devices() } throws RuntimeException("DNS error")
        val vm = DevicesViewModel(supabase, repository)
        

        assertEquals(UiError.Unknown("DNS error"), vm.state.value.error)
        assertTrue(vm.state.value.devices.isEmpty())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `empty devices list is valid`() = runTest {
        coEvery { supabase.devices() } returns emptyList()
        val vm = DevicesViewModel(supabase, repository)
        

        assertTrue(vm.state.value.devices.isEmpty())
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `manual refresh updates data`() = runTest {
        coEvery { supabase.devices() } returns testDevices
        val vm = DevicesViewModel(supabase, repository)
        

        val updated = listOf(testDevices[0].copy(status = "Degraded"))
        coEvery { supabase.devices() } returns updated
        vm.refresh()
        

        assertEquals(1, vm.state.value.devices.size)
        assertEquals("Degraded", vm.state.value.devices[0].status)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `device with null lastSyncAt`() = runTest {
        val device = DeviceRecord(
            id = "d3", name = "New Device", type = "macOS",
            system = "macOS 15.4", status = "Online",
            lastSyncAt = null, helperVersion = "0.2.0",
            currentSessionCount = 0,
        )
        coEvery { supabase.devices() } returns listOf(device)
        val vm = DevicesViewModel(supabase, repository)
        

        assertNull(vm.state.value.devices[0].lastSyncAt)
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
        coEvery { supabase.devices() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = DevicesViewModel(supabase, repository)
        assertTrue(vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)

        coEvery { supabase.devices() } throws IOException("offline")
        vm.refresh()

        assertFalse("offline is not empty", vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check of the account that failed is a failed load`() = runTest {
        coEvery { supabase.devices() } returns emptyList()
        coEvery { repository.accountSetup() } throws IOException("offline")
        val vm = DevicesViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `with rows the account is not asked about`() = runTest {
        coEvery { supabase.devices() } returns testDevices
        val vm = DevicesViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        coVerify(exactly = 0) { repository.accountSetup() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the card goes by itself when usage arrives`() = runTest {
        coEvery { supabase.devices() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = DevicesViewModel(supabase, repository)

        // The account has usage, and this list stays empty.
        coEvery { repository.accountSetup() } returns null
        aPollLater()
        assertNull(vm.state.value.setup)
        assertTrue(vm.state.value.isEmpty)

        // Rows for this list.
        coEvery { supabase.devices() } returns testDevices
        aPollLater()
        assertFalse(vm.state.value.isEmpty)
        assertEquals(testDevices, vm.state.value.devices)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the phone this app registers is not listed`() = runTest {
        val phone = testDevices[0].copy(id = "d0", name = "Google Pixel 8", type = "Android")
        coEvery { supabase.devices() } returns listOf(phone) + testDevices
        val vm = DevicesViewModel(supabase, repository)
        assertEquals(testDevices, vm.state.value.devices)

        coEvery { supabase.devices() } returns listOf(phone)
        coEvery { repository.accountSetup() } returns noMac
        vm.refresh()
        assertTrue("only a phone is an empty list", vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)
        vm.viewModelScope.cancel()
    }

    // ── loads that end out of order ─────────────────────────────────

    @Test
    fun `an automatic check that ends after Check again does not take the rows away`() = runTest {
        // The 1.65 emulator run (on Providers, Sessions and Alerts): the poll reads an empty list
        // and its answer is held; a Mac arrives and Check again shows it; then the held empty
        // answer comes back.
        coEvery { supabase.devices() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = DevicesViewModel(supabase, repository)
        val late = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.devices() } returns testDevices
        coEvery { repository.accountSetup() } returns null
        vm.refresh()
        assertEquals("control: Check again shows the rows", testDevices, vm.state.value.devices)
        late.complete(emptyList())
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the older empty answer replaced the rows", testDevices, vm.state.value.devices)
        assertFalse(vm.state.value.isEmpty)
        assertNull(vm.state.value.setup)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a load that fails after a newer one worked takes nothing away`() = runTest {
        val late = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices() } coAnswers { late.await() }
        val vm = DevicesViewModel(supabase, repository)

        coEvery { supabase.devices() } returns testDevices
        vm.refresh()
        assertEquals("control: the newer one worked", testDevices, vm.state.value.devices)
        late.completeExceptionally(IOException("offline"))
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals(testDevices, vm.state.value.devices)
        assertTrue(vm.state.value.loaded)
        assertNull("the older error covers the rows", vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `rows that arrive after a newer load failed are shown`() = runTest {
        coEvery { supabase.devices() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = DevicesViewModel(supabase, repository)
        val late = CompletableDeferred<List<DeviceRecord>>()
        coEvery { supabase.devices() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.devices() } throws IOException("offline")
        vm.refresh()
        assertEquals("control: Check again failed", UiError.Offline, vm.state.value.error)
        late.complete(testDevices)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the failed load showed nothing these could cover", testDevices, vm.state.value.devices)
        assertTrue(vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }
}
