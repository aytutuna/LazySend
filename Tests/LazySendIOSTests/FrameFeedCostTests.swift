#if os(iOS)
import CoreVideo
import Foundation
import LazyScanFfi
import XCTest
@testable import LazySendIOS

// What a full-size camera frame costs to hand to the scanner: copied whole across the binding (how it was done), or made small
// first (`ScanFrameFeed.small`). The scanner has no corner model here, so the time is the frame's handling alone. Prints
// FRAMEFEED lines with the time per frame and how far the process's peak memory rose; run one test at a time for a clean peak.
final class FrameFeedCostTests: XCTestCase {
    private func frame(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let made = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(made, [])
        if let base = CVPixelBufferGetBaseAddress(made) {
            memset(base, 120, CVPixelBufferGetBytesPerRow(made) * height)
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        return made
    }

    private func peakKB() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss / 1024
    }

    private func run(_ label: String, width: Int, height: Int, _ hand: (CVPixelBuffer, LiveScanner, Double) throws -> Void) throws {
        let pixels = try frame(width, height)
        let live = LiveScanner(scanner: LazyScanFfi.Scanner())
        let before = peakKB()
        var total = 0.0
        for round in 0..<20 {
            let started = DispatchTime.now().uptimeNanoseconds
            try hand(pixels, live, Double(round) * 100)
            total += Double(DispatchTime.now().uptimeNanoseconds - started)
        }
        print(String(format: "FRAMEFEED %@ %dx%d: %.1f ms a frame, peak memory +%d MB", label, width, height, total / 20 / 1e6,
                     (peakKB() - before) / 1024))
    }

    private func whole(_ pixels: CVPixelBuffer, _ live: LiveScanner, _ t: Double) throws {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let rows = CVPixelBufferGetBytesPerRow(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let data = Data(bytes: CVPixelBufferGetBaseAddress(pixels)!, count: rows * height)
        _ = try live.processBgra(frame: data, width: UInt32(CVPixelBufferGetWidth(pixels)), height: UInt32(height),
                                 rowStride: UInt32(rows), rotationDegrees: 90, timestampMs: t)
    }

    private func small(_ pixels: CVPixelBuffer, _ live: LiveScanner, _ t: Double) throws {
        let frame = try XCTUnwrap(ScanFrameFeed.small(pixels))
        _ = try live.processBgra(frame: frame.bytes, width: frame.width, height: frame.height, rowStride: frame.rowStride,
                                 rotationDegrees: 90, timestampMs: t)
    }

    func testAFrameCopiedWhole1920() throws { try run("whole", width: 1920, height: 1440, whole) }
    func testAFrameMadeSmall1920() throws { try run("small", width: 1920, height: 1440, small) }
    func testAFrameCopiedWhole12MP() throws { try run("whole", width: 4032, height: 3024, whole) }
    func testAFrameMadeSmall12MP() throws { try run("small", width: 4032, height: 3024, small) }

    func testAFrameMadeSmallIsAtMostTheTrackersSizeAndKeepsItsShape() throws {
        for (w, h) in [(1920, 1440), (4032, 3024), (1280, 720), (480, 360), (64, 48)] {
            let made = try XCTUnwrap(ScanFrameFeed.small(try frame(w, h)))
            XCTAssertLessThanOrEqual(max(made.width, made.height), 480, "\(w)x\(h)")
            XCTAssertEqual(Double(made.width) / Double(made.height), Double(w) / Double(h), accuracy: 0.03, "\(w)x\(h)")
            XCTAssertEqual(made.rowStride, made.width * 4)
            XCTAssertEqual(made.bytes.count, Int(made.rowStride * made.height))
        }
    }

    /// A BGRA frame whose blue is the column times 10, green the row times 10 and red 7, rows padded by `pad` bytes.
    private func padded(_ width: Int, _ height: Int, pad: Int) -> (bytes: [UInt8], bytesPerRow: Int) {
        let bytesPerRow = width * 4 + pad
        var bytes = [UInt8](repeating: 99, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let o = y * bytesPerRow + x * 4
                bytes[o] = UInt8((x * 10) % 256)
                bytes[o + 1] = UInt8((y * 10) % 256)
                bytes[o + 2] = 7
                bytes[o + 3] = 255
            }
        }
        return (bytes, bytesPerRow)
    }

    // The vectors of frame::downscaled in lazy-scan: an 8 x 8 frame asked for 4 on the long side steps by 2, and each pixel is the
    // rounded mean of the block's pixels at 0 and 1 of each axis.
    func testAFrameIsMadeSmallByTheMeanOfFourPixelsABlockAndPaddingIsIgnored() throws {
        let frame = padded(8, 8, pad: 8)
        let made = try frame.bytes.withUnsafeBytes { raw in
            try XCTUnwrap(ScanFrameFeed.small(bgra: raw.baseAddress!, width: 8, height: 8, bytesPerRow: frame.bytesPerRow, maxLongSide: 4))
        }
        XCTAssertEqual([made.width, made.height, made.rowStride], [4, 4, 16])
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(made.bytes[(y * 4 + x) * 4..<(y * 4 + x) * 4 + 4]) }
        XCTAssertEqual(pixel(0, 0), [5, 5, 7, 255])
        XCTAssertEqual(pixel(1, 0), [25, 5, 7, 255])
        XCTAssertEqual(pixel(0, 1), [5, 25, 7, 255])
        XCTAssertEqual(pixel(3, 3), [65, 65, 7, 255])
        // a frame that is not too big is kept as it is, its padding left out
        let same = try frame.bytes.withUnsafeBytes { raw in
            try XCTUnwrap(ScanFrameFeed.small(bgra: raw.baseAddress!, width: 8, height: 8, bytesPerRow: frame.bytesPerRow))
        }
        XCTAssertEqual([same.width, same.height], [8, 8])
        XCTAssertEqual(Array(same.bytes[(3 * 8 + 5) * 4..<(3 * 8 + 5) * 4 + 4]), [50, 30, 7, 255])
    }

    func testFramesWhoseSizesDoNotAddUpGiveNothing() {
        let frame = padded(8, 8, pad: 0)
        frame.bytes.withUnsafeBytes { raw in
            XCTAssertNil(ScanFrameFeed.small(bgra: raw.baseAddress!, width: 8, height: 8, bytesPerRow: 16))
            XCTAssertNil(ScanFrameFeed.small(bgra: raw.baseAddress!, width: 0, height: 8, bytesPerRow: 32))
        }
    }
}
#endif
