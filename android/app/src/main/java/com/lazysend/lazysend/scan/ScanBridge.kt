package com.lazysend.lazysend.scan

import android.util.Log
import java.util.Locale
import java.util.UUID
import uniffi.lazy_scan_ffi.LiveUpdate
import uniffi.lazy_scan_ffi.ScanFilter
import uniffi.lazy_scan_ffi.ScanImage
import uniffi.lazy_scan_ffi.ScanPoint
import uniffi.lazy_scan_ffi.ScanQuad
import uniffi.lazy_scan_ffi.ScannerInterface

internal fun RgbaImage.toScan() = ScanImage(width.toUInt(), height.toUInt(), pixels)

internal fun ScanImage.toRgba() = RgbaImage(width.toInt(), height.toInt(), pixels)

internal fun Pt.toScan() = ScanPoint(x, y)

internal fun ScanPoint.toPt() = Pt(x, y)

internal fun Quad.toScan() = ScanQuad(topLeft.toScan(), topRight.toScan(), bottomRight.toScan(), bottomLeft.toScan())

internal fun ScanQuad.toQuad() = Quad(topLeft.toPt(), topRight.toPt(), bottomRight.toPt(), bottomLeft.toPt())

internal fun CaptureFilter.toScan() = when (this) {
    CaptureFilter.Enhanced -> ScanFilter.ENHANCED
    CaptureFilter.Original -> ScanFilter.ORIGINAL
    CaptureFilter.Grayscale -> ScanFilter.GRAYSCALE
    CaptureFilter.BlackAndWhite -> ScanFilter.BLACK_AND_WHITE
    CaptureFilter.Whiteboard -> ScanFilter.WHITEBOARD
}

internal fun LiveUpdate.toQuadUpdate() = LiveQuadUpdate(
    outline?.toQuad(), state, progress, timestampMs, isSteady, shouldCapture, quality, placement, suggestsShutter,
)

/** Where the page is in a photo: the corners in the photo's pixels, and whether the editor can be skipped. */
class PageFound(val corners: Quad, val clear: Boolean)

/** The page in `photo` (upright); the corner editor's start rectangle when the scanner cannot say. */
fun ScannerInterface.find(photo: RgbaImage): PageFound = try {
    findPage(photo.toScan()).let { PageFound(it.corners.toQuad(), it.clear) }
} catch (e: Exception) {
    Log.e("Scanner", "The corner model did not run", e)
    PageFound(PageFinder.startCorners(photo.width, photo.height), false)
}

/**
 * The page of `photo` (upright) cut along `corners` and cleaned up with `filter`, as a JPEG. Null when the corners outline no page,
 * when it cannot be encoded or when the scanner fails (an error or a panic in the Rust core), so the caller says the page was not cut.
 */
fun ScannerInterface.page(photo: RgbaImage, corners: Quad, filter: CaptureFilter, id: UUID = UUID.randomUUID()): ScanPage? = try {
    makePage(photo.toScan(), corners.toScan(), filter.toScan(), region())?.let { cut ->
        val image = cut.image.toRgba()
        JpegEncoder.encode(image, cut.gray)?.let { ScanPage(id, corners, filter, it, image.width, image.height, cut.dpi.toInt(), cut.gray) }
    }
} catch (e: Exception) {
    Log.e("Scanner", "A page was not cut", e)
    null
}

/** The whole photo as the page, as with Use whole photo in the corner editor: only the filter is applied. Null as for [page]. */
fun ScannerInterface.wholePage(photo: RgbaImage, filter: CaptureFilter, id: UUID = UUID.randomUUID()): ScanPage? = try {
    makeWholePage(photo.toScan(), filter.toScan(), region())?.let { cut ->
        val image = cut.image.toRgba()
        JpegEncoder.encode(image, cut.gray)?.let {
            ScanPage(id, PageFinder.wholePhoto(photo.width, photo.height), filter, it, image.width, image.height, cut.dpi.toInt(), cut.gray)
        }
    }
} catch (e: Exception) {
    Log.e("Scanner", "A page was not made", e)
    null
}

private fun region(): String? = Locale.getDefault().country.takeIf { it.isNotEmpty() }
