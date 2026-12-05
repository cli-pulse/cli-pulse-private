package com.clipulse.android.ui.common

/**
 * The order of one list screen's loads. Two can be out at once: "Check again", or a pull to
 * refresh, while the automatic check runs. Answers come back in any order. Without this the last
 * one to arrive was shown, so an older empty answer replaced the rows a newer load had just shown.
 *
 * Each load takes the next number as it starts ([next]). Once a newer one has worked and is shown,
 * an older one changes nothing: not the rows, the setup card or the error ([claim], [newerShown]).
 * A newer one that failed has shown nothing that an older one's rows could cover, so those are
 * still shown. Each load shows the rows it fetched itself, so the numbers are all it takes.
 * Overview keeps the same two numbers itself. Main thread only.
 */
class LoadOrder {
    private var started = 0
    private var newestShown = 0

    /** The number of a load that starts now. */
    fun next(): Int = ++started

    /**
     * Whether load [number] may show its answer: no newer load has been shown. When it may, it is
     * the newest shown from now on.
     */
    fun claim(number: Int): Boolean {
        if (number < newestShown) return false
        newestShown = number
        return true
    }

    /** A newer load than [number] is shown. Then [number]'s error must not cover its rows. */
    fun newerShown(number: Int): Boolean = number < newestShown
}
