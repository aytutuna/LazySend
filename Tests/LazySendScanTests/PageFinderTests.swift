import CoreGraphics
import XCTest
@testable import LazySendScan

final class PageFinderTests: XCTestCase {
    func testACornerMovedOutsideThePhotoStaysInsideAndOneThatBreaksThePageStays() {
        let start = PageFinder.startCorners(width: 400, height: 300)
        let pulled = PageFinder.movedCorner(start, index: 0, to: CGPoint(x: -50, y: -20), width: 400, height: 300)
        XCTAssertEqual(pulled.topLeft, CGPoint(x: 0, y: 0))
        XCTAssertEqual(pulled.topRight, start.topRight)
        // Dragged across the opposite corner: the outline would fold, so the corner stays.
        XCTAssertEqual(PageFinder.movedCorner(start, index: 0, to: CGPoint(x: 380, y: 280), width: 400, height: 300), start)
        // Dragged onto its neighbour: an edge under the least length, so it stays.
        XCTAssertEqual(PageFinder.movedCorner(start, index: 0, to: CGPoint(x: 355, y: 31), width: 400, height: 300), start)
    }

    func testOutlinesOutsideThePhotoAreClampedAndTheWholePhotoIsItsFourCorners() {
        let outside = Quad(topLeft: CGPoint(x: -20, y: -10), topRight: CGPoint(x: 420, y: -10),
                           bottomRight: CGPoint(x: 420, y: 320), bottomLeft: CGPoint(x: -20, y: 320))
        XCTAssertEqual(PageFinder.clamped(outside, width: 400, height: 300), PageFinder.wholePhoto(width: 400, height: 300))
        let point = CGPoint(x: 10, y: 10)
        let line = Quad(topLeft: point, topRight: point, bottomRight: point, bottomLeft: point)
        XCTAssertEqual(PageFinder.clamped(line, width: 400, height: 300), PageFinder.startCorners(width: 400, height: 300))
        XCTAssertFalse(PageFinder.canUseCorners(line))
    }
}
