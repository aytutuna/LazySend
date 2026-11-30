package com.lazysend.lazysend.host

import com.lazysend.lazysend.link.LinkJson
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

@Serializable
private class OldGuests(val guests: List<OldGuest> = emptyList())

// The Rust core names these fields alike, so the entries are copied as they are.
@Serializable
private class OldGuest(
    val id: String,
    val name: String,
    val platform: String,
    val appVersion: String,
    val secretHash: String,
    val paired: Long? = null,
    val lastSeen: Long? = null,
)

// What the Kotlin host had queued for its guests; a file is a copy under outgoing/.
@Serializable
private class OldItem(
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
    val taken: Long? = null,
    val clip: Boolean = false,
)

@Serializable
private class OldOutbox(val items: List<OldItem> = emptyList())

@Serializable
private class Devices(val desktopId: String, val devices: List<OldGuest>)

/**
 * Takes what the Kotlin host kept (its guests, with this phone's id as a host, and the library ids it had received) into the Rust
 * core's folder, so a guest that paired before still holds a secret the core accepts. It runs once: migrated.txt in the Rust folder is
 * written last. Unfinished receives are not taken over: the half-written files are deleted through [discard] and the guests send them
 * again. What was queued for the guests is kept in old-outbox.json, with its copies, until [requeue] has put it in the core's queue.
 */
object HostMigration {
    fun toRust(old: File, rust: File, hostId: String, discard: (String) -> Unit = {}) {
        val marker = File(rust, "migrated.txt")
        if (marker.exists()) return
        rust.mkdirs()
        val devices = File(rust, "devices.json")
        if (!devices.exists()) {
            val guests = loadJson(File(old, "guests.json")) { OldGuests() }.guests
            devices.writeAtomically(LinkJson.encodeToString(Devices(hostId, guests)))
        }
        File(old, "index").listFiles { f -> f.extension == "txt" }?.forEach { merge(it, File(File(rust, "index"), it.name)) }
        File(old, "incoming").listFiles { f -> f.extension == "json" }?.forEach { file ->
            runCatching {
                val record = LinkJson.parseToJsonElement(file.readText()).jsonObject
                if (record["done"]?.jsonPrimitive?.content != "true") record["uri"]?.jsonPrimitive?.content?.takeIf { it.isNotEmpty() }?.let(discard)
            }
        }
        File(old, "outbox.json").takeIf { it.exists() }?.copyTo(File(rust, "old-outbox.json"), overwrite = true)
        marker.writeAtomically("1")
    }

    /** What became of one item of the old queue: its new item, or why it was not kept. [retry] says it stays for the next start. */
    class Requeued(val oldId: String, val deviceId: String, val item: OutboxItem?, val why: String?, val retry: Boolean = false)

    /**
     * Queues again, in the core's queue, what the Kotlin host had waiting for its guests. A copy is moved into the outbox, not copied, and
     * old-outbox.json is written again after each item, so a run that stops half way carries on with what is left and never queues
     * an item twice. An item the phone has no room for, or the queue has none for, stays for the next start; one that cannot be
     * kept for good (its guest is gone, its copy is gone) is dropped with its copy. Call it once the core is open; [outbox] queues for
     * it, and [each] hears of every item as it is done.
     */
    fun requeue(old: File, rust: File, outbox: Outbox, guests: Set<String>, each: (Requeued) -> Unit = {}): List<Requeued> {
        val list = File(rust, "old-outbox.json")
        if (!list.exists()) return emptyList()
        var left = loadJson(list) { OldOutbox() }.items
        val done = ArrayList<Requeued>()
        for (it in left) {
            val result = requeueOne(it, outbox, guests)
            done += result
            if (!result.retry) {
                left = left - it
                list.writeAtomically(LinkJson.encodeToString(OldOutbox(left)))
            }
            each(result)
        }
        if (left.isEmpty()) {
            File(old, "outgoing").deleteRecursively()
            list.delete()
        }
        return done
    }

    private fun requeueOne(it: OldItem, outbox: Outbox, guests: Set<String>): Requeued {
        val copy = it.path?.let(::File)
        fun dropped(why: String) = Requeued(it.id, it.deviceId, null, why).also { copy?.delete() }
        if (it.deviceId !in guests) return dropped("That device is not paired any more.")
        return try {
            val queued = when (it.kind) {
                "text" -> outbox.queueText(it.deviceId, it.text.orEmpty(), it.clip)
                "link" -> outbox.queueLink(it.deviceId, it.url.orEmpty(), it.clip)
                else -> {
                    if (copy == null || !copy.isFile) return dropped("The copy is gone.")
                    outbox.queueMoved(it.deviceId, copy, it.name ?: "file", it.mime, it.sourceId, it.taken, it.clip)
                }
            }
            Requeued(it.id, it.deviceId, queued, null)
        } catch (e: LowStorageException) {
            Requeued(it.id, it.deviceId, null, e.message, retry = true)
        } catch (e: OutboxFullException) {
            Requeued(it.id, it.deviceId, null, e.message, retry = true)
        } catch (e: Exception) {
            dropped(e.message ?: "Not queued again.")
        }
    }

    /** The guests the core holds, read from its file. */
    fun guestsIn(rust: File): List<Guest> = loadJson(File(rust, "devices.json")) { Devices("", emptyList()) }.devices.map { Guest(it.id, it.name, it.platform, it.appVersion) }

    /** The ids of [from] added to [to]. */
    private fun merge(from: File, to: File) {
        val known = if (to.exists()) to.readLines().filter { it.isNotEmpty() }.toHashSet() else HashSet()
        val added = from.readLines().filter { it.isNotEmpty() && known.add(it) }
        if (added.isEmpty()) return
        to.parentFile?.mkdirs()
        to.appendText(added.joinToString("") { it + "\n" })
    }
}
