package com.lazysend.lazysend.link

import com.lazysend.lazysend.data.Pc
import com.lazysend.lazysend.data.PcStore
import com.lazysend.lazysend.host.HostNetworks
import com.lazysend.lazysend.host.HostSubnet
import com.lazysend.lazysend.host.KeystoreSigner
import com.lazysend.lazysend.transfer.PcLinks
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.TimeZone
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.lazy_link_ffi.SendFailure
import uniffi.lazy_link_ffi.SendHostRecord

class RustAdaptersTest {
    @Test
    fun theCoresFailuresBecomeTheExceptionsTheAppWords() {
        val refused = SendFailure.Refused(401u, "unauthorized", "Not paired", null).toException() as LinkException
        assertEquals(401, refused.status)
        assertEquals("unauthorized", refused.code)
        assertEquals("Not paired", refused.message)
        val full = SendFailure.DiskFull("No room").toException() as LinkException
        assertEquals(507, full.status)
        assertEquals("diskFull", full.code)
        assertTrue(SendFailure.Network("reset").toException() is IOException)
        assertTrue(SendFailure.FolderUnusable("gone").toException() is IOException)
        assertTrue(SendFailure.Invalid("bad").toException() is IllegalArgumentException)
        assertTrue(SendFailure.Network("cancelled").isCancelled())
        assertFalse(SendFailure.Network("reset").isCancelled())
        assertFalse(SendFailure.Invalid("cancelled").isCancelled())
    }

    @Test
    fun theCoreIsToldHalfOfTheFreeRoomBecauseAFileIsCopiedOutOfStaging() {
        val platform = AndroidPlatform(HostNetworks({ emptyList() })) { 10_000L }
        assertEquals(5_000uL, platform.freeBytes("/any"))
        assertEquals(0uL, AndroidPlatform(HostNetworks({ emptyList() })) { -5L }.freeBytes("/any"))
    }

    private val wifi = HostSubnet("wlan0", InetAddress.getByName("192.168.1.20"), 24)
    private val mobile = InetAddress.getByName("10.64.3.9")
    private val tailscale = InetAddress.getByName("100.101.102.103")

    @Test
    fun onlyPeersOnTheLocalNetworksAreAllowed() {
        val platform = AndroidPlatform(HostNetworks({ listOf(wifi) })) { 0 }
        assertTrue(platform.allowPeer("192.168.1.5", "192.168.1.20"))
        assertTrue(platform.allowPeer("10.0.0.2", "192.168.1.20"))
        assertTrue(platform.allowPeer("fe80::1%wlan0", "192.168.1.20"))
        assertTrue(platform.allowPeer("::ffff:192.168.1.5", "192.168.1.20"))
        assertFalse(platform.allowPeer("8.8.8.8", "192.168.1.20"))
        assertFalse(platform.allowPeer("2001:db8::1", "192.168.1.20"))
    }

    @Test
    fun aConnectionThatCameInOnMobileDataOrAVpnIsRefusedWhateverThePeer() {
        val platform = AndroidPlatform(HostNetworks({ listOf(wifi) })) { 0 }
        assertFalse(platform.allowPeer("192.168.1.5", mobile.hostAddress!!))
        assertFalse(platform.allowPeer("100.64.0.7", tailscale.hostAddress!!))
        assertFalse(platform.allowPeer("10.0.0.2", "10.64.3.9"))
        assertTrue(platform.allowPeer("127.0.0.1", "127.0.0.1"))
    }

    @Test
    fun theLocalOffsetFollowsTheZoneAtThatTime() {
        val zone = TimeZone.getDefault()
        val summer = 1_720_000_000_000
        val winter = 1_705_000_000_000
        val platform = AndroidPlatform(HostNetworks({ emptyList() })) { 0 }
        assertEquals(zone.getOffset(summer) / 1000, platform.localOffsetSeconds(summer))
        assertEquals(zone.getOffset(winter) / 1000, platform.localOffsetSeconds(winter))
    }

    @Test
    fun theSignerSignsLikeTheKeyAndTheSignatureVerifies() {
        val keys = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val message = ByteArray(300) { it.toByte() }
        val signature = KeystoreSigner(keys.private).sign(message)
        val verified = Signature.getInstance("SHA256withECDSA").run {
            initVerify(keys.public)
            update(message)
            verify(signature)
        }
        assertTrue(verified)
        // DER, as the core expects: a sequence.
        assertEquals(0x30, signature[0].toInt())
    }

    private fun links(): Pair<PcLinks, PcStore> {
        val dir = File.createTempFile("links", "").also { it.delete(); it.mkdirs() }
        val store = PcStore(File(dir, "pcs.json"), { "s:$it" }, { it.removePrefix("s:") })
        return PcLinks(store, null) to store
    }

    @Test
    fun aComputerBecomesTheRecordTheCoreWantsAndAKeyThatCannotBeReadDoesNot() {
        val (links, _) = links()
        val pin = ByteArray(32) { it.toByte() }
        val pc = Pc("desktop-0001", "PC", encodeBase64Url(pin), listOf("10.0.0.2", "fe80::1%wlan0"), 52734, "secret", "10.0.0.2")
        val record = links.record(pc)!!
        assertArrayEquals(pin, record.fingerprint)
        assertEquals(listOf("10.0.0.2"), record.addresses)
        assertEquals(52734.toUShort(), record.port)
        assertEquals("secret", record.secret)
        assertEquals("10.0.0.2", record.lastAddress)
        assertNull(links.record(pc.copy(fingerprint = "short")))
        assertNull(links.record(pc.copy(fingerprint = "not base64!")))
    }

    @Test
    fun whatTheCoreLearnedOfAComputerIsKeptWithTheAddressThatAnsweredFirst() {
        val (links, store) = links()
        val pin = ByteArray(32) { it.toByte() }
        val pc = Pc("desktop-0001", "PC", encodeBase64Url(pin), listOf("10.0.0.2"), 52734, "secret")
        store.put(pc)
        links.remember(pc, SendHostRecord("desktop-0001", "PC", pin, listOf("10.0.0.9", "10.0.0.2", "fe80::1%x"), 52735u, "10.0.0.9", "secret"))
        val kept = store.get("desktop-0001")!!
        assertEquals("10.0.0.9", kept.lastAddress)
        assertEquals(listOf("10.0.0.9", "10.0.0.2"), kept.addresses)
        assertEquals(52735, kept.port)
    }
}
