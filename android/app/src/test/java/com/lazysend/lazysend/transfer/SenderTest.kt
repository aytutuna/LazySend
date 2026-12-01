package com.lazysend.lazysend.transfer

import android.app.Application
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.data.TimelineEntry
import com.lazysend.lazysend.link.encodeBase64Url
import java.io.File
import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHostRecord

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [36], application = Application::class)
class SenderTest {
    private val dir = File.createTempFile("sender", "").also { it.delete(); it.mkdirs() }
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val pin = ByteArray(32) { it.toByte() }
    private val pc = Pc("desktop-0001", "PC", encodeBase64Url(pin), listOf("10.0.0.9"), 52734, "secret", "10.0.0.9")
    private val store = PcStore(File(dir, "pcs.json"), { "s:$it" }, { it.removePrefix("s:") }).also { it.put(pc) }
    private val timeline = Timeline(File(dir, "timeline.json"))
    private var reachable = true
    private val session = FakeSession(SendHostRecord(pc.id, pc.name, pin, listOf("10.0.0.9"), 52734u, "10.0.0.9", "secret"))
    private val links = PcLinks(
        store, null,
        probe = Probe { record, _ -> if (reachable) record else throw SendFailure.Network("no answer") },
        announced = { emptyMap() }, scan = { emptyList() }, sessions = { _, _ -> session },
    )
    private var library = emptyList<Asset>()
    private val unreadable = HashSet<String>()
    private val media = object : MediaAssets(context) {
        override fun list() = library
    }
    private val assetFiles = object : AssetFiles(context) {
        override fun open(asset: Asset): LocalAsset {
            if (asset.sourceId in unreadable) throw IOException("gone")
            return LocalAsset(File(dir, asset.name).also { it.writeText("x") }, null)
        }
    }
    private val sender = Sender(context, links, timeline, media, outgoing = Outgoing(File(dir, "outgoing")), library = assetFiles)

    private fun asset(i: Int) = Asset("lib:$i", Uri.parse("content://media/$i"), "IMG_$i.jpg", 1, "image/jpeg", 1_600_000_000_000 + i)

    private fun stage(name: String = "a.txt"): OutgoingSend {
        val send = OutgoingSend("row-$name", pc.id, name, 1, null, null, false, 0, "send-id-0000000001$name")
        timeline.add(TimelineEntry(send.id, 0, Direction.Sent, EntryKind.File, "PC", name))
        return sender.outgoing.add(send, "x".byteInputStream())
    }

    @Test
    fun aTextGoesAsATextAndALoneAddressAsALink() = runBlocking {
        assertNull(sender.sendText(pc, "hello"))
        assertNull(sender.sendText(pc, "https://example.com/a"))
        assertEquals(listOf("hello", "https://example.com/a"), session.texts)
        assertTrue(timeline.entries.value.all { it.state == EntryState.Done })
    }

    @Test
    fun aTextCarriesTheSendIdOfItsRowAndASecondSendKeepsIt() = runBlocking {
        reachable = false
        sender.sendText(pc, "hello", sendId = "send-id-0000000001text")
        reachable = true
        assertNull(sender.sendText(pc, "hello", sendId = "send-id-0000000001text"))
        assertNull(sender.sendText(pc, "https://example.com/a"))
        val rows = timeline.entries.value.reversed()
        assertEquals("send-id-0000000001text", rows[0].sendId)
        assertEquals(listOf<String?>("send-id-0000000001text", rows[2].sendId), session.textIds)
        assertTrue(rows[2].sendId!!.length >= 16)
    }

    @Test
    fun aComputerOutOfReachFailsTheRowQuicklyAndSaysSo() = runBlocking {
        reachable = false
        assertEquals("PC is not reachable.", sender.sendText(pc, "hello"))
        assertEquals(EntryState.Failed, timeline.entries.value.single().state)
        assertTrue(session.texts.isEmpty())
    }

    @Test
    fun aStagedFileGoesFromItsOwnNameWithItsSendId() = runBlocking {
        val send = stage("report.txt")
        sender.sendStaged(send.id)
        assertEquals("report.txt", File(session.files.single().first).name)
        assertEquals(send.sendId, session.files.single().second.sendId)
        assertTrue(sender.outgoing.pending.isEmpty())
    }

    @Test
    fun aFileThisPhoneCannotReadFailsOnceAndWaitsForTheirSendAgain() = runBlocking {
        val send = stage()
        session.onFile = { _, _, _ -> throw SendFailure.LocalFile("cannot read it") }
        sender.sendStaged(send.id)
        assertEquals(1, session.files.size)
        assertTrue(sender.outgoing.get(send.id)!!.refused)
        assertEquals("cannot read it", timeline.get(send.id)!!.detail)
        sender.resumePending()
        assertEquals("a refused row is not sent again by itself", 1, session.files.size)
    }

    @Test
    fun aNetworkFailureKeepsTheFileForTheNextTry() = runBlocking {
        val send = stage()
        session.onFile = { _, _, _ -> throw SendFailure.Network("reset") }
        sender.sendStaged(send.id)
        assertFalse(sender.outgoing.get(send.id)!!.refused)
        assertEquals(EntryState.Failed, timeline.get(send.id)!!.state)
    }

    @Test
    fun aComputerThatForgotThePhoneIsDroppedWithWhatWaitedForIt() = runBlocking {
        val send = stage()
        session.onFile = { _, _, _ -> throw SendFailure.Refused(401u, "unauthorized", "no", null) }
        sender.sendStaged(send.id)
        assertNull(store.get(pc.id))
        assertTrue(sender.outgoing.pending.isEmpty())
    }

    @Test
    fun theLibraryIsSentOneFileAtATimeAndAnAssetThatCannotBeReadIsSkippedNotRetried() = runBlocking {
        library = (1..3).map(::asset)
        unreadable += "lib:2"
        var changed = 0
        session.onFile = { path, _, _ ->
            if (File(path).name == "IMG_3.jpg") {
                changed++
                throw SendFailure.LocalFile("changed")
            }
        }
        sender.syncGallery(pc)
        assertEquals(listOf("IMG_1.jpg", "IMG_3.jpg"), session.files.map { File(it.first).name })
        assertEquals(1, changed)
        val row = timeline.get("gallery-${pc.id}")!!
        assertEquals(EntryState.Done, row.state)
        assertEquals("2 could not be sent", row.detail)
        assertEquals("lib:1", session.files[0].second.sourceId)
        assertEquals(library[0].modifiedMs, session.files[0].second.modifiedMs)
    }

    @Test
    fun theLibraryAsksWhichIdsTheHostLacksAndSendsOnlyThose() = runBlocking {
        library = (1..3).map(::asset)
        session.missing = { ids -> ids.filter { it == "lib:2" } }
        sender.syncGallery(pc)
        assertEquals(listOf("IMG_2.jpg"), session.files.map { File(it.first).name })
        assertEquals(3, timeline.get("gallery-${pc.id}")!!.count)
    }
}
