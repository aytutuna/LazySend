package com.lazysend.lazysend.scan

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.hypot
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.lazy_scan_ffi.CaptureState
import uniffi.lazy_scan_ffi.LiveScanner
import uniffi.lazy_scan_ffi.ScanFilter
import uniffi.lazy_scan_ffi.Scanner

// The scanner in the Rust core, reached through its Kotlin binding on a device with the Android build of ONNX Runtime and
// the corner model as the app carries it: the checksums LazyKit's testdata/scan shares with the Swift, C# and TypeScript
// copies, and the SmartDoc frames of the Swift tests.
@RunWith(AndroidJUnit4::class)
class ScanBindingTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val assets = instrumentation.context.assets
    private val withoutModel = Scanner()

    private fun json(name: String) = Json.parseToJsonElement(assets.open(name).use { it.readBytes().decodeToString() })

    /** FNV-1a over the bytes, as the shared data writes it. */
    private fun fnv(bytes: ByteArray): String {
        var hash = -2128831035
        for (b in bytes) {
            hash = hash xor (b.toInt() and 0xFF)
            hash *= 16777619
        }
        return "%08x".format(hash)
    }

    private fun page(spec: JsonObject): RgbaImage = when (spec["kind"]!!.jsonPrimitive.content) {
        "shadowed" -> EnhancerPages.shadowed(
            stamp = spec["stamp"]!!.jsonPrimitive.boolean, picture = spec["picture"]!!.jsonPrimitive.boolean,
        )
        "dark-ground" -> EnhancerPages.darkGround()
        "picture-caption" -> EnhancerPages.pictureWithCaption()
        "hard-shadow" -> EnhancerPages.hardShadow(
            print = when (spec["print"]!!.jsonPrimitive.content) {
                "lines" -> EnhancerPages.ShadowPrint.Lines
                "few-lines" -> EnhancerPages.ShadowPrint.FewLines
                else -> EnhancerPages.ShadowPrint.Blank
            },
            edge = spec["edge"]!!.jsonPrimitive.int,
        )
        else -> throw IllegalArgumentException(spec.toString())
    }

    @Test
    fun theFiltersGiveTheBytesTheOtherCopiesGive() {
        val data = json("scan/enhancer.json").jsonObject
        val pages = data["pages"]!!.jsonObject
        var checked = 0
        for (result in data["results"]!!.jsonArray) {
            val r = result.jsonObject
            val filter = when (r["mode"]!!.jsonPrimitive.content) {
                "auto" -> ScanFilter.ENHANCED
                "gray" -> ScanFilter.GRAYSCALE
                "bw" -> ScanFilter.BLACK_AND_WHITE
                else -> continue // colour and photo are not filters of a page
            }
            val name = r["page"]!!.jsonPrimitive.content
            val spec = pages[name]!!.jsonObject
            val photo = page(spec)
            spec["sum"]?.let { assertEquals("$name drawn", it.jsonPrimitive.content, fnv(photo.pixels)) }
            val cut = withoutModel.makeWholePage(photo.toScan(), filter, null)!!
            assertEquals("$name ${r["mode"]}", r["sum"]!!.jsonPrimitive.content, fnv(cut.image.pixels))
            val applied = r["applied"]!!.jsonPrimitive.content
            assertEquals("$name ${r["mode"]} gray", applied == "gray" || applied == "bw", cut.gray)
            checked++
        }
        assertTrue("only $checked results checked", checked >= 15)
    }

    @Test
    fun aPageIsCutToTheSizeTheSharedPlanGives() {
        var checked = 0
        for (entry in json("scan/warp.json").jsonObject["plans"]!!.jsonArray) {
            val plan = entry.jsonObject
            val (width, height) = plan["photo"]!!.jsonArray.map { it.jsonPrimitive.int }
            if (plan["options"]!!.jsonObject.isNotEmpty() || width * height > 1_200_000) continue
            val q = plan["quad"]!!.jsonArray.map { it.jsonPrimitive.double }
            val corners = WarpFixtures.quad(q[0], q[1], q[2], q[3], q[4], q[5], q[6], q[7])
            val cut = withoutModel.makePage(WarpFixtures.photo(width, height).toScan(), corners.toScan(), ScanFilter.ORIGINAL, null)!!
            val name = plan["name"]!!.jsonPrimitive.content
            assertEquals(name, plan["width"]!!.jsonPrimitive.int, cut.image.width.toInt())
            assertEquals(name, plan["height"]!!.jsonPrimitive.int, cut.image.height.toInt())
            checked++
        }
        assertTrue("only $checked plans checked", checked >= 5)
    }

    private val truth = PhotoScenes.woodMap.corners(PhotoScenes.pageWidth, PhotoScenes.pageHeight)

    @Test
    fun aPhotoIsCutOutAlongItsCornersAndKeepsThemForALaterCut() {
        val photo = PhotoScenes.woodScene()
        val page = withoutModel.page(photo, truth, CaptureFilter.Enhanced)!!
        assertEquals(truth, page.corners)
        assertEquals(page.width to page.height, JpegSize.of(page.jpeg))
        // An A4 sheet: 1.414 times as long as wide.
        assertEquals(1.4142, page.height.toDouble() / page.width, 0.06)
        assertTrue(page.dpi in 50..1200)
    }

    @Test
    fun grayAndBlackAndWhiteFiltersMakeGrayPagesAndOriginalKeepsColour() {
        val photo = PhotoScenes.woodScene()
        for (filter in listOf(CaptureFilter.Grayscale, CaptureFilter.BlackAndWhite)) {
            val page = withoutModel.page(photo, truth, filter)!!
            assertTrue("$filter", page.gray)
        }
        assertTrue(!withoutModel.page(photo, truth, CaptureFilter.Original)!!.gray)
    }

    @Test
    fun theWholePhotoIsOnlyFilteredAndCornersThatOutlineNoPageMakeNoPage() {
        val photo = PhotoScenes.woodScene()
        val page = withoutModel.wholePage(photo, CaptureFilter.Original)!!
        assertEquals(photo.width, page.width)
        assertEquals(photo.height, page.height)
        assertEquals(PageFinder.wholePhoto(photo.width, photo.height), page.corners)
        val point = Pt(10.0, 10.0)
        assertNull(withoutModel.page(photo, Quad(point, point, point, point), CaptureFilter.Enhanced))
    }

    @Test
    fun aPageThatMatchedNoPaperTakesTheUsualSheetsLongSide() {
        // 2339 px on A4's 11.69 in is 200 dpi, where Letter's 11 in makes it 213: never a made-up 15 in page.
        val photo = RgbaImage.filled(2339, 40, 120, 120, 120).toScan()
        assertEquals(200u, withoutModel.makeWholePage(photo, ScanFilter.ORIGINAL, "DE")!!.dpi)
        assertEquals(213u, withoutModel.makeWholePage(photo, ScanFilter.ORIGINAL, "us")!!.dpi)
    }

    private fun smartDocPhotos() = json("corners.json").jsonArray.map { entry ->
        val o = entry.jsonObject
        val image = PhotoReader.decode(assets.open(o["file"]!!.jsonPrimitive.content).use { it.readBytes() })!!
        val truth = listOf("topLeft", "topRight", "bottomRight", "bottomLeft").map {
            val pair = o[it]!!.jsonArray
            Pt(pair[0].jsonPrimitive.double, pair[1].jsonPrimitive.double)
        }
        Triple(o["file"]!!.jsonPrimitive.content, image, truth)
    }

    @Test
    fun theModelInTheAppFindsEveryPageWithinFourPercentOfTheDiagonal() {
        val scanner = Scanners.create(instrumentation.targetContext)
        var clear = 0
        for ((file, image, truth) in smartDocPhotos()) {
            val found = scanner.find(image)
            val diagonal = hypot(image.width.toDouble(), image.height.toDouble())
            // The corners are named by where they sit in the photo, the truth by the page's own top left.
            val moved = (0 until 4).minOf { shift ->
                (0 until 4).maxOf { i -> hypot(found.corners[i].x - truth[(i + shift) % 4].x, found.corners[i].y - truth[(i + shift) % 4].y) }
            } / diagonal
            assertTrue("the page finder missed the page in $file: ${moved * 100} %", moved < 0.04)
            if (found.clear) clear++
        }
        assertTrue("no page was cut out without asking", clear > 0)
    }

    @Test
    fun aPageHeldStillInLiveFramesIsFollowedAndThenTaken() {
        val scanner = Scanners.create(instrumentation.targetContext)
        val live = LiveScanner(scanner)
        // The photo as a frame the camera holds still, upright.
        val photo = smartDocPhotos().first().second
        var steady = 0
        var taken = false
        var outline = false
        for (frame in 0 until 30) {
            val update = live.process(photo.pixels, photo.width.toUInt(), photo.height.toUInt(), (photo.width * 4).toUInt(), 0, frame * 100.0)
            assertNotNull(update)
            if (update!!.outline != null) outline = true
            if (update.state == CaptureState.STEADYING) steady++
            if (update.shouldCapture) taken = true
        }
        assertTrue("no outline was drawn", outline)
        assertTrue("the page never held still", steady > 0)
        assertTrue("the shutter never fired", taken)
        // A frame that comes too soon is passed over, and a reset starts the judgement afresh.
        assertNull(live.process(photo.pixels, photo.width.toUInt(), photo.height.toUInt(), (photo.width * 4).toUInt(), 0, 2910.0))
        live.reset()
    }

    /** `image` turned `quarters` quarter turns clockwise. */
    private fun turned(image: RgbaImage, quarters: Int): RgbaImage {
        val w = image.width
        val h = image.height
        val swap = quarters % 2 == 1
        val nw = if (swap) h else w
        val nh = if (swap) w else h
        val out = ByteArray(nw * nh * 4)
        for (dy in 0 until nh) for (dx in 0 until nw) {
            val (sx, sy) = when (quarters) {
                1 -> dy to h - 1 - dx
                3 -> w - 1 - dy to dx
                else -> dx to dy
            }
            System.arraycopy(image.pixels, (sy * w + sx) * 4, out, (dy * nw + dx) * 4, 4)
        }
        return RgbaImage(nw, nh, out)
    }

    private fun outlineOf(frame: RgbaImage, rotation: Int): Quad {
        val live = LiveScanner(Scanners.create(instrumentation.targetContext))
        var last: Quad? = null
        for (i in 0 until 8) {
            val update = live.process(frame.pixels, frame.width.toUInt(), frame.height.toUInt(), (frame.width * 4).toUInt(), rotation, i * 100.0)
            update?.outline?.let { last = it.toQuad() }
        }
        return last ?: throw AssertionError("no outline at rotation $rotation")
    }

    @Test
    fun aFrameTurnedForTheSensorGivesItsOutlineInTheSensorsCoordinates() {
        val upright = smartDocPhotos().first().second
        val straight = outlineOf(upright, 0)
        // The sensor holds the picture turned a quarter back, so rotationDegrees is the turn that makes it upright again.
        val cases = mapOf(
            90 to (3 to { p: Pt -> Pt(p.y, 1 - p.x) }),
            270 to (1 to { p: Pt -> Pt(1 - p.y, p.x) }),
        )
        for ((rotation, case) in cases) {
            val (quarters, toSensor) = case
            val got = outlineOf(turned(upright, quarters), rotation)
            val expected = straight.corners.map(toSensor)
            for (corner in got.corners) {
                val off = expected.minOf { hypot(it.x - corner.x, it.y - corner.y) }
                assertTrue("rotation $rotation: $corner is $off from the expected outline", off < 0.03)
            }
        }
    }
}

/** The size a JPEG says it has. */
private object JpegSize {
    fun of(jpeg: ByteArray): Pair<Int, Int> {
        val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
        return bounds.outWidth to bounds.outHeight
    }
}
