package com.clipulse.android.data.collector

import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Provider answers whose fields are JSON nulls, on a device's org.json (see JsonStringsTest).
 * The sync uploads a collector's plan and reset time, so the word "null" must not get there.
 */
class CollectorNullsTest {

    private lateinit var server: MockWebServer
    private val baseUrl get() = server.url("/").toString().trimEnd('/')

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    private fun answer(body: String) = server.enqueue(MockResponse().setBody(body))

    @Test
    fun `Codex`() = runTest {
        answer("""{"plan_type":null,"rate_limit":{"primary_window":{"used_percent":null,"reset_at":null},"secondary_window":null},"credits":null}""")

        val result = CodexCollector(baseUrl).collect("token")

        assertNull(result.planType)
        assertNull(result.resetTime)
        assertEquals(listOf(CollectorTier("5h Window", 100, 100, null)), result.tiers)
    }

    @Test
    fun `Claude`() = runTest {
        answer("""{"plan_type":null,"five_hour":{"utilization":null,"resets_at":null}}""")
        answer("""{"plan_type":null,"usage_windows":[null,{"window_name":null,"limit":10,"used":null,"reset_time":null}]}""")

        val nested = ClaudeCollector(baseUrl).collect("token")
        val legacy = ClaudeCollector(baseUrl).collect("token")

        assertNull(nested.planType)
        assertEquals(listOf(CollectorTier("5h Window", 100, 100, null)), nested.tiers)
        assertNull(legacy.planType)
        assertEquals(listOf(CollectorTier("Window", 10, 10, null)), legacy.tiers)
    }

    @Test
    fun `Gemini`() = runTest {
        answer("""{"subscriptionPlanType":null}""")
        answer("""{"quotaBuckets":[null,{"quotaBucketName":null,"remainingFraction":null,"resetTime":null}]}""")

        val result = GeminiCollector(baseUrl).collect("token")

        assertNull(result.planType)
        assertNull(result.resetTime)
        assertEquals(listOf(CollectorTier("Quota", 100, 100, null)), result.tiers)
    }

    @Test
    fun `GLM`() = runTest {
        answer("""{"data":{"balance":5,"currency":null}}""")

        val status = GLMCollector(baseUrl).collect("key").statusText

        assertTrue(status, status.endsWith(" CNY remaining"))
    }

    @Test
    fun `Ollama`() = runTest {
        answer("""{"models":[null,{"name":null},{"name":"llama"}]}""")
        answer("""{"models":null}""")

        assertEquals("1 models installed", OllamaCollector().collect(baseUrl).statusText)
    }
}
