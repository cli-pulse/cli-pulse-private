package com.clipulse.android.ui.login

import org.junit.Assert.assertEquals
import org.junit.Test

class SentCodeTest {

    private val sentAt = 1_800_000_000_000L
    private val code = SentCode("user-2@example.test", sentAt)

    @Test
    fun `a code is usable for an hour after it was sent`() {
        val table = listOf(
            0L to true,
            (60 * 60 - 1) * 1000L to true,
            60 * 60 * 1000L - 1 to true,
            60 * 60 * 1000L to false,
            24 * 60 * 60 * 1000L to false,
            -1L to false, // the clock was set back
            -1000L to false,
        )
        for ((age, usable) in table) {
            assertEquals("$age ms after it was sent", usable, code.isUsable(sentAt + age))
        }
    }

    @Test
    fun `an address is the same in any case and with spaces around it`() {
        val table = mapOf(
            "user-2@example.test" to true,
            "User-2@Example.TEST" to true,
            "  user-2@example.test " to true,
            "user-2@exmaple.test" to false,
            "user-22@example.test" to false,
            "" to false,
        )
        for ((address, same) in table) assertEquals("\"$address\"", same, code.isFor(address))
    }
}
