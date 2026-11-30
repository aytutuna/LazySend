package com.lazysend.lazysend

import android.app.Application
import android.os.Build
import android.os.storage.StorageManager
import android.provider.Settings
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.data.AppSettings
import com.lazysend.lazysend.data.SecretBox
import com.lazysend.lazysend.data.Timeline
import com.lazysend.lazysend.host.HostAdvertiser
import com.lazysend.lazysend.host.HostController
import com.lazysend.lazysend.host.HostIdentity
import com.lazysend.lazysend.scan.CornerModels
import com.lazysend.lazysend.transfer.AssetFiles
import com.lazysend.lazysend.transfer.Clipper
import com.lazysend.lazysend.transfer.MediaAssets
import com.lazysend.lazysend.transfer.NsdFinder
import com.lazysend.lazysend.transfer.Notifications
import com.lazysend.lazysend.transfer.PcCheckWorker
import com.lazysend.lazysend.transfer.PcLinks
import com.lazysend.lazysend.transfer.Placer
import com.lazysend.lazysend.transfer.ReceivedPublisher
import com.lazysend.lazysend.link.AndroidPlatform
import com.lazysend.lazysend.host.HostNetworks
import com.lazysend.lazysend.transfer.MediaFiles
import com.lazysend.lazysend.transfer.Receiver
import com.lazysend.lazysend.transfer.Sender
import com.lazysend.lazysend.ui.PhotoAccess
import java.io.File
import java.io.IOException

class AppGraph(private val app: Application) {
    private val box = SecretBox()
    val pcs = PcStore(File(app.filesDir, "pcs.json"), box::seal, box::open)
    val timeline = Timeline(File(app.filesDir, "timeline.json"))
    val settings = AppSettings(app)

    /** One session for the process, so a new view model does not read the 16 MB model again. */
    val cornerModel by lazy { CornerModels.fromAssets(app) }
    val files = MediaFiles(app)
    val notifications = Notifications(app)
    private val clipper = Clipper(app)
    val links = PcLinks(pcs, NsdFinder(app))
    private val media = MediaAssets(app)
    // A copy left by a send that was cut off is no use to anyone.
    private val assetFiles = AssetFiles(app).also { it.clearCopies() }
    val sender = Sender(app, links, timeline, media, library = assetFiles)
    // The Rust core writes what it receives here, and the publisher moves it into the media store when it is complete.
    private val staging = File(app.noBackupFilesDir, "incoming")
    private val placer = Placer(staging, ReceivedPublisher(staging, files), timeline, notifications::received, clipper::put)
    private val networks = HostNetworks()
    val receiver = Receiver(
        links, timeline, placer, staging, File(app.filesDir, "guest-index"), AndroidPlatform(networks, ::freeBytes), { pcs.phoneId },
        notifications::received, onClip = clipper::put,
    )

    private fun deviceName() = Settings.Global.getString(app.contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL

    // What the storage manager can free counts as free, so a phone full of cache still takes a file.
    private fun freeBytes() = runCatching {
        app.getSystemService(StorageManager::class.java).getAllocatableBytes(StorageManager.UUID_DEFAULT)
    }.getOrDefault(0L)

    /** This phone as a host: its id as a host is the id it gives hosts as a guest. */
    val host = HostController(
        File(app.filesDir, "host"), staging, placer, timeline, { pcs.phoneId }, ::deviceName, ::freeBytes,
        {
            val key = HostIdentity.androidKey()
            HostIdentity(File(app.filesDir, "host/cert.der"), key.private, key.public, ::deviceName)
        },
        networks = networks, advertiser = HostAdvertiser(app), notifyReceived = notifications::received, onClip = clipper::put, discard = files::discard,
        assets = { if (MainActivity.photoAccess(app) == PhotoAccess.None) null else media.list() },
        openAsset = { app.contentResolver.openInputStream(it.uri) ?: throw IOException("Cannot open ${it.uri}") },
    )
}

class LazySendApp : Application() {
    val graph by lazy { AppGraph(this) }

    override fun onCreate() {
        super.onCreate()
        PcCheckWorker.schedule(this)
    }
}
