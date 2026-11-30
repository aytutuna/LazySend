package com.lazysend.lazysend.host

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HostMigrationTest {
    private val old = File.createTempFile("host", "").also { it.delete(); it.mkdirs() }
    private val rust = File(old, "rust")

    private val guests = """{"guests":[{"id":"guest-0001","name":"PC","platform":"windows","appVersion":"1.0","secretHash":"${"ab".repeat(32)}","paired":1700000000000,"lastSeen":1700000060000}]}"""

    @Test
    fun theGuestsAndThisPhonesIdBecomeTheCoresDevices() {
        File(old, "guests.json").writeText(guests)
        HostMigration.toRust(old, rust, "phone-id-0001")
        val file = File(rust, "devices.json").readText()
        assertTrue(file.contains("\"desktopId\":\"phone-id-0001\""))
        assertTrue(file.contains("\"secretHash\":\"${"ab".repeat(32)}\""))
        assertEquals(listOf(Guest("guest-0001", "PC", "windows", "1.0")), HostMigration.guestsIn(rust))
    }

    @Test
    fun aPhoneWithoutGuestsStillGetsItsId() {
        HostMigration.toRust(old, rust, "phone-id-0002")
        assertTrue(File(rust, "devices.json").readText().contains("phone-id-0002"))
        assertTrue(HostMigration.guestsIn(rust).isEmpty())
    }

    @Test
    fun theLibraryIdsAreMergedAndNothingIsTakenTwice() {
        File(old, "index").mkdirs()
        File(old, "index/guest-0001.txt").writeText("a\nb\n")
        File(rust, "index").mkdirs()
        File(rust, "index/guest-0001.txt").writeText("b\nc\n")
        HostMigration.toRust(old, rust, "phone-id-0001")
        assertEquals(listOf("b", "c", "a"), File(rust, "index/guest-0001.txt").readLines())
    }

    @Test
    fun halfWrittenReceivesAreDiscardedAndFinishedOnesAreNot() {
        File(old, "incoming").mkdirs()
        File(old, "incoming/one.json").writeText("""{"id":"one","uri":"content://media/1","done":false}""")
        File(old, "incoming/two.json").writeText("""{"id":"two","uri":"content://media/2","done":true}""")
        val discarded = ArrayList<String>()
        HostMigration.toRust(old, rust, "phone-id-0001", discarded::add)
        assertEquals(listOf("content://media/1"), discarded)
    }

    @Test
    fun itRunsOnce() {
        File(old, "guests.json").writeText(guests)
        HostMigration.toRust(old, rust, "phone-id-0001")
        File(rust, "devices.json").writeText("""{"desktopId":"phone-id-0001","devices":[]}""")
        HostMigration.toRust(old, rust, "phone-id-0001")
        assertTrue(HostMigration.guestsIn(rust).isEmpty())
    }

    @Test
    fun whatWasQueuedForAGuestIsQueuedAgainWithItsFile() {
        val copy = File(old, "outgoing/copy1").also { it.parentFile.mkdirs(); it.writeText("filecontent") }
        val path = copy.path.replace("\\", "/")
        File(old, "outbox.json").writeText(
            """{"items":[
            {"id":"t1","deviceId":"guest-0001","kind":"text","text":"hello","queued":1},
            {"id":"l1","deviceId":"guest-0001","kind":"link","url":"https://example.com","queued":2},
            {"id":"f1","deviceId":"guest-0001","kind":"file","path":"$path","name":"a.txt","size":11,"mime":"text/plain","queued":3},
            {"id":"g1","deviceId":"gone-0001","kind":"text","text":"for nobody","queued":4},
            {"id":"m1","deviceId":"guest-0001","kind":"file","path":"/no/such/copy","name":"b.txt","queued":5}]}""",
        )
        HostMigration.toRust(old, rust, "phone-id-0001")
        val core = FakeHost("guest-0001")
        val outbox = Outbox(File(old, "outgoing-copies")).also { it.attach(core) }
        val back = HostMigration.requeue(old, rust, outbox, setOf("guest-0001"))
        assertEquals(listOf("t1", "l1", "f1", "g1", "m1"), back.map { it.oldId })
        assertEquals(listOf(true, true, true, false, false), back.map { it.item != null })
        assertEquals("That device is not paired any more.", back[3].why)
        assertEquals(listOf("text", "link", "file"), core.pending("guest-0001").map { it.kind })
        assertEquals("filecontent", File(core.pending("guest-0001")[2].path!!).readText())
        assertFalse(File(old, "outgoing").exists())
        assertTrue(HostMigration.requeue(old, rust, outbox, setOf("guest-0001")).isEmpty())
    }

    private fun oldQueue(vararg ids: String) {
        File(old, "outgoing").mkdirs()
        val items = ids.joinToString(",") { id ->
            File(old, "outgoing/$id").writeText("body of $id")
            """{"id":"$id","deviceId":"guest-0001","kind":"file","path":"${File(old, "outgoing/$id").path.replace("\\", "/")}","name":"$id.txt","size":11,"queued":1}"""
        }
        File(old, "outbox.json").writeText("""{"items":[$items]}""")
        HostMigration.toRust(old, rust, "phone-id-0001")
    }

    @Test
    fun aRunThatStoppedHalfWayCarriesOnWithWhatIsLeftAndQueuesNothingTwice() {
        oldQueue("a1", "b2", "c3")
        val core = FakeHost("guest-0001")
        val outbox = Outbox(File(old, "outgoing-copies")).also { it.attach(core) }
        try {
            HostMigration.requeue(old, rust, outbox, setOf("guest-0001")) { if (it.oldId == "b2") throw IllegalStateException("the process died") }
        } catch (e: IllegalStateException) {
        }
        assertEquals(2, core.pending("guest-0001").size)
        assertTrue(File(rust, "old-outbox.json").exists())
        val again = Outbox(File(old, "outgoing-copies")).also { it.attach(core) }
        val rest = HostMigration.requeue(old, rust, again, setOf("guest-0001"))
        assertEquals(listOf("c3"), rest.map { it.oldId })
        assertEquals(listOf("a1.txt", "b2.txt", "c3.txt"), core.pending("guest-0001").mapNotNull { it.name }.sorted())
        assertFalse(File(rust, "old-outbox.json").exists())
        assertFalse(File(old, "outgoing").exists())
    }

    @Test
    fun aPhoneWithNoRoomKeepsTheCopyAndTheItemForTheNextStart() {
        oldQueue("a1")
        val core = FakeHost("guest-0001")
        var free = 0L
        val outbox = Outbox(File(old, "outgoing-copies")) { free }.also { it.attach(core) }
        val first = HostMigration.requeue(old, rust, outbox, setOf("guest-0001"))
        assertTrue(first.single().retry)
        assertEquals("body of a1", File(old, "outgoing/a1").readText())
        assertTrue(File(rust, "old-outbox.json").readText().contains("a1"))
        assertTrue(core.pending("guest-0001").isEmpty())
        free = Long.MAX_VALUE
        val second = HostMigration.requeue(old, rust, outbox, setOf("guest-0001"))
        assertEquals("a1.txt", second.single().item!!.name)
        assertEquals("body of a1", File(second.single().item!!.path!!).readText())
        assertFalse(File(old, "outgoing/a1").exists())
        assertFalse(File(rust, "old-outbox.json").exists())
    }

    @Test
    fun aFileTheCoreRefusesIsPutBackWhereItWas() {
        val core = object : uniffi.lazy_link_ffi.SendHostInterface by FakeHost("guest-0001") {
            override fun queueFile(deviceId: String, path: String, mime: String?, sourceId: String?, takenMs: Long?, clip: Boolean): String =
                throw uniffi.lazy_link_ffi.SendFailure.Invalid("NoFile")
        }
        val outbox = Outbox(File(old, "outgoing-copies")).also { it.attach(core) }
        val source = File(old, "kept.txt").also { it.writeText("only copy") }
        try {
            outbox.queueMoved("guest-0001", source, "kept.txt", null)
            org.junit.Assert.fail("expected the refusal")
        } catch (e: IllegalArgumentException) {
        }
        assertEquals("only copy", source.readText())
        assertTrue(File(old, "outgoing-copies").listFiles().orEmpty().isEmpty())
    }
}
