package com.clipulse.android.ui.common

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class BrowserTripTest {

    private val told = mutableListOf<Boolean>()

    private fun TestScope.trip() = BrowserTrip(this) { told += it }

    private fun TestScope.passes(millis: Long) {
        advanceTimeBy(millis)
        runCurrent()
    }

    @Test
    fun `it lasts two seconds when the browser never covers the screen`() = runTest {
        trip().started()
        assertEquals("at once", listOf(true), told)
        passes(1_999)
        assertEquals(listOf(true), told)
        passes(1)
        assertEquals(listOf(true, false), told)
    }

    @Test
    fun `it ends when the screen is in front again, and says nothing later`() = runTest {
        val trip = trip()
        trip.started()
        passes(300)
        trip.ended()
        assertEquals(listOf(true, false), told)
        advanceUntilIdle()
        assertEquals(listOf(true, false), told)
    }

    @Test
    fun `the first trip's time does not end the second one`() = runTest {
        val trip = trip()
        trip.started()
        passes(1_500)
        trip.started()
        passes(1_500)
        assertEquals("three seconds after the first, one and a half after the second", listOf(true, true), told)
        passes(500)
        assertEquals(listOf(true, true, false), told)
    }
}
