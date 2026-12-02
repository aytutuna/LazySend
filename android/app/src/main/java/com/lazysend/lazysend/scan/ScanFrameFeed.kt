package com.lazysend.lazysend.scan

import android.graphics.PixelFormat
import android.util.Log
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import uniffi.lazy_scan_ffi.LiveScannerInterface

/**
 * The camera's live frames for the page outline: each RGBA frame of CameraX's ImageAnalysis is handed to the scanner (made small,
 * searched whole by the corner model and followed by the tracker, all in the Rust core) on [executor], so the main thread never
 * waits for a model run. Bind it with `ImageAnalysis.Builder().setOutputImageFormat(OUTPUT_IMAGE_FORMAT_RGBA_8888)`
 * and `setBackpressureStrategy(STRATEGY_KEEP_ONLY_LATEST)`, then `setAnalyzer(feed.executor, feed)`. The analyzer takes one frame at
 * a time, so frames that come while one is being worked on are dropped by CameraX (the latest is kept), and frames that come
 * sooner than the tracker wants one after the last handed over are passed over before any work.
 *
 * Coordinates: the frame, and so every outline the tracker gives (`LiveQuadUpdate.outline`, shares 0..1 of the frame), is as
 * the sensor gives it, not turned for the screen; `ImageInfo.rotationDegrees` is the clockwise turn that makes it upright. The model
 * sees the frame turned upright; `OutlineMapping` maps an outline to the view.
 */
class ScanFrameFeed(
    private val live: LiveScannerInterface,
    /** True while the phone is warm, which slows the frames down. */
    private val warm: () -> Boolean = { false },
) : ImageAnalysis.Analyzer {
    val executor: ExecutorService = Executors.newSingleThreadExecutor { task ->
        Thread(task, "scan-frames").apply { isDaemon = true }
    }
    private val lock = Any()
    private var deliver: ((LiveQuadUpdate) -> Unit)? = null

    /** Counts starts and stops, so a frame that was being worked on before a stop is not handed over after it. */
    private var generation = 0

    fun start(deliver: (LiveQuadUpdate) -> Unit) {
        synchronized(lock) {
            this.deliver = deliver
            generation++
        }
    }

    fun stop() {
        synchronized(lock) {
            deliver = null
            generation++
        }
    }

    fun close() {
        stop()
        executor.shutdown()
    }

    override fun analyze(image: ImageProxy) {
        try {
            val ms = image.imageInfo.timestamp / 1_000_000.0
            val plane = image.planes.firstOrNull()
            if (image.format != PixelFormat.RGBA_8888 || plane == null || plane.pixelStride != 4 || !due(ms)) return
            val small = small(plane.buffer, image.width, image.height, plane.rowStride) ?: return
            handle(small.bytes, small.width, small.height, small.width * 4, image.imageInfo.rotationDegrees, ms)
        } finally {
            image.close()
        }
    }

    /** Whether a frame at [ms] is wanted: a feed that is started, and the tracker's gap since the last one searched passed. */
    private fun due(ms: Double): Boolean = synchronized(lock) { deliver != null } && live.due(ms, warm())

    /** A frame's RGBA [bytes] (rows [rowStride] bytes apart, which may be more than the row needs) searched for its page. */
    internal fun handle(bytes: ByteArray, width: Int, height: Int, rowStride: Int, rotationDegrees: Int, ms: Double) {
        val started = synchronized(lock) { generation }
        val update = try {
            live.process(bytes, width.toUInt(), height.toUInt(), rowStride.toUInt(), rotationDegrees, ms)
        } catch (e: Exception) {
            Log.e("ScanFrameFeed", "A frame was not read", e)
            null
        } ?: return
        val handler = synchronized(lock) { if (generation == started) deliver else null }
        handler?.invoke(update.toQuadUpdate())
    }

    /** A frame made small enough for the tracker: its RGBA [bytes], [width] x [height], rows [width] * 4 bytes apart. */
    internal class Small(val bytes: ByteArray, val width: Int, val height: Int)

    internal companion object {
        /** The long side the tracker looks at, as in the scanner's ANALYSIS_LONG_SIDE. */
        const val ANALYSIS_LONG_SIDE = 480

        /**
         * The frame in [buffer] (RGBA, rows [rowStride] bytes apart) made small before it crosses into the Rust core, which would
         * otherwise copy the whole frame several times (12 MP is 48 MB). The frame is split into blocks of `step` x `step` pixels
         * (the smallest whole number that brings the long side to at most [ANALYSIS_LONG_SIDE]) and each block gives one pixel, the
         * mean of four of its pixels, as the scanner's own downscaling does. Null when the sizes do not add up.
         */
        fun small(buffer: ByteBuffer, width: Int, height: Int, rowStride: Int): Small? {
            if (width <= 0 || height <= 0 || rowStride < width * 4 || buffer.limit() < rowStride * (height - 1) + width * 4) return null
            val step = maxOf((maxOf(width, height) + ANALYSIS_LONG_SIDE - 1) / ANALYSIS_LONG_SIDE, 1)
            val outWidth = maxOf(width / step, 1)
            val outHeight = maxOf(height / step, 1)
            val near = step / 4
            val far = 3 * step / 4
            val out = ByteArray(outWidth * outHeight * 4)
            for (oy in 0 until outHeight) {
                val y0 = minOf(oy * step + near, height - 1) * rowStride
                val y1 = minOf(oy * step + far, height - 1) * rowStride
                for (ox in 0 until outWidth) {
                    val x0 = minOf(ox * step + near, width - 1) * 4
                    val x1 = minOf(ox * step + far, width - 1) * 4
                    val o = (oy * outWidth + ox) * 4
                    for (c in 0 until 3) {
                        val sum = (buffer.get(y0 + x0 + c).toInt() and 0xFF) + (buffer.get(y0 + x1 + c).toInt() and 0xFF) +
                            (buffer.get(y1 + x0 + c).toInt() and 0xFF) + (buffer.get(y1 + x1 + c).toInt() and 0xFF)
                        out[o + c] = ((sum + 2) / 4).toByte()
                    }
                    out[o + 3] = -1
                }
            }
            return Small(out, outWidth, outHeight)
        }
    }
}
