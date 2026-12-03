package com.clipulse.android.ui.navigation

import androidx.lifecycle.viewModelScope
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.remote.BlockedCommit
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.OAuthCallbackResult
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.TokenStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference

/**
 * The owner of a browser round-trip's answer, against a real TokenStore. An "Activity" is a
 * scope of its own that dies with it (its lifecycle scope); the view model outlives it.
 * A recreated Activity hands nothing over (MainActivity.onCreate: shouldHandleLaunchIntent,
 * LaunchIntentPolicyTest); a second `receive` of a link here stands for any second delivery
 * of it, which must not deliver the callback twice. What the screens and the server then make
 * of a callback is in OAuthCallbackFlowTest.
 */
class OAuthCallbackViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val prefs = InMemorySharedPreferences()
    private val store = TokenStore(prefs)

    private fun success(code: String) = OAuthCallbackResult.Success(code = "$code-0123456789")

    private fun login(verifier: String) =
        TokenStore.PendingOAuthFlow("login", "github", verifier, System.currentTimeMillis())

    /** One Activity instance's lifecycle scope. */
    private fun activityScope() = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    /** Waits for everything the view model and the given Activities have started. */
    private suspend fun settle(vm: OAuthCallbackViewModel, vararg activities: CoroutineScope) {
        val jobs = vm.viewModelScope.coroutineContext.job.children.toList() +
            activities.flatMap { it.coroutineContext.job.children.toList() }
        jobs.joinAll()
    }

    @Test
    fun `a callback whose claim is still out when the Activity is recreated is delivered, exactly once`() = runBlocking<Unit> {
        withTimeout(10_000) {
            val ioThread = AtomicReference<Thread>()
            val io = Executors.newSingleThreadExecutor { work ->
                Thread(work).apply { isDaemon = true }.also(ioThread::set)
            }.asCoroutineDispatcher()
            val store = TokenStore(prefs, io)
            val generation = store.beginOAuthLogin(login("verifier-1"))
            val vm = OAuthCallbackViewModel(store)

            // The claim has started, and waits for the store's lock behind a slow commit.
            val commit = BlockedCommit(prefs) { store.recommit() }
            val first = activityScope()
            first.launch { vm.receive(success("code-1")) }
            while (ioThread.get().state != Thread.State.BLOCKED) delay(1)

            // Rotation: the first Activity is destroyed before the claim's result is back,
            // and the same link reaches the view model again.
            first.cancel()
            commit.close()
            val second = activityScope()
            second.launch { vm.receive(success("code-1")) }
            settle(vm, first, second)

            val delivered = vm.pendingCallback.value
            assertNotNull("the callback was lost with the first Activity", delivered)
            assertEquals("verifier-1", delivered!!.codeVerifier)
            assertEquals(generation, delivered.authGeneration)
            assertNull(vm.pendingNotice.value)

            // The screen takes it; a further replay delivers nothing.
            vm.consumeCallback()
            assertNull("delivered twice", vm.pendingCallback.value)
            second.launch { vm.receive(success("code-1")) }
            settle(vm, second)
            assertNull("delivered twice", vm.pendingCallback.value)
            assertNull(vm.pendingNotice.value)

            second.cancel()
            vm.viewModelScope.cancel()
            io.close()
        }
    }

    @Test
    fun `a routed callback waits for the screen across a recreation`() = runBlocking<Unit> {
        withTimeout(10_000) {
            store.beginOAuthLogin(login("verifier-1"))
            val vm = OAuthCallbackViewModel(store)
            val first = activityScope()
            first.launch { vm.receive(success("code-1")) }
            settle(vm, first)
            first.cancel() // destroyed before its screen consumed the callback

            val second = activityScope()
            second.launch { vm.receive(success("code-1")) } // the same link again
            settle(vm, second)

            assertEquals("verifier-1", vm.pendingCallback.value?.codeVerifier)
            vm.consumeCallback()
            assertNull("delivered twice", vm.pendingCallback.value)
            second.cancel()
            vm.viewModelScope.cancel()
        }
    }

    /**
     * An older flow's link delivered again (through onNewIntent, a relaunch from Recents, a
     * recreation) after the user started another sign-in: it is dropped, and the newer flow's
     * own callback still completes.
     */
    @Test
    fun `an older flow's link delivered again is dropped and the newer flow still completes`() = runBlocking<Unit> {
        withTimeout(10_000) {
            val vm = OAuthCallbackViewModel(store)
            val activity = activityScope()
            // Flow 1: its link is routed, and the screen takes the callback.
            store.beginOAuthLogin(login("verifier-1"))
            activity.launch { vm.receive(success("code-1")) }
            settle(vm, activity)
            assertEquals("verifier-1", vm.pendingCallback.value?.codeVerifier)
            vm.consumeCallback()

            // Flow 2 starts; the browser is open.
            val generation2 = store.beginOAuthLogin(login("verifier-2"))

            // Flow 1's link arrives again: nothing is delivered, nothing is shown, and flow 2's
            // record is still there.
            activity.launch { vm.receive(success("code-1")) }
            settle(vm, activity)
            assertNull(vm.pendingCallback.value)
            assertNull("no notice for another flow's link", vm.pendingNotice.value)
            assertEquals("verifier-2", store.peekPendingOAuthFlow()?.codeVerifier)

            // Flow 2's real callback completes it.
            activity.launch { vm.receive(success("code-2")) }
            settle(vm, activity)
            val delivered = vm.pendingCallback.value
            assertEquals("verifier-2", delivered?.codeVerifier)
            assertEquals(generation2, delivered?.authGeneration)
            assertNull(vm.pendingNotice.value)

            activity.cancel()
            vm.viewModelScope.cancel()
        }
    }

    /** Only the server can say which of the two is the flow's own, so neither may displace the other. */
    @Test
    fun `two callbacks that arrive before the screen takes one are both delivered, in order`() = runBlocking<Unit> {
        withTimeout(10_000) {
            val vm = OAuthCallbackViewModel(store)
            val activity = activityScope()
            store.beginOAuthLogin(login("verifier-2"))
            for (code in listOf("code-2", "code-1")) {
                activity.launch { vm.receive(success(code)) }
                settle(vm, activity)
            }

            val delivered = generateSequence { vm.pendingCallback.value?.also { vm.consumeCallback() } }
                .map { it.code to it.codeVerifier }
                .toList()

            assertEquals(
                listOf("code-2-0123456789" to "verifier-2", "code-1-0123456789" to "verifier-2"),
                delivered,
            )
            activity.cancel()
            vm.viewModelScope.cancel()
        }
    }

    @Test
    fun `a newer flow's callback does not wait for an older flow's that no screen took`() = runBlocking<Unit> {
        withTimeout(10_000) {
            val vm = OAuthCallbackViewModel(store)
            val activity = activityScope()
            store.beginOAuthLogin(login("verifier-1"))
            for (code in listOf("code-1", "code-0")) {
                activity.launch { vm.receive(success(code)) }
                settle(vm, activity)
            }
            store.beginOAuthLogin(login("verifier-2"))
            activity.launch { vm.receive(success("code-2")) }
            settle(vm, activity)

            assertEquals("verifier-2", vm.pendingCallback.value?.codeVerifier)
            vm.consumeCallback()
            assertNull("flow 1's callbacks are gone", vm.pendingCallback.value)
            activity.cancel()
            vm.viewModelScope.cancel()
        }
    }

    /** A cancel has no code: it is reported for the pending flow's kind, which stays in place. */
    @Test
    fun `a cancel is reported without taking the pending flow`() = runBlocking<Unit> {
        withTimeout(10_000) {
            val vm = OAuthCallbackViewModel(store)
            val activity = activityScope()
            store.beginOAuthLogin(login("verifier-2"))

            activity.launch { vm.receive(OAuthCallbackResult.Cancelled) }
            settle(vm, activity)
            assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, vm.pendingNotice.value?.reason)
            assertEquals("login", vm.pendingNotice.value?.kind)
            assertEquals("verifier-2", store.peekPendingOAuthFlow()?.codeVerifier)
            vm.consumeNotice()

            // Had that cancel been a stale one, the flow's real callback still completes it.
            activity.launch { vm.receive(success("code-2")) }
            settle(vm, activity)
            assertEquals("verifier-2", vm.pendingCallback.value?.codeVerifier)

            activity.cancel()
            vm.viewModelScope.cancel()
        }
    }
}
