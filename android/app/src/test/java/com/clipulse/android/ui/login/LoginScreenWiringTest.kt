package com.clipulse.android.ui.login

import com.clipulse.android.MainActivityDeepLinkWiringTest.Companion.stripComments
import com.clipulse.android.repoFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * WIRING check, reading LoginScreen's source as text (a Composable cannot run in a JVM unit
 * test here). LoginViewModelTest covers what resetOtp, googleSignInFailed and
 * browserSignInEnded do; this covers that the screen still calls them: a removed call would
 * bring back the dead ends, a code form with no way back, and a Google button or a browser
 * sign-in that silently does nothing. Comments are removed first,
 * so prose can neither satisfy nor break a check.
 */
class LoginScreenWiringTest {

    private val source = squeeze(stripComments(repoFile("src/main/java/com/clipulse/android/ui/login/LoginScreen.kt").readText()))

    private fun squeeze(s: String) = s.replace(Regex("""\s+"""), " ")

    @Test
    fun `system Back on the code form goes back to the email form`() {
        val handler = Regex("""BackHandler\(enabled = state\.showOtpInput && !state\.isLoading\) \{ otpCode = "" viewModel\.resetOtp\(\) \}""")
        assertEquals("one BackHandler that calls resetOtp", 1, handler.findAll(source).count())
    }

    @Test
    fun `the code form has a button back to the email form`() {
        val otpBranch = source.substringAfter("if (state.showOtpInput) {").substringBefore("} else if (showPasswordLogin) {")
        assertTrue("no code-form branch found", otpBranch.length < source.length)
        val button = Regex("""TextButton\(onClick = \{ otpCode = "" viewModel\.resetOtp\(\) \}\) \{ Text\(stringResource\(R\.string\.auth_back_to_email\)\) \}""")
        assertEquals("one back-to-email button in the code form", 1, button.findAll(otpBranch).count())
    }

    @Test
    fun `a browser sign-in that brought no code reaches the view model, and the form shows it`() {
        assertTrue(source.contains("viewModel.browserSignInEnded(notice.reason) (context as? MainActivity)?.consumePendingNotice()"))
        assertTrue(source.contains("state.browserNotice?.let { reason -> Text( stringResource( when (reason) {"))
    }

    @Test
    fun `a Google failure reaches the view model and coroutine cancellation is rethrown first`() {
        val cancel = source.indexOf("} catch (e: CancellationException) { throw e")
        val generic = source.indexOf("} catch (e: Exception) {", startIndex = maxOf(cancel, 0))
        assertTrue("coroutine cancellation is not rethrown", cancel >= 0)
        assertTrue("no generic catch after the cancellation catch", generic > cancel)
        val failed = source.indexOf("viewModel.googleSignInFailed(lookup, e)", startIndex = generic)
        assertTrue("the generic catch no longer hands the failure to the view model", failed > generic)
        val started = source.indexOf("val lookup = viewModel.googleLookupStarted() scope.launch {")
        assertTrue("the lookup is not registered before it starts", started in 0 until cancel)
        assertTrue(
            "the Credential Manager cancel must stay with the view model, not a screen catch",
            !source.contains("catch (_: GetCredentialCancellationException)"),
        )
    }
}
