package com.lazysend.lazysend.scan

import android.media.ExifInterface
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [36], application = android.app.Application::class)
class PhotoReaderTest {
    @Test
    fun aPhotoFromTheCameraIsReadUprightByItsOrientationTag() {
        val temp = File.createTempFile("photo", ".jpg")
        try {
            // A 40 x 20 picture, red on the left half, tagged "turned a quarter": read as 20 x 40.
            val pixels = RgbaImage.filled(40, 20, 40, 40, 200).pixels
            for (y in 0 until 20) for (x in 0 until 20) {
                val i = (y * 40 + x) * 4
                pixels[i] = 220.toByte(); pixels[i + 1] = 30; pixels[i + 2] = 30
            }
            temp.writeBytes(JpegEncoder.encode(RgbaImage(40, 20, pixels), false)!!)
            ExifInterface(temp.absolutePath).apply {
                setAttribute(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_ROTATE_90.toString())
                saveAttributes()
            }
            val read = PhotoReader.decode(temp.readBytes())!!
            assertEquals(20, read.width)
            assertEquals(40, read.height)
            // A quarter turn clockwise puts the left half at the top.
            assertTrue((read.pixels[(5 * 20 + 10) * 4].toInt() and 0xFF) > 150)
            assertTrue((read.pixels[(35 * 20 + 10) * 4].toInt() and 0xFF) < 100)
        } finally {
            temp.delete()
        }
        assertNull(PhotoReader.decode(byteArrayOf(0, 1, 2, 3)))
    }

    @Test
    fun aPhotoWithNoTagIsReadAsItIs() {
        val read = PhotoReader.decode(JpegEncoder.encode(RgbaImage.filled(40, 20, 90, 90, 90), false)!!)!!
        assertEquals(40, read.width)
        assertEquals(20, read.height)
    }

    @Test
    fun aBigPhotoIsReadAtAHalfSizeOrShrunkToTheLimit() {
        val half = PhotoReader.decode(JpegEncoder.encode(RgbaImage.filled(8160, 40, 90, 90, 90), false)!!)!!
        assertEquals(4080, half.width)
        val shrunk = PhotoReader.decode(JpegEncoder.encode(RgbaImage.filled(5000, 40, 90, 90, 90), false)!!)!!
        assertEquals(4096, shrunk.width)
    }

    @Test
    fun aThumbnailIsNoLargerThanAskedForByMoreThanTheSampling() {
        val jpeg = JpegEncoder.encode(RgbaImage.filled(400, 300, 90, 90, 90), false)!!
        val thumb = jpeg.toThumbnail(100)!!
        assertEquals(100, thumb.width)
        assertEquals(75, thumb.height)
        assertNotNull(jpeg.toThumbnail(1000))
        assertNull(byteArrayOf(1, 2, 3).toThumbnail(100))
    }

    @Test
    fun aGrayPageIsEncodedFromItsLuma() {
        val colour = RgbaImage.filled(16, 16, 200, 100, 50)
        val decoded = JpegEncoder.encode(colour, true)!!.toThumbnail(16)!!
        val pixel = decoded.getPixel(8, 8)
        val luma = (299 * 200 + 587 * 100 + 114 * 50 + 500) / 1000
        assertEquals(luma.toDouble(), ((pixel shr 16) and 0xFF).toDouble(), 3.0)
        assertEquals((pixel shr 16) and 0xFF, pixel and 0xFF)
    }
}
