package com.lazysend.lazysend.scan

import kotlin.math.max
import kotlin.math.min

/**
 * The corners the corner editor moves about, kept in the photo and usable. Finding the page is the scanner's work
 * (`ScannerInterface.find`); this stays here because the editor asks it on every touch event, where a call into the Rust
 * core would not pay.
 */
object PageFinder {
    /** With nothing found, the editor starts with a rectangle this share of the photo in from each edge. */
    const val START_INSET = 0.1

    /** Every edge of the corners is at least this many photo pixels long. */
    const val MIN_EDGE_PIXELS = 16.0

    /** The corners of the whole photo. */
    fun wholePhoto(width: Int, height: Int): Quad {
        val w = width.toDouble()
        val h = height.toDouble()
        return Quad(Pt(0.0, 0.0), Pt(w, 0.0), Pt(w, h), Pt(0.0, h))
    }

    /** A rectangle `START_INSET` of the photo in from each edge. */
    fun startCorners(width: Int, height: Int): Quad {
        val w = width.toDouble()
        val h = height.toDouble()
        val dx = w * START_INSET
        val dy = h * START_INSET
        return Quad(Pt(dx, dy), Pt(w - dx, dy), Pt(w - dx, h - dy), Pt(dx, h - dy))
    }

    /** `quad` with every corner moved into the photo; `startCorners` when that leaves no usable outline. */
    fun clamped(quad: Quad, width: Int, height: Int): Quad {
        val c = quad.corners.map { clamp(it, width.toDouble(), height.toDouble()) }
        val inside = Quad(c[0], c[1], c[2], c[3])
        return if (canUseCorners(inside)) inside else startCorners(width, height)
    }

    /** Corners a page can be cut out along: a convex outline, every edge at least `MIN_EDGE_PIXELS` long. */
    fun canUseCorners(quad: Quad): Boolean {
        if (!quad.isConvex) return false
        for (i in 0 until 4) {
            if (!(quad.edgeLength(i) >= MIN_EDGE_PIXELS)) return false
        }
        return true
    }

    /**
     * `quad` with corner `index` (0 top left, then clockwise) moved to `to`, kept within the photo; the quad
     * as it was when the move would leave corners the page cannot be cut out along.
     */
    fun movedCorner(quad: Quad, index: Int, to: Pt, width: Int, height: Int): Quad {
        val corners = quad.corners.toMutableList()
        corners[index and 3] = clamp(to, width.toDouble(), height.toDouble())
        val moved = Quad(corners[0], corners[1], corners[2], corners[3])
        return if (canUseCorners(moved)) moved else quad
    }

    private fun clamp(p: Pt, width: Double, height: Double): Pt = Pt(min(max(p.x, 0.0), width), min(max(p.y, 0.0), height))
}
