package com.lazysend.lazysend.transfer

import android.content.Context
import android.provider.MediaStore
import com.lazysend.lazysend.host.cleanFileName
import java.io.File
import java.io.IOException

/** A library file the core can read by path, under the asset's own name. [close] removes a copy made for it. */
class LocalAsset(val file: File, private val copied: File?) : AutoCloseable {
    override fun close() {
        copied?.deleteRecursively()
    }
}

/**
 * The core reads the files it sends by path and names them after the file. A library file is read where it lies when the app
 * may open that path (Android 11 and later let the media permission do so); otherwise one file at a time is copied under its
 * own name into a folder of the app's and removed once sent.
 */
open class AssetFiles(private val context: Context) {
    private val copies = File(context.cacheDir, "library-send")

    open fun open(asset: Asset): LocalAsset {
        direct(asset)?.let { return LocalAsset(it, null) }
        val folder = File(copies, java.util.UUID.randomUUID().toString()).also { it.mkdirs() }
        val copy = File(folder, cleanFileName(asset.name))
        try {
            (context.contentResolver.openInputStream(asset.uri) ?: throw IOException("Cannot open ${asset.uri}")).use { input ->
                copy.outputStream().use { input.copyTo(it) }
            }
        } catch (e: Exception) {
            folder.deleteRecursively()
            throw e
        }
        return LocalAsset(copy, folder)
    }

    @Suppress("DEPRECATION")
    private fun direct(asset: Asset): File? {
        val path = try {
            context.contentResolver.query(asset.uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        } catch (e: Exception) {
            null
        } ?: return null
        val file = File(path)
        return file.takeIf { it.isFile && it.canRead() && it.length() == asset.size && runCatching { file.inputStream().close() }.isSuccess }
    }

    /** Leftover copies of a run that was killed. */
    fun clearCopies() {
        copies.deleteRecursively()
    }
}
