package com.lazysend.lazysend.scan

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class PageFinderTest {
    @Test
    fun aCornerMovedOutsideThePhotoStaysInsideAndOneThatBreaksThePageStays() {
        val start = PageFinder.startCorners(400, 300)
        val pulled = PageFinder.movedCorner(start, 0, Pt(-50.0, -20.0), 400, 300)
        assertEquals(Pt(0.0, 0.0), pulled.topLeft)
        assertEquals(start.topRight, pulled.topRight)
        // Dragged across the opposite corner: the outline would fold, so the corner stays.
        assertEquals(start, PageFinder.movedCorner(start, 0, Pt(380.0, 280.0), 400, 300))
        // Dragged onto its neighbour: an edge under the least length, so it stays.
        assertEquals(start, PageFinder.movedCorner(start, 0, Pt(355.0, 31.0), 400, 300))
    }

    @Test
    fun outlinesOutsideThePhotoAreClampedAndTheWholePhotoIsItsFourCorners() {
        val outside = Quad(Pt(-20.0, -10.0), Pt(420.0, -10.0), Pt(420.0, 320.0), Pt(-20.0, 320.0))
        assertEquals(PageFinder.wholePhoto(400, 300), PageFinder.clamped(outside, 400, 300))
        val point = Pt(10.0, 10.0)
        val line = Quad(point, point, point, point)
        assertEquals(PageFinder.startCorners(400, 300), PageFinder.clamped(line, 400, 300))
        assertFalse(PageFinder.canUseCorners(line))
    }
}
