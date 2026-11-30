package com.lazysend.lazysend.host

import android.app.Application
import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.data.TimelineEntry
import com.lazysend.lazysend.transfer.MemFiles
import com.lazysend.lazysend.transfer.Placer
import com.lazysend.lazysend.transfer.ReceivedPublisher
import java.io.File
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import uniffi.lazy_link_ffi.SendDevice
import uniffi.lazy_link_ffi.SendHostEvents
import uniffi.lazy_link_ffi.SendReceivedFile
import uniffi.lazy_link_ffi.SendReceivedText

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [36], application = Application::class)
class HostControllerTest {
    private val dir = File.createTempFile("controller", "").also { it.delete(); it.mkdirs() }
    private val staging = File(dir, "staging").also { it.mkdirs() }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val keys = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
    private val timeline = Timeline(File(dir, "timeline.json"))
    private val files = MemFiles(0)
    private val pairings = ArrayList<String>()
    private val clips = ArrayList<String>()
    private var core = FakeHost("guest-0001")
    private val events = CompletableDeferred<SendHostEvents>()
    private val opened = ArrayList<File>()

    private fun controller(): HostController = HostController(
        File(dir, "host"), staging, Placer(staging, ReceivedPublisher(staging, files) { null }, timeline, { _, _, text -> pairings += text }, { _, who -> clips += who }),
        timeline, { "phone-id-0001" }, { "Pixel" }, { Long.MAX_VALUE / 4 }, { HostIdentity(File(dir, "cert.der"), keys.private, keys.public, { "Pixel" }) },
        scope = scope, onClip = { _, who -> clips += who },
        opener = HostOpener { _, settings, _, e ->
            opened += File(settings.stateDir)
            events.complete(e)
            core
        },
    )

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun waitFor(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 10_000
        while (System.currentTimeMillis() < end && !condition()) Thread.sleep(10)
        assertTrue("Timed out waiting for $what", condition())
    }

    @Test
    fun theGuestsOfTheCoreAreOnTheScreenAndTheCoreIsOpenedOnItsOwnFolder() {
        val controller = controller()
        waitFor("the core") { opened.isNotEmpty() }
        assertEquals(File(dir, "host/rust"), opened.single())
        waitFor("the guests") { controller.core.guests.guests.value.map { it.id } == listOf("guest-0001") }
    }

    @Test
    fun aKeyThatChangedUnpairsEveryGuestOnce() {
        File(dir, "host").mkdirs()
        File(dir, "host/fingerprint.txt").writeText("00".repeat(32))
        val controller = controller()
        waitFor("guests removed") { core.removed == listOf("guest-0001") }
        waitFor("the list") { controller.core.guests.guests.value.isEmpty() }
        waitFor("the new fingerprint kept") { File(dir, "host/fingerprint.txt").readText().trim() == hex(sha256(keys.public.encoded)) }
    }

    @Test
    fun openingTheScreenListensAndShowsACodeAndLeavingWithAGuestKeepsListening() {
        val controller = controller()
        controller.open()
        waitFor("listening") { controller.state.value.running && controller.state.value.pairing != null }
        val pairing = controller.state.value.pairing!!
        assertEquals("ABCD-2345", pairing.shortCode)
        assertEquals("123 456", pairing.checkDigits)
        assertEquals("654 321", pairing.matchDigits)
        assertEquals(52999, controller.state.value.port)
        controller.leave()
        assertNull(controller.state.value.pairing)
        assertEquals("a guest is paired, so it stays up", 0, core.stopped)
        controller.stop()
        waitFor("stopped") { core.stopped == 1 && !controller.state.value.running }
    }

    @Test
    fun aGuestIsAskedAboutAndTheAnswerIsTheOneTheCoreGets() = runBlocking {
        val controller = controller()
        val answer = async(Dispatchers.Default) { events.await().approvePairing("guest-0009", "Laptop", "windows", "123 456") }
        waitFor("the question") { controller.core.approval.value != null }
        assertEquals("Laptop", controller.core.approval.value!!.guestName)
        controller.answer(true)
        assertTrue(answer.await())
        waitFor("the question gone") { controller.core.approval.value == null }
        val declined = async(Dispatchers.Default) { events.await().approvePairing("guest-0010", "Laptop", "windows", "123 456") }
        waitFor("the second question") { controller.core.approval.value != null }
        events.await().approvalSettled("guest-0010")
        assertFalse(declined.await())
    }

    @Test
    fun aTextAndAFileFromAGuestAreOnTheTimeline() {
        val controller = controller()
        waitFor("the core") { opened.isNotEmpty() }
        runBlocking { events.await() }.let { e ->
            e.textReceived(SendReceivedText("t1", "guest-0001", "Laptop", "text", "hello", null, true, 1))
            val file = File(staging, "Laptop/doc.txt").also { it.parentFile.mkdirs(); it.writeText("body") }
            e.fileReceived(SendReceivedFile("guest-0001", "Laptop", file.path, 4uL, null, false))
        }
        assertEquals("hello", timeline.entries.value.single { it.kind == EntryKind.Text }.title)
        assertEquals(listOf("Laptop"), clips)
        waitFor("the file") { timeline.entries.value.any { it.title == "doc.txt" && it.state == EntryState.Done } }
    }

    @Test
    fun aGuestThatLeavesIsDroppedAndTheHostStopsWhenNoScreenIsOpen() {
        val controller = controller()
        controller.start()
        waitFor("running") { controller.state.value.running }
        waitFor("the guests") { controller.core.guests.guests.value.isNotEmpty() }
        core.known.clear()
        runBlocking { events.await() }.deviceRemoved(SendDevice("guest-0001", "Guest", "windows", "1.0", 1, 1))
        waitFor("no guests") { controller.core.guests.guests.value.isEmpty() }
        waitFor("stopped") { core.stopped == 1 }
    }

    @Test
    fun whatTheKotlinHostHadQueuedIsQueuedAgainAndItsRowsFollow() {
        File(dir, "host").mkdirs()
        File(dir, "host/outbox.json").writeText(
            """{"items":[{"id":"t1","deviceId":"guest-0001","kind":"text","text":"waiting","queued":1},{"id":"g1","deviceId":"nobody-0001","kind":"text","text":"lost","queued":2}]}""",
        )
        timeline.add(TimelineEntry("out-t1", 1, Direction.Sent, EntryKind.Text, "Guest", "waiting", detail = "Waiting for Guest to pick it up"))
        timeline.add(TimelineEntry("out-g1", 2, Direction.Sent, EntryKind.Text, "Nobody", "lost", detail = "Waiting"))
        controller()
        waitFor("requeued") { core.pending("guest-0001").size == 1 }
        val queued = core.pending("guest-0001").single()
        waitFor("the row to follow") { timeline.get("out-${queued.id}") != null }
        assertNull(timeline.get("out-t1"))
        waitFor("the lost one to fail") { timeline.get("out-g1")!!.state == EntryState.Failed }
    }
}
