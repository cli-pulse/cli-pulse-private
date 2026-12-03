package com.clipulse.android.ui.login

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.model.AuthResponse
import com.clipulse.android.data.model.UserDTO
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.session.SessionLifecycle
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.NoCredentialException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.runCurrent
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LoginViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>(relaxed = true)
    private val tokenStore = mockk<TokenStore>(relaxed = true)
    private val lifecycle = mockk<SessionLifecycle>(relaxed = true)

    private fun vm(store: TokenStore = tokenStore, lc: SessionLifecycle = lifecycle) = LoginViewModel(supabase, store, lc)

    private fun auth(sessionId: String) = AuthResponse(
        access_token = "test-token",
        refresh_token = "test-refresh",
        user = UserDTO(id = "user-1", name = "Test User", email = "user-1@example.test"),
        paired = true,
        sessionId = sessionId,
    )

    @Test
    fun `initial state is the empty form`() = runTest {
        val vm = vm()
        assertNull(vm.state.value.completedSessionId)
        assertFalse(vm.state.value.isLoading)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `signInWithGoogle completes with the session it installed`() = runTest {
        coEvery { supabase.signInWithGoogle("id-token", "Test User", "user-1@example.test") } returns auth("session-G")
        val vm = vm()

        vm.signInWithGoogle("id-token", "Test User", "user-1@example.test")

        assertEquals("session-G", vm.state.value.completedSessionId)
        assertFalse(vm.state.value.isLoading)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `signInWithGoogle failure sets error`() = runTest {
        coEvery { supabase.signInWithGoogle(any(), any(), any()) } throws RuntimeException("invalid token")
        val vm = vm()

        vm.signInWithGoogle("bad-token", null, null)

        assertNull(vm.state.value.completedSessionId)
        assertEquals(UiError.Unknown("invalid token"), vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `sendOTP success shows OTP input`() = runTest {
        coEvery { supabase.sendOTP("user-2@example.test") } returns Unit
        val vm = vm()

        vm.sendOTP("user-2@example.test")

        assertTrue(vm.state.value.showOtpInput)
        assertEquals("user-2@example.test", vm.state.value.otpEmail)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `sendOTP failure sets error`() = runTest {
        coEvery { supabase.sendOTP(any()) } throws RuntimeException("rate limited")
        val vm = vm()

        vm.sendOTP("user-2@example.test")

        assertFalse(vm.state.value.showOtpInput)
        assertEquals(UiError.Unknown("rate limited"), vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `verifyOTP completes with its session`() = runTest {
        coEvery { supabase.sendOTP(any()) } returns Unit
        coEvery { supabase.verifyOTP("user-2@example.test", "123456") } returns auth("session-O")
        val vm = vm()

        vm.sendOTP("user-2@example.test")
        vm.verifyOTP("123456")

        assertEquals("session-O", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `resetOtp goes back from the code form to the email form`() = runTest {
        coEvery { supabase.sendOTP(any()) } returns Unit
        coEvery { supabase.verifyOTP(any(), any()) } throws ApiError.Http(403, """{"error_code":"otp_expired"}""")
        val vm = vm()

        vm.sendOTP("user-2@exmaple.test")
        vm.verifyOTP("123456")
        assertTrue(vm.state.value.showOtpInput)
        assertEquals(UiError.CodeInvalidOrExpired, vm.state.value.error)

        vm.resetOtp()

        assertFalse(vm.state.value.showOtpInput)
        assertEquals("", vm.state.value.otpEmail)
        assertNull(vm.state.value.error)
        assertNull(vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `after resetOtp a code goes to the address sent next, not the mistyped one`() = runTest {
        coEvery { supabase.sendOTP(any()) } returns Unit
        coEvery { supabase.verifyOTP("user-2@example.test", "123456") } returns auth("session-O2")
        val vm = vm()

        vm.sendOTP("user-2@exmaple.test")
        vm.resetOtp()
        vm.sendOTP("user-2@example.test")
        vm.verifyOTP("123456")

        assertEquals("session-O2", vm.state.value.completedSessionId)
        coVerify(exactly = 0) { supabase.verifyOTP("user-2@exmaple.test", any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a code request answered after going back does not reopen the code form`() = runTest {
        val answer = CompletableDeferred<Unit>()
        coEvery { supabase.sendOTP(any()) } coAnswers { answer.await() }
        val vm = vm()

        vm.sendOTP("user-2@exmaple.test")   // still out
        vm.resetOtp()
        answer.complete(Unit)

        assertFalse(vm.state.value.showOtpInput)
        assertEquals("", vm.state.value.otpEmail)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a code request that fails after going back shows nothing`() = runTest {
        val answer = CompletableDeferred<Unit>()
        coEvery { supabase.sendOTP(any()) } coAnswers { answer.await() }
        val vm = vm()

        vm.sendOTP("user-2@exmaple.test")
        vm.resetOtp()
        answer.completeExceptionally(java.io.IOException("offline"))

        assertNull(vm.state.value.error)
        assertFalse(vm.state.value.showOtpInput)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a code request answered after a browser sign-in started leaves that sign-in alone`() = runTest {
        val code = CompletableDeferred<Unit>()
        val exchange = CompletableDeferred<String>()
        coEvery { supabase.sendOTP(any()) } coAnswers { code.await() }
        coEvery { supabase.exchangeOAuthCode(any(), any(), any()) } coAnswers { exchange.await() }
        every { tokenStore.authGeneration } returns 7L
        val vm = vm()

        vm.sendOTP("user-2@example.test")                 // still out
        vm.exchangeOAuthCode("code-1", "verifier-1", 7L)   // a browser sign-in's callback arrives
        code.complete(Unit)

        assertFalse("the late answer does not open the code form", vm.state.value.showOtpInput)
        assertTrue("the sign-in keeps its spinner", vm.state.value.isLoading)
        exchange.complete("session-X")
        assertEquals("session-X", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a code request that fails after demo mode started shows nothing`() = runTest {
        val code = CompletableDeferred<Unit>()
        coEvery { supabase.sendOTP(any()) } coAnswers { code.await() }
        val vm = vm()

        vm.sendOTP("user-2@example.test")
        vm.enterDemoMode()
        code.completeExceptionally(java.io.IOException("offline"))

        assertNull(vm.state.value.error)
        assertFalse(vm.state.value.showOtpInput)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a Google sign-in that fails on the device shows an error`() = runTest {
        val vm = vm()

        val lookup = vm.googleLookupStarted()
        val failed = vm.googleSignInFailed(lookup, NoCredentialException("no credentials available"))

        assertTrue(failed)
        assertFalse(vm.state.value.isLoading)
        assertEquals(UiError.Unknown("no credentials available"), vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `cancelling the Google account picker shows nothing`() = runTest {
        val vm = vm()
        val before = vm.state.value

        val lookup = vm.googleLookupStarted()
        val failed = vm.googleSignInFailed(lookup, GetCredentialCancellationException("user cancelled"))

        assertFalse(failed)
        assertEquals(before, vm.state.value)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a Google lookup that fails after a newer code request leaves that request alone`() = runTest {
        val answer = CompletableDeferred<Unit>()
        coEvery { supabase.sendOTP(any()) } coAnswers { answer.await() }
        val vm = vm()

        val lookup = vm.googleLookupStarted()
        vm.sendOTP("user-2@example.test")   // newer, still out
        val failed = vm.googleSignInFailed(lookup, NoCredentialException("no credentials available"))

        assertTrue("still a failure to log", failed)
        assertTrue("the newer request keeps its spinner", vm.state.value.isLoading)
        assertNull("and gets no old error", vm.state.value.error)
        answer.complete(Unit)
        assertTrue(vm.state.value.showOtpInput)
        assertNull(vm.state.value.error)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a Google lookup that fails after a newer password sign-in leaves that sign-in alone`() = runTest {
        val answer = CompletableDeferred<AuthResponse>()
        coEvery { supabase.signInWithPassword(any(), any()) } coAnswers { answer.await() }
        val vm = vm()

        val lookup = vm.googleLookupStarted()
        vm.signInWithPassword("user-1@example.test", "pass123")
        vm.googleSignInFailed(lookup, NoCredentialException("no credentials available"))

        assertTrue(vm.state.value.isLoading)
        assertNull(vm.state.value.error)
        answer.complete(auth("session-P2"))
        assertEquals("session-P2", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `signInWithPassword completes with its session`() = runTest {
        coEvery { supabase.signInWithPassword("user-1@example.test", "pass123") } returns auth("session-P")
        val vm = vm()

        vm.signInWithPassword("user-1@example.test", "pass123")

        assertEquals("session-P", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an OAuth exchange completes with its session, under the generation its flow started with`() = runTest {
        coEvery { supabase.exchangeOAuthCode("code-1", "verifier-1", 7L) } returns "session-X"
        every { tokenStore.authGeneration } returns 7L
        val vm = vm()

        vm.exchangeOAuthCode("code-1", "verifier-1", 7L)

        assertEquals("session-X", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a sign-in a newer one overtook is not an error`() = runTest {
        coEvery { supabase.signInWithPassword(any(), any()) } throws ApiError.SessionSuperseded
        val vm = vm()

        vm.signInWithPassword("user-1@example.test", "pass123")

        assertNull(vm.state.value.error)
        assertNull(vm.state.value.completedSessionId)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an older attempt that answers last changes nothing`() = runTest {
        val olderAnswer = CompletableDeferred<AuthResponse>()
        coEvery { supabase.signInWithGoogle(any(), any(), any()) } coAnswers { olderAnswer.await() }
        coEvery { supabase.signInWithPassword(any(), any()) } returns auth("session-new")
        val vm = vm()

        vm.signInWithGoogle("id-token", null, null) // older, still out
        vm.signInWithPassword("user-1@example.test", "pass123") // newer, answers first
        assertEquals("session-new", vm.state.value.completedSessionId)

        olderAnswer.complete(auth("session-old"))
        assertEquals("session-new", vm.state.value.completedSessionId)

        vm.viewModelScope.cancel()
    }

    @Test
    fun `an older attempt's failure does not cover the newer result`() = runTest {
        val olderAnswer = CompletableDeferred<AuthResponse>()
        coEvery { supabase.signInWithGoogle(any(), any(), any()) } coAnswers { olderAnswer.await() }
        coEvery { supabase.signInWithPassword(any(), any()) } returns auth("session-new")
        val vm = vm()

        vm.signInWithGoogle("id-token", null, null)
        vm.signInWithPassword("user-1@example.test", "pass123")
        olderAnswer.completeExceptionally(RuntimeException("late failure"))

        assertNull(vm.state.value.error)
        assertEquals("session-new", vm.state.value.completedSessionId)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `demo mode completes with its own synthetic session`() = runTest {
        val store = TokenStore(InMemorySharedPreferences())
        val realLifecycle = SessionLifecycle(
            store,
            FakeCacheDao(),
            CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            Dispatchers.Unconfined,
        )
        val vm = vm(store, realLifecycle)

        vm.enterDemoMode()

        val id = vm.state.value.completedSessionId
        assertNotNull(id)
        assertTrue(id!!.startsWith(TokenStore.DEMO_ID_PREFIX))
        assertEquals(id, store.sessionId)
        assertTrue(store.isDemoMode)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the sign-in screen never ends a session`() = runTest {
        coEvery { supabase.signInWithPassword(any(), any()) } throws ApiError.TokenExpired
        val vm = vm()

        vm.signInWithPassword("user-1@example.test", "pass123")

        verify(exactly = 0) { tokenStore.endIfCurrent(any(), any()) }
        verify(exactly = 0) { tokenStore.endCurrent(any()) }
        coVerify(exactly = 0) { lifecycle.endIfCurrent(any(), any()) }
        coVerify(exactly = 0) { lifecycle.endCurrent(any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `how a browser sign-in ended is shown until the form does something else`() = runTest {
        coEvery { supabase.signInWithPassword(any(), any()) } throws ApiError.Http(500, "")
        val vm = vm()
        val next = mapOf(
            "a sign-in" to { vm.signInWithPassword("user-1@example.test", "pass123") },
            "a code request" to { vm.sendOTP("user-1@example.test") },
            "going back" to { vm.resetOtp() },
            "a Google failure" to { vm.googleSignInFailed(vm.googleLookupStarted(), RuntimeException("x")); Unit },
        )
        for ((what, action) in next) {
            vm.browserSignInEnded(OAuthDeepLinkNoticeReason.CANCELLED)
            assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, vm.state.value.browserNotice)
            action()
            assertNull(what, vm.state.value.browserNotice)
        }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an overtaken browser sign-in's callback changes nothing on the form`() = runTest {
        val check = CompletableDeferred<AuthResponse>()
        coEvery { supabase.signInWithPassword(any(), any()) } coAnswers { check.await() }
        every { tokenStore.authGeneration } returns 8L
        val vm = vm()
        vm.signInWithPassword("user-1@example.test", "wrong")
        val waiting = vm.state.value
        assertTrue(waiting.isLoading)

        vm.exchangeOAuthCode("code-1", "verifier-1", 7L)
        vm.exchangeOAuthCode("code-1", "verifier-1", null) // saved by 1.62, without one

        assertEquals(waiting, vm.state.value)
        coVerify(exactly = 0) { supabase.exchangeOAuthCode(any(), any(), any()) }
        check.completeExceptionally(ApiError.Http(400, """{"error_code":"invalid_credentials"}"""))
        assertEquals("its failure is shown", UiError.InvalidCredentials, vm.state.value.error)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a browser sign-in takes the form's last message away, and its own end replaces one`() = runTest {
        coEvery { supabase.signInWithPassword(any(), any()) } throws ApiError.Http(400, """{"error_code":"invalid_credentials"}""")
        every { supabase.oauthAuthorizeUrl("github") } returns ("https://example.test/authorize" to "verifier-1")
        val vm = vm()
        fun shown() = vm.state.value.error to vm.state.value.browserNotice

        vm.signInWithPassword("user-1@example.test", "wrong")
        assertEquals(UiError.InvalidCredentials to null, shown())
        vm.startOAuthLogin("github") {}
        assertEquals("a wrong password, gone when GitHub opens", null to null, shown())

        vm.browserSignInEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        vm.startOAuthLogin("github") {}
        assertEquals("an earlier cancel too", null to null, shown())

        // Something failed while the browser was open.
        vm.signInWithPassword("user-1@example.test", "wrong")
        vm.browserSignInEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        assertEquals("only the cancel", null to OAuthDeepLinkNoticeReason.CANCELLED, shown())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failure replaces a cancel that came while it was out`() = runTest {
        val exchange = CompletableDeferred<String>()
        val code = CompletableDeferred<Unit>()
        coEvery { supabase.exchangeOAuthCode(any(), any(), any()) } coAnswers { exchange.await() }
        coEvery { supabase.sendOTP(any()) } coAnswers { code.await() }
        every { tokenStore.authGeneration } returns 7L
        val vm = vm()

        val failures = listOf(
            Triple("a sign-in", { vm.exchangeOAuthCode("code-1", "verifier-1", 7L) }, { exchange.completeExceptionally(java.io.IOException("offline")) }),
            Triple("a code request", { vm.sendOTP("user-1@example.test") }, { code.completeExceptionally(java.io.IOException("offline")) }),
        )
        for ((what, start, fail) in failures) {
            start()
            vm.browserSignInEnded(OAuthDeepLinkNoticeReason.CANCELLED) // an older tab's
            fail()
            assertEquals(what, UiError.Offline, vm.state.value.error)
            assertNull(what, vm.state.value.browserNotice)
        }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a browser sign-in starts a new generation saved with its flow`() = runTest {
        val vm = vm()
        every { supabase.oauthAuthorizeUrl("github") } returns ("https://example.test/authorize" to "verifier-1")

        val opened = mutableListOf<String>()

        vm.startOAuthLogin("github") { opened += it }

        coVerify(exactly = 1) { tokenStore.beginOAuthLogin(match { it.kind == "login" && it.codeVerifier == "verifier-1" }) }
        coVerify(exactly = 0) { tokenStore.savePendingOAuthFlow(any()) }
        assertEquals(listOf("https://example.test/authorize"), opened)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a second tap while a browser sign-in is starting starts nothing`() = runTest {
        val vm = vm()
        every { supabase.oauthAuthorizeUrl("github") } returns ("https://example.test/authorize" to "verifier-1")
        val saving = CompletableDeferred<Unit>()
        coEvery { tokenStore.beginOAuthLogin(any()) } coAnswers {
            saving.await()
            1L
        }
        val opened = mutableListOf<String>()

        val first = launch { vm.startOAuthLogin("github") { opened += it } }
        runCurrent() // the first tap is saving its flow
        val second = launch { vm.startOAuthLogin("github") { opened += it } }
        runCurrent()
        saving.complete(Unit)
        first.join()
        second.join()

        assertEquals("one browser tab", 1, opened.size)
        coVerify(exactly = 1) { tokenStore.beginOAuthLogin(any()) }

        // Once it has opened, a new tap starts a new flow.
        vm.startOAuthLogin("github") { opened += it }
        assertEquals(2, opened.size)
        vm.viewModelScope.cancel()
    }
}
