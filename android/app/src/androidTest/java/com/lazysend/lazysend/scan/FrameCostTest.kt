package com.lazysend.lazysend.scan

import android.graphics.Bitmap
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.nio.ByteBuffer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.lazy_scan_ffi.LiveScanner

// What one live frame costs on the device: the corner model on the small frame, then the tracker, in one call of the core.
// Prints FRAMECOST lines.
@RunWith(AndroidJUnit4::class)
class FrameCostTest {
    private fun cost(live: LiveScanner, frames: List<RgbaImage>, label: String) {
        var total = 0L
        var counted = 0
        var t = 0.0
        for (round in 0 until 60) {
            val frame = frames[round % frames.size]
            val started = System.nanoTime()
            live.process(frame.pixels, frame.width.toUInt(), frame.height.toUInt(), (frame.width * 4).toUInt(), 0, t)
            val took = System.nanoTime() - started
            t += 100.0
            if (round >= 10) {
                total += took
                counted++
            }
        }
        val line = "FRAMECOST %s: per frame %.1f ms over %d frames".format(label, total / counted / 1e6, counted)
        Log.i("FRAMECOST", line)
        println(line)
    }

    @Test
    fun aLiveFrameCost() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val assets = instrumentation.context.assets
        val entries = Json.parseToJsonElement(assets.open("corners.json").use { it.readBytes().decodeToString() }).jsonArray
        val photos = entries.take(6).map { entry ->
            PhotoReader.decode(assets.open(entry.jsonObject["file"]!!.jsonPrimitive.content).use { it.readBytes() })!!
        }
        // The same pictures made 480 pixels long, the size the tracker looks at, and as a camera hands them over whole.
        val small = photos.map { photo ->
            val step = (maxOf(photo.width, photo.height) + 479) / 480
            val bitmap = Bitmap.createBitmap(photo.width, photo.height, Bitmap.Config.ARGB_8888)
            bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(photo.pixels))
            val scaled = Bitmap.createScaledBitmap(bitmap, photo.width / step, photo.height / step, true)
            val pixels = ByteBuffer.allocate(scaled.width * scaled.height * 4)
            scaled.copyPixelsToBuffer(pixels)
            RgbaImage(scaled.width, scaled.height, pixels.array())
        }
        for (pass in 1..3) {
            cost(LiveScanner(Scanners.create(instrumentation.targetContext)), small, "pass $pass, frames of ${small[0].width}x${small[0].height}")
        }
        for (pass in 1..3) {
            cost(LiveScanner(Scanners.create(instrumentation.targetContext)), photos, "pass $pass, whole photos of ${photos[0].width}x${photos[0].height}")
        }
    }
}
