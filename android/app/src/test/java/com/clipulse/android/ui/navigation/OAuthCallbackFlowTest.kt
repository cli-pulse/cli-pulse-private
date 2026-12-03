package com.clipulse.android.ui.navigation

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.OAUTH_REDIRECT_TO
import com.clipulse.android.data.remote.OAuthCallbackParser
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.ui.login.LoginViewModel
import com.clipulse.android.ui.settings.SettingsViewModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Browser round trips from the tap to the session, with the real store, client and view
 * models, against a server that treats codes as Supabase Auth does (supabase/auth
 * `internal/api/token.go` PKCE, `verify.go` prepPKCERedirectURL): its redirect carries the
 * code and nothing else; a code is exchanged only with the verifier its flow was started with;
 * a wrong verifier is refused (400 `bad_code_verifier`) and leaves the code as it was; an
 * exchanged code is gone (404 `flow_state_not_found`).
 */
class OAuthCallbackFlowTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val server = MockWebServer()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    private val prefs = InMemorySharedPreferences()
    private val apps = mutableListOf<App>()

    // ── the server ──────────────────────────────────────

    private class Flow(val challenge: String, val user: String) {
        @Volatile
        var exchanged = false
    }

    /** An exchange kept waiting at the server. */
    private class Held {
        val arrived = CountDownLatch(1)
        val release = CountDownLatch(1)
    }

    private val flows = ConcurrentHashMap<String, Flow>()
    private val held = ConcurrentHashMap<String, Held>()
    private val failing: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** The codes the app sent to be exchanged, in order. */
    private val exchanges = CopyOnWriteArrayList<String>()
    private val linkRequests = CopyOnWriteArrayList<HttpUrl>()

    private fun json(code: Int, body: String) =
        MockResponse().setResponseCode(code).setHeader("Content-Type", "application/json").setBody(body)

    private fun gotrue(code: Int, errorCode: String) = json(code, """{"code":$code,"error_code":"$errorCode","msg":"x"}""")

    private fun s256(verifier: String): String = Base64.getUrlEncoder().withoutPadding()
        .encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()))

    /** Keeps the exchange of [code] (or the check of an email code) at the server until released. */
    private fun hold(code: String) = Held().also { held[code] = it }

    private fun waitIfHeld(code: String) {
        val exchange = held[code] ?: return
        exchange.arrived.countDown()
        exchange.release.await(10, TimeUnit.SECONDS)
    }

    private fun exchange(request: RecordedRequest): MockResponse {
        val body = JSONObject(request.body.readUtf8())
        val code = body.getString("auth_code")
        exchanges += code
        waitIfHeld(code)
        if (code in failing) return gotrue(500, "unexpected_failure")
        val flow = flows[code]?.takeIf { !it.exchanged } ?: return gotrue(404, "flow_state_not_found")
        if (s256(body.getString("code_verifier")) != flow.challenge) return gotrue(400, "bad_code_verifier")
        flow.exchanged = true
        return session(flow.user)
    }

    private fun session(user: String) =
        json(200, """{"access_token":"access-$user","refresh_token":"refresh-$user","user":{"id":"$user"}}""")

    /** The user finishes as [user] in the tab that [url] opened: the code the redirect carries. */
    private fun finishInBrowser(url: String, user: String): String {
        val code = UUID.randomUUID().toString()
        flows[code] = Flow(url.toHttpUrl().queryParameter("code_challenge")!!, user)
        return code
    }

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.requestUrl!!
                return when (url.encodedPath) {
                    "/auth/v1/token" -> exchange(request)
                    "/auth/v1/verify" -> {
                        waitIfHeld(JSONObject(request.body.readUtf8()).getString("token"))
                        session("user-C")
                    }
                    "/auth/v1/user/identities/authorize" -> {
                        linkRequests += url
                        val provider = "https://provider.example.test/?code_challenge=${url.queryParameter("code_challenge")}"
                        json(200, """{"url":"$provider"}""")
                    }
                    "/auth/v1/user" -> json(200, """{"id":"user-A","identities":[{"identity_id":"identity-1","provider":"github"}]}""")
                    else -> json(200, "[]")
                }
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        held.values.forEach { it.release.countDown() }
        apps.forEach { it.close() }
        server.shutdown()
        scope.cancel()
    }

    // ── the app ─────────────────────────────────────────

    /** One process of the app: only [prefs] outlives it. */
    private inner class App(prefs: InMemorySharedPreferences) {
        val store = TokenStore(prefs)
        val lifecycle = SessionLifecycle(store, FakeCacheDao(), scope, Dispatchers.Unconfined)
        val client = SupabaseClient(
            store,
            lifecycle,
            server.url("/").toString().trimEnd('/'),
            "anon-key-for-tests",
            OkHttpClient.Builder().retryOnConnectionFailure(false),
        )
        val callbacks = OAuthCallbackViewModel(store)
        val login = LoginViewModel(client, store, lifecycle)
        lateinit var settings: SettingsViewModel

        /** The codes a screen was handed, in order. */
        val taken = mutableListOf<String>()

        init {
            apps += this
        }

        /** Signs in [user] without a browser and opens Settings. */
        suspend fun signIn(user: String): String {
            val id = lifecycle.install("access-$user", "refresh-$user", user, attempt = store.beginAuthAttempt())!!
            settings = SettingsViewModel(client, store, lifecycle, scope)
            settle()
            return id
        }

        /** "Sign in with GitHub": the URL the browser opens. */
        suspend fun startLogin(): String {
            var opened: String? = null
            login.startOAuthLogin("github") { opened = it }
            return opened!!
        }

        /** Linking GitHub in Settings: the URL the browser opens. */
        suspend fun startLink(): String = settings.startLinkIdentity("github")!!

        /** The callback reaches the app, and the screen of its kind does what it does with one. */
        suspend fun receive(code: String, query: String = "code=$code") {
            callbacks.receive(OAuthCallbackParser.parseEncoded(query = query, fragment = null))
            join(callbacks)
            while (true) {
                val callback = callbacks.pendingCallback.value ?: return
                taken += callback.code
                when (callback.kind) {
                    "login" -> login.exchangeOAuthCode(callback.code, callback.codeVerifier, callback.authGeneration)
                    "link" -> settings.completeLinkIdentity(callback.code, callback.codeVerifier, callback.sessionId)
                }
                callbacks.consumeCallback()
            }
        }

        private suspend fun join(vm: ViewModel) = vm.viewModelScope.coroutineContext.job.children.toList().joinAll()

        suspend fun settle() {
            join(login)
            if (::settings.isInitialized) join(settings)
        }

        /** [receive], and everything it starts. */
        suspend fun deliver(code: String, query: String = "code=$code") {
            receive(code, query)
            settle()
        }

        fun close() {
            listOfNotNull(callbacks, login, if (::settings.isInitialized) settings else null).forEach { it.viewModelScope.cancel() }
        }

        fun assertSignedIn(user: String) {
            assertEquals(user, store.snapshot()?.userId)
            assertEquals("the sign-in form completes with it", store.sessionId, login.state.value.completedSessionId)
            assertFalse(login.state.value.isLoading)
            assertNull("the flow is finished", store.loadPendingOAuthFlow())
        }

        fun assertLinked(sessionId: String, user: String) {
            assertEquals(sessionId, store.sessionId)
            assertEquals("access-$user", store.snapshot()?.accessToken)
            assertEquals(listOf("github"), settings.state.value.linkedIdentities.map { it.provider })
            assertFalse(settings.state.value.isLinkingIdentity)
            assertNull(settings.state.value.linkIdentityError)
            assertNull("the flow is finished", store.loadPendingOAuthFlow())
        }
    }

    private fun flowTest(block: suspend () -> Unit) = runBlocking<Unit> { withTimeout(20_000) { block() } }

    // ── the two authorize URLs ──────────────────────────

    @Test
    fun `neither authorize URL carries a state`() = flowTest {
        val app = App(prefs)
        val login = app.startLogin().toHttpUrl()
        assertEquals("/auth/v1/authorize", login.encodedPath)
        assertEquals(
            setOf("provider", "redirect_to", "code_challenge", "code_challenge_method"),
            login.queryParameterNames,
        )
        app.signIn("user-A")
        app.startLink()
        val link = linkRequests.single()
        assertEquals(
            setOf("provider", "redirect_to", "code_challenge", "code_challenge_method", "skip_http_redirect"),
            link.queryParameterNames,
        )
        for (url in listOf(login, link)) {
            // The allow list at the server is exact: nothing is added to the address either.
            assertEquals(OAUTH_REDIRECT_TO, url.queryParameter("redirect_to"))
            assertEquals("S256", url.queryParameter("code_challenge_method"))
        }
    }

    @Test
    fun `the saved verifier is the one the authorize URL was made from`() = flowTest {
        val app = App(prefs)
        val login = app.startLogin().toHttpUrl()
        assertEquals(s256(app.store.loadPendingOAuthFlow()!!.codeVerifier), login.queryParameter("code_challenge"))
        app.signIn("user-A")
        app.startLink()
        assertEquals(s256(app.store.loadPendingOAuthFlow()!!.codeVerifier), linkRequests.single().queryParameter("code_challenge"))
    }

    // ── one flow ────────────────────────────────────────

    @Test
    fun `a code without a state signs in`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")

        app.deliver(code)

        app.assertSignedIn("user-B")
        assertEquals(listOf(code), exchanges)
    }

    @Test
    fun `a code without a state links, and the session stays the one it was`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val code = finishInBrowser(app.startLink(), "user-A-linked")

        app.deliver(code)

        app.assertLinked(a, "user-A-linked")
        assertEquals(listOf(code), exchanges)
    }

    @Test
    fun `a sign-in survives the process that left for the browser`() = flowTest {
        val url = App(prefs).startLogin()
        prefs.flushApplies()
        val app = App(prefs.restart())

        app.deliver(finishInBrowser(url, "user-B"))

        app.assertSignedIn("user-B")
    }

    // ── an older flow's callback ────────────────────────

    @Test
    fun `an older sign-in's callback first, the newer one's second`() = flowTest {
        val app = App(prefs)
        val older = finishInBrowser(app.startLogin(), "user-old")
        val newer = finishInBrowser(app.startLogin(), "user-new")

        app.deliver(older)
        assertNull("the server refused it", app.store.snapshot())
        assertFalse("the form is back", app.login.state.value.isLoading)
        assertNotNull("and says so", app.login.state.value.error)

        app.deliver(newer)
        app.assertSignedIn("user-new")
        assertNull(app.login.state.value.error)
        assertEquals(listOf(older, newer), exchanges)
    }

    @Test
    fun `the newer sign-in's callback first, the older one's second`() = flowTest {
        val app = App(prefs)
        val older = finishInBrowser(app.startLogin(), "user-old")
        val newer = finishInBrowser(app.startLogin(), "user-new")

        app.deliver(newer)
        app.assertSignedIn("user-new")

        app.deliver(older)
        app.assertSignedIn("user-new")
        assertNull(app.login.state.value.error)
        assertEquals("the older code is not even tried", listOf(newer), exchanges)
    }

    @Test
    fun `an older sign-in's callback that arrives while the newer one's exchange is out`() = flowTest {
        val app = App(prefs)
        val older = finishInBrowser(app.startLogin(), "user-old")
        val newer = finishInBrowser(app.startLogin(), "user-new")
        val exchange = hold(newer)

        app.receive(newer)
        assertTrue(exchange.arrived.await(5, TimeUnit.SECONDS))
        app.receive(older)
        app.login.state.first { it.error != null } // refused
        exchange.release.countDown()
        app.settle()

        // Not only installed: the form that started a second attempt still completes with it.
        app.assertSignedIn("user-new")
    }

    @Test
    fun `the newer sign-in's callback that arrives while an older one's exchange is out`() = flowTest {
        val app = App(prefs)
        val older = finishInBrowser(app.startLogin(), "user-old")
        val newer = finishInBrowser(app.startLogin(), "user-new")
        val exchange = hold(older)

        app.receive(older)
        assertTrue(exchange.arrived.await(5, TimeUnit.SECONDS))
        app.receive(newer)
        app.login.state.first { it.completedSessionId != null }
        exchange.release.countDown()
        app.settle()

        app.assertSignedIn("user-new")
        assertNull("the older refusal shows nothing over it", app.login.state.value.error)
    }

    @Test
    fun `an older link's callback first, the newer one's second`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink(), "user-old")
        val newer = finishInBrowser(app.startLink(), "user-new")

        app.deliver(older)
        assertEquals("access-user-A", app.store.snapshot()?.accessToken)
        assertNotNull(app.settings.state.value.linkIdentityError)

        app.deliver(newer)
        app.assertLinked(a, "user-new")
        assertEquals(listOf(older, newer), exchanges)
    }

    @Test
    fun `the newer link's callback first, the older one's second`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink(), "user-old")
        val newer = finishInBrowser(app.startLink(), "user-new")

        app.deliver(newer)
        app.deliver(older)

        app.assertLinked(a, "user-new")
        assertEquals("the older code is not even tried", listOf(newer), exchanges)
    }

    @Test
    fun `the newer link's callback that arrives while an older one's exchange is out`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink(), "user-old")
        val newer = finishInBrowser(app.startLink(), "user-new")
        val first = hold(older)
        val second = hold(newer)

        app.receive(older)
        assertTrue(first.arrived.await(5, TimeUnit.SECONDS))
        app.receive(newer)
        first.release.countDown()
        app.settings.state.first { it.linkIdentityError != null } // refused
        second.release.countDown()
        app.settle()

        app.assertLinked(a, "user-new")
    }

    // ── the wrong kind ──────────────────────────────────

    @Test
    fun `a sign-in's callback never links`() = flowTest {
        val app = App(prefs)
        val loginCode = finishInBrowser(app.startLogin(), "user-B")
        val a = app.signIn("user-A") // not through the browser, whose tab is still open
        app.startLink()

        app.deliver(loginCode)

        assertEquals(a, app.store.sessionId)
        assertEquals("access-user-A", app.store.snapshot()?.accessToken)
        assertFalse("the code was not used", flows[loginCode]!!.exchanged)
        assertEquals("the link is still pending", "link", app.store.loadPendingOAuthFlow()?.kind)
    }

    @Test
    fun `a link's callback never signs in`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        val linkCode = finishInBrowser(app.startLink(), "user-A")
        app.lifecycle.endCurrent(EndReason.UserSignedOut)
        val url = app.startLogin()

        app.deliver(linkCode)
        assertNull(app.store.snapshot())
        assertFalse("the code was not used", flows[linkCode]!!.exchanged)

        app.deliver(finishInBrowser(url, "user-B"))
        app.assertSignedIn("user-B")
    }

    // ── delivered twice ─────────────────────────────────

    @Test
    fun `a callback delivered twice acts once`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val exchange = hold(code)

        app.receive(code)
        assertTrue(exchange.arrived.await(5, TimeUnit.SECONDS))
        app.receive(code) // while its exchange is out
        exchange.release.countDown()
        app.settle()
        val session = app.store.sessionId
        app.deliver(code) // after it succeeded

        app.assertSignedIn("user-B")
        assertEquals(session, app.store.sessionId)
        assertEquals(listOf(code), exchanges)
    }

    @Test
    fun `a callback whose exchange failed is not tried again, and a new sign-in works`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        failing += code

        app.deliver(code)
        assertNotNull(app.login.state.value.error)
        failing -= code
        app.deliver(code)
        assertEquals(listOf(code), exchanges)
        assertNull(app.store.snapshot())

        app.deliver(finishInBrowser(app.startLogin(), "user-B"))
        app.assertSignedIn("user-B")
    }

    @Test
    fun `a callback delivered again to a later process, after it acted, does nothing`() = flowTest {
        val app = App(prefs)
        val loginCode = finishInBrowser(app.startLogin(), "user-A")
        app.deliver(loginCode)
        // Only what the sign-in itself committed is on disk.
        val afterLogin = App(prefs.restart())
        afterLogin.deliver(loginCode)
        assertEquals(app.store.sessionId, afterLogin.store.sessionId)
        assertEquals(listOf(loginCode), exchanges)

        val linking = App(prefs)
        linking.settings = SettingsViewModel(linking.client, linking.store, linking.lifecycle, scope)
        linking.settle()
        val linkCode = finishInBrowser(linking.startLink(), "user-A-linked")
        linking.deliver(linkCode)
        val afterLink = App(prefs.restart())
        afterLink.deliver(linkCode)
        assertEquals("access-user-A-linked", afterLink.store.snapshot()?.accessToken)
        assertEquals(listOf(loginCode, linkCode), exchanges)
    }

    // ── overtaken ───────────────────────────────────────

    @Test
    fun `a sign-in's callback after another sign-in does nothing`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val a = app.signIn("user-A")

        app.deliver(code)

        assertEquals(a, app.store.sessionId)
        assertEquals("user-A", app.store.snapshot()?.userId)
        assertEquals("no screen gets it", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `a sign-in's callback while another sign-in is out does nothing, and that one finishes`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val check = hold("123456")
        app.login.verifyOTP("123456")
        assertTrue(check.arrived.await(5, TimeUnit.SECONDS))

        app.receive(code)
        assertNull(app.store.snapshot())
        check.release.countDown()
        app.settle()

        app.assertSignedIn("user-C")
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `a sign-in's callback after demo mode started does nothing`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val demo = app.lifecycle.enterDemoMode()

        app.deliver(code)

        assertEquals(demo, app.store.sessionId)
        assertEquals("no screen gets it", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `a link's callback after a sign-out does nothing, nor for the next account`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        val first = finishInBrowser(app.startLink(), "user-A")
        val second = finishInBrowser(app.startLink(), "user-A")
        app.lifecycle.endCurrent(EndReason.UserSignedOut)

        app.deliver(first)
        assertNull(app.store.snapshot())

        val b = app.signIn("user-B")
        app.deliver(second)
        assertEquals(b, app.store.sessionId)
        assertEquals("access-user-B", app.store.snapshot()?.accessToken)
        assertEquals("no screen gets either", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)
    }

    // ── started by 1.63, finished after the update ──────

    /** What 1.63 wrote for a pending flow, and the code its browser trip ends with. */
    private fun savedBy163(kind: String, sessionId: String?, user: String): String {
        val verifier = "verifier-saved-by-1-63-$kind"
        val edit = prefs.edit()
            .putString("pending_oauth_kind", kind)
            .putString("pending_oauth_provider", "github")
            .putString("pending_oauth_verifier", verifier)
            .putString("pending_oauth_state", "state-of-1-63")
            .putLong("pending_oauth_created_at", System.currentTimeMillis() - 60_000)
            .putString("pending_oauth_session_id", sessionId)
        if (kind == "login") edit.putLong("pending_oauth_generation", 3L).putLong("auth_generation", 3L)
        edit.apply()
        return UUID.randomUUID().toString().also { flows[it] = Flow(s256(verifier), user) }
    }

    @Test
    fun `a sign-in started by 1_63 finishes after the update`() = flowTest {
        val code = savedBy163("login", sessionId = null, user = "user-B")
        val app = App(prefs)

        app.deliver(code)

        app.assertSignedIn("user-B")
    }

    @Test
    fun `a link started by 1_63 finishes after the update, with a state in its callback too`() = flowTest {
        val a = TokenStore(prefs).installSession("access-A", "refresh-A", "user-A")!!
        val code = savedBy163("link", sessionId = a, user = "user-A-linked")
        val app = App(prefs)
        app.settings = SettingsViewModel(app.client, app.store, app.lifecycle, scope)
        app.settle()

        app.deliver(code, query = "code=$code&state=state-of-1-63")

        app.assertLinked(a, "user-A-linked")
    }
}
