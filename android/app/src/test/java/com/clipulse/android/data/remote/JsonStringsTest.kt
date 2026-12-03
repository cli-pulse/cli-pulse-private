package com.clipulse.android.data.remote

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class JsonStringsTest {

    private val json = JSONObject("""{"null":null,"text":"a b","blank":" ","empty":"","number":7,"flag":true,"word":"null"}""")

    @Test
    fun `these tests run on a device's org json`() {
        assertEquals("null", json.optString("null"))
        assertEquals("null", json.optString("null", "fallback"))
        assertEquals("null", json.getString("null"))
        assertEquals("null", JSONArray("[null]").getString(0))
    }

    @Test
    fun `a null is read as a missing key`() {
        for (key in listOf("null", "missing")) {
            assertEquals("", json.string(key))
            assertEquals("fallback", json.string(key, "fallback"))
            assertNull(json.stringOrNull(key))
            assertNull(json.rawStringOrNull(key))
        }
    }

    @Test
    fun `everything else is read as before`() {
        for (key in listOf("text", "blank", "empty", "number", "flag", "word")) {
            assertEquals(json.optString(key), json.string(key, "fallback"))
            assertEquals(json.optString(key), json.rawStringOrNull(key))
        }
        assertEquals("7", json.stringOrNull("number"))
        assertEquals("null", json.stringOrNull("word"))
        assertNull(json.stringOrNull("blank"))
        assertNull(json.stringOrNull("empty"))
    }

    @Test
    fun `an array's nulls are left out`() {
        assertEquals(listOf("a", "", "7"), JSONArray("""["a",null,"",7]""").nonNullStrings())
        assertEquals(listOf("x", "y"), JSONArray("""[{"id":"x"},null,{"id":"y"}]""").nonNullObjects().map { it.string("id") })
        assertThrows(JSONException::class.java) { JSONArray("""[{"id":"x"},3]""").nonNullObjects() }
    }

    @Test
    fun `the word null alone is dropped where an older version may have saved it`() {
        assertNull("null".unlessNullWord())
        assertEquals("Null", "Null".unlessNullWord())
        assertNull("Null".unlessNullWord(ignoreCase = true))
        assertEquals("nullable", "nullable".unlessNullWord(ignoreCase = true))
        assertEquals("", "".unlessNullWord())
    }
}
