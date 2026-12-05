package com.clipulse.android.ui.providers

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.ProviderUsage
import com.clipulse.android.data.model.TierDTO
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
class ProvidersViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>()
    private val repository = mockk<DashboardRepository> {
        coEvery { accountSetup() } returns null
    }

    private val testProviders = listOf(
        ProviderUsage(
            provider = "Claude",
            todayUsage = 100,
            weekUsage = 500,
            estimatedCostWeek = 12.50,
            quota = 1000,
            remaining = 500,
            planType = "Pro",
            tiers = listOf(TierDTO("Default", 1000, 500, "2026-04-15T00:00:00Z")),
        ),
        ProviderUsage(
            provider = "Gemini",
            todayUsage = 50,
            weekUsage = 200,
            estimatedCostWeek = 0.0,
            quota = null,
            remaining = null,
            planType = "Free",
        ),
    )

    @Test
    fun `initial state is loading`() = runTest {
        // Suspend the only suspending call inside `init { refresh() }` so
        // the test can observe the transient `isLoading = true` state.
        // Without this hang, UnconfinedTestDispatcher runs `refresh()`
        // synchronously and flips the flag to `false` before the assertion.
        coEvery { supabase.providers() } coAnswers { awaitCancellation() }
        val vm = ProvidersViewModel(supabase, repository)
        assertTrue(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh success populates providers`() = runTest {
        coEvery { supabase.providers() } returns testProviders
        val vm = ProvidersViewModel(supabase, repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertNull(state.error)
        assertEquals(2, state.providers.size)
        assertEquals("Claude", state.providers[0].provider)
        assertEquals(100, state.providers[0].todayUsage)
        assertEquals(12.50, state.providers[0].estimatedCostWeek, 0.001)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh failure sets error`() = runTest {
        coEvery { supabase.providers() } throws RuntimeException("timeout")
        val vm = ProvidersViewModel(supabase, repository)
        

        assertFalse(vm.state.value.isLoading)
        assertEquals(UiError.Unknown("timeout"), vm.state.value.error)
        assertTrue(vm.state.value.providers.isEmpty())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `empty provider list is valid`() = runTest {
        coEvery { supabase.providers() } returns emptyList()
        val vm = ProvidersViewModel(supabase, repository)
        

        assertFalse(vm.state.value.isLoading)
        assertTrue(vm.state.value.providers.isEmpty())
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `manual refresh reloads data`() = runTest {
        coEvery { supabase.providers() } returns testProviders
        val vm = ProvidersViewModel(supabase, repository)
        

        val updated = listOf(testProviders[0].copy(todayUsage = 200))
        coEvery { supabase.providers() } returns updated
        vm.refresh()
        

        assertEquals(200, vm.state.value.providers[0].todayUsage)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `provider with tiers is preserved`() = runTest {
        coEvery { supabase.providers() } returns testProviders
        val vm = ProvidersViewModel(supabase, repository)
        

        val tiers = vm.state.value.providers[0].tiers
        assertEquals(1, tiers.size)
        assertEquals("Default", tiers[0].name)
        assertEquals(1000, tiers[0].quota)
        assertEquals(500, tiers[0].remaining)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `provider with null quota`() = runTest {
        coEvery { supabase.providers() } returns testProviders
        val vm = ProvidersViewModel(supabase, repository)
        

        val gemini = vm.state.value.providers[1]
        assertNull(gemini.quota)
        assertNull(gemini.remaining)
        assertEquals(0.0, gemini.usagePercent, 0.001)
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
        coEvery { supabase.providers() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = ProvidersViewModel(supabase, repository)
        assertTrue(vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)

        coEvery { supabase.providers() } throws IOException("offline")
        vm.refresh()

        assertFalse("offline is not empty", vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check of the account that failed is a failed load`() = runTest {
        coEvery { supabase.providers() } returns emptyList()
        coEvery { repository.accountSetup() } throws IOException("offline")
        val vm = ProvidersViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        assertEquals(UiError.Offline, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `with rows the account is not asked about`() = runTest {
        coEvery { supabase.providers() } returns testProviders
        val vm = ProvidersViewModel(supabase, repository)

        assertFalse(vm.state.value.isEmpty)
        coVerify(exactly = 0) { repository.accountSetup() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the card goes by itself when usage arrives`() = runTest {
        coEvery { supabase.providers() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = ProvidersViewModel(supabase, repository)

        // The account has usage, and this list stays empty.
        coEvery { repository.accountSetup() } returns null
        aPollLater()
        assertNull(vm.state.value.setup)
        assertTrue(vm.state.value.isEmpty)

        // Rows for this list.
        coEvery { supabase.providers() } returns testProviders
        aPollLater()
        assertFalse(vm.state.value.isEmpty)
        assertEquals(testProviders, vm.state.value.providers)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `made-up quotas give way to the card, and are listed beside usage`() = runTest {
        val madeUp = ProviderUsage(provider = "Cursor", quota = 100, remaining = 100)
        coEvery { supabase.providers() } returns listOf(madeUp)
        coEvery { repository.accountSetup() } returns noMac
        val vm = ProvidersViewModel(supabase, repository)
        assertTrue("the card is drawn where the rows would be", vm.state.value.isEmpty)
        assertEquals(noMac, vm.state.value.setup)

        // The account has something else: the row is listed, as before.
        coEvery { repository.accountSetup() } returns null
        vm.refresh()
        assertFalse(vm.state.value.isEmpty)

        coEvery { repository.accountSetup() } returns noMac
        coEvery { supabase.providers() } returns listOf(madeUp) + testProviders
        vm.refresh()
        assertNull("a real row beside it is usage", vm.state.value.setup)
        assertFalse(vm.state.value.isEmpty)
        vm.viewModelScope.cancel()
    }

    // ── loads that end out of order ─────────────────────────────────

    @Test
    fun `an automatic check that ends after Check again does not take the rows away`() = runTest {
        // The 1.65 emulator run: the poll reads an empty list and its answer is held; usage
        // arrives and Check again shows it; then the held empty answer comes back.
        coEvery { supabase.providers() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = ProvidersViewModel(supabase, repository)
        val late = CompletableDeferred<List<ProviderUsage>>()
        coEvery { supabase.providers() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.providers() } returns testProviders
        coEvery { repository.accountSetup() } returns null
        vm.refresh()
        assertEquals("control: Check again shows the rows", testProviders, vm.state.value.providers)
        late.complete(emptyList())
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the older empty answer replaced the rows", testProviders, vm.state.value.providers)
        assertFalse(vm.state.value.isEmpty)
        assertNull(vm.state.value.setup)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a load that fails after a newer one worked takes nothing away`() = runTest {
        val late = CompletableDeferred<List<ProviderUsage>>()
        coEvery { supabase.providers() } coAnswers { late.await() }
        val vm = ProvidersViewModel(supabase, repository)

        coEvery { supabase.providers() } returns testProviders
        vm.refresh()
        assertEquals("control: the newer one worked", testProviders, vm.state.value.providers)
        late.completeExceptionally(IOException("offline"))
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals(testProviders, vm.state.value.providers)
        assertTrue(vm.state.value.loaded)
        assertNull("the older error covers the rows", vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `rows that arrive after a newer load failed are shown`() = runTest {
        coEvery { supabase.providers() } returns emptyList()
        coEvery { repository.accountSetup() } returns noMac
        val vm = ProvidersViewModel(supabase, repository)
        val late = CompletableDeferred<List<ProviderUsage>>()
        coEvery { supabase.providers() } coAnswers { late.await() }
        aPollLater()

        coEvery { supabase.providers() } throws IOException("offline")
        vm.refresh()
        assertEquals("control: Check again failed", UiError.Offline, vm.state.value.error)
        late.complete(testProviders)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals("the failed load showed nothing these could cover", testProviders, vm.state.value.providers)
        assertTrue(vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }
}
