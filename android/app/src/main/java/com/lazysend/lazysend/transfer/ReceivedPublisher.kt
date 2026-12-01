package com.lazysend.lazysend.transfer

import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap

/**
 * The Rust core writes a received file in the app's own [staging] folder, under the name of the device and for a library file the
 * month. Once the file is complete this puts it where the person finds it, in the media store, under the same folders, and takes the
 * staged copy away. Whatever it could not place stays in staging for the next [pending] sweep.
 */
class ReceivedPublisher(
    private val staging: File,
    private val files: ReceivedFiles,
    private val mimeOf: (String) -> String? = { name ->
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
    },
) {
    /** Where a file went: [uri] is empty when it was already in the media store ([duplicate]) and was only dropped from staging. */
    class Published(val uri: String, val name: String, val mime: String?, val size: Long, val duplicate: Boolean)

    private val running = ConcurrentHashMap.newKeySet<String>()

    /** The finished files in staging, which are left from a run that stopped before they were placed. */
    fun pending(): List<File> = staging.walkTopDown().filter { it.isFile && !isPart(it) }.toList()

    /** A part is `<item id>.part`, the id being the 32 lowercase hex characters the core gives; a finished file may be called anything else, `archive01.part` included. */
    private fun isPart(file: File): Boolean = file.extension == "part" && Regex("[0-9a-f]{32}").matches(file.nameWithoutExtension)

    /** Whether a staged file belongs to a library sync, by the folder the core filed it in. */
    fun isGallery(file: File): Boolean = file.parentFile?.parentFile?.name == "Gallery"

    /**
     * Places [file] (inside the staging folder) and deletes it; null when another call is placing it already. A library file that is
     * in the media store already, say after a reinstall that lost the ids, is not saved twice. Throws when it cannot be copied.
     */
    fun publish(file: File, gallery: Boolean): Published? {
        if (!running.add(file.path)) return null
        try {
            // Another call placed it and deleted it between this one's listing and its turn.
            if (!file.exists()) return null
            val name = file.name
            val folder = file.parentFile!!.relativeTo(staging).invariantSeparatorsPath.takeIf { it != "." }.orEmpty()
            val mime = mimeOf(name)
            val size = file.length()
            if (gallery && files.hasCopy(name, mime, folder, size, null)) {
                file.delete()
                prune(file.parentFile!!)
                return Published("", name, mime, size, duplicate = true)
            }
            val part = files.create(name, mime, folder)
            val uri = try {
                files.append(part).use { out -> file.inputStream().use { it.copyTo(out, 256 * 1024) } }
                files.finish(part, file.lastModified().takeIf { it > 0 })
            } catch (e: Exception) {
                runCatching { files.discard(part.uri) }
                throw e
            }
            if (!file.delete()) throw IOException("The staged copy of $name could not be deleted.")
            prune(file.parentFile!!)
            return Published(uri, name, mime, size, duplicate = false)
        } finally {
            running.remove(file.path)
        }
    }

    // The folders the core made for the device and the month go when nothing is left in them.
    private fun prune(folder: File) {
        var dir: File? = folder
        while (dir != null && dir != staging && dir.listFiles()?.isEmpty() == true && dir.delete()) dir = dir.parentFile
    }
}
