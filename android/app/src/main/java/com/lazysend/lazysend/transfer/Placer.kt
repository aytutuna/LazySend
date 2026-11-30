package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.data.TimelineEntry
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap

/**
 * Puts what the core finished in staging into the media store and tells the timeline, for files from guests of this phone and from
 * the computers it is a guest of. A file that cannot be placed stays in staging, its row says why, and [sweep] tries it again, so the
 * row of a repeated failure is the same row.
 */
class Placer(
    private val staging: File,
    private val publisher: ReceivedPublisher,
    private val timeline: Timeline,
    private val notify: (id: Int, title: String, text: String) -> Unit,
    private val onClip: (ClipContent, String) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    sealed interface Result {
        data object Placed : Result
        data object Duplicate : Result

        /** [full] when the phone has no room; the file stays in staging either way. */
        class Failed(val reason: String, val full: Boolean) : Result
    }

    // When a finished file in staging was first seen by a sweep: the core may have just renamed it into place, and the code that
    // heard of it is about to place it, so a sweep leaves a file alone until it has lain there for a while.
    private val seen = ConcurrentHashMap<String, Long>()

    // The row a failed file was shown on, so the sweep that places it later makes that row right.
    private val rows = ConcurrentHashMap<String, String>()

    // The row of a library is written every few files, not each time: [flush] writes the rest.
    @Volatile private var unsaved = 0
    private val galleryLock = Any()

    /**
     * Places [file]. [entryId] is the row of the file and [galleryRow] the one that counts a library's files; [deviceId] is for the
     * row of a file found in staging without its event.
     */
    fun place(from: String, file: File, gallery: Boolean, clip: Boolean, entryId: String, galleryRow: String): Result {
        val published = try {
            publisher.publish(file, gallery) ?: return Result.Duplicate
        } catch (e: IOException) {
            return failed(from, file, entryId, e.message.orEmpty(), full = isOutOfSpace(e))
        } catch (e: Exception) {
            return failed(from, file, entryId, e.message.orEmpty(), full = false)
        }
        if (published.duplicate) return Result.Duplicate
        if (gallery) {
            // A gallery is thousands of files: one row counts them, and two files placed at once both count.
            synchronized(galleryLock) {
                if (timeline.get(entryId) != null) timeline.remove(entryId)
                val before = timeline.get(galleryRow)
                timeline.add(
                    TimelineEntry(
                        galleryRow, clock(), Direction.Received, EntryKind.Gallery, from, "Photos and videos", state = EntryState.Done,
                        count = (before?.count ?: 0) + 1, bytes = (before?.bytes ?: 0) + published.size,
                    ),
                )
            }
        } else {
            timeline.add(
                TimelineEntry(
                    entryId, clock(), Direction.Received, EntryKind.File, from, published.name, state = EntryState.Done,
                    bytes = published.size, totalBytes = published.size, uri = published.uri, mime = published.mime, clip = clip,
                ),
            )
            notify(published.name.hashCode(), from, published.name)
            if (clip) clipContent(EntryKind.File, published.name, published.uri, published.mime)?.let { onClip(it, from) }
        }
        if (gallery && ++unsaved < SAVE_EVERY) return Result.Placed
        unsaved = 0
        timeline.save()
        return Result.Placed
    }

    /** Writes the library row if it has files not written yet. */
    fun flush() {
        if (unsaved == 0) return
        unsaved = 0
        timeline.save()
    }

    private fun failed(from: String, file: File, entryId: String, reason: String, full: Boolean): Result {
        rows[file.path] = entryId
        val detail = if (full) "No room on this phone. It is saved when there is." else reason
        if (timeline.get(entryId) != null) {
            timeline.update(entryId) { it.copy(state = EntryState.Failed, detail = detail) }
        } else {
            timeline.add(TimelineEntry(entryId, clock(), Direction.Received, EntryKind.File, from, file.name, state = EntryState.Failed, detail = detail))
        }
        timeline.save()
        return Result.Failed(reason, full)
    }

    /**
     * Places what the core finished and nobody placed: left from a run that stopped, or from a failure like a full phone. Only what a
     * sweep saw at least [minAgeMs] ago goes, also just after the start, since the host and the watches are running by then. One sweep
     * runs at a time.
     */
    @Synchronized
    fun sweep(minAgeMs: Long = 60_000) {
        val now = clock()
        val present = publisher.pending()
        seen.keys.retainAll(present.map { it.path }.toSet())
        rows.keys.retainAll(present.map { it.path }.toSet())
        for (file in present) {
            val first = seen.getOrPut(file.path) { now }
            if (now - first < minAgeMs) continue
            val from = file.relativeTo(staging).invariantSeparatorsPath.substringBefore('/')
            val id = rows[file.path] ?: ("in-staged-" + Integer.toHexString(file.relativeTo(staging).path.hashCode()))
            val result = place(from, file, publisher.isGallery(file), false, id, "gallery-staged-$from")
            if (result !is Result.Failed) {
                seen.remove(file.path)
                rows.remove(file.path)
            }
        }
        flush()
    }

    companion object {
        private const val SAVE_EVERY = 20
    }
}
