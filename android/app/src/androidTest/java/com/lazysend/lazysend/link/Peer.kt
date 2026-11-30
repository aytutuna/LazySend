package com.lazysend.lazysend.link

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.runBlocking
import uniffi.lazy_link_ffi.SendDevice
import uniffi.lazy_link_ffi.SendHost
import uniffi.lazy_link_ffi.SendHostEvents
import uniffi.lazy_link_ffi.SendHostSettings
import uniffi.lazy_link_ffi.SendIdentity
import uniffi.lazy_link_ffi.SendPlatform
import uniffi.lazy_link_ffi.SendReceivedFile
import uniffi.lazy_link_ffi.SendReceivedText

/** The network of a test: everything is on loopback, and every peer is let in. */
object Loopback : SendPlatform {
    override fun freeBytes(path: String): ULong = ULong.MAX_VALUE
    override fun localOffsetSeconds(atMs: Long): Int = 0
    override fun addresses(): List<String> = listOf("127.0.0.1")
    override fun allowPeer(address: String, local: String): Boolean = true
}

/** What a host of the test saw arrive; it lets every guest pair. */
class Seen : SendHostEvents {
    val texts = CopyOnWriteArrayList<SendReceivedText>()
    val files = CopyOnWriteArrayList<SendReceivedFile>()
    val paired = CopyOnWriteArrayList<SendDevice>()

    override suspend fun approvePairing(guestId: String, guestName: String, platform: String, matchCode: String) = true
    override fun approvalSettled(guestId: String) = Unit
    override fun devicePaired(device: SendDevice) {
        paired += device
    }

    override fun deviceRemoved(device: SendDevice) = Unit
    override fun textReceived(item: SendReceivedText) {
        texts += item
    }

    override fun fileReceived(file: SendReceivedFile) {
        files += file
    }
}

/** A computer of the test: a Rust host on loopback, as the Windows app runs it, with a key of its own. */
class Peer(dir: File, name: String = "Test PC") {
    val seen = Seen()
    val receiveRoot = File(dir, "received")
    val host: SendHost = runBlocking {
        SendHost.open(SendHostSettings(File(dir, "state").path, receiveRoot.path, name), SendIdentity.generate("peer"), Loopback, seen)
    }
    val port: Int = runBlocking { host.start(0u).toInt() }

    fun pairingLink(): String = host.openPairing(listOf("127.0.0.1")).link

    private var closed = false

    @Synchronized
    fun close() {
        if (closed) return
        closed = true
        runBlocking { host.stop() }
        host.close()
    }
}

fun waitUntil(what: String, timeoutMs: Long = 30_000, condition: () -> Boolean) {
    val end = System.currentTimeMillis() + timeoutMs
    while (System.currentTimeMillis() < end && !condition()) Thread.sleep(25)
    org.junit.Assert.assertTrue("Timed out waiting for $what", condition())
}

/** One row of the media store, whatever collection it is in. */
class MediaRow(val uri: Uri, val name: String, val folder: String, val size: Long, val taken: Long, val modifiedMs: Long)

/** The media store rows whose names start with [prefix], and removal of them. */
class MediaProbe(private val context: Context, private val prefix: String) {
    private val collection = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    fun rows(): List<MediaRow> {
        val columns = arrayOf(
            MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_TAKEN, MediaStore.MediaColumns.DATE_MODIFIED,
        )
        val found = ArrayList<MediaRow>()
        context.contentResolver.query(collection, columns, "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?", arrayOf("$prefix%"), null)?.use {
            while (it.moveToNext()) {
                found += MediaRow(
                    android.content.ContentUris.withAppendedId(collection, it.getLong(0)), it.getString(1), it.getString(2).orEmpty(), it.getLong(3),
                    if (it.isNull(4)) 0 else it.getLong(4), it.getLong(5) * 1000,
                )
            }
        }
        return found
    }

    fun deleteAll() {
        context.contentResolver.delete(collection, "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?", arrayOf("$prefix%"))
    }

    /** A picture of the phone's own library, as the camera leaves it: written, then published with the time it was taken. */
    fun addPicture(name: String, bytes: ByteArray, taken: Long): Uri {
        val images = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
            put(MediaStore.MediaColumns.RELATIVE_PATH, "Pictures/LazySendTest")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = context.contentResolver.insert(images, values)!!
        context.contentResolver.openOutputStream(uri)!!.use { it.write(bytes) }
        // The media store takes the time a picture was taken from its metadata, or else from the file's own time.
        @Suppress("DEPRECATION")
        context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use {
            if (it.moveToFirst()) File(it.getString(0)).setLastModified(taken)
        }
        context.contentResolver.update(
            uri,
            ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
                put(MediaStore.MediaColumns.DATE_TAKEN, taken)
                put(MediaStore.MediaColumns.DATE_MODIFIED, taken / 1000)
            },
            null, null,
        )
        return uri
    }
}

/** A small picture that is a real JPEG, different for each [seed]. */
fun jpeg(seed: Int): ByteArray {
    val bitmap = android.graphics.Bitmap.createBitmap(24, 24, android.graphics.Bitmap.Config.ARGB_8888)
    bitmap.eraseColor(android.graphics.Color.rgb(seed * 40 % 256, seed * 90 % 256, seed * 150 % 256))
    return java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, it) }.toByteArray()
}

fun sha256(file: File): String {
    val digest = java.security.MessageDigest.getInstance("SHA-256")
    file.inputStream().use { input ->
        val buffer = ByteArray(256 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            digest.update(buffer, 0, n)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}
