package com.lazysend.lazysend.transfer

import uniffi.lazy_link_ffi.SendCollectSink
import uniffi.lazy_link_ffi.SendCollectorInterface
import uniffi.lazy_link_ffi.SendFileOptions
import uniffi.lazy_link_ffi.SendGalleryAsset
import uniffi.lazy_link_ffi.SendGallerySummary
import uniffi.lazy_link_ffi.SendHostRecord
import uniffi.lazy_link_ffi.SendItemState
import uniffi.lazy_link_ffi.SendProgress
import uniffi.lazy_link_ffi.SendSessionInterface

/** A session of the core whose answers a test sets; what it was asked is kept. */
class FakeSession(private val record: SendHostRecord) : SendSessionInterface {
    val texts = ArrayList<String>()
    val textIds = ArrayList<String?>()
    val files = ArrayList<Pair<String, SendFileOptions>>()
    var onFile: (String, SendFileOptions, SendProgress?) -> Unit = { _, _, _ -> }
    var missing: (List<String>) -> List<String> = { it }
    var cancelled = false

    override fun cancel() {
        cancelled = true
    }

    override suspend fun galleryMissing(ids: List<String>) = missing(ids)

    override suspend fun host() = record

    override suspend fun sendFile(path: String, options: SendFileOptions, progress: SendProgress?): SendItemState {
        files += path to options
        onFile(path, options, progress)
        return SendItemState("item", 0uL, true, false)
    }

    override suspend fun sendGallery(assets: List<SendGalleryAsset>, progress: SendProgress?) = SendGallerySummary(0uL, 0uL, 0uL)

    override suspend fun sendLink(url: String, clip: Boolean): SendItemState = SendItemState("l", 0uL, true, false).also { texts += url }

    override suspend fun sendText(text: String, clip: Boolean): SendItemState = SendItemState("t", 0uL, true, false).also { texts += text }

    override suspend fun sendLinkAs(url: String, clip: Boolean, sendId: String?): SendItemState = sendLink(url, clip).also { textIds += sendId }

    override suspend fun sendTextAs(text: String, clip: Boolean, sendId: String?): SendItemState = sendText(text, clip).also { textIds += sendId }
}

/** A collector that does what a test says each time it is asked, and nothing once the asks are used up. */
class FakeCollector(private val record: SendHostRecord, private val asks: ArrayDeque<(SendCollectSink) -> Boolean>) : SendCollectorInterface {
    override fun cancel() = Unit

    override suspend fun host() = record

    override suspend fun collect(waitSeconds: ULong, sink: SendCollectSink): Boolean = asks.removeFirstOrNull()?.invoke(sink) ?: false
}

/** The platform of a test that has plenty of room and lets every peer in. */
object NoPlatform : uniffi.lazy_link_ffi.SendPlatform {
    override fun freeBytes(path: String): ULong = ULong.MAX_VALUE

    override fun localOffsetSeconds(atMs: Long): Int = 0

    override fun addresses(): List<String> = emptyList()

    override fun allowPeer(address: String, local: String): Boolean = true
}
