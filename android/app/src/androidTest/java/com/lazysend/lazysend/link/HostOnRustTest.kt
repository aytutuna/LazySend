package com.lazysend.lazysend.link

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.host.HostController
import com.lazysend.lazysend.host.HostIdentity
import com.lazysend.lazysend.host.HostMigration
import com.lazysend.lazysend.host.HostNetworks
import com.lazysend.lazysend.host.HostSubnet
import com.lazysend.lazysend.transfer.MediaFiles
import com.lazysend.lazysend.transfer.Placer
import com.lazysend.lazysend.transfer.ReceivedPublisher
import java.io.File
import java.net.InetAddress
import java.security.MessageDigest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendFileOptions
import uniffi.lazy_link_ffi.SendGalleryAsset
import uniffi.lazy_link_ffi.SendGuestInfo
import uniffi.lazy_link_ffi.SendHost
import uniffi.lazy_link_ffi.SendHostRecord
import uniffi.lazy_link_ffi.SendHostSettings
import uniffi.lazy_link_ffi.SendProgress
import uniffi.lazy_link_ffi.SendSession
import uniffi.lazy_link_ffi.sendPairWithLink

// The phone as a host, on the real Rust core and the real Keystore and media store; the guest is a Rust guest of the same core.
@RunWith(AndroidJUnit4::class)
class HostOnRustTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private val run = System.currentTimeMillis().toString(36)
    private val prefix = "lzt$run-"
    private val dir = File(context.cacheDir, "host-on-rust-$run").also { it.mkdirs() }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val media = MediaProbe(context, prefix)
    private val timeline = Timeline(File(dir, "timeline.json"))
    private val guestId = "guest-test-0001"
    private val guest = SendGuestInfo(guestId, "Test PC", "windows", "1.0")

    @After
    fun tearDown() {
        scope.cancel()
        media.deleteAll()
        dir.deleteRecursively()
    }

    private fun identity(certName: String = "cert.der"): HostIdentity {
        val key = HostIdentity.androidKey()
        return HostIdentity(File(dir, certName), key.private, key.public, { "Pixel" })
    }

    private suspend fun open(state: File, events: Seen) =
        SendHost.open(SendHostSettings(state.path, File(dir, "received").path, "Pixel"), identity().sendIdentity(), Loopback, events)

    @Test
    fun theKeystoreKeyKeepsTheFingerprintAndAPairingSurvivesARestart() = runBlocking {
        val state = File(dir, "state")
        val before = open(state, Seen())
        assertArrayEquals(identity().fingerprint, identity().sendIdentity().fingerprint())
        before.start(0u)
        val record = sendPairWithLink(guest, before.openPairing(listOf("127.0.0.1")).link)
        assertArrayEquals(identity().fingerprint, record.fingerprint)
        before.stop()
        before.close()

        // A new process: the same Keystore key and certificate file, the same state folder, and the guest's record from before.
        val seen = Seen()
        val after = open(state, seen)
        val port = after.start(0u)
        SendSession(record.copy(port = port, addresses = listOf("127.0.0.1")), guestId).sendText("after the restart", false)
        waitUntil("the text") { seen.texts.any { it.text == "after the restart" } }
        after.stop()
        after.close()
    }

    @Test
    fun aPairingOfTheKotlinHostIsStillGoodOnTheCore() = runBlocking {
        val secret = ByteArray(32) { (it * 3).toByte() }
        val hash = MessageDigest.getInstance("SHA-256").digest(secret).joinToString("") { "%02x".format(it) }
        val old = File(dir, "host").also { it.mkdirs() }
        File(old, "guests.json").writeText(
            """{"guests":[{"id":"$guestId","name":"Test PC","platform":"windows","appVersion":"1.0","secretHash":"$hash","paired":1700000000000,"lastSeen":1700000000000}]}""",
        )
        HostMigration.toRust(old, File(old, "rust"), "phone-test-id-1")
        val seen = Seen()
        val host = open(File(old, "rust"), seen)
        assertEquals("phone-test-id-1", host.hostId())
        assertEquals(listOf(guestId), host.devices().map { it.id })
        val port = host.start(0u)
        val record = SendHostRecord("phone-test-id-1", "Pixel", identity().fingerprint, listOf("127.0.0.1"), port, null, encodeBase64Url(secret))
        SendSession(record, guestId).sendText("still paired", false)
        waitUntil("the text") { seen.texts.any { it.text == "still paired" } }
        host.stop()
        host.close()
    }

    private fun controller(): HostController {
        val staging = File(dir, "staging")
        val networks = HostNetworks({ listOf(HostSubnet("wlan0", InetAddress.getByName("127.0.0.1"), 8)) })
        return HostController(
            File(dir, "host"), staging, Placer(staging, ReceivedPublisher(staging, MediaFiles(context)), timeline, { _, _, _ -> }, { _, _ -> }), timeline, { "phone-test-id-1" },
            { "Pixel" }, { Long.MAX_VALUE / 4 }, { identity("host-cert.der") }, networks = networks, scope = scope,
        )
    }

    private fun pairWith(controller: HostController): SendHostRecord = runBlocking {
        controller.open()
        waitUntil("a code") { controller.state.value.pairing?.link?.isNotEmpty() == true }
        val link = controller.state.value.pairing!!.link
        val paired = async(Dispatchers.IO) { sendPairWithLink(guest, link) }
        waitUntil("the question") { controller.core.approval.value != null }
        assertEquals("Test PC", controller.core.approval.value!!.guestName)
        controller.answer(true)
        paired.await()
    }

    private fun session(controller: HostController, record: SendHostRecord) =
        SendSession(record.copy(port = controller.state.value.port.toUShort(), addresses = listOf("127.0.0.1")), guestId)

    private fun contentOf(uri: android.net.Uri): File = File(dir, "read-${System.nanoTime()}").also { copy ->
        context.contentResolver.openInputStream(uri)!!.use { input -> copy.outputStream().use { input.copyTo(it) } }
    }

    @Test
    fun aFiftyMegabyteFileResumesAndLandsInTheMediaStore() = runBlocking {
        val controller = controller()
        val record = pairWith(controller)
        assertEquals(listOf(guestId), controller.core.guests.guests.value.map { it.id })
        val big = File(dir, "${prefix}big.bin")
        big.outputStream().buffered().use { out -> repeat(50) { mb -> out.write(ByteArray(1024 * 1024) { (it + mb * 7).toByte() }) } }
        val options = SendFileOptions(null, null, "send-id-resume-0001", false, null)

        val first = session(controller, record)
        val firstTry = object : SendProgress {
            override fun progress(bytes: ULong) {
                if (bytes >= 20uL * 1024u * 1024u) first.cancel()
            }
        }
        try {
            first.sendFile(big.path, options, firstTry)
            fail("the first try was cut off")
        } catch (e: SendFailure) {
            assertTrue(e.isCancelled())
        }

        var offset = -1L
        session(controller, record).sendFile(
            big.path, options,
            object : SendProgress {
                override fun progress(bytes: ULong) {
                    if (offset < 0) offset = bytes.toLong()
                }
            },
        )
        assertTrue("the second try carried on from $offset", offset > 0 && offset < big.length())

        waitUntil("the file in the media store", 60_000) { media.rows().any { it.name == big.name && it.size == big.length() } }
        val row = media.rows().single { it.name == big.name }
        assertTrue(row.folder, row.folder.startsWith("Download/Lazy Send/Test PC"))
        assertEquals(sha256(big), sha256(contentOf(row.uri)))
        waitUntil("the row on the timeline") { timelineHas(big.name) }
        controller.stop()
    }

    private fun timelineHas(title: String): Boolean =
        timeline.entries.value.any { it.title == title && it.state == EntryState.Done && it.kind == EntryKind.File }

    @Test
    fun aGalleryKeepsTheDatesItWasTakenAndIsNeverSavedTwice() = runBlocking {
        val controller = controller()
        val record = pairWith(controller)
        val taken = 1_615_809_600_000 // 2021-03-15 12:00 UTC, so the month is March in every zone
        val source = File(dir, "source").also { it.mkdirs() }
        val assets = (1..3).map { i ->
            val file = File(source, "${prefix}g$i.jpg").also { it.writeBytes(jpeg(i)) }
            SendGalleryAsset("library:$run:$i", file.path, taken + i * 60_000L)
        }
        val summary = session(controller, record).sendGallery(assets, null)
        assertEquals(3uL, summary.sent)
        waitUntil("three pictures") { media.rows().count { it.name.startsWith("${prefix}g") } == 3 }
        val rows = media.rows().filter { it.name.startsWith("${prefix}g") }
        for (row in rows) {
            assertTrue(row.folder, row.folder == "Pictures/Lazy Send/Test PC/Gallery/2021-03/")
            assertFalse(row.name, row.name.contains(" ("))
            val want = taken + row.name.removePrefix("${prefix}g").removeSuffix(".jpg").toLong() * 60_000L
            val got = if (row.taken > 0) row.taken else row.modifiedMs
            assertTrue("${row.name} dated $got, not $want", Math.abs(got - want) < 2000)
        }

        // The same assets again are known to the host.
        assertEquals(3uL, session(controller, record).sendGallery(assets, null).alreadyThere)

        // A guest that lost its ids offers the same pictures under new ones: they are not saved again.
        val again = assets.map { it.copy(sourceId = it.sourceId + "-again") }
        assertEquals(3uL, session(controller, record).sendGallery(again, null).sent)
        waitUntil("the staging folder to be empty") { File(dir, "staging").walkTopDown().none { it.isFile } }
        assertEquals(3, media.rows().count { it.name.startsWith("${prefix}g") })
        controller.stop()
    }

    @Test
    fun aGuestIsForgottenAndItsPairingIsGone() = runBlocking {
        val controller = controller()
        val record = pairWith(controller)
        controller.removeGuest(guestId)
        waitUntil("no guests") { controller.core.guests.guests.value.isEmpty() }
        try {
            session(controller, record).sendText("nobody", false)
            fail("the host no longer knows the guest")
        } catch (e: SendFailure.Refused) {
            assertEquals(401, e.status.toInt())
        } catch (e: SendFailure) {
            // The host stopped listening with its last guest.
        }
    }
}
