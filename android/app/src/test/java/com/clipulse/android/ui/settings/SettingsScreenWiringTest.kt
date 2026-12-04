package com.clipulse.android.ui.settings

import com.clipulse.android.MainActivityDeepLinkWiringTest.Companion.stripComments
import com.clipulse.android.repoFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * WIRING check, reading SettingsScreen's source as text (a Composable cannot run in a JVM unit
 * test here). OAuthCallbackFlowTest covers what the view model does with a link that brought no
 * code back; this covers that the screen hands it over, shows it and drops it when it goes away.
 */
class SettingsScreenWiringTest {

    private val source =
        stripComments(repoFile("src/main/java/com/clipulse/android/ui/settings/SettingsScreen.kt").readText())
            .replace(Regex("""\s+"""), " ")

    @Test
    fun `a link that brought no code reaches the view model, is shown, and goes with the screen but not with a rotation`() {
        assertTrue(source.contains("viewModel.linkTripEnded(notice.reason) (context as? MainActivity)?.consumePendingNotice()"))
        assertTrue(source.contains("state.linkNotice?.let { reason -> Text( stringResource( when (reason) {"))
        // Once, and only here: leaving for another tab keeps the view model, and so does a rotation.
        assertTrue(
            source.contains(
                "DisposableEffect(viewModel) { onDispose { " +
                    "if ((context as? MainActivity)?.isChangingConfigurations != true) viewModel.forgetLinkNotice() } }",
            ),
        )
        assertEquals(1, Regex("forgetLinkNotice").findAll(source).count())
    }

    @Test
    fun `the rows wait while the browser opens, and a phone without one gets a message`() {
        assertTrue(source.contains("isBusy = state.isLinkingIdentity || state.browserOpening,"))
        assertTrue(source.contains("LifecycleResumeEffect(viewModel) { viewModel.screenResumed() onPauseOrDispose { } }"))
        assertTrue(
            source.contains(
                "try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } catch (_: Exception) { " +
                    "viewModel.screenResumed() viewModel.linkTripEnded(OAuthDeepLinkNoticeReason.FAILED) }",
            ),
        )
    }
}
