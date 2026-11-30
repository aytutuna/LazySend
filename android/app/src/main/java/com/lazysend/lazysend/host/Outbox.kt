package com.lazysend.lazysend.host

import java.io.File
import java.io.InputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHostInterface
import uniffi.lazy_link_ffi.SendOutboxItem

/** Something this phone wants a guest to have. A file is a copy in the app's storage until the guest has it. */
data class OutboxItem(
    val id: String,
    val deviceId: String,
    val kind: String,
    val text: String? = null,
    val url: String? = null,
    val path: String? = null,
    val name: String? = null,
    val size: Long? = null,
    val mime: String? = null,
    val sourceId: String? = null,
    /** When the asset was taken, epoch milliseconds. */
    val taken: Long? = null,
    val queued: Long,
    val clip: Boolean = false,
)

/** The guest already has as many items waiting as the outbox holds. */
class OutboxFullException : IllegalStateException("Too many items wait for this device.")

/** The phone is too full to make another copy. */
class LowStorageException : IllegalStateException("This phone is almost out of storage.")

private fun SendOutboxItem.toItem() = OutboxItem(id, deviceId, kind, text, url, path, name, size, mime, sourceId, takenMs, queued = queuedMs, clip = clip)

/**
 * What waits for each guest to pick it up, kept by the Rust core. A file is copied into [copies] when it is queued and the copy
 * goes when the guest has acknowledged it; the core says nothing about that, so [poll] finds the items that left the queue.
 * Safe to use from any thread.
 */
class Outbox(
    private val copies: File,
    private val freeSpace: () -> Long = { Long.MAX_VALUE },
) {
    @Volatile
    private var host: SendHostInterface? = null
    // The items this phone has queued that no guest has acknowledged, as far as [poll] has seen. What the screens and the feed read is
    // this list, so an item a guest has taken but [poll] has not found yet still counts as waiting, and is never both gone and not sent.
    private val known = LinkedHashMap<String, OutboxItem>()
    private val listeners = CopyOnWriteArrayList<(OutboxItem) -> Unit>()

    /** Called with each item a guest acknowledged, after it left the queue and its copy was deleted. */
    fun addListener(listener: (OutboxItem) -> Unit) {
        listeners += listener
    }

    /** The core is open: what it still holds from an earlier run is known, and a copy nothing points to is left from a process that died. */
    @Synchronized
    fun attach(opened: SendHostInterface) {
        val items = opened.devices().flatMap { d -> opened.pending(d.id).map { it.toItem() } }
        items.forEach { known[it.id] = it }
        // Opened for use only once what it holds is known, so nothing queued meanwhile is taken for an earlier run's.
        host = opened
        val kept = items.mapNotNull { it.path }.map { File(it).parentFile?.path }.toSet()
        copies.listFiles()?.filter { it.path !in kept }?.forEach { it.deleteRecursively() }
    }

    private fun core(): SendHostInterface = host ?: throw java.io.IOException("The link is not ready yet.")

    /** How many items wait, so a screen can show it. */
    val count: Int @Synchronized get() = known.size

    @Synchronized
    fun pending(deviceId: String): List<OutboxItem> = known.values.filter { it.deviceId == deviceId }

    @Synchronized
    fun find(deviceId: String, id: String): OutboxItem? = known[id]?.takeIf { it.deviceId == deviceId }

    fun queueText(deviceId: String, text: String, clip: Boolean = false): OutboxItem = queued(deviceId, "text") { core().queueText(deviceId, text, clip) }

    fun queueLink(deviceId: String, url: String, clip: Boolean = false): OutboxItem = queued(deviceId, "link") { core().queueLink(deviceId, url, clip) }

    private fun queued(deviceId: String, kind: String, path: String? = null, queue: () -> String): OutboxItem {
        val id = try {
            queue()
        } catch (e: SendFailure.Invalid) {
            throw if (e.reason == "Full") OutboxFullException() else IllegalArgumentException(e.reason)
        }
        // A guest that is quick may have taken it already; it was queued all the same, and the next poll finds it gone.
        val item = core().findPending(deviceId, id)?.toItem() ?: OutboxItem(id, deviceId, kind, path = path, queued = 0)
        synchronized(this) { known[id] = item }
        return item
    }

    /**
     * Copies what [open] reads (about [size] bytes, when known) into the app's storage and queues it; the copy is deleted once
     * the guest has it. A file from this phone's library carries its [sourceId] and when it was [taken].
     */
    fun queueFile(
        deviceId: String,
        name: String,
        mime: String?,
        size: Long? = null,
        sourceId: String? = null,
        taken: Long? = null,
        clip: Boolean = false,
        open: () -> InputStream,
    ): OutboxItem = queueCopy(deviceId, name, mime, size, sourceId, taken, clip, fill = { copy -> open().use { input -> copy.outputStream().use { input.copyTo(it) } } }, undo = {})

    /**
     * Queues a file this phone already keeps by moving it into the outbox's storage instead of copying it; when it cannot be queued it is
     * put back where it was, so a file that was only kept here is never lost.
     */
    fun queueMoved(deviceId: String, source: File, name: String, mime: String?, sourceId: String? = null, taken: Long? = null, clip: Boolean = false): OutboxItem =
        queueCopy(
            deviceId, name, mime, source.length(), sourceId, taken, clip,
            fill = { copy -> if (!source.renameTo(copy)) source.copyTo(copy) },
            undo = { copy -> if (copy.exists() && !source.exists() && !copy.renameTo(source)) copy.copyTo(source) },
        ).also { source.delete() }

    private fun queueCopy(
        deviceId: String,
        name: String,
        mime: String?,
        size: Long?,
        sourceId: String?,
        taken: Long?,
        clip: Boolean,
        fill: (File) -> Unit,
        undo: (File) -> Unit,
    ): OutboxItem {
        val core = core()
        if (pending(deviceId).size >= MAX_QUEUED) throw OutboxFullException()
        // The copy is made here, so the 1 GiB floor holds for it as it does for what arrives.
        if (freeSpace() - (size ?: 0) < MIN_FREE_BYTES) throw LowStorageException()
        // The core names the item after the file, so the copy keeps the name in a folder of its own.
        val folder = File(copies, newId())
        val copy = File(folder, cleanFileName(name))
        folder.mkdirs()
        try {
            fill(copy)
            return queued(deviceId, "file", copy.path) { core.queueFile(deviceId, copy.path, mime, sourceId, taken, clip) }
        } catch (e: Exception) {
            undo(copy)
            folder.deleteRecursively()
            throw e
        }
    }

    /** Finds the items a guest has acknowledged since the last look: they are gone from the queue; one taken back here is already out of the list. */
    @Synchronized
    fun poll() {
        val core = host ?: return
        // What was known before the queue is read: an item queued meanwhile is not gone, only not seen yet.
        val before = known.toMap()
        val now = core.devices().flatMap { d -> core.pending(d.id) }.mapTo(HashSet()) { it.id }
        for ((id, item) in before) {
            if (id in now) continue
            deleteCopy(item)
            listeners.forEach { it(item) }
            known.remove(id)
        }
    }

    /** Takes the gallery items back out for the guest without acknowledging them, with their copies; returns how many. */
    fun removeGalleryItems(deviceId: String): Int = takeBack(deviceId) { it.sourceId != null }

    /** Drops everything waiting for the guest (it was removed). */
    fun clear(deviceId: String) {
        takeBack(deviceId) { true }
    }

    @Synchronized
    private fun takeBack(deviceId: String, which: (OutboxItem) -> Boolean): Int {
        val core = host ?: return 0
        val mine = core.pending(deviceId).map { it.toItem() }.filter(which)
        for (item in mine) {
            core.withdraw(deviceId, item.id)
            known.remove(item.id)
            deleteCopy(item)
        }
        return mine.size
    }

    private fun deleteCopy(item: OutboxItem) {
        item.path?.let { File(it).parentFile?.takeIf { dir -> dir.parentFile == copies }?.deleteRecursively() }
    }
}
