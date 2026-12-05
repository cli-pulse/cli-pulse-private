package com.clipulse.android.ui.usage

import androidx.lifecycle.viewModelScope
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.repository.DashboardRepository
import io.mockk.coEvery
import io.mockk.mockk
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import java.io.IOException

/**
 * The Cost analysis tabs: the rows shown are always those of the range selected last. A tab
 * tapped while another range loads used to leave both loads running, and whichever finished last
 * put its rows under the selected tab.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class DailyUsageViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val repository = mockk<DashboardRepository>(relaxed = true)

    private val month = listOf(
        DailyUsage(date = "2026-11-10", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 500),
        DailyUsage(date = "2026-12-05", provider = "Claude", model = "claude-sonnet-4-5", inputTokens = 100),
    )
    private val week = month.takeLast(1)

    @Test
    fun `a range that finishes after the next one was chosen shows nothing`() = runTest {
        coEvery { repository.refreshDailyUsage(30) } returns month
        val vm = DailyUsageViewModel(repository)
        assertEquals("control: the first load", month, vm.state.value.dailyUsage)

        val sevenDays = CompletableDeferred<List<DailyUsage>>()
        coEvery { repository.refreshDailyUsage(7) } coAnswers { sevenDays.await() }
        vm.refresh(7)
        assertEquals(7, vm.state.value.days)
        // 30 Days tapped before the 7 days came back.
        vm.refresh(30)
        sevenDays.complete(week)
        mainDispatcherRule.testDispatcher.scheduler.runCurrent()

        assertEquals(30, vm.state.value.days)
        assertEquals("the 7 days covered the 30 days tab", month, vm.state.value.dailyUsage)
        assertFalse(vm.state.value.isLoading)
        assertNull("a replaced load shows no error", vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a range that fails to load does not show the last range's rows under its tab`() = runTest {
        coEvery { repository.refreshDailyUsage(30) } returns month
        coEvery { repository.refreshDailyUsage(7) } throws IOException("offline")
        val vm = DailyUsageViewModel(repository)
        assertEquals("control: the first load", month, vm.state.value.dailyUsage)

        vm.refresh(7)

        assertEquals(7, vm.state.value.days)
        assertEquals("the 30 days stayed under the 7 Days tab", emptyList<DailyUsage>(), vm.state.value.dailyUsage)
        assertNotNull(vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the rows shown are the ones the refresh returns for its range`() = runTest {
        coEvery { repository.refreshDailyUsage(30) } returns month
        coEvery { repository.refreshDailyUsage(7) } returns week
        val vm = DailyUsageViewModel(repository)

        vm.refresh(7)

        assertEquals(7, vm.state.value.days)
        assertEquals(week, vm.state.value.dailyUsage)
        vm.viewModelScope.cancel()
    }
}
