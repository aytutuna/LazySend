package com.lazysend.lazysend.transfer

import java.io.File
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class ReceivedPublisherTest {
    private val staging = File.createTempFile("staging", "").also { it.delete(); it.mkdirs() }
    private val files = MemFiles(0)
    private val publisher = ReceivedPublisher(staging, files) { name -> if (name.endsWith(".jpg")) "image/jpeg" else null }

    private fun stage(path: String, bytes: ByteArray, modified: Long? = null) = File(staging, path).also {
        it.parentFile.mkdirs()
        it.writeBytes(bytes)
        if (modified != null) it.setLastModified(modified)
    }

    @Test
    fun aFileGoesToTheFolderOfItsDeviceAndTheStagedCopyIsDeleted() {
        val file = stage("Pixel/report.txt", byteArrayOf(1, 2, 3))
        val done = publisher.publish(file, gallery = false)!!
        assertEquals("Pixel", files.folders[done.uri])
        assertEquals("report.txt", files.names[done.uri])
        assertArrayEquals(byteArrayOf(1, 2, 3), files.bytes(done.uri))
        assertFalse(done.duplicate)
        assertFalse(file.exists())
        assertFalse(File(staging, "Pixel").exists())
    }

    @Test
    fun aLibraryFileKeepsItsMonthAndTheTimeItWasTaken() {
        val taken = 1_615_809_600_000
        val file = stage("PC/Gallery/2021-03/IMG_1.jpg", byteArrayOf(9), taken)
        val done = publisher.publish(file, gallery = true)!!
        assertEquals("PC/Gallery/2021-03", files.folders[done.uri])
        assertEquals(taken, files.finished[done.uri])
        assertEquals("image/jpeg", done.mime)
    }

    @Test
    fun aLibraryFileThatIsThereAlreadyIsDroppedAndNotSavedTwice() {
        publisher.publish(stage("PC/Gallery/2021-03/IMG_1.jpg", byteArrayOf(9)), gallery = true)!!
        val again = publisher.publish(stage("PC/Gallery/2021-03/IMG_1.jpg", byteArrayOf(9)), gallery = true)!!
        assertTrue(again.duplicate)
        assertEquals(1, files.finished.size)
        assertFalse(File(staging, "PC").exists())
    }

    @Test
    fun theSameNameOutsideALibraryIsSavedAgain() {
        publisher.publish(stage("PC/a.txt", byteArrayOf(1)), gallery = false)
        publisher.publish(stage("PC/a.txt", byteArrayOf(1)), gallery = false)
        assertEquals(2, files.finished.size)
    }

    @Test
    fun unfinishedPartsAreNotPendingButFinishedFilesAre() {
        stage("PC/0123456789abcdef0123456789abcdef.part", byteArrayOf(1))
        val done = stage("PC/Gallery/2021-03/b.jpg", byteArrayOf(2))
        val named = stage("PC/archive01.part", byteArrayOf(4))
        assertEquals(listOf(done, named).toSet(), publisher.pending().toSet())
        assertTrue(publisher.isGallery(done))
        assertFalse(publisher.isGallery(stage("PC/c.txt", byteArrayOf(3))))
    }

    @Test
    fun aFileTheMediaStoreRefusesStaysForTheNextRun() {
        val broken = object : ReceivedFiles by files {
            override fun create(name: String, mime: String?, folder: String): ReceivedFiles.Part = throw java.io.IOException("No room")
        }
        val file = stage("PC/big.bin", byteArrayOf(1))
        try {
            ReceivedPublisher(staging, broken) { null }.publish(file, gallery = false)
            fail("expected the failure")
        } catch (e: java.io.IOException) {
            assertEquals("No room", e.message)
        }
        assertTrue(file.exists())
    }
}
