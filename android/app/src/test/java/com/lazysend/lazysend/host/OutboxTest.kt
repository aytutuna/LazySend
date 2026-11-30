package com.lazysend.lazysend.host

import java.io.ByteArrayInputStream
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHostInterface

class OutboxTest {
    private val dir = File.createTempFile("outbox", "").also { it.delete(); it.mkdirs() }
    private val core = FakeHost("guest-0001", "guest-0002")
    private var free = Long.MAX_VALUE
    private val outbox = Outbox(dir) { free }.also { it.attach(core) }
    private val acknowledged = ArrayList<OutboxItem>()

    init {
        outbox.addListener { acknowledged += it }
    }

    private fun file(name: String = "a.txt", bytes: Int = 4, taken: Long? = null, sourceId: String? = null) =
        outbox.queueFile("guest-0001", name, "text/plain", bytes.toLong(), sourceId, taken) { ByteArrayInputStream(ByteArray(bytes) { 7 }) }

    @Test
    fun aFileIsCopiedUnderItsOwnNameAndQueued() {
        val item = file("report.pdf", 10, taken = 5, sourceId = "x:1")
        assertEquals("report.pdf", item.name)
        assertEquals(10L, item.size)
        assertEquals("x:1", item.sourceId)
        assertEquals(5L, item.taken)
        assertEquals("report.pdf", File(item.path!!).name)
        assertEquals(dir, File(item.path!!).parentFile.parentFile)
        assertEquals(listOf(item.id), outbox.pending("guest-0001").map { it.id })
        assertTrue(outbox.pending("guest-0002").isEmpty())
    }

    @Test
    fun anAcknowledgementIsFoundByThePollAndTheCopyGoes() {
        val item = file()
        outbox.poll()
        assertTrue(acknowledged.isEmpty())
        core.acknowledge("guest-0001", item.id)
        assertEquals(listOf(item.id), outbox.pending("guest-0001").map { it.id })
        outbox.poll()
        assertEquals(listOf(item.id), acknowledged.map { it.id })
        assertTrue(outbox.pending("guest-0001").isEmpty())
        assertFalse(File(item.path!!).exists())
        outbox.poll()
        assertEquals(1, acknowledged.size)
    }

    @Test
    fun takingGalleryItemsBackIsNotAnAcknowledgement() {
        val photo = file("IMG_1.jpg", sourceId = "x:1")
        val note = outbox.queueText("guest-0001", "hello")
        assertEquals(1, outbox.removeGalleryItems("guest-0001"))
        outbox.poll()
        assertTrue(acknowledged.isEmpty())
        assertEquals(listOf(note.id), outbox.pending("guest-0001").map { it.id })
        assertFalse(File(photo.path!!).parentFile.exists())
    }

    @Test
    fun clearingAGuestDropsEverythingForIt() {
        file()
        outbox.queueLink("guest-0001", "https://example.com")
        val other = outbox.queueText("guest-0002", "keep")
        outbox.clear("guest-0001")
        assertTrue(outbox.pending("guest-0001").isEmpty())
        assertEquals(listOf(other.id), outbox.pending("guest-0002").map { it.id })
        assertTrue(dir.listFiles().orEmpty().isEmpty())
    }

    @Test
    fun theQueueIsFullAtOneThousandItemsAndAFailedCopyLeavesNothing() {
        repeat(MAX_QUEUED) { outbox.queueText("guest-0001", "note $it") }
        try {
            file()
            fail("expected the full queue")
        } catch (e: OutboxFullException) {
        }
        assertTrue(dir.listFiles().orEmpty().isEmpty())
        try {
            outbox.queueText("guest-0001", "one more")
            fail("expected the full queue")
        } catch (e: OutboxFullException) {
        }
    }

    @Test
    fun aPhoneThatIsAlmostFullQueuesNoCopy() {
        free = 1000
        try {
            file(bytes = 10)
            fail("expected low storage")
        } catch (e: LowStorageException) {
        }
        assertTrue(dir.listFiles().orEmpty().isEmpty())
        assertTrue(outbox.pending("guest-0001").isEmpty())
    }

    @Test
    fun aCopyNoItemPointsToIsRemovedWhenTheCoreOpens() {
        File(dir, "left-over").mkdirs()
        File(dir, "left-over/x").writeText("x")
        val kept = file()
        Outbox(dir) { free }.attach(core)
        assertFalse(File(dir, "left-over").exists())
        assertTrue(File(kept.path!!).exists())
    }

    @Test
    fun anItemAGuestTookAtOnceWasStillQueuedAndIsAcknowledgedByTheNextPoll() {
        val inner = FakeHost("guest-0001")
        var quick = true
        val host = object : SendHostInterface by inner {
            override fun findPending(deviceId: String, id: String) = if (quick) null else inner.findPending(deviceId, id)
        }
        val taken = Outbox(dir).also { it.attach(host); it.addListener { item -> acknowledged += item } }
        val item = taken.queueText("guest-0001", "quick")
        assertEquals("text", item.kind)
        inner.acknowledge("guest-0001", item.id)
        quick = false
        taken.poll()
        assertEquals(listOf(item.id), acknowledged.map { it.id })
    }

    @Test
    fun aRefusalOfTheCoreIsTheReasonItGives() {
        val refusing = object : SendHostInterface by FakeHost("guest-0001") {
            override fun queueText(deviceId: String, text: String, clip: Boolean): String = throw SendFailure.Invalid("TooLong")
        }
        val failing = Outbox(dir).also { it.attach(refusing) }
        try {
            failing.queueText("guest-0001", "")
            fail("expected a refusal")
        } catch (e: IllegalArgumentException) {
            assertEquals("TooLong", e.message)
        }
    }
}
