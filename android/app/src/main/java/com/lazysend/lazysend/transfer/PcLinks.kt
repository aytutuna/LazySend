package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.link.LinkException
import com.lazysend.lazysend.link.decodeBase64Url
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendGuestInfo
import uniffi.lazy_link_ffi.SendHostRecord
import uniffi.lazy_link_ffi.SendSession
import uniffi.lazy_link_ffi.SendSessionInterface
import uniffi.lazy_link_ffi.sendForget
import uniffi.lazy_link_ffi.sendPairWithLink

sealed interface Reach {
    class Reached(val host: String, val link: LinkKind) : Reach

    /** Nothing answered at any known address, by discovery or by looking around this phone's networks. */
    data object Unreachable : Reach

    /** The PC answered and does not know this phone any more. */
    data object Forgotten : Reach
}

/** Asks a computer something small on the addresses of [record] and gives the record as the core learned it; throws what the core reports. */
fun interface Probe {
    suspend fun ask(record: SendHostRecord, phoneId: String): SendHostRecord
}

/** The core asks every address of the record at once and gives up after its own 4 second hello, so the probe waits a little longer. */
class CoreProbe(private val timeoutMs: Long = 7000) : Probe {
    override suspend fun ask(record: SendHostRecord, phoneId: String): SendHostRecord {
        val session = SendSession(record, phoneId)
        try {
            withTimeout(timeoutMs) { session.galleryMissing(emptyList()) }
            return session.host()
        } finally {
            session.cancel()
            session.close()
        }
    }
}

/**
 * The computers this phone is a guest of, for the Rust core: their records as the core wants them, and which of them answer now.
 * The core connects and reconnects by itself; this finds a computer that moved (its announcement, or a look around this phone's
 * networks) and keeps what the core learned of it.
 */
class PcLinks(
    private val pcs: PcStore,
    private val nsd: NsdFinder?,
    private val clock: () -> Long = System::currentTimeMillis,
    private val subnets: () -> List<Subnet> = ::localSubnets,
    private val probe: Probe = CoreProbe(),
    private val announced: suspend () -> Map<String, List<String>> = { nsd?.find(2000).orEmpty() },
    private val scan: suspend (Int) -> List<String> = { probeSubnets(it) },
    private val sessions: (SendHostRecord, String) -> SendSessionInterface = { record, phone -> SendSession(record, phone) },
) {
    /** What looking around the local networks found: announcements by PC id, and hosts that took a connection on a port. */
    private class Search(val at: Long, val announced: Map<String, List<String>>, val probed: Map<Int, List<String>>)

    private val searchLock = Mutex()
    private var lastSearch: Search? = null

    private val links = MutableStateFlow<Map<String, LinkKind>>(emptyMap())

    /** The link each PC was last reached on; a PC is missing while it is out of reach. */
    val current: StateFlow<Map<String, LinkKind>> get() = links

    /** The computer as the core wants it; null when its key cannot be read. */
    fun record(pc: Pc): SendHostRecord? {
        val pin = decodeBase64Url(pc.fingerprint)?.takeIf { it.size == 32 } ?: return null
        return SendHostRecord(pc.id, pc.name, pin, pc.addresses.filter { '%' !in it }, pc.port.toUShort(), pc.lastAddress, pc.secret)
    }

    /** A session to send to [pc], on the addresses kept for it now. */
    fun session(pc: Pc): SendSessionInterface {
        val current = pcs.get(pc.id) ?: pc
        val record = record(current) ?: throw LinkException(0, "keyUnreadable", "The key for ${pc.name} cannot be read. Pair with it again.")
        return sessions(record, pcs.phoneId)
    }

    /** Keeps what the core learned of the computer: the address that answered and the ones it announces. */
    fun remember(pc: Pc, learned: SendHostRecord) {
        pcs.update(pc.id) {
            val merged = (listOfNotNull(learned.lastAddress) + learned.addresses + it.addresses).filter { a -> '%' !in a }.distinct().take(8)
            it.copy(lastAddress = learned.lastAddress ?: it.lastAddress, addresses = merged, port = learned.port.toInt())
        }
    }

    /** Notes that [pc] answers on [host], so the list shows the link it is on. */
    fun reached(pc: Pc, host: String?) {
        links.update { it + (pc.id to linkKindFor(host.orEmpty(), subnets())) }
    }

    /** [userAction] is for a person waiting on the answer: it may look around again sooner than the background checks. */
    suspend fun connect(pc: Pc, search: Boolean = true, userAction: Boolean = false): Reach {
        val result = findHost(pc, search, userAction)
        links.update { if (result is Reach.Reached) it + (pc.id to result.link) else it - pc.id }
        return result
    }

    /** Waits, trying again every [everyMs], until the PC answers; null when it was forgotten there. */
    suspend fun awaitReachable(pc: Pc, everyMs: Long = 5000): Reach.Reached? {
        while (true) {
            val current = pcs.get(pc.id) ?: return null
            when (val r = connect(current)) {
                is Reach.Reached -> return r
                Reach.Forgotten -> return null
                Reach.Unreachable -> delay(everyMs)
            }
        }
    }

    private suspend fun findHost(pc: Pc, search: Boolean, userAction: Boolean): Reach {
        val first = attempt(pc, emptyList())
        if (first !is Reach.Unreachable || !search) return first
        val around = lookAround(userAction)
        val found = (around.announced[pc.id].orEmpty() + around.probed[pc.port].orEmpty()).filter { '%' !in it }.distinct()
        val known = (listOfNotNull(pc.lastAddress) + pc.addresses).toSet()
        return if (found.all { it in known }) first else attempt(pc, found.filter { it !in known })
    }

    // One look serves every paired PC, and it is repeated at most once a minute (every 10 seconds for a person waiting).
    private suspend fun lookAround(userAction: Boolean): Search = searchLock.withLock {
        val last = lastSearch
        val every = if (userAction) 10_000L else 60_000L
        if (last != null && clock() - last.at < every) return last
        val announced = announced()
        val probed = pcs.pcs.value.map { it.port }.distinct().associateWith { scan(it) }
        Search(clock(), announced, probed).also { lastSearch = it }
    }

    /** Asks the PC something small, on its kept addresses and on [extra] ones, which are kept only once it answered. */
    private suspend fun attempt(pc: Pc, extra: List<String>): Reach {
        val stored = pcs.get(pc.id) ?: return Reach.Forgotten
        val record = record(stored)?.let { it.copy(addresses = (extra + it.addresses).distinct()) } ?: return Reach.Unreachable
        try {
            val learned = probe.ask(record, pcs.phoneId)
            remember(stored, learned)
            return Reach.Reached(learned.lastAddress.orEmpty(), linkKindFor(learned.lastAddress.orEmpty(), subnets()))
        } catch (e: SendFailure.Refused) {
            return if (e.status.toInt() == 401) Reach.Forgotten else Reach.Unreachable
        } catch (e: SendFailure) {
            return Reach.Unreachable
        } catch (e: TimeoutCancellationException) {
            return Reach.Unreachable
        }
    }

    /** Pairs with the computer a pairing link names; the connection is pinned to its key from the start. */
    suspend fun pair(link: String, deviceName: String, appVersion: String): SendHostRecord =
        sendPairWithLink(SendGuestInfo(pcs.phoneId, deviceName, "android", appVersion), link)

    /** Tells the computer to forget this phone, for one the person removes; out of reach, it keeps its entry until its own person removes it. */
    suspend fun forgetAt(pc: Pc) {
        val record = record(pc) ?: return
        try {
            withTimeout(4000) { sendForget(record, pcs.phoneId) }
        } catch (e: SendFailure) {
        } catch (e: TimeoutCancellationException) {
        }
    }

    fun lost(pcId: String) = links.update { it - pcId }

    fun pc(id: String): Pc? = pcs.get(id)

    /** The PC answered that it does not know this phone any more: it is dropped here, as when the person removes it. */
    fun forgotten(pc: Pc) {
        pcs.remove(pc.id)
        lost(pc.id)
    }
}
