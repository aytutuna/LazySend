package com.lazysend.lazysend.scan

import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.nio.ByteBuffer
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.lazy_scan_ffi.LiveScanner
import uniffi.lazy_scan_ffi.Scanner

// What a full-size camera frame costs to hand to the scanner: copied whole across the binding (how it was done), or made small
// first (`ScanFrameFeed.small`). The scanner has no corner model here, so the time is the frame's handling alone. Prints
// FRAMEFEED lines with the time per frame and how far the process's peak memory (VmHWM) rose.
@RunWith(AndroidJUnit4::class)
class FrameFeedCostTest {
    private fun peakKb(): Long =
        File("/proc/self/status").readLines().first { it.startsWith("VmHWM") }.filter { it.isDigit() }.toLong()

    private fun run(label: String, width: Int, height: Int, hand: (ByteBuffer, LiveScanner, Double) -> Unit) {
        val buffer = ByteBuffer.allocateDirect(width * height * 4)
        val live = LiveScanner(Scanner())
        val before = peakKb()
        var total = 0L
        repeat(20) { round ->
            val started = System.nanoTime()
            hand(buffer, live, round * 100.0)
            total += System.nanoTime() - started
        }
        val line = "FRAMEFEED %s %dx%d: %.1f ms a frame, peak memory +%d MB".format(label, width, height, total / 20 / 1e6, (peakKb() - before) / 1024)
        Log.i("FRAMEFEED", line)
        println(line)
    }

    private fun whole(buffer: ByteBuffer, live: LiveScanner, t: Double, width: Int, height: Int) {
        buffer.rewind()
        val bytes = ByteArray(buffer.remaining()).also { buffer.get(it) }
        live.process(bytes, width.toUInt(), height.toUInt(), (width * 4).toUInt(), 90, t)
    }

    private fun small(buffer: ByteBuffer, live: LiveScanner, t: Double, width: Int, height: Int) {
        val frame = ScanFrameFeed.small(buffer, width, height, width * 4)!!
        live.process(frame.bytes, frame.width.toUInt(), frame.height.toUInt(), (frame.width * 4).toUInt(), 90, t)
    }

    @Test fun aFrameCopiedWhole1920() = run("whole", 1920, 1440) { b, l, t -> whole(b, l, t, 1920, 1440) }

    @Test fun aFrameMadeSmall1920() = run("small", 1920, 1440) { b, l, t -> small(b, l, t, 1920, 1440) }

    @Test fun aFrameCopiedWhole12MP() = run("whole", 4032, 3024) { b, l, t -> whole(b, l, t, 4032, 3024) }

    @Test fun aFrameMadeSmall12MP() = run("small", 4032, 3024) { b, l, t -> small(b, l, t, 4032, 3024) }
}
