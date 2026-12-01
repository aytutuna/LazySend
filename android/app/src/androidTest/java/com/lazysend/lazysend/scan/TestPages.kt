package com.lazysend.lazysend.scan

/**
 * What the page fixtures are drawn with: integer arithmetic only and one xorshift32 generator, so a
 * fixture is the same pixels on every run (the checksums in the tests pin them).
 */
object TestPages {
    /** xorshift32 (13, 17, 5). */
    class Rng(seed: Long) {
        private var state: Int = if (seed.toInt() == 0) 1 else seed.toInt()

        fun next(): Int {
            state = state xor (state shl 13)
            state = state xor (state ushr 17)
            state = state xor (state shl 5)
            return state
        }

        /** 0 until n. */
        fun below(n: Int): Int = ((next().toLong() and 0xFFFFFFFFL) % n).toInt()

        /** Scanner noise: the sum of four uniform 0..6 values minus 12 (sigma = 4 levels). */
        fun noise(): Int {
            val a = below(7)
            val b = below(7)
            val c = below(7)
            val d = below(7)
            return a + b + c + d - 12
        }
    }

    fun clamp(value: Int): Int = minOf(255, maxOf(0, value))
}
