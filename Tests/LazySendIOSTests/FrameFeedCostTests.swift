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
}
#endif
