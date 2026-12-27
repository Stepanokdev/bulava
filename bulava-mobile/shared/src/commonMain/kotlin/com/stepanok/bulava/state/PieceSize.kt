package com.stepanok.bulava.state

/**
 * How much of a file to ask for or send at a time. On a home network the largest piece at once; on
 * a mobile one it starts small and follows what the network turns out to carry, so that a piece
 * takes a couple of seconds: little is lost when the way breaks, and a tap is answered in between.
 */
internal class PieceSize(private val largest: Int, away: Boolean, private val now: () -> Long) {
    var size: Int = if (away) minOf(START, largest) else largest
        private set

    suspend fun <T> timed(piece: suspend () -> T): T {
        val began = now()
        val result = piece()
        val took = now() - began
        when {
            took < 1_000 -> size = minOf(size * 2, largest)
            took > 4_000 -> size = maxOf(size / 2, SMALLEST)
        }
        return result
    }

    companion object {
        const val SMALLEST = 16 * 1024
        const val START = 32 * 1024
        const val LARGEST = 512 * 1024
    }
}
