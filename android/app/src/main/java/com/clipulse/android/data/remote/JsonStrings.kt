package com.clipulse.android.data.remote

import org.json.JSONArray
import org.json.JSONObject

/*
 * The only place that reads a string out of JSON (JsonStringSourceTest checks the sources).
 *
 * On a device, org.json's string getters return the word "null" for a JSON null, with or
 * without a fallback. These readers treat a null like a missing key. Everything else is as
 * org.json has it: a number or a boolean is returned as its text, a blank string as it is.
 */

/** The string at [key], blank or not; null when it is missing or a JSON null. */
internal fun JSONObject.rawStringOrNull(key: String): String? = if (isNull(key)) null else optString(key)

/** The string at [key]; [fallback] when it is missing or a JSON null. */
internal fun JSONObject.string(key: String, fallback: String = ""): String = rawStringOrNull(key) ?: fallback

/** The string at [key]; null when it is missing, a JSON null or blank. */
internal fun JSONObject.stringOrNull(key: String): String? = rawStringOrNull(key)?.takeIf { it.isNotBlank() }

/** The array's strings, without its nulls. */
internal fun JSONArray.nonNullStrings(): List<String> =
    (0 until length()).filterNot { isNull(it) }.map { getString(it) }

/** The array's objects, without its nulls. Anything else that is not an object still throws. */
internal fun JSONArray.nonNullObjects(): List<JSONObject> =
    (0 until length()).filterNot { isNull(it) }.map { getJSONObject(it) }

/**
 * This text, or null when it is the word "null". Only for a value an older version may have
 * read from a JSON null as that word and saved again, here or on the server.
 */
internal fun String.unlessNullWord(ignoreCase: Boolean = false): String? =
    takeUnless { it.equals("null", ignoreCase) }
