import CoreGraphics
import Foundation
@testable import LazySendScan

/// A drawn photo and quads for the page plans of the shared scanner data.
enum WarpFixtures {
    /// The golden fixture: a w × h photo whose every byte comes from integer arithmetic on (x, y).
    static func photo(_ w: Int, _ h: Int) -> RgbaImage {
        var p = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                p[i] = UInt8((x * 37 + y * 11) % 256)
                let checker = (x / 4 + y / 4) % 2 == 0
                p[i + 1] = UInt8(checker ? 40 + (x * 3) % 160 : 220 - (y * 5) % 120)
                p[i + 2] = UInt8((x * y + 3 * x + 7 * y) % 256)
                p[i + 3] = 255
            }
        }
        return RgbaImage(width: w, height: h, pixels: p)
    }

    /// A quad from its corners clockwise from the top-left.
    static func quad(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double,
                     _ x2: Double, _ y2: Double, _ x3: Double, _ y3: Double) -> Quad {
        Quad(topLeft: CGPoint(x: x0, y: y0), topRight: CGPoint(x: x1, y: y1),
             bottomRight: CGPoint(x: x2, y: y2), bottomLeft: CGPoint(x: x3, y: y3))
    }
}
