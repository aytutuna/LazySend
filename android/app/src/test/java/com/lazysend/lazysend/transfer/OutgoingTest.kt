package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.link.LinkJson
import java.io.File
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OutgoingTest {
    private val folder = File.createTempFile("outgoing", "").also { it.delete(); it.mkdirs() }

    private fun send(id: String, name: String) = OutgoingSend(id, "desktop-0001", name, 3, null, null, false, 0, "send-id-000000000$id")

    private fun writeList(vararg sends: OutgoingSend) = File(folder, "list.json").writeText(LinkJson.encodeToString(sends.toList()))

    @Test
    fun aCopyKeptByAnEarlierBuildMovesUnderItsOwnNameInAFolderOfItsId() {
        val a = send("aaaa", "report.pdf")
        val b = send("bbbb", "a/b:c.txt")
        writeList(a, b)
        File(folder, "aaaa").writeText("one")
        File(folder, "bbbb").writeText("two")
        val outgoing = Outgoing(folder)
        assertEquals("one", outgoing.file(a).readText())
        assertEquals("a_b_c.txt", outgoing.file(b).name)
        assertEquals("two", outgoing.file(b).readText())
        assertTrue(File(folder, "aaaa").isDirectory)
        assertFalse(File(folder, "aaaa.moving").exists())
    }

    @Test
    fun aMoveThatStoppedHalfWayIsFinished() {
        val a = send("aaaa", "report.pdf")
        writeList(a)
        File(folder, "aaaa.moving").writeText("one")
        val outgoing = Outgoing(folder)
        assertEquals("one", outgoing.file(a).readText())
        assertFalse(File(folder, "aaaa.moving").exists())
    }

    @Test
    fun aCopyAlreadyInItsFolderIsLeftAloneAndRemovingASendRemovesItsFolder() {
        val a = send("aaaa", "report.pdf")
        val first = Outgoing(folder)
        first.add(a, "kept".byteInputStream())
        val again = Outgoing(folder)
        assertEquals("kept", again.file(a).readText())
        again.remove(a.id)
        assertFalse(File(folder, "aaaa").exists())
    }

    @Test
    fun aMoveThatFailsLeavesTheOnlyCopyForTheNextLoad() {
        val a = send("aaaa", "report.pdf")
        writeList(a)
        File(folder, "aaaa.moving").writeText("one")
        // Something with files in it is where the copy should go, so the move cannot be made.
        val blocker = File(folder, "aaaa/report.pdf").also { it.mkdirs() }
        File(blocker, "inside").writeText("x")
        Outgoing(folder)
        assertEquals("one", File(folder, "aaaa.moving").readText())
        File(blocker, "inside").delete()
        blocker.delete()
        assertEquals("one", Outgoing(folder).file(a).readText())
        assertFalse(File(folder, "aaaa.moving").exists())
    }
}
