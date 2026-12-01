import CoreGraphics
import Foundation

/// Where the page is in a photo, and whether it was found clearly enough to be cut out without a look.
public struct FoundPage: Equatable, Sendable {
    /// The corners in the photo's pixels, within the photo.
    public var corners: Quad
    /// The model was sure, the photo's edges back its outline and the page can be corrected. When false the corner
    /// editor starts from `corners`.
    public var clear: Bool

    public init(corners: Quad, clear: Bool) {
        self.corners = corners
        self.clear = clear
    }
}

/// The corners the corner editor moves about, kept in the photo and usable. Finding the page is the scanner's work
/// (`ScannerProtocol.find`); this stays here because the editor asks it on every touch, where a call into the Rust core
/// would not pay.
public enum PageFinder {
    /// With nothing found, the editor starts with a rectangle this share of the photo in from each edge.
    public static let startInset = 0.1
    /// Every edge of the corners is at least this many photo pixels long.
    public static let minEdgePixels = 16.0

/// The corners of the whole photo.
    public static func wholePhoto(width: Int, height: Int) -> Quad {
        let w = Double(width), h = Double(height)
        return Quad(topLeft: CGPoint(x: 0, y: 0), topRight: CGPoint(x: w, y: 0),
                    bottomRight: CGPoint(x: w, y: h), bottomLeft: CGPoint(x: 0, y: h))
    }

    /// A rectangle `startInset` of the photo in from each edge.
    public static func startCorners(width: Int, height: Int) -> Quad {
        let w = Double(width), h = Double(height)
        let dx = w * startInset, dy = h * startInset
        return Quad(topLeft: CGPoint(x: dx, y: dy), topRight: CGPoint(x: w - dx, y: dy),
                    bottomRight: CGPoint(x: w - dx, y: h - dy), bottomLeft: CGPoint(x: dx, y: h - dy))
    }

    /// `quad` with every corner moved into the photo; `startCorners` when that leaves no usable outline.
    public static func clamped(_ quad: Quad, width: Int, height: Int) -> Quad {
        let c = quad.corners.map { clamp($0, width: Double(width), height: Double(height)) }
        let inside = Quad(topLeft: c[0], topRight: c[1], bottomRight: c[2], bottomLeft: c[3])
        return canUseCorners(inside) ? inside : startCorners(width: width, height: height)
    }

    /// Corners a page can be cut out along: a convex outline, every edge at least `minEdgePixels` long.
    public static func canUseCorners(_ quad: Quad) -> Bool {
        guard quad.isConvex else { return false }
        for i in 0..<4 where !(quad.edgeLength(i) >= minEdgePixels) {
            return false
        }
        return true
    }

    /// `quad` with corner `index` (0 top left, then clockwise) moved to `to`, kept within the photo; the quad as it
    /// was when the move would leave corners the page cannot be cut out along.
    public static func movedCorner(_ quad: Quad, index: Int, to: CGPoint, width: Int, height: Int) -> Quad {
        var corners = quad.corners
        corners[index & 3] = clamp(to, width: Double(width), height: Double(height))
        let moved = Quad(topLeft: corners[0], topRight: corners[1], bottomRight: corners[2], bottomLeft: corners[3])
        return canUseCorners(moved) ? moved : quad
    }

    private static func clamp(_ p: CGPoint, width: Double, height: Double) -> CGPoint {
        CGPoint(x: min(max(Double(p.x), 0), width), y: min(max(Double(p.y), 0), height))
    }
}
