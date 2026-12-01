package com.lazysend.lazysend.scan

import java.util.UUID

/**
 * A page of a scan: the corners it was cut out along in the photo (so the page can be cut again from
 * the photo, which `ScanPageStore` keeps), the filter it was cleaned up with, and the page as a JPEG.
 */
data class ScanPage(
    val id: UUID = UUID.randomUUID(),
    /** The corners in the upright photo's pixels. */
    val corners: Quad,
    val filter: CaptureFilter,
    val jpeg: ByteArray,
    val width: Int,
    val height: Int,
    /** The resolution the page is printed at in a PDF. */
    val dpi: Int,
    /** The page has no colour (gray or black and white). */
    val gray: Boolean,
) {
    override fun equals(other: Any?): Boolean =
        other is ScanPage && id == other.id && corners == other.corners && filter == other.filter &&
            jpeg.contentEquals(other.jpeg) && width == other.width && height == other.height &&
            dpi == other.dpi && gray == other.gray

    override fun hashCode(): Int = id.hashCode() * 31 + jpeg.contentHashCode()
}
