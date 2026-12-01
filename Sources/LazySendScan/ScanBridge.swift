import CoreGraphics
import Foundation
import os
@_exported import LazyScanFfi

private let scanLog = Logger(subsystem: "LazySend", category: "Scanner")

extension RgbaImage {
    func toScan() -> ScanImage {
        ScanImage(width: UInt32(width), height: UInt32(height), pixels: Data(pixels))
    }

    init(_ image: ScanImage) {
        self.init(width: Int(image.width), height: Int(image.height), pixels: [UInt8](image.pixels))
    }
}

extension Quad {
    public func toScan() -> ScanQuad {
        func point(_ p: CGPoint) -> ScanPoint { ScanPoint(x: Double(p.x), y: Double(p.y)) }
        return ScanQuad(topLeft: point(topLeft), topRight: point(topRight), bottomRight: point(bottomRight), bottomLeft: point(bottomLeft))
    }

    init(_ quad: ScanQuad) {
        func point(_ p: ScanPoint) -> CGPoint { CGPoint(x: p.x, y: p.y) }
        self.init(topLeft: point(quad.topLeft), topRight: point(quad.topRight), bottomRight: point(quad.bottomRight),
                  bottomLeft: point(quad.bottomLeft))
    }
}

extension CaptureFilter {
    var scanFilter: ScanFilter {
        switch self {
        case .enhanced: return .enhanced
        case .original: return .original
        case .grayscale: return .grayscale
        case .blackAndWhite: return .blackAndWhite
        case .whiteboard: return .whiteboard
        }
    }
}

extension LiveUpdate {
    /// The update as the views take it.
    public var quadUpdate: LiveQuadUpdate {
        LiveQuadUpdate(outline: outline.map { Quad($0) }, state: state, progress: progress, timestampMs: timestampMs,
                       isSteady: isSteady, shouldCapture: shouldCapture, quality: quality, placement: placement,
                       suggestsShutter: suggestsShutter)
    }
}

extension ScannerProtocol {
    /// The page in `photo` (upright); the corner editor's start rectangle when the scanner cannot say.
    public func find(_ photo: RgbaImage) -> FoundPage {
        do {
            let found = try findPage(photo: photo.toScan())
            return FoundPage(corners: Quad(found.corners), clear: found.clear)
        } catch {
            scanLog.error("The corner model did not run: \(String(describing: error), privacy: .public)")
            return FoundPage(corners: PageFinder.startCorners(width: photo.width, height: photo.height), clear: false)
        }
    }

    /// The page of `photo` (upright) cut along `corners` and cleaned up with `filter`, as a JPEG. Nil when the corners outline no
    /// page, when it cannot be encoded or when the scanner fails, so the caller says the page was not cut.
    public func page(photo: RgbaImage, corners: Quad, filter: CaptureFilter, id: UUID = UUID()) -> ScanPage? {
        do {
            guard let cut = try makePage(photo: photo.toScan(), corners: corners.toScan(), filter: filter.scanFilter,
                                         region: Locale.current.region?.identifier) else { return nil }
            return ScanPage(from: cut, corners: corners, filter: filter, id: id)
        } catch {
            scanLog.error("A page was not cut: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The whole photo as the page, as with Use whole photo in the corner editor: only the filter is applied. Nil as for `page`.
    public func wholePage(photo: RgbaImage, filter: CaptureFilter, id: UUID = UUID()) -> ScanPage? {
        do {
            guard let cut = try makeWholePage(photo: photo.toScan(), filter: filter.scanFilter,
                                              region: Locale.current.region?.identifier) else { return nil }
            return ScanPage(from: cut, corners: PageFinder.wholePhoto(width: photo.width, height: photo.height), filter: filter, id: id)
        } catch {
            scanLog.error("A page was not made: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

extension ScanPage {
    fileprivate init?(from cut: CutPage, corners: Quad, filter: CaptureFilter, id: UUID) {
        let image = RgbaImage(cut.image)
        guard let jpeg = JpegEncoder.encode(image, gray: cut.gray) else { return nil }
        self.init(id: id, corners: corners, filter: filter, jpeg: jpeg, width: image.width, height: image.height,
                  dpi: Int(cut.dpi), gray: cut.gray)
    }
}
