package com.lazysend.lazysend.link

import com.lazysend.lazysend.host.HostNetworks
import java.net.InetAddress
import java.util.TimeZone
import uniffi.lazy_link_ffi.SendPlatform

/**
 * What only Android knows, for the Rust core. A received file is written into the app's staging folder and copied into the media
 * store when it is complete, so for a moment it takes room twice: the core is told half of what is free.
 */
class AndroidPlatform(private val networks: HostNetworks, private val freeBytes: () -> Long) : SendPlatform {
    override fun freeBytes(path: String): ULong = (freeBytes().coerceAtLeast(0) / 2).toULong()

    override fun localOffsetSeconds(atMs: Long): Int = TimeZone.getDefault().getOffset(atMs) / 1000

    override fun addresses(): List<String> = networks.pairingAddresses()

    // A connection is served when it came in on an interface this phone hosts on (not mobile data, a VPN or Tailscale) and from a local peer.
    override fun allowPeer(address: String, local: String): Boolean = try {
        networks.allowsLocal(InetAddress.getByName(local.substringBefore('%'))) && networks.allowsPeer(InetAddress.getByName(address.substringBefore('%')))
    } catch (e: java.net.UnknownHostException) {
        false
    }
}
