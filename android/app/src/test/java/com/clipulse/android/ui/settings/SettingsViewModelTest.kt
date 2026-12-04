package com.clipulse.android.ui.settings

import com.clipulse.android.ui.common.UiError
import com.clipulse.android.MainDispatcherRule
import com.clipulse.android.data.local.CachedDashboard
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.model.SettingsSnapshot
import com.clipulse.android.data.model.UserIdentity
import com.clipulse.android.data.model.WebhookEventFilter
import com.clipulse.android.data.remote.WebhookTestResult
import io.mockk.coVerifyOrder
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.EndedSession
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.InMemorySharedPreferences
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.remote.BlockedCommit
import com.clipulse.android.data.remote.BlockedCommit.Companion.returnsWithoutWaiting
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.data.session.SessionScopedState
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger

/**
 * Real TokenStore and SessionLifecycle over an in-memory cache; the client is mocked. The
 * view model belongs to the session that was current when it was created, and every action,
 * sign-out and deletion included, runs for that session only.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SettingsViewModelTest {

    @get:Rule
    val mainDispatcherRule = MainDispatcherRule()

    private val supabase = mockk<SupabaseClient>(relaxed = true)
    // Its own scheduler, separate from the view model's: a test can cancel the view model's
    // scope first and show that sign-out's work still runs.
    private val appDispatcher = StandardTestDispatcher()
    private val appScope = CoroutineScope(SupervisorJob() + appDispatcher)

    private val prefs = InMemorySharedPreferences()
    private val store = TokenStore(prefs)
    private val dao = FakeCacheDao()
    private val lifecycle = SessionLifecycle(store, dao, appScope, Dispatchers.Unconfined)

    private val testSettings = SettingsSnapshot(
        notificationsEnabled = true,
        pushPolicy = "Critical Only",
        dataRetentionDays = 30,
        webhookEnabled = true,
        webhookUrl = "https://hooks.example.test/test",
    )

    private fun vm() = SettingsViewModel(supabase, store, lifecycle, appScope)

    private fun installA(): String =
        store.installSession("access-A", "refresh-A", "user-A", userName = "Name A", userEmail = "a@example.test")!!

    private fun assertCacheEmpty() {
        for (t in FakeCacheDao.TABLES) assertEquals("table $t", 0, dao.rowCount(t))
    }

    @Test
    fun `initial state has the owning session's user`() = runTest {
        installA()
        val vm = vm()

        assertEquals("Name A", vm.state.value.userName)
        assertEquals("a@example.test", vm.state.value.userEmail)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `opening Settings does not wait for a commit in progress`() = runTest {
        val a = installA()
        BlockedCommit(prefs) { store.rotateIfCurrent(a, "access-A2", "refresh-A2") }.use {
            val vm = returnsWithoutWaiting("opening Settings") { vm() }
            assertEquals("Name A", vm.state.value.userName)
            vm.viewModelScope.cancel()
        }
    }

    @Test
    fun `loadSettings populates tier and settings`() = runTest {
        val a = installA()
        coEvery { supabase.serverTier(any()) } returns "pro"
        coEvery { supabase.settings(any()) } returns testSettings
        val vm = vm()

        val state = vm.state.value
        assertFalse(state.isLoading)
        assertEquals("pro", state.tier)
        assertTrue(state.webhookEnabled)
        assertEquals("https://hooks.example.test/test", state.webhookUrl)
        coVerify { supabase.settings(match { it?.sessionId == a }) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `loadSettings failure still clears loading`() = runTest {
        installA()
        coEvery { supabase.serverTier(any()) } throws RuntimeException("fail")
        val vm = vm()

        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `updateSetting writes for the owning session and reloads`() = runTest {
        val a = installA()
        coEvery { supabase.settings(any()) } returns testSettings
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)

        coVerify { supabase.updateSettings(any(), match { it?.sessionId == a }) }
        vm.viewModelScope.cancel()
    }

    // ── webhook and settings writes (1.64 P1-5) ─────────────────────

    @Test
    fun `Test saves the URL first, then tests it, and reports a sent test`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/new")

        coVerifyOrder {
            supabase.updateSettings(match { it.optString("webhook_url") == "https://hooks.example.test/new" }, any())
            supabase.testWebhook(any())
        }
        assertEquals(SettingsMessage.WebhookTestSent, vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a URL that could not be saved is not tested, and the failure is shown`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.updateSettings(any(), any()) } throws IOException("offline")
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/new")

        coVerify(exactly = 0) { supabase.testWebhook(any()) }
        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a test the server did not send says why`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        val vm = vm()

        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.NotConfigured
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        assertEquals(SettingsMessage.WebhookTestNotConfigured, vm.state.value.notice?.message)

        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Filtered
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        assertEquals(SettingsMessage.WebhookTestFiltered, vm.state.value.notice?.message)

        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.NotSent
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        assertEquals(SettingsMessage.WebhookTestFailed(UiError.Unknown(null)), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a test the webhook refused is shown as failed`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.testWebhook(any()) } throws ApiError.Http(502, """{"sent":false,"status":404}""")
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/a")

        assertEquals(SettingsMessage.WebhookTestFailed(UiError.Server(502)), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `Test waits for an earlier save still in flight`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val earlier = CompletableDeferred<Unit>()
        val order = mutableListOf<String>()
        coEvery { supabase.updateSettings(any(), any()) } coAnswers {
            val patch = firstArg<org.json.JSONObject>()
            if (patch.has("data_retention_days")) { order += "retention:start"; earlier.await(); order += "retention:end" }
            else order += "url"
        }
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)   // holds the write lock
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        assertEquals(listOf("retention:start"), order)
        coVerify(exactly = 0) { supabase.testWebhook(any()) }

        earlier.complete(Unit)
        assertEquals(listOf("retention:start", "retention:end", "url"), order)
        coVerify(exactly = 1) { supabase.testWebhook(any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed filter write puts the chips back to what the server holds`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings.copy(
            webhookEventFilter = WebhookEventFilter(severities = listOf("Critical")),
        )
        coEvery { supabase.updateSettings(any(), any()) } throws IOException("offline")
        val vm = vm()
        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)

        vm.toggleWebhookFilterSeverity("Warning")

        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)
        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed filter write does not undo a newer tap`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings.copy(
            webhookEventFilter = WebhookEventFilter(severities = listOf("Critical")),
        )
        val first = CompletableDeferred<Unit>()
        var calls = 0
        coEvery { supabase.updateSettings(any(), any()) } coAnswers {
            if (++calls == 1) { first.await(); throw IOException("offline") }
        }
        val vm = vm()

        vm.toggleWebhookFilterSeverity("Warning")   // its write is out, then fails
        vm.toggleWebhookFilterSeverity("Info")      // newer: waits for the lock
        first.complete(Unit)

        assertEquals(listOf("Critical", "Warning", "Info"), vm.state.value.webhookFilterSeverities)
        assertEquals(2, calls)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `settings that fail to load say so`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } throws IOException("offline")
        val vm = vm()

        assertEquals(SettingsMessage.LoadFailed(UiError.Offline), vm.state.value.notice?.message)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a notice is forgotten once shown, but not a newer one, even an equal one`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val vm = vm()
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        val first = vm.state.value.notice!!

        vm.saveAndTestWebhook("https://hooks.example.test/a")   // the same outcome again
        val second = vm.state.value.notice!!
        assertEquals(first.message, second.message)
        assertNotEquals("two equal outcomes are two notices", first.id, second.id)

        vm.noticeShown(first.id)
        assertEquals("acknowledging the first does not clear the second", second, vm.state.value.notice)
        vm.noticeShown(second.id)
        assertNull(vm.state.value.notice)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the test is not sent while the URL save is still out, and is sent once it is done`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val urlSave = CompletableDeferred<Unit>()
        coEvery { supabase.updateSettings(match { it.has("webhook_url") }, any()) } coAnswers { urlSave.await() }
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/new")
        coVerify(exactly = 0) { supabase.testWebhook(any()) }

        urlSave.complete(Unit)
        coVerify(exactly = 1) { supabase.testWebhook(any()) }
        assertEquals(SettingsMessage.WebhookTestSent, vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a URL save that fails late sends no test`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings
        val urlSave = CompletableDeferred<Unit>()
        coEvery { supabase.updateSettings(match { it.has("webhook_url") }, any()) } coAnswers { urlSave.await() }
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/new")
        urlSave.completeExceptionally(IOException("offline"))

        coVerify(exactly = 0) { supabase.testWebhook(any()) }
        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed save is not covered by a failed reload`() = runTest {
        installA()
        var reads = 0
        coEvery { supabase.settings(any()) } coAnswers { if (++reads == 1) testSettings else throw IOException("offline") }
        coEvery { supabase.updateSettings(any(), any()) } throws IOException("offline")
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)

        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        assertEquals("nothing changed on the server, so no reload", 1, reads)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a sent test is not covered by a reload that fails`() = runTest {
        installA()
        var reads = 0
        coEvery { supabase.settings(any()) } coAnswers { if (++reads == 1) testSettings else throw IOException("offline") }
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/a")

        assertEquals(2, reads)
        assertEquals(SettingsMessage.WebhookTestSent, vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    // ── a server whose reads answer what it holds (for the reload tests) ──

    /**
     * Writes change what it holds; each read answers what it held when the read was made,
     * after waiting for the gate set for that read (1 = the first load), if any. The first
     * write may be held by [firstWrite].
     */
    private inner class FakeServer(var held: SettingsSnapshot) {
        val readGates = mutableMapOf<Int, CompletableDeferred<Unit>>()
        var firstWrite: CompletableDeferred<Unit>? = null
        var failWrites = false
        var reads = 0
        var writes = 0

        init {
            coEvery { supabase.settings(any()) } coAnswers {
                val n = ++reads
                val answer = held
                readGates[n]?.await()
                answer
            }
            coEvery { supabase.updateSettings(any(), any()) } coAnswers {
                if (++writes == 1) firstWrite?.await()
                if (failWrites) throw IOException("offline")
                held = applied(held, firstArg())
            }
        }

        private fun applied(s: SettingsSnapshot, patch: org.json.JSONObject): SettingsSnapshot {
            var r = s
            if (patch.has("data_retention_days")) r = r.copy(dataRetentionDays = patch.getInt("data_retention_days"))
            if (patch.has("webhook_enabled")) r = r.copy(webhookEnabled = patch.getBoolean("webhook_enabled"))
            if (patch.has("webhook_url")) r = r.copy(webhookUrl = patch.getString("webhook_url"))
            if (patch.has("webhook_event_filter")) {
                val f = patch.get("webhook_event_filter")
                fun list(key: String) = (f as org.json.JSONObject).optJSONArray(key)?.let { a -> (0 until a.length()).map { a.getString(it) } }
                r = r.copy(webhookEventFilter = if (f is org.json.JSONObject) WebhookEventFilter(severities = list("severities"), types = list("types")) else null)
            }
            return r
        }
    }

    @Test
    fun `a chip tap during a reload keeps the reloaded setting and the new chip`() = runTest {
        installA()
        val server = FakeServer(testSettings)
        val slowReload = CompletableDeferred<Unit>().also { server.readGates[2] = it }
        val vm = vm()
        assertEquals(30, vm.state.value.settings?.dataRetentionDays)

        vm.updateSetting("data_retention_days", 14)   // saved; its reload (read 2) is held
        vm.toggleWebhookFilterSeverity("Critical")    // a chip tap meanwhile: saved, then one more reload
        slowReload.complete(Unit)                     // the held reload answers last, from before the chip

        assertEquals(14, vm.state.value.settings?.dataRetentionDays)
        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)
        assertEquals(3, server.reads)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a chip tap before the first load answers is not covered by it`() = runTest {
        installA()
        val server = FakeServer(testSettings)
        val firstLoad = CompletableDeferred<Unit>().also { server.readGates[1] = it }
        val vm = vm()

        vm.toggleWebhookFilterSeverity("Critical")
        firstLoad.complete(Unit)   // answers from before the chip

        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)
        assertNotNull("the screen has its settings", vm.state.value.settings)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `two quick saves make one reload, after both`() = runTest {
        installA()
        val server = FakeServer(testSettings)
        val first = CompletableDeferred<Unit>().also { server.firstWrite = it }
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)   // held
        vm.updateSetting("webhook_enabled", false)    // queued behind it
        first.complete(Unit)

        assertEquals("the first load and one reload", 2, server.reads)
        assertEquals(14, vm.state.value.settings?.dataRetentionDays)
        assertFalse(vm.state.value.webhookEnabled)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a chip tap queued behind a settings write is not covered by its reload`() = runTest {
        installA()
        val server = FakeServer(testSettings)
        val first = CompletableDeferred<Unit>().also { server.firstWrite = it }
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)   // held
        vm.toggleWebhookFilterSeverity("Critical")    // queued behind it
        first.complete(Unit)

        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)
        assertEquals(14, vm.state.value.settings?.dataRetentionDays)
        assertEquals(listOf("Critical"), server.held.webhookEventFilter?.severities)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an edit that fails while the first load is out still leaves the screen its settings`() = runTest {
        installA()
        val server = FakeServer(testSettings).apply { failWrites = true }
        val firstLoad = CompletableDeferred<Unit>().also { server.readGates[1] = it }
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)   // fails; the first load is now stale-by-rule
        firstLoad.complete(Unit)

        assertNotNull("a reload replaced the skipped first load", vm.state.value.settings)
        assertEquals(30, vm.state.value.settings?.dataRetentionDays)
        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a first load that fails after a reload brought the settings does not cover the save failure`() = runTest {
        installA()
        val server = FakeServer(testSettings).apply { failWrites = true }
        val firstLoad = CompletableDeferred<Unit>()
        var reads = 0
        coEvery { supabase.settings(any()) } coAnswers {
            if (++reads == 1) { firstLoad.await(); throw IOException("offline") } else server.held
        }
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)   // fails; a reload brings the settings
        firstLoad.complete(Unit)                      // the first load fails afterwards

        assertNotNull(vm.state.value.settings)
        assertEquals(SettingsMessage.SaveFailed(UiError.Offline), vm.state.value.notice?.message)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a stale load changes nothing, not even the tier`() = runTest {
        installA()
        val server = FakeServer(testSettings)
        val firstLoad = CompletableDeferred<Unit>().also { server.readGates[1] = it }
        var tiers = 0
        coEvery { supabase.serverTier(any()) } coAnswers { if (++tiers == 1) "free" else "pro" }
        val vm = vm()

        vm.toggleWebhookFilterSeverity("Critical")   // the first load is now stale; a reload answers "pro"
        firstLoad.complete(Unit)                     // the stale first load answers "free" last

        assertEquals("pro", vm.state.value.tier)
        assertEquals(listOf("Critical"), vm.state.value.webhookFilterSeverities)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `demo mode edits nothing`() = runTest {
        store.enterDemoMode()
        val vm = vm()

        vm.updateSetting("data_retention_days", 14)
        vm.saveAndTestWebhook("https://hooks.example.test/a")
        vm.toggleWebhookFilterSeverity("Critical")
        vm.toggleWebhookFilterType("cost_spike")

        coVerify(exactly = 0) { supabase.updateSettings(any(), any()) }
        coVerify(exactly = 0) { supabase.testWebhook(any()) }
        assertTrue(vm.state.value.webhookFilterSeverities.isEmpty())
        assertTrue(vm.state.value.webhookFilterTypes.isEmpty())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `an edit's notice survives a reload that fails while the screen has no settings`() = runTest {
        installA()
        val firstLoad = CompletableDeferred<Unit>()
        var reads = 0
        coEvery { supabase.settings(any()) } coAnswers {
            if (++reads == 1) firstLoad.await()
            throw IOException("offline")
        }
        coEvery { supabase.testWebhook(any()) } returns WebhookTestResult.Sent
        val vm = vm()

        vm.saveAndTestWebhook("https://hooks.example.test/a")   // sent; its reload fails
        firstLoad.complete(Unit)                                 // the stale first load fails too

        assertNull(vm.state.value.settings)
        assertEquals(SettingsMessage.WebhookTestSent, vm.state.value.notice?.message)
        assertFalse("the replacing reload's failure ends the first-load spinner", vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a first load answering during account deletion leaves deletion's spinner`() = runTest {
        installA()
        val firstLoad = CompletableDeferred<Unit>()
        coEvery { supabase.settings(any()) } coAnswers { firstLoad.await(); testSettings }
        coEvery { supabase.deleteAccount(any()) } coAnswers { awaitCancellation() }
        val vm = vm()

        vm.deleteAccount()
        assertTrue(vm.state.value.isLoading)
        firstLoad.complete(Unit)

        assertTrue("deleting still shows its spinner", vm.state.value.isLoading)
        vm.viewModelScope.cancel()
        appScope.cancel()
    }

    @Test
    fun `a failed chip write rolls back even when a newer edit of another kind follows`() = runTest {
        installA()
        coEvery { supabase.settings(any()) } returns testSettings.copy(
            webhookEventFilter = WebhookEventFilter(severities = listOf("Critical")),
        )
        val chipWrite = CompletableDeferred<Unit>()
        coEvery { supabase.updateSettings(match { it.has("webhook_event_filter") }, any()) } coAnswers {
            chipWrite.await(); throw IOException("offline")
        }
        coEvery { supabase.updateSettings(match { it.has("data_retention_days") }, any()) } throws IOException("offline")
        val vm = vm()

        vm.toggleWebhookFilterSeverity("Warning")      // out, then fails
        vm.updateSetting("data_retention_days", 14)     // a newer edit, not a chip: fails too
        chipWrite.complete(Unit)

        assertEquals("back to what the server holds", listOf("Critical"), vm.state.value.webhookFilterSeverities)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a second tap while a link is starting starts nothing`() = runTest {
        installA()
        val authorize = CompletableDeferred<Pair<String, String>>()
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } coAnswers { authorize.await() }
        val vm = vm()
        val opened = mutableListOf<String?>()

        val first = launch { opened += vm.startLinkIdentity("github") }
        runCurrent() // the first tap is fetching its URL
        val second = launch { opened += vm.startLinkIdentity("google") }
        runCurrent()
        authorize.complete("https://example.test/authorize" to "verifier-1")
        first.join()
        second.join()

        assertEquals("one browser tab", listOf(null, "https://example.test/authorize"), opened)
        coVerify(exactly = 1) { supabase.linkIdentityAuthorizeUrl(any(), any()) }

        // Once this screen is in front again, and after a failure, a new tap starts a new link.
        vm.screenResumed()
        assertNotNull(vm.startLinkIdentity("github"))
        vm.screenResumed()
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } throws IOException("offline")
        assertNull(vm.startLinkIdentity("github"))
        assertNull(vm.startLinkIdentity("github"))
        coVerify(exactly = 4) { supabase.linkIdentityAuthorizeUrl(any(), any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a second tap before the browser covers Settings opens nothing`() = runTest {
        installA()
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } returns ("https://example.test/authorize" to "verifier-1")
        val vm = vm()
        fun passes(millis: Long) {
            mainDispatcherRule.testDispatcher.scheduler.advanceTimeBy(millis)
            mainDispatcherRule.testDispatcher.scheduler.runCurrent()
        }

        assertNotNull(vm.startLinkIdentity("github"))
        assertTrue("the rows wait", vm.state.value.browserOpening)
        passes(300)
        assertNull("either row", vm.startLinkIdentity("google"))
        coVerify(exactly = 1) { supabase.linkIdentityAuthorizeUrl(any(), any()) }

        vm.screenResumed()
        assertFalse(vm.state.value.browserOpening)
        assertNotNull("back from the browser", vm.startLinkIdentity("google"))

        passes(1_999)
        assertNull(vm.startLinkIdentity("github"))
        passes(1)
        assertFalse("in split screen Settings never pauses", vm.state.value.browserOpening)
        assertNotNull(vm.startLinkIdentity("github"))
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a link that opens no browser leaves the rows free`() = runTest {
        installA()
        val vm = vm()

        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } throws IOException("offline")
        assertNull(vm.startLinkIdentity("github"))
        assertFalse(vm.state.value.browserOpening)

        // The session ends while the URL is fetched: the flow is not saved, so nothing opens.
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } coAnswers {
            store.endCurrent(EndReason.UserSignedOut)
            "https://example.test/authorize" to "verifier-1"
        }
        assertNull(vm.startLinkIdentity("github"))
        assertFalse(vm.state.value.browserOpening)
        vm.viewModelScope.cancel()
    }

    private fun identity(provider: String) = UserIdentity("identity-$provider", provider, email = null, createdAt = null)

    private val refused = ApiError.Http(400, """{"error_code":"bad_code_verifier"}""")

    @Test
    fun `an older link's failure leaves a newer one's spinner and message alone`() = runTest {
        val a = installA()
        coEvery { supabase.userIdentities(any()) } returns listOf(identity("email"))
        coEvery { supabase.exchangeOAuthCodeForLink("code-old", any(), any()) } throws refused
        val newer = CompletableDeferred<Unit>()
        coEvery { supabase.exchangeOAuthCodeForLink("code-new", any(), any()) } coAnswers { newer.await() }
        val vm = vm()
        // Two refused codes, each followed by a read of the identities that takes its time.
        val reads = List(2) { CompletableDeferred<List<UserIdentity>>() }
        coEvery { supabase.userIdentities(any()) } coAnswers { reads[0].await() } coAndThen { reads[1].await() }
        vm.completeLinkIdentity("code-old", "verifier", a)
        vm.completeLinkIdentity("code-old", "verifier", a)
        vm.completeLinkIdentity("code-new", "verifier", a)

        reads[0].complete(listOf(identity("email")))
        assertTrue("the rows stay busy", vm.state.value.isLinkingIdentity)
        assertNull(vm.state.value.linkIdentityError)

        coEvery { supabase.userIdentities(any()) } returns listOf(identity("email"), identity("github"))
        newer.complete(Unit)
        reads[1].completeExceptionally(IOException("offline"))
        assertFalse(vm.state.value.isLinkingIdentity)
        assertNull("nothing under a link that worked", vm.state.value.linkIdentityError)
        assertEquals(listOf("email", "github"), vm.state.value.linkedIdentities.map { it.provider })
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a link's callback that ends while an unlink is out leaves the rows busy`() = runTest {
        val a = installA()
        coEvery { supabase.userIdentities(any()) } returns listOf(identity("email"), identity("google"))
        coEvery { supabase.exchangeOAuthCodeForLink(any(), any(), any()) } throws refused
        val unlink = CompletableDeferred<Unit>()
        coEvery { supabase.unlinkIdentity(any(), any()) } coAnswers { unlink.await() }
        val vm = vm()

        vm.unlinkIdentity(identity("google"))
        vm.completeLinkIdentity("code-old", "verifier", a)
        assertTrue(vm.state.value.isLinkingIdentity)

        unlink.complete(Unit)
        assertFalse(vm.state.value.isLinkingIdentity)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the linked accounts show how the last thing ended, and only that`() = runTest {
        val a = installA()
        coEvery { supabase.userIdentities(any()) } returns listOf(identity("email"), identity("google"))
        coEvery { supabase.unlinkIdentity(any(), any()) } throws IOException("offline")
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } throws IOException("offline")
        val vm = vm()
        fun shown() = vm.state.value.linkIdentityError to vm.state.value.linkNotice
        fun failed(action: UiError.Action, cause: UiError) = UiError.ActionFailed(action, cause) to null
        val cancelled = null to OAuthDeepLinkNoticeReason.CANCELLED

        coEvery { supabase.exchangeOAuthCodeForLink(any(), any(), any()) } throws refused
        vm.completeLinkIdentity("code-old", "verifier", a)
        assertEquals("not a word about a code", UiError.BrowserLinkRefused to null, shown())
        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        assertEquals("a cancel after a refused code", cancelled, shown())

        vm.unlinkIdentity(identity("google"))
        assertEquals("a failed unlink after a cancel", failed(UiError.Action.Unlink, UiError.Offline), shown())

        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        vm.startLinkIdentity("github")
        assertEquals("a link that did not start", failed(UiError.Action.StartLink, UiError.Offline), shown())

        val exchange = CompletableDeferred<Unit>()
        coEvery { supabase.exchangeOAuthCodeForLink(any(), any(), any()) } coAnswers { exchange.await() }
        vm.completeLinkIdentity("code-new", "verifier", a)
        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED) // an older tab's
        assertEquals(cancelled, shown())
        exchange.completeExceptionally(IOException("offline"))
        assertEquals("a link that failed after it", failed(UiError.Action.Link, UiError.Offline), shown())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a check that outlasts its own notice leaves the next one alone`() = runTest {
        installA()
        coEvery { supabase.userIdentities(any()) } returns listOf(identity("email"))
        coEvery { supabase.linkIdentityAuthorizeUrl(any(), any()) } returns ("https://example.test/authorize" to "verifier-1")
        val vm = vm()
        val read = CompletableDeferred<List<UserIdentity>>()
        coEvery { supabase.userIdentities(any()) } coAnswers { read.await() }

        vm.linkTripEnded(OAuthDeepLinkNoticeReason.FAILED) // GitHub, which is linked after all
        assertNotNull(vm.startLinkIdentity("google"))
        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        read.complete(listOf(identity("email"), identity("github")))

        assertEquals(listOf("email", "github"), vm.state.value.linkedIdentities.map { it.provider })
        assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, vm.state.value.linkNotice)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a link's callback for another session is ignored`() = runTest {
        val a = installA()
        store.installSession("access-B", "refresh-B", "user-B")!!
        val vm = vm()
        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        val before = vm.state.value

        vm.completeLinkIdentity("code-1", "verifier-1", a)
        vm.completeLinkIdentity("code-1", "verifier-1", null)

        assertEquals(before, vm.state.value)
        coVerify(exactly = 0) { supabase.exchangeOAuthCodeForLink(any(), any(), any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `how a link's browser trip ended is forgotten when the screen goes away`() = runTest {
        installA()
        val vm = vm()
        vm.linkTripEnded(OAuthDeepLinkNoticeReason.CANCELLED)
        assertEquals(OAuthDeepLinkNoticeReason.CANCELLED, vm.state.value.linkNotice)

        vm.forgetLinkNotice()

        assertNull(vm.state.value.linkNotice)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `demo mode shows demo user info and loads no account settings`() = runTest {
        store.enterDemoMode()
        val vm = vm()

        // The demo name is copy, so SettingsScreen renders it from R.string.settings_demo_user
        // in the app's language; the view model carries no English name.
        val state = vm.state.value
        assertNull(state.userName)
        assertEquals("demo@clipulse.app", state.userEmail)
        assertTrue(state.isDemoMode)
        assertFalse(state.isLoading)
        assertEquals("free", state.tier)
        assertNull(state.settings)
        coVerify(exactly = 0) { supabase.settings(any()) }
        coVerify(exactly = 0) { supabase.serverTier(any()) }
        coVerify(exactly = 0) { supabase.userIdentities(any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `sign-out ends the session, then revokes exactly the pair that ended`() = runTest {
        val a = installA()
        dao.fill("A")
        val revoked = mutableListOf<EndedSession>()
        coEvery { supabase.revokeSession(capture(revoked)) } answers {
            assertNull("the session is gone before the server is called", store.snapshot())
            assertCacheEmpty()
        }
        val vm = vm()

        vm.signOut()
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(store.sessionId)
        assertEquals(EndReason.UserSignedOut, store.state.value.endedReason)
        assertEquals(1, revoked.size)
        assertEquals(a, revoked[0].sessionId)
        assertEquals("access-A", revoked[0].accessToken)
        assertEquals("refresh-A", revoked[0].refreshToken)
        assertEquals(EndReason.UserSignedOut, revoked[0].reason)
        assertNotNull("the receipt time travels with the pair", revoked[0].accessReceivedAt)
        assertCacheEmpty()
        assertNull(store.teardownPending)
        assertNull(store.endIfCurrent(a, EndReason.UserSignedOut))
        vm.viewModelScope.cancel()
    }

    @Test
    fun `the revocation gets the pair that was current when the session ended, as one pair`() = runTest {
        val a = installA()
        val revoked = mutableListOf<EndedSession>()
        coEvery { supabase.revokeSession(capture(revoked)) } returns Unit
        val vm = vm()

        vm.signOut() // the tap: its work is queued on the app's scope
        store.rotateIfCurrent(a, "access-A2", "refresh-A2") // a renewal lands before that work runs
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(store.snapshot())
        assertEquals(1, revoked.size)
        assertEquals("access-A2", revoked[0].accessToken)
        assertEquals("refresh-A2", revoked[0].refreshToken)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `sign-out deletes the cache even when the revocation fails`() = runTest {
        installA()
        dao.fill("A")
        coEvery { supabase.revokeSession(any()) } throws RuntimeException("network")
        val vm = vm()

        vm.signOut()
        appDispatcher.scheduler.advanceUntilIdle()

        assertCacheEmpty()
        vm.viewModelScope.cancel()
    }

    @Test
    fun `sign-out's work outlives the view model and does not wait on the network`() = runTest {
        installA()
        dao.fill("A")
        coEvery { supabase.revokeSession(any()) } coAnswers { awaitCancellation() }
        val vm = vm()

        vm.signOut()
        vm.viewModelScope.cancel() // the session's view models are cleared at once
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(store.sessionId)
        assertCacheEmpty()
        coVerify { supabase.revokeSession(match { it.accessToken == "access-A" && it.refreshToken == "refresh-A" }) }
    }

    @Test
    fun `a sign-out tapped on the previous account's screen leaves the next account alone`() = runTest {
        val a = installA()
        val vm = vm() // A's settings screen
        lifecycle.endIfCurrent(a, EndReason.SessionRefused)
        val b = lifecycle.install("access-B", "refresh-B", "user-B")!!
        lifecycle.write(store.snapshot()!!) { dao.saveDashboard(CachedDashboard(json = "B")) }

        vm.signOut() // a tap still queued on A's screen
        appDispatcher.scheduler.advanceUntilIdle()

        assertEquals(b, store.sessionId)
        assertEquals(listOf("B"), dao.allRows())
        coVerify(exactly = 0) { supabase.revokeSession(any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a deletion tapped on the previous account's screen never targets the next account`() = runTest {
        val a = installA()
        val vm = vm()
        lifecycle.endIfCurrent(a, EndReason.SessionRefused)
        val b = lifecycle.install("access-B", "refresh-B", "user-B")!!
        lifecycle.write(store.snapshot()!!) { dao.saveDashboard(CachedDashboard(json = "B")) }

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle()

        coVerify(exactly = 0) { supabase.deleteAccount(match { it.sessionId == b }) }
        coVerify(exactly = 1) { supabase.deleteAccount(match { it.sessionId == a }) }
        assertEquals(b, store.sessionId)
        assertEquals(listOf("B"), dao.allRows())
        vm.viewModelScope.cancel()
    }

    @Test
    fun `leaving demo mode ends the demo session and revokes nothing`() = runTest {
        val demo = store.enterDemoMode()
        val vm = vm()

        vm.exitDemoMode()
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(store.sessionId)
        assertFalse(store.isDemoMode)
        assertEquals(EndReason.DemoExit, store.state.value.endedReason)
        assertNull(store.endIfCurrent(demo, EndReason.DemoExit))
        verify { supabase.clearDemoState() }
        coVerify(exactly = 0) { supabase.revokeSession(any()) }
        vm.viewModelScope.cancel()
    }

    @Test
    fun `deleting the account removes every trace of it from the phone`() = runTest {
        val a = installA()
        store.setDeviceIdIfCurrent(a, "device-A")
        store.saveProviderKey("example", "provider-key-A")
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("link", "github", "verifier-A", System.currentTimeMillis(), sessionId = a),
        )
        dao.fill("A")
        val memoryResets = AtomicInteger()
        lifecycle.register(object : SessionScopedState {
            override fun reset() {
                memoryResets.incrementAndGet()
            }
        })
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle()

        assertFalse(vm.state.value.isLoading)
        assertNull(vm.state.value.deleteError)
        coVerify(exactly = 1) { supabase.deleteAccount(match { it.sessionId == a }) }
        coVerify(exactly = 0) { supabase.revokeSession(any()) }
        assertNull(store.snapshot())
        assertEquals(EndReason.AccountDeleted, store.state.value.endedReason)
        assertNull(store.userName)
        assertNull(store.userEmail)
        assertNull(store.deviceIdFor(a))
        assertNull(store.loadPendingOAuthFlow())
        assertNull(store.loadProviderKey("example"))
        // An end keeps only the sign-in generation and the one-time cache check, neither of
        // them about any account; the same on disk.
        val kept = setOf("auth_generation", "legacy_cache_checked")
        assertEquals(kept, prefs.all.keys)
        assertEquals(kept, prefs.durableSnapshot().keys)
        assertCacheEmpty()
        assertEquals("the repository's in-memory rows were emptied", 1, memoryResets.get())
        assertNull(store.teardownPending)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a deletion that succeeds after the next account signed in leaves it alone and shows nothing`() = runTest {
        installA()
        dao.fill("A")
        val answer = CompletableDeferred<Unit>()
        coEvery { supabase.deleteAccount(any()) } coAnswers { answer.await() }
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle() // A's request is out
        coVerify(exactly = 1) { supabase.deleteAccount(any()) }
        val b = lifecycle.install("access-B", "refresh-B", "user-B")!! // B signs in meanwhile
        lifecycle.write(store.snapshot()!!) { dao.saveDashboard(CachedDashboard(json = "B")) }
        answer.complete(Unit) // and A's deletion answers with success now
        appDispatcher.scheduler.advanceUntilIdle()

        assertEquals(b, store.sessionId)
        assertEquals("access-B", store.snapshot()?.accessToken)
        assertEquals("refresh-B", store.snapshot()?.refreshToken)
        assertEquals(listOf("B"), dao.allRows())
        assertNull(store.teardownPending)
        assertNull(store.state.value.endedReason)
        assertNull(vm.state.value.deleteError)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a deletion keeps going when its screen goes away, and ends the session once the server confirms`() = runTest {
        val a = installA()
        dao.fill("A")
        val answer = CompletableDeferred<Unit>()
        coEvery { supabase.deleteAccount(any()) } coAnswers { answer.await() }
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle() // the request is out
        vm.viewModelScope.cancel() // Back: the Settings screen is gone
        answer.complete(Unit) // the server deleted the account
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull("signed out of the deleted account", store.snapshot())
        assertEquals(EndReason.AccountDeleted, store.state.value.endedReason)
        assertCacheEmpty()
        assertNull(store.endIfCurrent(a, EndReason.AccountDeleted))
    }

    @Test
    fun `a deletion that fails on the way deletes nothing and reports the failure`() = runTest {
        val a = installA()
        dao.fill("A")
        for (failure in listOf(IOException("offline"), ApiError.Http(503, "unavailable"))) {
            coEvery { supabase.deleteAccount(any()) } throws failure
            val vm = vm()

            vm.deleteAccount()
            appDispatcher.scheduler.advanceUntilIdle()

            val error = vm.state.value.deleteError
            assertTrue("$failure: $error", error is UiError.ActionFailed && error.action == UiError.Action.DeleteAccount)
            assertFalse(vm.state.value.isLoading)
            assertEquals(a, store.sessionId)
            assertEquals("access-A", store.snapshot()?.accessToken)
            assertEquals("refresh-A", store.snapshot()?.refreshToken)
            assertEquals(6, FakeCacheDao.TABLES.sumOf { dao.rowCount(it) })
            assertNull(store.teardownPending)
            vm.viewModelScope.cancel()
        }
    }

    @Test
    fun `a refusal while the deletion was out ends the session and says so, not that the deletion failed`() = runTest {
        val a = installA()
        dao.fill("A")
        coEvery { supabase.deleteAccount(any()) } coAnswers {
            // What the client does when the server says the session is gone (D1's allowlist).
            lifecycle.endIfCurrent(a, EndReason.SessionGone)
            throw ApiError.TokenExpired
        }
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(store.sessionId)
        assertEquals(EndReason.SessionGone, store.state.value.endedReason)
        assertCacheEmpty()
        assertEquals(UiError.SessionExpired, vm.state.value.deleteError)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a deletion overtaken by a session change shows nothing`() = runTest {
        installA()
        coEvery { supabase.deleteAccount(any()) } throws ApiError.SessionSuperseded
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle()

        assertNull(vm.state.value.deleteError)
        assertFalse(vm.state.value.isLoading)
        vm.viewModelScope.cancel()
    }

    @Test
    fun `a failed deletion keeps the session and reports the error`() = runTest {
        val id = installA()
        dao.fill("A")
        coEvery { supabase.deleteAccount(any()) } throws RuntimeException("server error")
        val vm = vm()

        vm.deleteAccount()
        appDispatcher.scheduler.advanceUntilIdle()

        assertEquals(
            UiError.ActionFailed(UiError.Action.DeleteAccount, UiError.Unknown("server error")),
            vm.state.value.deleteError,
        )
        assertEquals(id, store.sessionId)
        assertEquals(6, FakeCacheDao.TABLES.sumOf { dao.rowCount(it) })
        vm.viewModelScope.cancel()
    }
}
