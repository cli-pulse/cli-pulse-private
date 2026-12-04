package com.clipulse.android.ui.common

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * From the moment a browser is opened until the app's screen is in front again ([changed] gets
 * true, then false). startActivity returns before the browser covers the screen, and a second
 * tap in that gap opened a second tab, whose flow replaced the first one's: the server then
 * refused the first tab's code.
 *
 * Ends when the screen resumes, or after [WAIT_MS]: in split screen this screen never pauses,
 * and the button must not stay dead. Main thread only.
 */
internal class BrowserTrip(private val scope: CoroutineScope, private val changed: (Boolean) -> Unit) {
    private var wait: Job? = null

    fun started() {
        wait?.cancel()
        changed(true)
        wait = scope.launch {
            delay(WAIT_MS)
            changed(false)
        }
    }

    fun ended() {
        wait?.cancel()
        wait = null
        changed(false)
    }

    internal companion object {
        const val WAIT_MS = 2_000L
    }
}
