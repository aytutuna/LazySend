package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Timeline
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlacerTest {
    private val dir = File.createTempFile("placer", "").also { it.delete(); it.mkdirs() }
    private val staging = File(dir, "staging").also { it.mkdirs() }
    private val timeline = Timeline(File(dir, "timeline.json"))
    private val files = MemFiles(0)
    private val publisher = ReceivedPublisher(staging, files) { null }
    private var now = 1_000_000L
    private val placer = Placer(staging, publisher, timeline, { _, _, _ -> }, { _, _ -> }, { now })

    private fun stage(path: String) = File(staging, path).also {
        it.parentFile.mkdirs()
        it.writeText(path)
    }

    private fun together(count: Int, work: (Int) -> Unit) {
        val pool = Executors.newFixedThreadPool(count)
        val start = CountDownLatch(1)
        val jobs = (0 until count).map { i -> pool.submit { start.await(); work(i) } }
        start.countDown()
        jobs.forEach { it.get() }
        pool.shutdown()
    }

    @Test
    fun aFileThatIsGoneIsNothingToPlaceAndTouchesNoRow() {
        val file = stage("PC/gone.txt")
        assertTrue(publisher.publish(file, false) != null)
        assertNull(publisher.publish(file, false))
        assertEquals(1, files.finished.size)
    }

    @Test
    fun sweepsAtTheSameTimePlaceEachFileOnceAndLeaveNoFailedRow() {
        repeat(30) { stage("PC/f$it.txt") }
        placer.sweep()
        now += 61_000
        together(8) { placer.sweep() }
        assertEquals(30, files.finished.size)
        assertTrue(timeline.entries.value.none { it.state == EntryState.Failed })
        assertEquals(30, timeline.entries.value.count { it.state == EntryState.Done })
        assertTrue(publisher.pending().isEmpty())
    }

    @Test
    fun aFileJustFinishedIsNotTouchedByTheFirstSweepAfterTheStartEither() {
        val file = stage("PC/new.txt")
        placer.sweep()
        assertTrue(file.exists())
        now += 30_000
        placer.sweep()
        assertTrue(file.exists())
        now += 31_000
        placer.sweep()
        assertFalse(file.exists())
    }

    @Test
    fun filesPlacedAtTheSameTimeAreAllCountedInTheLibraryRow() {
        val staged = (0 until 40).map { stage("PC/Gallery/2021-03/g$it.jpg") }
        val total = staged.sumOf { it.length() }
        together(8) { worker -> for (i in worker until 40 step 8) placer.place("PC", staged[i], true, false, "in-$i", "gallery-in-pc") }
        placer.flush()
        assertEquals(40, timeline.get("gallery-in-pc")!!.count)
        assertEquals(total, timeline.get("gallery-in-pc")!!.bytes)
    }
}
