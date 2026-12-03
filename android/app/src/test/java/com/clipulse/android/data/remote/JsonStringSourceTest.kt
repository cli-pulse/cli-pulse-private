package com.clipulse.android.data.remote

import com.clipulse.android.repoFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JSON strings are read through JsonStrings.kt only: org.json's own getters return the word
 * "null" for a JSON null on a device. Checks the sources, comments included.
 */
class JsonStringSourceTest {

    private val reader = "data/remote/JsonStrings.kt"
    private val root = repoFile("src/main/java/com/clipulse/android")
    private val sources: Map<String, String> = root.walkTopDown()
        .filter { it.isFile && it.extension == "kt" }
        .associate { it.relativeTo(root).invariantSeparatorsPath to it.readText() }

    private fun filesWith(pattern: Regex): List<String> = sources.filterValues { pattern.containsMatchIn(it) }.keys.sorted()

    @Test
    fun `the scan sees the app's sources`() {
        assertTrue("found ${sources.size} files", sources.size > 80)
        assertTrue("data/remote/SupabaseClient.kt" in sources)
    }

    @Test
    fun `only the reader uses optString`() {
        assertEquals(listOf(reader), filesWith(Regex("""\boptString\b""")))
    }

    @Test
    fun `no other file that uses org json calls getString`() {
        // SharedPreferences and resources have a getString too: files without org.json are not checked.
        val usesJson = filesWith(Regex("""\borg\.json\b"""))
        assertTrue("found $usesJson", usesJson.size > 20)
        assertEquals(listOf(reader), filesWith(Regex("""\bgetString\s*\(""")).filter { it in usesJson })
    }

    @Test
    fun `no file reads a JSON string by its key with getString`() {
        // A file can get a JSONObject from a function without naming org.json. With a literal key
        // and nothing else, getString is JSON's, or a navigation argument's.
        assertEquals(emptyList<String>(), filesWith(Regex("""(?<!\barguments\?\.)\bgetString\s*\(\s*"[^"]*"\s*\)""")))
    }

    @Test
    fun `no file turns an untyped JSON value into text`() {
        // JSONObject.NULL's text is the word "null" too.
        val value = """\.\s*(?:opt|get)\s*\(\s*"[^"]*"\s*\)"""
        assertEquals(emptyList<String>(), filesWith(Regex("""$value\s*\??\.\s*toString\s*\(|\$\{[^{}]*$value\s*\}""")))
    }
}
