package com.lazysend.lazysend.ui

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.lazysend.lazysend.R
import com.lazysend.lazysend.host.FeedProgress
import com.lazysend.lazysend.host.FeedWait
import com.lazysend.lazysend.data.Direction
import com.lazysend.lazysend.data.EntryKind
import com.lazysend.lazysend.data.EntryState
import com.lazysend.lazysend.data.TimelineEntry
import com.lazysend.lazysend.transfer.PhotoFormat
import com.lazysend.lazysend.transfer.formatBytes
import com.lazysend.lazysend.transfer.isWebLink

/** A PC this phone is a guest of, or a guest of this phone ([guest], with an id of its own so one device can be both). */
data class PcRow(val id: String, val name: String, val link: String?, val guest: Boolean = false)

enum class PhotoAccess { Full, Partial, None }

data class MainState(
    val pcs: List<PcRow>,
    val selected: String?,
    val entries: List<TimelineEntry>,
    val photoAccess: PhotoAccess = PhotoAccess.Full,
    /** How far the library feed for the selected guest of this phone has got. */
    val feed: FeedProgress? = null,
    val format: PhotoFormat = PhotoFormat.Jpeg,
)

class MainActions(
    val onPair: () -> Unit = {},
    val onPcs: () -> Unit = {},
    val onReceive: () -> Unit = {},
    val onPhotos: () -> Unit = {},
    val onFiles: () -> Unit = {},
    val onFormat: (PhotoFormat) -> Unit = {},
    val onSelect: (String) -> Unit = {},
    val onGallery: () -> Unit = {},
    val onResume: (TimelineEntry) -> Unit = {},
    val onFeed: () -> Unit = {},
    val onStopFeed: () -> Unit = {},
    val onStop: () -> Unit = {},
    val onAllowPhotos: () -> Unit = {},
    val onCopy: (String) -> Unit = {},
    val onOpen: (TimelineEntry) -> Unit = {},
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MainScreen(state: MainState, actions: MainActions, localNetworkDenied: Boolean = false, onAllowNetwork: () -> Unit = {}, onNetworkSettings: () -> Unit = {}) {
    Scaffold(
        topBar = {
            Column {
                TopAppBar(
                    title = { Text(stringResource(R.string.app_name)) },
                    actions = {
                        TextButton(onClick = actions.onReceive) { Text(stringResource(R.string.receive)) }
                        if (state.pcs.isNotEmpty()) TextButton(onClick = actions.onPcs) { Text(stringResource(R.string.paired_pcs)) }
                    },
                )
                LocalNetworkNotice(localNetworkDenied, onAllowNetwork, onNetworkSettings)
            }
        },
    ) { padding ->
        if (state.pcs.isEmpty()) {
            Empty(Modifier.padding(padding), actions.onPair, actions.onReceive)
            return@Scaffold
        }
        val files = fileEntries(state.entries)
        val current = state.pcs.firstOrNull { it.id == state.selected } ?: state.pcs.first()
        val galleryEnabled = state.feed?.done != false || !current.guest
        val listed = files.isNotEmpty() || state.feed != null
        Box(Modifier.fillMaxSize().padding(padding)) {
            Column(Modifier.fillMaxSize()) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
                    TargetChip(current, state.pcs, actions.onSelect, MaterialTheme.colorScheme.secondaryContainer, MaterialTheme.colorScheme.onSecondaryContainer)
                }
                if (!listed) {
                    Box(Modifier.padding(horizontal = 16.dp)) { Connection(state, current, actions) }
                    Column(Modifier.weight(1f).fillMaxWidth().padding(32.dp), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(painterResource(R.drawable.ic_tab_files), null, Modifier.size(72.dp), tint = MaterialTheme.colorScheme.secondary)
                        Text(stringResource(R.string.files_empty_title), Modifier.padding(top = 16.dp), style = MaterialTheme.typography.headlineSmall)
                        Text(
                            stringResource(R.string.files_empty_body),
                            Modifier.padding(vertical = 8.dp),
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                        )
                        AddButton(state.format, galleryEnabled, if (current.guest) actions.onFeed else actions.onGallery, actions, Modifier.padding(top = 12.dp))
                    }
                } else {
                    LazyColumn(
                        Modifier.weight(1f).fillMaxWidth(),
                        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 96.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        item { Connection(state, current, actions) }
                        items(files, key = { it.id }) { Entry(it, actions) }
                    }
                }
            }
            if (listed) AddButton(state.format, galleryEnabled, if (current.guest) actions.onFeed else actions.onGallery, actions, Modifier.align(Alignment.BottomCenter).padding(bottom = 16.dp))
        }
    }
}

/** The Files tab lists files, photos and gallery syncs; texts and links belong to the Clipboard tab. */
fun fileEntries(entries: List<TimelineEntry>) = entries.filter { it.kind == EntryKind.File || it.kind == EntryKind.Gallery }

fun textEntries(entries: List<TimelineEntry>) = entries.filter { it.kind == EntryKind.Text || it.kind == EntryKind.Link }

@Composable
private fun Empty(modifier: Modifier, onPair: () -> Unit, onReceive: () -> Unit) {
    Column(modifier.fillMaxSize().padding(32.dp), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
        Text(stringResource(R.string.empty_title), style = MaterialTheme.typography.headlineSmall)
        Text(
            stringResource(R.string.empty_body),
            Modifier.padding(vertical = 12.dp),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Button(onClick = onPair) { Text(stringResource(R.string.pair_a_pc)) }
        OutlinedButton(onClick = onReceive, Modifier.padding(top = 8.dp)) { Text(stringResource(R.string.receive)) }
    }
}

@Composable
private fun Connection(state: MainState, pc: PcRow, actions: MainActions) {
    Card(Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer)) {
        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(pc.name, style = MaterialTheme.typography.titleMedium)
            Text(
                when {
                    pc.guest -> stringResource(R.string.guest_delivery)
                    pc.link != null -> stringResource(R.string.connected_over, pc.link)
                    else -> stringResource(R.string.not_reachable, pc.name)
                },
                style = MaterialTheme.typography.bodyMedium,
            )
            val feed = state.feed.takeIf { pc.guest }
            if (feed != null) {
                if (feed.done) {
                    Text(
                        when {
                            feed.total == 0 -> stringResource(R.string.feed_nothing_new, pc.name)
                            feed.failed > 0 -> stringResource(R.string.feed_done_some, feed.sent, pc.name, feed.failed)
                            else -> stringResource(R.string.feed_done, feed.sent, pc.name)
                        },
                        style = MaterialTheme.typography.bodySmall,
                    )
                } else {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            stringResource(R.string.feed_progress, feed.sent, feed.total, pc.name) +
                                when (feed.wait) {
                                    FeedWait.Storage -> " " + stringResource(R.string.feed_low_storage)
                                    FeedWait.Outbox -> " " + stringResource(R.string.feed_outbox_full, pc.name)
                                    FeedWait.Photos -> " " + stringResource(R.string.feed_no_photos)
                                    FeedWait.NotHosting -> " " + stringResource(R.string.feed_not_hosting)
                                    null -> ""
                                },
                            Modifier.weight(1f),
                            style = MaterialTheme.typography.bodySmall,
                        )
                        TextButton(onClick = actions.onStopFeed) { Text(stringResource(R.string.stop)) }
                    }
                }
            }
            if (feed?.wait == FeedWait.Photos) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(stringResource(R.string.photo_permission_needed), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                    TextButton(onClick = actions.onAllowPhotos) { Text(stringResource(R.string.allow_all_photos)) }
                }
            }
            if (state.photoAccess == PhotoAccess.Partial) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(stringResource(R.string.photo_access_partial), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                    TextButton(onClick = actions.onAllowPhotos) { Text(stringResource(R.string.allow_all_photos)) }
                }
            }
        }
    }
}

@Composable
internal fun Entry(entry: TimelineEntry, actions: MainActions) {
    val context = LocalContext.current
    val sent = entry.direction == Direction.Sent
    Card {
        Column(Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (sent) "↑" else "↓", style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary)
                Column(Modifier.weight(1f).padding(start = 10.dp)) {
                    Text(
                        entry.title,
                        maxLines = if (entry.kind == EntryKind.Text) 4 else 1,
                        overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.bodyLarge,
                    )
                    Text(
                        listOfNotNull(
                            if (sent) stringResource(R.string.sent_to, entry.pcName) else stringResource(R.string.received_from, entry.pcName),
                            DateUtils.formatDateTime(context, entry.time, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_MONTH),
                        ).joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            Status(entry)
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (entry.kind == EntryKind.Gallery) {
                    if (entry.state == EntryState.Active) TextButton(onClick = actions.onStop) { Text(stringResource(R.string.stop)) }
                    if (entry.state == EntryState.Paused || entry.state == EntryState.Failed) {
                        TextButton(onClick = { actions.onResume(entry) }) { Text(stringResource(R.string.resume)) }
                    }
                }
                if (sent && entry.kind == EntryKind.File && (entry.state == EntryState.Paused || entry.state == EntryState.Failed)) {
                    TextButton(onClick = { actions.onResume(entry) }) { Text(stringResource(R.string.send_again)) }
                }
                if (entry.kind == EntryKind.Text || entry.kind == EntryKind.Link) {
                    TextButton(onClick = { actions.onCopy(entry.title) }) { Text(stringResource(R.string.copy)) }
                }
                if ((entry.kind == EntryKind.Link && isWebLink(entry.title)) || (entry.kind == EntryKind.File && !sent && entry.state == EntryState.Done)) {
                    TextButton(onClick = { actions.onOpen(entry) }) { Text(stringResource(R.string.open)) }
                }
            }
        }
    }
}

@Composable
private fun Status(entry: TimelineEntry) {
    if (entry.kind == EntryKind.Gallery) {
        val line = when (entry.state) {
            EntryState.Done ->
                stringResource(if (entry.direction == Direction.Received) R.string.gallery_received else R.string.gallery_done, entry.count) +
                    entry.detail.let { if (it.isEmpty()) "" else " · $it" }
            else -> stringResource(R.string.gallery_progress, entry.count, entry.totalCount, formatBytes(entry.bytes), formatBytes(entry.totalBytes)) +
                entry.detail.let { if (it.isEmpty()) "" else " · $it" }
        }
        Text(line, style = MaterialTheme.typography.bodySmall)
        if (entry.state == EntryState.Active || entry.state == EntryState.Paused) {
            LinearProgressIndicator(progress = { fraction(entry.count.toLong(), entry.totalCount.toLong()) }, Modifier.fillMaxWidth())
        }
        return
    }
    when (entry.state) {
        EntryState.Active -> {
            // Something queued for a guest has no progress to show until the guest asks for it.
            if (entry.detail.isNotEmpty()) {
                Text(entry.detail, style = MaterialTheme.typography.bodySmall)
            } else if (entry.kind == EntryKind.File) {
                LinearProgressIndicator(progress = { fraction(entry.bytes, entry.totalBytes) }, Modifier.fillMaxWidth())
                Text("${formatBytes(entry.bytes)} of ${formatBytes(entry.totalBytes)}", style = MaterialTheme.typography.bodySmall)
            }
        }
        EntryState.Paused -> Text(stringResource(R.string.state_paused), style = MaterialTheme.typography.bodySmall)
        EntryState.Failed -> Text(
            listOf(stringResource(R.string.state_failed), entry.detail).filter { it.isNotEmpty() }.joinToString(": "),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.error,
        )
        EntryState.Done -> Unit
    }
}

private fun fraction(done: Long, total: Long) = if (total <= 0) 0f else (done.toFloat() / total).coerceIn(0f, 1f)
