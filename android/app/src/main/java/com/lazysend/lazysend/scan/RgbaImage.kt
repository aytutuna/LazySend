package com.lazysend.lazysend.scan

data class Rect(val x: Double, val y: Double, val width: Double, val height: Double)

/**
 * A plain RGBA8 bitmap: row-major, top-left origin, y down, 4 bytes per pixel (R, G, B, A). The
 * pixels are not copied on construction.
 */
class RgbaImage(val width: Int, val height: Int, val pixels: ByteArray) {
    init {
        require(width > 0 && height > 0) { "Image dimensions must be positive." }
        require(pixels.size == width * height * 4) {
            "Pixel buffer must be ${width * height * 4} bytes, got ${pixels.size}."
        }
    }

    override fun equals(other: Any?): Boolean =
        other is RgbaImage && width == other.width && height == other.height && pixels.contentEquals(other.pixels)

    override fun hashCode(): Int = (width * 31 + height) * 31 + pixels.contentHashCode()

    companion object {
        /** A width x height image filled with an opaque color. */
        fun filled(width: Int, height: Int, r: Int, g: Int, b: Int): RgbaImage {
            val pixels = ByteArray(width * height * 4)
            var i = 0
            while (i < pixels.size) {
                pixels[i] = r.toByte()
                pixels[i + 1] = g.toByte()
                pixels[i + 2] = b.toByte()
                pixels[i + 3] = -1
                i += 4
            }
            return RgbaImage(width, height, pixels)
        }
    }
}
