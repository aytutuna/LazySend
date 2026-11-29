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

@Serializable
private class Devices(val desktopId: String, val devices: List<OldGuest>)

/**
 * Takes what the Kotlin host kept (its guests, with this phone's id as a host, and the library ids it had received) into the Rust
 * core's folder, so a guest that paired before still holds a secret the core accepts. It runs once: migrated.txt in the Rust folder is
 * written last. Unfinished receives and the queue are not taken over: the half-written files are deleted through [discard] and the
 * guests send them again.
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
        File(old, "outgoing").deleteRecursively()
        marker.writeAtomically("1")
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
