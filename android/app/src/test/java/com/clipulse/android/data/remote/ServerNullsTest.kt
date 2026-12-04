package com.clipulse.android.data.remote

import android.content.Context
import com.clipulse.android.data.local.FakeCacheDao
import com.clipulse.android.data.model.AlertRecord
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.model.DeviceRecord
import com.clipulse.android.data.model.ProviderUsage
import com.clipulse.android.data.model.SessionRecord
import com.clipulse.android.data.model.SettingsSnapshot
import com.clipulse.android.data.model.TierDTO
import com.clipulse.android.data.model.UserDTO
import com.clipulse.android.data.model.UserIdentity
import com.clipulse.android.data.model.WebhookEventFilter
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.repoFile
import com.clipulse.android.util.ExportUtil
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONArray
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * The real SupabaseClient reading rows whose every column is a JSON null, on a device's
 * org.json (see JsonStringsTest): a null is an absent value, never the word "null".
 */
class ServerNullsTest {

    private lateinit var server: MockWebServer
    private lateinit var store: TokenStore
    private lateinit var client: SupabaseClient
    private val lifecycleScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)

    /** Path prefix to body, the first match wins; anything else is an empty array. */
    private val answers = LinkedHashMap<String, String>()

    @Before
    fun setUp() {
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val body = answers.entries.firstOrNull { request.path!!.startsWith(it.key) }?.value ?: "[]"
                return MockResponse().setHeader("Content-Type", "application/json").setBody(body)
            }
        }
        server.start()
        store = TokenStore(InMemorySharedPreferences())
        client = SupabaseClient(
            store,
            SessionLifecycle(store, FakeCacheDao(), lifecycleScope, Dispatchers.Unconfined),
            server.url("/").toString().trimEnd('/'),
            "anon-key-for-tests",
            OkHttpClient.Builder().retryOnConnectionFailure(false),
        )
    }

    @After
    fun tearDown() {
        server.shutdown()
        lifecycleScope.cancel()
    }

    // ── helpers ─────────────────────────────────────────

    /** Every key SupabaseClient reads, from its source: a column read later is null here too. */
    private val keys: Set<String> = Regex("""\.(?:string|stringOrNull|rawStringOrNull|opt\w+)\("(\w+)"""")
        .findAll(repoFile("src/main/java/com/clipulse/android/data/remote/SupabaseClient.kt").readText())
        .map { it.groupValues[1] }
        .toSortedSet()

    /** A row with every key null, except [set] (key to JSON text). */
    private fun nullRow(vararg set: Pair<String, String>): String =
        (keys.associateWith { "null" } + set).entries.joinToString(",", "{", "}") { "\"${it.key}\":${it.value}" }

    private fun signIn() {
        store.installSession("access-A", "refresh-A", "user-A")
    }

    private val noSession = SessionRecord(
        id = "", name = "", provider = "", project = "", deviceName = "", startedAt = "", lastActiveAt = "",
        status = "Running", totalUsage = 0, estimatedCost = 0.0, costStatus = "Estimated", requests = 0, errorCount = 0,
    )
    private val noAlert = AlertRecord(
        id = "", type = "", severity = "Info", title = "", message = "", createdAt = "", isRead = false, isResolved = false,
    )

    // ── the groups ──────────────────────────────────────

    @Test
    fun `the null row has the client's columns`() {
        assertTrue("found ${keys.size}", keys.size > 90)
        assertTrue(keys.containsAll(listOf("webhook_url", "plan_type", "related_provider", "metric_date", "full_name")))
    }

    @Test
    fun `settings`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/user_settings"] = "[${nullRow()}]"

        // digestIntervalHours: the client's own fallback (60 minutes); the rest are the defaults.
        assertEquals(SettingsSnapshot(digestIntervalHours = 1), client.settings())
    }

    @Test
    fun `settings with a filter whose lists hold nulls`() = runBlocking<Unit> {
        signIn()
        val filter = """{"severities":["Critical",null],"types":null,"providers":[null]}"""
        answers["/rest/v1/user_settings"] = "[${nullRow("webhook_event_filter" to filter)}]"

        assertEquals(
            WebhookEventFilter(severities = listOf("Critical"), types = null, providers = emptyList()),
            client.settings().webhookEventFilter,
        )
    }

    @Test
    fun `the word null an older version saved as the webhook URL is no URL`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/user_settings"] = "[${nullRow("webhook_url" to "\"null\"", "webhook_enabled" to "true")}]"
        assertNull(client.settings().webhookUrl)

        answers["/rest/v1/user_settings"] = "[${nullRow("webhook_url" to "\"https://hooks.example.test/null\"")}]"
        assertEquals("https://hooks.example.test/null", client.settings().webhookUrl)
    }

    @Test
    fun `providers`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/provider_summary"] = "[${nullRow("tiers" to "[null,${nullRow()}]")},null,${nullRow()}]"

        assertEquals(
            listOf(
                ProviderUsage(provider = "", tiers = listOf(TierDTO("Default", 0, 0, null))),
                ProviderUsage(provider = ""),
            ),
            client.providers(),
        )
    }

    /** A quota with it is a real provider's, not a made-up one (`isPlaceholderQuota`). */
    @Test
    fun `a provider's cost in 30 days`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/provider_summary"] =
            """[{"provider":"Codex","quota":100,"remaining":100,"estimated_cost_30_day":1.25},{"provider":"Cursor","quota":100,"remaining":100}]"""

        assertEquals(listOf(1.25, 0.0), client.providers().map { it.estimatedCost30Day })
        assertEquals(listOf(false, true), client.providers().map { it.isPlaceholderQuota })
    }

    @Test
    fun `the word null an older version uploaded as a plan is no plan`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/provider_summary"] =
            """[{"provider":"Gemini","plan_type":"null"},{"provider":"Codex","plan_type":"Null"},{"provider":"Claude","plan_type":"Max"}]"""

        assertEquals(listOf(null, null, "Max"), client.providers().map { it.planType })
    }

    @Test
    fun `the word null an older version uploaded as a tier name is no name`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/provider_summary"] =
            """[{"provider":"Gemini","tiers":[{"name":"null","quota":100,"remaining":40},{"name":"Weekly","quota":100,"remaining":70}]}]"""

        assertEquals(
            listOf(TierDTO("Default", 100, 40, null), TierDTO("Weekly", 100, 70, null)),
            client.providers().single().tiers,
        )
    }

    @Test
    fun `quotas that lack different values are uploaded in separate requests`() = runBlocking<Unit> {
        signIn()
        val reset = "2026-01-02T00:00:00Z"
        client.syncProviderQuotas(
            store.snapshot()!!,
            listOf(
                SupabaseClient.ProviderQuotaPayload("Cursor", remaining = 1, quota = 2, resetTime = reset),
                SupabaseClient.ProviderQuotaPayload("MiniMax", remaining = 3, quota = 4, planType = "Coding Plan", resetTime = reset),
                SupabaseClient.ProviderQuotaPayload("Augment", remaining = 5, quota = 6, planType = "Pro", resetTime = reset),
                SupabaseClient.ProviderQuotaPayload("Ollama", remaining = 7, quota = 8, planType = "Local"),
                SupabaseClient.ProviderQuotaPayload("Claude", remaining = 9, quota = 10),
            ),
        )

        val uploads = List(server.requestCount) { JSONArray(server.takeRequest().body.readUtf8()).nonNullObjects() }
        // PostgREST refuses a request whose rows have different keys.
        for (rows in uploads) assertEquals(1, rows.map { it.keys().asSequence().toSet() }.distinct().size)
        assertEquals(
            listOf(listOf("Cursor"), listOf("MiniMax", "Augment"), listOf("Ollama"), listOf("Claude")),
            uploads.map { rows -> rows.map { it.string("provider") } },
        )
        // A value this device does not know is left out: a null would erase another device's.
        val stored = uploads.flatten().associateBy { it.string("provider") }
        assertFalse(stored.getValue("Cursor").has("plan_type"))
        assertFalse(stored.getValue("Ollama").has("reset_time"))
        assertEquals("Coding Plan", stored.getValue("MiniMax").string("plan_type"))
        assertEquals(reset, stored.getValue("Cursor").string("reset_time"))
    }

    @Test
    fun `sessions`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/sessions"] = "[${nullRow()},null,${nullRow("devices" to nullRow())}]"

        assertEquals(listOf(noSession, noSession), client.sessions())
    }

    @Test
    fun `alerts`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/alerts"] = "[${nullRow()},null]"

        assertEquals(listOf(noAlert), client.alerts())
    }

    @Test
    fun `devices`() = runBlocking<Unit> {
        signIn()
        val plans = """{"codex":null,"claude":"on_plan"}"""
        answers["/rest/v1/devices"] = "[${nullRow()},null,${nullRow("provider_plan_status" to plans)}]"

        val device = DeviceRecord(
            id = "", name = "", type = "macOS", system = "", status = "Offline", helperVersion = "", currentSessionCount = 0,
        )
        assertEquals(listOf(device, device.copy(providerPlanStatus = mapOf("claude" to "on_plan"))), client.devices())
    }

    @Test
    fun `daily usage`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/get_daily_usage"] = listOf(
            nullRow(),
            "null",
            nullRow("metric_date" to "\"2026-01-02\""),
            nullRow("metric_date" to "\"2026-01-02\"", "provider" to "\"Claude\""),
        ).joinToString(",", "[", "]")

        // A row without a date or a provider is left out, as when the key is missing.
        assertEquals(listOf(DailyUsage(date = "2026-01-02", provider = "Claude", model = "")), client.dailyUsage())
    }

    @Test
    fun `tier and receipt`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/rpc/get_user_tier"] = nullRow()
        answers["/functions/v1/validate-receipt"] = nullRow("verified" to "true")

        assertEquals("free", client.serverTier())
        assertEquals(SupabaseClient.ReceiptResult(verified = true, tier = "free"), client.validateReceipt("token", "product"))
    }

    @Test
    fun `team`() = runBlocking<Unit> {
        signIn()
        val member = SupabaseClient.TeamMemberInfo(userId = "", name = "", email = "", role = "member")

        answers["/rest/v1/team_members?user_id"] = "[${nullRow()},null,${nullRow("teams" to nullRow())}]"
        assertEquals(listOf(SupabaseClient.TeamInfo(id = "", name = "", role = "member")), client.fetchTeamsForUser("user-A"))

        answers["/rest/v1/team_members?team_id"] = "[${nullRow()},null,${nullRow("profiles" to nullRow())}]"
        assertEquals(listOf(member), client.fetchTeamMembers("team-1"))

        answers["/rest/v1/rpc/team_details"] = """{"members":[${nullRow()},null],"invites":[null,${nullRow()}]}"""
        assertEquals(
            listOf(member) to listOf(SupabaseClient.TeamInviteInfo(id = "", email = "", role = "member", createdAt = "")),
            client.fetchTeamDetails("team-1"),
        )

        answers["/rest/v1/rpc/team_details"] = nullRow()
        assertEquals(emptyList<Any>() to emptyList<Any>(), client.fetchTeamDetails("team-1"))
    }

    // ── profile and sign-in ─────────────────────────────

    @Test
    fun `the profile falls back to the sign-in's name and email`() = runBlocking<Unit> {
        signIn()
        answers["/auth/v1/user"] =
            nullRow("id" to "\"user-A\"", "email" to "\"a@example.test\"", "user_metadata" to """{"name":"A"}""")
        answers["/rest/v1/profiles"] = "[${nullRow()}]"

        assertEquals(UserDTO(id = "user-A", name = "A", email = "a@example.test"), client.me().user)
        assertEquals("A", store.userName)
        assertEquals("a@example.test", store.userEmail)
    }

    @Test
    fun `a profile with no name anywhere has none`() = runBlocking<Unit> {
        signIn()
        answers["/auth/v1/user"] = nullRow("id" to "\"user-A\"", "user_metadata" to nullRow())
        answers["/rest/v1/profiles"] = "[${nullRow()}]"

        assertEquals(UserDTO(id = "user-A", name = "", email = ""), client.me().user)
        assertNull(store.userName)
        assertNull(store.userEmail)
    }

    @Test
    fun `a sign-in with a null profile keeps the address it was made with`() = runBlocking<Unit> {
        answers["/auth/v1/verify"] =
            nullRow("access_token" to "\"access-B\"", "user" to nullRow("id" to "\"user-B\"", "user_metadata" to nullRow()))
        answers["/rest/v1/profiles"] = "[${nullRow()}]"

        val answer = client.verifyOTP("b@example.test", "123456")

        assertEquals(UserDTO(id = "user-B", name = "", email = "b@example.test"), answer.user)
        assertNull("no refresh token, not one called null", store.snapshot()!!.refreshToken)
        assertNull(store.userName)
    }

    @Test
    fun `a browser sign-in with a null profile`() = runBlocking<Unit> {
        answers["/auth/v1/token"] = nullRow(
            "access_token" to "\"access-C\"",
            "refresh_token" to "\"refresh-C\"",
            "user" to nullRow("id" to "\"user-C\"", "user_metadata" to nullRow()),
        )

        client.exchangeOAuthCode("code", "verifier", store.beginAuthAttempt())

        assertEquals("user-C", store.snapshot()!!.userId)
        assertEquals("", store.userName)
        assertEquals("", store.userEmail)
    }

    @Test
    fun `a browser sign-in without a name uses the full name`() = runBlocking<Unit> {
        answers["/auth/v1/token"] = nullRow(
            "access_token" to "\"access-E\"",
            "refresh_token" to "\"refresh-E\"",
            "user" to nullRow("id" to "\"user-E\"", "user_metadata" to nullRow("full_name" to "\"Example Person\"")),
        )

        client.exchangeOAuthCode("code", "verifier", store.beginAuthAttempt())

        assertEquals("Example Person", store.userName)
    }

    @Test
    fun `a browser sign-in without a refresh token is no sign-in`() = runBlocking<Unit> {
        answers["/auth/v1/token"] = nullRow(
            "access_token" to "\"access-F\"",
            "user" to nullRow("id" to "\"user-F\""),
        )

        try {
            client.exchangeOAuthCode("code", "verifier", store.beginAuthAttempt())
            fail("signed in with a refresh token called null")
        } catch (e: ApiError.Http) {
            // expected
        }
        assertNull(store.snapshot())
    }

    @Test
    fun `null tokens are no sign-in`() = runBlocking<Unit> {
        answers["/auth/v1/"] = nullRow("user" to nullRow("id" to "\"user-D\""))

        for (attempt in listOf<suspend () -> Unit>(
            { client.verifyOTP("d@example.test", "123456") },
            { client.signInWithPassword("d@example.test", "pass") },
            { client.exchangeOAuthCode("code", "verifier", store.beginAuthAttempt()) },
        )) {
            try {
                attempt()
                fail("signed in with a token called null")
            } catch (e: ApiError.Http) {
                // expected
            }
            assertNull(store.snapshot())
        }
    }

    @Test
    fun `linked accounts`() = runBlocking<Unit> {
        signIn()
        val fromId = nullRow("id" to "\"i-1\"", "provider" to "\"github\"", "identity_data" to nullRow())
        answers["/auth/v1/user"] = nullRow("identities" to "[null,${nullRow()},$fromId]")

        // A row without an id cannot be unlinked: left out, as when the key is missing.
        assertEquals(listOf(UserIdentity(id = "i-1", provider = "github", email = null, createdAt = null)), client.userIdentities())
    }

    @Test
    fun `a null link address is an error, not an address called null`() = runBlocking<Unit> {
        signIn()
        answers["/auth/v1/user/identities/authorize"] = nullRow()

        try {
            val link = client.linkIdentityAuthorizeUrl("github")
            fail("opened ${link.first}")
        } catch (e: ApiError.Http) {
            // expected
        }
    }

    @Test
    fun `a name an older version stored as the word null is not shown`() {
        val prefs = InMemorySharedPreferences()
        TokenStore(prefs).installSession("access-A", "refresh-A", "user-A", userName = "null", userEmail = "null")

        val afterUpdate = TokenStore(prefs)

        assertNull(afterUpdate.userName)
        assertNull(afterUpdate.userEmail)
        assertEquals("access-A", afterUpdate.snapshot()!!.accessToken)
    }

    // ── exports ─────────────────────────────────────────

    @Test
    fun `exported CSV cells`() = runBlocking<Unit> {
        signIn()
        answers["/rest/v1/sessions"] = "[${nullRow("devices" to nullRow())}]"
        answers["/rest/v1/rpc/provider_summary"] = "[${nullRow()}]"
        answers["/rest/v1/alerts"] = "[${nullRow()}]"
        answers["/rest/v1/rpc/get_daily_usage"] = "[${nullRow("metric_date" to "\"2026-01-02\"", "provider" to "\"Claude\"")}]"
        val cache = Files.createTempDirectory("cache").toFile()
        val context = mockk<Context> { every { cacheDir } returns cache }
        try {
            val files: List<File?> = listOf(
                ExportUtil.exportSessionsCSV(context, client.sessions()),
                ExportUtil.exportProviderSummaryCSV(context, client.providers()),
                ExportUtil.exportAlertsCSV(context, client.alerts()),
                ExportUtil.exportCostReportCSV(context, client.dailyUsage()),
            )

            for (file in files) {
                val lines = file!!.readLines()
                assertEquals("${file.name}: a header and one row", 2, lines.size)
                assertFalse("${file.name}: ${lines[1]}", lines[1].contains("null", ignoreCase = true))
            }
        } finally {
            cache.deleteRecursively()
        }
    }
}
