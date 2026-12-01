package com.clipulse.android.data.remote

import org.json.JSONObject

/**
 * What our server did with a test webhook (send-webhook's 2xx answer). A delivery the
 * webhook's own server refused, or any other error, is thrown as [ApiError.Http] instead.
 */
sealed class WebhookTestResult {
    data object Sent : WebhookTestResult()

    /** Not sent: the account has no webhook URL saved (or webhooks are off). */
    data object NotConfigured : WebhookTestResult()

    /** Not sent: the account's event filter leaves the test alert out. */
    data object Filtered : WebhookTestResult()

    /** Not sent, for a reason this version does not know. */
    data object NotSent : WebhookTestResult()

    companion object {
        /** `{"sent": true}`, or `{"skipped": true, "reason": "webhook not configured" | "filtered" | …}`. */
        fun from(body: JSONObject): WebhookTestResult {
            if (!body.optBoolean("skipped", false)) return Sent
            return when (body.optString("reason")) {
                "webhook not configured" -> NotConfigured
                "filtered" -> Filtered
                else -> NotSent
            }
        }
    }
}
