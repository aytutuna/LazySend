package com.lazysend.lazysend.link

import com.lazysend.lazysend.host.HostFixture
import com.lazysend.lazysend.host.pairingLink
import java.io.BufferedReader
import java.io.File
import java.io.FileInputStream
import java.io.InputStreamReader
import java.security.MessageDigest
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

private fun JsonObject.text(name: String) = this[name]?.jsonPrimitive?.contentOrNull

private fun JsonObject.flag(name: String) = this[name]?.jsonPrimitive?.boolean == true

/**
 * The Kotlin host and phone client against the Rust core in both directions, with the Rust `cross` example as a child process.
 * LAZY_CROSS_CLI names it (cargo build -p lazy-send-link --example cross in LazyKit/rust); without it these tests do nothing, and with
 * LAZY_CROSS_REQUIRED=1 they fail instead. CI sets it and runs only this class, so a run that finds no test fails.
 */
class RustCrossTest {
    private val taken = Instant.parse("2026-03-15T10:20:30Z")

    private fun cli(): String? {
        System.getenv("LAZY_CROSS_CLI")?.takeIf { it.isNotEmpty() }?.let { return it }
        check(System.getenv("LAZY_CROSS_REQUIRED") != "1") { "LAZY_CROSS_CLI is not set." }
        return null
    }

    private fun pattern(length: Int) = ByteArray(length) { (it % 251).toByte() }

    private fun sha(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun sha(file: File) = sha(file.readBytes())

    private fun newDirectory() = File.createTempFile("cross", "").also { it.delete(); it.mkdirs() }

    private fun source(file: File) = DataSource { offset -> FileInputStream(file).also { it.skip(offset) } }

    /** The Rust example as a child process whose stdout lines are JSON events. */
    private class Rust(cli: String, mode: String, vararg args: String) : AutoCloseable {
        private val events = CopyOnWriteArrayList<JsonObject>()
        private val errors = StringBuffer()
        private val process = ProcessBuilder(listOf(cli, mode) + args).start()

        init {
            Thread {
                BufferedReader(InputStreamReader(process.inputStream)).forEachLine { line ->
                    runCatching { Json.parseToJsonElement(line).jsonObject }.getOrNull()?.let { events.add(it) }
                }
            }.apply { isDaemon = true }.start()
            Thread {
                BufferedReader(InputStreamReader(process.errorStream)).forEachLine { errors.append(it).append('\n') }
            }.apply { isDaemon = true }.start()
        }

        fun send(line: String) {
            process.outputStream.write((line + "\n").toByteArray())
            process.outputStream.flush()
        }

        fun all(name: String) = events.filter { it.text("event") == name }

        fun waitFor(name: String, seconds: Int = 120, where: (JsonObject) -> Boolean = { true }): JsonObject {
            val deadline = System.currentTimeMillis() + seconds * 1000L
            while (System.currentTimeMillis() < deadline) {
                all(name).firstOrNull(where)?.let { return it }
                if (!process.isAlive && process.exitValue() != 0) error("The Rust process exited with ${process.exitValue()}.\n$errors")
                Thread.sleep(20)
            }
            error("No '$name' event from Rust.\n$errors")
        }

        fun finish(): JsonObject = waitFor("result", 180)["result"]!!.jsonObject

        override fun close() {
            runCatching {
                if (process.isAlive) {
                    send("quit")
                    if (!process.waitFor(5, java.util.concurrent.TimeUnit.SECONDS)) process.destroyForcibly()
                }
            }
        }
    }

    @Test
    fun aRustGuestPairsByLinkAndSendsEverythingToTheKotlinHost() = runBlocking {
        val cli = cli() ?: return@runBlocking
        val work = newDirectory()
        val guestId = "rust-guest-0001"
        val big = File(work, "big.bin").also { it.writeBytes(pattern(50 * 1024 * 1024)) }
        val gallery = File(work, "gallery").also { it.mkdirs() }
        for (i in 0 until 3) File(gallery, "IMG_$i.jpg").writeBytes(pattern(5000 + i))
        HostFixture().use { host ->
            val texts = CopyOnWriteArrayList<Triple<String, String, Boolean>>()
            host.core.router.onText = { _, kind, text, clip -> texts.add(Triple(kind, text, clip)) }
            // What waits on the Kotlin host for the Rust guest: a text, a link, a file and a gallery file.
            val hostFile = pattern(300_000)
            val hostPhoto = pattern(40_000)
            host.core.outbox.queueText(guestId, "from the Kotlin host", clip = true)
            host.core.outbox.queueLink(guestId, "https://example.com/from-host")
            host.core.outbox.queueFile(guestId, "from-host.bin", null) { hostFile.inputStream() }
            host.core.outbox.queueFile(guestId, "HOST_1.jpg", "image/jpeg", sourceId = "host-asset-1", taken = taken.toEpochMilli()) { hostPhoto.inputStream() }

            val session = host.core.openPairing()
            val uri = pairingLink("host-test-0001", "Pixel host", host.identity.fingerprint, listOf("127.0.0.1"), host.port, session.tokenText)
            val digits = coroutineScope {
                val asked = async(Dispatchers.Default) { host.core.approval.filterNotNull().first().also { it.respond(true) }.digits }
                val rust = Rust(cli, "guest", "uri=$uri", "port=${host.port}", "id=$guestId", "name=Rust Guest", "dir=${File(work, "guest")}",
                    "text=hello from rust", "clip=1", "file=$big", "cut=20000000", "repeatfile=1", "gallery=$gallery", "taken=$taken", "collect=1")
                rust.use { r ->
                    val result = r.finish()
                    verifyGuestRun(host, texts, result, guestId, big, hostFile, hostPhoto)
                }
                asked.await()
            }
            assertTrue(digits.isNotEmpty())
        }
    }

    private fun verifyGuestRun(host: HostFixture, texts: List<Triple<String, String, Boolean>>, result: JsonObject, guestId: String, big: File, hostFile: ByteArray, hostPhoto: ByteArray) {
        // Pairing: the host knows the guest by id and name, and the guest pinned the host's key.
        assertEquals("Rust Guest", host.core.guests.get(guestId)?.name)
        assertEquals("host-test-0001", result.text("hostId"))
        assertEquals(encodeBase64Url(host.identity.fingerprint), result.text("fingerprint"))

        // Text, a link and a clip flag; the same send id twice is one item.
        assertTrue(texts.contains(Triple("text", "hello from rust", true)))
        assertTrue(texts.contains(Triple("link", "https://example.com/rust", false)))
        assertEquals(1, texts.count { it.second == "sent twice" })
        assertTrue(result["repeat"]!!.jsonObject.flag("sameId"))

        // The 50 MB file: the connection was cut part of the way and the upload went on from the host's offset.
        assertTrue(result.flag("cut"))
        assertTrue(result["file"]!!.jsonObject.flag("done"))
        val bytes = result["proxyBytes"]!!.jsonPrimitive.long
        assertTrue("$bytes bytes crossed the wire", bytes in 52_428_800..56_000_000)
        val landed = host.files.names.entries.single { it.value == "big.bin" }.key
        assertEquals(sha(big), sha(host.files.data[landed]!!.toByteArray()))
        assertTrue(result["repeatFile"]!!.jsonObject.flag("sameId"))
        assertEquals(1, host.files.names.values.count { it.startsWith("small") })

        // The gallery: filed by month, and a second run sends nothing.
        assertEquals(3, host.files.folders.values.count { it.endsWith("Gallery/2026-03") })
        val gallery = result["gallery"]!!.jsonObject
        assertEquals(listOf(3, 3, 0), listOf("sent", "again", "sentAgain").map { gallery[it]!!.jsonPrimitive.int })
        assertTrue(host.core.gallery.contains(guestId, "g-IMG_1.jpg"))

        // The outbox: everything arrived, the gallery file in its month with its time, and the host's queue is empty.
        val got = result["collected"]!!.jsonArray.map { it.jsonObject }
        assertEquals(4, got.size)
        assertTrue(got.any { it.text("kind") == "text" && it.text("text") == "from the Kotlin host" && it.flag("clip") })
        val photo = got.single { it.text("sourceId") != null }
        val path = photo.text("path")!!
        assertTrue(path, path.contains("Gallery") && path.contains("2026-03"))
        assertEquals(sha(hostPhoto), sha(File(path)))
        assertEquals(taken.toEpochMilli(), File(path).lastModified())
        assertEquals(sha(hostFile), sha(File(got.single { it.text("kind") == "file" && it.text("sourceId") == null }.text("path")!!)))
        assertEquals(0, host.core.outbox.pending(guestId).size)
    }

    @Test
    fun aRustGuestPairsByShortCodeAndBothScreensShowTheSameDigits() = runBlocking {
        val cli = cli() ?: return@runBlocking
        val work = newDirectory()
        HostFixture().use { host ->
            val texts = CopyOnWriteArrayList<String>()
            host.core.router.onText = { _, _, text, _ -> texts.add(text) }
            val session = host.core.openPairing()
            val approved = async(Dispatchers.Default) { host.core.approval.filterNotNull().first().also { it.respond(true) }.digits }
            Rust(cli, "guest", "code=${session.shortCodeText.lowercase()}", "port=${host.port}", "name=Rust Phone", "dir=$work", "text=by code").use { rust ->
                rust.finish()
                val guestSaw = rust.waitFor("match").text("match")!!
                assertEquals(approved.await().replace(" ", ""), guestSaw.replace(" ", ""))
                assertTrue(texts.contains("by code"))
            }
        }
    }

    @Test
    fun aKotlinPhonePairsWithTheRustHostThroughItsSignerCertificateAndSendsEverything() = runBlocking {
        val cli = cli() ?: return@runBlocking
        val work = newDirectory()
        Rust(cli, "host", "dir=${File(work, "host")}", "name=Rust PC", "cut=20000000", "signer=1").use { rust ->
            val ready = rust.waitFor("ready")
            val proxy = ready["proxyPort"]!!.jsonPrimitive.int
            val receiveRoot = ready.text("receiveRoot")!!
            val code = PairingCode.parse(ready.text("uri")!!)
            val pin = code.pin
            assertEquals(ready.text("fingerprint"), code.fingerprint)
            val phoneId = "kotlin-phone-0001"
            val endpoint = Endpoint("127.0.0.1", proxy)

            // The phone pins the key from the code; the certificate behind it is served through a signer.
            val reply = LinkClient(endpoint, pin, null).pair(code.token, phoneId, "Kotlin Phone", "1.0")
            val approval = rust.waitFor("approval")
            assertEquals(ready.text("checkCode"), approval.text("match"))
            assertEquals(ready.text("checkCode"), code.checkCode.replace(" ", ""))
            assertEquals(ready.text("desktopId"), reply.desktopId)
            rust.waitFor("paired") { it.text("id") == phoneId }
            val client = LinkClient(endpoint, pin, Credentials(phoneId, reply.deviceSecret))

            client.postItem(ItemRequest("text", text = "hello from kotlin", sendId = "kotlin-cross-send-id-0", clip = true))
            client.postItem(ItemRequest("link", url = "https://example.com/kotlin", sendId = "kotlin-cross-send-id-9"))
            val text = rust.waitFor("text") { it.text("text") == "hello from kotlin" }
            assertTrue(text.flag("clip"))
            rust.waitFor("text") { it.text("url") == "https://example.com/kotlin" }

            // A send id repeated by the same phone is one item on the host.
            val twice = ItemRequest("text", text = "sent twice", sendId = "kotlin-cross-send-id-1")
            val first = client.postItem(twice)
            val again = client.postItem(twice)
            assertEquals(first.id, again.id)
            assertTrue(again.done)
            assertEquals(1, rust.all("text").count { it.text("text") == "sent twice" })

            // 50 MB through a proxy that cuts the connection part of the way; the send goes on from the host's offset.
            val big = File(work, "big.bin").also { it.writeBytes(pattern(50 * 1024 * 1024)) }
            val request = ItemRequest("file", name = "big.bin", size = big.length(), modified = taken.toString(), sha256 = sha256Hex(source(big)), sendId = "kotlin-cross-send-big")
            Uploader({ client }, retryDelaysMs = listOf(200, 400, 800, 1600)).sendFile(request, source(big))
            val landed = rust.waitFor("file") { it.text("path")!!.endsWith("big.bin") }
            assertEquals(sha(big), sha(File(landed.text("path")!!)))
            assertEquals(File(receiveRoot, "Kotlin Phone"), File(landed.text("path")!!).parentFile)

            // A gallery: the check, the upload with a source id, the check again.
            val ids = (0 until 3).map { "kotlin-asset-$it" }
            assertEquals(ids, client.galleryMissing(ids))
            for (id in ids) {
                val photo = File(work, "$id.jpg").also { it.writeBytes(pattern(4000 + id.length)) }
                val state = client.postItem(ItemRequest("file", name = "$id.jpg", size = photo.length(), modified = taken.toString(), sourceId = id, sha256 = sha(photo), sendId = "kotlin-send-$id-0000"))
                assertTrue(!state.done)
                assertTrue(client.putChunk(state.id, 0, photo.length(), source(photo)).done)
            }
            assertEquals(emptyList<String>(), client.galleryMissing(ids))
            val filed = File(receiveRoot, "Kotlin Phone/Gallery/2026-03").listFiles()!!
            assertEquals(3, filed.size)
            assertEquals(taken.toEpochMilli(), filed[0].lastModified())
            assertEquals(true, client.postItem(ItemRequest("file", name = "again.jpg", size = 10, sourceId = ids[0])).duplicate)

            // The host's outbox, collected by the phone client: text, a link, a file and a gallery file with its taken time.
            val hostFile = File(work, "from-rust.bin").also { it.writeBytes(pattern(250_000)) }
            val hostPhoto = File(work, "RUST_1.jpg").also { it.writeBytes(pattern(30_000)) }
            rust.send("cliptext $phoneId from the rust host")
            rust.send("link $phoneId https://example.com/from-rust")
            rust.send("file $phoneId $hostFile")
            rust.send("gallery $phoneId $hostPhoto rust-asset-1 $taken")
            rust.waitFor("queued", 30) { rust.all("queued").size >= 4 }
            val reply2 = client.outbox(0)
            assertEquals(4, reply2.items.size)
            assertTrue(reply2.items.any { it.kind == "text" && it.text == "from the rust host" && it.clip == true })
            assertTrue(reply2.items.any { it.kind == "link" && it.url == "https://example.com/from-rust" })
            val fileEntry = reply2.items.single { it.kind == "file" && it.sourceId == null }
            val photoEntry = reply2.items.single { it.sourceId == "rust-asset-1" }
            assertEquals(taken, Instant.parse(photoEntry.taken!!))
            for ((entry, original) in listOf(fileEntry to hostFile, photoEntry to hostPhoto)) {
                client.download(entry.id, 0).use { download -> assertEquals(sha(original), sha(download.body.readBytes())) }
            }
            for (entry in reply2.items) client.acknowledge(entry.id)
            assertEquals(0, client.outbox(0).items.size)

            // The proxy cut a connection during the file and the whole send still crossed the wire only once.
            rust.send("quit")
            val proxied = rust.waitFor("cut")
            assertTrue(proxied.flag("cut"))
            val bytes = proxied["bytes"]!!.jsonPrimitive.long
            assertTrue("$bytes bytes crossed the wire", bytes in 52_428_800..56_000_000)
        }
    }

    @Test
    fun aKotlinPhonePairsWithTheRustHostByShortCode() = runBlocking {
        val cli = cli() ?: return@runBlocking
        val work = newDirectory()
        Rust(cli, "host", "dir=${File(work, "host")}", "name=Rust PC", "signer=1").use { rust ->
            val ready = rust.waitFor("ready")
            val pin = decodeBase64Url(ready.text("fingerprint")!!)!!
            val client = LinkClient(Endpoint("127.0.0.1", ready["port"]!!.jsonPrimitive.int), pin, null)

            val reply = client.pair(ready.text("shortCode")!!.lowercase(), "kotlin-phone-0002", "Kotlin Phone", "1.0")

            assertEquals(ready.text("desktopId"), reply.desktopId)
            assertEquals(ready.text("matchCode"), rust.waitFor("approval").text("match"))
            // A wrong key is refused: a phone pinned to another key never gets as far as sending.
            val wrong = LinkClient(Endpoint("127.0.0.1", ready["port"]!!.jsonPrimitive.int), ByteArray(32), null)
            val refused = runCatching { wrong.health() }
            assertTrue(refused.isFailure)
        }
    }
}
