import CoreGraphics
import XCTest
@testable import LazySendScan

final class RgbaImageTests: XCTestCase {
    /// An image whose red channel holds the given values, green and blue 0, opaque.
    private func reds(_ width: Int, _ height: Int, _ values: [UInt8]) -> RgbaImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (i, value) in values.enumerated() {
            pixels[i * 4] = value
            pixels[i * 4 + 3] = 255
        }
        return RgbaImage(width: width, height: height, pixels: pixels)
    }

    private func redsOf(_ image: RgbaImage) -> [UInt8] {
        (0..<(image.width * image.height)).map { image.pixels[$0 * 4] }
    }

    private func channel(_ image: RgbaImage, _ c: Int) -> [UInt8] {
        (0..<(image.width * image.height)).map { image.pixels[$0 * 4 + c] }
    }

    func test_filled_isOpaqueAndOneColor() {
        let image = RgbaImage.filled(width: 2, height: 1, r: 10, g: 20, b: 30)
        XCTAssertEqual(image.pixels, [10, 20, 30, 255, 10, 20, 30, 255])
    }

    func test_resized_minifying_averagesTheCoveredPixels_roundingDown() {
        // 4 × 2 → 2 × 1: each output pixel is the mean of a 2 × 2 block.
        let image = reds(4, 2, [0, 10, 20, 31, 40, 50, 60, 70])
        XCTAssertEqual(redsOf(image.resized(width: 2, height: 1)), [25, 45])
        // 3 × 1 → 2 × 1: the blocks overlap (columns 0–1 and 1–2).
        XCTAssertEqual(redsOf(reds(3, 1, [10, 20, 40]).resized(width: 2, height: 1)), [15, 30])
        // Alpha is averaged too.
        XCTAssertEqual(image.resized(width: 2, height: 1).pixels[3], 255)
    }

    func test_resized_sameSize_isTheSameImage() {
        let image = reds(2, 2, [1, 2, 3, 4])
        XCTAssertEqual(image.resized(width: 2, height: 2), image)
    }

    func test_copy_isIndependent() {
        let image = reds(1, 1, [9])
        var copy = image
        copy.pixels[0] = 1
        XCTAssertEqual(image.pixels[0], 9)
    }

    func test_cgImageRoundTrip_keepsThePixels() throws {
        let image = reds(3, 2, [0, 50, 100, 150, 200, 250])
        let cgImage = try XCTUnwrap(image.makeCGImage())
        XCTAssertEqual(cgImage.width, 3)
        XCTAssertEqual(cgImage.height, 2)
        XCTAssertEqual(try XCTUnwrap(RgbaImage(cgImage: cgImage)), image)
    }
}
