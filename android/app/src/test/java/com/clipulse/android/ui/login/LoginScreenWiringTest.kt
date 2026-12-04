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

    /** Above the spinner's early return too, so it is there before any form is. */
    @Test
    fun `the screen says where the usage comes from before anyone signs in`() {
        val needsMac = source.indexOf("stringResource(R.string.auth_needs_mac)")
        assertTrue("the line is gone", needsMac > source.indexOf("stringResource(R.string.auth_tagline)"))
        assertTrue("the line is drawn on one form only", needsMac < source.indexOf("if (state.isLoading) {"))
    }

    @Test
    fun `the code form has a button back to the email form`() {
        val otpBranch = source.substringAfter("if (state.showOtpInput) {").substringBefore("} else if (showPasswordLogin) {")
        assertTrue("no code-form branch found", otpBranch.length < source.length)
        val button = Regex("""TextButton\(onClick = \{ otpCode = "" viewModel\.resetOtp\(\) \}\) \{ Text\(stringResource\(R\.string\.auth_back_to_email\)\) \}""")
        assertEquals("one back-to-email button in the code form", 1, button.findAll(otpBranch).count())
    }

    @Test
    fun `the code form resends, and drops the code typed so far`() {
        val otpBranch = source.substringAfter("if (state.showOtpInput) {").substringBefore("} else if (showPasswordLogin) {")
        val button = Regex("""TextButton\(onClick = \{ otpCode = "" viewModel\.resendOTP\(\) \}\) \{ Text\(stringResource\(R\.string\.auth_resend_code\)\) \}""")
        assertEquals("one resend button in the code form", 1, button.findAll(otpBranch).count())
        assertTrue(
            "the form does not say that the earlier code is void",
            otpBranch.contains("if (state.otpResent) R.string.auth_otp_resent_to else R.string.auth_otp_sent_to, state.otpEmail,"),
        )
    }

    @Test
    fun `the email form has the way back to a code already sent`() {
        val emailBranch = source.substringAfter("} else if (showPasswordLogin) {").substringAfter("} else {")
        assertTrue("no email-form branch found", emailBranch.contains("R.string.send_verification_code"))
        assertTrue(
            emailBranch.contains(
                "state.sentCodeEmail?.let { address -> Spacer(Modifier.height(8.dp)) " +
                    "TextButton(onClick = viewModel::openSentCode) { Text(stringResource(R.string.auth_enter_sent_code, address),",
            ),
        )
    }

    /** The saved state is kept by Android, outside the app. */
    @Test
    fun `the address outlives the process, the password and the typed code do not`() {
        assertTrue(source.contains("""var email by rememberSaveable { mutableStateOf("") }"""))
        assertTrue(source.contains("""var password by remember { mutableStateOf("") }"""))
        assertTrue(source.contains("""var otpCode by remember { mutableStateOf("") }"""))
    }

    @Test
    fun `the GitHub button waits while the browser opens, until this screen is in front again`() {
        val github = source.substringAfter("""viewModel.startOAuthLogin("github")""").substringBefore("R.string.sign_in_github")
        assertTrue(github.contains("enabled = !state.browserOpening,"))
        assertTrue(source.contains("LifecycleResumeEffect(viewModel) { viewModel.screenResumed() onPauseOrDispose { } }"))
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
