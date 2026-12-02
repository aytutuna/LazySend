import CoreGraphics
import Foundation

/// A plain RGBA8 bitmap: row-major, top-left origin, y down, 4 bytes per pixel (R, G, B, A).
/// CoreGraphics is met at the edges only (`init?(cgImage:)`, `makeCGImage()`).
/// A value type: a copy is independent, so there is no `clone()`.
public struct RgbaImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    /// Count = width * height * 4.
    public var pixels: [UInt8]

    /// The dimensions must be positive and `pixels` must hold width * height * 4 bytes.
    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(width > 0 && height > 0, "Image dimensions must be positive.")
        precondition(pixels.count == width * height * 4,
                     "Pixel buffer must be \(width * height * 4) bytes, got \(pixels.count).")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// A width x height image filled with an opaque color.
    public static func filled(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> RgbaImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var i = 0
        while i < pixels.count {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            i += 4
        }
        return RgbaImage(width: width, height: height, pixels: pixels)
    }

    /// A smaller copy: each destination pixel is the mean, rounded down, of the source pixels it covers. The same size
    /// returns the image itself.
    public func resized(width newWidth: Int, height newHeight: Int) -> RgbaImage {
        precondition(newWidth > 0 && newHeight > 0, "Target dimensions must be positive.")
        precondition(newWidth <= width && newHeight <= height, "An image is only made smaller.")
        if newWidth == width && newHeight == height { return self }

        var output = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        do {
            // Box filter: average the source rectangle covered by each destination pixel.
            let xRatio = Double(width) / Double(newWidth)
            let yRatio = Double(height) / Double(newHeight)
            for dy in 0..<newHeight {
                let sy0 = Int(Double(dy) * yRatio)
                let sy1 = max(sy0 + 1, min(height, Int((Double(dy + 1) * yRatio).rounded(.up))))
                for dx in 0..<newWidth {
                    let sx0 = Int(Double(dx) * xRatio)
                    let sx1 = max(sx0 + 1, min(width, Int((Double(dx + 1) * xRatio).rounded(.up))))
                    var r = 0, g = 0, b = 0, a = 0
                    var count = 0
                    for sy in sy0..<sy1 {
                        var row = (sy * width + sx0) * 4
                        for _ in sx0..<sx1 {
                            r += Int(pixels[row])
                            g += Int(pixels[row + 1])
                            b += Int(pixels[row + 2])
                            a += Int(pixels[row + 3])
                            row += 4
                            count += 1
                        }
                    }
                    let di = (dy * newWidth + dx) * 4
                    output[di] = UInt8(r / count)
                    output[di + 1] = UInt8(g / count)
                    output[di + 2] = UInt8(b / count)
                    output[di + 3] = UInt8(a / count)
                }
            }
        }
        return RgbaImage(width: newWidth, height: newHeight, pixels: output)
    }
}

// MARK: - CoreGraphics

extension RgbaImage {
    /// The image's pixels as sRGB RGBA8 (drawn over white at its own size, row 0 = top); nil when
    /// no bitmap context can be made.
    public init?(cgImage: CGImage) {
        let width = cgImage.width, height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            ctx.interpolationQuality = .none
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(rect)
            ctx.draw(cgImage, in: rect)
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: buffer)
    }

    /// The image as an sRGB CGImage (premultiplied alpha; scans are opaque).
    public func makeCGImage() -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
