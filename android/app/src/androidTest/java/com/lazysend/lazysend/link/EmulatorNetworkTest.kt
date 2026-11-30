package com.lazysend.lazysend.link

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

// Run by scripts/android_windows_host.mjs tcp, against a server on the computer that runs the emulator: a path that is not loopback.
@RunWith(AndroidJUnit4::class)
class EmulatorNetworkTest {
    @Test
    fun plainTcpThroughTheEmulatorNetworkDeliversEveryByteBothWays() {
        val args = InstrumentationRegistry.getArguments()
        val port = args.getString("tcpPort")?.toInt()
        assumeTrue("no server on the computer", port != null)
        val size = 4 * 1024 * 1024
        val pattern = ByteArray(size) { ((it * 31 + (it shr 8)) and 0xff).toByte() }
        Socket().use { socket ->
            socket.soTimeout = 60_000
            socket.connect(InetSocketAddress("10.0.2.2", port!!), 10_000)
            val received = ByteArray(size)
            var read = 0
            while (read < size) {
                val n = socket.getInputStream().read(received, read, size - read)
                if (n < 0) break
                read += n
            }
            assertEquals("bytes received", size, read)
            assertEquals(hex(pattern), hex(received))
            socket.getOutputStream().write(pattern)
            socket.shutdownOutput()
            // The computer closes its end once it has the upload.
            while (socket.getInputStream().read() >= 0) Unit
        }
    }

    private fun hex(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}
