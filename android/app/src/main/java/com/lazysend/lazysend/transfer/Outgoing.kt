package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.host.cleanFileName
import com.lazysend.lazysend.link.LinkJson
import java.io.File
import java.io.InputStream
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

/** A file waiting to go to a PC. Its copy stays in the app's own folder until the PC has it. */
@Serializable
data class OutgoingSend(
    /** The id of the timeline row too. */
    val id: String,
    val pcId: String,
    val name: String,
    val size: Long,
    val mime: String?,
    val modified: String?,
    val clip: Boolean,
    val at: Long,
    /** Kept across attempts, so the PC knows a repeat for the file it already has. */
    val sendId: String,
    /** The computer refused it for good (not a 401, a timeout or a rate limit); only the person's Send again tries it again. */
    val refused: Boolean = false,
)

/** The unfinished sends to PCs and their copies: `list.json` and one folder per send in a folder the system never clears. */
class Outgoing(private val folder: File) {
    private val list = File(folder, "list.json")
    private var sends: List<OutgoingSend> = runCatching { LinkJson.decodeFromString<List<OutgoingSend>>(list.readText()) }.getOrDefault(emptyList())

    init {
        sends.forEach(::upgrade)
    }

    // A copy kept by an earlier build is a file named by the send's id; it moves to a folder of that name, under the file's own name. A
    // move that stopped half way left it under a temporary name, which is picked up again here.
    private fun upgrade(send: OutgoingSend) {
        val old = File(folder, send.id)
        val moving = File(folder, send.id + ".moving")
        if (old.isFile && !old.renameTo(moving)) return
        if (!moving.isFile) return
        val target = file(send)
        target.parentFile!!.mkdirs()
        // A move that fails leaves the copy where it is, to be tried again at the next load.
        moving.renameTo(target)
    }

    @get:Synchronized
    val pending: List<OutgoingSend> get() = sends

    @Synchronized
    fun get(id: String): OutgoingSend? = sends.firstOrNull { it.id == id }

    // The core takes the name the host shows from the file's own, so the copy keeps the name in a folder of its own.
    fun file(send: OutgoingSend) = File(File(folder, send.id), cleanFileName(send.name))

    /** Copies [input] and records the send; the copy is removed again if it cannot be finished. */
    fun add(send: OutgoingSend, input: InputStream): OutgoingSend {
        val copy = file(send)
        copy.parentFile!!.mkdirs()
        try {
            // The copy of a big file takes a while and runs outside the lock, which the screen reads the list through.
            copy.outputStream().use { input.copyTo(it) }
            val kept = send.copy(size = copy.length())
            synchronized(this) {
                sends = sends.filterNot { it.id == send.id } + kept
                save()
            }
            return kept
        } catch (e: Exception) {
            copy.parentFile!!.deleteRecursively()
            throw e
        }
    }

    @Synchronized
    fun update(id: String, change: (OutgoingSend) -> OutgoingSend) {
        val before = sends
        sends = sends.map { if (it.id == id) change(it) else it }
        if (sends != before) save()
    }

    @Synchronized
    fun remove(id: String) {
        sends.firstOrNull { it.id == id }?.let { file(it).parentFile!!.deleteRecursively() }
        sends = sends.filterNot { it.id == id }
        save()
    }

    private fun save() {
        val temp = File(folder, "list.json.tmp")
        temp.writeText(LinkJson.encodeToString(sends))
        temp.renameTo(list)
    }
}
