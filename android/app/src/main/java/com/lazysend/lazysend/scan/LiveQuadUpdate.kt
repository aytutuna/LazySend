package com.lazysend.lazysend.scan

import uniffi.lazy_scan_ffi.CapturePlacement
import uniffi.lazy_scan_ffi.CaptureQuality
import uniffi.lazy_scan_ffi.CaptureState

/**
 * What the tracker saw in a frame: the page's outline (corners as shares of the frame, 0..1), null when no page is in view; how
 * steady it is; the frame's time; and the shutter's decision: take the photo now (`shouldCapture`, once per page held still on a
 * sharp, lit frame), how the frame was judged (`quality`), how the page sits in the frame (`placement`) and whether a blurred
 * page has waited long enough to suggest the shutter (`suggestsShutter`). `isSteady` is for the outline's colour only.
 */
data class LiveQuadUpdate(
    val outline: Quad?,
    val state: CaptureState,
    val progress: Double,
    val timestampMs: Double,
    val isSteady: Boolean = state == CaptureState.STEADYING,
    val shouldCapture: Boolean = false,
    val quality: CaptureQuality = CaptureQuality.GOOD,
    val placement: CapturePlacement = CapturePlacement.FINE,
    val suggestsShutter: Boolean = false,
)
