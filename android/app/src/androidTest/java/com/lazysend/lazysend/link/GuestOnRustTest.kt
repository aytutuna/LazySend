package com.lazysend.lazysend.link

import android.content.Context
import android.net.Uri
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.transfer.MediaAssets
import com.lazysend.lazysend.transfer.MediaFiles
import com.lazysend.lazysend.transfer.Outgoing
import com.lazysend.lazysend.transfer.Placer
import com.lazysend.lazysend.transfer.PcLinks
import com.lazysend.lazysend.transfer.Reach
import com.lazysend.lazysend.transfer.ReceivedPublisher
import com.lazysend.lazysend.transfer.Receiver
import com.lazysend.lazysend.transfer.Sender
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

// The phone as a guest of a computer, on the real Rust core: the app's own pairing, Sender and Receiver against a Rust host.
@RunWith(AndroidJUnit4::class)
class GuestOnRustTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private val run = System.currentTimeMillis().toString(36)
    private val prefix = "lzt$run-"
    private val dir = File(context.cacheDir, "guest-on-rust-$run").also { it.mkdirs() }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val media = MediaProbe(context, prefix)
    private val peer = Peer(File(dir, "peer"))
    private val pcs = PcStore(File(dir, "pcs.json"), { "s:$it" }, { it.removePrefix("s:") })
    private val links = PcLinks(pcs, null)
    private val timeline = Timeline(File(dir, "timeline.json"))
    private val staging = File(dir, "staging")
    private val placer = Placer(staging, ReceivedPublisher(staging, MediaFiles(context)), timeline, { _, _, _ -> }, { _, _ -> })
    private val receiver = Receiver(links, timeline, placer, staging, File(dir, "guest-index"), Loopback, { pcs.phoneId }, { _, _, _ -> })
    private val sender = Sender(context, links, timeline, MediaAssets(context), outgoing = Outgoing(File(dir, "outgoing")))

    @After
    fun tearDown() {
        scope.cancel()
        peer.close()
        media.deleteAll()
        dir.deleteRecursively()
    }

    private fun pair(link: String = peer.pairingLink()): Pc = runBlocking {
        val code = PairingCode.parse(link)
        val record = links.pair(link, "Test phone", "1.0")
        assertEquals(code.desktopId, record.id)
        Pc(record.id, record.name, code.fingerprint, record.addresses, record.port.toInt(), record.secret, record.lastAddress).also { pcs.put(it) }
    }

    private fun received(name: String) = peer.receiveRoot.walkTopDown().firstOrNull { it.isFile && it.name == name }

    @Test
    fun theAppPairsWithAHostAndSendsATextALinkAndAFile() = runBlocking {
        val pc = pair()
        assertTrue(links.connect(pc) is Reach.Reached)
        assertEquals(null, sender.sendText(pc, "hello from the phone"))
        assertEquals(null, sender.sendText(pc, "https://example.com/page"))
        waitUntil("the notes") { peer.seen.texts.map { it.text ?: it.url }.containsAll(listOf("hello from the phone", "https://example.com/page")) }

        val file = File(dir, "${prefix}note.txt").also { it.writeText("the file's words") }
        sender.sendFiles(pc, listOf(Uri.fromFile(file)))
        waitUntil("the file") { received(file.name)?.readText() == "the file's words" }
        assertTrue(timeline.entries.value.any { it.title == file.name && it.state == EntryState.Done })
        assertTrue(sender.outgoing.pending.isEmpty())
    }

    @Test
    fun aComputerThatIsGoneIsOutOfReachAndTheRowSaysSo() = runBlocking {
        val pc = pair()
        peer.close()
        assertTrue(links.connect(pc, search = false) is Reach.Unreachable)
        val why = sender.sendText(pc, "nobody there")
        assertEquals("${pc.name} is not reachable.", why)
        assertTrue(timeline.entries.value.any { it.title == "nobody there" && it.state == EntryState.Failed })
    }

    @Test
    fun aHostThatForgotThePhoneIsTold() = runBlocking {
        val pc = pair()
        peer.host.removeDevice(pcs.phoneId)
        assertTrue(links.connect(pc, search = false) is Reach.Forgotten)
    }

    @Test
    fun theLibraryIsSentWithItsDatesAndOnlyOnce() = runBlocking {
        val pc = pair()
        val taken = 1_615_809_600_000
        (1..3).forEach { media.addPicture("${prefix}p$it.jpg", jpeg(it), taken + it * 60_000L) }
        sender.syncGallery(pc)
        val row = timeline.entries.value.single { it.id == "gallery-${pc.id}" }
        assertEquals(EntryState.Done, row.state)
        for (i in 1..3) {
            val file = received("${prefix}p$i.jpg") ?: error("p$i did not arrive")
            assertEquals(taken + i * 60_000L, file.lastModified())
            assertEquals("2021-03", file.parentFile!!.name)
        }
        val count = peer.seen.files.size
        sender.syncGallery(pc)
        assertEquals("a second sync sends nothing", count, peer.seen.files.size)
    }

    @Test
    fun whatTheComputerQueuesIsSavedWithItsDates() = runBlocking {
        val pc = pair()
        val taken = 1_615_809_600_000
        val phone = pcs.phoneId
        peer.host.queueText(phone, "a note from the computer", false)
        peer.host.queueLink(phone, "https://example.com/from-pc", false)
        val doc = File(dir, "${prefix}doc.txt").also { it.writeText("from the computer") }
        peer.host.queueFile(phone, doc.path, null, null, null, false)
        val photo = File(dir, "${prefix}pc.jpg").also { it.writeBytes(jpeg(5)); it.setLastModified(taken) }
        peer.host.queueFile(phone, photo.path, "image/jpeg", "pc-library:1", taken, false)

        val large = File(dir, "${prefix}large.bin").also { f -> f.outputStream().buffered().use { out -> repeat(6) { out.write(ByteArray(1024 * 1024) { b -> (b + it).toByte() }) } } }
        peer.host.queueFile(phone, large.path, null, null, null, false)

        assertEquals(5, receiver.collect(pc, 0))
        assertTrue(timeline.entries.value.any { it.title == "a note from the computer" && it.kind == EntryKind.Text })
        assertTrue(timeline.entries.value.any { it.title == "https://example.com/from-pc" && it.kind == EntryKind.Link })
        val entry = timeline.entries.value.single { it.title == doc.name }
        assertEquals(EntryState.Done, entry.state)
        waitUntil("the file in the media store") { media.rows().any { it.name == doc.name } && media.rows().any { it.name == photo.name } }
        val saved = media.rows().single { it.name == doc.name }
        assertTrue(saved.folder, saved.folder.startsWith("Download/Lazy Send/"))
        assertEquals(sha256(doc), sha256(File(dir, "copy").also { c -> context.contentResolver.openInputStream(saved.uri)!!.use { i -> c.outputStream().use { i.copyTo(it) } } }))
        waitUntil("the large file") { media.rows().any { it.name == large.name } }
        assertEquals(sha256(large), sha256(File(dir, "copy2").also { c -> context.contentResolver.openInputStream(media.rows().single { it.name == large.name }.uri)!!.use { i -> c.outputStream().use { i.copyTo(it) } } }))
        val picture = media.rows().single { it.name == photo.name }
        assertTrue(picture.folder, picture.folder.endsWith("/Gallery/2021-03/"))
        val got = if (picture.taken > 0) picture.taken else picture.modifiedMs
        assertTrue("the picture is dated $got", Math.abs(got - taken) < 2000)

        // The same library id offered again is not saved a second time.
        peer.host.queueFile(phone, photo.path, "image/jpeg", "pc-library:1", taken, false)
        receiver.collect(pc, 0)
        assertEquals(1, media.rows().count { it.name == photo.name })
        assertFalse(media.rows().any { it.name.contains(" (") })
    }

    @Test
    fun theWatchTakesWhatArrivesWhileItWaits() = runBlocking {
        val pc = pair()
        val watching = scope.launch { receiver.watch(pc) }
        Thread.sleep(500)
        peer.host.queueText(pcs.phoneId, "while you wait", false)
        waitUntil("the note") { timeline.entries.value.any { it.title == "while you wait" } }
        watching.cancel()
        assertTrue(links.current.value.containsKey(pc.id))
    }

    // Run by hand against the Rust host of the Windows app (scripts/android_windows_host.mjs): the pairing link names this PC's host.
    @Test
    fun theWindowsHostPairsAndExchangesFiles() {
        val link = InstrumentationRegistry.getArguments().getString("windowsLink")
        assumeTrue("no Windows host to pair with", link != null)
        runBlocking { windowsHost(link!!) }
    }

    private suspend fun windowsHost(link: String) {
        val pc = pair(link)
        assertEquals(null, sender.sendText(pc, "hello Windows"))
        val file = File(dir, "from-android.bin").also { f -> f.outputStream().buffered().use { out -> repeat(5) { out.write(ByteArray(1024 * 1024) { b -> b.toByte() }) } } }
        sender.sendFiles(pc, listOf(Uri.fromFile(file)))
        waitUntil("the note and the file from Windows", 90_000) {
            runBlocking { receiver.collect(pc, 2) }
            val entries = timeline.entries.value
            entries.any { it.title == "hello from Windows" } && entries.any { it.kind == EntryKind.File && it.state == EntryState.Done && it.title == "from-windows.bin" }
        }
    }
}
