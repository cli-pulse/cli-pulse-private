package com.clipulse.android.data.remote

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/**
 * Mirror of `OAuthCallbackParserTests` in CLIPulseCore (Swift). Both parsers
 * must classify the same Supabase callbacks identically so iOS and Android
 * surface the same UX on success, cancel and error.
 */
class OAuthCallbackParserTest {

    @Test
    fun `a code alone on the query is a success`() {
        val result = OAuthCallbackParser.parseEncoded(query = "code=abc123", fragment = null)
        assertEquals(OAuthCallbackResult.Success(code = "abc123"), result)
    }

    @Test
    fun `a code alone on the fragment is a success`() {
        val result = OAuthCallbackParser.parseEncoded(query = null, fragment = "code=abc123")
        assertEquals(OAuthCallbackResult.Success(code = "abc123"), result)
    }

    /** 1.63 and earlier sent a state of their own: their callback may arrive after the update. */
    @Test
    fun `a state beside the code is ignored, whatever its value`() {
        for (query in listOf("code=abc123&state=xyz789", "state=other&code=abc123", "code=abc123&state=")) {
            val result = OAuthCallbackParser.parseEncoded(query = query, fragment = null)
            assertEquals(query, OAuthCallbackResult.Success(code = "abc123"), result)
        }
    }

    @Test
    fun `access_denied on query is cancelled`() {
        val result = OAuthCallbackParser.parseEncoded(
            query = "error=access_denied&error_description=User%20denied",
            fragment = null,
        )
        assertEquals(OAuthCallbackResult.Cancelled, result)
    }

    @Test
    fun `access_denied on fragment is cancelled`() {
        val result = OAuthCallbackParser.parseEncoded(
            query = null,
            fragment = "error=access_denied&error_description=User%20denied",
        )
        assertEquals(OAuthCallbackResult.Cancelled, result)
    }

    @Test
    fun `generic error passes through as failed`() {
        val result = OAuthCallbackParser.parseEncoded(
            query = "error=server_error&error_description=Boom",
            fragment = null,
        )
        assertEquals(OAuthCallbackResult.Failed("Boom"), result)
    }

    @Test
    fun `a state without a code is failed`() {
        for (query in listOf("state=abc", "code=&state=abc")) {
            val result = OAuthCallbackParser.parseEncoded(query = query, fragment = null)
            assertEquals(query, OAuthCallbackResult.Failed("no OAuth parameters in callback"), result)
        }
    }

    @Test
    fun `does not synthesize success by mixing query and fragment`() {
        // Query contains a recognised OAuth param (`error`) → query is authoritative,
        // the `code` on the fragment is ignored.
        val result = OAuthCallbackParser.parseEncoded(
            query = "error=server_error",
            fragment = "code=abc",
        )
        assertEquals(OAuthCallbackResult.Failed("server_error"), result)
    }

    @Test
    fun `an error beside a code does not leak the code`() {
        val result = OAuthCallbackParser.parseEncoded(query = "error=server_error&code=leaky-code", fragment = null)
        val description = (result as OAuthCallbackResult.Failed).description
        assertFalse("Failed description must not echo the raw code", description.contains("leaky-code"))
    }

    @Test
    fun `error beats code defence in depth`() {
        val result = OAuthCallbackParser.parseEncoded(
            query = "error=server_error&error_description=boom&code=ignored&state=s",
            fragment = null,
        )
        assertEquals(OAuthCallbackResult.Failed("boom"), result)
    }

    @Test
    fun `unknown response falls back without echoing url`() {
        val result = OAuthCallbackParser.parseEncoded(query = null, fragment = null)
        assertEquals(OAuthCallbackResult.Failed("no OAuth parameters in callback"), result)
    }

    @Test
    fun `percent encoded error description is decoded`() {
        val result = OAuthCallbackParser.parseEncoded(
            query = "error=server_error&error_description=Temporarily%20unavailable",
            fragment = null,
        )
        assertEquals(OAuthCallbackResult.Failed("Temporarily unavailable"), result)
    }
}
