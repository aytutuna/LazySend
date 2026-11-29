package com.lazysend.lazysend.host

import java.io.File
import uniffi.lazy_link_ffi.SendDevice
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHistoryItem
import uniffi.lazy_link_ffi.SendHostInterface
import uniffi.lazy_link_ffi.SendOutboxItem
import uniffi.lazy_link_ffi.SendPairingOffer

/** The queue of the Rust host in memory: what the outbox and the feed ask of it, and a guest that acknowledges. */
class FakeHost(vararg guests: String) : SendHostInterface {
    private val items = ArrayList<SendOutboxItem>()
    private val known = guests.map { SendDevice(it, "Guest $it", "windows", "1.0", 1, 1) }
    private var now = 1_000L

    @Synchronized
    fun acknowledge(deviceId: String, id: String) {
        items.removeAll { it.deviceId == deviceId && it.id == id }
    }

    @Synchronized
    private fun add(deviceId: String, make: (String) -> SendOutboxItem): String {
        if (items.count { it.deviceId == deviceId } >= MAX_QUEUED) throw SendFailure.Invalid("Full")
        val id = newId()
        items += make(id)
        return id
    }

    override fun devices() = known

    @Synchronized
    override fun pending(deviceId: String) = items.filter { it.deviceId == deviceId }

    @Synchronized
    override fun findPending(deviceId: String, id: String) = items.firstOrNull { it.deviceId == deviceId && it.id == id }

    @Synchronized
    override fun withdraw(deviceId: String, id: String) = items.removeAll { it.deviceId == deviceId && it.id == id }

    override fun queueText(deviceId: String, text: String, clip: Boolean) =
        add(deviceId) { SendOutboxItem(it, deviceId, "text", text, null, null, null, null, null, null, null, clip, now++) }

    override fun queueLink(deviceId: String, url: String, clip: Boolean) =
        add(deviceId) { SendOutboxItem(it, deviceId, "link", null, url, null, null, null, null, null, null, clip, now++) }

    override fun queueFile(deviceId: String, path: String, mime: String?, sourceId: String?, takenMs: Long?, clip: Boolean) =
        add(deviceId) { SendOutboxItem(it, deviceId, "file", null, null, path, File(path).name, File(path).length(), mime, sourceId, takenMs, clip, now++) }

    override fun awaitingApproval() = 0uL
    override fun closePairing() = Unit
    override fun currentPairing(addresses: List<String>): SendPairingOffer? = null
    override fun galleryAdd(deviceId: String, sourceId: String) = Unit
    override fun galleryContains(deviceId: String, sourceId: String) = false
    override fun history(): List<SendHistoryItem> = emptyList()
    override fun hostId() = "host-test-0001"
    override fun openPairing(addresses: List<String>): SendPairingOffer = TODO()
    override fun port(): UShort? = null
    override fun receivingGallery(deviceId: String) = false
    override suspend fun removeDevice(id: String) = false
    override fun setName(name: String) = Unit
    override fun setReceiveRoot(path: String) = Unit
    override suspend fun start(port: UShort): UShort = port
    override suspend fun stop() = Unit
}
