package com.clipulse.android.ui.login

/** The last sign-in code the form asked for: the address it went to, and when. */
internal data class SentCode(val email: String, val sentAtMillis: Long) {

    fun isFor(address: String): Boolean = email.equals(address.trim(), ignoreCase = true)

    /** Supabase Auth takes an emailed code for an hour. A clock set back since makes it unusable. */
    fun isUsable(nowMillis: Long): Boolean = nowMillis - sentAtMillis in 0 until LIFETIME_MS

    internal companion object {
        const val LIFETIME_MS = 60 * 60 * 1000L
    }
}
