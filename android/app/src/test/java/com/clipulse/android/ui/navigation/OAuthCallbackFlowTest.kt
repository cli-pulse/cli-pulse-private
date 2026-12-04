package com.clipulse.android.ui.navigation

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.MainThreadRule
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.OAUTH_REDIRECT_TO
import com.clipulse.android.data.remote.OAuthCallbackParser
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.ui.common.UiError
import com.clipulse.android.ui.login.LoginUiState
import com.clipulse.android.ui.login.LoginViewModel
import com.clipulse.android.ui.settings.SettingsViewModel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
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
import org.junit.Assert.assertSame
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
 * exchanged code is gone (404 `flow_state_not_found`). A link's identity is added when the
 * provider comes back (`external.go`, `identity.go` linkIdentityToUser), before the code is even
 * sent to the phone; linking it again brings `identity_already_exists` and no code.
 */
class OAuthCallbackFlowTest {

    @get:Rule
    val mainThreadRule = MainThreadRule()

    private val server = MockWebServer()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    private val prefs = InMemorySharedPreferences()
    private val apps = mutableListOf<App>()

    // ── the server ──────────────────────────────────────

    private class Flow(val challenge: String, val user: String) {
        @Volatile
        var exchanged = false
    }

    /** A request kept waiting at the server until released. */
    private class Held {
        private val here = CompletableDeferred<Unit>()
        private val release = CountDownLatch(1)

        /** Returns when the request is there. */
        suspend fun arrived() = withTimeout(5_000) { here.await() }

        fun release() = release.countDown()

        /** On the server's thread. */
        fun waitHere() {
            here.complete(Unit)
            release.await(10, TimeUnit.SECONDS)
        }
    }

    private val flows = ConcurrentHashMap<String, Flow>()
    private val held = ConcurrentHashMap<String, Held>()
    private val failing: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** The codes the app sent to be exchanged, in order. */
    private val exchanges = CopyOnWriteArrayList<String>()
    private val linkRequests = CopyOnWriteArrayList<HttpUrl>()

    /** The providers linked to the account, and those another account has. */
    private val linked = CopyOnWriteArrayList(listOf("email"))
    private val linkedElsewhere: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** The account's identities cannot be read. */
    @Volatile
    private var identitiesFail = false

    private fun identities(): MockResponse {
        if (identitiesFail) return gotrue(500, "unexpected_failure")
        val rows = linked.joinToString(",") { """{"identity_id":"identity-$it","provider":"$it"}""" }
        return json(200, """{"id":"user-A","identities":[$rows]}""")
    }

    private fun json(code: Int, body: String) =
        MockResponse().setResponseCode(code).setHeader("Content-Type", "application/json").setBody(body)

    private fun gotrue(code: Int, errorCode: String) = json(code, """{"code":$code,"error_code":"$errorCode","msg":"x"}""")

    private fun s256(verifier: String): String = Base64.getUrlEncoder().withoutPadding()
        .encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()))

    /** Keeps the exchange of [code] (or the check of an email code) at the server until released. */
    private fun hold(code: String) = Held().also { held[code] = it }

    private fun waitIfHeld(code: String) = held[code]?.waitHere()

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

    /**
     * The user finishes as [user] in the tab that [url] opened: the query of the redirect. Each
     * load of a sign-in's [url] is a flow of its own at the server, with the same challenge.
     */
    private fun redirectAfter(url: String, user: String): String {
        val page = url.toHttpUrl()
        if (page.host == PROVIDER) {
            val provider = page.queryParameter("provider")!!
            if (provider in linkedElsewhere || !linked.addIfAbsent(provider)) {
                return "error=server_error&error_code=identity_already_exists&error_description=Identity+is+already+linked"
            }
        }
        val code = UUID.randomUUID().toString()
        flows[code] = Flow(page.queryParameter("code_challenge")!!, user)
        return "code=$code"
    }

    /** [redirectAfter] a trip that brings a code: the code. */
    private fun finishInBrowser(url: String, user: String): String {
        val query = redirectAfter(url, user)
        assertTrue(query, query.startsWith("code="))
        return query.removePrefix("code=")
    }

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.requestUrl!!
                return when (url.encodedPath) {
                    "/auth/v1/token" -> exchange(request)
                    "/auth/v1/verify" -> {
                        val code = JSONObject(request.body.readUtf8()).getString("token")
                        waitIfHeld(code)
                        if (code in failing) gotrue(403, "otp_expired") else session("user-C")
                    }
                    "/auth/v1/user/identities/authorize" -> {
                        linkRequests += url
                        val page = "https://$PROVIDER/?provider=${url.queryParameter("provider")}" +
                            "&code_challenge=${url.queryParameter("code_challenge")}"
                        json(200, """{"url":"$page"}""")
                    }
                    "/auth/v1/user" -> identities()
                    else -> json(200, "[]")
                }
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        held.values.forEach { it.release() }
        runBlocking { apps.forEach { it.close() } }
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
        val login = LoginViewModel(SavedStateHandle(), client, store, lifecycle)
        lateinit var settings: SettingsViewModel

        /** The codes a screen was handed, in order. */
        val taken = mutableListOf<String>()

        init {
            apps += this
        }

        /** Signs in [user] without a browser and opens Settings. */
        suspend fun signIn(user: String): String {
            val id = lifecycle.install("access-$user", "refresh-$user", user, attempt = store.beginAuthAttempt())!!
            openSettings()
            return id
        }

        suspend fun openSettings() {
            settings = SettingsViewModel(client, store, lifecycle, scope)
            settle()
        }

        /** "Sign in with GitHub": the URL the browser opens. The user is back in the app then. */
        suspend fun startLogin(): String {
            var opened: String? = null
            login.startOAuthLogin("github") { opened = it }
            login.screenResumed()
            return opened!!
        }

        /** Linking [provider] in Settings: the URL the browser opens. The user is back in the app then. */
        suspend fun startLink(provider: String = "github"): String =
            settings.startLinkIdentity(provider)!!.also { settings.screenResumed() }

        suspend fun receive(code: String) = receiveRedirect("code=$code")

        /** The callback reaches the app, and the screen of its kind does what it does with one. */
        suspend fun receiveRedirect(query: String) {
            claimRedirect(query)
            takeDelivered()
        }

        /** The callback has reached the app; no screen has taken it yet. */
        suspend fun claimRedirect(query: String) {
            callbacks.receive(OAuthCallbackParser.parseEncoded(query = query, fragment = null))
            join(callbacks)
        }

        fun takeDelivered() {
            callbacks.pendingNotice.value?.let { notice ->
                when (notice.kind) {
                    "login" -> login.browserSignInEnded(notice.reason)
                    "link" -> settings.linkTripEnded(notice.reason)
                }
                callbacks.consumeNotice()
            }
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

        private fun workOf(vm: ViewModel): List<Job> = vm.viewModelScope.coroutineContext.job.children.toList()

        /** What Settings has out now. */
        fun settingsWork(): List<Job> = workOf(settings)

        private suspend fun join(vm: ViewModel) = workOf(vm).joinAll()

        suspend fun settle() {
            join(login)
            if (::settings.isInitialized) join(settings)
        }

        /** [receive], and everything it starts. */
        suspend fun deliver(code: String) = deliverRedirect("code=$code")

        suspend fun deliverRedirect(query: String) {
            receiveRedirect(query)
            settle()
        }

        /** The providers Settings shows as linked. */
        fun shownLinked(): List<String> = settings.state.value.linkedIdentities.map { it.provider }

        suspend fun close() {
            listOfNotNull(callbacks, login, if (::settings.isInitialized) settings else null)
                .forEach { it.viewModelScope.coroutineContext.job.cancelAndJoin() }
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
            assertShownLinked("github")
            assertNull("the flow is finished", store.loadPendingOAuthFlow())
        }

        /** Settings shows [provider] as linked, and no failure with it. */
        fun assertShownLinked(provider: String) {
            assertTrue("shown: ${shownLinked()}", provider in shownLinked())
            assertFalse(settings.state.value.isLinkingIdentity)
            assertNull(settings.state.value.linkIdentityError)
            assertNull(settings.state.value.linkNotice)
        }
    }

    /** [block] runs on the main thread, as everything that calls a view model does in the app. */
    private fun flowTest(block: suspend () -> Unit) = runBlocking<Unit> {
        withTimeout(20_000) { withContext(Dispatchers.Main) { block() } }
    }

    /** What every other test here relies on, and what Android does (see [MainThreadRule]). */
    @Test
    fun `a view model goes on on the main thread when its work elsewhere is done`() = flowTest {
        val main = Thread.currentThread()
        val app = App(prefs)
        var wentOnOn: Thread? = null
        app.login.viewModelScope.launch {
            withContext(Dispatchers.IO) { Thread.sleep(20) }
            wentOnOn = Thread.currentThread()
        }
        app.settle()
        assertSame(main, wentOnOn)
    }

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
        // It can die as soon as the browser is open.
        val app = App(prefs.restart())

        app.deliver(finishInBrowser(url, "user-B"))

        app.assertSignedIn("user-B")
    }

    @Test
    fun `a link survives the process that left for the browser`() = flowTest {
        val before = App(prefs)
        val a = before.signIn("user-A")
        val url = before.startLink()
        val app = App(prefs.restart())
        app.openSettings()

        app.deliver(finishInBrowser(url, "user-A-linked"))

        app.assertLinked(a, "user-A-linked")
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
        assertEquals("and says so", UiError.BrowserSignInRefused, app.login.state.value.error)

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
        exchange.arrived()
        app.receive(older)
        app.login.state.first { it.error != null } // refused
        exchange.release()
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
        exchange.arrived()
        app.receive(newer)
        app.login.state.first { it.completedSessionId != null }
        exchange.release()
        app.settle()

        app.assertSignedIn("user-new")
        assertNull("the older refusal shows nothing over it", app.login.state.value.error)
    }

    @Test
    fun `an older link's callback first, the newer one's second`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val olderTab = app.startLink("google")
        val newerTab = app.startLink("github")

        val older = finishInBrowser(olderTab, "user-old")
        app.deliver(older)
        assertEquals("the server refused it", "access-user-A", app.store.snapshot()?.accessToken)
        assertFalse(flows[older]!!.exchanged)
        app.assertShownLinked("google") // it was linked before the code was sent

        val newer = finishInBrowser(newerTab, "user-new")
        app.deliver(newer)
        app.assertLinked(a, "user-new")
        assertEquals(listOf("email", "google", "github"), app.shownLinked())
        assertEquals(listOf(older, newer), exchanges)
    }

    @Test
    fun `the newer link's callback first, the older one's second`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink("google"), "user-old")
        val newer = finishInBrowser(app.startLink("github"), "user-new")

        app.deliver(newer)
        app.deliver(older)

        app.assertLinked(a, "user-new")
        assertEquals("the older code is not even tried", listOf(newer), exchanges)
    }

    @Test
    fun `the newer link's callback that arrives while an older one's exchange is out`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink("google"), "user-old")
        val newer = finishInBrowser(app.startLink("github"), "user-new")
        val first = hold(older)
        val second = hold(newer)
        identitiesFail = true

        app.receive(older)
        first.arrived()
        val olderWork = app.settingsWork()
        app.receive(newer)
        first.release()
        olderWork.joinAll() // refused, and the identities could not be read
        second.arrived()
        assertTrue("the rows stay busy", app.settings.state.value.isLinkingIdentity)
        assertNull("and say nothing yet", app.settings.state.value.linkIdentityError)
        identitiesFail = false
        second.release()
        app.settle()

        app.assertLinked(a, "user-new")
    }

    @Test
    fun `an older link's callback that arrives while the newer one's exchange is out`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val older = finishInBrowser(app.startLink("google"), "user-old")
        val newer = finishInBrowser(app.startLink("github"), "user-new")
        val exchange = hold(newer)

        app.receive(newer)
        exchange.arrived()
        app.receive(older)
        exchange.release()
        app.settle()

        app.assertLinked(a, "user-new")
        app.assertShownLinked("google")
        assertFalse("the server refused it", flows[older]!!.exchanged)
    }

    // ── linked at the server, failed on the phone ───────

    @Test
    fun `two tabs for one account, the older finished first, show it linked`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val olderTab = app.startLink()
        val newerTab = app.startLink()

        app.deliver(finishInBrowser(olderTab, "user-A"))
        app.assertShownLinked("github")

        // The newer tab can bring no code any more.
        app.deliverRedirect(redirectAfter(newerTab, "user-A"))
        assertEquals(listOf("email", "github"), app.shownLinked())
        assertEquals(a, app.store.sessionId)
        assertEquals("access-user-A", app.store.snapshot()?.accessToken)
    }

    @Test
    fun `a link whose exchange failed is shown as linked`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        val code = finishInBrowser(app.startLink(), "user-A")
        failing += code

        app.deliver(code)

        app.assertShownLinked("github")
    }

    @Test
    fun `a link whose exchange and list both failed is shown as linked by the next try`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        val code = finishInBrowser(app.startLink(), "user-A")
        failing += code
        identitiesFail = true
        app.deliver(code)
        assertNotNull(app.settings.state.value.linkIdentityError)
        assertEquals("the list it had stays", listOf("email"), app.shownLinked())
        identitiesFail = false

        val again = redirectAfter(app.startLink(), "user-A")
        assertTrue(again, again.startsWith("error="))
        app.deliverRedirect(again)

        app.assertShownLinked("github")
    }

    @Test
    fun `an identity that another account has is reported, and not shown as linked`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        linkedElsewhere += "github"

        app.deliverRedirect(redirectAfter(app.startLink(), "user-A"))

        assertEquals(OAuthDeepLinkNoticeReason.FAILED, app.settings.state.value.linkNotice)
        assertEquals(listOf("email"), app.shownLinked())
    }

    // ── a notice does not outlive what it was about ─────

    @Test
    fun `a cancelled link says so until the next one starts`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        app.startLink()
        app.deliverRedirect("error=access_denied")
        assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, app.settings.state.value.linkNotice)

        app.startLink()

        assertNull(app.settings.state.value.linkNotice)
    }

    @Test
    fun `an older tab's cancel does not stay under the link that worked`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        val code = finishInBrowser(app.startLink(), "user-new")

        // Before the callback, and while its exchange is out.
        app.deliverRedirect("error=access_denied")
        val exchange = hold(code)
        app.receive(code)
        exchange.arrived()
        assertNull(app.settings.state.value.linkNotice)
        app.receiveRedirect("error=access_denied")
        assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, app.settings.state.value.linkNotice)
        exchange.release()
        app.settle()

        app.assertLinked(a, "user-new")
    }

    @Test
    fun `a failed sign-in is not shown together with an earlier cancel`() = flowTest {
        val app = App(prefs)
        val url = app.startLogin()
        app.deliverRedirect("error=access_denied")
        assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, app.login.state.value.browserNotice)
        val code = finishInBrowser(url, "user-B")
        failing += code

        app.deliver(code)

        assertNotNull(app.login.state.value.error)
        assertNull(app.login.state.value.browserNotice)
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
        assertNotNull("nothing was linked, and it says so", app.settings.state.value.linkIdentityError)
        assertEquals(listOf("email"), app.shownLinked())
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

    @Test
    fun `a refused code is reported when the list it is compared with was never loaded`() = flowTest {
        val app = App(prefs)
        val loginCode = finishInBrowser(app.startLogin(), "user-B")
        identitiesFail = true
        app.signIn("user-A")
        identitiesFail = false
        assertEquals(emptyList<String>(), app.shownLinked())
        app.startLink()

        app.deliver(loginCode)

        assertEquals(UiError.BrowserLinkRefused, app.settings.state.value.linkIdentityError)
        assertEquals(listOf("email"), app.shownLinked())
    }

    // ── delivered twice ─────────────────────────────────

    @Test
    fun `a callback delivered twice acts once`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val exchange = hold(code)

        app.receive(code)
        exchange.arrived()
        app.receive(code) // while its exchange is out
        exchange.release()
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
        linking.openSettings()
        val linkCode = finishInBrowser(linking.startLink(), "user-A-linked")
        linking.deliver(linkCode)
        val afterLink = App(prefs.restart())
        afterLink.deliver(linkCode)
        assertEquals("access-user-A-linked", afterLink.store.snapshot()?.accessToken)
        assertEquals(listOf(loginCode, linkCode), exchanges)
    }

    // ── two codes for one sign-in ───────────────────────

    /**
     * The sign-in's page is loaded twice and both codes reach the server before it answers one.
     * The first signs in; returns the second's exchange, still out.
     */
    private suspend fun firstOfTwoCodes(app: App): Held {
        val url = app.startLogin()
        val codes = List(2) { finishInBrowser(url, "user-B") }
        val out = codes.map { hold(it) }
        codes.forEach { app.receive(it) }
        out.forEach { it.arrived() }
        out[0].release()
        app.login.state.first { it.completedSessionId != null }
        return out[1]
    }

    @Test
    fun `a sign-in that brings two codes installs one session`() = flowTest {
        val app = App(prefs)
        val second = firstOfTwoCodes(app)
        val session = app.store.sessionId

        second.release()
        app.settle()

        assertEquals(session, app.store.sessionId)
        app.assertSignedIn("user-B")
        assertNull(app.login.state.value.error)
    }

    @Test
    fun `a sign-in's second code does not sign in again after a sign-out`() = flowTest {
        val app = App(prefs)
        val second = firstOfTwoCodes(app)
        app.lifecycle.endCurrent(EndReason.UserSignedOut)

        second.release()
        app.settle()

        assertNull(app.store.snapshot())
    }

    // ── overtaken ───────────────────────────────────────

    @Test
    fun `a sign-in's exchange that answers after demo mode started installs nothing`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val exchange = hold(code)
        app.receive(code)
        exchange.arrived()
        val demo = app.lifecycle.enterDemoMode()

        exchange.release()
        app.settle()

        assertTrue("the server did sign in", flows[code]!!.exchanged)
        assertEquals(demo, app.store.sessionId)
    }

    @Test
    fun `a sign-in's exchange that answers after another sign-in installs nothing`() = flowTest {
        val app = App(prefs)
        val code = finishInBrowser(app.startLogin(), "user-B")
        val exchange = hold(code)
        app.receive(code)
        exchange.arrived()
        val a = app.lifecycle.install("access-user-A", "refresh-user-A", "user-A", attempt = app.store.beginAuthAttempt())

        exchange.release()
        app.settle()

        assertTrue("the server did sign in", flows[code]!!.exchanged)
        assertEquals(a, app.store.sessionId)
        assertEquals("user-A", app.store.snapshot()?.userId)
    }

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
        check.arrived()

        app.receive(code)
        assertNull(app.store.snapshot())
        assertTrue("the form still waits", app.login.state.value.isLoading)
        check.release()
        app.settle()

        app.assertSignedIn("user-C")
        assertEquals("no screen gets it", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `a sign-in's callback claimed just before another sign-in started does not hide that one's failure`() = flowTest {
        val app = App(prefs)
        app.claimRedirect("code=${finishInBrowser(app.startLogin(), "user-B")}")
        val check = hold("123456")
        failing += "123456"
        app.login.verifyOTP("123456")
        check.arrived()

        app.takeDelivered()
        app.receiveRedirect("error=access_denied")
        assertTrue("the form still waits", app.login.state.value.isLoading)
        check.release()
        app.settle()

        assertFalse(app.login.state.value.isLoading)
        assertEquals(UiError.CodeInvalidOrExpired, app.login.state.value.error)
        assertNull(app.login.state.value.browserNotice)
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `after a wrong email code the open browser sign-in does nothing, and the next one works`() = flowTest {
        val app = App(prefs)
        val url = app.startLogin()
        failing += "123456"
        app.login.verifyOTP("123456")
        app.settle()
        val form = app.login.state.value
        assertEquals(UiError.CodeInvalidOrExpired, form.error)

        // Finished or cancelled: the form stays as it was, the code's error included.
        app.deliver(finishInBrowser(url, "user-B"))
        app.deliverRedirect("error=access_denied")
        assertEquals(form, app.login.state.value)
        assertEquals("no screen gets it", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)

        app.deliver(finishInBrowser(app.startLogin(), "user-B"))
        app.assertSignedIn("user-B")
    }

    @Test
    fun `a sign-in's callback after demo mode started does nothing, nor after it ended`() = flowTest {
        val app = App(prefs)
        val url = app.startLogin()
        val code = finishInBrowser(url, "user-B")
        val demo = app.lifecycle.enterDemoMode()

        app.deliver(code)
        assertEquals(demo, app.store.sessionId)

        app.lifecycle.endCurrent(EndReason.DemoExit)
        app.deliver(finishInBrowser(url, "user-B"))
        assertNull(app.store.snapshot())
        assertEquals("the form is as it was", LoginUiState(), app.login.state.value)
        assertEquals("no screen gets either", emptyList<String>(), app.taken)
        assertEquals(emptyList<String>(), exchanges)
    }

    @Test
    fun `a link whose session ends while its URL is fetched opens nothing and leaves nothing`() = flowTest {
        val app = App(prefs)
        val a = app.signIn("user-A")
        // The server's answer is in, and the session ends before Settings has it.
        app.client.afterRequestHook = { app.store.endIfCurrent(a, EndReason.UserSignedOut) }

        assertNull(app.settings.startLinkIdentity("github"))

        assertEquals("the URL was fetched", 1, linkRequests.size)
        assertEquals(emptyList<String>(), prefs.all.keys.filter { it.startsWith("pending_oauth") })
    }

    @Test
    fun `a link's callback after a sign-out does nothing, nor for the next account`() = flowTest {
        val app = App(prefs)
        app.signIn("user-A")
        val first = finishInBrowser(app.startLink("google"), "user-A")
        val second = finishInBrowser(app.startLink("github"), "user-A")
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
        linked += "github"
        val app = App(prefs)
        app.openSettings()

        app.deliverRedirect("code=$code&state=state-of-1-63")

        app.assertLinked(a, "user-A-linked")
    }

    private companion object {
        /** Where a link's browser trip goes. A sign-in's starts at the server itself. */
        const val PROVIDER = "provider.example.test"
    }
}
