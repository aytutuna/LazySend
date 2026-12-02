import XCTest
@testable import LazySendScan

final class CaptureFilterTests: XCTestCase {
    func testTheFiltersAreStoredByTheirNamesAndTheFirstIsTheDefault() throws {
        XCTAssertEqual(CaptureFilter.allCases.map(\.rawValue), ["enhanced", "original", "grayscale", "blackAndWhite", "whiteboard"])
        XCTAssertEqual(CaptureFilter.allCases.first, .enhanced)
        for filter in CaptureFilter.allCases {
            let data = try JSONEncoder().encode([filter])
            XCTAssertEqual(try JSONDecoder().decode([CaptureFilter].self, from: data), [filter])
        }
    }

    func testTheFiltersAreOfferedInTheSameOrderAndEachRunsItsOwnCleanUp() {
        XCTAssertEqual(CaptureFilter.displayOrder, [.original, .enhanced, .whiteboard, .grayscale, .blackAndWhite])
        XCTAssertEqual(CaptureFilter.allCases.map(\.scanFilter), [.enhanced, .original, .grayscale, .blackAndWhite, .whiteboard])
    }
}
