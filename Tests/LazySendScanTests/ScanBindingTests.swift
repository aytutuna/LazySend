import CoreGraphics
import Foundation
import XCTest
import LazyScanFfi
@testable import LazySendScan

// The scanner in the Rust core, reached through its Swift binding, on the checksums LazyKit's testdata/scan shares with the Kotlin,
// C# and TypeScript copies. LAZYKIT_ROOT names the LazyKit checkout (CI has it at kit); without it the tests are skipped, unless
// LAZYSEND_REQUIRE_SCANNER_DATA=1, where a missing checkout fails.

final class ScanBindingTests: XCTestCase {
    private let scanner = LazyScanFfi.Scanner()

    private func shared(_ name: String) throws -> [String: Any] {
        guard let root = ProcessInfo.processInfo.environment["LAZYKIT_ROOT"] else {
            if ProcessInfo.processInfo.environment["LAZYSEND_REQUIRE_SCANNER_DATA"] == "1" {
                XCTFail("LAZYKIT_ROOT is not set")
            }
            throw XCTSkip("LAZYKIT_ROOT does not name a LazyKit checkout")
        }
        let url = URL(fileURLWithPath: root).appendingPathComponent("testdata/scan").appendingPathComponent(name)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap(object as? [String: Any])
    }

    /// FNV-1a over the bytes, as the shared data writes it.
    private func fnv(_ bytes: [UInt8]) -> String {
        var hash: UInt32 = 2166136261
        for byte in bytes {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%08x", hash)
    }

    private func page(_ spec: [String: Any]) throws -> RgbaImage {
        switch try XCTUnwrap(spec["kind"] as? String) {
        case "shadowed":
            return EnhancerPages.shadowed(stamp: spec["stamp"] as? Bool ?? true, picture: spec["picture"] as? Bool ?? false)
        case "dark-ground":
            return EnhancerPages.darkGround()
        case "picture-caption":
            return EnhancerPages.pictureWithCaption()
        case "hard-shadow":
            let print: EnhancerPages.ShadowPrint
            switch spec["print"] as? String {
            case "lines": print = .lines
            case "few-lines": print = .fewLines
            default: print = .blank
            }
            return EnhancerPages.hardShadow(print: print, edge: try XCTUnwrap(spec["edge"] as? Int))
        default:
            throw XCTSkip("page kind not drawn here")
        }
    }

    func testTheFiltersGiveTheBytesTheOtherCopiesGive() throws {
        let data = try shared("enhancer.json")
        let pages = try XCTUnwrap(data["pages"] as? [String: [String: Any]])
        var checked = 0
        for case let result as [String: Any] in try XCTUnwrap(data["results"] as? [Any]) {
            let filter: ScanFilter
            switch result["mode"] as? String {
            case "auto": filter = .enhanced
            case "gray": filter = .grayscale
            case "bw": filter = .blackAndWhite
            default: continue // colour and photo are not filters of a page
            }
            let name = try XCTUnwrap(result["page"] as? String)
            let spec = try XCTUnwrap(pages[name])
            let photo = try page(spec)
            if let sum = spec["sum"] as? String { XCTAssertEqual(fnv(photo.pixels), sum, "\(name) drawn") }
            let cut = try XCTUnwrap(try scanner.makeWholePage(photo: photo.toScan(), filter: filter, region: nil))
            XCTAssertEqual(fnv([UInt8](cut.image.pixels)), result["sum"] as? String, "\(name) \(result["mode"] ?? "")")
            let applied = result["applied"] as? String
            XCTAssertEqual(cut.gray, applied == "gray" || applied == "bw", "\(name) \(result["mode"] ?? "") gray")
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 15)
    }

    func testAPageIsCutToTheSizeTheSharedPlanGives() throws {
        let data = try shared("warp.json")
        var checked = 0
        for case let plan as [String: Any] in try XCTUnwrap(data["plans"] as? [Any]) {
            let photoSize = try XCTUnwrap(plan["photo"] as? [Int])
            let options = try XCTUnwrap(plan["options"] as? [String: Any])
            if !options.isEmpty || photoSize[0] * photoSize[1] > 1_200_000 { continue }
            let q = try XCTUnwrap(plan["quad"] as? [Double])
            let corners = WarpFixtures.quad(q[0], q[1], q[2], q[3], q[4], q[5], q[6], q[7])
            let cut = try XCTUnwrap(try scanner.makePage(photo: WarpFixtures.photo(photoSize[0], photoSize[1]).toScan(),
                                                         corners: corners.toScan(), filter: .original, region: nil))
            XCTAssertEqual(Int(cut.image.width), plan["width"] as? Int, "\(plan["name"] ?? "")")
            XCTAssertEqual(Int(cut.image.height), plan["height"] as? Int, "\(plan["name"] ?? "")")
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 5)
    }

    func testAPhotoWithNoModelGetsTheStartOfTheCornerEditor() {
        let photo = PhotoScenes.woodScene()
        let found = scanner.find(photo)
        XCTAssertFalse(found.clear)
        XCTAssertEqual(found.corners, PageFinder.startCorners(width: photo.width, height: photo.height))
    }

    func testLiveFramesComeAtThePaceOfTheTrackerAndAnEmptyViewHasNoPage() throws {
        let live = LiveScanner(scanner: scanner)
        XCTAssertTrue(try live.due(timestampMs: 1000, warm: false))
        let frame = Data(repeating: 100, count: 64 * 48 * 4)
        let first = try XCTUnwrap(try live.processBgra(frame: frame, width: 64, height: 48, rowStride: 256, rotationDegrees: 90, timestampMs: 1000))
        XCTAssertEqual(first.state, .noPage)
        XCTAssertNil(first.outline)
        XCTAssertFalse(try live.due(timestampMs: 1033, warm: false))
        XCTAssertNil(try live.processBgra(frame: frame, width: 64, height: 48, rowStride: 256, rotationDegrees: 90, timestampMs: 1033))
        XCTAssertTrue(try live.due(timestampMs: 1090, warm: false))
        // a warm phone asks for fewer frames
        XCTAssertFalse(try live.due(timestampMs: 1100, warm: true))
        XCTAssertTrue(try live.due(timestampMs: 1225, warm: true))
        try live.reset()
        XCTAssertThrowsError(try live.processBgra(frame: Data(count: 10), width: 64, height: 48, rowStride: 256, rotationDegrees: 0, timestampMs: 5000))
    }
}
