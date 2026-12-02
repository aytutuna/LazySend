package com.lazysend.lazysend.scan

import uniffi.lazy_scan_ffi.CutPage
import uniffi.lazy_scan_ffi.LiveScannerInterface
import uniffi.lazy_scan_ffi.LiveUpdate
import uniffi.lazy_scan_ffi.PageFound as FoundPage
import uniffi.lazy_scan_ffi.ScanFilter
import uniffi.lazy_scan_ffi.ScanImage
import uniffi.lazy_scan_ffi.ScanQuad
import uniffi.lazy_scan_ffi.ScannerInterface

/** What the scanner does without the Rust core: a page is found along `found` when it is set, and a cut page is as big as its corners. */
internal class FakeScanner(var found: Quad? = null) : ScannerInterface {
    override fun findPage(photo: ScanImage): FoundPage {
        val corners = found ?: PageFinder.startCorners(photo.width.toInt(), photo.height.toInt())
        return FoundPage(corners.toScan(), found != null)
    }

    override fun ready() {}

    override fun engine(): String = "fake"

    override fun makePage(photo: ScanImage, corners: ScanQuad, filter: ScanFilter, region: String?): CutPage? {
        val quad = corners.toQuad()
        val width = (quad.corners.maxOf { it.x } - quad.corners.minOf { it.x }).toInt()
        val height = (quad.corners.maxOf { it.y } - quad.corners.minOf { it.y }).toInt()
        if (width <= 0 || height <= 0) return null
        val image = RgbaImage.filled(width, height, 120, 120, 120).toScan()
        return CutPage(image, 200u, filter == ScanFilter.GRAYSCALE, corners)
    }

    override fun makeWholePage(photo: ScanImage, filter: ScanFilter, region: String?): CutPage {
        val whole = PageFinder.wholePhoto(photo.width.toInt(), photo.height.toInt())
        return CutPage(photo, 200u, filter == ScanFilter.GRAYSCALE, whole.toScan())
    }
}

internal object QuietLive : LiveScannerInterface {
    override fun due(timestampMs: Double, warm: Boolean) = true

    override fun process(frame: ByteArray, width: UInt, height: UInt, rowStride: UInt, rotationDegrees: Int, timestampMs: Double): LiveUpdate? = null

    override fun processBgra(frame: ByteArray, width: UInt, height: UInt, rowStride: UInt, rotationDegrees: Int, timestampMs: Double): LiveUpdate? = null

    override fun reset() {}

    override fun markCaptured() {}

    override fun rearm() {}

    override fun pause() {}
}
