package com.clipulse.android.ui.overview

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.AlertSummaryDTO
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.model.DashboardSummary
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.repository.DashboardRepository
import com.clipulse.android.data.repository.ExportKind
import com.clipulse.android.data.repository.ExportRows
import com.clipulse.android.data.remote.SessionContext
import com.clipulse.android.data.session.SessionLifecycle
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.io.File
import java.io.IOException
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class OverviewViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val repository = mockk<DashboardRepository>(relaxed = true)
    private val dashboardFlow = MutableStateFlow<DashboardSummary?>(null)
    // Real flow: the `refreshDailyUsage` stub returns its value, as the real
    // one returns the rows it wrote, and `CostForecastEngine.forecast` gets a
    // real `List<DailyUsage>`, not a relaxed-mock default that throws
    // `ClassCastException` during cast.
    private val dailyUsageFlow = MutableStateFlow<List<DailyUsage>>(emptyList())

    private val testDashboard = DashboardSummary(
        totalUsageToday = 150,
        totalEstimatedCostToday = 3.50,
        totalRequestsToday = 42,
        activeSessions = 2,
        onlineDevices = 1,
        unresolvedAlerts = 3,
        alertSummary = AlertSummaryDTO(critical = 1, warning = 1, info = 1),
    )

    @Before
    fun setUp() {
        every { repository.dashboard } returns dashboardFlow
        every { repository.dailyUsage } returns dailyUsageFlow
        // What the real one returns: the rows it wrote for its range.
        coEvery { repository.refreshDailyUsage(any()) } coAnswers { dailyUsageFlow.value }
        // A relaxed mock would invent a card.
        coEvery { repository.accountSetup() } returns null
    }

    @Test
    fun `initial state is loading`() = runTest {
        // Suspend the first suspending call inside `init { refresh() }` so
        // the test can observe the transient `isLoading = true` state.
        // Without this hang, UnconfinedTestDispatcher runs `refresh()`
        // synchronously and flips the flag to `false` before the assertion.
        coEvery { repository.refreshDashboard() } coAnswers { awaitCancellation() }
        val vm = OverviewViewModel(repository)
        assertTrue(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh success populates dashboard`() = runTest {
        coEvery { repository.refreshDashboard() } coAnswers {
            dashboardFlow.value = testDashboard
        }
        val vm = OverviewViewModel(repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertNull(state.error)
        assertNotNull(state.dashboard)
        assertEquals(150, state.dashboard!!.totalUsageToday)
        assertEquals(3.50, state.dashboard!!.totalEstimatedCostToday, 0.001)
        assertEquals(2, state.dashboard!!.activeSessions)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh failure sets error message`() = runTest {
        coEvery { repository.refreshDashboard() } throws RuntimeException("Network error")
        val vm = OverviewViewModel(repository)
        

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertEquals(UiError.Unknown("Network error"), state.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh clears previous error`() = runTest {
        coEvery { repository.refreshDashboard() } throws RuntimeException("fail")
        val vm = OverviewViewModel(repository)
        
        assertEquals(UiError.Unknown("fail"), vm.state.value.error)

        // Now succeed
        coEvery { repository.refreshDashboard() } coAnswers {
            dashboardFlow.value = testDashboard
        }
        vm.refresh()
        

        assertNull(vm.state.value.error)
        assertNotNull(vm.state.value.dashboard)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `token expired error message is correct`() = runTest {
        coEvery { repository.refreshDashboard() } throws ApiError.TokenExpired
        val vm = OverviewViewModel(repository)

        assertEquals(UiError.SessionExpired, vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `refresh calls repository`() = runTest {
        coEvery { repository.refreshDashboard() } coAnswers {
            dashboardFlow.value = testDashboard
        }
        val vm = OverviewViewModel(repository)
        

        vm.refresh()
        

        coVerify(atLeast = 2) { repository.refreshDashboard() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `dashboard with zero values`() = runTest {
        val zeroDashboard = DashboardSummary()
        coEvery { repository.refreshDashboard() } coAnswers {
            dashboardFlow.value = zeroDashboard
        }
        val vm = OverviewViewModel(repository)
        

        val d = vm.state.value.dashboard!!
        assertEquals(0, d.totalUsageToday)
        assertEquals(0.0, d.totalEstimatedCostToday, 0.001)
        assertEquals(0, d.activeSessions)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the poll stops quietly when its session was replaced`() = runTest {
        var calls = 0
        coEvery { repository.refreshDashboard() } coAnswers {
            calls++
            if (calls >= 2) throw ApiError.SessionSuperseded
            dashboardFlow.value = testDashboard
        }
        val vm = OverviewViewModel(repository)
        assertEquals(1, calls)

        mainDispatcherRule.testDispatcher.scheduler.advanceTimeBy(61_000)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()
        assertEquals(2, calls)
        assertNull("not an error for the next session", vm.state.value.error)

        mainDispatcherRule.testDispatcher.scheduler.advanceTimeBy(300_000)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()
        assertEquals("the poll stopped", 2, calls)
        vm.viewModelScope.cancel()
    }

    // ── the setup card ──────────────────────────────────────────────

    private val noMac = AccountSetup.NoComputer("a@example.test")

    private fun aPollLater() {
        mainDispatcherRule.testDispatcher.scheduler.advanceTimeBy(60_001)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()
    }

    private fun emptyAccount() {
        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = DashboardSummary() }
        coEvery { repository.accountSetup() } returns noMac
    }

    @Test
    fun `an account with nothing synced gets the card, until usage arrives by itself`() = runTest {
        emptyAccount()
        val vm = OverviewViewModel(repository)
        assertTrue(vm.state.value.loaded)
        assertEquals(noMac, vm.state.value.setup)

        aPollLater()
        assertEquals("still empty", noMac, vm.state.value.setup)

        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = testDashboard }
        coEvery { repository.accountSetup() } returns null
        aPollLater()

        assertNull("usage arrived and the card stayed", vm.state.value.setup)
        assertEquals(testDashboard, vm.state.value.dashboard)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `with usage the poll asks for the dashboard only`() = runTest {
        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = testDashboard }
        val vm = OverviewViewModel(repository)

        aPollLater()

        coVerify(exactly = 2) { repository.refreshDashboard() }
        coVerify(exactly = 1) { repository.refreshDailyUsage(any()) }
        coVerify(exactly = 1) { repository.accountSetup() }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed load shows no card, and the next poll that works loads everything`() = runTest {
        coEvery { repository.refreshDashboard() } throws IOException("offline")
        val vm = OverviewViewModel(repository)
        assertFalse(vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertEquals(UiError.Offline, vm.state.value.error)

        emptyAccount()
        aPollLater()
        assertTrue(vm.state.value.loaded)
        assertEquals(noMac, vm.state.value.setup)
        assertNull(vm.state.value.error)

        coEvery { repository.refreshDashboard() } throws IOException("offline")
        vm.refresh()
        assertFalse("the card says nothing after a failed load", vm.state.value.loaded)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check that failed leaves no zeros behind`() = runTest {
        emptyAccount()
        coEvery { repository.accountSetup() } throws IOException("offline")
        val vm = OverviewViewModel(repository)

        assertFalse(vm.state.value.loaded)
        assertNull("zero tiles for an account nobody has looked at", vm.state.value.dashboard)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an automatic check that ends after Check again does not put the card over the figures`() = runTest {
        emptyAccount()
        val vm = OverviewViewModel(repository)
        val late = CompletableDeferred<AccountSetup?>()
        coEvery { repository.accountSetup() } coAnswers { late.await() }
        aPollLater()

        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = testDashboard }
        coEvery { repository.accountSetup() } returns null
        vm.refresh()
        assertNull("control: Check again saw usage", vm.state.value.setup)
        late.complete(noMac)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertNull("the older answer is shown over the newer one", vm.state.value.setup)
        assertEquals(testDashboard, vm.state.value.dashboard)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `figures that arrive after a newer load failed are shown`() = runTest {
        emptyAccount()
        val vm = OverviewViewModel(repository)
        val late = CompletableDeferred<AccountSetup?>()
        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = testDashboard }
        coEvery { repository.accountSetup() } coAnswers { late.await() }
        aPollLater()

        coEvery { repository.refreshDashboard() } throws IOException("offline")
        vm.refresh()
        assertEquals("control: Check again failed", UiError.Offline, vm.state.value.error)
        assertFalse(vm.state.value.loaded)
        late.complete(null)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertTrue("neither the card nor the figures until the next poll", vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertEquals(testDashboard, vm.state.value.dashboard)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a load that fails after a newer one worked takes nothing away`() = runTest {
        val late = CompletableDeferred<Unit>()
        coEvery { repository.refreshDashboard() } coAnswers { late.await() }
        val vm = OverviewViewModel(repository)

        coEvery { repository.refreshDashboard() } coAnswers { dashboardFlow.value = testDashboard }
        vm.refresh()
        assertTrue("control: the newer one worked", vm.state.value.loaded)
        late.completeExceptionally(IOException("offline"))
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertTrue(vm.state.value.loaded)
        assertNull(vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an older load's late zeros are not shown by Check again, through the real repository`() = runTest {
        // The first load's dashboard is slow. Check again's comes back with figures; then the
        // first one's comes back with zeros while Check again still waits for its days. The
        // repository used to write the zeros over the figures, and Check again showed them.
        val supabase = mockk<SupabaseClient>()
        val store = TokenStore(InMemorySharedPreferences())
        val cache = FakeCacheDao()
        val lifecycle = SessionLifecycle(
            store,
            cache,
            CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            Dispatchers.Unconfined,
        )
        val real = DashboardRepository(supabase, cache, store, lifecycle, Dispatchers.Unconfined)
        lifecycle.install("access-a", "refresh-a", "a", userEmail = "a@example.test")
        val slow = CompletableDeferred<DashboardSummary>()
        val days = CompletableDeferred<List<DailyUsage>>()
        coEvery { supabase.dashboard(any()) } coAnswers { slow.await() }
        coEvery { supabase.dailyUsage(any(), any()) } coAnswers { days.await() }
        val vm = OverviewViewModel(real)

        coEvery { supabase.dashboard(any()) } returns testDashboard
        vm.refresh()
        assertEquals("control: Check again's figures are in", testDashboard, real.dashboard.value)
        slow.complete(DashboardSummary())
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()
        days.complete(listOf(DailyUsage(date = "2026-12-05", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 100)))
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals(testDashboard, real.dashboard.value)
        assertEquals(testDashboard, vm.state.value.dashboard)
        assertTrue(vm.state.value.loaded)
        assertNull(vm.state.value.setup)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed export does not take the card away`() = runTest {
        emptyAccount()
        coEvery { repository.exportRows(any()) } throws IOException("offline")
        val vm = OverviewViewModel(repository)

        vm.export(ExportKind.Alerts) { exportFile }

        assertEquals(UiError.Offline, vm.state.value.error)
        assertTrue(vm.state.value.loaded)
        assertEquals(noMac, vm.state.value.setup)
        vm.viewModelScope.cancel()
    }

    // ── exports (AND-8) ─────────────────────────────────────────────

    private val exportCtx = SessionContext(
        sessionId = "session-A", accessToken = "access", refreshToken = "refresh", userId = "user-A", isDemo = false,
    )
    private fun rows() = ExportRows(exportCtx, null, emptyList(), emptyList(), emptyList(), emptyList())
    private val exportFile = File("cli-pulse-sessions.csv")

    private fun exportsWork(current: Boolean = true) {
        coEvery { repository.exportRows(any()) } returns rows()
        coEvery { repository.writeExport<File?>(any(), any()) } coAnswers { secondArg<suspend () -> File?>().invoke() }
        every { repository.isCurrent(any()) } returns current
    }

    @Test
    fun `an export fetches its rows, writes them under the session lock and returns the file`() = runTest {
        exportsWork()
        val vm = OverviewViewModel(repository)
        var wrote: ExportRows? = null

        val file = vm.export(ExportKind.Sessions) { wrote = it; exportFile }

        assertEquals(exportFile, file)
        assertNotNull("the writer got the fetched rows", wrote)
        coVerify(exactly = 1) { repository.exportRows(ExportKind.Sessions) }
        coVerify(exactly = 1) { repository.writeExport<File?>(any(), any()) }
        assertFalse(vm.state.value.isExporting)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an export whose fetch fails shows the error and shares nothing`() = runTest {
        coEvery { repository.exportRows(any()) } throws IOException("offline")
        val vm = OverviewViewModel(repository)

        val file = vm.export(ExportKind.Alerts) { exportFile }

        assertNull(file)
        assertEquals(UiError.Offline, vm.state.value.error)
        assertFalse(vm.state.value.isExporting)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an export whose session ended before the write shares nothing and shows nothing`() = runTest {
        coEvery { repository.exportRows(any()) } returns rows()
        coEvery { repository.writeExport<File?>(any(), any()) } throws ApiError.SessionSuperseded
        val vm = OverviewViewModel(repository)
        var wrote = false

        val file = vm.export(ExportKind.Sessions) { wrote = true; exportFile }

        assertNull(file)
        assertFalse(wrote)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an export whose session ended after the write is not shared`() = runTest {
        exportsWork(current = false)
        val vm = OverviewViewModel(repository)

        assertNull(vm.export(ExportKind.Providers) { exportFile })
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a new export clears the last one's error`() = runTest {
        coEvery { repository.exportRows(any()) } throws IOException("offline")
        val vm = OverviewViewModel(repository)
        vm.export(ExportKind.Alerts) { exportFile }
        assertEquals(UiError.Offline, vm.state.value.error)

        exportsWork()
        assertEquals(exportFile, vm.export(ExportKind.Alerts) { exportFile })

        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the same export error twice is reported twice`() = runTest {
        coEvery { repository.exportRows(any()) } throws IOException("offline")
        val vm = OverviewViewModel(repository)
        val before = vm.state.value.errorEvent

        vm.export(ExportKind.Alerts) { exportFile }
        vm.export(ExportKind.Alerts) { exportFile }

        assertEquals(UiError.Offline, vm.state.value.error)
        assertEquals("the snackbar is keyed by this, so the second shows too", before + 2, vm.state.value.errorEvent)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an export whose writer wrote nothing shows an error and shares nothing`() = runTest {
        exportsWork()
        val vm = OverviewViewModel(repository)

        val file = vm.export(ExportKind.CostReport) { null }   // what the writers return on a disk error

        assertNull(file)
        assertEquals(UiError.Unknown(null), vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a second export while one is running does nothing`() = runTest {
        val first = CompletableDeferred<ExportRows>()
        coEvery { repository.exportRows(any()) } coAnswers { first.await() }
        coEvery { repository.writeExport<File?>(any(), any()) } coAnswers { secondArg<suspend () -> File?>().invoke() }
        every { repository.isCurrent(any()) } returns true
        val vm = OverviewViewModel(repository)

        var firstFile: File? = null
        val job = vm.viewModelScope.launch { firstFile = vm.export(ExportKind.Sessions) { exportFile } }
        assertTrue(vm.state.value.isExporting)

        assertNull("the second tap", vm.export(ExportKind.Sessions) { exportFile })
        coVerify(exactly = 1) { repository.exportRows(any()) }

        first.complete(rows())
        job.join()
        assertEquals(exportFile, firstFile)
        assertFalse(vm.state.value.isExporting)
        vm.viewModelScope.cancel()
    }
}
