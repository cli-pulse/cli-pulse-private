package com.clipulse.android.data.remote

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/** send-webhook's 2xx answers (backend/supabase/functions/send-webhook/index.ts). */
class WebhookTestResultTest {

    private fun from(json: String) = WebhookTestResult.from(JSONObject(json))

    @Test
    fun `sent`() {
        assertEquals(WebhookTestResult.Sent, from("""{"sent":true}"""))
        assertEquals(WebhookTestResult.Sent, from("{}"))
    }

    @Test
    fun `skipped for no webhook`() =
        assertEquals(WebhookTestResult.NotConfigured, from("""{"skipped":true,"reason":"webhook not configured"}"""))

    @Test
    fun `skipped by the event filter`() =
        assertEquals(WebhookTestResult.Filtered, from("""{"skipped":true,"reason":"filtered"}"""))

    @Test
    fun `skipped for a reason this version does not know`() {
        assertEquals(WebhookTestResult.NotSent, from("""{"skipped":true,"reason":"dedup (server trigger already enqueued)"}"""))
        assertEquals(WebhookTestResult.NotSent, from("""{"skipped":true}"""))
    }
}
