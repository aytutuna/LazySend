package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.link.encodeBase64Url
import java.io.File
import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import uniffi.lazy_link_ffi.SendCollectSink
import uniffi.lazy_link_ffi.SendCollectedItem
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHostRecord

class ReceiverTest {
    private val dir = File.createTempFile("receiver", "").also { it.delete(); it.mkdirs() }
    private val staging = File(dir, "staging").also { it.mkdirs() }
    private val pin = ByteArray(32) { it.toByte() }
    private val pc = Pc("desktop-0001", "PC", encodeBase64Url(pin), listOf("10.0.0.9"), 52734, "secret", "10.0.0.9")
    private val store = PcStore(File(dir, "pcs.json"), { "s:$it" }, { it.removePrefix("s:") }).also { it.put(pc) }
    private val timeline = Timeline(File(dir, "timeline.json"))
    private val files = MemFiles(0)
    private var noRoom = false
    private val flaky = object : ReceivedFiles by files {
        override fun create(name: String, mime: String?, folder: String): ReceivedFiles.Part =
            if (noRoom) throw IOException("No space left on device") else files.create(name, mime, folder)
    }
    private val told = ArrayList<String>()
    private var now = 1_000_000L
    private val placer = Placer(staging, ReceivedPublisher(staging, flaky) { null }, timeline, { _, _, text -> told += text }, { _, _ -> }, { now })
    private val record = SendHostRecord(pc.id, pc.name, pin, listOf("10.0.0.9"), 52734u, "10.0.0.9", "secret")
    private val asks = ArrayDeque<(SendCollectSink) -> Boolean>()
    private val links = PcLinks(store, null, probe = Probe { r, _ -> r }, announced = { emptyMap() }, scan = { emptyList() })
    private val receiver = Receiver(
        links, timeline, placer, staging, File(dir, "index"), NoPlatform, { "phone-id-0001" }, { _, _, text -> told += text },
        collectors = CollectorFactory { _, _, _, _, _ -> FakeCollector(record, asks) },
    )

    private fun item(id: String, kind: String, text: String? = null, path: File? = null, source: String? = null) =
        SendCollectedItem(id, kind, text, null, path?.path, path?.length()?.toULong() ?: 0uL, source, false)

    private fun staged(name: String, vararg more: String) = File(staging, listOf("PC", *more, name).joinToString("/")).also {
        it.parentFile.mkdirs()
        it.writeText("content of $name")
    }

    @Test
    fun aTextAndAFileFromTheComputerAreOnTheTimelineAndTheFileIsSaved() = runBlocking {
        val doc = staged("doc.txt")
        asks += { sink ->
            sink.item(item("i1", "text", text = "hello"))
            sink.item(item("i2", "file", path = doc))
            false
        }
        assertEquals(2, receiver.collect(pc, 0))
        assertEquals("hello", timeline.get("in-i1")!!.title)
        val row = timeline.get("in-i2")!!
        assertEquals(EntryState.Done, row.state)
        assertEquals("content of doc.txt", String(files.bytes(row.uri!!)))
        assertFalse(doc.exists())
    }

    @Test
    fun aFullPhoneKeepsTheFileInStagingTellsOnceAndTheNextSweepSavesIt() = runBlocking {
        val doc = staged("big.bin")
        val other = staged("other.bin")
        noRoom = true
        asks += { sink ->
            sink.item(item("i1", "file", path = doc))
            sink.item(item("i2", "file", path = other))
            false
        }
        receiver.collect(pc, 0)
        assertTrue(doc.exists() && other.exists())
        assertEquals(EntryState.Failed, timeline.get("in-i1")!!.state)
        assertEquals("No room on this phone. It is saved when there is.", timeline.get("in-i1")!!.detail)
        assertEquals("told once", 1, told.size)
        assertTrue(told[0], "saved when there is room" in told[0])

        noRoom = false
        placer.sweep()
        assertTrue("a minute has not passed", doc.exists())
        now += 61_000
        placer.sweep()
        assertFalse(doc.exists())
        assertEquals("the row of the file is right now", EntryState.Done, timeline.get("in-i1")!!.state)
        assertEquals(2, files.finished.size)
    }

    @Test
    fun aSweepLeavesAFreshFileAloneAndAFailureKeepsOneRow() {
        val file = staged("late.bin")
        noRoom = true
        var now = 1_000_000L
        val placer = Placer(staging, ReceivedPublisher(staging, flaky) { null }, timeline, { _, _, _ -> }, { _, _ -> }, { now })
        placer.sweep()
        assertTrue("the first sweep only sees it", timeline.entries.value.isEmpty())
        now += 61_000
        placer.sweep()
        placer.sweep()
        now += 61_000
        placer.sweep()
        assertEquals(1, timeline.entries.value.size)
        assertEquals(EntryState.Failed, timeline.entries.value.single().state)
        noRoom = false
        placer.sweep()
        assertFalse(file.exists())
        assertEquals(EntryState.Done, timeline.entries.value.single().state)
        assertEquals(EntryKind.File, timeline.entries.value.single().kind)
    }

    @Test
    fun aLibraryFileIsCountedInOneRowAndAnItemRepeatedAfterARestartIsNotShownTwice() = runBlocking {
        asks += { sink ->
            sink.item(item("g1", "file", path = staged("a.jpg", "Gallery", "2021-03"), source = "lib:1"))
            sink.item(item("g2", "file", path = staged("b.jpg", "Gallery", "2021-03"), source = "lib:2"))
            sink.item(item("t1", "text", text = "once"))
            false
        }
        receiver.collect(pc, 0)
        val row = timeline.get("gallery-from-${pc.id}")!!
        assertEquals(2, row.count)
        asks += { sink ->
            sink.item(item("t1", "text", text = "once"))
            false
        }
        receiver.collect(pc, 0)
        assertEquals(1, timeline.entries.value.count { it.title == "once" })
    }

    @Test
    fun anItemTheCoreCouldNotReceiveIsAFailedRow() = runBlocking {
        asks += { sink ->
            sink.failed("bad1", "The file does not match")
            false
        }
        receiver.collect(pc, 0)
        assertEquals(EntryState.Failed, timeline.get("in-bad1")!!.state)
        assertEquals("The file does not match", timeline.get("in-bad1")!!.detail)
    }

    @Test
    fun aDiskFullAnswerOfTheCoreReachesTheCaller() {
        asks += { throw SendFailure.DiskFull("No room") }
        try {
            runBlocking { receiver.collect(pc, 0) }
            fail("expected the failure")
        } catch (e: SendFailure.DiskFull) {
            assertEquals("No room", e.reason)
        }
    }

    @Test
    fun aLeftOverFileIsPlacedByTheNextAsksOnceAMinuteOld() = runBlocking {
        val left = staged("left.bin")
        receiver.collect(pc, 0)
        assertTrue(left.exists())
        now += 61_000
        receiver.collect(pc, 0)
        assertFalse(left.exists())
        assertEquals(1, files.finished.size)
    }

    @Test
    fun anAskWithNothingQueuedTakesNothing() = runBlocking {
        asks += { sink ->
            sink.item(item("i1", "text", text = "hello"))
            false
        }
        assertEquals(1, receiver.collect(pc, 0))
        assertEquals(0, receiver.collect(pc, 0))
    }
}
