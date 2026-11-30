package com.lazysend.lazysend.transfer

import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.link.encodeBase64Url
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.lazy_link_ffi.SendFailure

class PcLinksTest {
    private val pin = ByteArray(32) { it.toByte() }
    private val pc = Pc("desktop-0001", "PC", encodeBase64Url(pin), listOf("10.0.0.9", "10.0.0.8"), 52734, "secret", "10.0.0.9")
    private val store = PcStore(File.createTempFile("pcs", ".json"), { "s:$it" }, { it.removePrefix("s:") }).also { it.put(pc) }
    private val asked = ArrayList<List<String>>()

    // A computer that answers only on [live]: the record that comes back says where.
    private fun probe(live: String?, refusal: SendFailure? = null) = Probe { record, _ ->
        asked += record.addresses
        refusal?.let { throw it }
        if (live == null || live !in record.addresses) throw SendFailure.Network("no answer")
        record.copy(lastAddress = live, addresses = listOf(live) + record.addresses)
    }

    private fun links(
        probe: Probe,
        found: Map<String, List<String>> = emptyMap(),
        scanned: List<String> = emptyList(),
    ) = PcLinks(store, null, probe = probe, announced = { found }, scan = { scanned })

    @Test
    fun aLiveAddressThatIsKnownAnswersAtOnceWithoutLookingAround() = runBlocking {
        val links = links(probe("10.0.0.8"), found = mapOf(pc.id to listOf("10.0.0.7")))
        val reached = links.connect(pc) as Reach.Reached
        assertEquals("10.0.0.8", reached.host)
        assertEquals(1, asked.size)
        assertEquals("10.0.0.8", store.get(pc.id)!!.lastAddress)
    }

    @Test
    fun aDeadLastAddressAndAnAnnouncedLiveOneAreTriedWithTheAnnouncedFirst() = runBlocking {
        val links = links(probe("10.0.0.7"), found = mapOf(pc.id to listOf("10.0.0.7")))
        val reached = links.connect(pc) as Reach.Reached
        assertEquals("10.0.0.7", reached.host)
        assertEquals(listOf("10.0.0.9", "10.0.0.8"), asked[0])
        assertEquals(listOf("10.0.0.7", "10.0.0.9", "10.0.0.8"), asked[1])
        val kept = store.get(pc.id)!!
        assertEquals("10.0.0.7", kept.lastAddress)
        assertTrue("10.0.0.9" in kept.addresses)
    }

    @Test
    fun aHostFoundOnThePortOfASubnetIsTriedToo() = runBlocking {
        val links = links(probe("192.168.43.2"), scanned = listOf("192.168.43.2"))
        assertTrue(links.connect(pc) is Reach.Reached)
        assertEquals("192.168.43.2", asked[1].first())
    }

    @Test
    fun nothingFoundAndNothingAnsweringIsUnreachableAndAskedOncePerSearch() = runBlocking {
        val links = links(probe(null), found = mapOf(pc.id to listOf("10.0.0.9")))
        assertTrue(links.connect(pc) is Reach.Unreachable)
        assertEquals("what is found is already known", 1, asked.size)
        assertTrue(links.connect(pc, search = false) is Reach.Unreachable)
    }

    @Test
    fun aHostThatDoesNotKnowThePhoneIsForgottenAndOtherRefusalsAreNot() = runBlocking {
        assertTrue(links(probe(null, SendFailure.Refused(401u, "unauthorized", "no", null))).connect(pc) is Reach.Forgotten)
        assertTrue(links(probe(null, SendFailure.Refused(429u, "rateLimited", "wait", null))).connect(pc, search = false) is Reach.Unreachable)
    }

    @Test
    fun theLinkKindIsShownWhileAComputerAnswersAndGoneWhenItDoesNot() = runBlocking {
        val subnets = { listOf(Subnet("wlan0", ipv4ToInt("10.0.0.2")!!, 24)) }
        val links = PcLinks(store, null, subnets = subnets, probe = probe("10.0.0.8"), announced = { emptyMap() }, scan = { emptyList() })
        links.connect(pc)
        assertEquals(LinkKind.WiFi, links.current.value[pc.id])
        val dead = PcLinks(store, null, probe = probe(null), announced = { emptyMap() }, scan = { emptyList() })
        dead.reached(pc, "10.0.0.8")
        dead.connect(pc, search = false)
        assertTrue(pc.id !in dead.current.value)
    }

    @Test
    fun recordOfAPcThatWasRemovedIsForgotten() = runBlocking {
        store.remove(pc.id)
        assertTrue(links(probe("10.0.0.9")).connect(pc) is Reach.Forgotten)
        assertEquals(0, asked.size)
    }
}
