package com.lazysend.lazysend.scan

import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.lazy_scan_ffi.ScanFilter

class CaptureFilterTest {
    @Test
    fun theFiltersAreStoredByTheirNamesAndTheFirstIsTheDefault() {
        val stored = CaptureFilter.entries.associateWith { Json.encodeToString(it) }
        assertEquals(
            mapOf(
                CaptureFilter.Enhanced to "\"enhanced\"",
                CaptureFilter.Original to "\"original\"",
                CaptureFilter.Grayscale to "\"grayscale\"",
                CaptureFilter.BlackAndWhite to "\"blackAndWhite\"",
                CaptureFilter.Whiteboard to "\"whiteboard\"",
            ),
            stored,
        )
        assertEquals(CaptureFilter.Enhanced, CaptureFilter.entries.first())
        for ((filter, name) in stored) assertEquals(filter, Json.decodeFromString<CaptureFilter>(name))
    }

    @Test
    fun theFiltersAreOfferedInTheSameOrderAndEachRunsItsOwnCleanUp() {
        assertEquals(
            listOf(CaptureFilter.Original, CaptureFilter.Enhanced, CaptureFilter.Whiteboard, CaptureFilter.Grayscale, CaptureFilter.BlackAndWhite),
            CaptureFilter.displayOrder,
        )
        assertEquals(
            listOf(ScanFilter.ENHANCED, ScanFilter.ORIGINAL, ScanFilter.GRAYSCALE, ScanFilter.BLACK_AND_WHITE, ScanFilter.WHITEBOARD),
            CaptureFilter.entries.map { it.toScan() },
        )
    }
}
