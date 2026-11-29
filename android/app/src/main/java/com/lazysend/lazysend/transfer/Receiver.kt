package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.data.TimelineEntry
import com.lazysend.lazysend.link.MAX_OUTBOX_WAIT
import com.lazysend.lazysend.link.isCancelled
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.coroutineContext
import uniffi.lazy_link_ffi.SendCollectSink
import uniffi.lazy_link_ffi.SendCollectedItem
import uniffi.lazy_link_ffi.SendCollector
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendPlatform

private const val GALLERY_SAVE_EVERY = 20

/** This phone has no room left. The item stays queued on the PC and is asked for again later. */
class StorageFullException(cause: Exception) : IOException(cause.message, cause)

internal fun isOutOfSpace(e: IOException): Boolean = e.message.orEmpty().let { "ENOSPC" in it || "No space left" in it }

/**
 * Takes what the PC has queued for this phone through the Rust core: text and links into the timeline, files into the media store.
 * The core writes a file into [staging] and acknowledges it; [publisher] puts it where the person finds it.
 */
class Receiver(
    private val links: PcLinks,
    private val timeline: Timeline,
    private val publisher: ReceivedPublisher,
    private val staging: File,
    private val indexDir: File,
    private val platform: SendPlatform,
    private val phoneId: () -> String,
    private val notify: (id: Int, title: String, text: String) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
    private val onClip: (ClipContent, String) -> Unit = { _, _ -> },
) {
    // The foreground watch and the periodic check could ask for the same item; one at a time per PC keeps them off each other's file.
    private val locks = ConcurrentHashMap<String, Mutex>()
    private val watching = ConcurrentHashMap.newKeySet<String>()

    // Gallery files have no timeline entry of their own; the row is written every 20 files, so the last few are written at the end of an ask.
    @Volatile private var galleryUnsaved = false

    // Said once until a file gets through, as the item is asked for again every little while.
    @Volatile private var fullTold = false

    /** Takes everything pending on [pc] once, unless it is being watched; with [wait] above 0 it holds the request open until something comes. */
    suspend fun collect(pc: Pc, wait: Int): Int {
        if (pc.id in watching) return 0
        val collector = collectorFor(pc) ?: return 0
        val sink = Sink(pc)
        try {
            while (ask(pc, collector, wait, sink)) Unit
        } finally {
            collector.close()
        }
        return sink.taken
    }

    private fun collectorFor(pc: Pc): SendCollector? {
        val record = links.record(links.pc(pc.id) ?: pc) ?: return null
        return SendCollector(record, phoneId(), staging.path, indexDir.path, platform)
    }

    private suspend fun ask(pc: Pc, collector: SendCollector, wait: Int, sink: Sink): Boolean = locks.getOrPut(pc.id) { Mutex() }.withLock {
        try {
            collector.collect(wait.coerceAtMost(MAX_OUTBOX_WAIT).toULong(), sink)
        } catch (e: CancellationException) {
            collector.cancel()
            throw e
        } finally {
            // The gallery row is written every 20 files, so the last few are written here.
            if (galleryUnsaved) {
                galleryUnsaved = false
                timeline.save()
            }
            runCatching { links.remember(pc, collector.host()) }
        }
    }

    /** Keeps asking the PC for items until the caller cancels it or the PC no longer knows this phone. */
    suspend fun watch(pc: Pc) {
        if (!watching.add(pc.id)) return
        try {
            while (true) {
                coroutineContext.ensureActive()
                val reached = links.awaitReachable(pc) ?: return
                val collector = collectorFor(pc)
                if (collector == null) {
                    delay(30_000)
                    continue
                }
                val sink = Sink(pc)
                try {
                    var more = false
                    while (true) more = ask(pc, collector, if (more) 0 else MAX_OUTBOX_WAIT, sink).also { links.reached(pc, reached.host) }
                } catch (e: SendFailure.Refused) {
                    if (e.status.toInt() == 401) return
                    delay(5000)
                } catch (e: SendFailure.DiskFull) {
                    storageFull(pc, e.reason)
                    delay(30_000)
                } catch (e: SendFailure.FolderUnusable) {
                    storageFull(pc, e.reason)
                    delay(30_000)
                } catch (e: SendFailure) {
                    if (e.isCancelled()) throw CancellationException("The watch was cancelled.")
                    links.lost(pc.id)
                    delay(2000)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    delay(5000)
                } finally {
                    collector.close()
                }
            }
        } finally {
            watching.remove(pc.id)
        }
    }

    private fun storageFull(pc: Pc, reason: String) {
        if (!fullTold) {
            fullTold = true
            notify("storage-full".hashCode(), pc.name, "This phone cannot save files now ($reason). Files stay queued on ${pc.name} until it can.")
        }
    }

    /** The PC was removed: its received assets are forgotten. */
    fun forget(pcId: String) {
        File(indexDir, "$pcId.txt").delete()
    }

    /** Hears each item as the core takes it and turns it into what the timeline shows. */
    private inner class Sink(private val pc: Pc) : SendCollectSink {
        var taken = 0

        override fun item(item: SendCollectedItem) {
            taken++
            try {
                take(item)
            } catch (e: Exception) {
                // One item that cannot be stored must not stop the ones behind it; it is acknowledged already.
                fail(item.id, item.kind, item.path?.let { File(it).name }, e.message)
            }
        }

        override fun failed(id: String, reason: String) = fail(id, "file", null, reason)

        private fun take(item: SendCollectedItem) {
            val id = "in-${item.id}"
            if (timeline.get(id)?.state == EntryState.Done) return
            when (item.kind) {
                "text", "link" -> {
                    val body = item.text ?: item.url ?: return
                    val kind = receivedKind(item.kind, body)
                    timeline.add(TimelineEntry(id, clock(), Direction.Received, kind, pc.name, body, state = EntryState.Done, clip = item.clip))
                    notify(id.hashCode(), pc.name, body)
                    if (item.clip) clipContent(kind, body, null, null)?.let { onClip(it, pc.name) }
                }
                "file" -> {
                    val staged = File(item.path ?: return)
                    val gallery = item.sourceId != null
                    val published = try {
                        publisher.publish(staged, gallery) ?: return
                    } catch (e: IOException) {
                        if (isOutOfSpace(e)) storageFull(pc, "no room") else throw e
                        return
                    }
                    fullTold = false
                    if (published.duplicate) return
                    if (gallery) galleryReceived(published.size) else fileReceived(id, published, item.clip)
                }
            }
        }

        private fun fileReceived(id: String, published: ReceivedPublisher.Published, clip: Boolean) {
            timeline.add(
                TimelineEntry(
                    id, clock(), Direction.Received, EntryKind.File, pc.name, published.name, state = EntryState.Done,
                    bytes = published.size, totalBytes = published.size, uri = published.uri, mime = published.mime, clip = clip,
                ),
            )
            timeline.save()
            notify(id.hashCode(), pc.name, published.name)
            if (clip) clipContent(EntryKind.File, published.name, published.uri, published.mime)?.let { onClip(it, pc.name) }
        }

        /** A file from the host's photo library is counted in one row for the host. */
        private fun galleryReceived(size: Long) {
            val row = "gallery-from-${pc.id}"
            val before = timeline.get(row)
            if (before == null) {
                timeline.add(TimelineEntry(row, clock(), Direction.Received, EntryKind.Gallery, pc.name, "Photos and videos", state = EntryState.Done, count = 1, bytes = size))
            } else {
                timeline.update(row) { it.copy(time = clock(), count = it.count + 1, bytes = it.bytes + size) }
                if ((before.count + 1) % GALLERY_SAVE_EVERY == 0) timeline.save() else galleryUnsaved = true
            }
        }

        private fun fail(itemId: String, kind: String, name: String?, reason: String?) {
            val id = "in-$itemId"
            if (timeline.get(id) != null) {
                timeline.update(id) { it.copy(state = EntryState.Failed, detail = reason.orEmpty(), uri = null) }
            } else {
                timeline.add(
                    TimelineEntry(
                        id, clock(), Direction.Received, if (kind == "file") EntryKind.File else EntryKind.Text, pc.name, name ?: "",
                        state = EntryState.Failed, detail = reason.orEmpty(),
                    ),
                )
            }
            timeline.save()
        }
    }
}
