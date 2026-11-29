package com.lazysend.lazysend.host

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.data.TimelineEntry
import com.lazysend.lazysend.link.AndroidPlatform
import com.lazysend.lazysend.link.DEFAULT_PORT
import com.lazysend.lazysend.transfer.Asset
import com.lazysend.lazysend.transfer.ClipContent
import com.lazysend.lazysend.transfer.ReceivedPublisher
import com.lazysend.lazysend.transfer.Subnet
import com.lazysend.lazysend.transfer.clipContent
import com.lazysend.lazysend.transfer.receivedKind
import java.io.File
import java.io.InputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.lazy_link_ffi.SendDevice
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHost
import uniffi.lazy_link_ffi.SendHostEvents
import uniffi.lazy_link_ffi.SendHostSettings
import uniffi.lazy_link_ffi.SendReceivedFile
import uniffi.lazy_link_ffi.SendReceivedText

/** What the Receive screen shows of the pairing window open now. */
data class PairingInfo(val link: String, val shortCode: String, val matchDigits: String, val checkDigits: String, val expires: Long, val closed: Boolean = false)

data class ReceiveState(
    val running: Boolean = false,
    val port: Int = 0,
    /** The kind of link the first address is on ("Wi-Fi", "USB"), or null when this phone has no address to be reached on. */
    val link: String? = null,
    val pairing: PairingInfo? = null,
    val error: String? = null,
)

/** A pairing code is good for this long, as the core counts it. */
const val PAIRING_LIFETIME_MS = 5 * 60 * 1000L

/**
 * Runs this phone as a host on the Rust link core: the server while the Receive screen is open or a guest is paired, the pairing
 * window, the announcement on the network and the timeline entries for what arrives. The core keeps the guests, what they sent and
 * what waits for them; this keeps what only Android does: the Keystore key, Nsd, the media store and the notifications. Stopping is
 * the person's choice; leaving the Receive screen only stops it while no guest is paired.
 */
class HostController(
    private val root: File,
    private val staging: File,
    private val publisher: ReceivedPublisher,
    private val timeline: Timeline,
    private val hostId: () -> String,
    private val hostName: () -> String,
    freeSpace: () -> Long,
    private val identity: () -> HostIdentity,
    private val networks: HostNetworks = HostNetworks(),
    private val advertiser: HostAdvertiser? = null,
    private val notifyReceived: (id: Int, title: String, text: String) -> Unit = { _, _, _ -> },
    private val preferredPort: Int = DEFAULT_PORT,
    private val clock: () -> Long = System::currentTimeMillis,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default),
    assets: () -> List<Asset>? = { null },
    openAsset: (Asset) -> InputStream = { throw java.io.IOException("No library.") },
    private val onClip: (ClipContent, String) -> Unit = { _, _ -> },
    private val discard: (String) -> Unit = {},
) {
    private val shown = MutableStateFlow(ReceiveState())
    private val rustDir = File(root, "rust")
    private val platform = AndroidPlatform(networks, freeSpace)
    private val question = MutableStateFlow<Approval?>(null)
    private val guests: GuestList
    private val outbox = Outbox(File(root, "outgoing-copies"), freeSpace)
    private val feed = GalleryFeed(outbox, GalleryIndex(File(root, "feed-index")), File(root, "feeds.json"), scope, assets, openAsset) { shown.value.running }
    val core: HostCore

    private val fingerprintFile = File(root, "fingerprint.txt")
    private val hostingFile = File(root, "hosting")
    private val opening = Mutex()
    private val loaded = CompletableDeferred<Unit>()
    private var supervisor: Job? = null

    @Volatile
    private var host: SendHost? = null

    @Volatile
    private var key: HostIdentity? = null

    @Volatile
    private var screenOpen = false

    @Volatile
    private var paused = false

    @Volatile
    private var pairingExpires = 0L

    // A code that is gone before it ran out was used or closed by too many wrong tries; the first starts the next, the second waits for the person.
    @Volatile
    private var pairedSinceOpen = false

    val state: StateFlow<ReceiveState> get() = shown

    // Hosting is wanted from start to stop, also while the server comes back after a failure.
    private val wanted = MutableStateFlow(false)
    private var retiring: Job? = null

    init {
        HostMigration.toRust(root, rustDir, hostId(), discard)
        guests = GuestList(HostMigration.guestsIn(rustDir))
        core = HostCore(guests, question, feed)
        outbox.addListener { item ->
            timeline.update("out-${item.id}") { it.copy(state = EntryState.Done, detail = "", bytes = it.totalBytes) }
            timeline.save()
        }
        feed.reconcile(guests.guests.value.map { it.id }.toSet())
        scope.launch(Dispatchers.IO) {
            try {
                openCore()
            } catch (e: Exception) {
                // start() opens it again, and says why when that fails too.
            } finally {
                loaded.complete(Unit)
            }
        }
        scope.launch {
            // A guest pairing while the screen is open is a person to wait on; the window refreshes with the network.
            while (isActive) {
                if (paused && guests.guests.value.isEmpty() && pairingOver()) {
                    // The person is away and the code has run out: nothing is left to wait for.
                    stop()
                }
                delay(2000)
            }
        }
    }

    /** Hosting is wanted and a guest is paired, so something has to keep this process alive. */
    val keepAlive: StateFlow<Boolean> =
        combine(wanted, guests.guests) { w, g -> w && g.isNotEmpty() }.stateIn(scope, SharingStarted.Eagerly, false)

    private fun pairingOver(): Boolean = clock() >= pairingExpires || host?.currentPairing(networks.pairingAddresses()) == null

    // The core opens once; it reads its files and checks the key, and does not listen until start().
    private suspend fun openCore(): SendHost = opening.withLock {
        host?.let { return it }
        val key = identity().also { this.key = it }
        val opened = SendHost.open(SendHostSettings(rustDir.path, staging.path, hostName()), key.sendIdentity(), platform, Events())
        // A key that changed (a restore on another phone, where the Keystore key did not come along) is no key any guest pinned.
        val fingerprint = hex(key.fingerprint)
        val kept = runCatching { fingerprintFile.readText().trim() }.getOrNull()
        if (kept != fingerprint) {
            opened.devices().forEach { opened.removeDevice(it.id) }
            fingerprintFile.writeAtomically(fingerprint)
        }
        outbox.attach(opened)
        guests.set(opened.devices().map { it.toGuest() })
        host = opened
        withContext(Dispatchers.IO) { sweep() }
        opened
    }

    /** Files the core completed in an earlier run that were not placed in the media store. */
    private fun sweep() {
        for (file in publisher.pending()) place(null, file, publisher.isGallery(file), false)
    }

    /** The Receive screen opened: listens, and shows a code. */
    fun open() {
        screenOpen = true
        paused = false
        start()
        if (shown.value.running) {
            ensurePairing()
            publish()
        }
    }

    // A screen that comes back, a rotation included, finds the code it left rather than a new one.
    private fun ensurePairing() {
        val current = host ?: return
        if (current.currentPairing(networks.pairingAddresses()) == null) openPairing()
    }

    private fun openPairing() {
        val current = host ?: return
        try {
            current.openPairing(networks.pairingAddresses())
            pairingExpires = clock() + PAIRING_LIFETIME_MS
            pairedSinceOpen = false
        } catch (e: SendFailure) {
            // No address to be reached on: the screen says so, and the next refresh tries again.
        }
    }

    /** The app went out of view with the Receive screen open: the code stays good until it runs out, and only what waits is declined. */
    fun pause() {
        paused = true
        declinePending()
    }

    /** The person left the Receive screen: no code is shown and what waits for an answer is declined. */
    fun leave() {
        screenOpen = false
        paused = false
        closePairing()
        shown.value = shown.value.copy(pairing = null)
        if (guests.guests.value.isEmpty()) stop()
    }

    private fun closePairing() {
        host?.closePairing()
        declinePending()
    }

    /** The person left or the host stopped without answering: what waits is declined. */
    private fun declinePending() {
        question.value?.respond(false)
    }

    /** The person stopped receiving, or there is nobody left to receive for. */
    fun stop() = halt(forget = true)

    /** The system ended the service for its time budget: hosting stays wanted, and resumes when the app is in front again. */
    fun suspendHosting() = halt(forget = false)

    /** Starts hosting again when it was wanted and a guest is paired; called while the app is in front, since only then may a service start. */
    fun resumeIfWanted() {
        if (hostingFile.exists() && guests.guests.value.isNotEmpty()) start()
    }

    private fun halt(forget: Boolean) {
        screenOpen = false
        paused = false
        closePairing()
        if (forget) hostingFile.delete()
        wanted.value = false
        feed.refresh()
        supervisor?.cancel()
        retiring = supervisor
        supervisor = null
    }

    fun answer(allow: Boolean) {
        question.value?.respond(allow)
    }

    /** Starts the server unless it is up; keeps it up until [stop], with a longer wait after each failure to start. */
    @Synchronized
    fun start() {
        if (supervisor?.isActive == true) return
        wanted.value = true
        runCatching { hostingFile.apply { parentFile?.mkdirs() }.writeText("1") }
        val previous = retiring
        supervisor = scope.launch {
            // The run being stopped puts its state and announcement away first, so it cannot undo this one.
            previous?.join()
            loaded.await()
            var wait = 1000L
            while (isActive) {
                val running = try {
                    val core = openCore()
                    core to core.start(preferredPort.toUShort()).toInt()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    shown.value = ReceiveState(error = e.message ?: "Could not start.")
                    delay(wait)
                    wait = minOf(wait * 2, 30_000L)
                    continue
                }
                wait = 1000L
                serve(running.first, running.second)
            }
        }
    }

    // Listens until the run is cancelled; the core keeps serving by itself, so this announces it and keeps the screen and the queue up to date.
    private suspend fun serve(core: SendHost, port: Int) {
        try {
            advertiser?.register(port, core.hostId(), hostName())
            shown.value = ReceiveState(running = true, port = port)
            feed.resume()
            if (screenOpen) ensurePairing()
            publish()
            while (true) {
                withContext(Dispatchers.IO) { tick(core) }
                delay(1000)
            }
        } finally {
            withContext(NonCancellable) {
                advertiser?.unregister()
                core.stop()
                shown.value = ReceiveState()
            }
        }
    }

    private var ticks = 0

    private fun tick(core: SendHost) {
        outbox.poll()
        if (++ticks % 2 != 0) return
        if (screenOpen && !paused) {
            val offer = core.currentPairing(networks.pairingAddresses())
            // A code that is gone: used (a guest paired) or run out starts the next one; closed by wrong tries waits for the person.
            if (offer == null && question.value == null && (pairedSinceOpen || clock() >= pairingExpires)) openPairing()
            publish()
        }
    }

    private fun publish() {
        val current = shown.value
        val core = host
        if (!current.running || core == null) return
        val addresses = networks.pairingAddresses()
        val label = networks.subnets().firstOrNull { it.address.hostAddress?.substringBefore('%') == addresses.firstOrNull() }
            ?.let { Subnet(it.name, 0, 0).kind().label }
        val offer = if (screenOpen) core.currentPairing(addresses) else null
        val pairing = when {
            !screenOpen -> null
            offer != null -> PairingInfo(offer.link, "${offer.shortCode.take(4)}-${offer.shortCode.drop(4)}", offer.matchCode, offer.checkCode, pairingExpires)
            question.value == null && !pairedSinceOpen && clock() < pairingExpires -> PairingInfo("", "", "", "", pairingExpires, closed = true)
            else -> null
        }
        shown.value = current.copy(link = label, pairing = pairing)
    }

    /** The code was closed by too many wrong tries; the person asks for another. */
    fun newCode() {
        openPairing()
        publish()
    }

    suspend fun removeGuest(id: String) {
        openCore().removeDevice(id)
    }

    /** Queues text for a guest; a lone http or https address goes as a link. Returns why it was refused, or null. */
    fun queueText(guest: Guest, text: String, clip: Boolean = false): String? {
        val trimmed = text.trim()
        return try {
            val item = if (isAcceptableUrl(trimmed) && ' ' !in trimmed) outbox.queueLink(guest.id, trimmed, clip) else outbox.queueText(guest.id, text, clip)
            queued(guest, item, if (item.kind == "link") EntryKind.Link else EntryKind.Text, item.url ?: item.text.orEmpty())
            null
        } catch (e: IllegalArgumentException) {
            "That is more than the 1 MB a note can hold. Send it as a file instead."
        } catch (e: Exception) {
            e.message ?: "Not queued."
        }
    }

    /** Copies what was picked or shared into this app's storage and queues it for a guest. */
    fun queueUris(guest: Guest, resolver: ContentResolver, uris: List<Uri>, clip: Boolean = false) {
        for (uri in uris) {
            try {
                var name = uri.lastPathSegment ?: "file"
                var size: Long? = null
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
                    if (it.moveToFirst()) {
                        it.getString(0)?.let { n -> name = n }
                        if (!it.isNull(1)) size = it.getLong(1)
                    }
                }
                val item = outbox.queueFile(guest.id, name, resolver.getType(uri), size, clip = clip) { resolver.openInputStream(uri) ?: throw java.io.IOException("Cannot open $uri") }
                queued(guest, item, EntryKind.File, item.name.orEmpty())
            } catch (e: Exception) {
                // One file that cannot be read must not stop the ones behind it.
                timeline.add(
                    TimelineEntry(newId(), clock(), Direction.Sent, EntryKind.File, guest.name, uri.lastPathSegment ?: "file", state = EntryState.Failed, detail = e.message.orEmpty()),
                )
                timeline.save()
            }
        }
    }

    private fun queued(guest: Guest, item: OutboxItem, kind: EntryKind, title: String) {
        timeline.add(
            TimelineEntry(
                "out-${item.id}", clock(), Direction.Sent, kind, guest.name, title, detail = "Waiting for ${guest.name} to pick it up",
                state = EntryState.Active, totalBytes = item.size ?: 0, mime = item.mime, clip = item.clip,
            ),
        )
        timeline.save()
    }

    // The files a guest sent are placed in the media store, and the timeline hears of each when it is there.
    private fun place(deviceName: String?, file: File, gallery: Boolean, clip: Boolean, deviceId: String? = null) {
        // A file found in staging without its event is named for the folder the core made for the device.
        val from = deviceName ?: file.relativeTo(staging).invariantSeparatorsPath.substringBefore('/')
        val published = try {
            publisher.publish(file, gallery) ?: return
        } catch (e: Exception) {
            timeline.add(
                TimelineEntry(
                    "in-${newId()}", clock(), Direction.Received, EntryKind.File, from, file.name,
                    state = EntryState.Failed, detail = e.message.orEmpty(),
                ),
            )
            timeline.save()
            return
        }
        if (published.duplicate) return
        if (gallery) {
            // A gallery is thousands of files: one entry counts them.
            val id = "gallery-in-${deviceId ?: from}"
            val before = timeline.get(id)
            timeline.add(
                TimelineEntry(
                    id, clock(), Direction.Received, EntryKind.Gallery, from, "Photos and videos", state = EntryState.Done,
                    count = (before?.count ?: 0) + 1, bytes = (before?.bytes ?: 0) + published.size,
                ),
            )
        } else {
            timeline.add(
                TimelineEntry(
                    "in-${newId()}", clock(), Direction.Received, EntryKind.File, from, published.name, state = EntryState.Done,
                    bytes = published.size, totalBytes = published.size, uri = published.uri, mime = published.mime, clip = clip,
                ),
            )
            notifyReceived(published.name.hashCode(), from, published.name)
            if (clip) clipContent(EntryKind.File, published.name, published.uri, published.mime)?.let { onClip(it, from) }
        }
        timeline.save()
    }

    private inner class Events : SendHostEvents {
        override suspend fun approvePairing(guestId: String, guestName: String, platform: String, matchCode: String): Boolean {
            pairedSinceOpen = true
            val asked = Approval(cleanName(guestName).ifEmpty { "Phone" }, cleanName(platform), matchCode, guestId)
            question.value = asked
            try {
                return asked.answer.await()
            } finally {
                // Declined, answered, timed out or hung up on: the prompt goes either way.
                asked.respond(false)
                question.compareAndSet(asked, null)
            }
        }

        override fun approvalSettled(guestId: String) {
            question.value?.takeIf { it.guestId == guestId }?.respond(false)
        }

        override fun devicePaired(device: SendDevice) {
            pairedSinceOpen = true
            guests.put(device.toGuest())
        }

        override fun deviceRemoved(device: SendDevice) {
            guests.remove(device.id)
            // The core is mid-call here, so what talks to it again runs on its own thread.
            scope.launch(Dispatchers.IO) {
                feed.forget(device.id)
                outbox.clear(device.id)
                if (guests.guests.value.isEmpty() && !screenOpen) stop()
            }
        }

        override fun textReceived(item: SendReceivedText) {
            val body = item.text ?: item.url ?: return
            val kind = receivedKind(item.kind, body)
            val id = newId()
            timeline.add(TimelineEntry(id, clock(), Direction.Received, kind, item.deviceName, body, state = EntryState.Done, clip = item.clip))
            notifyReceived(id.hashCode(), item.deviceName, body)
            if (item.clip) clipContent(kind, body, null, null)?.let { onClip(it, item.deviceName) }
        }

        override fun fileReceived(file: SendReceivedFile) {
            val staged = File(file.path)
            scope.launch(Dispatchers.IO) { place(file.deviceName, staged, file.sourceId != null, file.clip, file.deviceId) }
        }
    }
}
