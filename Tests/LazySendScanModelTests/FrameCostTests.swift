import Foundation
import LazyScanFfi
import XCTest
@testable import LazySendScan
@testable import LazySendScanModel

// What one live frame costs: the corner model on the small frame, then the tracker, in one call of the core. Prints FRAMECOST lines.
final class FrameCostTests: XCTestCase {
    func testAFrameCost() throws {
        guard BundledModel.isAvailable else { throw XCTSkip("no model") }
        var library = ""
        #if os(macOS)
        library = ProcessInfo.processInfo.environment["LAZYSEND_ORT_LIBRARY"] ?? ""
        #endif
        let scanner = Scanners.make(library: library)
        try scanner.ready()
        var frames: [(Data, UInt32, UInt32)] = []
        for photo in try PageFixtures.all().prefix(6) {
            let image = try PageFixtures.read(photo)
            let step = Double(max(image.width, image.height)) / 480
            let small = image.resized(width: Int(Double(image.width) / step), height: Int(Double(image.height) / step))
            var bytes = small.pixels
            var i = 0
            while i < bytes.count { bytes.swapAt(i, i + 2); i += 4 }
            frames.append((Data(bytes), UInt32(small.width), UInt32(small.height)))
        }
        for pass in 1...3 {
            let live = LiveScanner(scanner: scanner)
            var total = 0.0, counted = 0.0
            var t = 0.0
            for round in 0..<60 {
                let frame = frames[round % frames.count]
                let a = DispatchTime.now().uptimeNanoseconds
                _ = try live.processBgra(frame: frame.0, width: frame.1, height: frame.2, rowStride: frame.1 * 4, rotationDegrees: 0, timestampMs: t)
                let b = DispatchTime.now().uptimeNanoseconds
                t += 100
                if round >= 10 { total += Double(b - a); counted += 1 }
            }
            print(String(format: "FRAMECOST pass %d per frame %.1f ms", pass, total / counted / 1e6))
        }
    }
}
