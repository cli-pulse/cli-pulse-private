package com.clipulse.android.data.remote

import com.clipulse.android.data.remote.BlockedCommit.Companion.returnsWithoutWaiting
import kotlinx.coroutines.async
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** The session identity and the one atomic end transition, against a real TokenStore. */
class TokenStoreSessionTest {

    private val prefs = InMemorySharedPreferences()
    private val store = TokenStore(prefs)

    private fun installA(): String = store.installSession("access-A", "refresh-A", "user-A")!!

    private fun link(verifier: String, sessionId: String) =
        TokenStore.PendingOAuthFlow("link", "github", verifier, System.currentTimeMillis(), sessionId = sessionId)

    @Test
    fun `a sign-in installs the credentials with a fresh session id in one transaction`() {
        val before = prefs.commits
        val id = installA()

        assertEquals(before + 1, prefs.commits)
        val s = store.snapshot()!!
        assertEquals(id, s.sessionId)
        assertEquals("access-A", s.accessToken)
        assertEquals("refresh-A", s.refreshToken)
        assertEquals("user-A", s.userId)
        assertFalse(s.isDemo)
        assertEquals(id, store.state.value.sessionId)
        assertNull(store.state.value.teardownPending)
    }

    @Test
    fun `every sign-in gets its own id`() {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        val b = store.installSession("access-B", "refresh-B", "user-B")!!
        assertNotEquals(a, b)
    }

    @Test
    fun `a renewal keeps the session id`() {
        val id = installA()
        assertTrue(store.rotateIfCurrent(id, "access-A2", "refresh-A2"))
        val s = store.snapshot()!!
        assertEquals(id, s.sessionId)
        assertEquals("access-A2", s.accessToken)
        assertEquals("refresh-A2", s.refreshToken)
    }

    @Test
    fun `ending the current session removes it and writes the marker in ONE commit`() {
        val id = installA()
        val before = prefs.commits

        val ended = store.endIfCurrent(id, EndReason.UserSignedOut)

        assertEquals("one transaction for the wipe and the marker", before + 1, prefs.commits)
        assertNotNull(ended)
        assertEquals(id, ended!!.sessionId)
        assertEquals("access-A", ended.accessToken)
        assertEquals("refresh-A", ended.refreshToken)
        assertEquals(EndReason.UserSignedOut, ended.reason)
        assertNull(store.snapshot())
        assertNull(store.snapshot()?.accessToken)
        assertNull(store.snapshot()?.refreshToken)
        assertNull(store.snapshot()?.userId)
        assertEquals(id, store.teardownPending)
        val state = store.state.value
        assertNull(state.sessionId)
        assertEquals(EndReason.UserSignedOut, state.endedReason)
        assertEquals(id, state.teardownPending)
    }

    @Test
    fun `ending the same session twice ends it once`() {
        val id = installA()
        assertNotNull(store.endIfCurrent(id, EndReason.SessionRefused))
        val before = prefs.commits

        assertNull(store.endIfCurrent(id, EndReason.SessionRefused))
        assertEquals("a second end writes nothing", before, prefs.commits)
    }

    @Test
    fun `a stale id ends nothing`() {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        val b = store.installSession("access-B", "refresh-B", "user-B")!!
        val before = prefs.commits

        assertNull(store.endIfCurrent(a, EndReason.SessionRefused))

        assertEquals(before, prefs.commits)
        assertEquals(b, store.sessionId)
        assertEquals("access-B", store.snapshot()?.accessToken)
        assertEquals("refresh-B", store.snapshot()?.refreshToken)
    }

    @Test
    fun `a renewal for an ended or replaced session is dropped`() {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        assertFalse(store.rotateIfCurrent(a, "late-access", "late-refresh"))
        assertNull(store.snapshot()?.accessToken)

        val b = store.installSession("access-B", "refresh-B", "user-B")!!
        assertFalse(store.rotateIfCurrent(a, "late-access", "late-refresh"))
        assertEquals("access-B", store.snapshot()?.accessToken)
        assertEquals("refresh-B", store.snapshot()?.refreshToken)
        assertEquals(b, store.sessionId)
    }

    @Test
    fun `profile and device writes only land on their own session`() {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        val b = store.installSession("access-B", "refresh-B", "user-B", userName = "B")!!

        assertFalse(store.setProfileIfCurrent(a, "user-A", "Name A", "a@example.test"))
        assertFalse(store.setDeviceIdIfCurrent(a, "device-A"))
        assertEquals("user-B", store.snapshot()?.userId)
        assertEquals("B", store.userName)
        assertNull(store.deviceIdFor(b))
        assertNull(store.deviceIdFor(a))

        assertTrue(store.setDeviceIdIfCurrent(b, "device-B"))
        assertEquals("device-B", store.deviceIdFor(b))
        assertTrue(store.setProfileIfCurrent(b, null, "Name B", ""))
        assertEquals("Name B", store.userName)
        assertEquals("user-B", store.snapshot()?.userId)
    }

    @Test
    fun `a sign-in attempt that a newer one overtook writes nothing`() {
        val older = store.beginAuthAttempt()
        val newer = store.beginAuthAttempt()
        val before = prefs.commits

        assertNull(store.installSession("access-X", "refresh-X", "user-X", attempt = older))
        assertEquals(before, prefs.commits)
        assertNull(store.snapshot())

        assertNotNull(store.installSession("access-Y", "refresh-Y", "user-Y", attempt = newer))
        assertEquals("access-Y", store.snapshot()?.accessToken)
    }

    @Test
    fun `an attempt installs one session, not another after it or after its end`() {
        val attempt = store.beginAuthAttempt()
        val first = store.installSession("access-X", "refresh-X", "user-X", attempt = attempt)!!

        assertNull(store.installSession("access-Y", "refresh-Y", "user-X", attempt = attempt))
        assertEquals(first, store.sessionId)
        assertTrue("on disk with the session", TokenStore(prefs.restart()).authGeneration > attempt)

        store.endIfCurrent(first, EndReason.UserSignedOut)
        assertNull(store.installSession("access-Y", "refresh-Y", "user-X", attempt = attempt))
        assertNull(store.snapshot())
    }

    @Test
    fun `demo mode abandons every sign-in still out`() {
        val attempt = store.beginAuthAttempt()
        val demo = store.enterDemoMode()

        assertNull(store.installSession("access-X", "refresh-X", "user-X", attempt = attempt))
        assertEquals(demo, store.sessionId)
        assertTrue(store.isDemoMode)
    }

    @Test
    fun `a browser sign-in carries the generation it started with, through the claim`() = runBlocking<Unit> {
        val generation = store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        assertEquals(generation, store.authGeneration)

        val claimed = store.claimPendingOAuthFlow("code-1")!!
        assertEquals(generation, claimed.authGeneration)

        // A password sign-in started after the browser flow: the late callback is no longer the latest.
        store.beginAuthAttempt()
        assertNull(store.installSession("access-X", "refresh-X", "user-X", attempt = claimed.authGeneration))
    }

    @Test
    fun `the browser flow and its generation are saved together, across a process death`() = runBlocking<Unit> {
        val generation = store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )

        // On disk before the browser opens: the process can die at any time from then on.
        val afterDeath = TokenStore(prefs.restart())
        assertEquals(generation, afterDeath.authGeneration)
        assertEquals(generation, afterDeath.claimPendingOAuthFlow("code-1")!!.authGeneration)
    }

    @Test
    fun `a link flow is on disk before the browser opens`() = runBlocking<Unit> {
        val a = installA()
        assertTrue(store.savePendingOAuthFlow(link("verifier-1", a)))

        val claimed = TokenStore(prefs.restart()).claimPendingOAuthFlow("code-1")
        assertEquals("verifier-1", claimed?.codeVerifier)
        assertEquals(a, claimed?.sessionId)
    }

    @Test
    fun `a sign-in of another kind drops the pending browser flow with the generation it ends`() = runBlocking<Unit> {
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        val before = prefs.commits

        store.beginAuthAttempt()

        assertEquals("one transaction", before + 1, prefs.commits)
        assertNull("no callback claims it", store.claimPendingOAuthFlow("code-1"))
        assertNull("no cancel is reported for it", store.peekPendingOAuthFlow())
        assertEquals(emptyList<String>(), prefs.all.keys.filter { it.startsWith("pending_oauth") })

        // A process that dies before this is on disk has both back, and the flow can finish.
        val afterDeath = TokenStore(prefs.restart())
        assertEquals(afterDeath.authGeneration, afterDeath.claimPendingOAuthFlow("code-1")?.authGeneration)
        prefs.flushApplies()
        assertNull(TokenStore(prefs.restart()).claimPendingOAuthFlow("code-1"))

        // The next browser sign-in has its own.
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-2", System.currentTimeMillis()),
        )
        assertEquals("verifier-2", store.claimPendingOAuthFlow("code-2")?.codeVerifier)
    }

    @Test
    fun `a link flow is saved only while its session is current`() = runBlocking<Unit> {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        val before = prefs.commits
        assertFalse(store.savePendingOAuthFlow(link("verifier-A", a)))
        assertEquals("nothing written", before, prefs.commits)
        assertNull(store.peekPendingOAuthFlow())

        // Nor over the flow of whoever came next.
        val b = store.installSession("access-B", "refresh-B", "user-B")!!
        assertTrue(store.savePendingOAuthFlow(link("verifier-B", b)))
        assertFalse(store.savePendingOAuthFlow(link("verifier-A", a)))
        assertEquals("verifier-B", store.peekPendingOAuthFlow()?.codeVerifier)
    }

    @Test
    fun `entering demo mode drops pending browser flows`() = runBlocking<Unit> {
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        store.enterDemoMode()
        assertNull(store.claimPendingOAuthFlow("code-1"))
    }

    @Test
    fun `a 1_62 link flow is bound to the current session when it is claimed`() = runBlocking<Unit> {
        val a = installA()
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("link", "github", "verifier-1", System.currentTimeMillis()),
        )
        assertEquals(a, store.claimPendingOAuthFlow("code-1")!!.sessionId)
    }

    @Test
    fun `a 1_62 link flow with no session to bind to is discarded`() = runBlocking<Unit> {
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("link", "github", "verifier-1", System.currentTimeMillis()),
        )
        assertNull(store.claimPendingOAuthFlow("code-1"))
        assertNull(store.loadPendingOAuthFlow())
    }

    @Test
    fun `session transitions are on disk when they return`() {
        val a = installA()
        assertEquals("install", a, TokenStore(prefs.restart()).sessionId)

        store.rotateIfCurrent(a, "access-A2", "refresh-A2")
        assertEquals("rotation", "refresh-A2", TokenStore(prefs.restart()).snapshot()?.refreshToken)

        store.endIfCurrent(a, EndReason.UserSignedOut)
        val afterEnd = TokenStore(prefs.restart())
        assertNull("end", afterEnd.sessionId)
        assertEquals("marker", a, afterEnd.teardownPending)

        store.clearPendingIfEquals(a)
        assertNull("marker cleared", TokenStore(prefs.restart()).teardownPending)
    }

    @Test
    fun `a commit that did not reach disk is reported, and the next one recovers it`() {
        prefs.failCommits = true
        val a = installA()
        assertFalse(store.isDurable)
        assertNull("not on disk", TokenStore(prefs.restart()).sessionId)

        prefs.failCommits = false
        assertTrue(store.recommit())
        assertTrue(store.isDurable)
        assertEquals(a, TokenStore(prefs.restart()).sessionId)
    }

    @Test
    fun `an end keeps the sign-in generation and the one-time cache check`() {
        store.markLegacyCacheForTeardownIfNeeded()
        store.clearPendingIfEquals(TokenStore.LEGACY_CACHE_MARKER)
        val a = installA()
        val generation = store.beginAuthAttempt()

        store.endIfCurrent(a, EndReason.UserSignedOut)

        assertEquals(generation, store.authGeneration)
        assertFalse("checked once, not again after a sign-out", store.markLegacyCacheForTeardownIfNeeded())
    }

    @Test
    fun `the first start with no session marks an older version's cache for deletion, once`() {
        assertTrue(store.markLegacyCacheForTeardownIfNeeded())
        assertEquals(TokenStore.LEGACY_CACHE_MARKER, store.teardownPending)
        store.clearPendingIfEquals(TokenStore.LEGACY_CACHE_MARKER)
        assertFalse(store.markLegacyCacheForTeardownIfNeeded())
        assertNull(store.teardownPending)
    }

    @Test
    fun `the first start with a session leaves its cache alone`() {
        installA()
        assertFalse(store.markLegacyCacheForTeardownIfNeeded())
        assertNull(store.teardownPending)
    }

    @Test
    fun `installing over a live session marks the old one for teardown`() {
        val a = installA()
        val b = store.installSession("access-B", "refresh-B", "user-B")!!
        assertEquals(b, store.sessionId)
        assertEquals(a, store.teardownPending)
    }

    @Test
    fun `the teardown marker is cleared only for the id it names`() {
        val a = installA()
        store.endIfCurrent(a, EndReason.UserSignedOut)
        assertFalse(store.clearPendingIfEquals("some-other-id"))
        assertEquals(a, store.teardownPending)
        assertTrue(store.clearPendingIfEquals(a))
        assertNull(store.teardownPending)
        assertNull(store.state.value.teardownPending)
    }

    @Test
    fun `demo mode is a session with a synthetic id and no tokens`() {
        val before = prefs.commits
        val demo = store.enterDemoMode()

        assertEquals("flag and id in one transaction", before + 1, prefs.commits)
        assertTrue(demo.startsWith(TokenStore.DEMO_ID_PREFIX))
        assertTrue(store.isDemoMode)
        val s = store.snapshot()!!
        assertTrue(s.isDemo)
        assertEquals(demo, s.sessionId)
        assertNull(s.accessToken)
        assertNull(s.refreshToken)
        assertTrue(store.state.value.isDemo)
    }

    @Test
    fun `leaving demo mode is the same atomic end, and a stale demo id ends nothing`() {
        val demo = store.enterDemoMode()
        assertNull(store.endIfCurrent("demo-stale", EndReason.DemoExit))
        assertTrue(store.isDemoMode)

        val ended = store.endIfCurrent(demo, EndReason.DemoExit)
        assertNotNull(ended)
        assertFalse(store.isDemoMode)
        assertNull(store.sessionId)
        assertEquals(demo, store.teardownPending)
        assertEquals(EndReason.DemoExit, store.state.value.endedReason)
    }

    @Test
    fun `a real sign-in replaces the demo id`() {
        val demo = store.enterDemoMode()
        val real = store.installSession("access-A", "refresh-A", "user-A")!!
        assertNotEquals(demo, real)
        assertFalse(store.isDemoMode)
        assertFalse(store.snapshot()!!.isDemo)
        assertEquals(demo, store.teardownPending)
    }

    @Test
    fun `a session saved before session ids gets one, once`() {
        val legacy = InMemorySharedPreferences()
        legacy.edit()
            .putString("access_token", "access-old")
            .putString("refresh_token", "refresh-old")
            .putString("user_id", "user-old")
            .apply()

        val first = TokenStore(legacy)
        val id = first.sessionId
        assertNotNull(id)
        assertFalse(id!!.startsWith(TokenStore.DEMO_ID_PREFIX))
        assertEquals(id, first.sessionId)
        assertEquals(id, first.state.value.sessionId)
        assertEquals("the minted id is stored, not minted again", id, TokenStore(legacy).sessionId)
        assertEquals("access-old", first.snapshot()!!.accessToken)
    }

    @Test
    fun `a demo flag saved before session ids gets a demo id`() {
        val legacy = InMemorySharedPreferences()
        legacy.edit().putBoolean("demo_mode", true).apply()

        val demoStore = TokenStore(legacy)
        val id = demoStore.sessionId!!
        assertTrue(id.startsWith(TokenStore.DEMO_ID_PREFIX))
        assertNotNull(demoStore.endIfCurrent(id, EndReason.DemoExit))
        assertFalse(demoStore.isDemoMode)
    }

    @Test
    fun `a sign-in drops every pending OAuth flow`() = runBlocking<Unit> {
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        installA()
        assertNull("an abandoned browser sign-in cannot complete later", store.claimPendingOAuthFlow("code-1"))
    }

    @Test
    fun `a code claims the pending flow exactly once, and the flow keeps its session id`() = runBlocking<Unit> {
        val a = installA()
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("link", "github", "verifier-1", System.currentTimeMillis(), sessionId = a),
        )
        val claimed = store.claimPendingOAuthFlow("code-1")
        assertEquals(a, claimed!!.sessionId)
        assertEquals("link", claimed.kind)
        assertNull(store.claimPendingOAuthFlow("code-1"))
    }

    /** Which flow a code belongs to only the server knows: a claim leaves the record for the next code. */
    @Test
    fun `a claim writes nothing and leaves the flow to another code`() = runBlocking<Unit> {
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-2", System.currentTimeMillis()),
        )
        val writes = prefs.commits

        assertEquals("verifier-2", store.claimPendingOAuthFlow("code-1")?.codeVerifier)

        assertEquals("nothing written", writes, prefs.commits)
        assertEquals("verifier-2", store.claimPendingOAuthFlow("code-2")?.codeVerifier)
        assertNull("code-1 was here", store.claimPendingOAuthFlow("code-1"))
        assertNull("code-2 was here", store.claimPendingOAuthFlow("code-2"))
    }

    @Test
    fun `a code seen before a newer flow started does not claim that flow`() = runBlocking<Unit> {
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        store.claimPendingOAuthFlow("code-1")
        installA() // flow 1 completed: its record is gone
        store.endCurrent(EndReason.UserSignedOut)
        assertNull("no flow", store.claimPendingOAuthFlow("code-0"))
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-2", System.currentTimeMillis()),
        )

        assertNull("claimed by flow 1", store.claimPendingOAuthFlow("code-1"))
        assertNull("dropped without a flow", store.claimPendingOAuthFlow("code-0"))
        assertEquals("verifier-2", store.claimPendingOAuthFlow("code-2")?.codeVerifier)
    }

    @Test
    fun `a link's tokens take its record with them in one commit, and only its own`() = runBlocking<Unit> {
        val a = installA()

        store.savePendingOAuthFlow(link("verifier-1", a))
        assertTrue(store.rotateIfCurrent(a, "access-A2", "refresh-A2"))
        assertEquals("a renewal leaves the flow", "verifier-1", store.peekPendingOAuthFlow()?.codeVerifier)

        val before = prefs.commits
        assertTrue(store.rotateIfCurrent(a, "access-A3", "refresh-A3", linkVerifier = "verifier-1"))
        assertEquals("one transaction", before + 1, prefs.commits)
        assertNull("the flow is finished", store.peekPendingOAuthFlow())

        store.savePendingOAuthFlow(link("verifier-2", a))
        assertTrue(store.rotateIfCurrent(a, "access-A4", "refresh-A4", linkVerifier = "verifier-1"))
        assertEquals("a newer flow stays", "verifier-2", store.peekPendingOAuthFlow()?.codeVerifier)
    }

    @Test
    fun `a pending flow expires after ten minutes`() = runBlocking<Unit> {
        fun login(minutesAgo: Long) = TokenStore.PendingOAuthFlow(
            "login", "github", "verifier-$minutesAgo", System.currentTimeMillis() - minutesAgo * 60_000,
        )
        store.beginOAuthLogin(login(minutesAgo = 9))
        assertEquals("verifier-9", store.claimPendingOAuthFlow("code-1")?.codeVerifier)

        store.beginOAuthLogin(login(minutesAgo = 11))
        assertNull(store.claimPendingOAuthFlow("code-2"))
        assertNull(prefs.getString("pending_oauth_verifier", null))
    }

    /** What 1.63 wrote, key by key: the record of a browser trip the update interrupted. */
    @Test
    fun `a flow saved by 1_63 is read after the update, and its state goes with it`() = runBlocking<Unit> {
        prefs.edit()
            .putLong("auth_generation", 5L)
            .putString("pending_oauth_kind", "login")
            .putString("pending_oauth_provider", "github")
            .putString("pending_oauth_verifier", "verifier-163")
            .putString("pending_oauth_state", "state-163")
            .putLong("pending_oauth_created_at", System.currentTimeMillis() - 60_000)
            .putLong("pending_oauth_generation", 5L)
            .apply()
        val updated = TokenStore(prefs)

        val claimed = updated.claimPendingOAuthFlow("code-1")!!
        assertEquals("login", claimed.kind)
        assertEquals("verifier-163", claimed.codeVerifier)
        assertEquals(5L, claimed.authGeneration)

        assertNotNull(updated.installSession("access-A", "refresh-A", "user-A", attempt = claimed.authGeneration))
        assertEquals(emptyList<String>(), prefs.all.keys.filter { it.startsWith("pending_oauth") })
    }

    @Test
    fun `a peek leaves the pending flow in place`() = runBlocking<Unit> {
        store.beginOAuthLogin(
            TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis()),
        )
        assertEquals("verifier-1", store.peekPendingOAuthFlow()?.codeVerifier)
        assertEquals("verifier-1", store.peekPendingOAuthFlow()?.codeVerifier)
        assertEquals("verifier-1", store.claimPendingOAuthFlow("code-1")?.codeVerifier)
    }

    @Test
    fun `ending a session drops a pending link flow started under it`() = runBlocking<Unit> {
        val a = installA()
        store.savePendingOAuthFlow(
            TokenStore.PendingOAuthFlow("link", "github", "verifier-1", System.currentTimeMillis(), sessionId = a),
        )
        store.endIfCurrent(a, EndReason.UserSignedOut)
        assertNull(store.claimPendingOAuthFlow("code-1"))
    }

    // ── the main thread never waits for a commit ────────

    @Test
    fun `every session read returns while a commit holds the store's lock`() {
        val a = installA()
        assertTrue(store.setDeviceIdIfCurrent(a, "device-A"))
        val generation = store.beginAuthAttempt()

        BlockedCommit(prefs) { store.rotateIfCurrent(a, "access-A2", "refresh-A2") }.use {
            val reads = returnsWithoutWaiting("a session read") {
                listOf(
                    store.snapshot()?.sessionId,
                    store.snapshotIfCurrent(a)?.sessionId,
                    store.sessionId,
                    store.teardownPending,
                    store.isDurable,
                    store.authGeneration,
                    store.deviceIdFor(a),
                    store.state.value.sessionId,
                    // The rotation is not published before its commit returns.
                    store.snapshot()?.accessToken,
                )
            }
            assertEquals(listOf(a, a, a, null, true, generation, "device-A", a, "access-A"), reads)
        }
        assertEquals("access-A2", store.snapshot()!!.accessToken)
    }

    @Test
    fun `the names agree with the snapshot while an end is still writing`() {
        val a = store.installSession("access-A", "refresh-A", "user-A", userName = "Name A", userEmail = "a@example.test")!!

        BlockedCommit(prefs) { store.endIfCurrent(a, EndReason.UserSignedOut) }.use {
            // Memory already holds the wiped store; the end is published when its commit returns.
            // Read on another thread, so a read that takes the lock fails instead of hanging.
            val reads = returnsWithoutWaiting("a name read") {
                listOf(store.snapshot()?.sessionId, store.userName, store.userEmail)
            }
            assertEquals(listOf(a, "Name A", "a@example.test"), reads)
        }
        assertNull(store.snapshot())
        assertNull(store.userName)
        assertNull(store.userEmail)
    }

    @Test
    fun `the demo flag agrees with the snapshot while an end is still writing`() {
        val demo = store.enterDemoMode()

        BlockedCommit(prefs) { store.endIfCurrent(demo, EndReason.DemoExit) }.use {
            val reads = returnsWithoutWaiting("a demo flag read") {
                listOf(store.snapshot()?.sessionId, store.snapshot()?.isDemo, store.isDemoMode)
            }
            assertEquals(listOf(demo, true, true), reads)
        }
        assertNull(store.snapshot())
        assertFalse(store.isDemoMode)
    }

    @Test
    fun `the flow writers a screen calls wait for the lock off the calling thread`() = runBlocking<Unit> {
        val a = installA()
        val mainThread = Executors.newSingleThreadExecutor()
        val main = mainThread.asCoroutineDispatcher()
        try {
            BlockedCommit(prefs) { store.rotateIfCurrent(a, "access-A2", "refresh-A2") }.use {
                val flow = TokenStore.PendingOAuthFlow("login", "github", "verifier-1", System.currentTimeMillis())
                val begin = async(main) { store.beginOAuthLogin(flow) }
                val save = async(main) { store.savePendingOAuthFlow(flow.copy(kind = "link", sessionId = a)) }
                val claim = async(main) { store.claimPendingOAuthFlow("code-1") }

                // All three are waiting for the lock now. The thread that called them is free.
                // A plain task and latch, not a coroutine: if that thread is stuck, a cancelled
                // coroutine probe would wait for it too, and the test would hang instead of failing.
                val probe = CountDownLatch(1)
                mainThread.execute { probe.countDown() }
                assertTrue("the calling thread waited for a commit in progress", probe.await(2, TimeUnit.SECONDS))
                assertFalse(begin.isCompleted || save.isCompleted || claim.isCompleted)
                it.close()
                begin.await()
                save.await()
                claim.await()
            }
        } finally {
            main.close()
        }
    }

    @Test
    fun `tokens never reach toString`() {
        installA()
        val text = store.snapshot().toString() + store.endCurrent(EndReason.UserSignedOut).toString()
        assertFalse(text, text.contains("access-A") || text.contains("refresh-A"))
    }
}
