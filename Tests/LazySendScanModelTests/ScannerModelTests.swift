import CoreGraphics
import Foundation
import XCTest
import LazyScanFfi
@testable import LazySendScan
@testable import LazySendScanModel

// DocAligner's FastViT-T8 in the Rust scanner, on the SmartDoc frames in Fixtures/Pages: the page finder within 4 % of the photo's
// diagonal of the ground truth, a page held still in live frames followed and taken, and the outline of a frame turned for the
// sensor given back in the sensor's coordinates. On the iPhone and its Simulator the core links ONNX Runtime in (Core ML in
// front of the CPU); on the Mac it loads the library LAZYSEND_ORT_LIBRARY names. Skipped when the model or the library is not
// there, unless LAZYSEND_REQUIRE_CORNER_MODEL=1 (CI has both), where that fails.

final class ScannerModelTests: XCTestCase {
    private let finderTolerance: Double = 0.04

    private func scanner() throws -> LazyScanFfi.Scanner {
        let required = ProcessInfo.processInfo.environment["LAZYSEND_REQUIRE_CORNER_MODEL"] == "1"
        guard BundledModel.isAvailable else {
            if required { XCTFail("The corner model is not in LazySendScanModel's bundle") }
            throw XCTSkip("The corner model is not fetched (scripts/fetch_docaligner.sh)")
        }
        var library = ""
        #if os(macOS)
        guard let path = ProcessInfo.processInfo.environment["LAZYSEND_ORT_LIBRARY"] else {
            if required { XCTFail("LAZYSEND_ORT_LIBRARY is not set") }
            throw XCTSkip("LAZYSEND_ORT_LIBRARY does not name the ONNX Runtime library")
        }
        library = path
        #endif
        let made = Scanners.make(library: library)
        try made.ready()
        print("ENGINE \(try made.engine())")
        return made
    }

    /// The farthest a corner of `found` lies from the truth, as a share of the diagonal, whichever corner of the truth it is
    /// paired with (the corners are named by where they sit in the photo, the truth by the page's own top left).
    private func spread(_ found: Quad, _ truth: Quad, diagonal: Double) -> Double {
        var best = Double.greatestFiniteMagnitude
        for shift in 0..<4 {
            var worst = 0.0
            for i in 0..<4 {
                worst = max(worst, Double(hypot(found[i].x - truth[i + shift].x, found[i].y - truth[i + shift].y)))
            }
            best = min(best, worst)
        }
        return best / diagonal
    }

    func testTheModelFindsEveryPageWithinFourPercentOfTheDiagonal() throws {
        let scanner = try scanner()
        var clear = 0
        for photo in try PageFixtures.all() {
            let image = try PageFixtures.read(photo)
            let found = scanner.find(image)
            let diagonal = (Double(image.width) * Double(image.width) + Double(image.height) * Double(image.height)).squareRoot()
            let moved = spread(found.corners, photo.truth, diagonal: diagonal)
            XCTAssertLessThan(moved, finderTolerance, "the page finder missed the page in \(photo.file)")
            if found.clear { clear += 1 }
        }
        XCTAssertGreaterThan(clear, 0, "no page was cut out without asking")
    }

    /// The photo as BGRA bytes, what the camera's video output gives.
    private func bgra(_ image: RgbaImage) -> Data {
        var bytes = image.pixels
        var i = 0
        while i < bytes.count {
            bytes.swapAt(i, i + 2)
            i += 4
        }
        return Data(bytes)
    }

    private func turned(_ image: RgbaImage, quarters: Int) -> RgbaImage {
        let w = image.width, h = image.height
        let swap = quarters % 2 == 1
        let nw = swap ? h : w, nh = swap ? w : h
        var out = [UInt8](repeating: 0, count: nw * nh * 4)
        for dy in 0..<nh {
            for dx in 0..<nw {
                let (sx, sy): (Int, Int) = quarters == 1 ? (dy, h - 1 - dx) : (w - 1 - dy, dx)
                for k in 0..<4 { out[(dy * nw + dx) * 4 + k] = image.pixels[(sy * w + sx) * 4 + k] }
            }
        }
        return RgbaImage(width: nw, height: nh, pixels: out)
    }

    private func outline(of frame: RgbaImage, rotation: Int32, scanner: LazyScanFfi.Scanner) throws -> Quad {
        let live = LiveScanner(scanner: scanner)
        let data = bgra(frame)
        var last: Quad?
        for i in 0..<8 {
            let update = try live.processBgra(frame: data, width: UInt32(frame.width), height: UInt32(frame.height),
                                              rowStride: UInt32(frame.width * 4), rotationDegrees: rotation, timestampMs: Double(i) * 100)
            if let found = update?.outline { last = Quad(found) }
        }
        return try XCTUnwrap(last, "no outline at rotation \(rotation)")
    }

    func testAPageHeldStillInLiveFramesIsFollowedAndThenTaken() throws {
        let scanner = try scanner()
        let live = LiveScanner(scanner: scanner)
        let image = try PageFixtures.read(try XCTUnwrap(try PageFixtures.all().first))
        let data = bgra(image)
        var steady = 0
        var taken = false
        var drawn = false
        for frame in 0..<30 {
            let update = try XCTUnwrap(try live.processBgra(frame: data, width: UInt32(image.width), height: UInt32(image.height),
                                                            rowStride: UInt32(image.width * 4), rotationDegrees: 0,
                                                            timestampMs: Double(frame) * 100))
            if update.outline != nil { drawn = true }
            if update.state == .steadying { steady += 1 }
            if update.shouldCapture { taken = true }
        }
        XCTAssertTrue(drawn, "no outline was drawn")
        XCTAssertGreaterThan(steady, 0, "the page never held still")
        XCTAssertTrue(taken, "the shutter never fired")
    }

    func testAFrameTurnedForTheSensorGivesItsOutlineInTheSensorsCoordinates() throws {
        let scanner = try scanner()
        let upright = try PageFixtures.read(try XCTUnwrap(try PageFixtures.all().first))
        let straight = try outline(of: upright, rotation: 0, scanner: scanner)
        // The sensor holds the picture turned a quarter back, so the rotation is the turn that makes it upright again.
        let cases: [(rotation: Int32, quarters: Int, toSensor: (CGPoint) -> CGPoint)] = [
            (90, 3, { CGPoint(x: $0.y, y: 1 - $0.x) }),
            (270, 1, { CGPoint(x: 1 - $0.y, y: $0.x) }),
        ]
        for item in cases {
            let got = try outline(of: turned(upright, quarters: item.quarters), rotation: item.rotation, scanner: scanner)
            let expected = straight.corners.map(item.toSensor)
            for corner in got.corners {
                let off = expected.map { hypot($0.x - corner.x, $0.y - corner.y) }.min() ?? 1
                XCTAssertLessThan(Double(off), 0.03, "rotation \(item.rotation): \(corner)")
            }
        }
    }
}
