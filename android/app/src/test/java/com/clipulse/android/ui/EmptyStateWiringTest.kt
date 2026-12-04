package com.clipulse.android.ui

import com.clipulse.android.MainActivityDeepLinkWiringTest.Companion.stripComments
import com.clipulse.android.repoFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * WIRING check, reading the screens' sources as text (a Composable cannot run in a JVM unit test
 * here). The view models' tests cover when a list is empty and what the account still needs; this
 * covers that the screens draw by it. They used to go by "no rows and not loading", so offline
 * they said "No alerts. All clear!" and "No devices registered".
 */
class EmptyStateWiringTest {

    private fun source(path: String) =
        stripComments(repoFile("src/main/java/com/clipulse/android/ui/$path").readText()).replace(Regex("""\s+"""), " ")

    private val card = "SetupCard(setup, isChecking = state.isLoading, onCheckAgain = viewModel::refresh)"

    @Test
    fun `the lists call themselves empty only when that is known, and draw the card first`() {
        val screens = mapOf(
            "providers/ProvidersScreen.kt" to "providers_empty",
            "sessions/SessionsScreen.kt" to "sessions_empty",
            "alerts/AlertsScreen.kt" to "alerts_empty",
            "devices/DevicesScreen.kt" to "devices_empty_title",
        )
        for ((path, text) in screens) {
            val s = source(path)
            assertFalse("$path goes by the rows and the spinner again", s.contains("isEmpty() && !state.isLoading"))
            val item = Regex("""if \(state\.isEmpty\) \{ item(\([^)]*\))? \{ val setup = state\.setup if \(setup != null\) \{ """)
                .find(s) ?: throw AssertionError("$path: no empty item under state.isEmpty")
            val branch = s.substring(item.range.last + 1)
            assertTrue("$path: no setup card", branch.startsWith("$card } else { "))
            assertEquals("$path: the empty text is drawn elsewhere too", 1, Regex("""R\.string\.$text\b""").findAll(s).count())
            assertTrue("$path: the empty text is not in the card's else", branch.contains("R.string.$text"))
        }
    }

    @Test
    fun `a failed load shows the error where it said that all is clear`() {
        assertTrue(source("alerts/AlertsScreen.kt").contains("state.error?.let { error -> item { ErrorCard(error) } }"))
        assertTrue(
            source("usage/CostAnalysisScreen.kt").contains(
                "val error = state.error if (error != null) { ErrorCard(error) } else { Text( stringResource(R.string.cost_no_data),",
            ),
        )
    }

    @Test
    fun `made-up quotas are not listed under the card`() {
        assertTrue(source("providers/ProvidersScreen.kt").contains("if (state.setup == null) { items(state.providers,"))
    }

    @Test
    fun `devices are counted only when the list is known`() {
        assertTrue(
            source("devices/DevicesScreen.kt").contains(
                "if (state.loaded || state.devices.isNotEmpty()) { Text( pluralStringResource( R.plurals.devices_registered_count,",
            ),
        )
    }

    @Test
    fun `the overview draws the card instead of the tiles, and nothing after a failed load`() {
        val s = source("overview/OverviewScreen.kt")
        assertTrue(s.contains("val setup = state.setup if (setup != null) { if (state.loaded) $card } else if (d != null) {"))
        assertTrue("tiles outside the branch for an account with usage", s.indexOf("MetricCard( ") > s.indexOf(card))
    }
}
