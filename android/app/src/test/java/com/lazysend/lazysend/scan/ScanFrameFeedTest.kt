package com.lazysend.lazysend.scan

import android.graphics.Matrix
import android.graphics.PixelFormat
import android.graphics.Rect
import android.media.Image
import androidx.camera.core.ImageInfo
import androidx.camera.core.ImageProxy
import androidx.camera.core.impl.TagBundle
import androidx.camera.core.impl.utils.ExifData
import java.nio.ByteBuffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import uniffi.lazy_scan_ffi.CapturePlacement
import uniffi.lazy_scan_ffi.CaptureQuality
import uniffi.lazy_scan_ffi.CaptureState
import uniffi.lazy_scan_ffi.LiveScannerInterface
import uniffi.lazy_scan_ffi.LiveUpdate

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [36], application = android.app.Application::class)
class ScanFrameFeedTest {
    private class FakeImage(
        private val bytes: ByteArray,
        private val w: Int,
        private val h: Int,
        private val stride: Int,
        private val turn: Int,
        private val nanos: Long,
        private val pixelFormat: Int = PixelFormat.RGBA_8888,
    ) : ImageProxy {
        var closed = false

        override fun close() {
            closed = true
        }

        override fun getCropRect() = Rect(0, 0, w, h)

        override fun setCropRect(rect: Rect?) {}

        override fun getFormat() = pixelFormat

        override fun getHeight() = h

        override fun getWidth() = w

        override fun getPlanes(): Array<ImageProxy.PlaneProxy> = arrayOf(
            object : ImageProxy.PlaneProxy {
                override fun getRowStride() = stride

                override fun getPixelStride() = 4

                override fun getBuffer(): ByteBuffer = ByteBuffer.wrap(bytes)
            },
        )

        override fun getImageInfo(): ImageInfo = object : ImageInfo {
            override fun getTagBundle(): TagBundle = TagBundle.emptyBundle()

            override fun getTimestamp() = nanos

            override fun getRotationDegrees() = turn

            override fun populateExifData(exifBuilder: ExifData.Builder) {}

            override fun getSensorToBufferTransformMatrix() = Matrix()
        }

        @androidx.camera.core.ExperimentalGetImage
        override fun getImage(): Image? = null
    }

    /** A [w] x [h] frame whose pixel (x, y) is (x * 10, y * 10, 7) with [stride] bytes a row, the padding 99. */
    /** The scanner's side of the feed's calls: it passes frames over the way the tracker does and notes what it was asked. */
    private class FakeLive : LiveScannerInterface {
        var warmAsked = false
        var frames = ArrayList<Frame>()
        private var last: Double? = null

        class Frame(val bytes: ByteArray, val width: UInt, val height: UInt, val stride: UInt, val rotation: Int, val ms: Double)

        override fun due(timestampMs: Double, warm: Boolean): Boolean {
            warmAsked = warm
            val gap = if (warm) 225.0 else 90.0
            val before = last
            return before == null || timestampMs < before || timestampMs - before >= gap
        }

        override fun process(frame: ByteArray, width: UInt, height: UInt, rowStride: UInt, rotationDegrees: Int, timestampMs: Double): LiveUpdate? {
            last = timestampMs
            frames.add(Frame(frame, width, height, rowStride, rotationDegrees, timestampMs))
            return LiveUpdate(null, CaptureState.NO_PAGE, 0.0, timestampMs, false, false, CaptureQuality.GOOD, CapturePlacement.FINE, false)
        }

        override fun processBgra(frame: ByteArray, width: UInt, height: UInt, rowStride: UInt, rotationDegrees: Int, timestampMs: Double): LiveUpdate? = null

        override fun reset() {}

        override fun markCaptured() {}

        override fun rearm() {}

        override fun pause() {}
    }

    private fun frame(w: Int, h: Int, stride: Int): ByteArray {
        val bytes = ByteArray(stride * h) { 99 }
        for (y in 0 until h) {
            for (x in 0 until w) {
                val o = y * stride + x * 4
                bytes[o] = (x * 10).toByte()
                bytes[o + 1] = (y * 10).toByte()
                bytes[o + 2] = 7
                bytes[o + 3] = -1
            }
        }
        return bytes
    }

    @Test
    fun aFrameIsHandedOverAsTheSensorGaveItWithItsRowsTurnAndTime() {
        val live = FakeLive()
        val feed = ScanFrameFeed(live)
        var got: LiveQuadUpdate? = null
        feed.start { got = it }
        val bytes = frame(8, 4, 48)
        feed.handle(bytes, 8, 4, 48, 90, 1234.0)
        val sent = live.frames.single()
        assertArrayEquals(bytes, sent.bytes)
        assertEquals(listOf(8u, 4u, 48u), listOf(sent.width, sent.height, sent.stride))
        assertEquals(90, sent.rotation)
        assertEquals(1234.0, sent.ms, 0.0)
        assertEquals(1234.0, got!!.timestampMs, 0.0)
        assertEquals(CaptureState.NO_PAGE, got.state)
        assertNull(got.outline)
    }

    @Test
    fun aFrameWorkedOnWhenTheFeedStopsIsNotHandedOn() {
        val live = object : LiveScannerInterface by FakeLive() {
            lateinit var feed: ScanFrameFeed

            override fun process(frame: ByteArray, width: UInt, height: UInt, rowStride: UInt, rotationDegrees: Int, timestampMs: Double): LiveUpdate? {
                feed.stop()
                return LiveUpdate(null, CaptureState.NO_PAGE, 0.0, timestampMs, false, false, CaptureQuality.GOOD, CapturePlacement.FINE, false)
            }
        }
        val feed = ScanFrameFeed(live)
        live.feed = feed
        var count = 0
        feed.start { count++ }
        feed.handle(frame(8, 4, 32), 8, 4, 32, 0, 0.0)
        assertEquals(0, count)
    }

    @Test
    fun framesComeOnlyWhileStartedAndNotSoonerThanTheTrackerWantsThem() {
        val live = FakeLive()
        val feed = ScanFrameFeed(live)
        val bytes = frame(8, 4, 32)
        var count = 0
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_000_000_000))
        assertEquals(0, count)
        feed.start { count++ }
        val first = FakeImage(bytes, 8, 4, 32, 0, 1_000_000_000)
        feed.analyze(first)
        assertEquals(1, count)
        assertTrue(first.closed)
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_050_000_000))
        assertEquals(1, count)
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_100_000_000))
        assertEquals(2, count)
        // A clock that started over is not too soon.
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 500_000_000))
        assertEquals(3, count)
        feed.stop()
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 5_000_000_000))
        assertEquals(3, count)
    }

    @Test
    fun aWarmPhoneAsksForFewerFrames() {
        var warm = true
        val live = FakeLive()
        val feed = ScanFrameFeed(live) { warm }
        val bytes = frame(8, 4, 32)
        var count = 0
        feed.start { count++ }
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_000_000_000))
        assertTrue(live.warmAsked)
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_100_000_000))
        assertEquals(1, count)
        warm = false
        feed.analyze(FakeImage(bytes, 8, 4, 32, 0, 1_200_000_000))
        assertEquals(2, count)
    }

    @Test
    fun aFrameInAnotherFormatIsClosedAndPassedOver() {
        val feed = ScanFrameFeed(FakeLive())
        var count = 0
        feed.start { count++ }
        val yuv = FakeImage(ByteArray(64), 8, 4, 32, 0, 1_000_000_000, pixelFormat = 35)
        feed.analyze(yuv)
        assertEquals(0, count)
        assertTrue(yuv.closed)
    }

    /** An RGBA frame whose red is the column (mod 256), green the row times 10 and blue 7, rows padded by [pad] bytes. */
    private fun ramp(width: Int, height: Int, pad: Int): Pair<ByteBuffer, Int> {
        val rowStride = width * 4 + pad
        val bytes = ByteArray(rowStride * height) { 99 }
        for (y in 0 until height) for (x in 0 until width) {
            val o = y * rowStride + x * 4
            bytes[o] = (x % 256).toByte()
            bytes[o + 1] = (y * 10).toByte()
            bytes[o + 2] = 7
            bytes[o + 3] = -1
        }
        return ByteBuffer.wrap(bytes) to rowStride
    }

    private fun rgba(small: ScanFrameFeed.Small, x: Int, y: Int) =
        (0 until 4).map { small.bytes[(y * small.width + x) * 4 + it].toInt() and 0xFF }

    @Test
    fun aFrameThatNeedsStepTwoIsMadeSmallByTheMeanOfFourPixelsABlockAndPaddingIsIgnored() {
        // 960 x 4 steps by 2 to 480 x 2; each output pixel is the rounded mean of the block's pixels at 0 and 1 of each axis.
        val (buffer, rowStride) = ramp(960, 4, pad = 8)
        val small = ScanFrameFeed.small(buffer, 960, 4, rowStride)!!
        assertEquals(480, small.width)
        assertEquals(2, small.height)
        assertEquals(listOf(1, 5, 7, 255), rgba(small, 0, 0))
        assertEquals(listOf(7, 5, 7, 255), rgba(small, 3, 0))
        // columns 600 and 601 are 88 and 89 once past 255
        assertEquals(listOf(89, 5, 7, 255), rgba(small, 300, 0))
        assertEquals(listOf(89, 25, 7, 255), rgba(small, 300, 1))
    }

    @Test
    fun aFrameThatIsNotTooBigIsKeptAsItIsAndItsPaddingLeftOut() {
        val (buffer, rowStride) = ramp(8, 4, pad = 2)
        val same = ScanFrameFeed.small(buffer, 8, 4, rowStride)!!
        assertEquals(8, same.width)
        assertEquals(4, same.height)
        assertEquals(listOf(5, 30, 7, 255), rgba(same, 5, 3))
        // a big frame: 1920 x 1440 is stepped by 4 to 480 x 360
        val big = ScanFrameFeed.small(ByteBuffer.allocate(1920 * 1440 * 4), 1920, 1440, 1920 * 4)!!
        assertEquals(480, big.width)
        assertEquals(360, big.height)
        assertEquals(480 * 360 * 4, big.bytes.size)
        assertEquals(-1, big.bytes[3].toInt())
        assertNull(ScanFrameFeed.small(ByteBuffer.allocate(10), 8, 8, 32))
        assertNull(ScanFrameFeed.small(ByteBuffer.allocate(1000), 0, 8, 32))
    }
}
