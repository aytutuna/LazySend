import CoreGraphics
import Foundation

/// A page of a scan: the corners it was cut out along in the photo (so the page can be cut again from the photo, which
/// `ScanPageStore` keeps), the filter it was cleaned up with, and the page as a JPEG.
public struct ScanPage: Identifiable, Sendable {
    public let id: UUID
    /// The corners in the upright photo's pixels.
    public var corners: Quad
    public var filter: CaptureFilter
    public var jpeg: Data
    public var width: Int
    public var height: Int
    /// The resolution the page is printed at in a PDF.
    public var dpi: Int
    /// The page has no colour (gray or black and white), so its JPEG has one component.
    public var gray: Bool

    public init(id: UUID = UUID(), corners: Quad, filter: CaptureFilter, jpeg: Data, width: Int, height: Int,
                dpi: Int, gray: Bool) {
        self.id = id
        self.corners = corners
        self.filter = filter
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.dpi = dpi
        self.gray = gray
    }
}
